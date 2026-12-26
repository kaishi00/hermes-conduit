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
    var pairingError: Error?

    func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String) {
        dashboards.append(dashboardID)
        if let pairingError { throw pairingError }
        return ("ABCDE-FGHIJ", URL(string: "https://push.milim.dev")!, "inst_0123456789")
    }

    func saveGuestKey(kid: String, secret: Data, installationID: String, gatewayID: String, dashboardID: UUID) -> Bool {
        guard !refuseSave else { return false }
        saved.append((kid, gatewayID, dashboardID))
        return true
    }

    var dropped: [String] = []

    func removeGuestKey(kid: String) { removed.append(kid) }
    func dropGuestPairing(kid: String) async { dropped.append(kid) }
    var droppedGateways: [String] = []
    func dropGuestGateway(_ gatewayID: String) async { droppedGateways.append(gatewayID) }
    func holdsGuestKey(kid: String) -> Bool { saved.contains { $0.kid == kid } && !removed.contains(kid) }
}

/// The E2E key store in memory, for tests that would otherwise touch the Keychain.
final class GuestFakeKeyStore: E2EKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByKid: [String: E2EKeyRecord] = [:]
    /// A store that can't be read right now (locked).
    var readable = true
    /// A store whose saves fail (a full Keychain).
    var failSave = false

    func records() -> [E2EKeyRecord] { lock.withLock { Array(recordsByKid.values) } }
    func readRecords() -> [E2EKeyRecord]? { readable ? records() : nil }
    func removeUnparseable() {}
    @discardableResult
    func save(_ record: E2EKeyRecord) -> Bool {
        guard !failSave else { return false }
        lock.withLock { recordsByKid[record.kid] = record }
        return true
    }
    func remove(kid: String) { lock.withLock { recordsByKid.removeValue(forKey: kid) } }
}

