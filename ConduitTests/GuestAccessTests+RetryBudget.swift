import XCTest
@testable import Conduit

extension GuestAccessTests {
    private static func pendingAccess(owner: String = "owner", req: String = "j_first", spent: Int? = nil) throws -> GuestAccess {
        var access = try Self.access(owner: owner, joined: false)
        let invite = try Self.invite()
        access.pendingJoin = .init(req: req, envelopeID: "j.\(req)", invite: invite.invite, secret: invite.secret,
                                   inviteToken: invite.token, deviceName: "iPhone", exp: invite.exp, backgroundAttempts: spent)
        return access
    }

    private static func refusingMailbox() throws -> GuestFakeOwnerMailbox {
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: GuestTestClock())
        mailbox.sendError = { _ in GuestMailboxError(code: "refused", status: 400) }
        return mailbox
    }

    @MainActor
    func testExhaustedJoinDoesNotRestartOnUnrelatedPublishOrRelaunch() async throws {
        let pending = try Self.pendingAccess()
        XCTAssertTrue(GuestAccessStore().save(pending))
        // Decode a legacy record (no counter) and fail every send.
        let store = GuestAccessStore()
        let mailbox = try Self.refusingMailbox()
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, finishRetryDelay: 0)
        app.refresh()
        try await waitUntil { mailbox.kinds.count >= 5 && app.joinStopped(pending) }
        XCTAssertEqual(store.all.first?.pendingJoin?.backgroundAttempts, 5)
        XCTAssertTrue(GuestRootView.joinFailure(pending).contains(pending.ownerName))

        XCTAssertTrue(store.save(try Self.pendingAccess(owner: "stranger", spent: 5)))
        app.refresh()
        let restored = GuestApp(store: GuestAccessStore(), mailbox: { _ in mailbox }, finishRetryDelay: 0)
        restored.refresh()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mailbox.kinds.count, 5)
        XCTAssertEqual(restored.store.all.count, 2)
        XCTAssertTrue(restored.joinStopped(try XCTUnwrap(restored.store.all.first)))
    }

    @MainActor
    func testRelaunchUsesOnlyRemainingTriesAndReplacementHasFreshBudget() async throws {
        let pending = try Self.pendingAccess(spent: 3)
        XCTAssertTrue(GuestAccessStore().save(pending))
        let store = GuestAccessStore()
        let mailbox = try Self.refusingMailbox()
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, finishRetryDelay: 0)
        app.refresh()
        try await waitUntil { mailbox.kinds.count >= 2 && app.joinStopped(pending) }
        XCTAssertEqual(mailbox.kinds.count, 2)
        // A late cursor save for the same request can't refund its last two tries.
        var stale = pending
        stale.cursor = 42
        XCTAssertTrue(store.save(stale))
        XCTAssertEqual(store.all.first?.pendingJoin?.backgroundAttempts, 5)
        XCTAssertEqual(store.all.first?.cursor, 42)

        let newer = try Self.pendingAccess(req: "j_second")
        XCTAssertTrue(store.save(newer))
        try await waitUntil { mailbox.kinds.count >= 7 && app.joinStopped(newer) }
        XCTAssertEqual(mailbox.kinds.count, 7)
        XCTAssertEqual(store.all.first?.pendingJoin?.backgroundAttempts, 5)
    }

    @MainActor
    func testFinalAttemptIsReservedBeforeSendButNotShownAsFailedWhileRunning() async throws {
        let pending = try Self.pendingAccess(spent: 4)
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(pending))
        let mailbox = try Self.refusingMailbox()
        let app = GuestApp(store: store, mailbox: { _ in
            XCTAssertEqual(GuestAccessStore().all.first?.pendingJoin?.backgroundAttempts, 5)
            return mailbox
        }, finishRetryDelay: 0)
        app.refresh()
        XCTAssertFalse(app.joinStopped(pending))
        try await waitUntil { app.joinStopped(pending) }
        XCTAssertEqual(mailbox.kinds.count, 1)
    }

    @MainActor
    func testForegroundCardUsesTheBackgroundWelcome() async throws {
        let pending = try Self.pendingAccess()
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(pending))
        let clock = GuestTestClock(Date().timeIntervalSince1970)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: pending.keys)
        mailbox.sendDelay = 0.2
        mailbox.respond = Self.welcome
        let app = GuestApp(store: store, mailbox: { _ in mailbox })
        defer { app.sessions.values.forEach { $0.stop() } }
        app.refresh()
        try await waitUntil { store.all.first?.pendingJoin?.backgroundAttempts == 1 }
        app.beginJoin(ownerInbox: pending.ownerInbox)
        let joined = try await GuestJoin.join(Self.invite(exp: Int(clock.now.timeIntervalSince1970) + 3600),
                                             deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        app.endJoin(ownerInbox: pending.ownerInbox)
        app.refresh()
        XCTAssertTrue(joined.isJoined)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.join" }.count, 1)
    }

    @MainActor
    func testFailedRetryReservationDoesNotContactMailbox() async throws {
        let pending = try Self.pendingAccess()
        XCTAssertTrue(GuestAccessStore().save(pending))
        let store = GuestAccessStore(write: { _ in false })
        let mailbox = try Self.refusingMailbox()
        let app = GuestApp(store: store, mailbox: { _ in
            XCTFail("A background finish needs a durable reservation")
            return mailbox
        }, finishRetryDelay: 0)
        app.refresh()
        try await waitUntil { app.joinStopped(pending) }
        XCTAssertNil(store.all.first?.pendingJoin?.backgroundAttempts)
    }
}
