import Foundation
import XCTest
@testable import Conduit

extension GuestAccessTests {
    private static var silentTurn: GuestOpenTurn {
        GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                      sentAt: Date(timeIntervalSince1970: 1_797_599_900), retryOf: nil)
    }

    @MainActor
    func testLeaveWithOpenTurnStopsWatchdogAndForgetsToken() async throws {
        let (session, mailbox, _, clock) = try sessionFixture(openTurns: [Self.silentTurn])
        session.start()
        defer { session.stop() }
        try await waitUntil { mailbox.kinds == ["guest.sync"] }
        clock.advance(60)
        mailbox.advanceOnSend = GuestSession.leaveWait + 1
        let left = await session.leave()
        XCTAssertTrue(left)
        XCTAssertNil(session.access.sendToken)
        session.checkOpenTurns()
        session.sync(turn: Self.silentTurn.turn, after: -1)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mailbox.kinds, ["guest.sync", "guest.leave"])
    }

    @MainActor
    func testRevokeStopsBeforeAckOrQueuedSync() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        session.start()
        defer { session.stop() }
        try await waitUntil { session.revoked }
        XCTAssertNil(session.access.sendToken)
        XCTAssertTrue(mailbox.acks.isEmpty)
        session.sync(turn: Self.silentTurn.turn, after: -1)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(mailbox.kinds.isEmpty)
    }

    @MainActor
    func testStoppedSessionBlocksDirectPostAndCancelsQueuedSyncAcrossRestart() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        session.stop()
        do {
            try await session.uploadChunk(upload: "u", name: "a", size: 1, sha256: "x", i: 0, of: 1, data: Data([1]))
            XCTFail("A stopped session posted a chunk")
        } catch is CancellationError {}
        session.start()
        defer { session.stop() }
        // No suspension between queuing and restarting: the old task sees a live session again.
        session.sync(turn: "old", after: -1)
        session.stop()
        session.start()
        session.sync(turn: "new", after: -1)
        try await waitUntil { !mailbox.kinds.isEmpty }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mailbox.kinds, ["guest.sync"])
        XCTAssertEqual(mailbox.sent.first?.opened.body["turn"]?.string, "new")
    }

    @MainActor
    func testOversizedSendReceiptKeepsTheOriginalTurn() async throws {
        let (session, mailbox, store, _) = try sessionFixture()
        mailbox.sendError = { _ in GuestMailboxError(code: "bad_answer", status: 201) }
        let sent = try await session.send(chat: "new", bot: "furina", text: "Hello")
        XCTAssertFalse(sent.accepted)
        XCTAssertEqual(store.all.first?.openTurns.map(\.turn), [sent.turn])
        XCTAssertEqual(mailbox.kinds.count, 1)
        let req = String(try XCTUnwrap(mailbox.sent.first).idempotencyKey.dropFirst(2))
        session.handle(try mailbox.sealedForGuest(kind: "guest.reply", body: .obj([
            "req": .string(req), "ok": .bool(true), "data": .obj(["chat": .string("c_owner")]),
        ]), link: "dev_owner", seq: 1))
        XCTAssertEqual(session.sentTurns[sent.turn]?.chat, "c_owner")
    }

    @MainActor
    func testOversizedSendReceiptStillTakesLateRefusal() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        mailbox.sendError = { _ in GuestMailboxError(code: "bad_answer", status: 201) }
        let sent = try await session.send(chat: "c_1", bot: "furina", text: "Hello")
        let req = String(try XCTUnwrap(mailbox.sent.first).idempotencyKey.dropFirst(2))
        session.handle(try mailbox.sealedForGuest(kind: "guest.reply", body: .obj([
            "req": .string(req), "ok": .bool(false), "code": .string("not_yours"),
        ]), link: "dev_owner", seq: 1))
        XCTAssertTrue(session.refusedTurns.contains(sent.turn))
        XCTAssertTrue(session.access.openTurns.isEmpty)
    }

    private static func historyPage(_ ids: [Int], more: Bool, text: String = "row") -> GuestJSON {
        let rows: [GuestJSON] = ids.map { id in
            .obj(["id": .int(id), "role": .string("user"), "text": .string(text)])
        }
        return .obj(["messages": .array(rows), "more": .bool(more)])
    }

    @MainActor
    func testEarlierAndRefreshShareOneFlightAndKeepExpandedHistory() async throws {
        let (session, mailbox, _, clock) = try sessionFixture(requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                   isShared: true, now: { clock.now })
        mailbox.respond = { Self.ok($0, Self.historyPage([3, 4], more: true)) }
        await model.load()
        mailbox.respond = { _ in [] }
        clock.advance(GuestChatModel.sharedRefreshEvery + 1)
        let earlier = Task { await model.loadEarlier() }
        try await waitUntil { mailbox.kinds.count == 2 }
        XCTAssertTrue(model.loadingPage)
        await model.tick()
        await model.loadEarlier()
        XCTAssertEqual(mailbox.kinds.count, 2)
        let request = try XCTUnwrap(mailbox.sent.last?.opened)
        XCTAssertEqual(request.body["before"]?.int, 3)
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": request.body["req"] ?? .null, "ok": .bool(true),
            "data": Self.historyPage([1, 1, 2, 3], more: false),
        ]), link: request.link)
        await earlier.value
        XCTAssertFalse(model.loadingPage)
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3, 4])
        XCTAssertTrue(model.earlier.isEmpty)

        // The skipped tick didn't move the refresh deadline. The newer copy of row 4 wins.
        mailbox.respond = { Self.ok($0, Self.historyPage([4, 5, 5], more: true, text: "fresh")) }
        await model.tick()
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3, 4, 5])
        XCTAssertEqual(model.messages.first(where: { $0.id == 4 })?.text, "fresh")
        XCTAssertTrue(model.earlier.isEmpty)
        await model.loadEarlier()
        XCTAssertEqual(mailbox.kinds.count, 3)

        mailbox.respond = { Self.ok($0, Self.historyPage([7, 6, 7], more: true)) }
        await model.load()
        XCTAssertTrue(model.earlier.isEmpty)
        // With no overlap a splice would silently skip history; restore the owner's cursor.
        mailbox.respond = { Self.ok($0, Self.historyPage([10, 11], more: true)) }
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3, 4, 5, 6, 7, 10, 11])
        XCTAssertEqual(model.earlier, [10])
        mailbox.respond = { Self.ok($0, Self.historyPage([5, 6, 7, 8, 9], more: true)) }
        await model.loadEarlier(before: 10)
        XCTAssertEqual(model.messages.map(\.id), Array(1...11))
        XCTAssertTrue(model.earlier.isEmpty)
    }

    @MainActor
    func testEarlierPageRefusalClosesChatAndRetainedTextDoesNotHideNewTurn() async throws {
        let (model, session, mailbox, _) = try chatFixture(respond: { Self.ok($0, Self.historyPage([4], more: true)) })
        defer { session.stop() }
        await model.load()
        mailbox.respond = { Self.ok($0, Self.historyPage([2, 3], more: true, text: "Yes")) }
        await model.loadEarlier(before: 4)
        mailbox.respond = Self.acceptOnly
        _ = try await session.send(chat: "c_1", bot: "furina", text: "Yes")
        XCTAssertEqual(model.turns.last?.wordsOnPage, false)
        mailbox.respond = { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("not_yours")]))]
        }
        await model.loadEarlier(before: 2)
        XCTAssertTrue(model.closed)
        XCTAssertEqual(model.messages.map(\.id), [2, 3, 4])
        XCTAssertEqual(model.earlier, [2])
    }

    @MainActor
    func testRefreshBlocksEarlierAndSecondRefreshUntilCancelled() async throws {
        let (model, session, mailbox, _) = try chatFixture(respond: { Self.ok($0, Self.historyPage([3], more: true)) })
        defer { session.stop() }
        await model.load()
        mailbox.respond = { _ in [] }
        let refresh = Task { await model.load() }
        try await waitUntil { mailbox.kinds.count == 2 }
        XCTAssertTrue(model.loadingPage)
        await model.loadEarlier()
        await model.load()
        refresh.cancel()
        await refresh.value
        XCTAssertFalse(model.loadingPage)
        XCTAssertEqual(mailbox.kinds.count, 2)
        mailbox.respond = { Self.ok($0, Self.historyPage([2], more: false)) }
        await model.loadEarlier()
        XCTAssertEqual(model.messages.map(\.id), [2, 3])
    }
}
