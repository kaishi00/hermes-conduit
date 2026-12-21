import Foundation
import XCTest
@testable import Conduit

extension GuestsRouteStub {
    static func sharingState(_ profile: String) -> [String: Any] {
        ["ok": true, "profile": profile, "ready": true, "needs": [String](), "blockers": [[String: Any]](),
         "api_server": ["enabled": true, "key_set": true, "profile_key_set": true, "running": true,
                        "address": "localhost", "error": NSNull()] as [String: Any], "ceiling": [String]()]
    }

    /// Existing invite tests record only the invite itself. Explicitly answer the
    /// setup and (for device invites) current-grants reads first.
    func readyClient(current: [String: Any]? = nil) -> GuestsClient {
        GuestsClient { path, method, body, timeout in
            if method == "GET", path.hasPrefix(RoomSetupClient.path) {
                let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                return Self.sharingState(profile)
            }
            if method == "GET", path == GuestsClient.path, let current { return ["guests": [current]] }
            return try await self.client.request(path, method, body, timeout)
        }
    }
}

extension GuestAccessTests {
    @MainActor
    func testSharingReadinessRequiresExactCompleteLiveState() async {
        let stub = GuestsRouteStub()
        let checks = GuestBotReadiness(client: stub.client)
        let good = GuestsRouteStub.sharingState("work")
        var responses: [[String: Any]] = [[:]]
        for field in ["ok", "ready", "profile", "api_server", "needs", "blockers"] {
            var row = good
            row.removeValue(forKey: field)
            responses.append(row)
        }
        for (key, value) in ["ok": 1, "ready": false, "profile": "Work", "needs": ["restart"],
                             "blockers": [["message": "blocked"]]] as [String: Any] {
            var row = good
            row[key] = value
            responses.append(row)
        }
        for value: Any in ["", "default", "work "] {
            var row = good
            row["profile"] = value
            responses.append(row)
        }
        for value: Any in [NSNull(), [["code": "missing_message"]], [42]] as [Any] {
            var row = good
            row["blockers"] = value
            responses.append(row)
        }
        for key in ["enabled", "key_set", "profile_key_set", "running", "error"] {
            let values: [Any] = key == "error" ? ["failed", 0] : [false, 1, "true", NSNull()]
            for value in values {
                var row = good
                var server = good["api_server"] as? [String: Any] ?? [:]
                server[key] = value
                row["api_server"] = server
                responses.append(row)
            }
        }
        stub.answer = { _, _, _ in good }
        let valid = await checks.check(["work"])
        XCTAssertTrue(valid)
        for (index, response) in responses.enumerated() {
            stub.answer = { _, _, _ in response }
            let result = await checks.check(["work"])
            XCTAssertFalse(result, "response \(index)")
            XCTAssertFalse(checks.ready(["work"]))
        }
        let empty = await checks.check([])
        XCTAssertFalse(empty)
        let invalid = await checks.check([""])
        XCTAssertFalse(invalid)
        XCTAssertTrue(stub.calls.allSatisfy { $0.method == "GET" && $0.path == RoomSetupClient.path + "?profile=work" })
    }

