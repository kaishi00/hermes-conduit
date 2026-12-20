import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    func testOneTurnCanConfirmTwoDistinctAnswersButCannotGuessBetweenIdenticalOnes() {
        let route = GPTLiveAnswerEvidence(prompt: "The route takes 43 minutes.")
        let meeting = GPTLiveAnswerEvidence(prompt: "The meeting starts at 3.")
        let spoken = "The route takes 43 minutes and the meeting starts at 3."
        XCTAssertEqual(GPTLiveAnswerEvidence.confirmed([(1, route), (2, meeting)], in: spoken), [1, 2])
        XCTAssertTrue(GPTLiveAnswerEvidence.confirmed([(1, route), (2, route)], in: spoken).isEmpty)
    }

    func testPendingSubjectCannotBorrowAnotherDurationOrConflictingCount() {
        let route = GPTLiveAnswerEvidence(prompt: "The route takes 43 minutes.")
        let ferry = GPTLiveAnswerEvidence(prompt: "The ferry takes 43 minutes.")
        let spoken = "The route takes 43 minutes. The ferry result is still pending."
        XCTAssertEqual(GPTLiveAnswerEvidence.confirmed([(1, route), (2, ferry)], in: spoken), [1])
        let address = GPTLiveAnswerEvidence(prompt: "The route takes 43 minutes to 12 Elm Street.")
        XCTAssertTrue(GPTLiveAnswerEvidence.confirmed([(1, route), (2, address)],
            in: "The route takes 43 minutes to twelve Elm Street.").isEmpty)
        let counts = GPTLiveAnswerEvidence(prompt: "3 requests failed and 100 succeeded.")
        XCTAssertFalse(counts.matches("3 requests failed and 900 succeeded."))
    }

    func testGPTLiveAnswerEvidenceUsesOnlyThePhoneOrWatchResult() {
        let data = "The route takes 43 minutes."
        let prompts = [
            VoiceBackgroundJobSupervisor.threadReplyPrompt(result: data),
            VoiceBackgroundJobSupervisor.completionPrompt(title: "Book a dinner", result: data),
            WatchJobAnswer.completionPrompt(title: "Book a dinner", result: data)
        ]
        for prompt in prompts {
            let answer = GPTLiveAnswerEvidence(prompt: prompt)
            XCTAssertFalse(answer.matches("I'll book a dinner."))
            XCTAssertFalse(answer.matches("The reply came in the chat."))
            XCTAssertFalse(answer.matches("I don't know the route time."))
            XCTAssertFalse(answer.matches("The route takes 23 minutes."))
            XCTAssertTrue(answer.matches("That route is 43 minutes."))
            XCTAssertTrue(answer.matches("43 minutes."))
            XCTAssertFalse(answer.matches("I can't confirm 43 minutes."))
            XCTAssertFalse(answer.matches("The route won’t take 43 minutes."))
            XCTAssertFalse(answer.matches("43 hours and 6 minutes."))
            XCTAssertFalse(answer.matches("The meeting starts in 43 minutes."))
            XCTAssertFalse(answer.matches("The route takes 43"))
        }
    }

    func testGPTLiveLateProgressCannotConsumeAResultOrLeakItsClaimOnReconnect() async throws {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        let bridge = GPTLiveDelegationBridge(supervisor: supervisor)
        _ = await bridge.handleDelegation(id: "d1", request: "Check the server")
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "All green.", reasoning: nil))
        _ = bridge.pendingUpdates()
        bridge.replyDelivered(delegationID: "d1", settlesJob: false)
        let job = try XCTUnwrap(bridge.holdSentResult(delegationID: "d1"))
        bridge.connectionReplaced()
        bridge.replyDelivered(delegationID: "d1")
        XCTAssertTrue(bridge.pendingUpdates().isEmpty)
        bridge.returnUnsent(jobIDs: [job])
        XCTAssertNotNil(supervisor.takePendingNotice())
        XCTAssertNil(supervisor.takePendingNotice())
    }

    func testGPTLiveAnswerInterruptedDuringOutputIsStillOwedUntilMatched() async {
        var now = Date(timeIntervalSince1970: 1_000)
        let session = FakeGPTLiveSessionControl()
        let client = FakeGPTLiveClient()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in session }, availability: { try await client.availability() },
            briefing: { "[rules]" }, openingPrompt: { nil }, supervisor: supervisor,
            requestPermission: { true }, now: { now },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        await controller.start()
        session.becomeReady()
        session.onEvent?(.turnDone(role: "user", transcript: "Check the route."))
        session.onEvent?(.delegation(id: "d1", text: ""))
        for _ in 0..<40 { await Task.yield() }
        let result = "The route takes 43 minutes."
        now += 3
        session.onEvent?(.inputTranscript("One more question"))
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: result, reasoning: nil))
        controller.deliverPendingJobUpdates()
        controller.flushPendingContextIfIdle()
        XCTAssertTrue(session.speakable.isEmpty)
        session.onEvent?(.turnDone(role: "user", transcript: "One more question"))
        now += 3
        controller.flushPendingContextIfIdle()
        XCTAssertEqual(session.speakable.count, 1)
        session.onEvent?(.turnDone(role: "assistant", transcript: "I don't have the route yet."))
        session.onEvent?(.outputTranscript("The route takes"))
        session.onEvent?(.inputTranscript("Wait"))
        session.onEvent?(.turnDone(role: "assistant", transcript: result))
        controller.confirmResultsSaidForTesting()
        controller.flushPendingContextIfIdle()
        XCTAssertEqual(session.speakable.count, 1)
        XCTAssertEqual(supervisor.listedJobs.count, 1)
        session.onEvent?(.turnDone(role: "user", transcript: "Wait"))
        now += 3
        controller.flushPendingContextIfIdle()
        XCTAssertEqual(session.speakable.count, 2)
        XCTAssertNil(session.speakable.last?.delegationID)
        session.onEvent?(.turnDone(role: "assistant", transcript: "That route is 43 minutes."))
        now += 10
        controller.confirmResultsSaidForTesting()
        controller.flushPendingContextIfIdle()
        XCTAssertEqual(session.speakable.count, 2)
        XCTAssertTrue(supervisor.listedJobs.isEmpty)
        controller.stop()
        XCTAssertNil(supervisor.takePendingNotice())
    }
}
