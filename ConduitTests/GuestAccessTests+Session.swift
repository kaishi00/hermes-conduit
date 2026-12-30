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

    /// Starts now, for a test whose GuestApp hears from the owner: GuestApp's sessions and joins read the
    /// real clock, and never open a message more than a week old (`RoomEnvelope.maxAge`).
    static func real() -> GuestTestClock { GuestTestClock(Date().timeIntervalSince1970) }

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
    private(set) var acks: [Int64] = []
    private var pending: [GuestDelivered] = []
    private var seq: Int64 = 0
    private var guestSign: Data?
    private var guestSeal: Data?
    /// Answers to one opened send, as (kind, body).
    var respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] }
    /// An empty long poll moves the clock by its whole wait (joins and Leave time out by it).
    var advancesOnEmptyPoll = false
    /// A refusal for the nth send (from 0), or nil to take it.
    var sendError: (Int) -> GuestMailboxError? = { _ in nil }
    /// Moves the clock this much inside a fetch (a long poll that returns past the join deadline).
    var advanceOnFetch: TimeInterval = 0
    /// Waits this long inside a send, so two requests can overlap.
    var sendDelay: TimeInterval = 0
    /// Moves the clock this much inside a send (the leave POST taking a while).
    var advanceOnSend: TimeInterval = 0
    /// Rows after a page's last that couldn't be read: `next` is past them.
    var unreadable: Int64 = 0

    init(owner: GuestKeys, clock: GuestTestClock, guest: GuestKeys? = nil) {
        self.owner = owner
        self.clock = clock
        guestSign = guest?.signPublic
        guestSeal = guest?.sealPublic
    }

    var kinds: [String] { lock.withLock { sent.map(\.opened.kind) } }

    func bodies(_ kind: String) -> [GuestJSON] { lock.withLock { sent.filter { $0.opened.kind == kind }.map(\.opened.body) } }

    func register(keys: GuestKeys) async throws {
        lock.withLock { registered.append(keys.inbox) }
    }

    func putSender(_ sender: String, token: String, keys: GuestKeys) async throws {
        lock.withLock { senders.append((sender, token)) }
    }

    func fetch(keys: GuestKeys, after: Int64, limit: Int, wait: Int) async throws -> (envelopes: [GuestDelivered], next: Int64) {
        if advanceOnFetch > 0 { clock.advance(advanceOnFetch) }
        let page = lock.withLock { pending.filter { $0.seq > after } }
        if page.isEmpty {
            if advancesOnEmptyPoll { clock.advance(TimeInterval(wait)) }
            try await Task.sleep(nanoseconds: 5_000_000)
            return ([], after)
        }
        return (page, page.last!.seq + unreadable)
    }

    func ack(keys: GuestKeys, through: Int64) async throws {
        lock.withLock {
            acks.append(through)
            pending.removeAll { $0.seq <= through }
        }
    }

    func send(inbox: String, token: String, data: Data, idempotencyKey: String) async throws {
        if sendDelay > 0 { try await Task.sleep(nanoseconds: UInt64(sendDelay * 1_000_000_000)) }
        if advanceOnSend > 0 { clock.advance(advanceOnSend) }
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
                                         at: Int64(clock.now.timeIntervalSince1970))
        lock.withLock {
            seq += 1
            pending.append(GuestDelivered(seq: seq, sender: sender, data: data))
        }
    }

    func sealedForGuest(kind: String, body: GuestJSON, link: String, seq: Int, sender: String = GuestJoin.laneSender) throws -> GuestDelivered {
        let (sign, seal) = lock.withLock { (guestSign, guestSeal) }
        let data = try RoomEnvelope.seal(body, kind: kind, id: "o." + GuestJoin.randomID(12), link: link, from: owner,
                                         toSign: XCTUnwrap(sign), toSeal: XCTUnwrap(seal),
                                         at: Int64(clock.now.timeIntervalSince1970))
        return GuestDelivered(seq: Int64(seq), sender: sender, data: data)
    }
}

private extension RoomEnvelope.Opened {
    static let placeholder = RoomEnvelope.Opened(link: "", from: "", to: "", id: "", kind: "refused", at: 0, body: .obj([:]),
                                                 senderSign: Data())
}

extension GuestAccessTests {
    // MARK: - Fixtures

