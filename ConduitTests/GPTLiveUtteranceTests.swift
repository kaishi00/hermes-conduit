import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    func testExpiredSpeechBlipDoesNotConsumeExactEcho() {
        var admission = LiveDelegationAdmission()
        admission.speechStarted(at: 1)
        XCTAssertTrue(admission.waitForWords(id: "echo", text: "Check the route", at: 7))
        admission.speechStarted(at: 8)
        XCTAssertFalse(admission.input(at: 8.1))
        admission.finish()
        XCTAssertEqual(admission.retry(for: "Check the route,", at: 9)?.id, "echo", "a transcript's own punctuation doesn't matter")
    }

    func testGPTLivePhoneAndWatchEarlyEvidenceExpiresWithItsTurn() {
        var admission = LiveDelegationAdmission()
        XCTAssertFalse(admission.waitForWords(id: "stale", text: "", at: 0))
        XCTAssertTrue(admission.waitForWords(id: "note", text: "Note: check the weather", at: 0))
        XCTAssertEqual(admission.retry(for: "Note: check the weather", at: 0.5)?.id, "note")
        admission.speechStarted(at: 1)
        XCTAssertTrue(admission.waitForWords(id: "early", text: "", at: 2))
        admission.speechStarted(at: 3)
        XCTAssertNil(admission.retry(for: "room talk", at: 4))
        XCTAssertTrue(admission.waitForWords(id: "echo", text: "Check the route", at: 5))
        XCTAssertNil(admission.retry(for: "Don't check the route", at: 6))
        XCTAssertNil(admission.retry(for: "Check the route", at: 7))
        XCTAssertTrue(admission.waitForWords(id: "expired", text: "Check the route", at: 8))
        XCTAssertNil(admission.retry(for: "Check the route", at: 14))
        XCTAssertTrue(admission.waitForWords(id: "lost", text: "Check the route", at: 15))
        admission.reconnect()
        XCTAssertNil(admission.retry(for: "Check the route", at: 16))
        XCTAssertTrue(admission.waitForWords(id: "new", text: "Check the route", at: 17))
        XCTAssertFalse(admission.input(at: 18))
        admission.finish()
        XCTAssertEqual(admission.retry(for: "Check the route.", at: 19)?.id, "new")
        XCTAssertTrue(admission.take(at: 19, ga: false))
        let turn = admission.generation
        admission.foundChats(1, for: turn, at: 20)
        XCTAssertFalse(admission.takeChat("Read chat: 2", at: 21))
        XCTAssertTrue(admission.takeChat("Read chat: 1", at: 21))
        XCTAssertFalse(admission.takeChat("Open chat: 1", at: 21))
        XCTAssertFalse(admission.input(at: 22))
        admission.foundChats(1, for: turn, at: 23)
        XCTAssertFalse(admission.takeChat("Read chat: 1", at: 24))
    }

    func testSignalledFollowUpWinsOverGATailAndUsesFreshWordsForEarlyParaphrase() {
        var admission = LiveDelegationAdmission()
        _ = admission.input(at: 1)
        admission.finish()
        XCTAssertTrue(admission.take(at: 1, ga: true))
        admission.speechStarted(at: 1.1)
        XCTAssertTrue(admission.waitForWords(id: "next", text: "Estimate travel time", at: 1.2))
        XCTAssertFalse(admission.input(at: 1.3))
        admission.finish()
        XCTAssertEqual(admission.retry(for: "How long is the route?", at: 1.4)?.id, "next")
        XCTAssertTrue(admission.take(at: 1.4, ga: true))
        XCTAssertNil(admission.retry(for: "How long is the route?", at: 1.5))
    }

    /// "Job 2: make it Alex" can be handed over before the words are written
    /// down. It keeps the job's number; the change is the user's (issue 5128).
    func testAnEarlyJobCorrectionKeepsItsNumberAndTheUsersWords() {
        var admission = LiveDelegationAdmission()
        XCTAssertFalse(admission.waitForWords(id: "unheard", text: "Job 2: make it Alex", at: 0))
        func early(_ text: String, said: String) -> String? {
            admission.speechStarted(at: 10)
            XCTAssertTrue(admission.waitForWords(id: "early", text: text, at: 11), text)
            return admission.retry(for: said, at: 12)?.text
        }
        XCTAssertEqual(early("Job 2: change the name to Alex", said: "Actually, make it Alex."), "Job 2: Actually, make it Alex.")
        XCTAssertEqual(early("Add to job 2: parking", said: "Also check parking"), "Add to job 2: Also check parking")
        XCTAssertNil(early("Job 2: cancel that", said: "Pass the salt"))
        XCTAssertNil(early("Job 2: cancel that", said: "Cancel job 1"))
        XCTAssertNil(early("Add to job 2: parking", said: "Cancel that"))
        XCTAssertNil(early("Answer: yes", said: "Yes"), "no other marker is kept")
    }

    /// An "okay" while the found chats are read out doesn't lose them; a new
    /// request does, and so does the time they're good for (issue 5128).
    func testAnAcknowledgementLeavesTheFoundChatsToBeRead() {
        for (said, at, reads) in [(true, 6.0, true), (false, 6.0, false), (true, 40.0, false)] {
            var admission = LiveDelegationAdmission()
            _ = admission.input(at: 1)
            admission.finish()
            XCTAssertTrue(admission.take(at: 2, ga: false))
            admission.foundChats(2, for: admission.generation, at: 3)
            admission.speechStarted(at: 4)
            _ = admission.input(at: 4.5)
            XCTAssertFalse(admission.takeChat("Read chat: 1", at: 4.6), "not while they speak")
            admission.finish()
            // The Watch never asks what was said: any words over the found
            // chats are a fresh turn there, and the read goes as that.
            var watch = admission
            XCTAssertFalse(watch.takeChat("Read chat: 1", at: at))
            XCTAssertTrue(watch.take(at: at, ga: false))
            XCTAssertEqual(WatchBridgeDelegation.groundedItem("Read chat: 1", userWords: "Okay."), "Read chat: 1")
            admission.userFinished(acknowledging: said)
            XCTAssertEqual(admission.takeChat("Read chat: 1", at: at), reads)
            admission.userFinished(acknowledging: true)
            XCTAssertFalse(admission.takeChat("Read chat: 1", at: at), "read once")
        }
    }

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
        // No quiet final before the assistant starts: the GA tail still ends.
        XCTAssertFalse(admission.take(at: 38, ga: true))
        admission.modelSpoke()
        XCTAssertFalse(admission.input(at: 38.1))
        XCTAssertTrue(admission.take(at: 38.2, ga: true))
        XCTAssertEqual(admission.generation, 3)
    }

    func testGPTLiveEarlyHandoffWaitsForUserFinalEvenAfterAssistantFinal() async {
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
        session.onEvent?(.speechStarted)
        session.onEvent?(.delegation(id: "early", text: ""))
        session.onEvent?(.turnDone(role: "assistant", transcript: "Okay."))
        session.onEvent?(.inputTranscript("Check"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(fake.submissions.isEmpty)
        session.onEvent?(.turnDone(role: "user", transcript: "Check the route"))
        session.onEvent?(.delegation(id: "early", text: ""))
        session.onEvent?(.delegation(id: "stale", text: "Check the route"))
        session.onEvent?(.turnDone(role: "user", transcript: "Pass the salt"))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 1)
        XCTAssertTrue(fake.submissions.first?.1.contains("Check the route") == true)
    }

    func testGPTLiveEarlyJobCorrectionReachesItsJobOnceTheWordsArrive() async {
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
        session.onEvent?(.turnDone(role: "user", transcript: "Check the route"))
        session.onEvent?(.delegation(id: "one", text: ""))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 1)
        session.onEvent?(.speechStarted)
        session.onEvent?(.delegation(id: "early", text: "Job 1: change the start to Alex's house"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(fake.redirects.isEmpty)
        session.onEvent?(.turnDone(role: "user", transcript: "Actually, make it from Alex's house"))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 1, "a change, never a second job")
        XCTAssertEqual(fake.redirects.count, 1)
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
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Add parking", number: 1, addition: true))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("And parking too.", number: 1, addition: true))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("And cancel it too.", number: 1, addition: true))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("And stop it too.", number: 1, addition: true))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Actually, cancel it please.", number: 1))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Annule cette tâche.", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("No wait, the door is open", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("Don't cancel that", number: 1))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("Cancel job 2", number: 1))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Wait, make it for Alex.", number: 1))
    }
}
