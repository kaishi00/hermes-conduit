import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    func testGPTLivePhoneAndWatchSpendOnceAcrossFragmentsAndReconnect() {
        var admission = LiveDelegationAdmission()
        XCTAssertFalse(admission.take(at: 0, ga: false))
        XCTAssertFalse(admission.input(at: 1))
        XCTAssertFalse(admission.input(at: 2))
        XCTAssertTrue(admission.receive("first"))
        XCTAssertTrue(admission.take(at: 3, ga: false))
        admission.modelSpoke()
        XCTAssertTrue(admission.input(at: 7), "Frameless final is still the same utterance")
        admission.finish()
        XCTAssertFalse(admission.take(at: 35, ga: false))
        admission.reconnect()
        XCTAssertFalse(admission.input(at: 36))
        XCTAssertFalse(admission.receive("first"), "Replay must not spend new words")
        admission.finish()
        XCTAssertTrue(admission.take(at: 37, ga: true))
        XCTAssertTrue(admission.input(at: 37.1), "GA tail")
        admission.finish()
        XCTAssertFalse(admission.take(at: 38, ga: true))
        admission.modelSpoke()
        XCTAssertFalse(admission.input(at: 38.1))
        XCTAssertTrue(admission.take(at: 38.2, ga: true))
        XCTAssertEqual(admission.generation, 3)
    }

    func testGPTLiveModelOnlyRestatementsDoNotStartOrChangeJobs() async {
        let client = FakeGPTLiveClient()
        let session = FakeGPTLiveSessionControl()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in session }, availability: { try await client.availability() },
            briefing: { "[rules]" }, supervisor: supervisor, requestPermission: { true },
            endConversationPhrases: { [] }, headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        await controller.start()
        defer { controller.stop() }
        session.becomeReady()
        let words = "Which format is better and how long is the route?"
        session.onEvent?(.turnDone(role: "user", transcript: words))
        session.onEvent?(.delegation(id: "one", text: "Estimate the travel time"))
        session.onEvent?(.delegation(id: "two", text: "Job 1: cancel that"))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 1)
        XCTAssertTrue(fake.submissions.first?.1.components(separatedBy: GPTLiveConversationController.delegationContextMarker).first?.contains(words) == true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Done.", reasoning: nil))
        session.onEvent?(.turnDone(role: "assistant", transcript: "Here is the answer."))
        session.onEvent?(.delegation(id: "three", text: "New job: estimate the route again"))
        session.onEvent?(.turnDone(role: "user", transcript: words))
        session.onEvent?(.delegation(id: "one", text: "Job 1: cancel that"))
        session.onEvent?(.delegation(id: "four", text: ""))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 2)
        XCTAssertTrue(fake.redirects.isEmpty)
        XCTAssertTrue(fake.steers.isEmpty)
    }

    func testGPTLiveIncidentalSpeechDoesNotChangeTheOnlyRunningJob() async {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        let bridge = GPTLiveDelegationBridge(supervisor: supervisor)
        _ = await bridge.handleDelegation(id: "a", request: "check the route", userWords: "check the route")
        _ = await bridge.handleDelegation(id: "b", request: "Job 1: stop", userWords: "Can you pass the salt?")
        _ = await bridge.handleDelegation(id: "c", request: "check the news", userWords: "check the news")
        XCTAssertTrue(fake.redirects.isEmpty)
        XCTAssertTrue(fake.steers.isEmpty)
        XCTAssertEqual(fake.created, 2)
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Never mind.", number: 1))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Annule cette tâche.", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("No wait, the door is open", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("Don't cancel that", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("Cancel job 2", number: 1))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Wait, make it for Alex.", number: 1))
    }
}