/// A session the owner revoked while its `guest.push` was out.
@MainActor
final class GuestRevokedMidPush: GuestPushRegistering {
    var access: GuestAccess
    var isLive = true
    var refuseUpdate = false
    /// The key the claim named, so the test can check it's retired.
    var claimedKid: String?
    init(access: GuestAccess) { self.access = access }
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String {
        claimedKid = kid
        isLive = false
        return "gw-1"
    }
    @discardableResult
    func update(_ change: (inout GuestAccess) -> Void) -> Bool {
        guard !refuseUpdate else { return false }
        change(&access)
        return true
    }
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
        await GuestNotifications.turnOff(session, push: push)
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
        await GuestNotifications.turnOff(session, push: push)
        XCTAssertEqual(push.dropped, [kid])
    }

    /// A record that can't save Off keeps the key, pairing and kid rather than
    /// leaving a saved record naming a removed key.
    @MainActor
    func testTurnOffKeepsTheKeyWhenTheRecordWontSave() async throws {
        let session = GuestRevokedMidPush(access: try Self.access())
        let push = GuestFakePush()
        let kid = "kid-kept-on-failed-off"
        let dashboard = UUID()
        session.access.pushKid = kid
        session.access.pushDashboardID = dashboard
        push.saved.append((kid: kid, gatewayID: "gw-key", dashboardID: dashboard))
        session.refuseUpdate = true
        let off = await GuestNotifications.turnOff(session, push: push)
        XCTAssertFalse(off)
        XCTAssertEqual(session.access.pushKid, kid)
        XCTAssertTrue(push.removed.isEmpty)
        XCTAssertTrue(push.dropped.isEmpty)
    }

    /// A retried registration re-arms the bounded shield window from the new attempt.
    @MainActor
    func testARetriedTurnOnRefreshesTheInterruptedShieldWindow() async throws {
        let synthetic = UUID()
        let stale = Date(timeIntervalSince1970: 1_000_000)
        var access = try Self.access()
        access.pushDashboardID = synthetic
        access.pushStartedAt = stale
        let session = GuestRevokedMidPush(access: access)
        let push = GuestFakePush()
        let error = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(error, GuestNotifications.couldNotTurnOn)
        let started = try XCTUnwrap(session.access.pushStartedAt)
        XCTAssertGreaterThan(started, stale)
        XCTAssertLessThan(abs(started.timeIntervalSinceNow), 5)
    }

    /// A crash during registration can be recovered by turning On again under the same dashboard.
    @MainActor
    func testTurnOnRecoversAnInterruptedRegistration() async throws {
        let synthetic = UUID()
        var access = try Self.access()
        access.pushDashboardID = synthetic
        access.pushStartedAt = Date(timeIntervalSinceNow: -30)
        let (session, _, store, _) = try sessionFixture(respond: Self.pushOK, access: access)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        let error = await GuestNotifications.turnOn(session, push: push)
        XCTAssertNil(error)
        XCTAssertEqual(push.dashboards, [synthetic])
        XCTAssertEqual(push.saved.first?.dashboardID, synthetic)
        XCTAssertNotNil(session.access.pushKid)
        XCTAssertNil(session.access.pushStartedAt)
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.pushKid, session.access.pushKid)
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
        let keys = GuestFakeKeyStore()
        let previous = PushNotificationService.e2eKeyStore
        PushNotificationService.e2eKeyStore = keys
        addTeardownBlock { PushNotificationService.e2eKeyStore = previous }
        keys.save(record)
        let root = Self.tempRoot()
        let cache = root.appendingPathComponent(access.ownerInbox, isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let app = GuestApp(store: store, mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: GuestTestClock()) },
                           downloadsRoot: root)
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
        await GuestNotifications.turnOff(session, push: push)
        XCTAssertTrue(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: kid)))
        XCTAssertFalse(GuestNotifications.isRetiredGuestPush(Self.sealedPush(kid: NotificationE2E.newKid())))
    }

    // MARK: - The chat (stage 3)

    @MainActor
    func chatFixture(features: [String]?, uploadsRoot: URL? = nil) throws -> (GuestChatModel, GuestSession, GuestFakeOwnerMailbox) {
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
                                   uploadsRoot: uploadsRoot ?? Self.tempRoot(), now: { clock.now })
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
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertFalse(sent)
        XCTAssertFalse(mailbox.kinds.contains("guest.send"))
        XCTAssertEqual(model.notice, AppLocalization.string("You've sent a lot of files today. Try again tomorrow.", table: .rooms))
        XCTAssertEqual(model.uploads.items.map(\.id), [item.id])
    }

    @MainActor
    func testAChatOpenedAgainShowsItsStagedFiles() async throws {
        let (_, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let root = Self.tempRoot()
        let bot = GuestBot(id: "furina", name: "Furina")
        let first = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        let staged = await first.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let again = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        XCTAssertEqual(again.uploads.items.map(\.id), [item.id])
        XCTAssertTrue(GuestChatModel(session: session, bot: bot, chat: nil, uploadsRoot: root).uploads.items.isEmpty)
    }

    /// A picker or the camera that comes back after Leave or revoke keeps nothing.
    @MainActor
    func testNothingIsStagedOnceTheSessionStops() async throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        session.stop()
        let late = await model.stage(try Self.sampleFile(10), name: "late.png")
        XCTAssertNil(late)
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
        let recorded = await first.stage(try Self.sampleFile(10, name: "v.m4a"), name: "Voice message.m4a", voice: true, words: "Hi there")
        XCTAssertNotNil(recorded)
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

    /// A refused recording waits in the box. A newer one that goes takes its place, so the next text carries no
    /// voice message (issue 5441); one refused as well leaves both. A file picked meanwhile stays either way.
    @MainActor
    func testANewerRecordingThatGoesReplacesARefusedOne() async throws {
        for refusedAgain in [false, true] {
            let (model, session, mailbox) = try chatFixture(features: ["files"])
            defer { session.stop() }
            var refuses = true
            mailbox.respond = { opened in
                switch opened.kind {
                case "guest.attach": return Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a")]))
                case "guest.send" where refuses:
                    return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
                default: return Self.acceptOnly(opened)
                }
            }
            func record() async throws -> GuestUploadItem {
                let staged = await model.stage(try Self.sampleFile(10, name: "v.m4a"), name: "Voice message.m4a", voice: true, words: "Hi")
                return try XCTUnwrap(staged)
            }
            let older = try await record()
            let olderSent = await model.sendRecording(older)
            XCTAssertFalse(olderSent)
            XCTAssertEqual(model.uploads.items.map(\.id), [older.id], "kept to send again")
            refuses = refusedAgain
            let newer = try await record()
            let newerSent = await model.sendRecording(newer)
            XCTAssertEqual(newerSent, !refusedAgain)
            XCTAssertEqual(mailbox.bodies("guest.send").last?["voice"]?["upload"]?.string, newer.id)
            XCTAssertEqual(model.uploads.items.map(\.id), refusedAgain ? [older.id, newer.id] : [])
            XCTAssertEqual(GuestUploads.exists(owner: session.access.ownerInbox, root: model.uploads.root, id: older.id), refusedAgain)
        }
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
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sentPicture = await model.send(text: "", uploads: [item.id], voice: nil)
        XCTAssertTrue(sentPicture)
        try await waitUntil { model.turns.first.map { model.reply($0.id) } == .done(text: "Nice", files: [], cards: nil) }
        // The page now holds the picture-only message: it matches the turn by its file's name.
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string(""), "at": .int(1_797_600_000),
                "files": .array([.obj(["file": .string("f." + String(repeating: "e", count: 32)), "name": .string("a.png"),
                                       "size": .int(10), "mime": .string("image/png"), "kind": .string("image")])]),
            ]), .obj([
                "id": .int(2), "role": .string("assistant"), "text": .string("Nice"), "at": .int(1_797_600_000),
            ])]), "more": .bool(false)]))
        }
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
    }

    // MARK: - Kept uploads, shared drafts and page matching

    /// Two open copies of one chat share their draft's files.
    @MainActor
    func testTwoOpenCopiesShareTheirDraftFiles() async throws {
        let (_, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let root = Self.tempRoot()
        let bot = GuestBot(id: "furina", name: "Furina")
        let first = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        let second = GuestChatModel(session: session, bot: bot, chat: "c_1", uploadsRoot: root)
        let staged = await first.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        XCTAssertEqual(second.uploads.items.map(\.id), [item.id])
        second.uploads.remove(item.id)
        XCTAssertTrue(first.uploads.items.isEmpty)
    }

    /// A send that came back pending keeps its copies until the owner accepts the turn.
    @MainActor
    func testAPendingSendKeepsItsCopiesUntilTheOwnerAccepts() async throws {
        let root = Self.tempRoot()
        let (model, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        mailbox.respond = { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")])) : []
        }
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertTrue(sent)
        XCTAssertEqual(model.uploads.items.map(\.id), [item.id])
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": send.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["turn": .string(turn), "chat": .string("c_1")]),
        ]), link: "dev_owner")
        try await waitUntil { session.acceptedTurns.contains(turn) }
        // The chat closed and opened again: the new model's ticks still clear the accepted copies.
        let reopened = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", uploadsRoot: root)
        await reopened.tick()
        XCTAssertTrue(reopened.uploads.items.isEmpty)
        XCTAssertTrue(model.uploads.items.isEmpty)
    }

    /// An accept with no model ticking clears the pending copies at once; a relaunch never stages them again.
    @MainActor
    func testAnAcceptWithNoTickLeavesNoStagedCopiesAfterARelaunch() async throws {
        let root = Self.tempRoot()
        let (model, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        mailbox.respond = { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")])) : []
        }
        let other = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", uploadsRoot: root)
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertTrue(sent)
        XCTAssertEqual(model.uploads.items.map(\.id), [item.id])
        XCTAssertEqual(other.uploads.items.map(\.id), [item.id])
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": send.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["turn": .string(turn), "chat": .string("c_1")]),
        ]), link: "dev_owner")
        try await waitUntil { session.acceptedTurns.contains(turn) }
        // No tick: the accept itself cleared both shared copies.
        XCTAssertTrue(model.uploads.items.isEmpty)
        XCTAssertTrue(other.uploads.items.isEmpty)
        // A relaunch over the same saved record and folder stages nothing again.
        let saved = try XCTUnwrap(GuestAccessStore().all.first)
        let relaunchedSession = GuestSession(access: saved, store: GuestAccessStore(), mailbox: mailbox)
        let relaunched = GuestChatModel(session: relaunchedSession, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", uploadsRoot: root)
        XCTAssertTrue(relaunched.uploads.items.isEmpty)
        XCTAssertTrue(GuestUploads(owner: saved.ownerInbox, root: root, session: relaunchedSession, draft: "new:furina").items.isEmpty)
    }

    /// A pending send accepted while the app was closed: the owner's envelopes confirm it on relaunch and its copies go.
    @MainActor
    func testARestoredOpenTurnsCopiesGoWhenTheOwnerConfirmsItAfterRelaunch() async throws {
        let root = Self.tempRoot()
        let clock = GuestTestClock()
        var access = try Self.access()
        access.featureList = ["files"]
        let store = GuestAccessStore()
        store.save(access)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        mailbox.respond = { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")])) : []
        }
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now }, requestWait: 0.3)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", uploadsRoot: root, now: { clock.now })
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertTrue(sent)
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        // Quit before the accept arrived: the saved open turn is unaccepted and its copy stays staged.
        session.stop()
        let saved = try XCTUnwrap(GuestAccessStore().all.first)
        XCTAssertNil(saved.openTurns.first(where: { $0.turn == turn })?.accepted)
        let relaunched = GuestSession(access: saved, store: GuestAccessStore(), mailbox: mailbox, now: { clock.now })
        let uploads = relaunched.uploads(root: root, draft: "chat:c_1", now: { clock.now })
        XCTAssertEqual(uploads.items.map(\.id), [item.id])
        // The owner confirms the restored turn: acceptance is recorded and the copy goes.
        relaunched.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 50))
        XCTAssertTrue(uploads.items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(saved.ownerInbox)
            .appendingPathComponent(item.id).path))
        XCTAssertTrue(relaunched.finishedUploadIDs.contains(item.id))
        XCTAssertTrue(GuestUploads(owner: saved.ownerInbox, root: root, session: relaunched, draft: "chat:c_1", now: { clock.now }).items.isEmpty)
    }

    /// Accepted upload ids stay finished even after the page drops the kept turn from the session.
    @MainActor
    func testAcceptedUploadIdsStayFinishedAfterThePageDropsTheTurn() async throws {
        let root = Self.tempRoot()
        let (model, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        mailbox.respond = { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")])) : []
        }
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertTrue(sent)
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": send.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["turn": .string(turn), "chat": .string("c_1")]),
        ]), link: "dev_owner")
        try await waitUntil { session.acceptedTurns.contains(turn) }
        try mailbox.deliver(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner")
        try await waitUntil { GuestAccessStore().all.first?.keptTurns?.contains(where: { $0.open.turn == turn }) == true }
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string("Look"), "at": .int(1_797_600_000),
                "files": .array([.obj(["file": .string("f." + String(repeating: "e", count: 32)), "name": .string("a.png"),
                                       "size": .int(10), "mime": .string("image/png"), "kind": .string("image")])]),
            ]), .obj([
                "id": .int(2), "role": .string("assistant"), "text": .string("Done"), "at": .int(1_797_600_000),
            ])]), "more": .bool(false)]))
        }
        await model.load()
        XCTAssertFalse(GuestAccessStore().all.first?.keptTurns?.contains(where: { $0.open.turn == turn }) ?? true)
        XCTAssertTrue(session.finishedUploadIDs.contains(item.id))
        XCTAssertTrue(model.uploads.items.isEmpty)
    }

    /// An accepted copy whose unlink failed keeps a persisted tombstone across dropKept and relaunch.
    @MainActor
    func testAcceptedUploadTombstoneSurvivesRelaunchAfterDropKeptWhenUnlinkFails() async throws {
        let root = Self.tempRoot()
        let (model, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        mailbox.respond = { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(true), "size": .int(10), "name": .string("a.png")])) : []
        }
        let staged = await model.stage(try Self.sampleFile(10), name: "a.png")
        let item = try XCTUnwrap(staged)
        let sent = await model.send(text: "Look", uploads: [item.id], voice: nil)
        XCTAssertTrue(sent)
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        let ownerFolder = root.appendingPathComponent(session.access.ownerInbox, isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ownerFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ownerFolder.path) }
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": send.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["turn": .string(turn), "chat": .string("c_1")]),
        ]), link: "dev_owner")
        try await waitUntil { session.acceptedTurns.contains(turn) }
        try await waitUntil { GuestAccessStore().all.first?.finishedUploads?.contains(item.id) == true }
        try mailbox.deliver(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner")
        try await waitUntil { GuestAccessStore().all.first?.keptTurns?.contains(where: { $0.open.turn == turn }) == true }
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string("Look"), "at": .int(1_797_600_000),
                "files": .array([.obj(["file": .string("f." + String(repeating: "e", count: 32)), "name": .string("a.png"),
                                       "size": .int(10), "mime": .string("image/png"), "kind": .string("image")])]),
            ]), .obj([
                "id": .int(2), "role": .string("assistant"), "text": .string("Done"), "at": .int(1_797_600_000),
            ])]), "more": .bool(false)]))
        }
        await model.load()
        let saved = try XCTUnwrap(GuestAccessStore().all.first)
        XCTAssertFalse(saved.keptTurns?.contains(where: { $0.open.turn == turn }) ?? true)
        XCTAssertTrue(saved.finishedUploads?.contains(item.id) == true)
        let relaunched = GuestSession(access: saved, store: GuestAccessStore(), mailbox: mailbox,
                                      now: { Date(timeIntervalSince1970: 1_797_600_000) })
        defer { relaunched.stop() }
        XCTAssertTrue(relaunched.finishedUploadIDs.contains(item.id))
        let uploads = GuestUploads(owner: saved.ownerInbox, root: root, session: relaunched, draft: "chat:c_1",
                                   now: { Date(timeIntervalSince1970: 1_797_600_000) })
        XCTAssertTrue(uploads.items.isEmpty)
    }

    /// A voice message's page text is the owner's "(Voice message) …" words, not its file name alone.
    @MainActor
    func testAVoiceTurnMatchesItsVoiceMessageOnThePage() async throws {
        let clock = GuestTestClock()
        let voice = GuestVoiceRef(upload: GuestFilesProtocol.newUploadID(), name: "Voice message.m4a", words: "hello")
        let open = GuestOpenTurn(turn: "t_voice", chat: "c_1", bot: "furina", text: "", lastContiguous: -1,
                                 sentAt: clock.now, retryOf: nil, files: nil, voice: voice)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string("(Voice message) hello"),
                "at": .int(Int(clock.now.timeIntervalSince1970)),
                "files": .array([.obj(["file": .string("f." + String(repeating: "e", count: 32)),
                                       "name": .string("Voice message.m4a"), "size": .int(10),
                                       "mime": .string("audio/mp4"), "kind": .string("audio")])]),
            ])]), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_voice"])
        XCTAssertEqual(model.turns.first?.wordsOnPage, true)
    }

    /// Earlier pages are asked for one at a time: two taps don't duplicate rows.
    @MainActor
    func testEarlierPagesDoNotOverlap() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        var pages = 0
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            pages += 1
            if opened.body["before"] != nil {
                return Self.ok(opened, .obj(["messages": .array([.obj([
                    "id": .int(1), "role": .string("user"), "text": .string("Earlier"), "at": .int(1),
                ])]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(2), "role": .string("assistant"), "text": .string("Latest"), "at": .int(2),
            ])]), "more": .bool(true)]))
        }
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [2])
        mailbox.sendDelay = 0.15
        async let one: Void = model.loadEarlier()
        async let two: Void = model.loadEarlier()
        _ = await (one, two)
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(pages, 2)
    }

    /// A typed answer is only taken once the owner answered it.
    @MainActor
    func testAPromptAnswerReportsSuccess() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        await model.send("Hi")
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.prompt", body: .obj([
            "turn": .string(turn), "n": .int(0), "prompt": .string("p1"), "kind": .string("question"),
            "text": .string("Which one?"), "choices": .array([]),
        ]), link: "dev_owner", seq: 91))
        mailbox.respond = { opened in
            opened.kind == "guest.answer" ? Self.ok(opened, .obj([:])) : []
        }
        let ok = await model.answer(prompt: "p1", choice: "the red one")
        XCTAssertTrue(ok)
        XCTAssertEqual(session.transcripts[turn]?.prompts.first?.answered, "the red one")
    }

    // MARK: - Push route binding, home-only fallback, key store seams

    /// A PushNotificationService with a saved registration for `installationID`.
    @MainActor
    static func serviceWithRegistration(_ installationID: String) throws -> PushNotificationService {
        KeychainHelper.clearPushRegistration()
        let json: [String: Any] = ["credential": "***", "installationID": installationID,
                                   "preferences": [String: Any](), "relayURL": "https://push.milim.dev"]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: json))
        return PushNotificationService(retryDelay: .zero)
    }

    /// The route's owner comes from the guest pairing whose dashboard the key was made for.
    func testARouteIsBoundToItsPairing() throws {
        var access = try Self.access()
        let dashboard = UUID()
        access.pushDashboardID = dashboard
        access.pushKid = "0123456789abcdef0123456789abcdef"
        let record = E2EKeyRecord(kid: access.pushKid!, secret: Data(count: 32), installationID: "inst", gatewayID: "gw-1",
                                  dashboardID: dashboard.uuidString, profile: nil, createdAt: Date())
        let payload: [String: Any] = ["profile_name": "furina", "session_id": "c1"]
        let bound = GuestNotifications.boundRoute(record: record, payload: payload, guests: [access])
        XCTAssertEqual(bound, GuestRoute(owner: access.ownerInbox, bot: "furina", chat: "c1"))
        // Another owner's payload doesn't ride this pairing's key.
        let stranger = try Self.keys("stranger").inbox
        XCTAssertNil(GuestNotifications.boundRoute(record: record, payload: ["guest": stranger, "session_id": "c1"], guests: [access]))
        // A record for another dashboard (or another kid) doesn't either.
        let other = E2EKeyRecord(kid: access.pushKid!, secret: Data(count: 32), installationID: "inst", gatewayID: "gw-1",
                                 dashboardID: UUID().uuidString, profile: nil, createdAt: Date())
        XCTAssertNil(GuestNotifications.boundRoute(record: other, payload: payload, guests: [access]))
    }

    /// A guest push whose key was removed, or whose push expired, opens only the guest home.
    @MainActor
    func testAGuestPushWithNoKeyOpensTheGuestHome() throws {
        let kid = NotificationE2E.newKid()
        GuestNotifications.retire(kid: kid)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: GuestNotifications.retiredKidsKey) }
        let retired = GuestNotifications.route(userInfo: Self.sealedPush(kid: kid), store: GuestFakeKeyStore(), guests: [],
                                                seen: E2ESeenStore(url: nil))
        XCTAssertEqual(retired, GuestNotifications.guestHome)
        // A current guest key's expired push, kept home-only by the extension.
        var access = try Self.access()
        access.pushKid = NotificationE2E.newKid()
        let homeOnly: [AnyHashable: Any] = [NotificationE2E.guestHomeOnlyKey: access.pushKid!]
        XCTAssertEqual(GuestNotifications.route(userInfo: homeOnly, store: GuestFakeKeyStore(), guests: [access],
                                                seen: E2ESeenStore(url: nil)), GuestNotifications.guestHome)
        // Some other key is not a guest's.
        XCTAssertNil(GuestNotifications.route(userInfo: [NotificationE2E.guestHomeOnlyKey: NotificationE2E.newKid()],
                                              store: GuestFakeKeyStore(), guests: [access], seen: E2ESeenStore(url: nil)))
    }

    /// A registration saved on this iPhone with a different installation doesn't accept a guest key.
    @MainActor
    func testAGuestKeyForAStaleInstallationIsRefused() async throws {
        let root = Self.tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NotificationSharedSettings.markerURLOverride = root.appendingPathComponent("marker")
        addTeardownBlock {
            NotificationSharedSettings.markerURLOverride = nil
            NotificationSharedSettings.clearKeysProvisioned()
            KeychainHelper.clearPushRegistration()
        }
        let keys = GuestFakeKeyStore()
        let previous = PushNotificationService.e2eKeyStore
        PushNotificationService.e2eKeyStore = keys
        addTeardownBlock { PushNotificationService.e2eKeyStore = previous }
        keys.save(E2EKeyRecord(kid: NotificationE2E.newKid(), secret: Data(count: 32), installationID: "inst-1", gatewayID: "gw-0",
                               dashboardID: UUID().uuidString, profile: nil, createdAt: Date()))
        let service = try Self.serviceWithRegistration("inst-1")
        XCTAssertFalse(service.saveGuestKey(kid: NotificationE2E.newKid(), secret: Data(count: 32), installationID: "inst-other",
                                            gatewayID: "gw-1", dashboardID: UUID()))
        XCTAssertEqual(keys.records().count, 1)
        let kid = NotificationE2E.newKid()
        XCTAssertTrue(service.saveGuestKey(kid: kid, secret: Data(count: 32), installationID: "inst-1",
                                           gatewayID: "gw-1", dashboardID: UUID()))
        XCTAssertTrue(keys.records().contains { $0.kid == kid })
    }

    /// The first key's marker is rolled back when the key couldn't be stored.
    @MainActor
    func testAFirstGuestKeyThatCantBeSavedRollsTheMarkerBack() async throws {
        let root = Self.tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NotificationSharedSettings.markerURLOverride = root.appendingPathComponent("marker")
        addTeardownBlock {
            NotificationSharedSettings.markerURLOverride = nil
            NotificationSharedSettings.clearKeysProvisioned()
            KeychainHelper.clearPushRegistration()
        }
        NotificationSharedSettings.clearKeysProvisioned()
        let keys = GuestFakeKeyStore()
        keys.failSave = true
        let previous = PushNotificationService.e2eKeyStore
        PushNotificationService.e2eKeyStore = keys
        addTeardownBlock { PushNotificationService.e2eKeyStore = previous }
        let service = try Self.serviceWithRegistration("inst-1")
        service.sendMetaRequest = { (request: URLRequest) in
            let data = Data("{\"version\":\"1.0\",\"capabilities\":[],\"gateways\":[]}".utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response as URLResponse)
        }
        await service.refreshMeta()
        XCTAssertFalse(service.saveGuestKey(kid: NotificationE2E.newKid(), secret: Data(count: 32), installationID: "inst-1",
                                            gatewayID: "gw-1", dashboardID: UUID()))
        XCTAssertFalse(NotificationSharedSettings.keysProvisioned)
        XCTAssertTrue(keys.records().isEmpty)
    }

    /// A locked key store saves no guest key.
    @MainActor
    func testALockedKeyStoreSavesNoGuestKey() async throws {
        let root = Self.tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NotificationSharedSettings.markerURLOverride = root.appendingPathComponent("marker")
        addTeardownBlock {
            NotificationSharedSettings.markerURLOverride = nil
            NotificationSharedSettings.clearKeysProvisioned()
            KeychainHelper.clearPushRegistration()
        }
        let keys = GuestFakeKeyStore()
        keys.readable = false
        let previous = PushNotificationService.e2eKeyStore
        PushNotificationService.e2eKeyStore = keys
        addTeardownBlock { PushNotificationService.e2eKeyStore = previous }
        let service = try Self.serviceWithRegistration("inst-1")
        XCTAssertFalse(service.saveGuestKey(kid: NotificationE2E.newKid(), secret: Data(count: 32), installationID: "inst-1",
                                            gatewayID: "gw-1", dashboardID: UUID()))
        XCTAssertTrue(keys.records().isEmpty)
    }

    /// Removing an installation's keys retires a guest key before removing it.
    @MainActor
    func testRemovingInstallationKeysRetiresGuestKeysFirst() async throws {
        let root = Self.tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NotificationSharedSettings.markerURLOverride = root.appendingPathComponent("marker")
        addTeardownBlock {
            NotificationSharedSettings.markerURLOverride = nil
            NotificationSharedSettings.clearKeysProvisioned()
            KeychainHelper.clearPushRegistration()
            UserDefaults.standard.removeObject(forKey: GuestNotifications.retiredKidsKey)
        }
        let kid = NotificationE2E.newKid()
        var access = try Self.access()
        access.pushKid = kid
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(access))
        let keys = GuestFakeKeyStore()
        keys.save(E2EKeyRecord(kid: kid, secret: Data(count: 32), installationID: "inst-old", gatewayID: "gw-1",
                               dashboardID: UUID().uuidString, profile: nil, createdAt: Date()))
        let previous = PushNotificationService.e2eKeyStore
        PushNotificationService.e2eKeyStore = keys
        addTeardownBlock { PushNotificationService.e2eKeyStore = previous }
        let service = try Self.serviceWithRegistration("inst-new")
        service.removeEncryptionKeys(installationID: "inst-old")
        XCTAssertFalse(keys.records().contains { $0.kid == kid })
        XCTAssertTrue(GuestNotifications.isRetiredGuestKid(kid))
    }

    // MARK: - Turn-on and off failures

    /// A denied notification permission says how to allow it in Settings, not "Try again later".
    @MainActor
    func testADeniedPermissionSaysHowToAllowIt() async throws {
        let (session, _, _, _) = try sessionFixture(respond: Self.pushOK)
        session.start()
        defer { session.stop() }
        let push = GuestFakePush()
        push.pairingError = PushNotificationError.permissionDenied
        let words = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(words, AppLocalization.string("Allow notifications in Settings to continue.", table: .notifications))
    }

    /// A record that can't keep the new key rolls the key and the pairing back.
    @MainActor
    func testAKeyTheRecordCantKeepRollsBack() async throws {
        var access = try Self.access()
        // A pairing already made, so the first refused save is the key's.
        access.pushDashboardID = UUID()
        let session = GuestRefusesUpdate(access: access)
        let push = GuestFakePush()
        let words = await GuestNotifications.turnOn(session, push: push)
        XCTAssertEqual(words, GuestNotifications.couldNotTurnOn)
        // The key went in, then came out again when the record couldn't keep it.
        let kid = try XCTUnwrap(push.saved.first?.kid)
        XCTAssertEqual(push.removed, [kid])
        XCTAssertFalse(push.holdsGuestKey(kid: kid))
        XCTAssertEqual(push.droppedGateways, ["gw-1"])
        XCTAssertNil(session.access.pushKid)
    }
}

/// A session whose record refuses every save (a locked Keychain, say).
@MainActor
final class GuestRefusesUpdate: GuestPushRegistering {
    var access: GuestAccess
    var isLive = true
    init(access: GuestAccess) { self.access = access }
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String { "gw-1" }
    @discardableResult
    func update(_ change: (inout GuestAccess) -> Void) -> Bool { false }
}