    @MainActor
    func testSharingUsesExactDashboardAndProfileForChecksAndExplicitSetup() async throws {
        let dashboard = UUID()
        let stub = GuestsRouteStub()
        let client = GuestsClient(dashboardID: dashboard, setupParameter: "conduit_profile", request: stub.client.request)
        stub.answer = { path, _, _ in GuestsRouteStub.sharingState(path == RoomSetupClient.path ? "default" : "work") }
        let checks = GuestBotReadiness(client: client)
        let valid = await checks.check(["default", "work"])
        XCTAssertTrue(valid)
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "GET"])
        XCTAssertEqual(stub.calls.map(\.path), [RoomSetupClient.path, RoomSetupClient.path + "?conduit_profile=work"])
        let setup = client.setup(for: "work")
        XCTAssertEqual(setup.dashboardID, dashboard)
        _ = try await setup.setUp(profile: "work", ceiling: ["web"], mcpServers: ["local"])
        XCTAssertEqual(stub.calls.last?.path, RoomSetupClient.path + "?conduit_profile=work")
        XCTAssertEqual(stub.calls.last?.method, "POST")
        XCTAssertEqual(stub.calls.last?.body, ["ceiling": ["web"], "mcp_servers": ["local"], "interrupt": false] as NSDictionary)
        do {
            _ = try await setup.setUp(profile: "default", ceiling: nil)
            XCTFail("A different profile must never receive the POST")
        } catch {}
        XCTAssertEqual(stub.calls.count, 3)
    }

    @MainActor
    func testSharingOffersSetupAndWaitsForGatewayRestart() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, method, _ in
            var state = GuestsRouteStub.sharingState("work")
            state["ready"] = false
            state["needs"] = ["restart"]
            var server = state["api_server"] as! [String: Any]
            server["running"] = false
            state["api_server"] = server
            if method == "POST" { state["restart"] = ["started": true, "busy": false] }
            return state
        }
        let checks = GuestBotReadiness(client: stub.client)
        await checks.check(["work"])
        XCTAssertEqual(checks.status["work"], .setup)
        let result = try await stub.client.setup(for: "work").setUp(profile: "work", ceiling: nil)
        XCTAssertEqual(result.restart?.started, true)
        XCTAssertFalse(result.state.ready)
        XCTAssertFalse(checks.ready(["work"]))
        stub.answer = { _, _, _ in GuestsRouteStub.sharingState("work") }
        await checks.check(["work"])
        XCTAssertTrue(checks.ready(["work"]))
    }

    @MainActor
    func testSharingRetainsSetupAcrossKeptBridgeRestartButRejectsStaleReads() async throws {
        let id = UUID()
        let first = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: id)
        let second = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: id)
        defer { first.shutdown(); second.shutdown() }
        var current: DashboardTicketBridge? = first.bridge
        let client = GuestsClient(dashboardID: id, setupParameter: "conduit_profile", currentBridge: { current })
        let checks = GuestBotReadiness(client: client)
        let setup = client.setup(for: "work")
        let old = Task { await checks.check(["work"]) }
        try await first.waitForRequests(1)
        current = second.bridge
        try await first.answer(GuestsRouteStub.sharingState("work"))
        let stale = await old.value
        XCTAssertFalse(stale)
        let save = Task { try await setup.setUp(profile: "work", ceiling: nil) }
        try await second.waitForRequests(1)
        current = nil
        var reply = GuestsRouteStub.sharingState("work")
        reply["ready"] = false
        reply["restart"] = ["started": true]
        try await second.answer(reply)
        let saved = try await save.value
        XCTAssertEqual(saved.restart?.started, true)
        XCTAssertFalse(client.setupAvailable())
        current = first.bridge
        let refreshed = Task { await checks.check(["work"]) }
        try await first.waitForRequests(2)
        try await first.answer(GuestsRouteStub.sharingState("work"))
        let ready = await refreshed.value
        XCTAssertTrue(ready)
        XCTAssertEqual(first.sent.map(\.method), ["GET", "GET"])
        XCTAssertEqual(second.sent.map(\.method), ["POST"])
    }

    @MainActor
    func testSharingRejectsDisconnectedAndSupersededReads() async {
        let online = GuestToggle(true)
        let client = GuestsClient(setupAvailable: { online.value }) { _, _, _, _ in
            online.value = false
            return GuestsRouteStub.sharingState("work")
        }
        let checks = GuestBotReadiness(client: client)
        let result = await checks.check(["work"])
        XCTAssertFalse(result)
        XCTAssertEqual(checks.status["work"], .unavailable)

        // A newer failed read wins, even if the old one reports ready last.
        weak var inFlight: GuestBotReadiness?
        var readingFirst = true
        let slow = GuestBotReadiness(client: GuestsClient { _, _, _, _ in
            guard readingFirst else { throw DashboardTicketBridgeError.notReady }
            readingFirst = false
            _ = await inFlight?.check(["work"])
            return GuestsRouteStub.sharingState("work")
        })
        inFlight = slow
        let stale = await slow.check(["work"])
        XCTAssertFalse(stale)
        XCTAssertEqual(slow.status["work"], .unavailable)
    }

    @MainActor
    func testShareDropsAnswerAfterSwitchingDashboards() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let first = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        let second = HeldDashboardRequests(baseURL: "http://127.0.0.1:2")
        defer { first.shutdown(); second.shutdown() }
        let id = try XCTUnwrap(app.resolveDashboardID(forURL: "https://first.example.test", registerIfMissing: true))
        let other = try XCTUnwrap(app.resolveDashboardID(forURL: "https://second.example.test", registerIfMissing: true))
        app.savedDashboardRegistry.activeDashboardID = id
        app.dashboardTicketBridge = first.bridge
        app.isConnected = true
        app.notifierPlugin.state = .reported(version: "9.0.0", capabilities: [GuestsClient.capability, RoomSetupClient.capability,
                                                                            DashboardPath.roomDashboardProfilesCapability])
        let bot = GuestBot(id: "work", name: "Work")
        let share = ShareWithGuestModel(bot: bot, allBots: [bot], client: app.guestsClient, owner: "Owner")
        share.name = "Guest"
        let make = Task { await share.make() }
        try await first.waitForRequests(1)
        XCTAssertEqual(first.sent.first?.path, RoomSetupClient.path)
        XCTAssertEqual(first.sent.first?.query, "conduit_profile=work")
        app.savedDashboardRegistry.activeDashboardID = other
        app.dashboardTicketBridge = second.bridge
        try await first.answer(GuestsRouteStub.sharingState("work"))
        await make.value
        XCTAssertEqual(share.phase, .asking)
        XCTAssertEqual(share.checks.status["work"], .unavailable)
        XCTAssertTrue(first.requests(method: "POST").isEmpty)
        XCTAssertTrue(second.sent.isEmpty)
    }

    @MainActor
    func testInvite409RefreshesWithoutRetryingOrSavingName() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stub = GuestsRouteStub()
        let bot = GuestBot(id: "work", name: "Work")
        let share = ShareWithGuestModel(bot: bot, allBots: [bot], client: stub.client, owner: nil, defaults: defaults)
        share.name = "Guest"
        share.ownerName = "Owner"
        var ready = true
        stub.answer = { _, method, _ in
            if method == "POST" {
                ready = false
                throw GuestsRouteStub.refusal("bot_not_ready")
            }
            var reply = GuestsRouteStub.sharingState("work")
            reply["ready"] = ready
            return reply
        }
        await share.make()
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "POST", "GET"])
        XCTAssertEqual(share.phase, .asking)
        XCTAssertNotNil(share.error)
        XCTAssertEqual(share.checks.status["work"], .setup)
        XCTAssertEqual(share.ownerName, "Owner")
        XCTAssertNil(defaults.string(forKey: RoomLinkName.storageKey))
    }

    @MainActor
    func testInviteRechecksEveryBotAndKeepsDraftWhenOneFails() async {
        let stub = GuestsRouteStub()
        let bots = [GuestBot(id: "work", name: "Work"), GuestBot(id: "default", name: "Home")]
        let share = ShareWithGuestModel(bot: bots[0], allBots: bots, client: stub.client, owner: "Owner")
        share.add(bots[1])
        share.name = "Guest"
        share.mode = .privateChats
        XCTAssertFalse(share.canMake)
        stub.answer = { path, _, _ in GuestsRouteStub.sharingState(path == RoomSetupClient.path ? "default" : "work") }
        await share.checks.check(bots.map(\.id))
        XCTAssertTrue(share.canMake)
        stub.answer = { path, _, _ in
            if path == RoomSetupClient.path { throw DashboardTicketBridgeError.notReady }
            return GuestsRouteStub.sharingState("work")
        }
        await share.make()
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "GET", "GET", "GET"])
        XCTAssertEqual(share.phase, .asking)
        XCTAssertFalse(share.canMake)
        XCTAssertEqual(share.name, "Guest")
        XCTAssertEqual(share.mode, .privateChats)
        XCTAssertEqual(share.bots, bots)
        share.remove(bots[1])
        XCTAssertTrue(share.canMake)
    }

    @MainActor
    func testDeviceInviteReconcilesCurrentHiddenGrantsAndNeverPostsWhenBlocked() async throws {
        let stub = GuestsRouteStub()
        let guest = try XCTUnwrap(GuestsClient.guest(Self.guestRow))
        let share = ShareWithGuestModel(bot: nil, allBots: [], client: stub.client, owner: "Owner", guest: guest)
        stub.answer = { path, _, _ in
            if path == GuestsClient.path {
                var row = Self.guestRow
                row["bots"] = ["furina", "hidden"]
                return ["guests": [row]]
            }
            return GuestsRouteStub.sharingState("furina")
        }
        await share.make()
        XCTAssertEqual(share.bots.map(\.id), ["furina", "hidden"])
        await share.make()
        XCTAssertEqual(stub.calls.suffix(3).map(\.path), [GuestsClient.path, RoomSetupClient.path + "?profile=furina",
                                                          RoomSetupClient.path + "?profile=hidden"])
        XCTAssertTrue(stub.calls.allSatisfy { $0.method == "GET" })
        XCTAssertEqual(share.phase, .asking)
    }

    @MainActor
    func testGrantChecksOnlyAdditionsAndNeverGatesRemovalOrCommands() async {
        let stub = GuestsRouteStub()
        var row = Self.guestRow
        stub.answer = { path, method, body in
            if path == GuestsClient.path { return ["guests": [row]] }
            if path.hasPrefix(RoomSetupClient.path) {
                if path.hasSuffix("=work") { return GuestsRouteStub.sharingState("work") }
                throw DashboardTicketBridgeError.notReady
            }
            XCTAssertEqual(method, "PATCH")
            if let bots = body?["bots"] { row["bots"] = bots }
            if let commands = body?["commands"] { row["commands"] = commands }
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        await model.setBots("g_mei", ["furina", "work"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "work"])
        await model.setBots("g_mei", ["furina", "work", "broken"])
        XCTAssertEqual(model.errors["g_mei"], "Couldn’t check")
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "work"])
        await model.setBots("g_mei", ["furina"])
        await model.setCommands("g_mei", true)
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina"])
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "GET", "PATCH", "GET", "PATCH", "PATCH"])
        XCTAssertEqual(stub.calls.filter { $0.path.hasPrefix(RoomSetupClient.path) }.map(\.path),
                       [RoomSetupClient.path + "?profile=work", RoomSetupClient.path + "?profile=broken"])
    }

    /// A blocker Set up can't clear shows the owner the first safe message and clears on a later good read.
    @MainActor
    func testReadinessShowsTheFirstSafeOwnerBlockerMessage() async {
        let stub = GuestsRouteStub()
        var state = GuestsRouteStub.sharingState("work")
        state["ready"] = false
        state["blockers"] = [["code": "blank", "message": "  \n "],
                             ["code": "yolo", "message": "YOLO_MODE is on for this Hermes\nTake it out."]]
        stub.answer = { _, _, _ in state }
        let checks = GuestBotReadiness(client: stub.client)
        await checks.check(["work"])
        XCTAssertEqual(checks.status["work"], .setup)
        XCTAssertEqual(checks.blockers["work"], "YOLO_MODE is on for this Hermes Take it out.")
        stub.answer = { _, _, _ in GuestsRouteStub.sharingState("work") }
        await checks.check(["work"])
        XCTAssertEqual(checks.status["work"], .ready)
        XCTAssertNil(checks.blockers["work"])
    }
}
