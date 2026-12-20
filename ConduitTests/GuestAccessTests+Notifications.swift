//
//  GuestAccessTests+Notifications.swift
//  ConduitTests
//
//  Guest access stage 3: notifications (GuestNotifications) with a fake push
//  service, a tapped guest push's route, and the chat's stage 3 pieces:
//  the + and mic only for an owner whose plugin takes files, card follow-ups
//  sent as messages, a send that waits for every file.
//

import XCTest
@testable import Conduit

@MainActor
final class GuestFakePush: GuestPushPairing {
    var saved: [(kid: String, gatewayID: String, dashboardID: UUID)] = []
    var removed: [String] = []
    var dashboards: [UUID] = []
    var refuseSave = false

    func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String) {
        dashboards.append(dashboardID)
        return ("ABCDE-FGHIJ", URL(string: "https://push.milim.dev")!, "inst_0123456789")
    }

    func saveGuestKey(kid: String, secret: Data, installationID: String, gatewayID: String, dashboardID: UUID) -> Bool {
        guard !refuseSave else { return false }
        saved.append((kid, gatewayID, dashboardID))
        return true
    }

    var dropped: [String] = []

    func removeGuestKey(kid: String) { removed.append(kid) }
    func dropGuestPairing(kid: String) { dropped.append(kid) }
    var droppedGateways: [String] = []
    func dropGuestGateway(_ gatewayID: String) { droppedGateways.append(gatewayID) }
    func holdsGuestKey(kid: String) -> Bool { saved.contains { $0.kid == kid } && !removed.contains(kid) }
}

/// A session the owner revoked while its `guest.push` was out.
@MainActor
final class GuestRevokedMidPush: GuestPushRegistering {
    var access: GuestAccess
    var isLive = true
    /// The key the claim named, so the test can check it's retired.
    var claimedKid: String?
    init(access: GuestAccess) { self.access = access }
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String {
        claimedKid = kid
        isLive = false
        return "gw-1"
    }
    func update(_ change: (inout GuestAccess) -> Void) { change(&access) }
}

