//
//  GuestAccessTests+Owner.swift
//  ConduitTests
//
//  The owner's side: GuestsClient over /guests, Share with a guest, and
//  the Guests settings, including the commands switch.
//

import Foundation
import XCTest
@testable import Conduit

/// A flag two tasks can read and set.
final class GuestToggle: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Bool
    init(_ on: Bool) { self.on = on }
    var value: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}

/// Records every guests request and answers from a script.
@MainActor
final class GuestsRouteStub {
    struct Call: Equatable {
        let path: String
        let method: String
        let body: NSDictionary?
    }

    var calls: [Call] = []
    var answer: (String, String, [String: Any]?) throws -> [String: Any] = { _, _, _ in [:] }

    var client: GuestsClient {
        GuestsClient { [unowned self] path, method, body, _ in
            self.calls.append(Call(path: path, method: method, body: body.map { $0 as NSDictionary }))
            return try self.answer(path, method, body)
        }
    }

    static func refusal(_ code: String, status: Int = 409) -> Error {
        let detail = String(data: try! JSONSerialization.data(withJSONObject: ["code": code, "message": "words"], options: [.sortedKeys]),
                            encoding: .utf8)!
        return DashboardTicketBridgeError.http(status: status, detail: detail)
    }
}

extension GuestAccessTests {
    static let guestRow: [String: Any] = [
        "id": "g_mei", "name": "Mei", "mode": "shared", "bots": ["furina", "zhongli"], "cap_per_day": NSNull(), "commands": false,
        "devices": [["id": "dev_mei_iphone", "name": "Mei’s iPhone", "last_seen": 1_797_600_000]],
        "usage": ["today": ["turns": 2, "input_tokens": 10, "output_tokens": 20], "month": ["turns": 12, "input_tokens": 0, "output_tokens": 0]],
        "allowed": [["bot": "furina", "pattern": "web_search", "at": 1_797_500_000]],
        "revoked": false,
    ]

    // MARK: - GuestsClient