    static func invite(exp: Int64 = 1_797_600_000 + 86_400) throws -> GuestInvite {
        let owner = try keys("owner")
        let json = GuestJSON.obj([
            "v": .int(1), "owner": .string("Eric"), "mailbox": .string("https://rooms.milim.dev"),
            "inbox": .string(owner.inbox), "sign": .string(owner.signPublic.base64URLEncoded()),
            "seal": .string(owner.sealPublic.base64URLEncoded()), "invite": .string("inv_0123456789abcdef"),
            "token": .string("invite-token-0123456789abcdef0123456789"), "secret": .string("secret-0123456789abcdef"),
            "exp": .integer(exp), "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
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
    func joinFixture(clock: GuestTestClock = GuestTestClock()) throws -> (GuestAccessStore, GuestFakeOwnerMailbox, GuestTestClock) {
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

    /// A bad row in the welcome can't cost a join that can't be tried again (issue 5195).
    @MainActor
    func testAWelcomeLeavesOutBotsItCantUseAndStillJoins() async throws {
        let (store, mailbox, clock) = try joinFixture()
        let row = { (id: String, name: String) in GuestJSON.obj(["id": .string(id), "name": .string(name)]) }
        mailbox.respond = { join in
            guard join.kind == "guest.join" else { return [] }
            return [("guest.welcome", .obj([
                "req": join.body["req"] ?? .null, "guest": .string("g_mei"), "token": .string("device-token-0123456789abcdef"),
                "bots": .array([row("furina", "Furina"), row("furina", "Again"), row("nahida ", "Padded"), row("mona", "")]),
            ]))]
        }
        let access = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertTrue(access.isJoined)
        XCTAssertEqual(access.bots, [GuestBot(id: "furina", name: "Furina")])
    }

    @MainActor
    func testRefusalCodesMapAndRemoveTheRecord() async throws {
        let cases: [(String, GuestJoinError)] = [("invite_used", .used), ("invite_expired", .expired), ("invite_unknown", .unknown),
                                                 ("already_joined", .alreadyJoined), ("stale_bot", .staleBot)]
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

    /// A stale-bot join refusal removes the held record; a later explicit try after the owner fixes it can join.
    @MainActor
    func testAStaleBotJoinRefusalRemovesTheRecordAndCanRetryAfterOwnerFixes() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("stale_bot")]))]
        }
        let invite = try Self.invite()
        do {
            _ = try await GuestJoin.join(invite, deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .staleBot)
        }
        XCTAssertTrue(store.all.isEmpty, "a held join isn't kept for an automatic retry")
        let retryMailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        retryMailbox.advancesOnEmptyPoll = true
        retryMailbox.respond = Self.welcome
        let access = try await GuestJoin.join(invite, deviceName: "iPhone", store: store, mailbox: retryMailbox, now: { clock.now })
        XCTAssertTrue(access.isJoined)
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
                        openTurns: [GuestOpenTurn] = [], requestWait: TimeInterval = 0.3,
                        access: GuestAccess? = nil, removalRetryDelay: TimeInterval = 2,
                        defaults: UserDefaults = .standard)
        throws -> (GuestSession, GuestFakeOwnerMailbox, GuestAccessStore, GuestTestClock) {
        let clock = GuestTestClock()
        var record = try access ?? Self.access()
        record.openTurns = openTurns
        let store = GuestAccessStore(defaults: defaults)
        store.save(record)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: record.keys)
        mailbox.respond = respond
        let session = GuestSession(access: record, store: store, mailbox: mailbox, now: { clock.now },
                                   requestWait: requestWait, removalRetryDelay: removalRetryDelay)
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

    /// The host omits gone bots entirely; an explicit empty grant is authoritative.
    @MainActor
    func testGuestBotsAcceptsAnExplicitEmptyRoster() async throws {
        let (empty, _, emptyStore, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            return Self.ok(opened, .obj(["bots": .array([])]))
        })
        empty.start()
        defer { empty.stop() }
        await empty.refreshBots()
        XCTAssertEqual(empty.access.bots, [])
        XCTAssertEqual(emptyStore.access(ownerInbox: empty.access.ownerInbox)?.bots, [])
    }

    /// A transient lookup failure or malformed reply never silently clears the saved grants.
    @MainActor
    func testGuestBotsTransientFailureAndMalformedReplyKeepSavedBots() async throws {
        let (failed, _, failedStore, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        })
        failed.start()
        defer { failed.stop() }
        do {
            _ = try await failed.bots()
            XCTFail("expected unavailable")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "unavailable")
        }
        await failed.refreshBots()
        XCTAssertEqual(failed.access.bots, [GuestBot(id: "furina", name: "Furina")])
        XCTAssertEqual(failedStore.access(ownerInbox: failed.access.ownerInbox)?.bots, [GuestBot(id: "furina", name: "Furina")])

        let (malformed, _, malformedStore, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            return Self.ok(opened, .obj([:]))
        })
        malformed.start()
        defer { malformed.stop() }
        await malformed.refreshBots()
        XCTAssertEqual(malformed.access.bots, [GuestBot(id: "furina", name: "Furina")])
        XCTAssertEqual(malformedStore.access(ownerInbox: malformed.access.ownerInbox)?.bots, [GuestBot(id: "furina", name: "Furina")])
    }

    @MainActor
    func testGuestRosterRejectsPartialInvalidOrDuplicateRowsBeforePersistence() async throws {
        let valid = GuestJSON.obj(["id": .string("mei"), "name": .string("Mei")])
        let cases: [[GuestJSON]] = [[.obj([:])], [valid, .obj([:])], [valid, valid],
                                    [valid, .obj(["id": .string("ghost")])],
                                    [.obj(["id": .string("mei "), "name": .string("Mei")])],
                                    [valid, .obj(["id": .string("mei "), "name": .string("Mei")])],
                                    [.obj(["id": .string(" mei"), "name": .string("Mei")])],
                                    [.obj(["id": .string("\u{FEFF}mei"), "name": .string("Mei")])],
                                    [.obj(["id": .string(""), "name": .string("Mei")])],
                                    [.obj(["id": .string("mei"), "name": .string("  ")])]]
        for rows in cases {
            let (session, _, store, _) = try sessionFixture(respond: { opened in
                guard opened.kind == "guest.bots" else { return [] }
                return Self.ok(opened, .obj(["bots": .array(rows), "features": .array([.string("files")])]))
            })
            session.start()
            defer { session.stop() }
            let before = session.access
            do {
                _ = try await session.bots()
                XCTFail("Expected invalid roster refusal")
            } catch let error as GuestRequestError {
                XCTAssertEqual(error.code, "unavailable")
            }
            await session.refreshBots()
            XCTAssertEqual(session.access.bots, before.bots)
            XCTAssertEqual(store.access(ownerInbox: before.ownerInbox)?.bots, before.bots)
            XCTAssertEqual(session.access.featureList, before.featureList)
            XCTAssertEqual(store.access(ownerInbox: before.ownerInbox)?.featureList, before.featureList)
        }
    }

    @MainActor
    func testGuestRosterKeepsDisplayNamePadding() async throws {
        let (session, _, store, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.bots" else { return [] }
            let row = GuestJSON.obj(["id": .string("mei"), "name": .string("  Mei  ")])
            return Self.ok(opened, .obj(["bots": .array([row])]))
        })
        session.start()
        defer { session.stop() }
        await session.refreshBots()
        let expected = [GuestBot(id: "mei", name: "  Mei  ")]
        XCTAssertEqual(session.access.bots, expected)
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.bots, expected)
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

    /// Rows left out of a page are acked with it, or the mailbox keeps them (issue 5652).
    @MainActor
    func testRowsReadPastAreAcked() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        mailbox.unreadable = 2
        try mailbox.deliver(kind: "guest.stream", body: .obj(["turn": .string("t_1"), "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("Hi")])])]),
                            link: "dev_owner")
        session.start()
        defer { session.stop() }
        try await waitUntil { session.access.cursor == 3 }
        XCTAssertEqual(session.transcripts["t_1"]?.text, "Hi")
        XCTAssertEqual(mailbox.acks, [3])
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

    // MARK: - Join deadline, acks and the saved record

    /// A fetch that comes back past the 60 s deadline doesn't save the welcome it carried.
    @MainActor
    func testAJoinDoesNotSaveAWelcomeAfterItsDeadline() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = Self.welcome
        mailbox.advanceOnFetch = GuestJoin.totalWait + 1
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined after the deadline")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertNotNil(store.all.first?.pendingJoin)
        XCTAssertFalse(store.joined.contains { $0.isJoined })
        XCTAssertTrue(mailbox.acks.isEmpty)
    }

    /// The welcome is acked only once the joined record is saved: a failed save leaves it to be read again.
    @MainActor
    func testAWelcomeIsAckedOnlyAfterItsRecordIsSaved() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.welcome
        var writes = 0
        let store = GuestAccessStore(read: { .empty }, write: { _ in
            writes += 1
            return writes == 1  // the pending join is saved; the welcome's record isn't
        }, clear: { true })
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined without saving")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(mailbox.acks.isEmpty)
        XCTAssertNotNil(store.all.first?.pendingJoin)
    }

    /// A device-level revoke carries no req: the welcome page still ends the join on it.
    @MainActor
    func testADeviceRevokeOnTheWelcomePageEndsTheJoin() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = { _ in [("guest.revoked", .obj([:]))] }
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .used)
        }
        XCTAssertTrue(store.all.isEmpty)
    }

    /// A read-past refusal is acked only once the cursor that reads past it is saved.
    @MainActor
    func testAReadPastRefusalIsNotAckedWhenItsSaveFails() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        var writes = 0
        let store = GuestAccessStore(read: { .empty }, write: { _ in
            writes += 1
            return writes == 1
        }, clear: { true })
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
            XCTFail("joined")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertTrue(mailbox.acks.isEmpty)
        XCTAssertEqual(store.all.first?.cursor, 0)
    }

    /// An unreadable saved record is not an empty list, and joining says so rather than replacing it.
    @MainActor
    func testAnUnreadableSavedRecordIsNotTreatedAsEmpty() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(Data("not a guest record".utf8)))
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let store = GuestAccessStore()
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertFalse(store.save(try Self.access()))
        XCTAssertFalse(store.remove(ownerInbox: try Self.keys("owner").inbox))
        XCTAssertFalse(store.wipeAll())
        // The bytes are still there, not replaced.
        backend.unreadableAccounts = []
        XCTAssertEqual(GuestAccessStore().unreadable, true)
        do {
            _ = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store,
                                         mailbox: GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: GuestTestClock()),
                                         now: { Date(timeIntervalSince1970: 1_797_600_000) })
            XCTFail("joined over an unreadable record")
        } catch let error as GuestJoinError {
            XCTAssertEqual(error, .storeUnreadable)
        }
        // None of those normal paths reset the unreadable record.
        XCTAssertTrue(store.unreadable)
    }

    /// A store whose record doesn't decode is unreadable too, never silently empty.
    @MainActor
    func testACorruptSavedRecordIsUnreadable() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(Data("[] trailing".utf8)))
        let store = GuestAccessStore()
        XCTAssertTrue(store.unreadable)
        XCTAssertFalse(store.save(try Self.access()))
    }

    /// Explicit reset clears an unreadable record: the store is empty and a join works again.
    @MainActor
    func testResetUnreadableClearsTheRecordAndLetsJoinAgain() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(Data("[] trailing".utf8)))
        let store = GuestAccessStore()
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(store.resetUnreadable())
        XCTAssertFalse(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertFalse(backend.hasAccount(KeychainHelper.guestAccessKey))
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.welcome
        mailbox.advancesOnEmptyPoll = true
        let joined = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store,
                                              mailbox: mailbox, now: { clock.now })
        XCTAssertTrue(joined.isJoined)
        XCTAssertTrue(store.joined.map(\.guestID) == ["g_mei"])
    }

    /// A reset whose clear fails leaves the store unreadable and says so.
    @MainActor
    func testResetUnreadableReportsAClearFailure() {
        let store = GuestAccessStore(read: { .unreadable }, write: { _ in true }, clear: { false })
        XCTAssertTrue(store.unreadable)
        XCTAssertFalse(store.resetUnreadable())
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
    }

    /// A join re-reads the saved record first: a transient read failure that clears heals without a reset.
    @MainActor
    func testAJoinReReadsTheStoreAndHealsOnceTheRecordIsReadable() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(try JSONEncoder().encode([try Self.access(owner: "stranger", name: "Ana")])))
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let store = GuestAccessStore()
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        // The Keychain unlocks: the next join re-reads the record and joins.
        backend.unreadableAccounts = []
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.welcome
        mailbox.advancesOnEmptyPoll = true
        let joined = try await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store,
                                              mailbox: mailbox, now: { clock.now })
        XCTAssertFalse(store.unreadable)
        XCTAssertEqual(store.all.map(\.ownerName), ["Ana", "Eric Owner"])
        XCTAssertTrue(joined.isJoined)
    }

    /// A reload that can't read keeps the last readable records in memory (sessions and files stay)
    /// while writes stay blocked until the record reads again.
    @MainActor
    func testAReloadFailureKeepsTheLastReadableRecords() throws {
        let access = try Self.access()
        let data = try JSONEncoder().encode([access])
        var readable = true
        let store = GuestAccessStore(read: { readable ? .data(data) : .unreadable }, write: { _ in false }, clear: { false })
        XCTAssertEqual(store.all.map(\.ownerInbox), [access.ownerInbox])
        readable = false
        store.reload()
        XCTAssertTrue(store.unreadable)
        XCTAssertEqual(store.all.map(\.ownerInbox), [access.ownerInbox])
        XCTAssertFalse(store.save(access))
        XCTAssertFalse(store.remove(ownerInbox: access.ownerInbox))
        readable = true
        store.reload()
        XCTAssertFalse(store.unreadable)
        XCTAssertEqual(store.all.map(\.ownerInbox), [access.ownerInbox])
    }

    /// A refused delete is reported, so Leave never says it removed a record that stayed.
    @MainActor
    func testRemoveReportsARefusedDelete() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let store = GuestAccessStore()
        let access = try Self.access()
        XCTAssertTrue(store.save(access))
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        XCTAssertFalse(store.remove(ownerInbox: access.ownerInbox))
        XCTAssertEqual(store.all.map(\.ownerInbox), [access.ownerInbox])
    }

    /// A delayed session write from the previous fixture must not replace the new fixture's
    /// unreadable record. A different device ID makes accidental replacement observable.
    @MainActor
    func testLateGuestWriteStaysOnItsOriginalKeychain() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let priorBackend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(priorBackend)
        let (prior, _, _, _) = try sessionFixture(defaults: defaults)
        defer { prior.stop() }

        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let old = try Self.access()
        let current = GuestAccess(
            ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
            ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_current", laneToken: old.laneToken,
            pendingJoin: nil, sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName,
            bots: old.bots, cursor: 0, openTurns: [])
        let (session, mailbox, store, _) = try sessionFixture(access: current, defaults: defaults)
        defer { session.stop() }
        mailbox.advanceOnSend = 10
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        store.reload()
        XCTAssertTrue(store.unreadable)
        let left = await session.leave()
        XCTAssertFalse(left)
        XCTAssertTrue(prior.update { $0.cursor = 42 })
        backend.unreadableAccounts = []
        guard case .data(let bytes) = KeychainHelper.readGuestAccess() else {
            return XCTFail("The current record should remain until the healing read")
        }
        let records = try JSONDecoder().decode([GuestAccess].self, from: bytes)
        XCTAssertEqual(records.map(\.deviceID), [current.deviceID])
        store.reload()
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(GuestAccessStore(defaults: defaults).all.isEmpty)

        // Leave's old reader has not stopped yet. Its write cannot replace another sign-in.
        XCTAssertTrue(store.save(old))
        XCTAssertFalse(session.update { $0.cursor = 99 })
        XCTAssertEqual(store.all.map(\.deviceID), [old.deviceID])
        XCTAssertEqual(GuestAccessStore(defaults: defaults).all.map(\.deviceID), [old.deviceID])
    }

    /// Leave reports failure while the store is unreadable and removes the record once it reads again.
    @MainActor
    func testLeaveReportsFailureWhileTheStoreIsUnreadableAndRemovesWhenItHeals() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let access = try Self.access()
        let store = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(store.save(access))
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        mailbox.advancesOnEmptyPoll = true
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now })
        session.start()
        defer { session.stop() }
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        store.reload()
        XCTAssertTrue(store.unreadable)
        let left = await session.leave()
        XCTAssertFalse(left)
        XCTAssertEqual(store.access(ownerInbox: access.ownerInbox)?.deviceID, access.deviceID)
        backend.unreadableAccounts = []
        guard case .data(let bytes) = KeychainHelper.readGuestAccess() else {
            return XCTFail("Failed Leave lost its saved record before recovery")
        }
        let beforeHeal = try JSONDecoder().decode([GuestAccess].self, from: bytes)
        XCTAssertEqual(beforeHeal.map(\.deviceID), [access.deviceID])
        store.reload()
        XCTAssertFalse(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertFalse(backend.hasAccount(KeychainHelper.guestAccessKey))
        XCTAssertTrue(GuestAccessStore(defaults: defaults).all.isEmpty)
        // The reader can finish a cursor update before GuestApp observes the removal and stops it.
        XCTAssertFalse(session.update { $0.cursor += 1 })
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(GuestAccessStore(defaults: defaults).all.isEmpty)
    }

    /// A refused scoped removal is queued and applied once the store reads and writes again.
    @MainActor
    func testScopedRemoveWriteFailureQueuesAndAppliesOnReload() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let access = try Self.access()
        let store = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(store.save(access))
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        XCTAssertFalse(store.remove(ownerInbox: access.ownerInbox, deviceID: access.deviceID))
        XCTAssertEqual(store.access(ownerInbox: access.ownerInbox)?.deviceID, access.deviceID)
        backend.failingDeletes = []
        store.reload()
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(GuestAccessStore(defaults: defaults).all.isEmpty)
    }

    /// Reset stops live sessions synchronously before reopening writes; a late old-session completion or
    /// Leave can't restore the old record or delete a replacement join for the same owner.
    @MainActor
    func testResetUnreadableStoreStopsSessionsAndScopesLateRemovals() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let old = try Self.access()
        XCTAssertTrue(KeychainHelper.saveGuestAccess(try JSONEncoder().encode([old])))
        let store = GuestAccessStore()
        XCTAssertEqual(store.all.map(\.ownerInbox), [old.ownerInbox])
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        store.reload()
        XCTAssertTrue(store.unreadable)
        XCTAssertEqual(store.all.map(\.ownerInbox), [old.ownerInbox])
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: old.keys)
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: Self.tempRoot())
        defer { app.sessions.values.forEach { $0.stop() } }
        app.refresh()
        let oldSession = try XCTUnwrap(app.session(ownerInbox: old.ownerInbox))
        XCTAssertTrue(oldSession.isLive)
        backend.unreadableAccounts = []
        XCTAssertTrue(app.resetUnreadableStore())
        XCTAssertFalse(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertNil(app.session(ownerInbox: old.ownerInbox))
        XCTAssertFalse(oldSession.isLive)
        let replacement = GuestAccess(
            ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
            ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_replacement", laneToken: old.laneToken,
            pendingJoin: nil, sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName,
            bots: old.bots, cursor: 0, openTurns: [])
        XCTAssertTrue(store.save(replacement))
        // Late work from the old session can't write the old record back or delete the replacement.
        XCTAssertFalse(oldSession.update { $0.cursor = 99 })
        XCTAssertFalse(store.remove(ownerInbox: old.ownerInbox, deviceID: old.deviceID))
        XCTAssertEqual(store.access(ownerInbox: old.ownerInbox)?.deviceID, "dev_replacement")
        app.refresh()
    }

    // MARK: - Late refusals, stopped sessions and kept turns

    /// A late not_yours refusal closes the open chat, as an immediate one does.
    @MainActor
    func testALateNotYoursClosesTheChat() async throws {
        let (session, mailbox, _, clock) = try sessionFixture(requestWait: 0.05)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        _ = await model.send("Hi")
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": send.body["req"] ?? .null, "ok": .bool(false),
                                                             "code": .string("not_yours")]), link: "dev_owner")
        try await waitUntil { session.refusedTurns.contains(turn) }
        let other = GuestChatModel(session: session, bot: GuestBot(id: "nahida", name: "Nahida"), chat: "c_2", now: { clock.now })
        await other.tick()
        XCTAssertFalse(other.closed)
        await model.tick()
        XCTAssertTrue(model.closed)
    }

    /// A turn that closed before its new-chat accept was kept with the placeholder: the accept gives it its chat.
    @MainActor
    func testAClosedTurnKeepsItsChatAfterALateAccept() async throws {
        let (session, mailbox, store, clock) = try sessionFixture(requestWait: 0.05)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil, now: { clock.now })
        _ = await model.send("Hi")
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try mailbox.deliver(kind: "guest.failed", body: .obj(["turn": .string(turn), "n": .int(0), "code": .string("unavailable")]),
                            link: "dev_owner")
        try await waitUntil { store.all.first?.keptTurns?.contains(where: { $0.open.turn == turn }) == true }
        XCTAssertEqual(store.all.first?.keptTurns?.first(where: { $0.open.turn == turn })?.open.chat, "new")
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": send.body["req"] ?? .null, "ok": .bool(true),
                                                             "data": .obj(["turn": .string(turn), "chat": .string("c_9")])]),
                            link: "dev_owner")
        try await waitUntil { store.all.first?.keptTurns?.first(where: { $0.open.turn == turn })?.open.chat == "c_9" }
        XCTAssertEqual(session.chatOfTurn[turn], "c_9")
    }

    /// A failed record update puts the session's record back as it was.
    @MainActor
    func testAFailedUpdateRestoresTheRecord() throws {
        let access = try Self.access()
        let store = GuestAccessStore(read: { .data(try! JSONEncoder().encode([access])) }, write: { _ in false }, clear: { false })
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertFalse(session.update { $0.pushKid = "new-kid" })
        XCTAssertNil(session.access.pushKid)
    }

    /// A stopped session never posts a request a second time, and a cancelled wait doesn't hang.
    @MainActor
    func testAStoppedSessionDoesNotPostAgain() async throws {
        let (session, mailbox, _, _) = try sessionFixture(requestWait: 10)
        session.start()
        let sending = Task { try? await session.bots() }
        try await waitUntil { mailbox.kinds.contains("guest.bots") }
        session.stop()
        _ = await sending.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.bots" }.count, 1)
    }

    @MainActor
    func testACancelledRequestDoesNotPostAgainOrWait() async throws {
        let (session, mailbox, _, _) = try sessionFixture(requestWait: 10)
        session.start()
        defer { session.stop() }
        let asking = Task { try? await session.bots() }
        try await waitUntil { mailbox.kinds.contains("guest.bots") }
        let started = Date()
        asking.cancel()
        _ = await asking.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.bots" }.count, 1)
    }

    /// A send whose open-turn save fails posts nothing.
    @MainActor
    func testASendWhoseSaveFailsPostsNothing() async throws {
        let clock = GuestTestClock()
        let access = try Self.access()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: access.keys)
        let store = GuestAccessStore(read: { .data(try! JSONEncoder().encode([access])) }, write: { _ in false }, clear: { true })
        let session = GuestSession(access: access, store: store, mailbox: mailbox, now: { clock.now })
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.send(chat: "c_1", bot: "furina", text: "Hi")
            XCTFail("sent")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "unavailable")
        }
        XCTAssertTrue(mailbox.kinds.isEmpty)
        XCTAssertTrue(session.sentTurns.isEmpty)
    }

    /// A newer join for the same owner is finished while an old retry sleeps.
    @MainActor
    func testANewerJoinIsFinishedWhileAnOldRetrySleeps() async throws {
        let (store, mailbox, clock) = try joinFixture(clock: .real())
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        _ = try? await GuestJoin.join(try Self.invite(exp: Int64(clock.now.timeIntervalSince1970) + 86_400), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        let old = try XCTUnwrap(store.all.first)
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, finishRetryDelay: 60)
        defer { app.sessions.values.forEach { $0.stop() } }
        app.refresh()
        // A newer join for the same owner, saved while the old one's retry sleeps.
        var newer = old
        newer.pendingJoin = GuestAccess.PendingJoin(req: "j_newer", envelopeID: "j.j_newer", invite: old.pendingJoin?.invite ?? "",
                                                    secret: old.pendingJoin?.secret ?? "", inviteToken: old.pendingJoin?.inviteToken ?? "",
                                                    deviceName: old.pendingJoin?.deviceName ?? "", exp: old.pendingJoin?.exp ?? 0)
        XCTAssertTrue(store.save(newer))
        mailbox.respond = { join in
            join.body["req"]?.string == "j_newer" ? Self.welcome(join) : []
        }
        try await waitUntil { store.all.first?.isJoined == true }
        app.refresh()
    }

    /// A closed failed turn is kept across a relaunch, so Retry is still there.
    @MainActor
    func testAClosedFailedTurnIsKeptAcrossARelaunch() async throws {
        let (session, mailbox, store, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_1")]))
        })
        session.start()
        defer { session.stop() }
        let sent = try await session.send(chat: "c_1", bot: "furina", text: "Book a table")
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string(sent.turn), "n": .int(0), "code": .string("lost"),
            "tools": .array([.obj(["name": .string("web_search"), "state": .string("done")])]),
        ]), link: "dev_owner", seq: 90))
        XCTAssertEqual(store.all.first?.keptTurns?.map(\.open.turn), [sent.turn])
        let saved = try XCTUnwrap(GuestAccessStore().all.first)
        let relaunched = GuestSession(access: saved, store: store, mailbox: mailbox, now: { clock.now })
        let model = GuestChatModel(session: relaunched, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        XCTAssertEqual(model.turns.map(\.text), ["Book a table"])
        XCTAssertEqual(model.reply(sent.turn), .didntFinish(text: "", tools: ["Furina web_search."]))
    }

    /// A late not_yours/revoked refusal closes its chat again after a relaunch, with the refusal words and no Retry.
    @MainActor
    func testALateRefusalStillClosesItsChatAfterARelaunch() async throws {
        let cases = [("not_yours", "This chat isn't yours anymore."), ("revoked", "You no longer have access to this chat.")]
        for (code, words) in cases {
            let (session, mailbox, store, clock) = try sessionFixture(requestWait: 0.05)
            session.start()
            let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
            _ = await model.send("Hi")
            let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
            let turn = try XCTUnwrap(send.body["turn"]?.string)
            try mailbox.deliver(kind: "guest.reply", body: .obj([
                "req": send.body["req"] ?? .null, "ok": .bool(false), "code": .string(code),
            ]), link: "dev_owner")
            try await waitUntil { store.all.first?.keptTurns?.contains(where: { $0.open.turn == turn }) == true }
            session.stop()
            let saved = try XCTUnwrap(GuestAccessStore().all.first)
            let relaunched = GuestSession(access: saved, store: store, mailbox: mailbox, now: { clock.now })
            let reopened = GuestChatModel(session: relaunched, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
            XCTAssertEqual(reopened.reply(turn), .refused(words), code)
            XCTAssertTrue(relaunched.refusedTurns.contains(turn), code)
            await reopened.tick()
            XCTAssertTrue(reopened.closed, code)
        }
    }

    /// A finished turn the page holds is no longer kept; a failed one stays.
    @MainActor
    func testAPageHeldFinishedTurnIsNoLongerKept() async throws {
        let clock = GuestTestClock()
        let newest = Int(clock.now.timeIntervalSince1970)
        let (session, mailbox, store, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            if opened.kind == "guest.page" { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_1")]))
        })
        session.start()
        defer { session.stop() }
        let sent = try await session.send(chat: "c_1", bot: "furina", text: "Hi")
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(sent.turn), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Hello"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        XCTAssertEqual(store.all.first?.keptTurns?.count, 1)
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(newest),
            ]), .obj([
                "id": .int(2), "role": .string("assistant"), "text": .string("Hello"), "at": .int(newest),
            ])]), "more": .bool(false)]))
        }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(store.all.first?.keptTurns?.count ?? 0, 0)
    }

    /// A full upload request map drops its oldest entry, not all of them: a refusal still finds its upload.
    @MainActor
    func testALargeSendKeepsRecentUploadRefusals() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        for i in 0..<257 {
            try await session.uploadChunk(upload: "u1", name: "a.png", size: 257, sha256: "x", i: i, of: 257, data: Data([1]))
        }
        let reqs = mailbox.sent.filter { $0.opened.kind == "guest.upload" }.compactMap { $0.opened.body["req"]?.string }
        XCTAssertEqual(reqs.count, 257)
        // The second chunk's request is still known (the first was dropped as the oldest).
        let refused = try mailbox.sealedForGuest(kind: "guest.reply", body: .obj([
            "req": .string(reqs[1]), "ok": .bool(false), "code": .string("upload_budget"),
        ]), link: "dev_owner", seq: 900)
        session.handle(refused)
        do {
            _ = try await session.attach(upload: "u1")
            XCTFail("attached")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "upload_budget")
        }
    }

    /// A new chat's turn stays drawn while the accept names its chat (no blink between the two).
    @MainActor
    func testANewChatsTurnStaysWhileItsAcceptNamesTheChat() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_9")]))
        })
        session.start()
        defer { session.stop() }
        let sent = try await session.send(chat: "new", bot: "furina", text: "Hi")
        XCTAssertEqual(session.chatOfTurn[sent.turn], "c_9")
        XCTAssertEqual(session.sentTurns(inChat: nil, bot: "furina", including: [sent.turn]).map(\.turn), [sent.turn])
        _ = mailbox
    }

    // MARK: - Removal retries and notices

    /// A transient refused Leave delete lands through the session's own retry.
    @MainActor
    func testLeaveRemovalRetriesAfterATransientDeleteFailure() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(requestWait: 0.3, removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        defer { session.stop() }
        mailbox.advancesOnEmptyPoll = true
        mailbox.respond = { opened in opened.kind == "guest.leave" ? [("guest.revoked", .obj([:]))] : [] }
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        let left = await session.leave()
        XCTAssertFalse(left)
        XCTAssertEqual(store.all.map(\.ownerInbox), [session.access.ownerInbox])
        backend.failingDeletes = []
        try await waitUntil { store.all.isEmpty }
    }

    /// A revoke whose delete fails at first still shows its notice once the retry lands.
    @MainActor
    func testRevokeRemovalRetryShowsTheNoticeOnce() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        var told: [GuestAccess] = []
        session.onRevoked = { told.append($0) }
        session.start()
        defer { session.stop() }
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(told.isEmpty)
        backend.failingDeletes = []
        try await waitUntil { told.count == 1 && store.all.isEmpty }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(told.count, 1)
    }

    /// A delayed retry never removes or announces over a replacement sign-in for the same owner.
    @MainActor
    func testARetryDoesNotAnnounceOverAReplacementSignIn() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        var told: [GuestAccess] = []
        session.onRevoked = { told.append($0) }
        session.start()
        defer { session.stop() }
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        let old = session.access
        let replacement = GuestAccess(
            ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
            ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_replacement", laneToken: old.laneToken,
            pendingJoin: nil, sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName,
            bots: old.bots, cursor: 0, openTurns: [])
        XCTAssertTrue(store.save(replacement))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(told.isEmpty)
        XCTAssertEqual(store.access(ownerInbox: old.ownerInbox)?.deviceID, "dev_replacement")
        backend.failingDeletes = []
    }

    /// A confirmed reset cancels a queued revoke retry and its delayed notice.
    @MainActor
    func testResetCancelsADelayedRevocationNotice() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.2, defaults: defaults)
        var told: [GuestAccess] = []
        session.onRevoked = { told.append($0) }
        session.start()
        defer { session.stop() }
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        store.reload()
        XCTAssertTrue(store.unreadable)
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        backend.unreadableAccounts = []
        session.stop()
        XCTAssertTrue(store.resetUnreadable())
        XCTAssertNil(defaults.data(forKey: GuestAccessStore.pendingRemovalsKey))
        XCTAssertNil(defaults.data(forKey: GuestAccessStore.pendingNoticesKey))
        store.reload()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(told.isEmpty)
        XCTAssertTrue(store.takeLandedRevocations().isEmpty)
    }

    /// A revocation notice queued by a failed removal survives a quit and lands on the next healthy read.
    @MainActor
    func testAQueuedRevocationNoticeSurvivesQuitAndLandsOnHeal() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        var told: [GuestAccess] = []
        session.onRevoked = { told.append($0) }
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(told.isEmpty)
        XCTAssertFalse(store.all.isEmpty)
        session.stop()
        // Only hashed obligations are durable: no owner name, bot name or inbox in UserDefaults.
        let persisted = [defaults.data(forKey: GuestAccessStore.pendingRemovalsKey),
                         defaults.data(forKey: GuestAccessStore.pendingNoticesKey)]
            .compactMap { $0 }.compactMap { String(data: $0, encoding: .utf8) }.joined()
        XCTAssertFalse(persisted.isEmpty)
        XCTAssertFalse(persisted.contains(session.access.ownerName))
        XCTAssertFalse(persisted.contains(session.access.ownerInbox))
        if let bot = session.access.bots.first { XCTAssertFalse(persisted.contains(bot.name)) }
        backend.failingDeletes = []
        let relaunched = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(relaunched.all.isEmpty)
        let app = GuestApp(store: relaunched, mailbox: { _ in mailbox }, downloadsRoot: Self.tempRoot(), uploadsRoot: Self.tempRoot())
        app.refresh()
        XCTAssertEqual(app.revokedNotice?.title, "Eric stopped sharing Furina")
        XCTAssertTrue(relaunched.takeLandedRevocations().isEmpty)
        XCTAssertNil(defaults.data(forKey: GuestAccessStore.pendingRemovalsKey))
        XCTAssertNil(defaults.data(forKey: GuestAccessStore.pendingNoticesKey))
    }

    /// A stopped-sharing notice the Keychain won't delete once it's shown never shows again, and goes
    /// once a delete lands.
    @MainActor
    func testAShownRevocationNoticeStaysGoneWhileTheKeychainRefusesItsDelete() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, _, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        session.stop()
        backend.failingDeletes = [KeychainHelper.guestPendingNoticesKey]
        let relaunched = GuestAccessStore(defaults: defaults)
        XCTAssertEqual(relaunched.takeLandedRevocations().map(\.deviceID), [session.access.deviceID])
        relaunched.reload()
        XCTAssertTrue(relaunched.takeLandedRevocations().isEmpty)
        let kept = try XCTUnwrap(defaults.data(forKey: GuestAccessStore.consumedNoticesKey))
        XCTAssertFalse(String(decoding: kept, as: UTF8.self).contains(session.access.ownerInbox))
        XCTAssertTrue(GuestAccessStore(defaults: defaults).takeLandedRevocations().isEmpty)
        // The Keychain lets go: the notice and its mark both go.
        backend.failingDeletes = []
        XCTAssertTrue(GuestAccessStore(defaults: defaults).takeLandedRevocations().isEmpty)
        XCTAssertNil(defaults.data(forKey: GuestAccessStore.consumedNoticesKey))
        guard case .empty = KeychainHelper.GuestStorage().readNotices() else {
            return XCTFail("The notice is still in the Keychain")
        }
    }

    /// Notices this build can't decode are left where they are, whatever marks of shown ones are owed.
    @MainActor
    func testNoticesThatCannotBeDecodedAreKept() throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let newer = Data("a newer build's".utf8)
        XCTAssertTrue(KeychainHelper.GuestStorage().saveNotices(newer))
        let mark = Data(#"[{"token":"shown"}]"#.utf8)
        defaults.set(mark, forKey: GuestAccessStore.consumedNoticesKey)
        XCTAssertTrue(GuestAccessStore(defaults: defaults).takeLandedRevocations().isEmpty)
        guard case .data(let kept) = KeychainHelper.GuestStorage().readNotices() else {
            return XCTFail("The notices were cleared")
        }
        XCTAssertEqual(kept, newer)
        XCTAssertNotNil(defaults.data(forKey: GuestAccessStore.consumedNoticesKey))
    }

    /// A removal that lands at launch adds its notice to one saved earlier and not shown yet.
    @MainActor
    func testANoticeLandingAtLaunchKeepsAnEarlierOne() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, _, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        session.stop()
        let earlier = GuestPendingRevocationNotice(ownerInbox: "earlier", deviceID: "dev_earlier", ownerName: "Ada",
                                                   bots: [], pushKid: nil)
        XCTAssertTrue(KeychainHelper.GuestStorage().saveNotices(try JSONEncoder().encode([earlier])))
        backend.failingDeletes = []
        // Saved, not only held in memory: the next launch still has both.
        _ = GuestAccessStore(defaults: defaults)
        XCTAssertEqual(GuestAccessStore(defaults: defaults).takeLandedRevocations().map(\.deviceID),
                       ["dev_earlier", session.access.deviceID])
    }

    /// A notice that landed is read and cleared in the Keychain its store started with, whichever is in use since.
    @MainActor
    func testALandedRevocationNoticeStaysOnItsOriginalKeychain() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, _, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        session.stop()
        let original = KeychainHelper.GuestStorage()
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        let other = KeychainHelper.GuestStorage()
        let kept = Data("another Keychain's".utf8)
        XCTAssertTrue(other.saveNotices(kept))
        backend.failingDeletes = []
        KeychainHelper.useBackendForTesting(backend)
        let relaunched = GuestAccessStore(defaults: defaults)
        guard case .data = original.readNotices() else { return XCTFail("The notice wasn't saved") }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        XCTAssertEqual(relaunched.takeLandedRevocations().count, 1)
        guard case .empty = original.readNotices() else { return XCTFail("The notice wasn't cleared where it was saved") }
        guard case .data(let untouched) = other.readNotices() else { return XCTFail("Another Keychain was cleared") }
        XCTAssertEqual(untouched, kept)
    }

    /// A temporary/read-only store (relay sweep, key cleanup) never applies or
    /// consumes the live store's queued removal and notice before GuestApp sees it.
    @MainActor
    func testATemporaryReadOnlyStoreDoesNotConsumeAQueuedNotice() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        session.stop()
        let queuedRemoval = try XCTUnwrap(defaults.data(forKey: GuestAccessStore.pendingRemovalsKey))
        let queuedNotice = try XCTUnwrap(defaults.data(forKey: GuestAccessStore.pendingNoticesKey))
        var wrote = false, cleared = false
        let record = try JSONEncoder().encode(store.all)
        let temporaryWithRecord = GuestAccessStore(
            read: { .data(record) }, write: { _ in wrote = true; return true },
            clear: { cleared = true; return false }, defaults: defaults, appliesPending: false)
        XCTAssertFalse(wrote)
        XCTAssertFalse(cleared)
        XCTAssertEqual(temporaryWithRecord.all.map(\.ownerInbox), [session.access.ownerInbox])
        XCTAssertTrue(temporaryWithRecord.takeLandedRevocations().isEmpty)
        XCTAssertEqual(defaults.data(forKey: GuestAccessStore.pendingRemovalsKey), queuedRemoval)
        XCTAssertEqual(defaults.data(forKey: GuestAccessStore.pendingNoticesKey), queuedNotice)
        // Even an empty read must leave the obligations for the live store.
        let temporaryEmpty = GuestAccessStore(
            read: { .empty }, write: { _ in wrote = true; return true },
            clear: { cleared = true; return false }, defaults: defaults, appliesPending: false)
        XCTAssertTrue(temporaryEmpty.all.isEmpty)
        XCTAssertFalse(wrote)
        XCTAssertFalse(cleared)
        XCTAssertEqual(defaults.data(forKey: GuestAccessStore.pendingRemovalsKey), queuedRemoval)
        XCTAssertEqual(defaults.data(forKey: GuestAccessStore.pendingNoticesKey), queuedNotice)
        backend.failingDeletes = []
        let relaunched = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(relaunched.all.isEmpty)
        let app = GuestApp(store: relaunched, mailbox: { _ in mailbox }, downloadsRoot: Self.tempRoot(), uploadsRoot: Self.tempRoot())
        app.refresh()
        XCTAssertEqual(app.revokedNotice?.title, "Eric stopped sharing Furina")
        XCTAssertTrue(relaunched.takeLandedRevocations().isEmpty)
    }

    /// A landed notice stays in the Keychain until GuestApp drains it, surviving
    /// a store re-creation before the drain, then clears after consumption.
    @MainActor
    func testALandedRevocationNoticeSurvivesUntilGuestAppConsumesIt() async throws {
        let suite = "GuestAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        let (session, mailbox, store, _) = try sessionFixture(removalRetryDelay: 0.02, defaults: defaults)
        session.start()
        backend.failingDeletes = [KeychainHelper.guestAccessKey]
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { session.revoked }
        try await Task.sleep(nanoseconds: 150_000_000)
        session.stop()
        backend.failingDeletes = []
        // The first live store heals and lands the notice but is abandoned before draining it.
        let healed = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(healed.all.isEmpty)
        XCTAssertEqual(healed.landedRevocations.count, 1)
        // The next launch still sees the landed notice.
        let relaunched = GuestAccessStore(defaults: defaults)
        let app = GuestApp(store: relaunched, mailbox: { _ in mailbox }, downloadsRoot: Self.tempRoot(), uploadsRoot: Self.tempRoot())
        app.refresh()
        XCTAssertEqual(app.revokedNotice?.title, "Eric stopped sharing Furina")
        XCTAssertTrue(relaunched.takeLandedRevocations().isEmpty)
        // Consumed once: a later store has no notice left.
        let after = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(after.takeLandedRevocations().isEmpty)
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
