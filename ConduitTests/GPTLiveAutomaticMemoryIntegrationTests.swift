import Foundation
import XCTest
@testable import Conduit

@MainActor
final class GPTLiveAutomaticMemoryIntegrationTests: XCTestCase {
    @MainActor private final class Harness {
        let session = FakeGPTLiveSessionControl()
        let backend = FakeVoiceJobBackend()
        let supervisor: VoiceBackgroundJobSupervisor
        let controller: GPTLiveConversationController

        init(now: @escaping () -> Date = Date.init, app: AppState? = nil,
             makeSession: (@MainActor ([VoiceResumeTurn]?) -> GPTLiveSessionControlling)? = nil,
             allowed: @escaping @MainActor () -> Bool = { true },
             lookup: @escaping GPTLiveConversationController.AutomaticMemoryLookup) {
            supervisor = VoiceBackgroundJobSupervisor(backend: backend.backend, pollInterval: .seconds(3_600))
            let session = self.session
            controller = GPTLiveConversationController(
                makeSession: makeSession ?? { _ in session },
                availability: { [weak app] in
                    if let app {
                        app.beginGPTLiveMemorySetup()
                        let binding = try XCTUnwrap(GPTLiveAutomaticMemoryBinding(app))
                        let memory = await app.readGPTLiveMemory(binding)
                        XCTAssertTrue(app.applyGPTLiveHostContext(memory: memory, personality: nil, binding: binding))
                    }
                    return .available(model: "gpt-live-1-codex", voice: "cove")
                },
                briefing: { "[rules]" }, supervisor: supervisor,
                memoryLookup: lookup, memoryAllowed: allowed, memoryDebounceSeconds: 0,
                requestPermission: { true }, now: now,
                headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
            )
        }

        var memory: [String] {
            session.appended.filter { $0.channel == .commentary && $0.delegationID == nil }.map(\.text)
        }
    }

    private enum TestWaitError: Error { case expired }

    @MainActor private final class UserQuietWait {
        private(set) var pending: [CheckedContinuation<Void, Error>] = []

        func wait() async throws {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { reply.resume(throwing: CancellationError()) }
                else { pending.append(reply) }
            }
        }

        func releaseNext() {
            guard !pending.isEmpty else { return XCTFail("No user quiet timer is waiting") }
            pending.removeFirst().resume()
        }

        func finish() {
            let remaining = pending
            pending.removeAll()
            remaining.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    private func makeGACall(endPhrases: [String] = [], lookup: @escaping GPTLiveConversationController.AutomaticMemoryLookup)
        -> (controller: GPTLiveConversationController, peer: FakeGPTLivePeer, quiet: UserQuietWait) {
        let client = FakeGPTLiveClient()
        client.answerResult = .success(GPTLiveSessionAnswer(sessionID: "ga", sdp: "v=0 answer", gaEvents: true))
        let peer = FakeGPTLivePeer()
        let quiet = UserQuietWait()
        let session = GPTLiveSession(client: client, makePeer: { peer }, waitForUserQuiet: { try await quiet.wait() })
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in session }, availability: { try await client.availability() },
            briefing: { "[rules]" }, supervisor: supervisor,
            memoryLookup: lookup, memoryAllowed: { true }, memoryDebounceSeconds: 0,
            requestPermission: { true }, endConversationPhrases: { endPhrases },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        return (controller, peer, quiet)
    }

    private func settle(until done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done(), ContinuousClock.now < deadline { await Task.yield() }
        guard done() else {
            XCTFail("The scripted asynchronous operation did not settle", file: file, line: line)
            throw TestWaitError.expired
        }
    }

    private func drain() async {
        for _ in 0..<100 { await Task.yield() }
    }

    func testBothTranscriptDialectsTriggerWithoutDelegationAndNeverAtStartup() async throws {
        let events: [[String: Any]] = [
            ["type": "input_transcript.added", "item": ["text": "Am I allergic to peanuts?"]],
            ["type": "session.input_transcript.delta", "delta": "Am I allergic to peanuts?"],
        ]
        for wire in events {
            var queries: [String] = []
            let h = Harness { query, budget, _, _ in
                queries.append(query)
                XCTAssertLessThan(budget, GPTLiveProtocol.contextAppendMaxBytes)
                return "I am allergic to peanuts, but peanut oil is unassessed."
            }
            await h.controller.start()
            XCTAssertTrue(queries.isEmpty)
            h.session.becomeReady()
            await drain()
            XCTAssertTrue(queries.isEmpty, "Opening a call must not run a generic recall")
            let data = try JSONSerialization.data(withJSONObject: wire)
            let event = try XCTUnwrap(GPTLiveProtocol.decode(String(decoding: data, as: UTF8.self)))
            h.session.onEvent?(event)
            h.session.onEvent?(.turnDone(role: "user", transcript: ""))
            try await settle { queries.count == 1 && h.memory.count == 1 }
            XCTAssertEqual(queries, ["Am I allergic to peanuts?"])
            let memory = try XCTUnwrap(h.memory.first)
            XCTAssertTrue(memory.contains("peanut oil is unassessed"))
            for dialect in [GPTLiveProtocol.Dialect.ga, .frameless] {
                let messages = GPTLiveProtocol.contextAppendMessages(memory, channel: .commentary, dialect: dialect)
                XCTAssertEqual(messages.count, 1, "A memory result must never become a partial multi-message send")
            }
            XCTAssertTrue(h.backend.submissions.isEmpty, "Automatic recall is not a Hermes agent job")
            h.controller.stop()
        }
    }