extension GuestAccessTests {
    @MainActor
    func testARevokeDuringTurnOnKeepsNoKey() async throws {
        let session = GuestRevokedMidPush(access: try Self.access())
        let push = GuestFakePush()
        let error = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(error, GuestNotifications.couldNotTurnOn)
        XCTAssertTrue(push.saved.isEmpty)
        XCTAssertEqual(push.droppedGateways, ["gw-1"])
        XCTAssertNil(session.access.pushKid)
        // A push the relay already sealed for the claimed key opens the guest home.
        let kid = try XCTUnwrap(session.claimedKid)
        XCTAssertTrue(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: kid)))
    }

    static func pushOK(_ opened: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        opened.kind == "guest.push" ? ok(opened, .obj(["push": .bool(true), "gateway_id": .string("gw-1")])) : []
    }

    @MainActor
    func testTurnOnSavesTheKeyUnderTheOwnersGateway() async throws {
        let (session, _, store, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        let error = await GuestNotifications.turnOn(session, push: push)
        XCTAssertNil(error)
        let dashboard = try XCTUnwrap(session.access.pushDashboardID)
        XCTAssertEqual(push.dashboards, [dashboard])
        XCTAssertEqual(push.saved.first?.gatewayID, "gw-1")
        XCTAssertEqual(push.saved.first?.dashboardID, dashboard)
        XCTAssertEqual(session.access.pushKid, push.saved.first?.kid)
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.pushKid, push.saved.first?.kid)
    }

    @MainActor
    func testTheKeyRecordNamesNoProfile() throws {
        // The record PushNotificationService saves for a guest pairing.
        let record = E2EKeyRecord(kid: NotificationE2E.newKid(), secret: Data(count: 32), installationID: "inst", gatewayID: "gw-1",
                                  dashboardID: UUID().uuidString, profile: nil, createdAt: Date())
        XCTAssertNil(record.profile)
        XCTAssertEqual(record.gatewayID, "gw-1")
    }

    @MainActor
    func testTurnOnTwiceReplacesTheKey() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        _ = await GuestNotifications.turnOn(session, push: push)
        let first = try XCTUnwrap(session.access.pushKid)
        let dashboard = session.access.pushDashboardID
        _ = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(push.saved.count, 2)
        XCTAssertEqual(push.removed, [first])
        XCTAssertNotEqual(session.access.pushKid, first)
        // One pairing id per owner, kept.
        XCTAssertEqual(session.access.pushDashboardID, dashboard)
    }

    @MainActor
    func testARelayRefusalSaysSo() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("relay_refused")]))]
        })
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        let error = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(error, GuestNotifications.couldNotTurnOn)
        XCTAssertTrue(push.saved.isEmpty)
        XCTAssertNil(session.access.pushKid)
    }

    @MainActor
    func testTurnOffRemovesTheKey() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        _ = await GuestNotifications.turnOn(session, push: push)
        let kid = try XCTUnwrap(session.access.pushKid)
        XCTAssertTrue(GuestNotifications.isOn(session.access, push: push))
        GuestNotifications.turnOff(session, push: push)
        XCTAssertEqual(push.removed, [kid])
        XCTAssertNil(session.access.pushKid)
        XCTAssertFalse(GuestNotifications.isOn(session.access, push: push))
    }

    /// A key that couldn't be saved: the claimed pairing goes, and nothing says On.
    @MainActor
    func testAKeyThatCantBeSavedDropsThePairing() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        push.refuseSave = true
        let words = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(words, GuestNotifications.couldNotTurnOn)
        XCTAssertEqual(push.droppedGateways, ["gw-1"])
        XCTAssertNil(session.access.pushKid)
    }

    /// Off stops the owner's pushes at the relay: the device drops the pairing itself.
    @MainActor
    func testTurnOffDropsTheRelayPairing() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        _ = await GuestNotifications.turnOn(session, push: push)
        let kid = try XCTUnwrap(session.access.pushKid)
        GuestNotifications.turnOff(session, push: push)
        XCTAssertEqual(push.dropped, [kid])
    }

    /// The app's own notifications turned off took the key: the switch says Off, not On.
    @MainActor
    func testAKeyRemovedElsewhereShowsOff() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        _ = await GuestNotifications.turnOn(session, push: push)
        push.removed.append(try XCTUnwrap(session.access.pushKid))
        XCTAssertFalse(GuestNotifications.isOn(session.access, push: push))
    }

    func testRouteReadsGuestBotAndChat() throws {
        let inbox = try Self.keys("owner").inbox
        let route = GuestNotifications.route(["guest": inbox, "profile_name": "furina", "session_id": "c1", "type": "response.ready"])
        XCTAssertEqual(route, GuestRoute(owner: inbox, bot: "furina", chat: "c1"))
        XCTAssertNil(GuestNotifications.route(["profile": "furina", "session_id": "c1"]))
        XCTAssertNil(GuestNotifications.route(["guest": "../x", "session_id": "c1"]))
    }

    @MainActor
    func testATapForAGoneOwnerOpensGuestHome() throws {
        let app = GuestApp(store: GuestAccessStore(), mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: GuestTestClock()) })
        let inbox = try Self.keys("stranger").inbox
        app.open(GuestRoute(owner: inbox, bot: "furina", chat: "c1"))
        XCTAssertNil(app.openRoute)
        XCTAssertEqual(app.homeGeneration, 1)
        // A push sealed for a removed key opens the home the same way.
        app.open(GuestRoute(owner: "", bot: nil, chat: nil))
        XCTAssertEqual(app.homeGeneration, 2)
    }

    @MainActor
    func testLeaveRemovesTheKeyAndTheCache() async throws {
        var access = try Self.access()
        access.pushKid = "0123456789abcdef0123456789abcdef"
        let store = GuestAccessStore()
        store.save(access)
        let record = E2EKeyRecord(kid: access.pushKid!, secret: Data(count: 32), installationID: "inst", gatewayID: "gw-1",
                                  dashboardID: UUID().uuidString, profile: nil, createdAt: Date())
        let keys = PushNotificationService.e2eKeyStore
        keys.save(record)
        let cache = GuestDownloads.defaultRoot.appendingPathComponent(access.ownerInbox, isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let app = GuestApp(store: store, mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: GuestTestClock()) })
        await app.leave(ownerInbox: access.ownerInbox)
        XCTAssertFalse(keys.records().contains { $0.kid == record.kid })
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        // A push sealed for that key, tapped after the leave, is still known as a guest's.
        XCTAssertTrue(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: record.kid)))
    }

    /// A push sealed for a key, as the relay delivers it (its bytes aren't opened here).
    static func sealedPush(kid: String) -> [AnyHashable: Any] {
        [NotificationE2E.userInfoKey: ["v": 1, "kid": kid, "msg": "m1", "iat": 1_797_600_000, "tok": "0123456789abcdef", "z": 0,
                                       "req": "", "n": NotificationE2E.base64URL(Data(count: 12)),
                                       "ct": NotificationE2E.base64URL(Data(count: 16))] as [String: Any],
         "conduit": ["type": "response.ready"]]
    }

    /// Off: a push sealed for the key it removed opens the guest home, never a dashboard.
    @MainActor
    func testATapOnAPushForAKeyTurnedOffIsAGuests() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        _ = await GuestNotifications.turnOn(session, push: push)
        let kid = try XCTUnwrap(session.access.pushKid)
        XCTAssertFalse(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: kid)))
        GuestNotifications.turnOff(session, push: push)
        XCTAssertTrue(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: kid)))
        XCTAssertFalse(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: NotificationE2E.newKid())))
    }

    // MARK: - The chat (stage 3)

    @MainActor
    func chatFixture(features: [String]?) throws -> (GuestChatModel, GuestSession, GuestFakeOwnerMailbox) {
        var access = try Self.access()
        access.featureList = features
        let store = GuestAccessStore()
        store.save(access)
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        mailbox.respond = Self.acceptOnly
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now }, requestWait: 0.3)
        session.start()
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                   uploadsRoot: Self.tempRoot(), now: { clock.now })
        return (model, session, mailbox)
    }

    @MainActor
    func testNoFeaturesKeepsTheTextComposer() throws {
        let (model, session, _) = try chatFixture(features: nil)
        defer { session.stop() }
        XCTAssertFalse(model.takesFiles)
        XCTAssertFalse(session.access.takesPush)
    }

    @MainActor
    func testFilesFeatureShowsPlusAndMic() throws {
        let (model, session, _) = try chatFixture(features: ["files", "push"])
        defer { session.stop() }
        XCTAssertTrue(model.takesFiles)
        XCTAssertTrue(session.access.takesPush)
    }

    @MainActor
    func testACardFollowUpSendsAsAMessage() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        var sent: [String] = []
        let context = GuestCardsView.context(chat: "c_1", canSend: true) { text in sent.append(text) }
        XCTAssertNil(context.tap)
        context.send("Show me more")
        XCTAssertEqual(sent, ["Show me more"])
        // The view's follow-up sends through the model, as the guest's own words, with no files.
        let sentMore = await model.send(text: "Show me more", uploads: [], voice: nil)
        XCTAssertTrue(sentMore)
        XCTAssertEqual(mailbox.sent.last?.opened.body["text"]?.string, "Show me more")
        XCTAssertNil(mailbox.sent.last?.opened.body["files"])
    }

    func testMissingPicturesDrawsOnePlaceholderEach() {
        let message = GuestMessage(id: 1, role: "assistant", text: "", at: Date(), author: nil, truncated: false, missingPictures: 3)
        XCTAssertEqual(message.missingPictures, 3)
        XCTAssertTrue(message.files.isEmpty)
    }

    func testSendIsOffWhileAnItemIsStillStaging() {
        let item = GuestUploadItem(id: GuestFilesProtocol.newUploadID(), name: "a.png", size: 1, kind: .image,
                                   url: URL(fileURLWithPath: "/tmp/a"), state: .sending(sent: 0, of: 1))
        XCTAssertFalse(GuestComposer.canSend(draft: "Hi", items: [item], sending: false))
        var staged = item
        staged.state = .staged
        XCTAssertTrue(GuestComposer.canSend(draft: "", items: [staged], sending: false))
        XCTAssertFalse(GuestComposer.canSend(draft: "", items: [], sending: false))
        // Photos still coming from the picker: the words wait for them.
        XCTAssertFalse(GuestComposer.canSend(draft: "Hi", items: [], sending: false, importing: true))
    }

    @MainActor
    func testASendWaitsForEveryUploadToBeStored() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = { opened in
            if opened.kind == "guest.attach" {
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("upload_budget")]))]
            }
            return Self.acceptOnly(opened)
        }
        let item = try XCTUnwrap(model.stage(try Self.sampleFile(10), name: "a.png"))
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertFalse(sent)
        XCTAssertFalse(mailbox.kinds.contains("guest.send"))
        XCTAssertEqual(model.notice, AppLocalization.string("You've sent a lot of files today. Try again tomorrow.", table: .rooms))
        XCTAssertEqual(model.uploads.items.map(\.id), [item.id])
    }

    @MainActor
    func testAChatOpenedAgainShowsItsStagedFiles() throws {
        let (_, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let root = Self.tempRoot()
        let bot = GuestBot(id: "furina", name: "Furina")
        let first = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        let item = try XCTUnwrap(first.stage(try Self.sampleFile(10), name: "a.png"))
        let again = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        XCTAssertEqual(again.uploads.items.map(\.id), [item.id])
        XCTAssertTrue(GuestChatModel(session: session, bot: bot, chat: nil, uploadsRoot: root).uploads.items.isEmpty)
    }

    /// A picker or the camera that comes back after Leave or revoke keeps nothing.
    @MainActor
    func testNothingIsStagedOnceTheSessionStops() throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        session.stop()
        XCTAssertNil(model.stage(try Self.sampleFile(10), name: "late.png"))
        XCTAssertTrue(model.uploads.items.isEmpty)
    }

    /// A voice message kept after a send that didn't go, sent again (after the chat reopens), is still one, with its words.
    @MainActor
    func testAVoiceMessageSentAgainKeepsItsWords() async throws {
        let (_, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let root = Self.tempRoot()
        let bot = GuestBot(id: "furina", name: "Furina")
        let first = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        XCTAssertNotNil(first.stage(try Self.sampleFile(10, name: "v.m4a"), name: "Voice message.m4a", voice: true, words: "Hi there"))
        var sent: GuestJSON?
        mailbox.respond = { opened in
            switch opened.kind {
            case "guest.attach": return Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("Voice message.m4a")]))
            case "guest.send":
                sent = opened.body
                return Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_1")]))
            default: return []
            }
        }
        let again = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        let ok = await again.send("")
        XCTAssertTrue(ok)
        XCTAssertEqual(sent?["voice"]?["words"]?.string, "Hi there")
        XCTAssertEqual(sent?["files"]?.array?.count ?? 0, 0)
    }

    @MainActor
    func testAPictureOnlySendIsNotDrawnTwice() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = { opened in
            switch opened.kind {
            case "guest.attach": return Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")]))
            case "guest.send":
                guard let turn = opened.body["turn"] else { return [] }
                return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_1")]))
                    + [("guest.done", .obj(["turn": turn, "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Nice")]))]
            default: return []
            }
        }
        let item = try XCTUnwrap(model.stage(try Self.sampleFile(10), name: "a.png"))
        let sentPicture = await model.send(text: "", uploads: [item.id], voice: nil)
        XCTAssertTrue(sentPicture)
        try await waitUntil { model.turns.first.map { model.reply($0.id) } == .done(text: "Nice", files: [], cards: nil) }
        // The page now holds the picture-only message: it matches the turn by its file's name.
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string(""), "at": .int(1_797_599_000),
                "files": .array([.obj(["file": .string("f." + String(repeating: "e", count: 32)), "name": .string("a.png"),
                                       "size": .int(10), "mime": .string("image/png"), "kind": .string("image")])]),
            ])]), "more": .bool(false)]))
        }
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
    }
}