    /// A plugin that sends the tappable https link: Share with a guest shows and copies it (an older plugin's
    /// conduit:// link is shown as before).
    @MainActor
    func testAnInviteShowsThePluginsHttpsLink() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in
            ["url": GuestInvite.prefix + "abc", "link": GuestInvite.webPrefix + "abc",
             "invite": ["id": "inv_1", "name": "Mei", "expires_at": 1_797_686_400]]
        }
        let made = try await stub.client.invite(name: "Mei", mode: .shared, bots: ["furina"], owner: "Eric")
        XCTAssertEqual(made.url, GuestInvite.webPrefix + "abc")
        stub.answer = { _, _, _ in
            ["url": GuestInvite.prefix + "abc", "link": "https://example.com/join#abc",
             "invite": ["id": "inv_1", "name": "Mei", "expires_at": 1_797_686_400]]
        }
        let other = try await stub.client.invite(name: "Mei", mode: .shared, bots: ["furina"], owner: "Eric")
        XCTAssertEqual(other.url, GuestInvite.prefix + "abc")
    }

    @MainActor
    func testClientRequestsAndParsesEveryRoute() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { path, method, _ in
            switch (method, path) {
            case ("POST", "\(GuestsClient.path)/invites"):
                return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_1", "name": "Mei", "bots": ["furina"], "mode": "shared",
                                                                   "expires_at": 1_797_686_400]]
            case ("GET", GuestsClient.path):
                return ["guests": [Self.guestRow], "private_sessions": ["20261219_private"]]
            case ("GET", _) where path.hasPrefix("\(GuestsClient.path)/chat-authors?ids="):
                return ["c_1": ["guest": "g_mei", "name": "Mei"]]
            case ("PATCH", "\(GuestsClient.path)/g_mei"), ("DELETE", "\(GuestsClient.path)/g_mei/allowed?bot=furina&pattern=web_search"):
                return ["ok": true, "guest": Self.guestRow]
            case ("DELETE", "\(GuestsClient.path)/g_mei?delete_chats=1"), ("DELETE", "\(GuestsClient.path)/g_mei/devices/dev_mei_iphone"):
                return ["ok": true]
            default:
                XCTFail("\(method) \(path)")
                return [:]
            }
        }
        let client = stub.client
        let made = try await client.invite(name: "Mei", mode: .shared, bots: ["furina"], owner: "Eric")
        XCTAssertEqual(made, GuestInviteMade(url: GuestInvite.prefix + "abc", id: "inv_1", name: "Mei",
                                             expiresAt: Date(timeIntervalSince1970: 1_797_686_400)))
        XCTAssertEqual(stub.calls.last?.body, ["name": "Mei", "mode": "shared", "bots": ["furina"], "owner": "Eric"] as NSDictionary)
        let list = try await client.list()
        XCTAssertEqual(list.privateSessions, ["20261219_private"])
        let mei = try XCTUnwrap(list.guests.first)
        XCTAssertEqual(mei.name, "Mei")
        XCTAssertEqual(mei.bots, ["furina", "zhongli"])
        XCTAssertNil(mei.capPerDay)
        XCTAssertFalse(mei.commands)
        XCTAssertEqual(mei.turnsThisMonth, 12)
        XCTAssertEqual(mei.turnsToday, 2)
        XCTAssertEqual(mei.devices.first?.lastSeen, Date(timeIntervalSince1970: 1_797_600_000))
        XCTAssertEqual(mei.allowed, [OwnerGuest.Allowed(bot: "furina", pattern: "web_search")])
        let authors = try await client.chatAuthors(ids: ["c_1", "c_2"])
        XCTAssertEqual(authors, ["c_1": "Mei"])
        _ = try await client.update("g_mei", capPerDay: .some(nil), commands: true)
        XCTAssertEqual(stub.calls.last?.body, ["cap_per_day": NSNull(), "commands": true] as NSDictionary)
        _ = try await client.update("g_mei", capPerDay: .some(25))
        XCTAssertEqual(stub.calls.last?.body, ["cap_per_day": 25] as NSDictionary)
        _ = try await client.clearAllowed("g_mei", bot: "furina", pattern: "web_search")
        try await client.revoke("g_mei", deletePrivateChats: true)
        try await client.removeDevice(guest: "g_mei", device: "dev_mei_iphone")
    }

    @MainActor
    func testClientMapsErrorCodes() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in throw GuestsRouteStub.refusal("too_many_invites") }
        do {
            _ = try await stub.client.invite(name: "Mei", mode: .shared, bots: ["furina"], owner: nil)
            XCTFail("made")
        } catch {
            XCTAssertEqual(error as? GuestsError, GuestsError(code: "too_many_invites"))
            XCTAssertEqual(GuestsError.message(for: error),
                           "You've made too many invites. Wait for one to be used or to expire.")
        }
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("mailbox_unavailable", status: 502)),
                       "Couldn't reach the mailbox. Try again.")
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("run_still_going", status: 503), guest: "Mei"),
                       "Mei's reply is still stopping. Try again in a moment.")
        // A failure that isn't a coded refusal keeps the app's usual words.
        XCTAssertNil(GuestsError.from(DashboardTicketBridgeError.http(status: 500, detail: "Internal Server Error")))
    }

    @MainActor
    func testGuestIdsNeverGoInAPathUnchecked() async throws {
        let stub = GuestsRouteStub()
        do {
            try await stub.client.revoke("../rooms", deletePrivateChats: false)
            XCTFail("sent")
        } catch {}
        XCTAssertTrue(stub.calls.isEmpty)
    }

    // MARK: - Share with a guest

    func testShareHiddenWithoutCapability() {
        XCTAssertEqual(GuestsClient.capability, "guests")
    }

    @MainActor
    func testShareCopyUsesTheGuestsName() async {
        let stub = GuestsRouteStub()
        let furina = GuestBot(id: "furina", name: "Furina")
        let model = ShareWithGuestModel(bot: furina, allBots: [furina, GuestBot(id: "zhongli", name: "Zhongli")], client: stub.readyClient(),
                                        owner: "Eric")
        XCTAssertEqual(model.subtitle, "Furina, plus any bots you add")
        XCTAssertEqual(model.howTheyShare, "How they share Furina")
        XCTAssertFalse(model.canMake)
        model.name = "  Mei "
        await model.checks.check(["furina"])
        XCTAssertTrue(model.canMake)
        XCTAssertEqual(ShareWithGuestModel.modeText(.shared, guest: model.guestName, bot: "Furina"),
                       "One Furina for both of you. Mei sees all your chats with Furina, including every past one, and you see theirs.")
        XCTAssertEqual(ShareWithGuestModel.modeText(.privateChats, guest: model.guestName, bot: "Furina"),
                       "Mei starts fresh with their own chats. Your chats with Furina stay yours, and you don't see theirs in Conduit.")
        XCTAssertEqual(ShareWithGuestModel.permissionsNote(guest: "Mei", bot: "Furina"),
                       "Mei can do what Furina's permissions allow, on your Hermes and your keys. Either way, everything stays on your computer, where you can read it.")
        model.add(GuestBot(id: "zhongli", name: "Zhongli"))
        XCTAssertEqual(model.bots.map(\.id), ["furina", "zhongli"])
        XCTAssertTrue(model.addableBots.isEmpty)
    }

    @MainActor
    func testInviteShowsQRAndCopy() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, body in
            ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_1", "name": body?["name"] ?? "", "expires_at": 1_797_686_400]]
        }
        let furina = GuestBot(id: "furina", name: "Furina")
        let model = ShareWithGuestModel(bot: furina, allBots: [furina], client: stub.readyClient(), owner: "Eric")
        model.name = "Mei"
        model.mode = .privateChats
        await model.make()
        XCTAssertEqual(model.phase, .code(GuestInviteMade(url: GuestInvite.prefix + "abc", id: "inv_1", name: "Mei",
                                                          expiresAt: Date(timeIntervalSince1970: 1_797_686_400))))
        XCTAssertEqual(stub.calls.first?.body, ["name": "Mei", "mode": "private", "bots": ["furina"], "owner": "Eric"] as NSDictionary)
    }

    /// No Multiplayer name: the sheet asks, the invite carries it, and it's kept as the Multiplayer name.
    @MainActor
    func testShareAsksForTheOwnersNameWhenThereIsNone() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_3", "name": "Mei", "expires_at": 1]] }
        let suite = "share-owner-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let furina = GuestBot(id: "furina", name: "Furina")
        XCTAssertFalse(ShareWithGuestModel(bot: furina, allBots: [furina], client: stub.client, owner: "Eric", defaults: defaults).asksOwnerName)
        let model = ShareWithGuestModel(bot: furina, allBots: [furina], client: stub.readyClient(), owner: nil, defaults: defaults)
        XCTAssertTrue(model.asksOwnerName)
        model.name = "Mei"
        await model.checks.check(["furina"])
        model.ownerName = "  "
        XCTAssertFalse(model.canMake, "a guest would see the invite from \"Your host\"")
        model.ownerName = "  Eric "
        XCTAssertTrue(model.canMake)
        await model.make()
        XCTAssertEqual(stub.calls.first?.body?["owner"] as? String, "Eric")
        XCTAssertEqual(defaults.string(forKey: RoomLinkName.storageKey), "Eric")
    }

    @MainActor
    func testABotNotSetUpForRoomsSaysHowToSetItUp() {
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("bot_not_ready", status: 409)),
                       "A bot here isn't set up for sharing yet. Open Settings > Multiplayer, pick it and tap Set up, then share again.")
    }

    @MainActor
    func testAnotherDeviceInviteNamesTheGuest() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_2", "name": "Mei", "expires_at": 1]] }
        let guest = try XCTUnwrap(GuestsClient.guest(Self.guestRow))
        let bots = [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli"), GuestBot(id: "nahida", name: "Nahida")]
        let model = ShareWithGuestModel(bot: nil, allBots: bots, client: stub.readyClient(current: Self.guestRow), owner: "Eric", guest: guest)
        XCTAssertEqual(model.bots.map(\.id), ["furina", "zhongli"])
        await model.make()
        XCTAssertEqual(stub.calls.first?.body?["guest_id"] as? String, "g_mei")
        XCTAssertEqual(stub.calls.first?.body?["owner"] as? String, "Eric")
    }

    /// A list read that started before a PATCH doesn't put the old row back over it.
    @MainActor
    func testASlowListReadDoesNotUndoAPatch() async throws {
        let slowGet = GuestToggle(false)
        let client = GuestsClient { _, method, body, _ in
            if method == "GET" {
                if slowGet.value { try await Task.sleep(nanoseconds: 150_000_000) }
                return ["guests": [Self.guestRow], "private_sessions": []]
            }
            var row = Self.guestRow
            if body?["commands"] as? Bool == true { row["commands"] = true }
            return ["ok": true, "guest": row]
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        slowGet.value = true
        let reload = Task { await model.load() }
        try await Task.sleep(nanoseconds: 20_000_000)
        await model.setCommands("g_mei", true)
        await reload.value
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
    }

    /// A local change still on its way isn't a confirmed value: its failure goes back to the server's row.
    @MainActor
    func testAFailedChangeGoesBackToTheServersRow() async throws {
        let firstGet = GuestToggle(true)
        let getStarted = GuestToggle(false)
        let getGate = GuestToggle(false)
        let patchStarted = GuestToggle(false)
        let patchGate = GuestToggle(false)
        let client = GuestsClient { _, method, _, _ in
            if method == "GET" {
                if firstGet.value {
                    firstGet.value = false
                    return ["guests": [Self.guestRow], "private_sessions": []]
                }
                getStarted.value = true
                while !getGate.value { try await Task.sleep(nanoseconds: 10_000_000) }
                return ["guests": [Self.guestRow], "private_sessions": []]
            }
            patchStarted.value = true
            while !patchGate.value { try await Task.sleep(nanoseconds: 10_000_000) }
            throw GuestsRouteStub.refusal("unavailable", status: 503)
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let reload = Task { await model.load() }
        try await waitUntil { getStarted.value }
        let patch = Task { await model.setCommands("g_mei", true) }
        try await waitUntil { patchStarted.value }
        getGate.value = true
        await reload.value
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
        patchGate.value = true
        await patch.value
        XCTAssertEqual(model.guest("g_mei")?.commands, false)
        XCTAssertNotNil(model.errors["g_mei"])
    }

    /// A device removal is part of what a later failed change goes back to.
    @MainActor
    func testARemovedDeviceStaysRemovedAfterAFailedChange() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { path, method, body in
            if method == "GET" { return ["guests": [Self.guestRow], "private_sessions": []] }
            if method == "DELETE", path.contains("/devices/") { return ["ok": true] }
            throw GuestsRouteStub.refusal("unavailable", status: 503)
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        let removed = await model.removeDevice("g_mei", device: "dev_mei_iphone")
        XCTAssertTrue(removed)
        XCTAssertEqual(model.guest("g_mei")?.devices.isEmpty, true)
        await model.setCommands("g_mei", true)
        XCTAssertEqual(model.guest("g_mei")?.devices.isEmpty, true)
    }

    /// Another device's invite keeps a bot the guest already has, even one hidden from this roster.
    @MainActor
    func testAnotherDeviceInviteKeepsAHiddenGrantedBot() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_2", "name": "Mei", "expires_at": 1]] }
        var row = Self.guestRow
        row["bots"] = ["furina", "hidden_bot"]
        let guest = try XCTUnwrap(GuestsClient.guest(row))
        let model = ShareWithGuestModel(bot: nil, allBots: [GuestBot(id: "furina", name: "Furina")], client: stub.readyClient(current: row), owner: "Eric", guest: guest)
        XCTAssertEqual(model.bots.map(\.id), ["furina", "hidden_bot"])
        await model.make()
        XCTAssertEqual(stub.calls.first?.body?["bots"] as? [String], ["furina", "hidden_bot"])
    }

    // MARK: - Guests settings

    @MainActor
    func ownerModel(_ stub: GuestsRouteStub) async -> OwnerGuestsModel {
        let answer = stub.answer
        stub.answer = { path, method, body in
            method == "GET" && path == GuestsClient.path ? ["guests": [Self.guestRow], "private_sessions": []] : try answer(path, method, body)
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        return model
    }

    @MainActor
    func testCommandsSwitchIsOffByDefaultAndPatches() async throws {
        let stub = GuestsRouteStub()
        var row = Self.guestRow
        row["commands"] = true
        stub.answer = { [row] _, _, _ in ["ok": true, "guest": row] }
        let model = await ownerModel(stub)
        XCTAssertEqual(model.guest("g_mei")?.commands, false)
        await model.setCommands("g_mei", true)
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
        XCTAssertEqual(stub.calls.last, .init(path: "\(GuestsClient.path)/g_mei", method: "PATCH", body: ["commands": true]))
        XCTAssertEqual(OwnerGuestsModel.commandsCaption("Mei"),
                       "Lets Mei's turns use the terminal, run code, schedule jobs and control the desktop, and reach the Hermes folder. Off keeps those out; the bot tells Mei why.")
    }

    @MainActor
    func testCommandsSwitchRevertsWhenThePatchFails() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in throw GuestsRouteStub.refusal("revoked") }
        let model = await ownerModel(stub)
        await model.setCommands("g_mei", true)
        XCTAssertEqual(model.guest("g_mei")?.commands, false)
        XCTAssertEqual(model.errors["g_mei"], "This guest is being revoked.")
    }

    @MainActor
    func testRevokeRunStillGoingShowsTryAgain() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in throw GuestsRouteStub.refusal("run_still_going", status: 503) }
        let model = await ownerModel(stub)
        let done = await model.revoke("g_mei", deletePrivateChats: false)
        XCTAssertFalse(done)
        XCTAssertEqual(model.stillStopping["g_mei"], "Mei's reply is still stopping. Try again in a moment.")
        XCTAssertNotNil(model.guest("g_mei"))
        stub.answer = { _, _, _ in ["ok": true] }
        let again = await model.revoke("g_mei", deletePrivateChats: false)
        XCTAssertTrue(again)
        XCTAssertNil(model.guest("g_mei"))
        XCTAssertNil(model.stillStopping["g_mei"])
    }

    /// Two quick changes to different settings: a failed one doesn't undo the other that Hermes took,
    /// and its failure stays visible since the newer change didn't replace that setting.
    @MainActor
    func testAFailedChangeKeepsAnotherThatLanded() async throws {
        let client = GuestsClient { path, method, body, _ in
            if method == "GET" { return ["guests": [Self.guestRow], "private_sessions": []] }
            if body?["name"] != nil {
                try await Task.sleep(nanoseconds: 100_000_000)
                throw GuestsRouteStub.refusal("unavailable", status: 503)
            }
            var row = Self.guestRow
            row["commands"] = true
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let naming = Task { await model.setName("g_mei", "Mia") }
        try await Task.sleep(nanoseconds: 10_000_000)
        let switching = Task { await model.setCommands("g_mei", true) }
        await naming.value
        await switching.value
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
        XCTAssertEqual(model.guest("g_mei")?.name, "Mei")
        XCTAssertNotNil(model.errors["g_mei"])
    }

    /// A failed change superseded by a newer change to the same setting leaves no stale error.
    @MainActor
    func testASupersededSameSettingErrorDoesNotStay() async throws {
        let client = GuestsClient { path, method, body, _ in
            if method == "GET" { return ["guests": [Self.guestRow], "private_sessions": []] }
            if let name = body?["name"] as? String {
                if name == "Mia" {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    throw GuestsRouteStub.refusal("unavailable", status: 503)
                }
                var row = Self.guestRow
                row["name"] = name
                return ["guest": row]
            }
            return ["guest": Self.guestRow]
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let naming = Task { await model.setName("g_mei", "Mia") }
        try await Task.sleep(nanoseconds: 10_000_000)
        let renaming = Task { await model.setName("g_mei", "Maya") }
        await naming.value
        await renaming.value
        XCTAssertEqual(model.guest("g_mei")?.name, "Maya")
        XCTAssertNil(model.errors["g_mei"])
    }

    /// With All profiles on, other profiles' rows leave out Private guests' chats too.
    @MainActor
    func testAllProfilesLeavesOutPrivateGuestChats() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(appState.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        appState.savedDashboardRegistry.activeDashboardID = id
        func row(_ id: String, _ profile: String) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: profile, source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        appState.profiles = ["default", "atlas"]
        appState.setActiveProfileForTesting("default")
        appState.setAllProfilesChatsOn(true)
        addTeardownBlock { appState.setAllProfilesChatsOn(false) }
        appState.guestPrivateSessions[id] = ["mei_private"]
        appState.allProfilesCatalog = AllProfilesCatalog(dashboardID: id, sessions: [row("mei_private", "atlas"), row("plain", "atlas")],
                                                         isLoaded: true)
        XCTAssertFalse(appState.chatListSessions.map(\.id).contains("mei_private"))
        XCTAssertTrue(appState.chatListSessions.map(\.id).contains("plain"))
    }

    /// A project's lanes leave out Private guests' chats.
    @MainActor
    func testProjectLanesLeaveOutPrivateGuestChats() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(appState.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        appState.savedDashboardRegistry.activeDashboardID = id
        appState.guestPrivateSessions[id] = ["mei_private"]
        func row(_ id: String) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: "default", source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        let detail = ProjectSessionDetail(id: "p1", title: "Project", lanes: [
            ProjectSessionLane(id: "l1", title: "Lane", sessions: [row("mei_private"), row("plain")]),
            ProjectSessionLane(id: "l2", title: "Private only", sessions: [row("mei_private")]),
        ])
        let kept = try XCTUnwrap(appState.withoutGuestPrivateLanes(detail))
        XCTAssertEqual(kept.lanes.map(\.id), ["l1"])
        XCTAssertEqual(kept.lanes.first?.sessions.map(\.id), ["plain"])
    }

    /// A content search hit in a Private guest's chat stays out of the owner's results.
    @MainActor
    func testContentSearchLeavesOutPrivateGuestChats() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(appState.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        appState.savedDashboardRegistry.activeDashboardID = id
        appState.guestPrivateSessions[id] = ["mei_private"]
        func hit(_ id: String, lineage: String? = nil) -> SessionContentSearchHit {
            SessionContentSearchHit(sessionID: id, lineageRootID: lineage, title: "", snippet: SessionSearchSnippet(runs: []),
                                    lastActive: nil, isArchived: false)
        }
        let kept = appState.withoutGuestPrivateHits([hit("mei_tip", lineage: "mei_private"), hit("plain")])
        XCTAssertEqual(kept.map(\.sessionID), ["plain"])
    }

    /// Try again on a device removal that was still stopping removes the device again, not the guest.
    @MainActor
    func testTryAgainRepeatsTheDeviceRemoval() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in throw GuestsRouteStub.refusal("run_still_going", status: 503) }
        let model = await ownerModel(stub)
        let removed = await model.removeDevice("g_mei", device: "dev_mei_iphone")
        XCTAssertFalse(removed)
        XCTAssertNotNil(model.stillStopping["g_mei"])
        stub.answer = { _, _, _ in ["ok": true] }
        await model.stopAgain("g_mei")
        XCTAssertEqual(stub.calls.last?.path, "\(GuestsClient.path)/g_mei/devices/dev_mei_iphone")
        XCTAssertEqual(stub.calls.last?.method, "DELETE")
        XCTAssertNotNil(model.guest("g_mei"))
        XCTAssertEqual(model.guest("g_mei")?.devices.isEmpty, true)
        XCTAssertNil(model.stillStopping["g_mei"])
    }

    @MainActor
    func testRevokeSendsDeletePrivateChats() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in ["ok": true] }
        let model = await ownerModel(stub)
        await model.revoke("g_mei", deletePrivateChats: true)
        XCTAssertEqual(stub.calls.last?.path, "\(GuestsClient.path)/g_mei?delete_chats=1")
        XCTAssertEqual(stub.calls.last?.method, "DELETE")
    }

    @MainActor
    func testClearAllowed() async throws {
        let stub = GuestsRouteStub()
        var row = Self.guestRow
        row["allowed"] = []
        stub.answer = { [row] _, _, _ in ["ok": true, "guest": row] }
        let model = await ownerModel(stub)
        await model.clearAllowed("g_mei", OwnerGuest.Allowed(bot: "furina", pattern: "web_search"))
        XCTAssertEqual(model.guest("g_mei")?.allowed, [])
        XCTAssertEqual(stub.calls.last?.path, "\(GuestsClient.path)/g_mei/allowed?bot=furina&pattern=web_search")
    }

    @MainActor
    func testDailyLimitPatchesNullForOff() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in ["ok": true, "guest": Self.guestRow] }
        let model = await ownerModel(stub)
        await model.setDailyLimit("g_mei", nil)
        XCTAssertEqual(stub.calls.last?.body, ["cap_per_day": NSNull()] as NSDictionary)
        XCTAssertEqual(OwnerGuestsModel.dailyLimitName(nil), "Off")
        XCTAssertEqual(OwnerGuestsModel.dailyLimitName(25), "25 turns")
        XCTAssertEqual(OwnerGuestsModel.usageLine(try XCTUnwrap(model.guest("g_mei"))), "12 turns this month")
    }

    func testPrivateSessionsLeftOutOfOwnersChatList() {
        func row(_ id: String, stored: String? = nil, alternates: [String] = []) -> SessionSummary {
            var row = SessionSummary(id: id, alternateIds: alternates, title: "Plans", model: "Hermes", updatedLabel: "now",
                                     profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
            row.storedSessionId = stored
            return row
        }
        let hidden: Set<String> = ["20261219_private"]
        XCTAssertTrue(GuestsClient.isPrivate(row("20261219_private"), in: hidden))
        XCTAssertTrue(GuestsClient.isPrivate(row("runtime_1", stored: "20261219_private"), in: hidden))
        XCTAssertTrue(GuestsClient.isPrivate(row("runtime_2", alternates: ["20261219_private"]), in: hidden))
        XCTAssertFalse(GuestsClient.isPrivate(row("20261219_mine"), in: hidden))
    }

    func testOwnerGuestRowSummary() throws {
        let guest = try XCTUnwrap(GuestsClient.guest(Self.guestRow))
        XCTAssertEqual(OwnerGuestRow.summary(guest, bots: [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli")]),
                       "Furina, Zhongli · Shared")
    }
}
