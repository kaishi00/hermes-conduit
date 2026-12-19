//
//  GuestAccessTests+Session.swift
//  ConduitTests
//
//  Joining and the guest session against a fake mailbox that plays the
//  owner's lane with the vectors' owner keys.
//

import Foundation
import XCTest
@testable import Conduit

/// A clock the fake mailbox moves on: an empty long poll takes its whole wait at once.
final class GuestTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval

    init(_ seconds: TimeInterval = 1_797_600_000) { self.seconds = seconds }

    var now: Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }

    func advance(_ by: TimeInterval) { lock.withLock { seconds += by } }
}

/// The owner's side of the mailbox: opens what the guest sends with the owner's keys, hands
/// each to `respond`, and puts the answers, sealed by the owner, in the guest's inbox as "lane".
final class GuestFakeOwnerMailbox: GuestMailboxing, @unchecked Sendable {
    struct Sent {
        let token: String
        let idempotencyKey: String
        let opened: RoomEnvelope.Opened
    }

    private let lock = NSLock()
    let owner: GuestKeys
    let clock: GuestTestClock
    private(set) var registered: [String] = []
    private(set) var senders: [(sender: String, token: String)] = []
    private(set) var sent: [Sent] = []
    private(set) var acks: [Int] = []
    private var pending: [GuestDelivered] = []
    private var seq = 0
    private var guestSign: Data?
    private var guestSeal: Data?
    /// Answers to one opened send, as (kind, body).
    var respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] }
    /// An empty long poll moves the clock by its whole wait (joins and Leave time out by it).
    var advancesOnEmptyPoll = false
    /// A refusal for the nth send (from 0), or nil to take it.
    var sendError: (Int) -> GuestMailboxError? = { _ in nil }

    init(owner: GuestKeys, clock: GuestTestClock, guest: GuestKeys? = nil) {
        self.owner = owner
        self.clock = clock
        guestSign = guest?.signPublic
        guestSeal = guest?.sealPublic
    }

    var kinds: [String] { lock.withLock { sent.map(\.opened.kind) } }

    func register(keys: GuestKeys) async throws {
        lock.withLock { registered.append(keys.inbox) }
    }

    func putSender(_ sender: String, token: String, keys: GuestKeys) async throws {
        lock.withLock { senders.append((sender, token)) }
    }

    func fetch(keys: GuestKeys, after: Int, limit: Int, wait: Int) async throws -> (envelopes: [GuestDelivered], next: Int) {
        let page = lock.withLock { pending.filter { $0.seq > after } }
        if page.isEmpty {
            if advancesOnEmptyPoll { clock.advance(TimeInterval(wait)) }
            try await Task.sleep(nanoseconds: 5_000_000)
            return ([], after)
        }
        return (page, page.last!.seq)
    }

    func ack(keys: GuestKeys, through: Int) async throws {
        lock.withLock {
            acks.append(through)
            pending.removeAll { $0.seq <= through }
        }
    }

    func send(inbox: String, token: String, data: Data, idempotencyKey: String) async throws {
        let index = lock.withLock { sent.count }
        if let error = sendError(index) {
            // Counted, so the next send is the next index.
            lock.withLock { sent.append(Sent(token: token, idempotencyKey: idempotencyKey, opened: .placeholder)) }
            throw error
        }
        let sign = lock.withLock { guestSign }
        let opened = try RoomEnvelope.open(data, as: owner, senderSign: sign)
        lock.withLock {
            if guestSign == nil, let text = opened.body["sign"]?.string { guestSign = Data(base64URL: text) }
            if guestSeal == nil, let text = opened.body["seal"]?.string { guestSeal = Data(base64URL: text) }
            sent.append(Sent(token: token, idempotencyKey: idempotencyKey, opened: opened))
        }
        for (kind, body) in respond(opened) { try deliver(kind: kind, body: body, link: opened.link) }
    }

    /// An envelope from the owner's lane into the guest's inbox.
    func deliver(kind: String, body: GuestJSON, link: String, sender: String = GuestJoin.laneSender) throws {
        let (sign, seal) = lock.withLock { (guestSign, guestSeal) }
        let data = try RoomEnvelope.seal(body, kind: kind, id: "o." + GuestJoin.randomID(12), link: link, from: owner,
                                         toSign: XCTUnwrap(sign), toSeal: XCTUnwrap(seal),
                                         at: Int(clock.now.timeIntervalSince1970))
        lock.withLock {
            seq += 1
            pending.append(GuestDelivered(seq: seq, sender: sender, data: data))
        }
    }

    func sealedForGuest(kind: String, body: GuestJSON, link: String, seq: Int, sender: String = GuestJoin.laneSender) throws -> GuestDelivered {
        let (sign, seal) = lock.withLock { (guestSign, guestSeal) }
        let data = try RoomEnvelope.seal(body, kind: kind, id: "o." + GuestJoin.randomID(12), link: link, from: owner,
                                         toSign: XCTUnwrap(sign), toSeal: XCTUnwrap(seal),
                                         at: Int(clock.now.timeIntervalSince1970))
        return GuestDelivered(seq: seq, sender: sender, data: data)
    }
}