    func testInterleavedAssistantSpeechDoesNotSplitTheUserRecallQuery() async throws {
        var queries: [String] = []
        let (controller, peer, quiet) = makeGACall { query, _, _, _ in
            queries.append(query)
            return "I am allergic to peanuts."
        }
        await controller.start()
        defer { controller.stop(); quiet.finish() }
        try await settle { !peer.acceptedAnswers.isEmpty }
        peer.deliver(["type": "session.started"])
        peer.deliver(["type": "session.input_transcript.delta", "delta": "Am I aller"])
        try await settle { quiet.pending.count == 1 }
        peer.deliver(["type": "session.output_transcript.delta", "delta": "Let me check."])
        await drain()
        XCTAssertTrue(queries.isEmpty, "GA assistant speech must not search a user prefix")
        peer.deliver(["type": "session.input_transcript.delta", "delta": "gic to peanuts?"])
        try await settle { quiet.pending.count == 2 }
        quiet.releaseNext()
        await drain()
        XCTAssertTrue(queries.isEmpty, "The cancelled quiet timer must not finish the newer revision")
        quiet.releaseNext()
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries, ["Am I allergic to peanuts?"])
    }

    /// Issue 5431: an API-key handoff on "Hang up" waits for the rest of it.
    func testGAHandoffOnAHangUpWaitsForTheWholeTurn() async throws {
        for (rest, ends) in [(" the laundry, remind me at five.", false), (".", true)] {
            let (controller, peer, quiet) = makeGACall(endPhrases: ["goodbye"]) { _, _, _, _ in "" }
            await controller.start()
            defer { controller.stop(); quiet.finish() }
            try await settle { !peer.acceptedAnswers.isEmpty }
            peer.deliver(["type": "session.started"])
            peer.deliver(["type": "session.input_transcript.delta", "delta": "Hang up"])
            try await settle { quiet.pending.count == 1 }
            peer.deliver(["type": "session.delegation.created", "delegation": ["id": "del_1", "target": "client"]])
            await drain()
            XCTAssertNotEqual(controller.phase, .ending, "the words may go on")
            peer.deliver(["type": "session.input_transcript.delta", "delta": rest])
            try await settle { quiet.pending.count == 2 }
            quiet.releaseNext()
            quiet.releaseNext()
            if ends { try await settle { controller.phase == .ending } }
            await drain()
            XCTAssertEqual(controller.phase == .ending, ends, rest)
        }
    }

    func testInterruptedGAReadBackStaysLocal() async throws {
        var queries: [String] = []
        let (controller, peer, quiet) = makeGACall { query, _, _, _ in
            queries.append(query)
            return ""
        }
        await controller.start()
        defer { controller.stop(); quiet.finish() }
        try await settle { !peer.acceptedAnswers.isEmpty }
        peer.deliver(["type": "session.started"])
        peer.deliver(["type": "session.input_transcript.delta", "delta": "Could you read"])
        try await settle { quiet.pending.count == 1 }
        peer.deliver(["type": "session.output_transcript.delta", "delta": "Of course."])
        peer.deliver(["type": "session.input_transcript.delta", "delta": " the last reply?"])
        try await settle { quiet.pending.count == 2 }
        quiet.releaseNext()
        quiet.releaseNext()
        try await settle { controller.finishedTurn?.text == "Could you read the last reply?" }
        // A subsequent real question can still use the first lookup slot.
        peer.deliver(["type": "turn.done", "turn": ["role": "user", "transcript": "What is my email?"]])
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries, ["What is my email?"])
    }

    func testFinalTranscriptReplacesTheAccumulatedFragments() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "I am allergic to peanuts." }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        h.session.onEvent?(.inputTranscript("Am I allergic to pears?"))
        h.session.onEvent?(.turnDone(role: "user", transcript: "Am I allergic to peanuts?"))
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries, ["Am I allergic to peanuts?"])
    }

    func testAskFirstSpeechSkipsRecallWithoutSuppressingOrdinaryQuestions() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "" }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        for control in ["Hermes, could you please ask me first?", "check with me before sending things to Hermes",
                        "Check with me before you send anything", "Check with me before forwarding anything to Hermes",
                        "Stop asking me before sending to Hermes", "Check with me before sharing my medical notes with Hermes",
                        "Send directly to Hermes",
                        "stop checking", "Would you please stop asking me?", "send directly", "Mode: ask first",
                        "Hey Hermes, ask me first", "Okay, so stop asking me",
                        "Stop asking me before sending things to Hermes"] {
            h.session.onEvent?(.turnDone(role: "user", transcript: control))
            await drain()
            XCTAssertTrue(queries.isEmpty)
        }
        let question = "What did I say that upset him?"
        h.session.onEvent?(.turnDone(role: "user", transcript: question))
        try await settle { !queries.isEmpty }
        XCTAssertEqual(queries, [question])
    }

    func testALeadInAloneDoesNotKeepAQuestionOutOfRecall() async throws {
        for question in ["So, what did I say that upset him?", "Stop checking the weather every morning",
                         "Well, check with me before my appointment: what medications am I allergic to?",
                         "So, send directly to my doctor: what medications am I allergic to?"] {
            var queries: [String] = []
            let h = Harness { query, _, _, _ in queries.append(query); return "" }
            await h.controller.start()
            defer { h.controller.stop() }
            h.session.becomeReady()
            h.session.onEvent?(.turnDone(role: "user", transcript: question))
            try await settle { !queries.isEmpty }
            XCTAssertEqual(queries, [question])
        }
    }

    func testReadBackWaitsForClassificationAndStaysOutOfMemoryRecall() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "" }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        h.session.onEvent?(.inputTranscript("Could you read"))
        await drain()
        XCTAssertTrue(queries.isEmpty, "An incomplete read-back stays local")
        h.session.onEvent?(.inputTranscript(" the last reply?"))
        h.session.onEvent?(.turnDone(role: "user", transcript: "Could you read the last reply?"))
        await drain()
        XCTAssertTrue(queries.isEmpty, "A recognized read-back stays local")
        h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries, ["What is my email?"])
    }

    func testStreamedWordsPastTheCapAreNeverRecalledAndTheNextTurnStillIs() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "I am allergic to peanuts." }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        let piece = String(repeating: "peanut ", count: 50)
        for _ in 0..<((GPTLiveMemoryCoordinator.maximumRawQueryScalars / piece.unicodeScalars.count) + 2) {
            h.session.onEvent?(.inputTranscript(piece))
        }
        h.session.onEvent?(.turnDone(role: "user", transcript: ""))
        await drain()
        XCTAssertTrue(queries.isEmpty, "A turn past the cap is never searched, not even a prefix of it")
        XCTAssertTrue(h.memory.isEmpty)
        h.session.onEvent?(.turnDone(role: "user", transcript: "Am I allergic to peanuts?"))
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries, ["Am I allergic to peanuts?"])
    }

    func testFinalOnlyUserTurnIsRecalledWithoutAssistantOrDelegation() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "我的邮箱是 owner@example.com。" }
        await h.controller.start()
        h.session.becomeReady()
        h.session.onEvent?(.turnDone(role: "user", transcript: "我的邮箱是什么？"))
        try await settle { queries.count == 1 && h.memory.count == 1 }
        XCTAssertEqual(queries, ["我的邮箱是什么？"])
        h.controller.stop()
    }

    func testMemoryDisabledNeverCallsBackendAndWithdrawalDropsPendingResult() async throws {
        var allowed = false
        var requests = 0
        var answer: CheckedContinuation<String, Error>?
        let h = Harness(allowed: { allowed }) { _, _, _, _ in
            requests += 1
            return try await withCheckedThrowingContinuation { answer = $0 }
        }
        await h.controller.start()
        defer {
            h.controller.stop()
            answer?.resume(throwing: CancellationError())
        }
        h.session.becomeReady()
        h.session.onEvent?(.turnDone(role: "user", transcript: "What do you remember?"))
        await drain()
        XCTAssertEqual(requests, 0)
        allowed = true
        h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { answer != nil }
        allowed = false
        answer?.resume(returning: "PRIVATE_PENDING_EMAIL")
        answer = nil
        try await settle { !h.controller.automaticMemoryLookupInProgressForTesting }
        XCTAssertTrue(h.memory.isEmpty)
    }

    /// Memory turned off and back on with no user turn between (issue 4179):
    /// the follow-up names no turn queued before the toggle.
    func testTurningMemoryOffMidCallDropsTheQueuedTurnReference() async throws {
        var turns: [GPTLiveMemoryTurn] = []
        let h = Harness { _, _, turn, _ in turns.append(turn); return "owner@example.com" }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { turns.count == 1 && h.memory.count == 1 }
        XCTAssertNil(turns[0].previousRevision)

        h.controller.invalidateAutomaticMemory()
        h.session.onEvent?(.turnDone(role: "user", transcript: "And my phone number?"))
        try await settle { turns.count == 2 }
        XCTAssertNil(turns[1].previousRevision, "The turn queued before the toggle is no reference")
        XCTAssertNotEqual(turns[1].callID, turns[0].callID)
    }

    /// Controller-only reference reset with the test permission held open.
    /// A real Settings revocation additionally closes the call binding.
    func testReferenceResetKeepsLocalWordsButDiscardsEarlierRecallFragments() async throws {
        var queries: [String] = []
        let h = Harness { query, _, _, _ in queries.append(query); return "owner@example.com" }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        h.session.onEvent?(.inputTranscript("Before I forget,"))
        h.controller.invalidateAutomaticMemory()
        h.session.onEvent?(.inputTranscript(" what is my email?"))
        h.session.onEvent?(.turnDone(role: "user", transcript: ""))
        try await settle { queries.count == 1 }
        XCTAssertEqual(queries.map { $0.trimmingCharacters(in: .whitespaces) }, ["what is my email?"])
        XCTAssertEqual(h.controller.transcript.filter { $0.speaker == .user }.map(\.text), ["Before I forget, what is my email?"])
    }

    private func withSettingsCall(now: @escaping () -> Date = Date.init,
                                  run: (AppState, Harness, HeldDashboardRequests) async throws -> Void) async throws {
        let oldConsent = LiveVoiceProviderConsent.isGranted(.gptLive)
        LiveVoiceProviderConsent.setGranted(true, for: .gptLive)
        defer { LiveVoiceProviderConsent.setGranted(oldConsent, for: .gptLive) }
        let held = HeldDashboardRequests(baseURL: "https://example.com")
        defer { held.shutdown() }
        let app = AppState(defaults: makeScratchDefaults("GPTMemoryProfileToggle"), loadSavedConnection: false)
        app.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        app.isConnected = true
        app.installVoiceCapabilityStateForTesting(
            bridge: held.bridge,
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false,
                                              supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false, transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        app.activeProfile = "work"
        app.setGPTLiveMemoryEnabled(false)
        // Fake only the audio session. Use the production call binding, gate,
        // host context client and outbound recall transport.
        let h = Harness(now: now, app: app, allowed: { [weak app] in app?.gptLiveMayRecall == true }, lookup: app.gptLiveMemoryLookup)
        _ = app.gptLiveController
        app.gptLiveController = h.controller
        app.liveCallProfile = app.activeProfile
        app.showGPTLiveSheet = true
        app.beginGPTLiveMemoryCall()
        try await run(app, h, held)
    }

    func testRevokeDuringCookieWaitRebuildsOnlyTheUnsentOffer() async throws {
        try await withSettingsCall { app, _, held in
            app.setGPTLiveMemoryEnabled(true)
            app.beginGPTLiveMemoryCall()
            let binding = try XCTUnwrap(GPTLiveAutomaticMemoryBinding(app))
            let memory = GeminiLiveMemoryContext(text: "PRIVATE_QUEUED_FACT", canRecall: true)
            XCTAssertTrue(app.applyGPTLiveHostContext(memory: memory, personality: nil, binding: binding))
            XCTAssertTrue(app.gptLiveBriefing().contains("PRIVATE_QUEUED_FACT"))
            held.bridge.webKitCookiesForTesting = { [weak app, weak held] _ in
                held?.bridge.webKitCookiesForTesting = { _ in [] }
                app?.setGPTLiveMemoryEnabled(false)
                app?.setGPTLiveMemoryEnabled(true)
                return []
            }
            let peer = FakeGPTLivePeer()
            let session = GPTLiveSession(client: app.gptLiveClient, currentBriefing: { app.currentGPTLiveBriefing },
                                         makePeer: { peer })
            var steps: [String] = []
            session.onTrace = { steps.append($0) }
            session.start()
            defer { session.stop() }
            try await held.waitForRequests(1)
            let data = try XCTUnwrap(held.sent.first?.body)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let briefing = try XCTUnwrap(body["briefing"] as? String)
            XCTAssertFalse(briefing.contains("PRIVATE_QUEUED_FACT"))
            XCTAssertTrue(briefing.contains(GPTLiveConversationController.jobApprovalRule))
            XCTAssertTrue(briefing.hasSuffix(LiveVoiceLanguage.rule(language: LiveVoiceLanguage.current)))
            // The trace names the one that went, after the one that didn't.
            XCTAssertEqual(steps.count, 3)
            XCTAssertEqual(steps.first?.contains("memory yes"), true)
            XCTAssertEqual(steps.dropFirst().first, "Session request not sent: the briefing changed while it waited")
            XCTAssertEqual(steps.last, GPTLiveSession.requestStep(briefing: briefing, greeting: nil, callOpening: false, historyItems: 0))
            XCTAssertEqual(steps.last?.contains("memory no"), true)
            XCTAssertFalse(steps.joined().contains("PRIVATE_QUEUED_FACT"))
            try await held.answer(["ok": true, "auth": GPTLiveBilling.subscription.rawValue,
                                   "transport": ["type": "webrtc", "sdp": "v=0 answer"]],
                                  toPathEnding: GPTLiveClient.sessionPath)
            try await settle { !peer.acceptedAnswers.isEmpty }
            XCTAssertEqual(held.sent.count, 1)
        }
    }

    /// The chat socket drops while the offer waits for cookies: its bridge
    /// still goes, so the offer does, once. A sign-out meanwhile sends none.
    func testAnOfferWaitingForCookiesSurvivesASocketDropButNotASignOut() async throws {
        for signsOut in [false, true] {
            try await withSettingsCall { app, _, held in
                var waited = false
                held.bridge.webKitCookiesForTesting = { [weak app, weak held] _ in
                    held?.bridge.webKitCookiesForTesting = { _ in [] }
                    app?.isConnected = false
                    if signsOut { app?.dashboardTicketBridge = nil }
                    waited = true
                    return []
                }
                let peer = FakeGPTLivePeer()
                let session = GPTLiveSession(client: app.gptLiveClient, currentBriefing: { app.currentGPTLiveBriefing },
                                             makePeer: { peer })
                session.start()
                defer { session.stop() }
                try await settle { waited }
                if signsOut {
                    try await settle { if case .failed = session.state { return true }; return false }
                    XCTAssertTrue(held.sent.isEmpty)
                } else {
                    try await held.waitForRequests(1)
                    try await held.answer(["ok": true, "auth": GPTLiveBilling.subscription.rawValue,
                                           "transport": ["type": "webrtc", "sdp": "v=0 answer"]],
                                          toPathEnding: GPTLiveClient.sessionPath)
                    try await settle { !peer.acceptedAnswers.isEmpty }
                    XCTAssertEqual(held.sent.count, 1)
                }
            }
        }
    }

    func testManualResumeSeedsHistoryButRecallsOnlyNewCapture() async throws {
        for ga in [false, true] { try await checkManualResume(ga: ga) }
    }

    private func checkManualResume(ga: Bool) async throws {
        try await withSettingsCall { app, _, held in
            let client = FakeGPTLiveClient()
            client.answerResult = .success(GPTLiveSessionAnswer(sessionID: "resume", sdp: "v=0 answer", gaEvents: ga))
            let old = FakeGPTLivePeer()
            let peer = FakeGPTLivePeer()
            var peers = [old, peer]
            let h = Harness(app: app, makeSession: { [weak app] _ in
                GPTLiveSession(client: client, history: app?.liveVoiceResumeContext?.gptLiveHistory ?? [],
                               makePeer: { peers.removeFirst() })
            }, allowed: { [weak app] in app?.gptLiveMayRecall == true }, lookup: app.gptLiveMemoryLookup)
            app.gptLiveController = h.controller
            await h.controller.start()
            try await settle { !old.acceptedAnswers.isEmpty }
            old.deliver(["type": "session.started"])
            let stale = try XCTUnwrap(old.onMessage)
            h.controller.stop()
            app.setGPTLiveMemoryEnabled(true)
            app.pendingVoiceResume = ("saved", VoiceResumeContext(summary: nil, recent: [
                VoiceResumeTurn(speaker: .user, text: "What was my old address?")
            ]))
            app.beginVoiceCallRecording(engine: .gptLive)
            defer { h.controller.stop() }
            let start = Task { @MainActor in await h.controller.start() }
            try await held.answer(["ok": true, "available": true, "recall": true],
                                  toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            await start.value
            try await settle { !peer.acceptedAnswers.isEmpty }
            peer.deliver(["type": "session.started"])
            XCTAssertEqual(client.histories.last?.count, 1)
            stale(#"{"type":"turn.done","turn":{"role":"user","transcript":"What is my old phone number?"}}"#)
            await drain()
            XCTAssertTrue(h.controller.transcript.isEmpty)
            XCTAssertFalse(held.sent.contains { $0.path == GeminiLiveTokenClient.memoryRecallPath })
            if ga {
                peer.deliver(["type": "session.input_transcript.delta", "delta": "What is my favorite color?"])
            } else {
                peer.deliver(["type": "input_transcript.added", "item": ["text": "What is my favorite color?"]])
            }
            peer.deliver(["type": "turn.done", "turn": ["role": "user", "transcript": "What is my favorite color?"]])
            try await held.answer(["ok": true, "available": true, "results": "Green"],
                                  toPathEnding: GeminiLiveTokenClient.memoryRecallPath)
            let post = try XCTUnwrap(held.sent.last { $0.path == GeminiLiveTokenClient.memoryRecallPath }?.body)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post) as? [String: Any])
            XCTAssertEqual(body["query"] as? String, "What is my favorite color?")
            XCTAssertEqual(held.sent.filter { $0.path == GeminiLiveTokenClient.memoryRecallPath }.count, 1)
        }
    }

    func testSettingsOptInDoesNotRecallMultipleBufferedTurnsOrCorrections() async throws {
        try await withSettingsCall { app, h, held in
            await h.controller.start()
            defer { h.controller.stop() }
            h.session.becomeReady()
            app.setGPTLiveMemoryEnabled(true)
            XCTAssertFalse(app.gptLiveMayRecall)
            // No timestamp ties any of these events to capture after the tap.
            h.session.onEvent?(.turnDone(role: "user", transcript: "  "))
            h.session.onEvent?(.speechStarted)
            h.session.onEvent?(.inputTranscript("What is my old address?"))
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my old address?"))
            await drain()
            XCTAssertFalse(held.sent.contains { $0.path == GeminiLiveTokenClient.memoryRecallPath })
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my previous home address?"))
            await drain()
            XCTAssertFalse(held.sent.contains { $0.path == GeminiLiveTokenClient.memoryRecallPath })
            h.session.onEvent?(.inputTranscript("What is my email address?"))
            h.session.onEvent?(.turnDone(role: "user", transcript: ""))
            await drain()
            XCTAssertFalse(held.sent.contains { $0.path == GeminiLiveTokenClient.memoryRecallPath })
        }
    }

    private func completeStartup(_ app: AppState, _ h: Harness, _ held: HeldDashboardRequests) async throws {
        app.beginGPTLiveMemoryCall()
        let start = Task { @MainActor in await h.controller.start() }
        try await held.answer(["ok": true, "available": true, "recall": true, "context": "startup only",
                               "voice_recall_timeout_ms": 1500], toPathEnding: GeminiLiveTokenClient.memoryContextPath)
        await start.value
        h.session.becomeReady()
    }

    func testReenableCannotRestoreSuspendedStartupFactsOrRecall() async throws {
        try await withSettingsCall { app, h, held in
            app.setGPTLiveMemoryEnabled(true)
            app.beginGPTLiveMemoryCall()
            let start = Task { @MainActor in await h.controller.start() }
            defer { h.controller.stop() }
            try await held.waitForRequests(1)
            app.setGPTLiveMemoryEnabled(false)
            app.setGPTLiveMemoryEnabled(true)
            try await held.answer(["ok": true, "available": true, "recall": true, "context": "private startup"],
                                  toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            await start.value
            h.session.becomeReady()
            XCTAssertFalse(app.gptLiveMayRecall)
            XCTAssertNil(app.gptLiveMemoryContext)
            XCTAssertFalse(app.gptLiveBriefing().contains("private startup"))
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email address?"))
            await drain()
            XCTAssertEqual(held.sent.count, 1)
        }
    }

    func testAmbiguousFinalReleasesEarlierJobOnceWithoutRecall() async throws {
        var current = Date(timeIntervalSince1970: 1_000)
        try await withSettingsCall(now: { current }) { app, h, held in
            h.session.briefingApplied = true
            _ = await h.supervisor.startJob(instructions: "check the server")
            h.supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "All green.", reasoning: nil))
            await h.controller.start()
            defer { h.controller.stop() }
            h.session.becomeReady()
            let notices = { h.session.speakable.filter { $0.text.contains("All green.") }.count }
            for final in ["", "   ", "What was my previous address?"] {
                app.setGPTLiveMemoryEnabled(false)
                h.session.onEvent?(.speechStarted)
                app.setGPTLiveMemoryEnabled(true)
                XCTAssertFalse(app.gptLiveMayRecall)
                h.session.onEvent?(.turnDone(role: "user", transcript: final))
                current += 10
                h.controller.flushPendingContextIfIdle()
                await drain()
                XCTAssertEqual(notices(), final.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : 1)
                XCTAssertFalse(held.sent.contains { $0.path == GeminiLiveTokenClient.memoryRecallPath })
            }
            current += 10
            h.controller.flushPendingContextIfIdle()
            XCTAssertEqual(notices(), 1)
        }
    }

    func testEnablingMemoryThroughSettingsMidTurnExcludesEarlierWords() async throws {
        try await withSettingsCall { app, h, held in
            await h.controller.start()
            defer { h.controller.stop() }
            h.session.becomeReady()
            h.session.onEvent?(.inputTranscript("Before I forget,"))
            app.setGPTLiveMemoryEnabled(true)
            h.session.onEvent?(.inputTranscript(" what is my email?"))
            h.session.onEvent?(.turnDone(role: "user", transcript: "Before I forget, what is my email?"))
            XCTAssertEqual(h.controller.transcript.filter { $0.speaker == .user }.map(\.text),
                           ["Before I forget, what is my email?"])
            let overflow = String(repeating: "a", count: GPTLiveMemoryCoordinator.maximumRawQueryScalars + 1)
            h.session.onEvent?(.inputTranscript(overflow))
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my phone number?"))
            h.session.onStateChange?(.dropped)
            try await settle { h.session.started == 2 }
            h.session.becomeReady()
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my old address?"))
            await drain()
            XCTAssertFalse(app.gptLiveMayRecall)
            XCTAssertTrue(held.sent.isEmpty, "Neither discovery nor recall starts on rejoin")

            // Retry re-enters availability without opening a new recording.
            h.controller.stop()
            await h.controller.start()
            h.session.becomeReady()
            XCTAssertFalse(app.gptLiveMayRecall)
            XCTAssertTrue(held.sent.isEmpty)
            h.controller.stop()
            try await completeStartup(app, h, held)
            XCTAssertTrue(app.gptLiveMayRecall)
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my favorite color?"))
            try await held.waitForRequests(2)
            let request = try XCTUnwrap(held.sent.last)
            XCTAssertEqual(request.method, "POST")
            XCTAssertTrue(request.query?.contains("profile=work") == true)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
            XCTAssertEqual(body["query"] as? String, "What is my favorite color?")
            XCTAssertEqual(body["timeout_ms"] as? Int, 1500)
            app.setGPTLiveMemoryEnabled(false)
            XCTAssertFalse(app.gptLiveMayRecall)
            XCTAssertNil(app.gptLiveMemoryContext)
            app.setGPTLiveMemoryEnabled(true)
            try await held.answer(["ok": true, "available": true, "results": "PRIVATE_LATE_RESULT"],
                                  toPathEnding: GeminiLiveTokenClient.memoryRecallPath)
            try await settle { !h.controller.automaticMemoryLookupInProgressForTesting }
            XCTAssertFalse(h.memory.contains { $0.contains("PRIVATE_LATE_RESULT") })
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email address?"))
            h.session.onStateChange?(.dropped)
            try await settle { h.session.started == 5 }
            h.session.becomeReady()
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my home address?"))
            await drain()
            XCTAssertFalse(app.gptLiveMayRecall)
            XCTAssertNil(app.gptLiveMemoryContext)
            XCTAssertFalse(h.memory.contains { $0.contains("PRIVATE_LATE_RESULT") })
            XCTAssertEqual(held.sent.count, 2)

            h.controller.stop()
            try await completeStartup(app, h, held)
            XCTAssertTrue(app.gptLiveMayRecall)
            h.session.onEvent?(.turnDone(role: "user", transcript: "What is my office address?"))
            try await held.answer(["ok": true, "available": true, "results": "Oak Street"],
                                  toPathEnding: GeminiLiveTokenClient.memoryRecallPath)
            try await settle { h.memory.contains { $0.contains("Oak Street") } }
            XCTAssertEqual(held.sent.filter { $0.path == GeminiLiveTokenClient.memoryRecallPath }.count, 2)
        }
    }

    /// The control: without the toggle the follow-up carries the turn before it.
    func testAFollowUpCarriesTheTurnQueuedBeforeIt() async throws {
        var turns: [GPTLiveMemoryTurn] = []
        let h = Harness { _, _, turn, _ in turns.append(turn); return "owner@example.com" }
        await h.controller.start()
        defer { h.controller.stop() }
        h.session.becomeReady()
        h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { turns.count == 1 && h.memory.count == 1 }
        h.session.onEvent?(.turnDone(role: "user", transcript: "And my phone number?"))
        try await settle { turns.count == 2 }
        XCTAssertEqual(turns[1].previousRevision, turns[0].revision)
        XCTAssertEqual(turns[1].callID, turns[0].callID)
    }

    func testHangupAndReplacedSessionNeverReceiveAnOldLookup() async throws {
        var answer: CheckedContinuation<String, Error>?
        var sessions: [FakeGPTLiveSessionControl] = []
        let backend = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: backend.backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in let session = FakeGPTLiveSessionControl(); sessions.append(session); return session },
            availability: { .available(model: "gpt-live-1-codex", voice: "cove") },
            briefing: { "[rules]" }, supervisor: supervisor,
            memoryLookup: { _, _, _, _ in try await withCheckedThrowingContinuation { answer = $0 } },
            memoryAllowed: { true }, memoryDebounceSeconds: 0,
            requestPermission: { true }, headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        await controller.start()
        defer {
            controller.stop()
            answer?.resume(throwing: CancellationError())
        }
        let first = try XCTUnwrap(sessions.first)
        first.becomeReady()
        first.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { answer != nil }
        controller.stop()
        await controller.start()
        let replacement = try XCTUnwrap(sessions.dropFirst().first)
        replacement.becomeReady()
        answer?.resume(returning: "PRIVATE_OLD_CALL_EMAIL")
        answer = nil
        try await settle { !controller.automaticMemoryLookupInProgressForTesting }
        XCTAssertFalse(sessions.flatMap(\.appended).contains { $0.text.contains("PRIVATE_OLD_CALL_EMAIL") })
    }

    func testControllerConnectingTransitionRetiresItsOldMemoryGeneration() async throws {
        var answer: CheckedContinuation<String, Error>?
        var requests = 0
        let h = Harness { _, _, _, _ in
            requests += 1
            return try await withCheckedThrowingContinuation { answer = $0 }
        }
        await h.controller.start()
        defer {
            h.controller.stop()
            answer?.resume(throwing: CancellationError())
        }
        h.session.becomeReady()
        h.session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { answer != nil }
        h.session.isReady = false
        h.session.onStateChange?(.connecting)
        h.session.becomeReady()
        answer?.resume(returning: "PRIVATE_PRE_RECONNECT_EMAIL")
        answer = nil
        try await settle { !h.controller.automaticMemoryLookupInProgressForTesting }
        XCTAssertEqual(requests, 1, "A reconnect is not a new generic recall")
        XCTAssertTrue(h.memory.isEmpty)
    }

    func testMemoryRecallClientPinsProfileAndPreservesTheEntireBoundedResult() async throws {
        var reads: [(path: String, body: [String: Any], timeout: Int)] = []
        let result = "我对花生过敏。\n但是花生油仍未确认。"
        let client = GeminiLiveTokenClient(profile: { "bot-profile" }) { path, method, body, timeout in
            XCTAssertEqual(method, "POST")
            reads.append((path, body ?? [:], timeout))
            return ["ok": true, "available": true, "results": result]
        }
        let turn = GPTLiveMemoryTurn(callID: UUID(), turnID: UUID(), revision: 4, previousRevision: 2)
        let received = try await client.recallMemory(query: "我对什么过敏？", maxUTF8Bytes: 400, turn: turn)
        let scope = try XCTUnwrap(reads.first?.body["voice_turn"] as? [String: Any])
        XCTAssertEqual(scope["call_id"] as? String, turn.callID.uuidString.lowercased())
        XCTAssertEqual(scope["turn_id"] as? String, turn.turnID.uuidString.lowercased())
        XCTAssertEqual(scope["revision"] as? UInt64, 4)
        XCTAssertEqual(scope["previous_revision"] as? UInt64, 2)
        XCTAssertEqual(received, result, "A multiline condition must not be trimmed or split")
        XCTAssertTrue(reads[0].path.contains("profile=bot-profile"))
        XCTAssertEqual(reads[0].body["max_utf8_bytes"] as? Int, 400)
        XCTAssertEqual(reads[0].body["timeout_ms"] as? Int, 750)
        XCTAssertEqual(reads[0].timeout, 2_000)
    }

    func testMemoryContextCarriesTheHostBudgetAndBoundedRecallSendsIt() async throws {
        let configured = GeminiLiveTokenClient.memoryContext(from: [
            "ok": true, "available": true, "recall": true, "context": "notes",
            "voice_recall_timeout_ms": 1_800,
        ])
        XCTAssertEqual(configured?.automaticRecallTimeoutMilliseconds, 1_800)
        let older = GeminiLiveTokenClient.memoryContext(from: [
            "ok": true, "available": true, "recall": true, "context": "notes",
        ])
        XCTAssertEqual(older?.automaticRecallTimeoutMilliseconds, 750, "an older host keeps its 750 ms budget")
        let badValues: [Any] = [99, 2_001, "1_500"]
        for bad in badValues {
            let rejected = GeminiLiveTokenClient.memoryContext(from: [
                "ok": true, "available": true, "recall": true, "context": "notes",
                "voice_recall_timeout_ms": bad,
            ])
            XCTAssertEqual(rejected?.automaticRecallTimeoutMilliseconds, 750)
        }

        var reads: [(body: [String: Any], timeout: Int)] = []
        let client = GeminiLiveTokenClient { _, _, body, timeout in
            reads.append((body ?? [:], timeout))
            return ["ok": true, "available": true, "results": "fact"]
        }
        _ = try await client.recallMemory(query: "q", maxUTF8Bytes: 400, providerTimeoutMilliseconds: 1_800)
        XCTAssertEqual(reads[0].body["timeout_ms"] as? Int, 1_800)
        XCTAssertEqual(reads[0].timeout, 2_050, "the transport waits past the configured provider budget")

        do {
            _ = try await client.recallMemory(query: "q", maxUTF8Bytes: 400, providerTimeoutMilliseconds: 2_001)
            XCTFail("A budget above the supported ceiling must be refused")
        } catch is GeminiLiveMemoryError { }
    }

    func testAppStateWiresTheConfiguredBudgetIntoTheLookupAndCeiling() {
        let app = AppState(defaults: makeScratchDefaults("GPTMemoryBudgetWiring"), loadSavedConnection: false)
        XCTAssertEqual(app.gptLiveAutomaticMemoryTimeoutMilliseconds, 750)
        XCTAssertEqual(app.gptLiveAutomaticMemoryLookupTimeoutSeconds, 1.5, accuracy: 0.0001)
        app.gptLiveMemoryContext = GeminiLiveMemoryContext(
            text: "", canRecall: true, automaticRecallTimeoutMilliseconds: 1_800)
        XCTAssertEqual(app.gptLiveAutomaticMemoryTimeoutMilliseconds, 1_800)
        XCTAssertEqual(app.gptLiveAutomaticMemoryLookupTimeoutSeconds, 2.3, accuracy: 0.0001,
                       "the ceiling must outlast the 1800 ms budget plus its 250 ms transport grace")
        app.gptLiveMemoryContext = GeminiLiveMemoryContext(
            text: "", canRecall: true, automaticRecallTimeoutMilliseconds: 2_000)
        XCTAssertEqual(app.gptLiveAutomaticMemoryTimeoutMilliseconds, 2_000)
        XCTAssertEqual(app.gptLiveAutomaticMemoryLookupTimeoutSeconds, 2.5, accuracy: 0.0001)
    }

    func testOldHostOversizedRecallIsOmittedWholeAndNormalRecallStaysCompatible() async throws {
        let result = "I am allergic to peanuts.\n" + String(repeating: "未确认", count: 100)
        var reads: [(body: [String: Any], timeout: Int)] = []
        let client = GeminiLiveTokenClient { _, _, body, timeout in
            reads.append((body ?? [:], timeout))
            return ["ok": true, "available": true, "results": result]
        }
        let omitted = try await client.recallMemory(query: "peanuts", maxUTF8Bytes: 400)
        XCTAssertEqual(omitted, "", "Omit the entire old answer without treating it as a provider failure")
        let ordinary = try await client.recallMemory(query: "peanuts")
        XCTAssertEqual(ordinary, result)
        XCTAssertEqual(reads[1].body["query"] as? String, "peanuts")
        XCTAssertNil(reads[1].body["max_utf8_bytes"])
        XCTAssertNil(reads[1].body["timeout_ms"])
        XCTAssertNil(reads[1].body["voice_turn"])
        XCTAssertEqual(reads[1].timeout, GeminiLiveTokenClient.memoryRecallTimeoutMilliseconds)
    }

    func testHealthyEmptyRecallDoesNotDelayTheNextMeaningfulLookup() async throws {
        var requests: [String] = []
        let client = GeminiLiveTokenClient { _, _, body, _ in
            requests.append(body?["query"] as? String ?? "")
            if requests.count == 1 {
                return ["ok": true, "available": false, "results": "", "reason": "empty"]
            }
            return ["ok": true, "available": true, "results": "I am allergic to peanuts."]
        }
        var time: TimeInterval = 0
        var delivered: [String] = []
        let coordinator = GPTLiveMemoryCoordinator(
            lookup: { query, budget, turn, _ in try await client.recallMemory(query: query, maxUTF8Bytes: budget, turn: turn) },
            canUseMemory: { true },
            deliver: { delivered.append($0); return true },
            now: { time }, debounceSeconds: 0
        )
        defer { coordinator.end() }
        coordinator.begin()
        coordinator.updateTranscript("Hello", utteranceID: UUID())
        try await settle { coordinator.lastOutcome != nil }
        XCTAssertEqual(coordinator.lastOutcome, .empty)
        XCTAssertTrue(delivered.isEmpty)
        // The ordinary three-second interval has elapsed; a ten-second
        // failure cooldown would incorrectly suppress this second query.
        time = 3
        coordinator.updateTranscript("What am I allergic to?", utteranceID: UUID())
        try await settle { requests.count == 2 && delivered.count == 1 }
        XCTAssertEqual(requests, ["Hello", "What am I allergic to?"])
        XCTAssertEqual(coordinator.lastOutcome, .queued)
    }

    func testBoundedRecallStillRejectsMalformedResponsesAndTransportErrors() async throws {
        let malformed: [[String: Any]] = [
            ["ok": true, "available": false, "results": "Unexpected private text"],
            ["ok": true, "results": ""],
            ["ok": true, "available": false],
            ["ok": false, "available": false, "results": ""],
        ]
        for response in malformed {
            let client = GeminiLiveTokenClient { _, _, _, _ in response }
            do {
                _ = try await client.recallMemory(query: "allergies", maxUTF8Bytes: 400)
                XCTFail("A malformed response must remain a lookup failure")
            } catch is GeminiLiveMemoryError { }
            catch { XCTFail("Unexpected error: \(error)") }
        }
        let client = GeminiLiveTokenClient { _, _, _, _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await client.recallMemory(query: "allergies", maxUTF8Bytes: 400)
            XCTFail("A transport failure must not be hidden as a healthy omission")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testHangupInvalidatesSuspendedHostMemoryAndPersonalityReads() async throws {
        let app = AppState(defaults: makeScratchDefaults("GPTAutomaticMemorySetup"), loadSavedConnection: false)
        app.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        app.isConnected = true
        app.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false,
                                              supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false, transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        app.activeProfile = "workspace"
        app.liveCallProfile = "workspace"
        app.showGPTLiveSheet = true
        app.setGPTLiveMemoryEnabled(true)
        app.setGPTLivePersonalityEnabled(true)
        let binding = try XCTUnwrap(GPTLiveAutomaticMemoryBinding(app))
        var memoryReply: CheckedContinuation<[String: Any], Error>?
        var readPersonality = false
        let client = GeminiLiveTokenClient { path, _, _, _ in
            if path.hasPrefix(GeminiLiveTokenClient.memoryContextPath) {
                return try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        memoryReply = continuation
                    }
                }
            }
            XCTAssertTrue(path.hasPrefix(GeminiLiveTokenClient.personalityPath))
            readPersonality = true
            return ["ok": true, "available": true, "text": "PRIVATE_LATE_PERSONA"]
        }
        let hostReads = Task { @MainActor in
            async let memory = client.memoryContext()
            async let personality = client.personality()
            let (readMemory, readPersona) = await (memory, personality)
            // Use the same commit gate as the controller's availability
            // closure, after real client parsing has completed.
            return app.applyGPTLiveHostContext(memory: readMemory, personality: readPersona, binding: binding)
        }
        defer {
            hostReads.cancel()
            memoryReply?.resume(throwing: CancellationError())
        }
        try await settle { memoryReply != nil && readPersonality }
        XCTAssertTrue(binding.matchesCall(app))
        app.stopGPTLiveConversation()
        XCTAssertTrue(app.callIsConnected, "The dashboard remains connected after this voice hangup")
        XCTAssertEqual(app.voiceCallProfile, "workspace")
        memoryReply?.resume(returning: ["ok": true, "available": true, "recall": true,
                                        "context": "PRIVATE_LATE_MEMORY"])
        memoryReply = nil
        let committed = await hostReads.value
        XCTAssertFalse(committed)
        XCTAssertFalse(binding.matchesCall(app))
        XCTAssertNil(app.gptLiveMemoryContext)
        XCTAssertNil(app.gptLivePersonality)
    }

    func testCallBindingUsesConsentOwnerAndSpeakerInsteadOfTheProfileOnScreen() throws {
        let oldConsent = LiveVoiceProviderConsent.isGranted(.gptLive)
        LiveVoiceProviderConsent.setGranted(true, for: .gptLive)
        defer { LiveVoiceProviderConsent.setGranted(oldConsent, for: .gptLive) }
        let app = AppState(defaults: makeScratchDefaults("GPTAutomaticMemoryBinding"), loadSavedConnection: false)
        app.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        app.isConnected = true
        app.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false,
                                              supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false, transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        app.activeProfile = "workspace"
        app.setGPTLiveMemoryEnabled(true)
        app.liveCallProfile = "workspace"
        app.liveCallSpeaker = "bot"
        app.showGPTLiveSheet = true
        app.gptLiveMemoryContext = GeminiLiveMemoryContext(text: "", canRecall: true)
        let binding = try XCTUnwrap(GPTLiveAutomaticMemoryBinding(app))
        XCTAssertEqual(binding.profile, "workspace")
        XCTAssertEqual(binding.speakerProfile, "bot")
        XCTAssertTrue(binding.mayRecall(app))
        app.activeProfile = "other-profile-on-screen"
        XCTAssertTrue(binding.mayRecall(app), "A UI switch must not move the call's memory source")
        app.liveCallSpeaker = "different-bot"
        XCTAssertFalse(binding.mayRecall(app))
        app.liveCallSpeaker = "bot"
        app.liveCallProfile = "different-consent-owner"
        XCTAssertFalse(binding.mayRecall(app))
        app.liveCallProfile = "workspace"
        let originalDashboard = app.liveCallDashboardID
        app.liveCallDashboardID = UUID()
        XCTAssertFalse(binding.mayRecall(app))
        app.liveCallDashboardID = originalDashboard
        app.isConnected = false
        XCTAssertFalse(binding.mayRecall(app))
        app.isConnected = true
        app.gptLiveMemoryContext = GeminiLiveMemoryContext(text: "", canRecall: false)
        XCTAssertFalse(binding.mayRecall(app))
        app.gptLiveMemoryContext = GeminiLiveMemoryContext(text: "", canRecall: true)
        var preferences = app.loadVoiceProfilePreferences(profile: "workspace")
        preferences.gptLiveMemory = false
        app.saveVoiceProfilePreferences(preferences, profile: "workspace")
        XCTAssertFalse(binding.mayRecall(app))
        preferences.gptLiveMemory = true
        app.saveVoiceProfilePreferences(preferences, profile: "workspace")
        LiveVoiceProviderConsent.setGranted(false, for: .gptLive)
        XCTAssertFalse(binding.mayRecall(app))
        LiveVoiceProviderConsent.setGranted(true, for: .gptLive)
        XCTAssertTrue(binding.mayRecall(app))
        let original = try XCTUnwrap(binding.recallBridge(app))
        let replacement = DashboardTicketBridge(baseURL: "https://example.com")
        app.installDashboardTicketBridgeForTesting(replacement)
        XCTAssertFalse(binding.matchesCall(app), "Late startup reads cannot commit from the old bridge")
        XCTAssertTrue(binding.recallBridge(app) === replacement, "The same call can read through its renewed bridge")
        XCTAssertFalse(binding.recallBridge(app) === original, "An old response fails the request's bridge check")
        app.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: "https://different.example.com"))
        XCTAssertFalse(binding.mayRecall(app), "A URL change cannot carry memory permission to another host")
    }

    /// Issue 4255: turning memory off for the profile on screen must leave
    /// a GPT-Live call running on another profile alone, even when the
    /// switch is the on-screen profile's own preference.
    func testTurningMemoryOffForTheOnScreenProfileLeavesACallOnAnotherProfileAlone() async throws {
        let app = AppState(defaults: makeScratchDefaults("GPTMemoryProfileToggle"), loadSavedConnection: false)
        app.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        app.isConnected = true
        app.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false,
                                              supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false, transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        app.activeProfile = "work"
        let session = FakeGPTLiveSessionControl()
        var turns: [GPTLiveMemoryTurn] = []
        let controller = GPTLiveConversationController(
            makeSession: { _ in session },
            availability: { .available(model: "gpt-live-1-codex", voice: "cove") },
            briefing: { "[rules]" }, supervisor: app.voiceBackgroundJobSupervisor,
            memoryLookup: { _, _, turn, _ in turns.append(turn); return "owner@example.com" },
            memoryAllowed: { true }, memoryDebounceSeconds: 0,
            requestPermission: { true }, headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        _ = app.gptLiveController
        app.gptLiveController = controller
        app.liveCallProfile = "default"
        app.showGPTLiveSheet = true
        XCTAssertEqual(app.callProfileOffScreen, "default")
        app.setGPTLiveMemoryEnabled(true)
        XCTAssertTrue(app.gptLiveMemoryEnabled)
        await controller.start()
        defer { controller.stop() }
        session.becomeReady()
        session.onEvent?(.turnDone(role: "user", transcript: "What is my email?"))
        try await settle { turns.count == 1 }

        app.setGPTLiveMemoryEnabled(false)
        XCTAssertFalse(app.gptLiveMemoryEnabled, "the on-screen profile's setting is still saved")
        session.onEvent?(.turnDone(role: "user", transcript: "And my phone number?"))
        try await settle { turns.count == 2 }
        XCTAssertEqual(turns[1].previousRevision, turns[0].revision,
                       "the call on another profile keeps its queued turn reference")
        XCTAssertEqual(turns[1].callID, turns[0].callID)
    }
}
