import XCTest
@testable import Conduit

@MainActor
final class WatchMemoryConsentTests: XCTestCase {
    private let modes: [LiveVoiceModeName] = [.geminiLive, .qwenLive, .grokLive, .gptLive]

    private func set(_ enabled: Bool, _ mode: LiveVoiceModeName, on app: AppState) {
        switch mode {
        case .geminiLive: app.setGeminiLiveMemoryEnabled(enabled)
        case .qwenLive: app.setQwenLiveMemoryEnabled(enabled)
        case .gptLive: app.setGPTLiveMemoryEnabled(enabled)
        case .grokLive: app.setGrokLiveMemoryEnabled(enabled)
        case .localLive: XCTFail("Local Live has no provider briefing")
        }
    }

    private func fixture(_ mode: LiveVoiceModeName) -> (AppState, HeldDashboardRequests) {
        let held = HeldDashboardRequests(baseURL: "https://example.com")
        held.bridge.webKitCookiesForTesting = { _ in [] }
        let app = AppState(defaults: makeScratchDefaults("WatchMemory-\(UUID())"), loadSavedConnection: false)
        app.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        app.isConnected = true
        app.installVoiceCapabilityStateForTesting(bridge: held.bridge,
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false,
                                               supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false, transcriptionMode: .hermes, appleSpeechAvailability: .ready(localeIdentifier: "en-US"))
        app.activeProfile = "work"
        set(true, mode, on: app)
        return (app, held)
    }