private extension RoomEnvelope.Opened {
    static let placeholder = RoomEnvelope.Opened(link: "", from: "", to: "", id: "", kind: "refused", at: 0, body: .obj([:]),
                                                 senderSign: Data())
}

extension GuestAccessTests {
    // MARK: - Fixtures

    static func invite(exp: Int = 1_797_600_000 + 86_400) throws -> GuestInvite {
        let owner = try keys("owner")
        let json = GuestJSON.obj([
            "v": .int(1), "owner": .string("Eric"), "mailbox": .string("https://rooms.milim.dev"),
            "inbox": .string(owner.inbox), "sign": .string(owner.signPublic.base64URLEncoded()),
            "seal": .string(owner.sealPublic.base64URLEncoded()), "invite": .string("inv_0123456789abcdef"),
            "token": .string("invite-token-0123456789abcdef0123456789"), "secret": .string("secret-0123456789abcdef"),
            "exp": .int(exp), "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
        ])
        return try XCTUnwrap(GuestInvite.parse(GuestInvite.prefix + json.encoded().base64URLEncoded()))
    }

    static func welcome(_ join: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        guard join.kind == "guest.join" else { return [] }
        return [("guest.welcome", .obj([
            "req": join.body["req"] ?? .null, "guest": .string("g_mei"), "owner": .string("Eric Owner"),
            "token": .string("device-token-0123456789abcdef"),
            "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")]), .obj(["id": .string("nahida"), "name": .string("Nahida")])]),
        ]))]
    }

    @MainActor
    func joinFixture() throws -> (GuestAccessStore, GuestFakeOwnerMailbox, GuestTestClock) {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.advancesOnEmptyPoll = true
        return (GuestAccessStore(), mailbox, clock)
    }

    // MARK: - Join

    @MainActor
    func testJoinRegistersPutsLaneSenderAndSendsJoin() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = Self.welcome
        let invite = try Self.invite()
        let access = try await GuestJoin.join(invite, deviceName: "  Mei's iPhone  ", store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertEqual(mailbox.registered, [access.keys.inbox])
        XCTAssertEqual(mailbox.senders.map(\.sender), ["lane"])
        XCTAssertEqual(mailbox.senders.first?.token, access.laneToken)
        let join = try XCTUnwrap(mailbox.sent.first)
        XCTAssertEqual(join.opened.kind, "guest.join")
        XCTAssertEqual(join.token, invite.token)
        XCTAssertEqual(join.idempotencyKey, join.opened.id)
        XCTAssertTrue(join.opened.id.hasPrefix("j."))
        XCTAssertEqual(join.opened.link, access.deviceID)
        let body = join.opened.body
        XCTAssertEqual(body["invite"]?.string, invite.invite)
        XCTAssertEqual(body["secret"]?.string, invite.secret)
        XCTAssertEqual(body["inbox"]?.string, access.keys.inbox)
        XCTAssertEqual(body["token"]?.string, access.laneToken)
        XCTAssertEqual(body["mailbox"]?.string, "https://rooms.milim.dev")
        XCTAssertEqual(body["device"]?["name"]?.string, "Mei's iPhone")
        XCTAssertEqual(join.opened.id, "j." + (body["req"]?.string ?? ""))
    }

    @MainActor
    func testWelcomeSavesTheGuest() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = Self.welcome
        let access = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertTrue(access.isJoined)
        XCTAssertEqual(access.guestID, "g_mei")
        XCTAssertEqual(access.sendToken, "device-token-0123456789abcdef")
        XCTAssertEqual(access.ownerName, "Eric Owner")
        XCTAssertEqual(access.bots.map(\.id), ["furina", "nahida"])
        XCTAssertNil(access.pendingJoin)
        XCTAssertEqual(GuestAccessStore().joined.map(\.guestID), ["g_mei"])
        XCTAssertFalse(mailbox.acks.isEmpty)
    }

    @MainActor
    func testRefusalCodesMapAndRemoveTheRecord() async throws {
        let cases: [(String, GuestJoinError)] = [("invite_used", .used), ("invite_expired", .expired), ("invite_unknown", .unknown),
                                                 ("already_joined", .alreadyJoined)]
        for (code, expected) in cases {
            let (store, mailbox, clock) = try joinFixture()
            mailbox.respond = { join in
                [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
            }
            do {
                _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
                XCTFail(code)
            } catch let error as GuestJoinError {
                XCTAssertEqual(error, expected, code)
            }
            XCTAssertTrue(store.all.isEmpty, code)
        }
    }

    /// A join left (its saved record removed) while the welcome is on its way isn't saved back.
    @MainActor
    func testAJoinLeftBeforeItsWelcomeStaysGone() async throws {
        let (store, mailbox, clock) = try joinFixture()
        let invite = try Self.invite()
        mailbox.respond = { join in
            store.remove(ownerInbox: invite.inbox)
            return Self.welcome(join)
        }
        do {
            _ = try await GuestJoin.join(invite, deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch {}
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(GuestAccessStore().all.isEmpty)
    }

    @MainActor
    func testAnUnavailableRefusalKeepsTheSavedJoin() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertNotNil(store.all.first?.pendingJoin)
        // Read once: a try after the owner recovers reaches its welcome, not this refusal again.
        mailbox.respond = Self.welcome
        let saved = try XCTUnwrap(store.all.first)
        let joined = try await GuestJoin.finish(saved, store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertTrue(joined.isJoined)
    }

    @MainActor
    func testAnExpiredInviteIsRefusedBeforeAnyCall() async throws {
        let (store, mailbox, clock) = try joinFixture()
        do {
            _ = try await GuestJoin.join(try Self.invite(exp: 1_797_600_000), deviceName: "iPhone", store: store, mailbox: mailbox,
                                         now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .expired)
        }
        XCTAssertTrue(mailbox.registered.isEmpty)
        XCTAssertTrue(mailbox.sent.isEmpty)
        XCTAssertTrue(store.all.isEmpty)
    }

    @MainActor
    func testAGoneInviteSenderIsUsedOrExpired() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.sendError = { _ in GuestMailboxError(code: "unauthorized", status: 401) }
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .used)
        }
        XCTAssertTrue(store.all.isEmpty)
    }

    @MainActor
    func testNoAnswerResendsTheSameJoinOnceThenTimesOut() async throws {
        let (store, mailbox, clock) = try joinFixture()
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertEqual(mailbox.kinds, ["guest.join", "guest.join"])
        XCTAssertEqual(Set(mailbox.sent.map(\.idempotencyKey)).count, 1)
        XCTAssertEqual(Set(mailbox.sent.map { $0.opened.body["req"]?.string ?? "" }).count, 1)
        // Kept, so a relaunch can finish it.
        XCTAssertNotNil(store.all.first?.pendingJoin)
    }

    @MainActor
    func testARelaunchFinishesASavedJoin() async throws {
        let (store, mailbox, clock) = try joinFixture()
        let invite = try Self.invite()
        do {
            _ = try await GuestJoin.join(invite, deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        } catch {}
        let saved = try XCTUnwrap(GuestAccessStore().all.first)
        let firstReq = mailbox.sent.first?.opened.body["req"]?.string
        mailbox.respond = Self.welcome
        let relaunched = GuestAccessStore()
        let access = try await GuestJoin.join(invite, deviceName: "iPhone", store: relaunched, mailbox: mailbox, now: { clock.now })
        XCTAssertTrue(access.isJoined)
        XCTAssertEqual(access.keys, saved.keys)
        XCTAssertEqual(access.deviceID, saved.deviceID)
        XCTAssertEqual(mailbox.sent.last?.opened.body["req"]?.string, firstReq)
    }

    @MainActor
    func testAJoinedOwnerRefusesASecondJoin() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = Self.welcome
        _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined twice")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .alreadyJoined)
        }
    }

    // MARK: - Session

    @MainActor
    func sessionFixture(respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] },
                        openTurns: [GuestOpenTurn] = [], requestWait: TimeInterval = 0.3)
        throws -> (GuestSession, GuestFakeOwnerMailbox, GuestAccessStore, GuestTestClock) {
        let clock = GuestTestClock()
        var access = try Self.access()
        access.openTurns = openTurns
        let store = GuestAccessStore()
        store.save(access)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        mailbox.respond = respond
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now }, requestWait: requestWait)
        return (session, mailbox, store, clock)
    }

    static func ok(_ opened: RoomEnvelope.Opened, _ data: GuestJSON) -> [(String, GuestJSON)] {
        [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(true), "data": data]))]
    }

    /// The owner's current bots replace the invite's, and are kept for the next launch.
    @MainActor
    func testRefreshBotsKeepsTheOwnersCurrentBots() async throws {
        let (session, _, store, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("nahida"), "name": .string("Nahida")])])]))
        })
        session.start()
        defer { session.stop() }
        await session.refreshBots()
        XCTAssertEqual(session.access.bots, [GuestBot(id: "nahida", name: "Nahida")])
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.bots, [GuestBot(id: "nahida", name: "Nahida")])
    }

    @MainActor
    func testRequestsMatchAnswersByReq() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])])]))
        })
        // An answer to some other request comes first and is not taken.
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": .string("q_other"), "ok": .bool(true), "data": .obj([:])]),
                            link: "dev_owner")
        session.start()
        defer { session.stop() }
        let bots = try await session.bots()
        XCTAssertEqual(bots, [GuestBot(id: "furina", name: "Furina")])
        let sent = try XCTUnwrap(mailbox.sent.first)
        XCTAssertEqual(sent.token, "device-token-0123456789")
        XCTAssertEqual(sent.idempotencyKey, "q." + (sent.opened.body["req"]?.string ?? ""))
        XCTAssertEqual(sent.opened.link, "dev_owner")
    }

    @MainActor
    func testAResentRequestKeepsItsReqAndTakesOneAnswer() async throws {
        var asked = 0
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            asked += 1
            return asked == 1 ? [] : Self.ok(opened, .obj(["chats": .array([])]))
        })
        session.start()
        defer { session.stop() }
        let chats = try await session.chats(bot: "furina")
        XCTAssertEqual(chats, [])
        XCTAssertEqual(mailbox.kinds, ["guest.chats", "guest.chats"])
        XCTAssertEqual(Set(mailbox.sent.map { $0.opened.body["req"]?.string ?? "" }).count, 1)
    }

    @MainActor
    func testNoAnswerTwiceIsUnreachable() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.bots()
            XCTFail("answered")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "unreachable")
        }
        XCTAssertEqual(mailbox.kinds.count, 2)
    }

    @MainActor
    func testRefusalCodesSurface() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("not_yours")]))]
        })
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.page(chat: "c_1")
            XCTFail("answered")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "not_yours")
        }
    }

    @MainActor
    func testReaderAcksAfterHandlingAndSavesCursor() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        try mailbox.deliver(kind: "guest.stream", body: .obj(["turn": .string("t_1"), "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("Hi")])])]),
                            link: "dev_owner")
        try mailbox.deliver(kind: "guest.stream", body: .obj(["turn": .string("t_1"), "n": .int(1), "items": .array([.obj(["t": .string("delta"), "text": .string(" there")])])]),
                            link: "dev_owner")
        session.start()
        defer { session.stop() }
        try await waitUntil { session.access.cursor == 2 }
        XCTAssertEqual(session.transcripts["t_1"]?.text, "Hi there")
        XCTAssertEqual(mailbox.acks.first, 2)
        XCTAssertEqual(GuestAccessStore().all.first?.cursor, 2)
    }

    @MainActor
    func testAnEnvelopeThatDoesNotOpenIsAckedAndDropped() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        try mailbox.deliver(kind: "guest.stream", body: .obj(["turn": .string("t_1"), "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("Hi")])])]),
                            link: "dev_owner", sender: "someone-else")
        session.start()
        defer { session.stop() }
        try await waitUntil { session.access.cursor == 1 }
        XCTAssertNil(session.transcripts["t_1"])
        XCTAssertEqual(mailbox.acks, [1])
        XCTAssertNil(session.heardAt)
    }

    @MainActor
    func testRevokedWipesOnlyThatOwner() async throws {
        let (session, mailbox, store, _) = try sessionFixture()
        store.save(try Self.access(owner: "stranger", name: "Ana"))
        var told: GuestAccess?
        session.onRevoked = { told = $0 }
        let revoked = try mailbox.sealedForGuest(kind: "guest.revoked", body: .obj([:]), link: "dev_owner", seq: 1)
        session.handle(revoked)
        XCTAssertTrue(session.revoked)
        XCTAssertEqual(told?.ownerName, "Eric")
        XCTAssertEqual(GuestAccessStore().all.map(\.ownerName), ["Ana"])
        do {
            _ = try await session.bots()
            XCTFail("answered")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "revoked")
        }
    }

    @MainActor
    func testA401OnSendIsRevoked() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        mailbox.sendError = { _ in GuestMailboxError(code: "unauthorized", status: 401) }
        do {
            _ = try await session.bots()
            XCTFail("answered")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "revoked")
        }
        XCTAssertTrue(session.revoked)
        XCTAssertTrue(GuestAccessStore().all.isEmpty)
    }

    @MainActor
    func testASendIsAcceptedWithItsChatAndClosesOnDone() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_new_1")]))
                + [("guest.stream", .obj(["turn": turn, "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("Hel")])])])),
                   ("guest.done", .obj(["turn": turn, "n": .int(1), "part": .int(0), "parts": .int(1), "text": .string("Hello"),
                                        "usage": .obj([:])]))]
        })
        session.start()
        defer { session.stop() }
        let sent = try await session.send(chat: "new", bot: "furina", text: "Hi Furina")
        XCTAssertEqual(sent.chat, "c_new_1")
        XCTAssertEqual(session.chatOfTurn[sent.turn], "c_new_1")
        let body = try XCTUnwrap(mailbox.sent.first?.opened.body)
        XCTAssertEqual(body["turn"]?.string, sent.turn)
        XCTAssertEqual(body["chat"]?.string, "new")
        XCTAssertEqual(body["bot"]?.string, "furina")
        XCTAssertEqual(body["text"]?.string, "Hi Furina")
        try await waitUntil { session.access.openTurns.isEmpty }
        XCTAssertEqual(session.transcripts[sent.turn]?.text, "Hello")
        XCTAssertTrue(GuestAccessStore().all.first?.openTurns.isEmpty ?? false)
    }

    @MainActor
    func testAnUnreachableSendStaysOpenToBeAskedAfter() async throws {
        let (session, _, _, _) = try sessionFixture()
        let sent = try await session.send(chat: "c_1", bot: "furina", text: "Hi")
        XCTAssertEqual(sent.chat, "c_1")
        XCTAssertEqual(GuestAccessStore().all.first?.openTurns.map(\.turn), [sent.turn])
        XCTAssertEqual(GuestAccessStore().all.first?.openTurns.first?.text, "Hi")
    }

    @MainActor
    func testAStoppedSessionNeverSavesItsRecordBack() async throws {
        let open = GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: Date(timeIntervalSince1970: 1_797_599_990), retryOf: nil)
        let (session, mailbox, store, _) = try sessionFixture(openTurns: [open])
        session.start()
        session.stop()
        store.remove(ownerInbox: session.access.ownerInbox)
        // The turn's done arrives after the stop (a fetch that was in flight): it closes the turn, saving nothing.
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_open"), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Hello"),
            "usage": .obj([:])]), link: "dev_owner", seq: 5))
        XCTAssertNil(store.access(ownerInbox: session.access.ownerInbox))
    }

    @MainActor
    func testRelaunchSyncsAnOpenTurnInsteadOfResending() async throws {
        let open = GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: 3,
                                 sentAt: Date(timeIntervalSince1970: 1_797_599_990), retryOf: nil)
        let (session, mailbox, _, _) = try sessionFixture(openTurns: [open])
        session.start()
        defer { session.stop() }
        try await waitUntil { !mailbox.kinds.isEmpty }
        XCTAssertEqual(mailbox.kinds, ["guest.sync"])
        let body = try XCTUnwrap(mailbox.sent.first?.opened.body)
        XCTAssertEqual(body["turn"]?.string, "t_open")
        XCTAssertEqual(body["after"]?.int, -1)
    }

    @MainActor
    func testASyncRefusedAsUnknownSendsTheSameTurnOnce() async throws {
        let open = GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: Date(timeIntervalSince1970: 1_797_599_990), retryOf: nil)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.sync" else { return [] }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unknown")]))]
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        try await waitUntil { mailbox.kinds.contains("guest.send") }
        let resent = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.send" }?.opened.body)
        XCTAssertEqual(resent["turn"]?.string, "t_open")
        XCTAssertEqual(resent["text"]?.string, "Hi")
        // A second unknown fails the turn instead of sending it a third time.
        session.sync(turn: "t_open", after: -1)
        try await waitUntil { session.transcripts["t_open"]?.state == .failed(code: "not_sent", tools: nil) }
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 1)
    }

    @MainActor
    func testLeaveRemovesTheRecordEvenWithNoAnswer() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        mailbox.advancesOnEmptyPoll = true
        session.start()
        await session.leave()
        XCTAssertEqual(mailbox.kinds, ["guest.leave"])
        XCTAssertTrue(session.revoked)
        XCTAssertTrue(GuestAccessStore().all.isEmpty)
    }

    @MainActor
    func testLeaveDoesNotCallOnRevoked() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.leave" ? [("guest.revoked", .obj([:]))] : []
        })
        var told = false
        session.onRevoked = { _ in told = true }
        session.start()
        await session.leave()
        XCTAssertFalse(told)
        XCTAssertTrue(GuestAccessStore().all.isEmpty)
    }

    @MainActor
    func testSlashTextIsRefusedLocally() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        do {
            _ = try await session.send(chat: "c_1", bot: "furina", text: "/reset")
            XCTFail("sent")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "slash_refused")
        }
        XCTAssertTrue(mailbox.sent.isEmpty)
        XCTAssertTrue(session.access.openTurns.isEmpty)
    }

    @MainActor
    func testPagesReadAuthors() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Morning"), "at": .int(1_797_600_000), "author": .string("owner")]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Hi"), "at": .int(1_797_600_010),
                      "author": .obj(["id": .string("g_mei"), "name": .string("Mei")])]),
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Hello"), "at": .double(1_797_600_020.5),
                      "truncated": .bool(true)]),
            ]), "more": .bool(true)]))
        })
        session.start()
        defer { session.stop() }
        let page = try await session.page(chat: "c_1")
        XCTAssertTrue(page.more)
        XCTAssertEqual(page.messages.map(\.author), [.owner, .guest(id: "g_mei", name: "Mei"), nil])
        XCTAssertEqual(page.messages.last?.truncated, true)
        XCTAssertEqual(page.messages.last?.at, Date(timeIntervalSince1970: 1_797_600_020.5))
    }

    // MARK: - Helpers

    @MainActor
    func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping @MainActor () -> Bool) async throws {
        let until = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < until else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
