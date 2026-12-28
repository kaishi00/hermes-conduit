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
                return ["guests": [Self.guestRow], "private_sessions": ["20261219_private"],
                        "shared_sessions": [["id": "20261219_shared", "bot": "furina", "guest": "g_mei", "name": "Mei"]]]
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
        XCTAssertEqual(list.starters, ["20261219_shared": GuestChatStarter(bot: "furina", name: "Mei", guest: "g_mei")])
        let mei = try XCTUnwrap(list.guests.first)
        XCTAssertEqual(mei.name, "Mei")
        XCTAssertEqual(mei.bots, ["furina", "zhongli"])
        XCTAssertNil(mei.capPerDay)
        XCTAssertFalse(mei.commands)
        XCTAssertEqual(mei.turnsThisMonth, 12)
        XCTAssertEqual(mei.turnsToday, 2)
        XCTAssertEqual(mei.devices.first?.lastSeen, Date(timeIntervalSince1970: 1_797_600_000))
        XCTAssertEqual(mei.allowed, [OwnerGuest.Allowed(bot: "furina", pattern: "web_search")])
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
        XCTAssertEqual(ShareWithGuestModel.modeText(.shared, guest: model.guestName, bot: "these bots", multiple: true),
                       "Mei can see all your chats with these bots, including past ones. You can see theirs too.")
        XCTAssertEqual(ShareWithGuestModel.permissionsNote(guest: "Mei", bot: "Furina"),
                       "Mei can do what Furina's permissions allow, on your Hermes and your keys.")
        XCTAssertEqual(ShareWithGuestModel.permissionsNote(guest: "Mei", bot: "these bots", multiple: true),
                       "Mei can do what these bots' permissions allow, on your Hermes and your keys.")
        XCTAssertEqual(ShareWithGuestModel.riskNote(guest: "Mei"),
                       "Guest Access is for family members who trust each other. You can still read messages and files your Hermes processes, even in Private chats. If your Hermes uses a hosted AI model, its provider may also process what Mei sends.")
        model.name = " "
        XCTAssertEqual(model.guestName, "Your guest")
        XCTAssertTrue(ShareWithGuestModel.riskNote(guest: model.guestNameMidSentence).hasSuffix("may also process what your guest sends."))
        model.name = "Mei"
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

    /// A list read that starts after a change was sent keeps showing the change; its failure then
    /// shows the row that read brought (issue 5195).
    @MainActor
    func testARefreshDuringAPendingChangeKeepsShowingItUntilItsAnswer() async throws {
        let patchStarted = GuestToggle(false)
        let patchGate = GuestToggle(false)
        let renamed = GuestToggle(false)
        let client = GuestsClient { _, method, _, _ in
            if method == "GET" {
                var row = Self.guestRow
                if renamed.value { row["name"] = "Mei Lin" }
                return ["guests": [row], "private_sessions": []]
            }
            patchStarted.value = true
            while !patchGate.value { try await Task.sleep(nanoseconds: 10_000_000) }
            throw GuestsRouteStub.refusal("unavailable", status: 503)
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let patch = Task { await model.setCommands("g_mei", true) }
        try await waitUntil { patchStarted.value }
        renamed.value = true
        await model.load()
        XCTAssertEqual(model.guest("g_mei")?.commands, true)
        XCTAssertEqual(model.guest("g_mei")?.name, "Mei Lin", "the rest of the row is the one just read")
        patchGate.value = true
        await patch.value
        XCTAssertEqual(model.guest("g_mei")?.commands, false)
        XCTAssertEqual(model.guest("g_mei")?.name, "Mei Lin")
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

    /// Another guest's unreadable row doesn't stop a device invite; this guest named twice does (issue 5195).
    @MainActor
    func testADeviceInviteNeedsOnlyItsOwnGuestsRow() async throws {
        let broken: [String: Any] = ["id": "broken"]
        let cases: [([[String: Any]], Bool)] = [([Self.guestRow, broken], true), ([Self.guestRow, Self.guestRow], false),
                                                 ([Self.guestRow, ["id": "g_mei"]], false), ([broken], false)]
        for (rows, makes) in cases {
            var posts = 0
            let client = GuestsClient { path, method, _, _ in
                if path == GuestsClient.path { return ["guests": rows] }
                if method == "GET" {
                    let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                    return GuestsRouteStub.sharingState(profile)
                }
                posts += 1
                return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_2", "name": "Mei", "expires_at": 1]]
            }
            let guest = try XCTUnwrap(GuestsClient.guest(Self.guestRow))
            let model = ShareWithGuestModel(bot: nil, allBots: [], client: client, owner: "Eric", guest: guest)
            await model.make()
            XCTAssertEqual(posts, makes ? 1 : 0)
            XCTAssertEqual(model.error == nil, makes)
        }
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

    /// Archived reads who the Private guests are before its rows show, and leaves their chats out.
    /// When that read fails it says so and keeps the rows it had. A project's row leaves them out too.
    @MainActor
    func testArchivedLeavesOutPrivateGuestChats() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        state.setActiveProfileForTesting("default")
        let held = HeldDashboardRequests(baseURL: "https://conduit.example.test", dashboardID: id)
        state.installDashboardTicketBridgeForTesting(held.bridge)
        addTeardownBlock { @MainActor in held.releaseAll() }
        state.applyNotifierPluginReport(["ok": true, "version": "0.350.0", "capabilities": [GuestsClient.capability]])
        let offline = GuestToggle(false)
        let client = GuestsClient(dashboardID: id) { _, _, _, _ in
            if offline.value { throw DashboardTicketBridgeError.notReady }
            return ["guests": [], "private_sessions": ["mei_private"]]
        }
        func archived(_ ids: [String]) -> [String: Any] {
            ["sessions": ids.map { ["id": $0, "title": "Chat", "message_count": 3, "profile": "default"] as [String: Any] }]
        }

        let load = Task { await state.loadArchivedSessions(guests: client) }
        try await held.answer(archived(["mei_private", "plain"]), toQueryContaining: "archived=only")
        await load.value
        XCTAssertEqual(state.shownArchivedSessions.map(\.id), ["plain"])
        XCTAssertNil(state.errorMessage)

        offline.value = true
        let again = Task { await state.loadArchivedSessions(guests: client) }
        try await held.answer(archived(["mei_new_private", "plain"]), toQueryContaining: "archived=only")
        await again.value
        XCTAssertEqual(state.shownArchivedSessions.map(\.id), ["plain"], "a chat nobody could check isn't shown")
        XCTAssertNotNil(state.errorMessage)

        let project = ProjectSummary(id: "p", title: "Site", isHome: false, sessionCount: 2, previewSessions: state.archivedSessions)
        XCTAssertEqual(state.shownPreviews(of: project).map(\.id), ["plain"])
        XCTAssertNil(state.shownChatCount(of: project), "Hermes' number counts a Private guest's")

        // Unread in a Private guest's chat gives the project no dot; in another chat it does.
        func dotted(_ id: String) -> Set<String> {
            var chat = SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                                      updatedLabel: "now", lastActivityAt: 1, profile: "default", source: .chat,
                                      isActive: false, isArchived: false, lineageRootId: nil)
            chat.isUnread = true
            return state.projectsWithUnread(in: [ProjectSummary(id: "p", title: "Site", isHome: false, sessionCount: 1, previewSessions: [chat])])
        }
        XCTAssertEqual(dotted("mei_private"), [])
        XCTAssertEqual(dotted("plain"), ["p"])
    }

    /// A new All profiles catalog waits for exclusions read after it: a failed read keeps the one
    /// shown, whatever Settings read before (issue 5195).
    @MainActor
    func testANewAllProfilesCatalogNeedsFreshPrivateChatIDs() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        func row(_ id: String) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: "atlas", source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        state.profiles = ["default", "atlas"]
        state.setActiveProfileForTesting("default")
        state.allProfilesCatalog = AllProfilesCatalog(dashboardID: id, sessions: [row("shown")], isLoaded: true)
        let offline = GuestToggle(false)
        let hidden = GuestToggle(false)
        let client = GuestsClient(dashboardID: id) { _, _, _, _ in
            if offline.value { throw DashboardTicketBridgeError.notReady }
            return ["guests": [], "private_sessions": hidden.value ? ["mei_private"] : [String]()]
        }
        let settings = OwnerGuestsModel(client: client)
        settings.privacyState = state
        await settings.load()
        XCTAssertEqual(state.guestPrivateSessions[id], [])
        let rows = [row("mei_private"), row("plain")]
        offline.value = true
        await state.publishAllProfilesCatalog(rows, dashboardID: id, exclusions: client)
        XCTAssertEqual(state.allProfilesCatalog.sessions.map(\.id), ["shown"])
        offline.value = false
        hidden.value = true
        await state.publishAllProfilesCatalog(rows, dashboardID: id, exclusions: client, isCurrent: { false })
        XCTAssertEqual(state.allProfilesCatalog.sessions.map(\.id), ["shown"])
        await state.publishAllProfilesCatalog(rows, dashboardID: id, exclusions: client)
        XCTAssertEqual(state.allProfilesCatalog.sessions.map(\.id), ["plain"])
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

    /// "Mei started this" comes from the plugin's record alone: matched on dashboard, bot and chat, never a Private
    /// chat's, and never guessed for one it doesn't know.
    @MainActor
    func testChatRowsSayWhichGuestStartedASharedChat() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        state.setActiveProfileForTesting("default")
        let far = UUID()
        func row(_ id: String, _ profile: String?, alternates: [String] = [], on dashboard: UUID? = nil) -> SessionSummary {
            var row = SessionSummary(id: id, alternateIds: alternates, title: "Mei started this", model: "Hermes", updatedLabel: "now",
                                     profile: profile, source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
            row.preview = "Plans"
            row.combinedDashboardID = dashboard
            return row
        }
        let shared: [[String: Any]] = [
            ["id": "shared", "bot": "atlas", "guest": "g_mei", "name": "Mei"],
            ["id": "own", "bot": "default", "guest": "g_mei", "name": "Mei"],
            ["id": "gone", "bot": "atlas", "guest": "g_x", "name": NSNull()],
            ["id": "private", "bot": "atlas", "guest": "g_ben", "name": "Ben"],
            ["id": 7]
        ]
        let answer: [String: Any] = ["shared_sessions": shared]
        state.acceptGuestPrivateSessions(["private"], starters: GuestsClient.starters(answer), for: try XCTUnwrap(state.beginGuestPrivateRead(on: id)))

        XCTAssertEqual(state.guestStarterLine(for: row("shared", "atlas")), "Mei started this")
        XCTAssertEqual(state.v2RowPreview(for: row("shared", "atlas")), "Mei started this · Plans")
        XCTAssertEqual(state.guestStarterLine(for: row("tip", "atlas", alternates: ["shared"])), "Mei started this")
        var compacted = row("tip", "atlas")
        compacted.lineageRootId = "shared"
        XCTAssertEqual(state.guestStarterLine(for: compacted), "Mei started this")
        XCTAssertEqual(state.guestStarterDetail(for: row("shared", "atlas")), "Mei started this · Hermes")
        XCTAssertNil(state.guestStarterDetail(for: row("unknown", "atlas")), "the row shows its model as before")
        XCTAssertEqual(state.guestStarterLine(for: row("own", nil)), "Mei started this", "a row naming no bot is the active one's")
        XCTAssertEqual(state.guestStarterLine(for: row("gone", "atlas")), "A guest started this")
        XCTAssertNil(state.guestStarterLine(for: row("shared", "default")), "another bot's chat with the same id")
        XCTAssertNil(state.guestStarterLine(for: row("private", "atlas")))
        XCTAssertNil(state.guestStarterLine(for: row("unknown", "atlas")))
        XCTAssertEqual(state.v2RowPreview(for: row("unknown", "atlas")), "Plans")
        XCTAssertNil(state.guestStarterLine(for: row("shared", "atlas", on: far)), "a second dashboard's same-named bot")
        state.applyGuestPrivateSessions([], starters: ["shared": GuestChatStarter(bot: "atlas", name: "Ben")], dashboard: far, generation: 1)
        XCTAssertEqual(state.guestStarterLine(for: row("shared", "atlas", on: far)), "Ben started this")
        XCTAssertNil(state.guestStarterLine(for: row("shared", nil, on: far)), "no bot named there: not guessed")
        let hit = SessionContentSearchHit(sessionID: "tip", lineageRootID: "shared", title: "", snippet: SessionSearchSnippet(runs: []),
                                          lastActive: nil, isArchived: false, profile: "atlas")
        XCTAssertEqual(state.guestStarterLine(for: hit), "Mei started this")

        // An older plugin says nothing, so nothing stays labelled.
        state.acceptGuestPrivateSessions([], starters: GuestsClient.starters(["guests": [], "private_sessions": [String]()]),
                                         for: try XCTUnwrap(state.beginGuestPrivateRead(on: id)))
        XCTAssertNil(state.guestStarterLine(for: row("shared", "atlas")))
    }

    /// A rename and a removal reach the chat rows at once, and a list read that began earlier can't bring the old name back.
    @MainActor
    func testChatRowsFollowARenamedAndARemovedGuest() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        var name: String? = "Mei"
        let client = GuestsClient(dashboardID: id) { _, method, body, _ in
            var row = Self.guestRow
            if method == "PATCH" { name = body?["name"] as? String }
            if method == "DELETE" { name = nil; return ["ok": true] }
            row["name"] = name ?? ""
            if method == "PATCH" { return ["ok": true, "guest": row] }
            let starter: [String: Any] = ["id": "shared", "bot": "atlas", "guest": "g_mei", "name": name.map { $0 as Any } ?? NSNull()]
            return ["guests": name == nil ? [[String: Any]]() : [row], "private_sessions": [String](), "shared_sessions": [starter]]
        }
        let model = OwnerGuestsModel(client: client)
        model.privacyState = state
        await model.load()
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei")
        let earlier = try XCTUnwrap(state.beginGuestPrivateRead(on: id))
        await model.setName("g_mei", "Mei Lin")
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei Lin")
        state.acceptGuestPrivateSessions([], starters: ["shared": GuestChatStarter(bot: "atlas", name: "Mei")], for: earlier)
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei Lin")
        let removed = await model.revoke("g_mei", deletePrivateChats: true)
        XCTAssertTrue(removed)
        XCTAssertEqual(state.guestChatStarters[id]?["shared"], GuestChatStarter(bot: "atlas", name: nil, guest: "g_mei"))
    }

    /// A rename answered only after its guest was removed leaves their chats without a name.
    @MainActor
    func testALateRenameDoesntNameARemovedGuest() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        let offline = GuestToggle(false), waiting = GuestToggle(false), release = GuestToggle(false)
        let client = GuestsClient(dashboardID: id) { _, method, body, _ in
            if method == "DELETE" { return ["ok": true] }
            if method == "PATCH" {
                waiting.value = true
                while !release.value { try await Task.sleep(nanoseconds: 10_000_000) }
                var row = Self.guestRow
                row["name"] = body?["name"] as? String
                return ["ok": true, "guest": row]
            }
            if offline.value { throw URLError(.notConnectedToInternet) }
            return ["guests": [Self.guestRow], "private_sessions": [String](),
                    "shared_sessions": [["id": "shared", "bot": "atlas", "guest": "g_mei", "name": "Mei"]]]
        }
        let model = OwnerGuestsModel(client: client)
        model.privacyState = state
        await model.load()
        offline.value = true
        let rename = Task { await model.setName("g_mei", "Mei Lin") }
        defer { rename.cancel() }
        try await waitUntil { waiting.value }
        // Settings opened again meanwhile: the screen that sent the rename still lists the guest.
        let reopened = OwnerGuestsModel(client: client)
        reopened.privacyState = state
        let removed = await reopened.revoke("g_mei", deletePrivateChats: false)
        XCTAssertTrue(removed)
        release.value = true
        await rename.value
        XCTAssertEqual(state.guestChatStarters[id]?["shared"], GuestChatStarter(bot: "atlas", name: nil, guest: "g_mei"))
    }

    /// The rows follow a rename and a removal the host confirmed also when the read after it fails; a refused rename changes nothing.
    @MainActor
    func testChatRowsFollowARenameWhoseReadFails() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        var offline = false, refuses = false
        let client = GuestsClient(dashboardID: id) { _, method, body, _ in
            if method == "GET" {
                if offline { throw URLError(.notConnectedToInternet) }
                return ["guests": [Self.guestRow], "private_sessions": [String](),
                        "shared_sessions": [["id": "shared", "bot": "atlas", "guest": "g_mei", "name": "Mei"],
                                            ["id": "bens", "bot": "atlas", "guest": "g_ben", "name": "Ben"]]]
            }
            if refuses { throw URLError(.notConnectedToInternet) }
            var row = Self.guestRow
            if let name = body?["name"] { row["name"] = name }
            return ["ok": true, "guest": row]
        }
        let model = OwnerGuestsModel(client: client)
        model.privacyState = state
        await model.load()
        offline = true
        refuses = true
        await model.setName("g_mei", "Mei Lin")
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei")
        // The chats heard of a newer name than Settings has: a refused rename doesn't take it back.
        state.renameGuestStarter("g_mei", to: "Mei L", on: id)
        await model.setName("g_mei", "Mei Lin")
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei L")
        refuses = false
        await model.setName("g_mei", "Mei Lin")
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei Lin")
        // A read begun before the rename answers late: its Private chats count, its old names don't.
        let begun = (state.guestPrivateReadGeneration[id] ?? 0) + 1
        state.guestPrivateReadGeneration[id] = begun
        state.renameGuestStarter("g_mei", to: "Mei Lin", on: id)
        state.applyGuestPrivateSessions(["hers"], starters: ["shared": GuestChatStarter(bot: "atlas", name: "Mei", guest: "g_mei")],
                                        dashboard: id, generation: begun)
        XCTAssertEqual(state.guestPrivateSessions[id], ["hers"])
        XCTAssertEqual(state.guestChatStarters[id]?["shared"]?.name, "Mei Lin")
        XCTAssertEqual(state.guestChatStarters[id]?["bens"]?.name, "Ben")
        let removed = await model.revoke("g_mei", deletePrivateChats: false)
        XCTAssertTrue(removed)
        XCTAssertEqual(state.guestChatStarters[id]?["shared"], GuestChatStarter(bot: "atlas", name: nil, guest: "g_mei"))
        XCTAssertEqual(state.guestChatStarters[id]?["bens"]?.name, "Ben")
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
        var compacted = row("20261220_tip")
        compacted.lineageRootId = "20261219_private"
        XCTAssertTrue(GuestsClient.isPrivate(compacted, in: hidden), "a host that names only its first session")
    }

    func testOwnerGuestRowSummary() throws {
        let guest = try XCTUnwrap(GuestsClient.guest(Self.guestRow))
        XCTAssertEqual(OwnerGuestRow.summary(guest, bots: [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli")]),
                       "Furina, Zhongli · Shared")
    }

    // MARK: - Missing grants (notifier#1836)

    private static func ownerGuestRow(bots: [String], stale: [String]?, revision: String?, commands: Bool = false) -> [String: Any] {
        var row = Self.guestRow
        row["bots"] = bots
        row["commands"] = commands
        if let stale { row["stale_bots"] = stale } else { row.removeValue(forKey: "stale_bots") }
        if let revision { row["grant_revision"] = revision } else { row.removeValue(forKey: "grant_revision") }
        return row
    }

    /// Missing fields (older plugin) are unknown, not authoritative stale; a present
    /// list (even empty) is authoritative and an opaque revision is only sent when valid.
    func testOwnerGuestDistinguishesMissingStaleFieldsFromAuthoritativeStale() throws {
        let stale = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["furina", "zhongli"], stale: ["zhongli"], revision: "rev_1")))
        XCTAssertEqual(stale.bots, ["furina", "zhongli"])
        XCTAssertEqual(stale.staleBots, ["zhongli"])
        XCTAssertEqual(stale.grantRevision, "rev_1")
        XCTAssertTrue(stale.hasStaleBots)

        let clean = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "")))
        XCTAssertEqual(clean.staleBots, [])
        XCTAssertFalse(clean.hasStaleBots)
        XCTAssertTrue(clean.knowsStaleBots)
        XCTAssertNil(clean.grantRevision)

        let old = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["furina", "hidden"], stale: nil, revision: nil)))
        XCTAssertNil(old.staleBots)
        XCTAssertFalse(old.knowsStaleBots)
        XCTAssertFalse(old.hasStaleBots)
        XCTAssertNil(old.grantRevision)

        var malformed = Self.ownerGuestRow(bots: ["furina", "zhongli"], stale: nil, revision: nil)
        malformed["stale_bots"] = ["zhongli", 3]
        XCTAssertNil(try XCTUnwrap(GuestsClient.guest(malformed)).staleBots, "malformed is not evidence of deletion")
        let subset = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["furina", "zhongli"], stale: ["zhongli", "ghost", "furina", "zhongli"], revision: nil)))
        XCTAssertEqual(subset.staleBots, ["zhongli", "furina"], "ordered subset of bots, deduped")
    }

    @MainActor
    func testClientSendsGrantRevisionOnlyWithBotsAndDeviceInvites() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { path, method, _ in
            if method == "GET" { return ["guests": [Self.guestRow], "private_sessions": []] }
            if method == "POST" { return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_1", "name": "Mei", "expires_at": 1]] }
            return ["guest": Self.guestRow]
        }
        let client = stub.client
        _ = try await client.update("g_mei", bots: ["furina"], grantRevision: "rev_1")
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["furina"], "grant_revision": "rev_1"] as NSDictionary)
        _ = try await client.update("g_mei", bots: ["furina"], grantRevision: nil)
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["furina"]] as NSDictionary)
        _ = try await client.update("g_mei", grantRevision: "rev_1", commands: true)
        XCTAssertEqual(stub.calls.last?.body, ["commands": true] as NSDictionary, "revision belongs only to bot edits")
        _ = try await client.invite(name: "Mei", mode: .shared, bots: ["furina"], guestID: "g_mei", owner: "Eric", grantRevision: "rev_1")
        XCTAssertEqual(stub.calls.last?.body, ["name": "Mei", "mode": "shared", "bots": ["furina"], "guest_id": "g_mei",
                                                "owner": "Eric", "grant_revision": "rev_1"] as NSDictionary)
        _ = try await client.invite(name: "Mei", mode: .shared, bots: ["furina"], guestID: nil, owner: "Eric", grantRevision: "rev_1")
        XCTAssertNil(stub.calls.last?.body?["grant_revision"], "a new guest invite has no guest revision")
    }

    @MainActor
    func testStaleAndConflictCopy() {
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("grant_changed", status: 409)),
                       "Access changed. Review the bots and try again.")
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("stale_bot", status: 409)),
                       "One of this guest's bots is no longer on this Hermes. Remove or replace it in the guest's settings, then try again.")
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("unknown_bot", status: 409)),
                       "One of those bots isn't on this Hermes anymore.")
        XCTAssertEqual(GuestsError.message(for: GuestsRouteStub.refusal("bot_not_ready", status: 409)),
                       "A bot here isn't set up for sharing yet. Open Settings > Multiplayer, pick it and tap Set up, then share again.")
    }

    /// Removing an authoritative missing bot needs no setup read and sends the guest's revision.
    @MainActor
    func testOwnerRemovesStaleBotWithoutSetupAndSendsRevision() async throws {
        let stub = GuestsRouteStub()
        var row = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")
        stub.answer = { path, method, body in
            if path == GuestsClient.path { return ["guests": [row], "private_sessions": []] }
            if path.hasPrefix(RoomSetupClient.path) { XCTFail("removal must not check setup"); throw DashboardTicketBridgeError.notReady }
            XCTAssertEqual(method, "PATCH")
            XCTAssertEqual(body?["grant_revision"] as? String, "rev_1")
            row = Self.ownerGuestRow(bots: body?["bots"] as? [String] ?? [], stale: [], revision: "rev_2")
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        await model.setBots("g_mei", ["furina"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina"])
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "PATCH"])
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["furina"], "grant_revision": "rev_1"] as NSDictionary)
    }

    /// A delayed pre-edit snapshot must not supply the next bot PATCH, including on hosts
    /// without grant revisions. Exercise the owner controls that share the confirmed row.
    @MainActor
    func testDelayedListBetweenRemovalsNeverRegrantsOnLegacyOrCurrentHost() async throws {
        for modern in [false, true] {
            var saved = Self.ownerGuestRow(bots: ["laifu", "kumo", "mei"], stale: modern ? [] : nil,
                                           revision: modern ? "r1" : nil)
            saved["devices"] = [["id": "dev-a"], ["id": "dev-b"]]
            saved["allowed"] = [["bot": "laifu", "pattern": "ls *"]]
            let waiting = GuestToggle(false)
            let release = GuestToggle(true)
            var sent: [NSDictionary] = []
            let client = GuestsClient { path, method, body, _ in
                if method == "GET" {
                    let snapshot = saved
                    waiting.value = true
                    while !release.value { try await Task.sleep(nanoseconds: 10_000_000) }
                    return ["guests": [snapshot], "private_sessions": []]
                }
                if method == "DELETE", path.hasSuffix("/devices/dev-a") {
                    saved["devices"] = [["id": "dev-b"]]
                    return ["ok": true]
                }
                if method == "DELETE", path.contains("/allowed?") {
                    saved["allowed"] = [[String: Any]]()
                } else {
                    XCTAssertEqual(method, "PATCH")
                    let fields = try XCTUnwrap(body)
                    sent.append(fields as NSDictionary)
                    if fields["bots"] != nil {
                        XCTAssertEqual(fields["grant_revision"] as? String, saved["grant_revision"] as? String)
                        if modern { saved["grant_revision"] = "r2" }
                    }
                    for (key, value) in fields where key != "grant_revision" { saved[key] = value }
                }
                return ["guest": saved]
            }
            let model = OwnerGuestsModel(client: client)
            let id = "g_mei"
            await model.load()
            waiting.value = false
            release.value = false
            let slow = Task { await model.load() }
            defer { slow.cancel() }
            try await waitUntil { waiting.value }
            await model.setBots(id, ["laifu", "mei"], expectedGrantRevision: model.guest(id)?.grantRevision)
            await model.setCommands(id, true)
            await model.setMode(id, .privateChats)
            await model.setDailyLimit(id, 10)
            await model.clearAllowed(id, OwnerGuest.Allowed(bot: "laifu", pattern: "ls *"))
            await model.removeDevice(id, device: "dev-a")
            release.value = true
            await slow.value
            let shown = try XCTUnwrap(model.guest(id))
            XCTAssertEqual(shown.bots, ["laifu", "mei"])
            XCTAssertEqual(shown.devices.map(\.id), ["dev-b"])
            XCTAssertTrue(shown.commands)
            XCTAssertEqual(shown.mode, .privateChats)
            XCTAssertEqual(shown.capPerDay, 10)
            XCTAssertTrue(shown.allowed.isEmpty)
            await model.setBots(id, shown.bots.filter { $0 != "mei" }, expectedGrantRevision: shown.grantRevision)
            await model.setName(id, "New name")
            XCTAssertEqual(sent.count, 6)
            let controls = sent.filter { $0["bots"] == nil }
            XCTAssertEqual(controls.map { $0.allKeys.compactMap { $0 as? String } },
                           [["commands"], ["mode"], ["cap_per_day"], ["name"]])
            XCTAssertEqual(saved["bots"] as? [String], ["laifu"])
            XCTAssertEqual(model.guest(id)?.bots, ["laifu"])
            XCTAssertNil(model.errors[id])
        }
    }

    @MainActor
    func testOlderGuestListCannotRestoreGuestAfterConflictOrRevoke() async throws {
        for revoke in [false, true] {
            let first = GuestToggle(true)
            let waiting = GuestToggle(false)
            let release = GuestToggle(false)
            let client = GuestsClient { _, method, _, _ in
                if method == "DELETE" { return ["ok": true] }
                if method == "PATCH" { throw GuestsRouteStub.refusal("grant_changed", status: 409) }
                if first.value {
                    first.value = false
                } else if !waiting.value {
                    waiting.value = true
                    while !release.value { try await Task.sleep(nanoseconds: 10_000_000) }
                } else {
                    return ["guests": [[String: Any]]()]
                }
                return ["guests": [Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")]]
            }
            let model = OwnerGuestsModel(client: client)
            await model.load()
            let slow = Task { await model.load() }
            defer { slow.cancel() }
            try await waitUntil { waiting.value }
            if revoke {
                await model.revoke("g_mei", deletePrivateChats: false)
            } else {
                await model.setBots("g_mei", ["furina"], expectedGrantRevision: "rev_1")
            }
            XCTAssertNil(model.guest("g_mei"))
            release.value = true
            await slow.value
            XCTAssertNil(model.guest("g_mei"))
            XCTAssertNil(model.errors["g_mei"])
        }
    }

    @MainActor
    func testSettingsCannotOverwriteNewerPrivateChatIDs() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(state.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        state.savedDashboardRegistry.activeDashboardID = id
        let waiting = GuestToggle(false)
        let release = GuestToggle(true)
        let offline = GuestToggle(false)
        let client = GuestsClient(dashboardID: id) { _, _, _, _ in
            if offline.value { throw DashboardTicketBridgeError.notReady }
            waiting.value = true
            while !release.value { try await Task.sleep(nanoseconds: 10_000_000) }
            return ["guests": [["id": "broken"]], "private_sessions": ["first"]]
        }
        let model = OwnerGuestsModel(client: client)
        model.privacyState = state
        await model.load()
        XCTAssertEqual(state.guestPrivateSessions[id], ["first"])
        XCTAssertNotNil(model.loadError)
        waiting.value = false
        release.value = false
        let slow = Task { await model.load() }
        defer { slow.cancel() }
        try await waitUntil { waiting.value }
        let newer = try XCTUnwrap(state.beginGuestPrivateRead(on: id))
        state.acceptGuestPrivateSessions(["first", "second"], for: newer)
        release.value = true
        await slow.value
        XCTAssertEqual(state.guestPrivateSessions[id], ["first", "second"])
        let chats = try XCTUnwrap(state.beginGuestPrivateRead(on: id))
        offline.value = true
        await model.load()
        state.acceptGuestPrivateSessions(["first", "second", "third"], for: chats)
        XCTAssertEqual(state.guestPrivateSessions[id], ["first", "second", "third"])

        // A Settings snapshot, including a non-nil empty set, predates a new All Profiles catalog.
        let empty = GuestsClient(dashboardID: id) { _, _, _, _ in ["guests": [], "private_sessions": [String]()] }
        let cleared = await state.readGuestExclusions(using: empty)
        XCTAssertTrue(cleared)
        XCTAssertEqual(state.guestPrivateSessions[id], [])
        let failed = await state.readGuestExclusions(using: client)
        XCTAssertFalse(failed, "do not publish a new catalog using an old Settings snapshot")
        offline.value = false
        let fresh = await state.readGuestExclusions(using: client)
        XCTAssertTrue(fresh)
        XCTAssertEqual(state.guestPrivateSessions[id], ["first"])

        // An incomplete field never means an authoritative empty exclusion set.
        var reply: [String: Any] = ["guests": [], "private_sessions": ["second"]]
        let variable = GuestsClient(dashboardID: id) { _, _, _, _ in reply }
        let settings = OwnerGuestsModel(client: variable)
        settings.privacyState = state
        await settings.load()
        for field in [nil, "malformed"] as [String?] {
            reply["private_sessions"] = field
            await settings.load()
            XCTAssertEqual(settings.privateSessions, ["second"])
            XCTAssertEqual(state.guestPrivateSessions[id], ["second"])
            let ready = await state.readGuestExclusions(using: variable)
            XCTAssertFalse(ready)
        }
        reply["private_sessions"] = [String]()
        await settings.load()
        XCTAssertEqual(settings.privateSessions, [])
        XCTAssertEqual(state.guestPrivateSessions[id], [])
    }

    @MainActor
    func testQueuedLimitFailureRollsBackToRecoveredGrant() async throws {
        let gate = GuestToggle(false)
        let waiting = GuestToggle(false)
        var reads = 0
        let client = GuestsClient { _, method, body, _ in
            if method == "PATCH" {
                if body?["bots"] != nil { throw GuestsRouteStub.refusal("grant_changed", status: 409) }
                XCTAssertEqual(body?["cap_per_day"] as? Int, 10)
                throw DashboardTicketBridgeError.notReady
            }
            reads += 1
            if reads == 1 {
                return ["guests": [Self.ownerGuestRow(bots: ["laifu", "kumo"], stale: [], revision: "r1")]]
            }
            waiting.value = true
            while !gate.value { try await Task.sleep(nanoseconds: 10_000_000) }
            return ["guests": [Self.ownerGuestRow(bots: ["laifu"], stale: [], revision: "r2")]]
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let bots = Task { await model.setBots("g_mei", ["laifu"], expectedGrantRevision: "r1") }
        defer { bots.cancel() }
        try await waitUntil { waiting.value }
        let limit = Task { await model.setDailyLimit("g_mei", 10) }
        try await waitUntil { model.guest("g_mei")?.capPerDay == 10 }
        gate.value = true
        await bots.value
        await limit.value
        XCTAssertEqual(model.guest("g_mei")?.bots, ["laifu"])
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "r2")
        XCTAssertNil(model.guest("g_mei")?.capPerDay)
    }

    @MainActor
    func testPartialOwnerListStillShowsGoodGuestsAndPrivateIDs() async {
        let stub = GuestsRouteStub()
        stub.answer = { _, _, _ in
            ["guests": [Self.guestRow, ["id": "broken"]], "private_sessions": ["hidden"]]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        XCTAssertEqual(model.guests.map(\.id), ["g_mei"])
        XCTAssertEqual(model.privateSessions, ["hidden"])
        XCTAssertNotNil(model.loadError)
    }

    @MainActor
    func testNewerFailedReadDoesNotDiscardConflictRecovery() async throws {
        let first = GuestToggle(true)
        let waiting = GuestToggle(false)
        let release = GuestToggle(false)
        let client = GuestsClient { _, method, _, _ in
            if method == "PATCH" { throw GuestsRouteStub.refusal("grant_changed", status: 409) }
            if first.value {
                first.value = false
                return ["guests": [Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")]]
            }
            if waiting.value { throw DashboardTicketBridgeError.notReady }
            waiting.value = true
            while !release.value { try await Task.sleep(nanoseconds: 10_000_000) }
            return ["guests": [Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "rev_2")]]
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let edit = Task { await model.setBots("g_mei", ["furina"], expectedGrantRevision: "rev_1") }
        defer { edit.cancel() }
        try await waitUntil { waiting.value }
        await model.load()
        release.value = true
        await edit.value
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        XCTAssertNotNil(model.loadError)
    }

    @MainActor
    func testMalformedConflictReloadPreservesGuestUntilCompleteRetry() async throws {
        let stub = GuestsRouteStub()
        let first = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")
        var reads = 0
        stub.answer = { _, method, _ in
            if method == "PATCH" { throw GuestsRouteStub.refusal("grant_changed", status: 409) }
            reads += 1
            if reads == 1 { return ["guests": [first]] }
            if reads == 2 || reads == 3 { return ["guests": [["id": "g_mei"]], "private_sessions": ["hidden"]] }
            return ["guests": [[String: Any]]()]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        await model.setBots("g_mei", ["furina"], expectedGrantRevision: "rev_1")
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "ghost"])
        let privacy = try await stub.client.list(requireCompleteGuests: false)
        XCTAssertEqual(privacy.privateSessions, ["hidden"])
        await model.load()
        XCTAssertNil(model.loadError)
        XCTAssertNil(model.guest("g_mei"))
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "PATCH", "GET", "GET", "GET"])
    }

    @MainActor
    func testGrantConflictReloadDistinguishesOfflineFromRemoved() async {
        for offline in [true, false] {
            let stub = GuestsRouteStub()
            let first = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")
            var initial = true
            var failNext = offline
            stub.answer = { path, method, _ in
                if path == GuestsClient.path {
                    if initial { initial = false; return ["guests": [first]] }
                    if failNext { failNext = false; throw DashboardTicketBridgeError.notReady }
                    return ["guests": [[String: Any]]()]
                }
                XCTAssertEqual(method, "PATCH")
                throw GuestsRouteStub.refusal("grant_changed", status: 409)
            }
            let model = OwnerGuestsModel(client: stub.client)
            await model.load()
            await model.setBots("g_mei", ["furina"], expectedGrantRevision: "rev_1")
            XCTAssertEqual(stub.calls.map(\.method), ["GET", "PATCH", "GET"])
            XCTAssertEqual(model.guest("g_mei") != nil, offline)
            XCTAssertEqual(model.loadError != nil, offline)
            if offline {
                await model.setBots("g_mei", ["furina"], expectedGrantRevision: "rev_1")
                XCTAssertNil(model.loadError)
                XCTAssertNil(model.guest("g_mei"))
            }
        }
    }

    @MainActor
    func testGrantChangedReloadsAndNeverRetries() async throws {
        let stub = GuestsRouteStub()
        var reads = 0
        let first = Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "rev_1")
        let changed = Self.ownerGuestRow(bots: ["furina", "nahida"], stale: [], revision: "rev_2")
        stub.answer = { path, method, _ in
            if path == GuestsClient.path {
                reads += 1
                return ["guests": [reads == 1 ? first : changed], "private_sessions": []]
            }
            if path.hasPrefix(RoomSetupClient.path) { return GuestsRouteStub.sharingState("zhongli") }
            XCTAssertEqual(method, "PATCH")
            throw GuestsRouteStub.refusal("grant_changed", status: 409)
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        await model.setBots("g_mei", ["furina", "zhongli"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "nahida"], "shows the host's row, not the stale draft")
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        XCTAssertEqual(model.errors["g_mei"], "Access changed. Review the bots and try again.")
        XCTAssertEqual(model.grantReloaded["g_mei"], 1)
        XCTAssertEqual(stub.calls.filter { $0.method == "PATCH" }.count, 1, "never silently retries")
        XCTAssertEqual(stub.calls.first { $0.method == "PATCH" }?.body?["grant_revision"] as? String, "rev_1")
    }

    /// Adding a ready replacement first, then removing the stale bot, keeps the last-bot rule.
    @MainActor
    func testAllStaleGuestAddsReplacementThenRemovesStale() async throws {
        let stub = GuestsRouteStub()
        var row = Self.ownerGuestRow(bots: ["ghost"], stale: ["ghost"], revision: "rev_1")
        stub.answer = { path, method, body in
            if path == GuestsClient.path { return ["guests": [row], "private_sessions": []] }
            if path.hasPrefix(RoomSetupClient.path) { return GuestsRouteStub.sharingState("work") }
            XCTAssertEqual(method, "PATCH")
            let bots = body?["bots"] as? [String] ?? []
            row = Self.ownerGuestRow(bots: bots, stale: bots.contains("ghost") ? ["ghost"] : [], revision: bots.count == 1 ? "rev_3" : "rev_2")
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        let allStale = try XCTUnwrap(model.guest("g_mei"))
        XCTAssertEqual(OwnerGuestsModel.staleGuidance(allStale),
                       "This guest only has missing bots. Add a bot that's ready to share, save, then remove the missing bot — or revoke this guest.")
        await model.setBots("g_mei", [])
        XCTAssertEqual(stub.calls.map(\.method), ["GET"], "last-bot rule keeps the sole stale bot until a replacement is saved")
        await model.setBots("g_mei", ["ghost", "work"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["ghost", "work"])
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["ghost", "work"], "grant_revision": "rev_1"] as NSDictionary)
        await model.setBots("g_mei", ["work"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["work"])
        XCTAssertNil(model.guest("g_mei")?.staleBots?.first)
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["work"], "grant_revision": "rev_2"] as NSDictionary)
        XCTAssertEqual(stub.calls.filter { $0.path.hasPrefix(RoomSetupClient.path) }.map(\.path),
                       [RoomSetupClient.path + "?profile=work"], "removal never checks setup")
    }

    /// A hidden live bot is not missing, can be removed without setup, and does not block device invites.
    @MainActor
    func testHiddenLiveBotIsNotMissingAndCanBeRemoved() async throws {
        let stub = GuestsRouteStub()
        var row = Self.ownerGuestRow(bots: ["furina", "hidden"], stale: [], revision: "rev_1")
        stub.answer = { path, method, body in
            if path == GuestsClient.path { return ["guests": [row], "private_sessions": []] }
            if path.hasPrefix(RoomSetupClient.path) { return GuestsRouteStub.sharingState("hidden") }
            XCTAssertEqual(method, "PATCH")
            row = Self.ownerGuestRow(bots: body?["bots"] as? [String] ?? [], stale: [], revision: "rev_2")
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        let guest = try XCTUnwrap(model.guest("g_mei"))
        XCTAssertFalse(guest.hasStaleBots)
        XCTAssertNil(OwnerGuestsModel.staleGuidance(guest))
        XCTAssertEqual(OwnerGuestRow.summary(guest, bots: [GuestBot(id: "furina", name: "Furina")]),
                       "Furina, hidden · Shared")
        await model.setBots("g_mei", ["furina"])
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina"])
        XCTAssertEqual(stub.calls.map(\.method), ["GET", "PATCH"])
        XCTAssertEqual(stub.calls.last?.body, ["bots": ["furina"], "grant_revision": "rev_1"] as NSDictionary)
    }

    /// An older plugin's missing field is never treated as deletion and receives no revision.
    @MainActor
    func testOlderPluginMissingStaleFieldKeepsGrantsAndSendsNoRevision() async throws {
        let stub = GuestsRouteStub()
        var row = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: nil, revision: nil)
        stub.answer = { path, method, body in
            if path == GuestsClient.path { return ["guests": [row], "private_sessions": []] }
            if path.hasPrefix(RoomSetupClient.path) {
                let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                return GuestsRouteStub.sharingState(profile)
            }
            if method == "POST" { return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_1", "name": "Mei", "expires_at": 1]] }
            XCTAssertEqual(method, "PATCH")
            row = Self.ownerGuestRow(bots: body?["bots"] as? [String] ?? [], stale: nil, revision: nil)
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        let guest = try XCTUnwrap(model.guest("g_mei"))
        XCTAssertFalse(guest.knowsStaleBots)
        XCTAssertFalse(guest.hasStaleBots)
        XCTAssertEqual(OwnerGuestRow.summary(guest, bots: [GuestBot(id: "furina", name: "Furina")]),
                       "Furina, ghost · Shared", "not marked missing without an authoritative field")
        await model.setBots("g_mei", ["furina"])
        XCTAssertNil(stub.calls.last?.body?["grant_revision"])

        // Keep the pre-edit row for the device-invite sheet's reconcile read.
        row = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: nil, revision: nil)
        let share = ShareWithGuestModel(bot: nil, allBots: [GuestBot(id: "furina", name: "Furina")], client: stub.client,
                                        owner: "Eric", guest: guest)
        XCTAssertFalse(share.blockedByStale)
        await share.checks.check(["furina", "ghost"])
        XCTAssertTrue(share.canMake)
        await share.make()
        XCTAssertEqual(stub.calls.last?.method, "POST")
        XCTAssertNil(stub.calls.last?.body?["grant_revision"])
    }

    /// A stale guest's device invite is blocked until the owner repairs the guest, then uses the new revision.
    @MainActor
    func testDeviceInviteBlockedUntilStaleBotsRepaired() async throws {
        let stub = GuestsRouteStub()
        let staleGuest = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")))
        let repaired = Self.ownerGuestRow(bots: ["furina", "zhongli"], stale: [], revision: "rev_2")
        stub.answer = { path, _, _ in
            if path == GuestsClient.path { return ["guests": [repaired], "private_sessions": []] }
            if path.hasPrefix(RoomSetupClient.path) {
                let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                return GuestsRouteStub.sharingState(profile)
            }
            return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_2", "name": "Mei", "expires_at": 1]]
        }
        let share = ShareWithGuestModel(bot: nil, allBots: [GuestBot(id: "furina", name: "Furina")], client: stub.client,
                                        owner: "Eric", guest: staleGuest)
        XCTAssertTrue(share.blockedByStale)
        XCTAssertFalse(share.canMake)
        await share.make()
        XCTAssertTrue(stub.calls.isEmpty, "no read, check or invite while stale")
        _ = await share.refreshGuest()
        XCTAssertFalse(share.blockedByStale)
        await share.checks.check(["furina", "zhongli"])
        XCTAssertTrue(share.canMake)
        await share.make()
        XCTAssertEqual(stub.calls.last?.method, "POST")
        XCTAssertEqual(stub.calls.last?.body?["grant_revision"] as? String, "rev_2")
        XCTAssertEqual(stub.calls.last?.body?["bots"] as? [String], ["furina", "zhongli"])
    }

    /// A device-invite conflict reloads once, never retries, and only a later explicit try uses the new revision.
    @MainActor
    func testDeviceInviteGrantChangedReloadsAndOnlyRetriesExplicitly() async throws {
        let stub = GuestsRouteStub()
        var reads = 0
        var posts = 0
        let first = Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "rev_1")
        let changed = Self.ownerGuestRow(bots: ["furina", "zhongli"], stale: [], revision: "rev_2")
        stub.answer = { path, method, body in
            if path == GuestsClient.path {
                reads += 1
                return ["guests": [reads == 1 ? first : changed], "private_sessions": []]
            }
            if path.hasPrefix(RoomSetupClient.path) {
                let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                return GuestsRouteStub.sharingState(profile)
            }
            XCTAssertEqual(method, "POST")
            posts += 1
            if posts == 1 { throw GuestsRouteStub.refusal("grant_changed", status: 409) }
            XCTAssertEqual(body?["grant_revision"] as? String, "rev_2")
            return ["url": GuestInvite.prefix + "abc", "invite": ["id": "inv_2", "name": "Mei", "expires_at": 1]]
        }
        let guest = try XCTUnwrap(GuestsClient.guest(first))
        let share = ShareWithGuestModel(bot: nil, allBots: [GuestBot(id: "furina", name: "Furina"),
                                                           GuestBot(id: "zhongli", name: "Zhongli")],
                                        client: stub.client, owner: "Eric", guest: guest)
        await share.make()
        XCTAssertEqual(posts, 1, "conflict is not retried")
        XCTAssertEqual(share.phase, .asking)
        XCTAssertEqual(share.error, "Access changed. Review the bots and try again.")
        XCTAssertEqual(share.bots.map(\.id), ["furina", "zhongli"])
        XCTAssertEqual(share.grantRevision, "rev_2")
        await share.make()
        XCTAssertEqual(posts, 2)
        guard case .code(_) = share.phase else { return XCTFail("expected invite code, got \(share.phase)") }
    }

    /// A failed list read keeps the confirmed stale state and never infers deletion from the roster.
    @MainActor
    func testFailedGuestListReadKeepsStaleState() async throws {
        let stub = GuestsRouteStub()
        var fail = false
        let row = Self.ownerGuestRow(bots: ["furina", "ghost"], stale: ["ghost"], revision: "rev_1")
        stub.answer = { path, _, _ in
            if path == GuestsClient.path {
                if fail { throw DashboardTicketBridgeError.notReady }
                return ["guests": [row], "private_sessions": []]
            }
            return ["guest": row]
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        fail = true
        await model.load()
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "ghost"])
        XCTAssertEqual(model.guest("g_mei")?.staleBots, ["ghost"])
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_1")
        XCTAssertNotNil(model.loadError)
    }

    /// A same-key replacement is never selected again as if it were the new bot.
    @MainActor
    func testMissingBotCannotBeSilentlyReadded() throws {
        XCTAssertEqual(OwnerGuestsModel.draftBots(ids: ["furina"], current: ["furina", "same"], stale: ["same"]), ["furina"])
        XCTAssertEqual(OwnerGuestsModel.draftBots(ids: ["furina", "same"], current: ["furina"], stale: ["same"]), ["furina"])
        XCTAssertEqual(OwnerGuestsModel.draftBots(ids: ["furina", "same", "work"], current: ["furina"], stale: ["same"]),
                       ["furina", "work"])
        XCTAssertEqual(OwnerGuestsModel.draftBots(ids: ["furina", "same"], current: ["furina", "same"], stale: ["same"]),
                       ["furina", "same"], "keeping an existing grant is unchanged")
        let stale = try XCTUnwrap(GuestsClient.guest(Self.ownerGuestRow(bots: ["same"], stale: ["same"], revision: "rev_1")))
        let share = ShareWithGuestModel(bot: nil, allBots: [GuestBot(id: "same", name: "Replacement")],
                                        client: GuestsRouteStub().client, owner: "Host", guest: stale)
        XCTAssertEqual(share.botLabel, "same (missing)")
        XCTAssertEqual(share.howTheyShare, "How they share same (missing)")
        XCTAssertEqual(OwnerGuestRow.summary(stale, bots: [GuestBot(id: "same", name: "Replacement")]),
                       "same (missing) · Shared")
        XCTAssertEqual(OwnerGuestsModel.staleGuidance(stale),
                       "This guest only has missing bots. Add a bot that's ready to share, save, then remove the missing bot — or revoke this guest.")
    }

    /// A draft started before a competing grant change is refused, never rebased onto the newer revision.
    @MainActor
    func testStaleDraftRefusedWhenConfirmedGrantMovedBeforeSend() async throws {
        let stub = GuestsRouteStub()
        var reads = 0
        let original = Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "rev_1")
        let competing = Self.ownerGuestRow(bots: ["furina", "nahida"], stale: [], revision: "rev_2")
        stub.answer = { path, method, _ in
            if path == GuestsClient.path {
                reads += 1
                return ["guests": [reads == 1 ? original : competing], "private_sessions": []]
            }
            if path.hasPrefix(RoomSetupClient.path) {
                XCTFail("a stale draft must not check setup")
                throw DashboardTicketBridgeError.notReady
            }
            XCTFail("a stale draft must not send \(method)")
            throw GuestsRouteStub.refusal("unexpected", status: 500)
        }
        let model = OwnerGuestsModel(client: stub.client)
        await model.load()
        let draftRevision = try XCTUnwrap(model.guest("g_mei")).grantRevision
        XCTAssertEqual(draftRevision, "rev_1")
        await model.load() // a competing edit landed on the host after the draft began
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        await model.setBots("g_mei", ["furina", "zhongli"], expectedGrantRevision: draftRevision)
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "nahida"], "shows the host's newer grant, not the stale draft")
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        XCTAssertEqual(model.errors["g_mei"], "Access changed. Review the bots and try again.")
        XCTAssertEqual(model.grantReloaded["g_mei"], 1)
        XCTAssertEqual(stub.calls.filter { $0.method == "PATCH" }.count, 0)
        XCTAssertTrue(stub.calls.allSatisfy { $0.path == GuestsClient.path })
    }

    /// A bot draft queued behind an earlier grant conflict is refused, not rebased and sent.
    @MainActor
    func testQueuedStaleDraftAfterConflictIsNotRebased() async throws {
        let first = Self.ownerGuestRow(bots: ["furina"], stale: [], revision: "rev_1")
        let changed = Self.ownerGuestRow(bots: ["furina", "nahida"], stale: [], revision: "rev_2")
        var reads = 0
        var patches = 0
        let patchStarted = GuestToggle(false)
        let patchGate = GuestToggle(false)
        let client = GuestsClient { path, method, body, _ in
            if path == GuestsClient.path {
                reads += 1
                return ["guests": [reads == 1 ? first : changed], "private_sessions": []]
            }
            if path.hasPrefix(RoomSetupClient.path) {
                let profile = URLComponents(string: path)?.queryItems?.first?.value ?? "default"
                return GuestsRouteStub.sharingState(profile)
            }
            XCTAssertEqual(method, "PATCH")
            patches += 1
            patchStarted.value = true
            while !patchGate.value { try await Task.sleep(nanoseconds: 10_000_000) }
            _ = body
            throw GuestsRouteStub.refusal("grant_changed")
        }
        let model = OwnerGuestsModel(client: client)
        await model.load()
        let draftRevision = try XCTUnwrap(model.guest("g_mei")).grantRevision
        let firstSave = Task { await model.setBots("g_mei", ["furina", "zhongli"], expectedGrantRevision: draftRevision) }
        try await waitUntil { patchStarted.value }
        let secondSave = Task { await model.setBots("g_mei", ["furina", "zhongli"], expectedGrantRevision: draftRevision) }
        try await Task.sleep(nanoseconds: 20_000_000)
        patchGate.value = true
        await firstSave.value
        await secondSave.value
        XCTAssertEqual(patches, 1, "the queued stale draft must not be rebased onto rev_2 and sent")
        XCTAssertEqual(model.guest("g_mei")?.bots, ["furina", "nahida"])
        XCTAssertEqual(model.guest("g_mei")?.grantRevision, "rev_2")
        XCTAssertNotNil(model.errors["g_mei"])
        XCTAssertGreaterThanOrEqual(model.grantReloaded["g_mei"] ?? 0, 1)
    }
}

extension OwnerGuestsModel {
    /// A draft started from the grant on screen now. The app always says which one it started from.
    func setBots(_ id: String, _ bots: [String]) async {
        await setBots(id, bots, expectedGrantRevision: guest(id)?.grantRevision)
    }
}