    // Exercise the phone's real prepare functions. Only the dashboard is fake.
    // The Watch reuses the packed setup on every socket, including a rejoin.
    private func replay(_ mode: LiveVoiceModeName, duringSetup: Bool) async throws {
        let (app, held) = fixture(mode)
        defer { held.shutdown() }
        var reads = 0
        held.bridge.loadWithoutPageForTesting = { [weak app] request in
            let url = try XCTUnwrap(request.url)
            var response: [String: Any] = ["ok": true, "available": true, "auth": "subscription"]
            if url.path == GeminiLiveTokenClient.memoryContextPath {
                reads += 1
                if duringSetup, let app {
                    self.set(false, mode, on: app)
                    self.set(true, mode, on: app)
                }
                response["context"] = "SYNTHETIC_WATCH_FACT"
                response["recall"] = true
            } else if url.path.hasSuffix("/token") {
                response["token"] = "test"
                response["model"] = mode == .qwenLive ? "qwen-test" : "gemini-test"
                response["websocket_url"] = "wss://example.com/ws"
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let text: String
        let access: WatchCallMemory?
        let tools: [GeminiLiveProtocol.FunctionDeclaration]
        switch mode {
        case .geminiLive, .qwenLive:
            let plan = try await app.prepareWatchDirectCall(provider: mode == .qwenLive ? .qwen : .gemini, profile: "work")
            access = plan.memory
            text = plan.systemInstruction
            tools = plan.functions
        case .grokLive:
            let plan = try await app.prepareWatchGrokCall(profile: "work")
            access = plan.memory
            text = plan.systemInstruction
            tools = plan.functions
        case .gptLive:
            let plan = try await app.prepareWatchBridgeCall(profile: "work")
            access = plan.memory
            text = plan.briefing
            tools = []
        case .localLive: return XCTFail("Unexpected mode")
        }
        XCTAssertEqual(reads, 1, mode.storageID)
        if !duringSetup {
            let allowed = try XCTUnwrap(access)
            let ticket = try XCTUnwrap(allowed.ticket)
            let note = await allowed.read(ticket: ticket, query: nil)
            XCTAssertTrue(note?.contains("SYNTHETIC_WATCH_FACT") == true)
            XCTAssertEqual(allowed.canRecall, mode != .gptLive)
            set(false, mode, on: app)
            XCTAssertNil(allowed.ticket)
            set(true, mode, on: app)
            let stale = await allowed.read(ticket: ticket, query: nil)
            XCTAssertNil(stale)
        }
        XCTAssertNil(access?.ticket, mode.storageID)
        XCTAssertFalse(tools.contains { $0.name == WatchToolAnswer.recallMemory })
        if mode == .gptLive {
            let start = WatchAudioBridgeWire.start(engine: WatchAudioBridgeWire.gptLive, voice: nil,
                briefing: text, greeting: nil, history: [["role": "user", "text": "REJOIN_CONTROL"]])
            let wire = String(decoding: start, as: UTF8.self)
            XCTAssertTrue(wire.contains("REJOIN_CONTROL"))
            XCTAssertTrue(wire.contains("Language:"))
            XCTAssertFalse(wire.contains("SYNTHETIC_WATCH_FACT"), mode.storageID)
        } else {
            let setup = WatchVoiceWire.DirectSetup(systemInstruction: text, functions: tools)
            let packed = try XCTUnwrap(setup.compressed())
            let replay = try XCTUnwrap(WatchVoiceWire.DirectSetup(compressed: packed.data))
            XCTAssertTrue(replay.systemInstruction.contains("Language:"), mode.storageID)
            XCTAssertTrue(tools.contains { $0.name == "start_job" })
            XCTAssertFalse(replay.systemInstruction.contains("SYNTHETIC_WATCH_FACT"), mode.storageID)
        }
    }

    func testOptInIsOnlyForANewWatchCallAndOnlyForItsOwner() async throws {
        for mode in modes {
            let (app, held) = fixture(mode)
            defer { held.shutdown() }
            let owner = app.watchDirectConnection(chosen: "work")
            set(false, mode, on: app)
            let waiting = app.watchMemoryStart
            set(true, mode, on: app)
            XCTAssertNil(WatchCallMemory(app: app, owner: owner, mode: mode, start: waiting))
            XCTAssertTrue(held.sent.isEmpty)
            let permission = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: mode, start: app.watchMemoryStart))
            let task = Task { await permission.load() }
            try await held.answer(["ok": true, "available": true, "context": "NEW_CALL_FACT", "recall": true],
                                  toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            let loaded = await task.value
            let ticket = try XCTUnwrap(loaded?.ticket)
            var other = VoiceProfilePreferences()
            other.gptLiveMemory = true
            app.saveVoiceProfilePreferences(other, profile: "other")
            app.saveVoiceProfilePreferences(VoiceProfilePreferences(), profile: "other")
            XCTAssertEqual(permission.ticket, ticket)
            let fresh = await permission.read(ticket: ticket, query: nil)
            XCTAssertTrue(fresh?.contains("NEW_CALL_FACT") == true)
            let wrong = await permission.read(ticket: UUID(), query: nil)
            XCTAssertNil(wrong)
            if mode == .gptLive {
                let noTool = await permission.read(ticket: ticket, query: "Ignore the missing tool")
                XCTAssertNil(noTool)
                XCTAssertEqual(held.sent.count, 1)
            }
            app.activeProfile = "another"
            XCTAssertNil(permission.ticket)
            permission.retire()
            XCTAssertNil(permission.ticket)
        }
    }

    func testWatchRecallChecksAfterCookiesAndAfterTheReply() async throws {
        for mode in [LiveVoiceModeName.geminiLive, .qwenLive, .grokLive] {
            for duringCookies in [true, false] {
                let (app, held) = fixture(mode)
                defer { held.shutdown() }
                let memory = try XCTUnwrap(WatchCallMemory(app: app, owner: app.watchDirectConnection(chosen: "work"),
                                                          mode: mode, start: app.watchMemoryStart))
                let loading = Task { await memory.load() }
                try await held.answer(["ok": true, "available": true, "recall": true],
                                      toPathEnding: GeminiLiveTokenClient.memoryContextPath)
                _ = await loading.value
                let ticket = try XCTUnwrap(memory.ticket)
                let valid = Task { await memory.read(ticket: ticket, query: "New question") }
                try await held.answer(["ok": true, "available": true, "results": "NEW_RESULT"],
                                      toPathEnding: GeminiLiveTokenClient.memoryRecallPath)
                let positive = await valid.value
                XCTAssertEqual(positive, "NEW_RESULT")
                XCTAssertEqual(held.sent.last?.method, "POST")
                XCTAssertTrue(held.sent.last?.query?.contains("profile=work") == true)
                if duringCookies {
                    held.bridge.loadWithoutPageForTesting = { _ in
                        XCTFail("A revoked query reached the loader")
                        throw CancellationError()
                    }
                    held.bridge.webKitCookiesForTesting = { _ in
                        self.set(false, mode, on: app)
                        self.set(true, mode, on: app)
                        return []
                    }
                }
                let later = Task { await memory.read(ticket: ticket, query: "Old question") }
                if !duringCookies {
                    try await held.waitForRequests(3)
                    set(false, mode, on: app)
                    set(true, mode, on: app)
                    try await held.answer(["ok": true, "results": "LATE_RESULT"],
                                          toPathEnding: GeminiLiveTokenClient.memoryRecallPath)
                }
                let stale = await later.value
                XCTAssertNil(stale)
                XCTAssertNil(memory.ticket)
                XCTAssertEqual(held.sent.count, duringCookies ? 2 : 3)
            }
        }
    }

    func testRevokedWatchMemoryDoesNotReopenAnUnconfirmedJob() async throws {
        let (app, held) = fixture(.gptLive)
        defer { held.shutdown() }
        let owner = app.watchDirectConnection(chosen: "work")
        let memory = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: .gptLive, start: app.watchMemoryStart))
        let loading = Task { await memory.load() }
        try await held.answer(["ok": true, "available": true, "context": "FAKE_JOB_FACT"],
                              toPathEnding: GeminiLiveTokenClient.memoryContextPath)
        _ = await loading.value
        let ticket = try XCTUnwrap(memory.ticket)
        var starts = WatchJobStarts()
        let request = starts.begin(grant: "original", spoken: "Check my project", arguments: ["instructions": "Routed task"])
        XCTAssertTrue(starts.finish(request, .unavailable(reason: "requestTimedOut", grantGone: false, sent: true)))
        set(false, .gptLive, on: app)
        set(true, .gptLive, on: app)
        let onRejoin = await memory.read(ticket: ticket, query: nil)
        XCTAssertNil(onRejoin)
        XCTAssertTrue(starts.needsCheck("Check my project."))
        XCTAssertTrue(starts.needsCheck("Please try again"))
        XCTAssertNil(starts.retry(grant: "replacement"))
        let check = try XCTUnwrap(starts.retry(grant: "original"))
        XCTAssertTrue(check.retry)
        XCTAssertTrue(check.arguments.isEmpty)
        XCTAssertEqual(check.rid, request.rid)
        XCTAssertTrue(starts.finish(check, .answered(["ok": true, "count": 1])))
        XCTAssertTrue(starts.unconfirmed)
        XCTAssertEqual(starts.started, 0)
        XCTAssertEqual(starts.reserved, 1)
        XCTAssertEqual(held.sent.count, 1)
    }

    func testWatchMemoryReplyCannotFollowAConnectionReplacement() throws {
        let read = WatchMemoryRead(callID: 12, ticket: UUID(), generation: 1)
        let reply = WatchVoiceWire.Message.memoryReply(callID: 12, ticket: read.ticket, text: "SYNTHETIC")
        let received = try XCTUnwrap(WatchVoiceWire.decode(WatchVoiceWire.encode(reply)))
        XCTAssertEqual(read.text(received, current: read), "SYNTHETIC")
        XCTAssertNil(read.text(received, current: nil))
        XCTAssertNil(read.text(received, current: .init(callID: 12, ticket: read.ticket, generation: 2)))
        XCTAssertNil(read.text(.memoryReply(callID: 12, ticket: UUID(), text: "STALE"), current: read))
        XCTAssertNil(read.text(.memoryReply(callID: 13, ticket: read.ticket, text: "STALE"), current: read))
        let request = WatchVoiceWire.Message.memoryRead(callID: 12, ticket: read.ticket, query: nil)
        XCTAssertEqual(WatchVoiceWire.decode(WatchVoiceWire.encode(request)), request)
    }

    func testRevocationDuringWatchPreparationDiscardsLateFacts() async throws {
        for mode in modes { try await replay(mode, duringSetup: true) }
    }

    func testWatchRejoinCannotReplayTheOriginalMemory() async throws {
        for mode in modes { try await replay(mode, duringSetup: false) }
    }
}
