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

    private func useLegacyHost(_ memory: WatchCallMemory, _ held: HeldDashboardRequests) async {
        let original = held.bridge.loadWithoutPageForTesting
        defer { held.bridge.loadWithoutPageForTesting = original }
        held.bridge.loadWithoutPageForTesting = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.path, NotifierPluginStatus.path)
            let report: [String: Any] = ["ok": true, "version": "0.323.0", "loaded_version": "0.323.0",
                                         "capabilities": ["memory", "watch-tools"]]
            return (try JSONSerialization.data(withJSONObject: report),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await memory.negotiate()
        XCTAssertNotNil(memory.handoffTicket)
        XCTAssertNil(memory.register())
    }

    /// A Watch app from before Nous credits can't say a call is on them.
    func testAWatchThatCannotNameItsBillingNeverCallsOnNousCredits() async throws {
        let (app, held) = fixture(.gptLive)
        defer { held.shutdown() }
        held.bridge.loadWithoutPageForTesting = { request in
            let response: [String: Any] = ["ok": true, "available": true, "auth": "subscription",
                                           "nous": ["auth": "nous", "available": true]]
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        app.setGPTLiveBilling(.nous)
        defer { app.setGPTLiveBilling(.subscription) }
        do {
            _ = try await app.prepareWatchBridgeCall(profile: "work")
            XCTFail("An older Watch must not start on Nous credits")
        } catch {
            XCTAssertEqual((error as? WatchDirectPrepareError)?.reason, WatchVoiceStartFailure.versionMismatch)
        }
        let plan = try await app.prepareWatchBridgeCall(showsBilling: true, profile: "work")
        XCTAssertEqual(plan.billing, .nous)
        // A ring this iPhone no longer knows is still Hermes' call, which
        // Nous credits weren't allowed for: any Watch may answer it.
        let answered = try await app.prepareWatchBridgeCall(isAnswer: true, profile: "work")
        XCTAssertEqual(answered.billing, .subscription)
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
            await useLegacyHost(allowed, held)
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
            await useLegacyHost(permission, held)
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
                await useLegacyHost(memory, held)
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
        XCTAssertNil(starts.retry(grant: "replacement", spoken: "try again"))
        let check = try XCTUnwrap(starts.retry(grant: "original", spoken: "try again"))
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

    func testRepeatedWatchStartReusesTheOriginalScopeAndAdmission() async throws {
        let (app, held) = fixture(.geminiLive)
        defer { held.shutdown() }
        let owner = app.watchDirectConnection(chosen: "work")
        var admissions = WatchMemoryAdmissions()
        let first = admissions.start(42, snapshot: app.watchMemoryStart, known: false, ended: false)
        let ticket = try XCTUnwrap(first.scope)
        var running: WatchCallMemory?
        for known in [false, true] {
            let start = admissions.start(42, snapshot: app.watchMemoryStart, known: known, ended: false)
            let memory = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: .geminiLive, start: start))
            let task = Task { await memory.load() }
            try await held.answer(["ok": true, "available": true, "context": "SAME_CALL"], toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            _ = await task.value
            running = running?.retained(for: start, connection: owner, mode: .geminiLive) ?? memory
            XCTAssertEqual(running?.register(), ticket)
            running?.accepted(ticket)
            XCTAssertEqual(running?.handoffTicket, ticket)
        }
        let repeatedStart = admissions.start(42, snapshot: app.watchMemoryStart, known: true, ended: false)
        let failed = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: .geminiLive, start: repeatedStart))
        let retry = Task { await failed.load() }
        try await held.answer(["ok": false], toPathEnding: GeminiLiveTokenClient.memoryContextPath)
        let replacement = await retry.value
        XCTAssertNil(replacement)
        let retained = running?.retained(for: repeatedStart, connection: owner, mode: .geminiLive) ?? replacement
        XCTAssertEqual(retained?.register(), ticket)
        XCTAssertNil(running?.retained(for: repeatedStart, connection: owner, mode: .gptLive))
        XCTAssertNil(running?.retained(for: repeatedStart, connection: WatchDirectConnection(profile: "other", dashboard: owner.dashboard), mode: .geminiLive))
        var cold = WatchMemoryAdmissions()
        XCTAssertTrue(cold.start(42, snapshot: app.watchMemoryStart, known: true, ended: false).denied)
        let other = admissions.start(43, snapshot: app.watchMemoryStart, known: false, ended: false)
        XCTAssertNotEqual(other.scope, ticket)
        set(false, .geminiLive, on: app)
        set(true, .geminiLive, on: app)
        XCTAssertNil(running?.retained(for: repeatedStart, connection: owner, mode: .geminiLive))
        let repeated = admissions.start(43, snapshot: app.watchMemoryStart, known: true, ended: false)
        XCTAssertNil(WatchCallMemory(app: app, owner: owner, mode: .geminiLive, start: repeated))
    }

    func testLegacyWatchMemoryUsesConfirmedRunningPluginOnly() {
        // Relevant fields of notifier 5304e0af’s capabilities report. These
        // are a positive control, NOT v1 with a declined memory grant.
        var report: [String: Any] = ["ok": true, "version": "0.323.0", "loaded_version": "0.323.0",
                                     "capabilities": ["memory", "watch-tools"]]
        XCTAssertTrue(WatchCallMemory.isLegacy(report))
        report["version"] = "0.324.0" // files updated; running plugin didn't change
        XCTAssertTrue(WatchCallMemory.isLegacy(report))
        report["version"] = "0.322.1"
        for unknown in [NSNull(), "", "unknown", "0..323.0", "0.324.0"] as [Any] {
            report["loaded_version"] = unknown
            XCTAssertFalse(WatchCallMemory.isLegacy(report))
        }
        report.removeValue(forKey: "loaded_version")
        XCTAssertTrue(WatchCallMemory.isLegacy(report))
        report["capabilities"] = ["memory", "watch-tools", "watch-memory-v1"]
        XCTAssertFalse(WatchCallMemory.isLegacy(report))
        report["capabilities"] = ["watch-tools"]
        XCTAssertFalse(WatchCallMemory.isLegacy(report))
        XCTAssertFalse(WatchCallMemory.isLegacy([:]))
    }

    func testWatchMemoryRecognizesBothShippedAndScoped03231() async throws {
        // 213bd5c1 shipped before #1850; 29b14c3c added the scope before the
        // version bumped. Same version, different runtime capabilities.
        for scoped in [false, true] {
            let (app, held) = fixture(.geminiLive)
            defer { held.shutdown() }
            let permission = try XCTUnwrap(WatchCallMemory(app: app, owner: app.watchDirectConnection(chosen: "work"),
                                                          mode: .geminiLive, start: app.watchMemoryStart))
            let load = Task { await permission.load() }
            try await held.answer(["ok": true, "available": true, "context": "SYNTHETIC_WATCH_FACT", "recall": true],
                                  toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            _ = await load.value
            let ticket = try XCTUnwrap(permission.ticket)
            let caps = ["memory", "watch-tools"] + (scoped ? ["watch-memory-v1"] : [])
            let negotiate = Task { await permission.negotiate() }
            try await held.answer(["ok": true, "version": "0.323.1", "loaded_version": "0.323.1", "capabilities": caps],
                                  toPathEnding: NotifierPluginStatus.path)
            await negotiate.value
            if scoped {
                XCTAssertEqual(permission.register(), ticket)
                permission.accepted(nil) // no echo after a Watch-only veto
                XCTAssertNil(permission.handoffTicket)
            } else {
                XCTAssertEqual(permission.handoffTicket, ticket)
                XCTAssertTrue(permission.canRecall)
            }
            let note = await permission.read(ticket: ticket, query: nil)
            XCTAssertEqual(note?.contains("SYNTHETIC_WATCH_FACT") == true, !scoped)
            if scoped { continue } // Denied scope was already exercised above.
            set(false, .geminiLive, on: app)
            set(true, .geminiLive, on: app)
            let stale = await permission.read(ticket: ticket, query: nil)
            XCTAssertNil(stale)
        }
    }

    func testMissingOrMismatchedWatchScopeNeverDowngradesToPhone() async throws {
        let scope = try XCTUnwrap(UUID(uuidString: "abcdef01-2345-4678-9abc-0123456789ab"))
        XCTAssertFalse(WatchCallMemory.isLegacy(["ok": true, "capabilities": ["memory"]]))
        XCTAssertFalse(WatchCallMemory.isLegacy(["ok": true, "version": "0.322.1", "capabilities": ["memory", "watch-memory-v1"]]))
        XCTAssertFalse(WatchCallMemory.isLegacy(["ok": true, "version": "unknown", "capabilities": ["memory"]]))
        for mode in modes {
            let (app, held) = fixture(mode)
            defer { held.shutdown() }
            var start = app.watchMemoryStart
            start.scope = scope
            let owner = app.watchDirectConnection(chosen: "work")
            let permission = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: mode, start: start))
            let loading = Task { await permission.load() }
            try await held.answer(["ok": true, "available": true, "recall": true, "context": "OLD"],
                                  toPathEnding: GeminiLiveTokenClient.memoryContextPath)
            _ = await loading.value
            let negotiate = Task { await permission.negotiate() }
            try await held.answer(["ok": true, "version": "0.322.1", "capabilities": ["memory", "watch-memory-v1"]],
                                  toPathEnding: NotifierPluginStatus.path)
            await negotiate.value
            XCTAssertNil(permission.handoffTicket)
            XCTAssertEqual(permission.register(), scope)
            // Synthetic grant subset from notifier #1850, plus transport fields.
            var reply: [String: Any] = ["ok": true, "grant_id": "id", "max_calls": 12, "relay_url": "https://example.com",
                "key": "synthetic", "watch_key": "synthetic", "tools": ["web_search", "watch_memory"],
                "memory_scope": "abcdef01-2345-4678-9abc-0123456789ab"]
            let client = WatchToolGrantClient(request: { _, _, body, _ in
                XCTAssertEqual(body?["tools"] as? [String], ["web_search"])
                XCTAssertEqual(body?["memory_scope"] as? String, scope.uuidString.lowercased())
                XCTAssertEqual(body?["memory_recall"] as? Bool, mode != .gptLive)
                return reply
            })
            func grant() async throws -> WatchVoiceWire.DirectToolGrant {
                try await client.grant(tools: ["web_search", "recall_memory"], profile: "work",
                                       memoryScope: scope, memoryRecall: permission.canRecall)
            }
            let accepted = try await grant()
            XCTAssertEqual(accepted.memoryScope, scope)
            permission.accepted(accepted.memoryScope)
            XCTAssertEqual(permission.handoffTicket, scope)
            let phone = await permission.read(ticket: scope, query: nil)
            XCTAssertNil(phone)
            reply["memory_scope"] = UUID().uuidString.lowercased()
            let mismatched = try await grant()
            XCTAssertNil(mismatched.memoryScope)
            reply["tools"] = ["web_search"]
            reply["memory_scope"] = scope.uuidString.lowercased()
            let missingTool = try await grant()
            XCTAssertNil(missingTool.memoryScope)
            // notifier#1850: exact stale_renewal subset, retaining only the
            // ordinary synthetic transport fields of the previous fixture.
            let renewal = Data(#"{"ok":true,"tools":["web_search"]}"#.utf8)
            reply.removeValue(forKey: "memory_scope")
            reply.merge(try XCTUnwrap(JSONSerialization.jsonObject(with: renewal) as? [String: Any])) { _, latest in latest }
            let denied = try await grant()
            XCTAssertEqual(denied.tools, ["web_search"])
            XCTAssertNil(denied.memoryScope)
            permission.accepted(denied.memoryScope)
            permission.accepted(accepted.memoryScope)
            XCTAssertNil(permission.handoffTicket)
            let stale = await permission.read(ticket: scope, query: nil)
            XCTAssertNil(stale)
            XCTAssertTrue(WatchMemoryOutbox(app).known(scope))
            let cold = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: mode, start: start))
            await cold.negotiate()
            XCTAssertNil(cold.handoffTicket)
            XCTAssertEqual(held.sent.count, 2)
        }
    }

    func testNilConnectionOffTargetsOnlyTheOriginalWatchGatewayAndMode() async throws {
        for mode in modes {
            let (app, held) = fixture(mode)
            defer { held.shutdown() }
            let owner = app.watchDirectConnection(chosen: "work")
            let otherMode: LiveVoiceModeName = mode == .gptLive ? .geminiLive : .gptLive
            set(true, otherMode, on: app)
            var scopes: [UUID] = []
            for selected in [mode, mode, otherMode] {
                let memory = try XCTUnwrap(WatchCallMemory(app: app, owner: owner, mode: selected, start: app.watchMemoryStart))
                let loading = Task { await memory.load() }
                try await held.answer(["ok": true, "available": true, "context": "PRIVATE"], toPathEnding: GeminiLiveTokenClient.memoryContextPath)
                _ = await loading.value
                let scope = try XCTUnwrap(memory.register())
                memory.accepted(scope)
                XCTAssertEqual(memory.handoffTicket, scope)
                scopes.append(scope)
            }
            let original = app.connection
            app.dashboardTicketBridge = nil
            app.connection = nil
            app.activeProfile = "other"
            set(false, mode, on: app)
            XCTAssertFalse(app.watchMemoryOutbox.denied(scopes[0]))
            app.activeProfile = "work"
            set(false, mode, on: app)
            guard app.watchMemorySyncPending(mode) else {
                return XCTFail("Off with no connection was not queued for the original Watch grant")
            }
            XCTAssertFalse(app.watchMemorySyncPending(otherMode))
            XCTAssertTrue(app.watchMemoryOutbox.denied(scopes[0]))
            XCTAssertTrue(app.watchMemoryOutbox.denied(scopes[1]))
            XCTAssertFalse(app.watchMemoryOutbox.denied(scopes[2]))
            XCTAssertTrue(held.requests(method: "POST").isEmpty)
            app.connection = original
            XCTAssertNil(WatchCallMemory(app: app, owner: owner, mode: mode, start: app.watchMemoryStart))
            app.dashboardTicketBridge = held.bridge
            try await held.waitForRequests(2, method: "POST")
            let scopesSent = try held.requests(method: "POST").map { request -> String in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: String])
                return try XCTUnwrap(body["memory_scope"])
            }
            XCTAssertEqual(Set(scopesSent), Set(scopes.prefix(2).map { $0.uuidString.lowercased() }))
            for scope in scopesSent {
                try await held.answer(["ok": true, "revoked": true, "memory_scope": scope], toMethod: "POST")
            }
            XCTAssertNil(WatchCallMemory(app: app, owner: owner, mode: mode, start: app.watchMemoryStart))
            XCTAssertNotNil(WatchCallMemory(app: app, owner: owner, mode: otherMode, start: app.watchMemoryStart))
        }
    }

    func testDisconnectedWatchOffWaitsForOriginalDashboardAcknowledgement() async throws {
        let (app, held) = fixture(.geminiLive)
        defer { held.shutdown() }
        let scope = try XCTUnwrap(UUID(uuidString: "abcdef01-2345-4678-9abc-0123456789ab"))
        var start = app.watchMemoryStart
        start.scope = scope
        let permission = try XCTUnwrap(WatchCallMemory(app: app, owner: app.watchDirectConnection(chosen: "work"),
                                                      mode: .geminiLive, start: start))
        let loading = Task { await permission.load() }
        try await held.answer(["ok": true, "available": true, "context": "OLD"], toPathEnding: GeminiLiveTokenClient.memoryContextPath)
        _ = await loading.value
        XCTAssertEqual(permission.register(), scope)
        app.dashboardTicketBridge = nil
        set(false, .geminiLive, on: app)
        set(true, .geminiLive, on: app)
        permission.accepted(scope)
        XCTAssertNil(permission.handoffTicket)
        XCTAssertTrue(app.watchMemorySyncPending(.geminiLive))
        XCTAssertFalse(app.watchMemorySyncPending(.gptLive))
        XCTAssertTrue(WatchMemoryOutbox(app).denied(scope))
        let original = app.connection
        app.connection = HermesConnection(baseUrl: "https://other.example.com", ticket: "other")
        app.dashboardTicketBridge = held.bridge
        XCTAssertEqual(held.sent.count, 1)
        app.connection = original
        app.watchMemoryOutbox.flush()
        try await held.waitForRequests(1, method: "POST")
        let sent = try XCTUnwrap(held.requests(method: "POST").first)
        XCTAssertEqual(sent.path, "/api/plugins/conduit_push/watch-tools/memory-off")
        XCTAssertTrue(sent.query?.contains("profile=work") == true)
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(sent.body)) as? [String: String]
        XCTAssertEqual(body, ["memory_scope": scope.uuidString.lowercased()])
        try await held.answer(["ok": true, "memory_scope": "abcdef01-2345-4678-9abc-0123456789ab", "revoked": true], toMethod: "POST")
        for _ in 0..<100 where app.watchMemorySyncPending(.geminiLive) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(app.watchMemorySyncPending(.geminiLive))
        XCTAssertNil(permission.handoffTicket)
        XCTAssertTrue(WatchMemoryOutbox(app).denied(scope))
    }

    func testRevocationDuringWatchPreparationDiscardsLateFacts() async throws {
        for mode in modes { try await replay(mode, duringSetup: true) }
    }

    func testWatchRejoinCannotReplayTheOriginalMemory() async throws {
        for mode in modes { try await replay(mode, duringSetup: false) }
    }
}
