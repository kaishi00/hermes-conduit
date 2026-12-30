//
//  GuestAccessTests+Views.swift
//  ConduitTests
//
//  The guest app's models: where the root goes, Join, a chat's replies, and Leave.
//

import Foundation
import XCTest
@testable import Conduit

extension GuestAccessTests {
    // MARK: - Root

    func testRootShowsGuestAppWithAccessAndNoDashboard() {
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: false, hasGuestAccess: true, wantsOwnLogin: false), .guestApp)
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: false, hasGuestAccess: false, wantsOwnLogin: false), .login)
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: false, hasGuestAccess: true, wantsOwnLogin: true), .login)
    }

    func testRootPrefersTheFullAppWithADashboard() {
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: true, hasGuestAccess: true, wantsOwnLogin: false), .fullApp)
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: true, hasGuestAccess: false, wantsOwnLogin: false), .fullApp)
    }

    // MARK: - Join

    @MainActor
    func guestApp(_ mailbox: GuestFakeOwnerMailbox) -> GuestApp {
        GuestApp(store: GuestAccessStore(), mailbox: { _ in mailbox })
    }

    @MainActor
    func testJoinModelShowsOneOrManyBotsCopy() throws {
        let one = try Self.invite()
        XCTAssertEqual(GuestJoinModel.sharingTitle(one), "Eric is sharing Furina with you")
        let owner = try Self.keys("owner")
        let json = GuestJSON.obj([
            "v": .int(1), "owner": .string("Eric"), "mailbox": .string("https://rooms.milim.dev"),
            "inbox": .string(owner.inbox), "sign": .string(owner.signPublic.base64URLEncoded()),
            "seal": .string(owner.sealPublic.base64URLEncoded()), "invite": .string("inv_0123456789abcdef"),
            "token": .string("invite-token-0123456789abcdef0123456789"), "secret": .string("secret-0123456789abcdef"),
            "exp": .int(1_797_686_400),
            "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")]), .obj(["id": .string("zhongli"), "name": .string("Zhongli")])]),
        ])
        let two = try XCTUnwrap(GuestInvite.parse(GuestInvite.prefix + json.encoded().base64URLEncoded()))
        XCTAssertEqual(GuestJoinModel.sharingTitle(two), "Eric is sharing 2 bots with you")
        XCTAssertEqual(GuestJoinModel.trustNote, "Only join if you trust who runs Hermes.")
        XCTAssertEqual(GuestJoinModel.privacyNote,
                       "Guest Access is for family members who trust each other. Private keeps your chats out of the host's chat list in Conduit. The host administrator can still read messages and files their machine processes. If the host uses a hosted AI model, its provider may also process what you send.")
    }

    @MainActor
    func testJoinErrorsMapToCopy() {
        XCTAssertEqual(GuestJoinModel.message(.expired, owner: "Eric"), "This invite has expired. Ask Eric for a new one.")
        XCTAssertEqual(GuestJoinModel.message(.used, owner: "Eric"), "This invite was already used. Ask Eric for a new one.")
        XCTAssertEqual(GuestJoinModel.message(.unknown, owner: "Eric"), "This invite isn't valid anymore. Ask Eric for a new one.")
        XCTAssertEqual(GuestJoinModel.message(.alreadyJoined, owner: "Eric"),
                       "This device already joined. Open Settings to see who's sharing with you.")
        XCTAssertEqual(GuestJoinModel.message(.staleBot, owner: "Eric"),
                       "Ask Eric to remove or replace the missing bot, or send you a fresh invite.")
        XCTAssertEqual(GuestJoinError(code: "stale_bot"), .staleBot)
        for error in [GuestJoinError.unavailable, .unreachable, .timedOut] {
            XCTAssertEqual(GuestJoinModel.message(error, owner: "Eric"),
                           "Couldn't reach Eric's Hermes. Check your connection and try again.")
        }
        XCTAssertEqual(GuestJoinModel.message(.storeUnreadable, owner: "Eric"),
                       "This device's saved guest sign-in can't be read. Reset guest access to join again.")
        XCTAssertEqual(GuestJoinModel.resetTitle, "Reset guest access?")
        XCTAssertEqual(GuestJoinModel.resetMessage,
                       "This removes the saved guest sign-in on this device. You'll need a new invite to join again.")
        XCTAssertEqual(GuestJoinModel.resetFailed, "Couldn't reset guest access. Try again.")
    }

    @MainActor
    func testScannerAcceptsOnlyGuestInvitesForThatPurpose() throws {
        let clock = GuestTestClock()
        let app = guestApp(GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock))
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        XCTAssertFalse(model.read("conduit://link#abc"))
        XCTAssertFalse(model.read("https://example.com"))
        XCTAssertEqual(model.phase, .scanning)
        let invite = try Self.invite()
        let url = try Self.inviteURL()
        XCTAssertTrue(model.read("Join me: " + url))
        XCTAssertEqual(model.phase, .card(invite))
        XCTAssertNil(model.error)
    }

    /// The invite box: text that holds no invite says so (not the clipboard line), and an invite then
    /// opens its card and clears that line.
    @MainActor
    func testTypedTextWithNoInviteSaysSoThenAnInviteOpensItsCard() throws {
        let clock = GuestTestClock()
        let app = guestApp(GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock))
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        XCTAssertFalse(model.read("hermesconduit.app/join"))
        model.typedRefused()
        XCTAssertEqual(model.error, AppLocalization.string("That isn't a guest invite link.", table: .rooms))
        XCTAssertEqual(model.phase, .scanning)
        model.typedEdited()
        XCTAssertNil(model.error, "editing the box takes back its refusal")
        model.pasteRefused()
        model.typedEdited()
        XCTAssertNotNil(model.error, "editing the box leaves the clipboard's line")
        XCTAssertTrue(model.read(try Self.inviteURL()))
        XCTAssertEqual(model.phase, .card(try Self.invite()))
        XCTAssertNil(model.error)
    }

    @MainActor
    func testJoinModelJoinsAndStartsTheSession() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.welcome
        let app = guestApp(mailbox)
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        XCTAssertTrue(model.read(try Self.inviteURL()))
        await model.join()
        guard case .joined(let access) = model.phase else { return XCTFail("\(model.phase)") }
        XCTAssertNotNil(app.session(ownerInbox: access.ownerInbox))
        XCTAssertTrue(app.hasAccess)
        app.session(ownerInbox: access.ownerInbox)?.stop()
    }

    @MainActor
    func testAJoinRefusalShowsItsCopyOnTheCard() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("invite_used")]))]
        }
        let model = GuestJoinModel(app: guestApp(mailbox), deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertEqual(model.phase, .card(try Self.invite()))
        XCTAssertEqual(model.error, "This invite was already used. Ask Eric for a new one.")
    }

    static func inviteURL() throws -> String {
        let owner = try keys("owner")
        let json = GuestJSON.obj([
            "v": .int(1), "owner": .string("Eric"), "mailbox": .string("https://rooms.milim.dev"),
            "inbox": .string(owner.inbox), "sign": .string(owner.signPublic.base64URLEncoded()),
            "seal": .string(owner.sealPublic.base64URLEncoded()), "invite": .string("inv_0123456789abcdef"),
            "token": .string("invite-token-0123456789abcdef0123456789"), "secret": .string("secret-0123456789abcdef"),
            "exp": .int(1_797_600_000 + 86_400), "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
        ])
        return GuestInvite.prefix + json.encoded().base64URLEncoded()
    }

    // MARK: - Chat

    @MainActor
    func chatFixture(respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = GuestAccessTests.acceptOnly, isShared: Bool = false)
        throws -> (GuestChatModel, GuestSession, GuestFakeOwnerMailbox, GuestTestClock) {
        let (session, mailbox, _, clock) = try sessionFixture(respond: respond)
        session.start()
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", isShared: isShared,
                                   now: { clock.now })
        return (model, session, mailbox, clock)
    }

    static func acceptOnly(_ opened: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
        return ok(opened, .obj(["turn": turn, "chat": opened.body["chat"] ?? .null]))
    }

    @MainActor
    func testTakingAMomentAfter4s() async throws {
        let (model, session, _, clock) = try chatFixture()
        defer { session.stop() }
        await model.send("Hi")
        let turn = try XCTUnwrap(model.turns.first?.id)
        XCTAssertEqual(model.reply(turn), .arriving(text: ""))
        clock.advance(GuestChatModel.momentAfter)
        XCTAssertEqual(model.reply(turn), .takingAMoment)
        XCTAssertEqual(GuestChatModel.takingAMoment(bot: "Furina"), "Furina is taking a moment…")
        XCTAssertEqual(model.runningTurn, turn)
    }

    @MainActor
    func testCheckingThenCheckAgain() async throws {
        let (model, session, mailbox, clock) = try chatFixture()
        defer { session.stop() }
        await model.send("Hi")
        let turn = try XCTUnwrap(model.turns.first?.id)
        for _ in 0..<3 {
            clock.advance(GuestSession.syncEvery + GuestTranscript.silence)
            session.checkOpenTurns()
        }
        XCTAssertEqual(model.reply(turn), .checking(text: "", canCheckAgain: true))
        // Each sync posts from a task of its own: count once all three have gone.
        try await waitUntil { mailbox.kinds.filter { $0 == "guest.sync" }.count == 3 }
        let syncs = 3
        model.checkAgain(turn)
        try await waitUntil { mailbox.kinds.filter { $0 == "guest.sync" }.count == syncs + 1 }
    }

    @MainActor
    func testRetryAsksFirstWhenToolsRanAndSendsRetryOf() async throws {
        let (model, session, mailbox, _) = try chatFixture()
        defer { session.stop() }
        await model.send("Book a table")
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string(turn), "n": .int(0), "code": .string("lost"),
            "tools": .array([.obj(["name": .string("web_search"), "state": .string("done")]),
                             .obj(["name": .string("send_email"), "state": .string("unknown")])]),
        ]), link: "dev_owner", seq: 90))
        XCTAssertEqual(model.reply(turn), .didntFinish(text: "", tools: [
            "Furina web_search.", "Furina started send_email. We don't know if it went through.",
        ]))
        await model.retry(turn)
        XCTAssertEqual(model.retryAsk?.turn, turn)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 1)
        await model.confirmRetry()
        XCTAssertNil(model.retryAsk)
        let retry = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body)
        XCTAssertEqual(retry["retry_of"]?.string, turn)
        XCTAssertEqual(retry["text"]?.string, "Book a table")
        XCTAssertNotEqual(retry["turn"]?.string, turn)
        XCTAssertTrue(model.turns.first?.retried ?? false)
    }

    @MainActor
    func testARetryWithNoToolsSendsAtOnce() async throws {
        let (model, session, mailbox, _) = try chatFixture()
        defer { session.stop() }
        await model.send("Hi")
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string(turn), "n": .int(0), "code": .string("lost"),
        ]), link: "dev_owner", seq: 90))
        XCTAssertEqual(model.reply(turn), .didntFinish(text: "", tools: []))
        await model.retry(turn)
        XCTAssertNil(model.retryAsk)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 2)
    }

    @MainActor
    func testAlwaysAllowOnlyWhenOffered() {
        let offered = GuestTranscript.Prompt(id: "p", kind: "approval", text: "Run it?", choices: ["once", "always", "deny"], answered: nil)
        let not = GuestTranscript.Prompt(id: "p", kind: "approval", text: "Run it?", choices: ["once", "deny"], answered: nil)
        XCTAssertTrue(GuestChatModel.offersAlways(offered))
        XCTAssertFalse(GuestChatModel.offersAlways(not))
    }

    @MainActor
    func testRefusalCopy() async throws {
        XCTAssertEqual(GuestChatModel.refusal("cap_reached", bot: "Furina"), "You've reached today's limit for Furina. Try again tomorrow.")
        XCTAssertEqual(GuestChatModel.refusal("busy", bot: "Furina"), "Furina is still answering. Wait for that reply, then send again.")
        XCTAssertEqual(GuestChatModel.refusal("slash_refused", bot: "Furina"), "Commands aren't available to guests.")
        XCTAssertEqual(GuestChatModel.refusal("already_retried", bot: "Furina"), "This reply was already retried.")
        XCTAssertEqual(GuestChatModel.refusal("not_yours", bot: "Furina"), "This chat isn't yours anymore.")
        XCTAssertEqual(GuestChatModel.refusal("revoked", bot: "Furina"), "You no longer have access to this chat.")
        XCTAssertNil(GuestChatModel.refusal("unavailable", bot: "Furina"))
        // The owner's Hermes answered: a bot without its API server isn't a connection problem.
        for code in ["api_server_off", "api_key_refused"] {
            XCTAssertEqual(GuestChatModel.refusal(code, bot: "Furina"),
                           "Furina isn't set up for sharing yet. Ask whoever shared it to open Settings > Multiplayer, pick Furina and tap Set up.")
        }
        // A stale bot asks for removal/replacement or a fresh invite, never setup or a login reset.
        XCTAssertEqual(GuestChatModel.refusal("stale_bot", bot: "Furina"),
                       "This bot is no longer available. Ask the owner to remove or replace it, or send you a fresh invite.")
        let (staleModel, staleSession, _, _) = try chatFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("stale_bot")]))]
        })
        defer { staleSession.stop() }
        await staleModel.send("Hi")
        XCTAssertEqual(staleModel.notice,
                       "This bot is no longer available. Ask the owner to remove or replace it, or send you a fresh invite.")
        XCTAssertTrue(staleModel.turns.isEmpty)
        let (model, session, _, _) = try chatFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
        })
        defer { session.stop() }
        await model.send("Hi")
        XCTAssertEqual(model.notice, "Furina is still answering. Wait for that reply, then send again.")
        XCTAssertTrue(model.turns.isEmpty)
        await model.send("/reset")
        XCTAssertEqual(model.notice, "Commands aren't available to guests.")
    }

    @MainActor
    func testNotYoursClosesTheChat() async throws {
        let (model, session, _, _) = try chatFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("not_yours")]))]
        })
        defer { session.stop() }
        await model.load()
        XCTAssertTrue(model.closed)
    }

    @MainActor
    func testSharedChatRefreshesEvery30s() throws {
        let (shared, session, _, clock) = try chatFixture(isShared: true)
        defer { session.stop() }
        XCTAssertTrue(shared.shouldRefresh(at: clock.now))
        let mine = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", isShared: false,
                                  now: { clock.now })
        XCTAssertFalse(mine.shouldRefresh(at: clock.now))
        let new = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil, isShared: true,
                                 now: { clock.now })
        XCTAssertFalse(new.shouldRefresh(at: clock.now))
    }

    @MainActor
    func testSharedChatWaitsBetweenRefreshes() async throws {
        let (model, session, mailbox, clock) = try chatFixture(respond: { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([]), "more": .bool(false)])) : []
        }, isShared: true)
        defer { session.stop() }
        await model.load()
        let loadedAt = clock.now
        XCTAssertFalse(model.shouldRefresh(at: loadedAt.addingTimeInterval(29)))
        XCTAssertTrue(model.shouldRefresh(at: loadedAt.addingTimeInterval(30)))
        XCTAssertEqual(mailbox.kinds, ["guest.page"])
    }

    func testStartedByLabels() {
        let date = Date(timeIntervalSince1970: 1_797_600_000)
        let owner = GuestChatRow(id: "a", title: "Dinner", updatedAt: date, startedBy: .owner, mine: false)
        let mine = GuestChatRow(id: "b", title: "Trip", updatedAt: date, startedBy: .guest(id: "g_mei", name: "Mei"), mine: true)
        let other = GuestChatRow(id: "c", title: "Gift", updatedAt: date, startedBy: .guest(id: "g_ana", name: "Ana"), mine: false)
        XCTAssertEqual(GuestChatRowView.startedBy(owner, owner: "Eric"), "Eric started this")
        XCTAssertEqual(GuestChatRowView.startedBy(mine, owner: "Eric"), "You started this")
        XCTAssertEqual(GuestChatRowView.startedBy(other, owner: "Eric"), "Ana started this")
    }

    @MainActor
    func testGuestSettingsShowsWhenNoBotsAreShared() throws {
        var access = try Self.access()
        XCTAssertEqual(GuestSettingsView.botsLine(access), "Furina")
        access.bots = []
        XCTAssertEqual(GuestSettingsView.botsLine(access), "No bots shared")
    }

    @MainActor
    func testAuthorNames() throws {
        let (model, session, _, _) = try chatFixture()
        defer { session.stop() }
        let at = Date(timeIntervalSince1970: 1_797_600_000)
        func message(_ author: GuestMessage.Author?) -> GuestMessage {
            GuestMessage(id: 1, role: "user", text: "Hi", at: at, author: author, truncated: false)
        }
        XCTAssertEqual(model.authorName(message(.owner)), "Eric")
        XCTAssertEqual(model.authorName(message(.guest(id: "g_mei", name: "Mei"))), "You")
        XCTAssertEqual(model.authorName(message(.guest(id: "g_ana", name: "Ana"))), "Ana")
        XCTAssertEqual(model.authorName(message(.guest(id: nil, name: "Ana"))), "Ana")
        XCTAssertNil(model.authorName(message(nil)))
    }

    // MARK: - Final review fixes

    /// A reply still running when the chat closed (or the app quit) shows again when it's opened:
    /// the message, the reply, Stop.
    @MainActor
    func testAReopenedChatShowsTheTurnStillRunning() throws {
        let clock = GuestTestClock()
        let open = GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Still there?", lastContiguous: -1,
                                 sentAt: clock.now, retryOf: nil)
        let (session, _, _, _) = try sessionFixture(openTurns: [open])
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        XCTAssertEqual(model.turns.map(\.text), ["Still there?"])
        XCTAssertEqual(model.runningTurn, "t_open")
        let other = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_2", now: { clock.now })
        XCTAssertTrue(other.turns.isEmpty)
    }

    /// A finished turn sent before the page's newest message is left to the page, so a long chat opened
    /// later doesn't draw an old exchange below the newest messages.
    @MainActor
    func testAFinishedTurnOlderThanThePageIsLeftToThePage() async throws {
        let clock = GuestTestClock()
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Long ago", lastContiguous: -1,
                                sentAt: clock.now.addingTimeInterval(-3600), retryOf: nil)
        let newest = Int(clock.now.timeIntervalSince1970)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(9), "role": .string("assistant"), "text": .string("Latest"), "at": .int(newest)])]), "more": .bool(true)])) : []
        }, openTurns: [old])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        XCTAssertEqual(model.turns.map(\.text), ["Long ago"])
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
    }

    /// A failed turn stays drawn, with its notice and Retry, even when the page holds its words and newer messages.
    @MainActor
    func testAFailedTurnStaysWhenThePageMovesOn() async throws {
        let clock = GuestTestClock()
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Long ago", lastContiguous: -1,
                                sentAt: clock.now.addingTimeInterval(-3600), retryOf: nil)
        let newest = Int(clock.now.timeIntervalSince1970)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(8), "role": .string("user"), "text": .string("Long ago"), "at": .int(newest - 3600)]),
                .obj(["id": .int(9), "role": .string("assistant"), "text": .string("Latest"), "at": .int(newest)]),
            ]), "more": .bool(true)])) : []
        }, openTurns: [old])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.text), ["Long ago"])
        // The page already shows the message: only the reply is drawn, so it doesn't show twice.
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        let words = try XCTUnwrap(model.turns.first)
        XCTAssertFalse(model.drawsWords(words, with: model.messages), "the saved message is on screen")
        XCTAssertTrue(model.drawsWords(words, with: []), "it isn't")
    }

    /// A saved finished reply stays visible before the page loads and after an
    /// empty page, while an undated/absent page clock isn't taken as "older".
    @MainActor
    func testAFinishedTurnSavedBeforeThePageStaysUntilThePageConfirmsIt() async throws {
        let clock = GuestTestClock()
        let open = GuestOpenTurn(turn: "t_saved", chat: "c_1", bot: "furina", text: "Saved question", lastContiguous: -1,
                                 sentAt: clock.now, retryOf: nil)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([]), "more": .bool(false)])) : []
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_saved"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Saved reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        XCTAssertEqual(model.turns.map(\.text), ["Saved question"])
        XCTAssertEqual(model.reply("t_saved"), .done(text: "Saved reply", files: [], cards: nil))
        await model.load()
        XCTAssertEqual(model.turns.map(\.text), ["Saved question"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
    }

    /// A failed turn's established page row keeps matching after it scrolls into expanded history.
    @MainActor
    func testAFailedTurnKeepsItsRowWhenItScrollsIntoExpandedHistory() async throws {
        let clock = GuestTestClock()
        let sentAt = clock.now
        let open = GuestOpenTurn(turn: "t_failed", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                 sentAt: sentAt, retryOf: nil)
        var page = 0
        let newest = Int(sentAt.timeIntervalSince1970)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            if page == 1 {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(3), "role": .string("user"), "text": .string("Yes"), "at": .int(newest)]),
                    .obj(["id": .int(4), "role": .string("assistant"), "text": .string("Next"), "at": .int(newest + 10)]),
                ]), "more": .bool(true)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(4), "role": .string("assistant"), "text": .string("Next"), "at": .int(newest + 10)]),
                .obj(["id": .int(5), "role": .string("assistant"), "text": .string("Newest"), "at": .int(newest + 20)]),
            ]), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_failed"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [3, 4, 5])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
    }

    /// Another guest's or the owner's row with the same words doesn't hide this guest's turn.
    @MainActor
    func testOnlyThisGuestsRowsCanHideItsTurn() async throws {
        let clock = GuestTestClock()
        let sentAt = clock.now
        let newest = Int(sentAt.timeIntervalSince1970)
        let open = GuestOpenTurn(turn: "t_mine", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                 sentAt: sentAt, retryOf: nil)
        var page = 0
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(newest), "author": .string("owner")]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(newest),
                      "author": .obj(["id": .string("g_ana"), "name": .string("Ana")])]),
            ]
            if page > 1 {
                rows.append(.obj(["id": .int(3), "role": .string("user"), "text": .string("Yes"), "at": .int(newest),
                                  "author": .obj(["id": .string("g_mei"), "name": .string("Mei")])]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
    }

    /// A turn sent after the page read isn't hidden by an older page row with its words.
    @MainActor
    func testANewTurnIsNotHiddenByOlderPageText() async throws {
        let clock = GuestTestClock()
        let pageAt = Int(clock.now.timeIntervalSince1970)
        var loaded = false
        let (model, session, mailbox, _) = try chatFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            guard opened.kind == "guest.page" else { return [] }
            if !loaded {
                loaded = true
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(pageAt)]),
                    .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Old reply"), "at": .int(pageAt)]),
                ]), "more": .bool(true)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(pageAt)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Old reply"), "at": .int(pageAt)]),
                .obj(["id": .int(3), "role": .string("user"), "text": .string("Yes"), "at": .int(pageAt + 10)]),
            ]), "more": .bool(true)]))
        })
        defer { session.stop() }
        await model.load()
        clock.advance(10)
        await model.send("Yes")
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
    }

    /// A reply that stays quiet turns into "taking a moment" on the next tick, without any message.
    @MainActor
    func testATickRedrawsAQuietReply() async throws {
        let clock = GuestTestClock()
        let open = GuestOpenTurn(turn: "t_quiet", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: clock.now, retryOf: nil)
        let (session, _, _, _) = try sessionFixture(openTurns: [open])
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        var redraws = 0
        let watching = model.objectWillChange.sink { redraws += 1 }
        defer { watching.cancel() }
        await model.tick()
        XCTAssertGreaterThan(redraws, 0)
    }

    /// A page row 3 s behind the guest's clock still matches a stuck turn; beyond the grace it doesn't.
    @MainActor
    func testAStuckTurnMatchesAPageRowWithinTheClockGrace() async throws {
        let sentAt = 1_797_600_000
        let sent = Date(timeIntervalSince1970: TimeInterval(sentAt))
        let open = GuestOpenTurn(turn: "t_stuck", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(sentAt - 3)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Reply"), "at": .int(sentAt + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_stuck"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])

        let late = GuestOpenTurn(turn: "t_late", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        let (lateSession, lateMailbox, _, lateClock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(sentAt - 6)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Reply"), "at": .int(sentAt + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [late])
        lateSession.start()
        defer { lateSession.stop() }
        lateSession.handle(try lateMailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_late"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let lateModel = GuestChatModel(session: lateSession, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                       now: { lateClock.now })
        await lateModel.load()
        XCTAssertEqual(lateModel.turns.map(\.wordsOnPage), [false])
    }

    /// Rows kept from earlier pages come from the owner's clock too: the grace reaches a retained copy.
    @MainActor
    func testAStuckTurnMatchesARetainedRowWithinTheClockGrace() async throws {
        let sentAt = 1_797_600_000
        let sent = Date(timeIntervalSince1970: TimeInterval(sentAt))
        let open = GuestOpenTurn(turn: "t_stuck", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            if opened.body["before"] != nil {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(sentAt - 3)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(sentAt + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_stuck"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        await model.loadEarlier()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])

        // The owner's clock runs behind the send and the newest page itself is earlier than it:
        // the turn's dated row is still in expanded history.
        let behind = GuestOpenTurn(turn: "t_behind", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                   sentAt: sent, retryOf: nil)
        var behindPage = 0
        let (behindSession, behindMailbox, _, behindClock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            behindPage += 1
            if behindPage == 1 {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(sentAt - 2)]),
                ]), "more": .bool(true)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(sentAt - 3)]),
            ]), "more": .bool(false)]))
        }, openTurns: [behind])
        behindSession.start()
        defer { behindSession.stop() }
        behindSession.handle(try behindMailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_behind"), "n": .int(0), "code": .string("turn_failed"),
        ]), link: "dev_owner", seq: 90))
        let behindModel = GuestChatModel(session: behindSession, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                         now: { behindClock.now })
        await behindModel.load()
        await behindModel.loadEarlier()
        XCTAssertEqual(behindModel.messages.map(\.id), [1, 2])
        XCTAssertEqual(behindModel.turns.map(\.wordsOnPage), [true])
    }

    /// A finished turn in the page's newest second is left to the page when its row is only in expanded history.
    @MainActor
    func testAFinishedTurnInTheNewestSecondFindsItsRetainedCopy() async throws {
        let newest = 1_797_600_000
        let sent = Date(timeIntervalSince1970: TimeInterval(newest))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        var page = 0
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            if page == 1 {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(newest)]),
                ]), "more": .bool(true)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(newest)]),
            ]), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        await model.loadEarlier()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.id), ["t_done"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Done")
    }

    /// A finished turn in the page's newest second stays drawn when the page hasn't got its copy yet.
    @MainActor
    func testAFinishedTurnInTheNewestSecondStaysDrawnWithoutACopy() async throws {
        let newest = 1_797_600_000
        let sent = Date(timeIntervalSince1970: TimeInterval(newest))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(newest)]),
            ]), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_done"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
    }

    /// A finished old turn consumes only its own earlier copy; a later same-text send stays drawn.
    @MainActor
    func testAFinishedOldTurnDoesNotLendItsCopyToALaterSend() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(base + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(10)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, false])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Done")
    }

    /// A finished turn's gone row at 97 is reserved for a later same-text send whose new row at 100 is
    /// first read after that send, whether or not the earlier row is loaded from expanded history.
    @MainActor
    func testAFinishedTurnReservesANewerPageRowForALaterSend() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        for oldSent in [baseDate, baseDate.addingTimeInterval(0.2)] {
            for retained in [false, true] {
                let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                        sentAt: oldSent, retryOf: nil)
                let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                          sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
                let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
                    guard opened.kind == "guest.page" else { return [] }
                    if opened.body["before"] != nil {
                        return Self.ok(opened, .obj(["messages": .array([
                            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base - 3)]),
                        ]), "more": .bool(false)]))
                    }
                    return Self.ok(opened, .obj(["messages": .array([
                        .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                    ]), "more": .bool(retained)]))
                }, openTurns: [old, newer])
                session.start()
                defer { session.stop() }
                session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                    "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
                    "text": .string("Done"), "usage": .obj([:]),
                ]), link: "dev_owner", seq: 90))
                clock.advance(3.2)
                let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
                await model.load()
                if retained { await model.loadEarlier() }
                XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
                XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
            }
        }
    }

    /// A dropped old finished turn doesn't consume a later same-text turn's page row within the grace.
    @MainActor
    func testADroppedFinishedOldTurnDoesNotConsumeALaterTurnsRow() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Latest"), "at": .int(base + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(10)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Done")
    }

    /// A refresh rereading a row seen before the send doesn't hide the newer same-text turn, even when
    /// the owner's clock later puts that turn's own row in the same earlier second.
    @MainActor
    func testARereadRowSeenBeforeASendDoesNotHideTheNewTurn() async throws {
        let base = 1_797_600_000
        var page = 0
        let (model, session, mailbox, clock) = try chatFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return Self.acceptOnly(opened) }
            page += 1
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("First reply"), "at": .int(base)]),
            ]
            if page == 3 {
                rows.append(.obj(["id": .int(3), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(true)]))
        })
        defer { session.stop() }
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        clock.advance(3)
        _ = await model.send("Yes")
        let turn = try XCTUnwrap(model.turns.first?.id)
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
        // The refresh holds only the row already on screen before the send: the new turn stays drawn.
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), [turn])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        // The owner's clock 3 s behind puts both rows at base; only the row first seen after the send matches.
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(visible(), 2)
    }

    /// A finished turn's already visible row isn't lent to a later same-text send when the owner clock is ahead.
    @MainActor
    func testAVisibleFinishedRowIsNotLentToALaterSend() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_first", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                 sentAt: baseDate, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 2)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Reply"), "at": .int(base + 2)]),
            ]), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_first"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(1)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_first"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(session.transcripts["t_first"]?.text, "Done")
        clock.advance(3)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// A page read started before a send can't hide it with the old row it returns after the send.
    @MainActor
    func testAPageReadStartedBeforeASendDoesNotHideItWhenTheOldRowReturns() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(2)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(1)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        clock.advance(1)
        let oldRows: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
            .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Old reply"), "at": .int(base + 1)]),
        ]), "more": .bool(true)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true), "data": oldRows,
        ]), link: pageRequest.link)
        await loading.value
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        // A later read started after the send, returning the same already-seen row, still can't claim it.
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, oldRows) : []
        }
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// A delayed page response that includes the new turn's own row still lets a later load match it.
    @MainActor
    func testAPageReadStraddlingASendCanStillMatchTheNewRowOnTheNextRead() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(2)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(1)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        clock.advance(1)
        let newRows: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true), "data": newRows,
        ]), link: pageRequest.link)
        await loading.value
        XCTAssertEqual(model.messages.map(\.id), [1])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, newRows) : []
        }
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// An earlier page loaded after a send takes its cursor row's first-seen time: its old rows can't be borrowed.
    @MainActor
    func testAnEarlierPageLoadedAfterASendCannotLendItsOldRow() async throws {
        let base = 1_797_600_000
        let (model, session, mailbox, clock) = try chatFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return Self.acceptOnly(opened) }
            if opened.body["before"] != nil {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 1)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Latest"), "at": .int(base)]),
            ]), "more": .bool(true)]))
        })
        defer { session.stop() }
        await model.load()
        clock.advance(3)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        await model.loadEarlier()
        XCTAssertEqual(model.messages.map(\.id), [1, 3])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// A finished turn matched to a behind-clock row without its reply on the page keeps the reply until it lands.
    @MainActor
    func testAFinishedTurnKeepsItsReplyUntilThePageHoldsIt() async throws {
        let base = 1_797_600_000
        let sent = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: sent, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.page" { return [] }
            return []
        }, openTurns: [open], requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        // The reply finishes while the page read is in flight; the snapshot holds only its behind-clock user row.
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Saved reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let userPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base - 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true), "data": userPage,
        ]), link: pageRequest.link)
        await loading.value
        XCTAssertEqual(model.turns.map(\.id), ["t_done"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Saved reply")
        // Once the page holds the reply row too, the reread drops the kept copy and shows the page's own.
        let replyPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base - 3)]),
            .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Saved reply"), "at": .int(base)]),
        ]), "more": .bool(false)])
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, replyPage) : []
        }
        await model.tick()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts["t_done"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
    }

    /// A superseded finished turn without a reply row on the page keeps its kept reply for now.
    @MainActor
    func testASupersededFinishedTurnKeepsItsReplyUntilThePageHoldsIt() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var withReply = false
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
            ]
            if withReply {
                rows.append(.obj(["id": .int(2), "role": .string("assistant"), "text": .string("Done"), "at": .int(base)]))
            }
            rows.append(.obj(["id": .int(3), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]))
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        // Superseded without an assistant reply after its row, the old kept reply isn't dropped yet.
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Done")
        // Once the page holds the old turn's reply, it is dropped and its kept reply removed.
        withReply = true
        await model.load()
        XCTAssertNil(session.transcripts["t_old"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3])
        XCTAssertEqual(model.turns.map(\.id), ["t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
    }

    /// A later send's assistant reply doesn't stand in for an older finished turn's absent reply.
    @MainActor
    func testALaterSendsReplyDoesNotHideAnOlderTurnsKeptReply() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Later reply"), "at": .int(base + 4)]),
            ]), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        // The assistant row follows the later user row, so it isn't the older turn's reply.
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Done")
    }

    /// A finished turn already closed when a read starts gets bounded automatic rereads until its reply lands.
    @MainActor
    func testARetainedFinishedReplyIsRereadWhileThePageLacksIt() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: baseDate, retryOf: nil)
        var withReply = false
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base - 3)]),
            ]
            if withReply {
                rows.append(.obj(["id": .int(2), "role": .string("assistant"), "text": .string("Saved reply"), "at": .int(base)]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Saved reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Saved reply")
        await model.tick()
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Saved reply")
        await model.tick()
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Saved reply")
        withReply = true
        await model.tick()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts["t_done"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
    }

    /// The superseded-reply reread budget stops after the limit and isn't spent by earlier-page loads.
    @MainActor
    func testARetainedReplyRereadBudgetStopsAndIgnoresEarlierPages() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: baseDate, retryOf: nil)
        var pageCount = 0
        var earlierCount = 0
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            if opened.body["before"] != nil {
                earlierCount += 1
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Old"), "at": .int(base - 10)]),
                ]), "more": .bool(false)]))
            }
            pageCount += 1
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(3), "role": .string("user"), "text": .string("Hi"), "at": .int(base - 3)]),
            ]), "more": .bool(true)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Saved reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(pageCount, 1)
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        await model.loadEarlier()
        XCTAssertEqual(earlierCount, 1)
        XCTAssertEqual(model.messages.map(\.id), [1, 3])
        for _ in 0..<GuestChatModel.replyRereadLimit { await model.tick() }
        XCTAssertEqual(pageCount, 1 + GuestChatModel.replyRereadLimit)
        XCTAssertEqual(earlierCount, 1)
        await model.tick()
        XCTAssertEqual(pageCount, 1 + GuestChatModel.replyRereadLimit)
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Saved reply")
    }

    /// A failed earlier send doesn't take the later same-text send's row when the owner clock trails.
    @MainActor
    func testAFailedEarlierSendDoesNotTakeTheLaterSendsRowWhenTheClockTrails() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base - 3)]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
            ]), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "code": .string("lost"), "tools": .array([]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// A shared-chat user row interleaved before the reply still lets the kept reply retire by matching its text.
    @MainActor
    func testAnInterleavedUserRowStillMatchesTheFinishedReplyByText() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: baseDate, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base - 3)]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Other"), "at": .int(base - 2)]),
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Saved reply"), "at": .int(base)]),
            ]), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Saved reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts["t_done"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3])
    }

    /// A superseded turn can't reclaim a row the later same-text send already claimed when a reply lands after it.
    @MainActor
    func testASupersededTurnDoesNotReclaimARowClaimedByTheLaterSend() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var withReply = false
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base - 2)]),
            ]
            if withReply {
                rows.append(.obj(["id": .int(2), "role": .string("assistant"), "text": .string("Later"), "at": .int(base)]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        withReply = true
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Done")
    }

    /// With the owner's clock behind by less than the send gap, the later send still claims its own row
    /// inside the older send's span.
    @MainActor
    func testABehindClockLaterSendClaimsItsRowInsideTheOlderSpan() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 2)]),
            ]), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 1)
    }

    /// When the clock-ahead old row and the new row are both present, the later send prefers its own newer row.
    @MainActor
    func testAClockAheadOldRowLeavesTheNewerRowToTheLaterSend() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var both = true
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 2)]),
            ]
            if both {
                rows.append(.obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 4)]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Done"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        // When the established newer row disappears, the next read falls back to the older row in the span.
        both = false
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(model.messages.map(\.id), [1])
    }

    /// A cursor row from a straddling read passes that provenance to rows loaded from earlier pages.
    @MainActor
    func testStraddledCursorPassesItsProvenanceToEarlierPages() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(3)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        clock.advance(1)
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["messages": .array([
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Latest"), "at": .int(base)]),
            ]), "more": .bool(true)]),
        ]), link: pageRequest.link)
        await loading.value
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        mailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            if opened.body["before"] != nil {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Latest"), "at": .int(base)]),
            ]), "more": .bool(true)]))
        }
        await model.loadEarlier()
        XCTAssertEqual(model.messages.map(\.id), [1, 3])
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// P15 case 1: a retained lagging row on a newest page at 110 keeps the older reply.
    @MainActor
    func testARetainedLaggingRowOnANewestPageAt110KeepsTheOlderReply() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var page = 0
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            if page == 1 {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(base + 10)]),
            ]), "more": .bool(true)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Old reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(3.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1])
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Old reply")
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Old reply")
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 1)
    }

    /// P15 case 2: a retained lagging row on a newest page at 101 keeps the older reply.
    @MainActor
    func testARetainedLaggingRowOnANewestPageAt101KeepsTheOlderReply() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var page = 0
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            if page == 1 {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Newer"), "at": .int(base + 1)]),
            ]), "more": .bool(true)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_old"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Old reply"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(3.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Old reply")
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.id), ["t_old", "t_new"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true, true])
        XCTAssertEqual(session.transcripts["t_old"]?.text, "Old reply")
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 1)
    }

    /// P15 case 3: already-visible words stay two through refresh and the distinct post-send row wins
    /// even at the same owner timestamp.
    @MainActor
    func testAnAlreadyVisibleRepeatStaysTwoThroughAnOldOnlyRefreshThenMatchesItsDistinctRow() async throws {
        let base = 1_797_600_000
        var page = 0
        let (model, session, _, clock) = try chatFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            guard opened.kind == "guest.page" else { return [] }
            page += 1
            let old = GuestJSON.obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)])
            if page < 3 {
                return Self.ok(opened, .obj(["messages": .array([old]), "more": .bool(false)]))
            }
            let distinct = GuestJSON.obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base)])
            return Self.ok(opened, .obj(["messages": .array([old, distinct]), "more": .bool(false)]))
        })
        defer { session.stop() }
        await model.load()
        clock.advance(3)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        clock.advance(0.2)
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.count, 1)
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(visible(), 2)
    }

    /// P15 case 4: distinct completed answers arriving out of order retain the first until its answer lands.
    @MainActor
    func testTwoCompletedRepeatsWithDistinctAnswersSecondArrivingFirstRetainTheFirstAnswer() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let first = GuestOpenTurn(turn: "t_first", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate, retryOf: nil)
        let second = GuestOpenTurn(turn: "t_second", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                   sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        var withFirstAnswer = false
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            var rows: [GuestJSON] = [
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
                .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Second answer"), "at": .int(base + 4)]),
            ]
            if withFirstAnswer {
                rows.append(.obj(["id": .int(4), "role": .string("assistant"), "text": .string("First answer"), "at": .int(base + 5)]))
            }
            return Self.ok(opened, .obj(["messages": .array(rows), "more": .bool(false)]))
        }, openTurns: [first, second])
        session.start()
        defer { session.stop() }
        for (turn, text) in [("t_first", "First answer"), ("t_second", "Second answer")] {
            session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
                "text": .string(text), "usage": .obj([:]),
            ]), link: "dev_owner", seq: 90))
        }
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_first"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(session.transcripts["t_first"]?.text, "First answer")
        XCTAssertNil(session.transcripts["t_second"])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
        XCTAssertEqual(model.messages.filter { $0.role == "assistant" }.map(\.text), ["Second answer"])
        withFirstAnswer = true
        clock.advance(1)
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts["t_first"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(model.messages.filter { $0.role == "assistant" }.map(\.text), ["Second answer", "First answer"])
        XCTAssertEqual(visible(), 2)
    }

    /// P15 case 5: a straddled repeat stays two on identical rereads, reconciles once with a newly observed
    /// exact reply, and a normal post-send row-only read still matches.
    @MainActor
    func testAStraddledRepeatNeedsANewlyObservedExactReplyAndANormalPostSendRowStillMatches() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(1)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(2.1)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("New answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(0.4)
        let straddlePage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true), "data": straddlePage,
        ]), link: pageRequest.link)
        await loading.value
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(model.messages.map(\.id), [1])
        XCTAssertEqual(model.turns.map(\.id), [turn])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, straddlePage) : []
        }
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        // A page that leaves the row out for now doesn't lose which send it straddled.
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([]), "more": .bool(false)])) : []
        }
        await model.load()
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(model.turns.map(\.id), [turn])
        let replyPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            .obj(["id": .int(2), "role": .string("assistant"), "text": .string("New answer"), "at": .int(base + 4)]),
        ]), "more": .bool(false)])
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, replyPage) : []
        }
        clock.advance(0.5)
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts[turn])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(visible(), 1)
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertEqual(model.messages.map(\.id), [1, 2])

        // A normal newest read of a distinct post-send row still matches without a reply row.
        let (normalModel, normalSession, _, normalClock) = try chatFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            ]), "more": .bool(false)]))
        })
        defer { normalSession.stop() }
        normalClock.advance(3)
        let normalSent = await normalModel.send("Yes")
        XCTAssertTrue(normalSent)
        normalClock.advance(0.2)
        await normalModel.load()
        XCTAssertEqual(normalModel.messages.map(\.id), [1])
        XCTAssertEqual(normalModel.turns.map(\.wordsOnPage), [true])
    }

    /// P15 case 6: a genuinely old straddled repeat stays two, prefers a newer distinct row without a
    /// third copy, and an earlier cursor row can't match it.
    @MainActor
    func testAGenuinelyOldStraddledRepeatStaysTwoAndPrefersANewerDistinctRowWithEarlierCursorControl() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(1)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let pageRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(2.1)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("New answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(0.4)
        let oldPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": pageRequest.body["req"] ?? .null, "ok": .bool(true), "data": oldPage,
        ]), link: pageRequest.link)
        await loading.value
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, oldPage) : []
        }
        await model.load()
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        let twoRows: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 5)]),
        ]), "more": .bool(false)])
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, twoRows) : []
        }
        clock.advance(1)
        await model.load()
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.id), [turn])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(visible(), 2)

        // Earlier cursor control: the cursor was first seen before the send, so its earlier row inherits
        // that pre-send observation and cannot match without affirmative reply evidence.
        let (cursorSession, cursorMailbox, _, cursorClock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        cursorSession.start()
        defer { cursorSession.stop() }
        let cursorModel = GuestChatModel(session: cursorSession, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                         now: { cursorClock.now })
        cursorClock.advance(1)
        let cursorLoading = Task { await cursorModel.load() }
        try await waitUntil { cursorMailbox.kinds.contains("guest.page") }
        let cursorRequest = try XCTUnwrap(cursorMailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        cursorClock.advance(2.1)
        let cursorSent = await cursorModel.send("Yes")
        XCTAssertTrue(cursorSent)
        cursorClock.advance(0.4)
        let cursorPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Latest"), "at": .int(base)]),
        ]), "more": .bool(true)])
        try cursorMailbox.deliver(kind: "guest.reply", body: .obj([
            "req": cursorRequest.body["req"] ?? .null, "ok": .bool(true), "data": cursorPage,
        ]), link: cursorRequest.link)
        await cursorLoading.value
        cursorMailbox.respond = { opened in
            guard opened.kind == "guest.page" else { return [] }
            if opened.body["before"] != nil {
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                ]), "more": .bool(false)]))
            }
            return Self.ok(opened, cursorPage)
        }
        await cursorModel.loadEarlier()
        XCTAssertEqual(cursorModel.messages.map(\.id), [1, 3])
        await cursorModel.load()
        XCTAssertEqual(cursorModel.turns.map(\.wordsOnPage), [false])
        let cursorVisible = { () -> Int in
            cursorModel.messages.filter { $0.role == "user" }.count + cursorModel.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(cursorVisible(), 2)
    }

    /// A far-later identical repeat must not resurrect a stale done turn whose row was never loaded.
    @MainActor
    func testAFarLaterIdenticalRepeatDoesNotResurrectAStaleDoneReply() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(200), retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 200)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Same answer"), "at": .int(base + 201)]),
            ]), "more": .bool(false)]))
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        for turn in ["t_old", "t_new"] {
            session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
                "text": .string("Same answer"), "usage": .obj([:]),
            ]), link: "dev_owner", seq: 90))
        }
        clock.advance(201)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts["t_old"])
        XCTAssertNil(session.transcripts["t_new"])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 1)
    }

    /// A truncated assistant prefix is not affirmative evidence; the complete local answer stays.
    @MainActor
    func testATruncatedReplyPrefixKeepsTheCompleteAnswerAndIsNotStraddledEvidence() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                 sentAt: baseDate, retryOf: nil)
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Full answer"), "at": .int(base),
                      "truncated": .bool(true)]),
            ]), "more": .bool(false)]))
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Full answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), ["t_done"])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(session.transcripts["t_done"]?.text, "Full answer")

        let (straddleSession, straddleMailbox, _, straddleClock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        straddleSession.start()
        defer { straddleSession.stop() }
        let straddleModel = GuestChatModel(session: straddleSession, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                           now: { straddleClock.now })
        straddleClock.advance(1)
        let loading = Task { await straddleModel.load() }
        try await waitUntil { straddleMailbox.kinds.contains("guest.page") }
        let request = try XCTUnwrap(straddleMailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        straddleClock.advance(2.1)
        let sent = await straddleModel.send("Yes")
        XCTAssertTrue(sent)
        let turn = try XCTUnwrap(straddleModel.turns.first?.id)
        straddleSession.handle(try straddleMailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("Full answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        straddleClock.advance(0.4)
        try straddleMailbox.deliver(kind: "guest.reply", body: .obj([
            "req": request.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            ]), "more": .bool(false)]),
        ]), link: request.link)
        await loading.value
        straddleMailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([
                .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
                .obj(["id": .int(2), "role": .string("assistant"), "text": .string("Full answer"), "at": .int(base + 4),
                      "truncated": .bool(true)]),
            ]), "more": .bool(false)])) : []
        }
        straddleClock.advance(0.5)
        await straddleModel.load()
        XCTAssertEqual(straddleModel.turns.map(\.id), [turn])
        XCTAssertEqual(straddleModel.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(straddleSession.transcripts[turn]?.text, "Full answer")
        let visible = { () -> Int in
            straddleModel.messages.filter { $0.role == "user" }.count + straddleModel.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(visible(), 2)
    }

    /// A finished reply with no words has nothing to match by, so rows not loaded in between may hold
    /// the real one: it stays until they're read (issue 5167).
    @MainActor
    func testATextlessReplyIsNotMatchedAcrossAHistoryGap() async throws {
        let base = 1_797_600_000
        for (replyID, retires) in [(2, true), (5, false)] {
            let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                     sentAt: Date(timeIntervalSince1970: TimeInterval(base)), retryOf: nil)
            let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
                guard opened.kind == "guest.page" else { return [] }
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base)]),
                ]), "more": .bool(false)]))
            }, openTurns: [open])
            session.start()
            defer { session.stop() }
            session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
                "text": .string(""), "usage": .obj([:]),
            ]), link: "dev_owner", seq: 90))
            let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
            await model.load()
            XCTAssertEqual(model.turns.map(\.id), ["t_done"])
            mailbox.respond = { opened in
                opened.kind == "guest.page" ? Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(replyID), "role": .string("assistant"), "text": .string(""), "at": .int(base + 1)]),
                ]), "more": .bool(true)])) : []
            }
            await model.load()
            XCTAssertEqual(model.messages.map(\.id), [1, replyID])
            XCTAssertEqual(model.turns.map(\.id), retires ? [] : ["t_done"], "reply \(replyID)")
        }
    }

    /// The owner offers a file under one id, so a reply of only files is found past another
    /// guest's exchange, and another reply's files never stand in for it (issue 5167).
    @MainActor
    func testATextlessReplyIsMatchedByItsFilesAcrossAnotherMessage() async throws {
        let base = 1_797_600_000
        func file(_ id: String) -> GuestJSON {
            .obj(["file": .string("f." + String(repeating: id, count: 32)), "name": .string("chart.png"),
                  "size": .int(12), "mime": .string("image/png"), "kind": .string("image")])
        }
        for (onPage, retires) in [("a", true), ("b", false)] {
            let open = GuestOpenTurn(turn: "t_done", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1,
                                     sentAt: Date(timeIntervalSince1970: TimeInterval(base)), retryOf: nil)
            let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
                guard opened.kind == "guest.page" else { return [] }
                return Self.ok(opened, .obj(["messages": .array([
                    .obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": .int(base)]),
                    .obj(["id": .int(2), "role": .string("user"), "text": .string("Mine too"), "at": .int(base + 1),
                          "author": .string("owner")]),
                    .obj(["id": .int(3), "role": .string("assistant"), "text": .string(""), "at": .int(base + 2),
                          "files": .array([file("c")])]),
                    .obj(["id": .int(4), "role": .string("assistant"), "text": .string(""), "at": .int(base + 3),
                          "files": .array([file(onPage)])]),
                ]), "more": .bool(false)]))
            }, openTurns: [open])
            session.start()
            defer { session.stop() }
            session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                "turn": .string("t_done"), "n": .int(0), "part": .int(0), "parts": .int(1),
                "text": .string(""), "usage": .obj([:]), "files": .array([file("a")]),
            ]), link: "dev_owner", seq: 90))
            let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
            await model.load()
            XCTAssertEqual(model.messages.map(\.id), [1, 2, 3, 4])
            XCTAssertEqual(model.turns.map(\.id), retires ? [] : ["t_done"], "files \(onPage)")
        }
    }

    /// A read spanning the send and its completed reply returns both rows; a subsequent post-send
    /// newest read reconciles the reply received after the send, even though the request was earlier.
    @MainActor
    func testAReadSpanningSendAndCompletedReplyReconcilesOnTheNextPostSendRead() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(1)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let request = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(2.1)
        let sent = await model.send("Yes")
        XCTAssertTrue(sent)
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("New answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(0.4)
        let bothRows: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            .obj(["id": .int(2), "role": .string("assistant"), "text": .string("New answer"), "at": .int(base + 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": request.body["req"] ?? .null, "ok": .bool(true), "data": bothRows,
        ]), link: request.link)
        await loading.value
        let visible = { () -> Int in
            model.messages.filter { $0.role == "user" }.count + model.turns.filter { !$0.wordsOnPage }.count
        }
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(model.turns.map(\.id), [turn])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false])
        XCTAssertEqual(visible(), 2)
        mailbox.respond = { opened in
            opened.kind == "guest.page" ? Self.ok(opened, bothRows) : []
        }
        clock.advance(0.5)
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertNil(session.transcripts[turn])
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
        XCTAssertEqual(visible(), 1)
        await model.load()
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
    }

    /// A row whose read straddled an earlier send proves nothing for a later same-text repeat.
    @MainActor
    func testARowStraddlingAnEarlierSendIsNotEvidenceForALaterRepeat() async throws {
        let base = 1_797_600_000
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return []
        }, requestWait: 5)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        clock.advance(1)
        let loading = Task { await model.load() }
        try await waitUntil { mailbox.kinds.contains("guest.page") }
        let firstRequest = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.page" }?.opened)
        clock.advance(2.1)
        let sentA = await model.send("Yes")
        XCTAssertTrue(sentA)
        let turnA = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turnA), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("A answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(0.4)
        let firstPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
        ]), "more": .bool(false)])
        try mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": firstRequest.body["req"] ?? .null, "ok": .bool(true), "data": firstPage,
        ]), link: firstRequest.link)
        await loading.value
        XCTAssertEqual(session.transcripts[turnA]?.text, "A answer")
        let laterPage: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            .obj(["id": .int(2), "role": .string("assistant"), "text": .string("B answer"), "at": .int(base + 4)]),
        ]), "more": .bool(false)])
        mailbox.respond = { opened in
            if opened.kind == "guest.send" { return Self.acceptOnly(opened) }
            return opened.kind == "guest.page" ? Self.ok(opened, laterPage) : []
        }
        clock.advance(0.6)
        let sentB = await model.send("Yes")
        XCTAssertTrue(sentB)
        let turnB = try XCTUnwrap(model.turns.last?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
            "turn": .string(turnB), "n": .int(0), "part": .int(0), "parts": .int(1),
            "text": .string("B answer"), "usage": .obj([:]),
        ]), link: "dev_owner", seq: 90))
        clock.advance(0.3)
        await model.load()
        XCTAssertEqual(model.turns.map(\.id), [turnA, turnB])
        XCTAssertEqual(model.turns.map(\.wordsOnPage), [false, false])
        XCTAssertEqual(session.transcripts[turnA]?.text, "A answer")
        XCTAssertEqual(session.transcripts[turnB]?.text, "B answer")
        XCTAssertEqual(model.messages.map(\.id), [1, 2])
    }

    /// A consumed reply row cannot retire a second saved answer after a relaunch.
    @MainActor
    func testAConsumedReplyRowCannotRetireASecondSavedAnswerAfterReopen() async throws {
        let base = 1_797_600_000
        let baseDate = Date(timeIntervalSince1970: TimeInterval(base))
        let old = GuestOpenTurn(turn: "t_old", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                sentAt: baseDate, retryOf: nil)
        let newer = GuestOpenTurn(turn: "t_new", chat: "c_1", bot: "furina", text: "Yes", lastContiguous: -1,
                                  sentAt: baseDate.addingTimeInterval(3), retryOf: nil)
        let page: GuestJSON = .obj(["messages": .array([
            .obj(["id": .int(1), "role": .string("user"), "text": .string("Yes"), "at": .int(base)]),
            .obj(["id": .int(2), "role": .string("user"), "text": .string("Yes"), "at": .int(base + 3)]),
            .obj(["id": .int(3), "role": .string("assistant"), "text": .string("Same answer"), "at": .int(base + 4)]),
        ]), "more": .bool(false)])
        let (session, mailbox, store, clock) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, page)
        }, openTurns: [old, newer])
        session.start()
        defer { session.stop() }
        for turn in ["t_old", "t_new"] {
            session.handle(try mailbox.sealedForGuest(kind: "guest.done", body: .obj([
                "turn": .string(turn), "n": .int(0), "part": .int(0), "parts": .int(1),
                "text": .string("Same answer"), "usage": .obj([:]),
            ]), link: "dev_owner", seq: 90))
        }
        clock.advance(4.2)
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
        await model.load()
        XCTAssertEqual(session.usedReplies(chat: "c_1", bot: "furina")[3], "t_old")
        // Each chat keeps its newest claims only.
        for row in 1...(GuestSession.usedRepliesKept + 5) {
            session.recordUsedReply(row: row, chat: "c_other", bot: "furina", turn: "t_\(row)")
        }
        let claims = session.usedReplies(chat: "c_other", bot: "furina")
        XCTAssertEqual(claims.count, GuestSession.usedRepliesKept)
        XCTAssertNil(claims[5])
        XCTAssertEqual(claims[6], "t_6")
        XCTAssertEqual(session.transcripts["t_new"]?.text, "Same answer")
        XCTAssertEqual(store.all.first?.keptTurns?.map(\.open.turn), ["t_new"])
        let saved = try XCTUnwrap(store.all.first)
        let relaunched = GuestSession(access: saved, store: store, mailbox: mailbox, now: { clock.now })
        relaunched.start()
        defer { relaunched.stop() }
        let reopened = GuestChatModel(session: relaunched, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                      now: { clock.now })
        clock.advance(0.2)
        await reopened.load()
        XCTAssertEqual(reopened.turns.map(\.id), ["t_new"])
        XCTAssertEqual(reopened.turns.map(\.wordsOnPage), [true])
        XCTAssertEqual(relaunched.transcripts["t_new"]?.text, "Same answer")
        XCTAssertEqual(store.all.first?.keptTurns?.map(\.open.turn), ["t_new"])
    }

    /// An accept that lands after the send stopped waiting still names the new chat, so the
    /// conversation stays one chat.
    @MainActor
    func testALateAcceptNamesTheNewChat() async throws {
        let (session, mailbox, _, clock) = try sessionFixture(requestWait: 0.05)
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil, now: { clock.now })
        let sent = await model.send("Hi")
        XCTAssertTrue(sent)
        XCTAssertNil(model.chat)
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": send.body["req"] ?? .null, "ok": .bool(true),
                                                             "data": .obj(["turn": send.body["turn"] ?? .null, "chat": .string("c_9")])]),
                            link: "dev_owner")
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try await waitUntil { session.chatOfTurn[turn] == "c_9" }
        await model.tick()
        XCTAssertEqual(model.chat, "c_9")
        XCTAssertEqual(model.turns.map(\.text), ["Hi"])
    }

    /// A send that stopped waiting and is then refused shows the refusal, not "didn't reach the bot".
    @MainActor
    func testALateRefusalShowsOnItsTurn() async throws {
        let (model, turn) = try await lateRefusal("cap_reached")
        guard case .refused = model.reply(turn) else { return XCTFail("\(model.reply(turn))") }
    }

    /// A message that never reached the bot says so in its own words and keeps Retry.
    @MainActor
    func testANotSentReplyKeepsRetry() async throws {
        let (model, turn) = try await lateRefusal("not_sent")
        XCTAssertEqual(model.reply(turn), .notSent(text: ""))
        XCTAssertEqual(GuestChatModel.notSent, "This message didn't reach the bot. Retry to send it again.")
    }

    @MainActor
    private func lateRefusal(_ code: String) async throws -> (GuestChatModel, String) {
        let (session, mailbox, _, clock) = try sessionFixture(requestWait: 0.05)
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil, now: { clock.now })
        _ = await model.send("Hi")
        let send = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened)
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": send.body["req"] ?? .null, "ok": .bool(false),
                                                             "code": .string(code)]),
                            link: "dev_owner")
        let turn = try XCTUnwrap(send.body["turn"]?.string)
        try await waitUntil { session.transcripts[turn]?.state == .failed(code: code, tools: nil) }
        return (model, turn)
    }

    /// A message shows as soon as it's sent, before the owner's accept.
    @MainActor
    func testAMessageShowsBeforeTheAccept() async throws {
        let (model, session, mailbox, _) = try chatFixture(respond: { _ in [] })
        defer { session.stop() }
        let sending = Task { await model.send("Hi Furina") }
        try await waitUntil { mailbox.kinds.contains("guest.send") }
        XCTAssertEqual(model.turns.map(\.text), ["Hi Furina"])
        XCTAssertTrue(model.sending)
        session.stop()
        _ = await sending.value
    }

    /// A refused message is dropped from the chat and send says so, so the view puts it back in the box.
    @MainActor
    func testARefusedMessageIsDroppedAndReported() async throws {
        let (model, session, _, _) = try chatFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
        })
        defer { session.stop() }
        let sent = await model.send("Hi")
        XCTAssertFalse(sent)
        XCTAssertTrue(model.turns.isEmpty)
        XCTAssertFalse(model.sending)
    }

    /// Joining from the first screen keeps the Join card up until the welcome, so its errors show,
    /// and the saved join isn't finished a second time behind it.
    @MainActor
    func testAJoinFromTheFirstScreenStaysOnItsCardUntilWelcomed() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        let app = guestApp(mailbox)
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        let joining = Task { await model.join() }
        try await waitUntil { mailbox.kinds.contains("guest.join") }
        XCTAssertFalse(app.hasAccess)
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: false, hasGuestAccess: app.hasAccess, wantsOwnLogin: false), .login)
        let join = try XCTUnwrap(mailbox.sent.first?.opened)
        try mailbox.deliver(kind: "guest.reply", body: .obj(["req": join.body["req"] ?? .null, "ok": .bool(false),
                                                             "code": .string("invite_used")]), link: join.link)
        await joining.value
        XCTAssertEqual(model.error, "This invite was already used. Ask Eric for a new one.")
        XCTAssertFalse(app.hasAccess)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(mailbox.kinds, ["guest.join"])
    }

    /// Scan another invite (B) while a tapped invite's card is up (A), then tap B's link:
    /// the card showing B stays, not a second Join card over it.
    @MainActor
    func testScanningBThenTappingBKeepsTheSameCard() throws {
        let a = try Self.inviteText(invite: "inv_aaaaaaaaaaaaaaaa")
        let b = try Self.inviteText(invite: "inv_bbbbbbbbbbbbbbbb")
        let clock = GuestTestClock()
        let app = guestApp(GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock))
        XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: a))))
        let id = try XCTUnwrap(app.linkedInvite?.id)
        let model = GuestJoinModel(app: app, deviceName: "Test")
        XCTAssertTrue(model.read(b))
        XCTAssertEqual(app.linkedInvite?.id, id)
        XCTAssertEqual(app.linkedInvite?.text, b)
        XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: b))))
        XCTAssertEqual(app.linkedInvite?.id, id)
        XCTAssertEqual(app.linkedInvite?.text, b)
    }

    /// The same invite id for another owner is another invite: its link shows its own card.
    @MainActor
    func testTheSameInviteIdForAnotherOwnerIsAnotherInvite() throws {
        let a = try Self.inviteText(invite: "inv_aaaaaaaaaaaaaaaa")
        let other = try Self.inviteText(invite: "inv_aaaaaaaaaaaaaaaa", owner: "stranger", name: "Ana")
        let clock = GuestTestClock()
        let app = guestApp(GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock))
        XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: a))))
        let id = try XCTUnwrap(app.linkedInvite?.id)
        XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: other))))
        XCTAssertNotEqual(app.linkedInvite?.id, id)
        XCTAssertEqual(app.linkedInvite?.text, other)
    }

    /// A closed over-top invite card hands back the card the root sheet still shows.
    func testAClosedCardHandsBackTheOneUnderIt() {
        let root = GuestLinkedInvite(text: "root")
        let over = GuestLinkedInvite(text: "over")
        XCTAssertEqual(SheetAboveAllBinding.afterRootClosed(root: root, current: over), over)
        XCTAssertNil(SheetAboveAllBinding.afterRootClosed(root: root, current: root))
        XCTAssertTrue(SheetAboveAllBinding.tookDown(current: over, closing: AnyHashable(over.id)))
        XCTAssertFalse(SheetAboveAllBinding.tookDown(current: root, closing: AnyHashable(over.id)))
        XCTAssertEqual(SheetAboveAllBinding.afterOverTopClosed(current: over, closing: AnyHashable(over.id), root: root), root)
        XCTAssertNil(SheetAboveAllBinding.afterOverTopClosed(current: over, closing: AnyHashable(over.id), root: nil))
    }

    static func inviteText(invite: String, owner: String = "owner", name: String = "Eric") throws -> String {
        let keys = try keys(owner)
        let json = GuestJSON.obj([
            "v": .int(1), "owner": .string(name), "mailbox": .string("https://rooms.milim.dev"),
            "inbox": .string(keys.inbox), "sign": .string(keys.signPublic.base64URLEncoded()),
            "seal": .string(keys.sealPublic.base64URLEncoded()), "invite": .string(invite),
            "token": .string("invite-token-0123456789abcdef0123456789"), "secret": .string("secret-0123456789abcdef"),
            "exp": .int(1_797_600_000 + 86_400), "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
        ])
        return GuestInvite.prefix + json.encoded().base64URLEncoded()
    }

    /// Resetting an unreadable store asks first: cancelling leaves the record and the error.
    @MainActor
    func testCancellingResetLeavesTheRecordAndError() async throws {
        let store = GuestAccessStore(read: { .unreadable }, write: { _ in true }, clear: { true })
        let clock = GuestTestClock()
        let app = GuestApp(store: store, mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: clock) })
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertEqual(model.error, "This device's saved guest sign-in can't be read. Reset guest access to join again.")
        XCTAssertTrue(model.storeUnreadable)
        model.askReset()
        XCTAssertTrue(model.confirmingReset)
        model.cancelReset()
        XCTAssertFalse(model.confirmingReset)
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(model.storeUnreadable)
        XCTAssertEqual(model.error, "This device's saved guest sign-in can't be read. Reset guest access to join again.")
    }

    /// A reset whose clear fails keeps the store unreadable and shows its failure copy.
    @MainActor
    func testResetGuestAccessFailureShowsItsCopyAndKeepsTheStoreUnreadable() async throws {
        let store = GuestAccessStore(read: { .unreadable }, write: { _ in true }, clear: { false })
        let clock = GuestTestClock()
        let app = GuestApp(store: store, mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: clock) })
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertTrue(model.storeUnreadable)
        XCTAssertFalse(model.resetGuestAccess())
        XCTAssertEqual(model.error, "Couldn't reset guest access. Try again.")
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(model.storeUnreadable)
    }

    /// A healed store clears a stale unreadable flag instead of reporting a reset failure.
    @MainActor
    func testResetGuestAccessOnAHealedStoreClearsTheStaleFlag() async throws {
        var readable = false
        let store = GuestAccessStore(read: { readable ? .empty : .unreadable }, write: { _ in true }, clear: { true })
        let clock = GuestTestClock()
        let app = GuestApp(store: store, mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: clock) })
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertTrue(model.storeUnreadable)
        readable = true
        store.reload()
        XCTAssertFalse(store.unreadable)
        XCTAssertTrue(model.resetGuestAccess())
        XCTAssertFalse(model.storeUnreadable)
        XCTAssertNil(model.error)
    }

    /// A confirmed reset clears the error and unreadable flag, and the screen can join with the invite.
    @MainActor
    func testResettingGuestAccessClearsTheErrorAndLetsTheScreenJoinAgain() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(Data("[] trailing".utf8)))
        let store = GuestAccessStore()
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.welcome
        let app = GuestApp(store: store, mailbox: { _ in mailbox })
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertEqual(model.error, "This device's saved guest sign-in can't be read. Reset guest access to join again.")
        XCTAssertTrue(model.storeUnreadable)
        model.askReset()
        XCTAssertTrue(model.resetGuestAccess())
        XCTAssertFalse(model.confirmingReset)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.storeUnreadable)
        XCTAssertFalse(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        await model.join()
        guard case .joined(let access) = model.phase else { return XCTFail("\(model.phase)") }
        XCTAssertTrue(access.isJoined)
        app.session(ownerInbox: access.ownerInbox)?.stop()
    }

    /// A join that couldn't reach the owner stays on its card with its error (the saved join isn't
    /// the guest app's yet), and is the guest app's once the person scans again.
    @MainActor
    func testAnUnreachableJoinKeepsItsCardUntilScanAgain() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        let app = guestApp(mailbox)
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertEqual(model.phase, .card(try Self.invite()))
        XCTAssertEqual(model.error, "Couldn't reach Eric's Hermes. Check your connection and try again.")
        XCTAssertNotNil(app.store.all.first?.pendingJoin)
        XCTAssertFalse(app.hasAccess)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(mailbox.kinds, ["guest.join"])
        model.scanAgain()
        XCTAssertTrue(app.hasAccess)
        try await waitUntil { mailbox.kinds.count == 2 }
    }

    /// The revoked notice is shown by the root, so it outlives the guest app it ends.
    func testTheRevokedNoticeIsShownFromTheRoot() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rootView = try String(contentsOf: root.appendingPathComponent("Conduit/Views/RootView.swift"), encoding: .utf8)
        let guestRoot = try String(contentsOf: root.appendingPathComponent("Conduit/Views/Guests/GuestRootView.swift"), encoding: .utf8)
        XCTAssertTrue(rootView.contains("guestApp.revokedNotice"))
        XCTAssertFalse(guestRoot.contains("revokedNotice"))
    }

    /// A background finish that fails is tried again, so "Finishing your join…" doesn't wait forever.
    @MainActor
    func testAFailedBackgroundFinishIsTriedAgain() async throws {
        let (store, mailbox, clock) = try joinFixture(clock: .real())
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        _ = try? await GuestJoin.join(try Self.invite(exp: Int64(clock.now.timeIntervalSince1970) + 86_400), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        XCTAssertNotNil(store.all.first?.pendingJoin)
        mailbox.respond = Self.welcome
        mailbox.sendError = { $0 == 1 ? GuestMailboxError(code: "refused", status: 400) : nil }
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, finishRetryDelay: 0.01)
        defer { app.sessions.values.forEach { $0.stop() } }
        app.refresh()
        try await waitUntil { !store.joined.isEmpty }
        app.refresh()
    }

    /// A pending join the store forgets in the background (refused, or Left) redraws whatever reads the app.
    @MainActor
    func testTheAppRedrawsWhenItsStoreChanges() async throws {
        let (store, mailbox, clock) = try joinFixture()
        mailbox.respond = { join in
            [("guest.reply", .obj(["req": join.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        _ = try? await GuestJoin.join(try Self.invite(), deviceName: "iPhone", store: store, mailbox: mailbox, now: { clock.now })
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, finishRetryDelay: 60)
        var redraws = 0
        let watching = app.objectWillChange.sink { redraws += 1 }
        defer { watching.cancel() }
        // Let the subscription's first emission (the app reading its store) drain before the baseline.
        try await Task.sleep(nanoseconds: 150_000_000)
        let baseline = redraws
        store.remove(ownerInbox: try XCTUnwrap(store.all.first?.ownerInbox))
        try await waitUntil { redraws > baseline }
    }

    /// Retry confirmed in the dialog sends the retry, though the dialog clears its ask as it closes.
    @MainActor
    func testAConfirmedRetrySendsAfterTheDialogCloses() async throws {
        let (model, session, mailbox, _) = try chatFixture()
        defer { session.stop() }
        await model.send("Book a table")
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string(turn), "n": .int(0), "code": .string("lost"),
            "tools": .array([.obj(["name": .string("send_email"), "state": .string("unknown")])]),
        ]), link: "dev_owner", seq: 90))
        await model.retry(turn)
        let asked = try XCTUnwrap(model.retryAsk?.turn)
        model.retryAsk = nil
        await model.confirmRetry(asked)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 2)
    }

    /// Spoken on a call while Retry asked: that request goes first, and Retry stays for after it.
    @MainActor
    func testRetryNeverRunsOverANewerRequest() async throws {
        let (model, session, mailbox, _) = try chatFixture()
        defer { session.stop() }
        await model.send("Email Mei")
        let turn = try XCTUnwrap(model.turns.first?.id)
        session.handle(try mailbox.sealedForGuest(kind: "guest.failed", body: .obj([
            "turn": .string(turn), "n": .int(0), "code": .string("lost"),
            "tools": .array([.obj(["name": .string("send_email"), "state": .string("unknown")])]),
        ]), link: "dev_owner", seq: 90))
        await model.retry(turn)
        let asked = try XCTUnwrap(model.retryAsk?.turn)
        await model.send("What's the weather?")
        XCTAssertNotNil(model.runningTurn)
        await model.confirmRetry(asked)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 2)
        XCTAssertEqual(model.turns.first { $0.id == turn }?.retried, false)
    }

    // MARK: - Settings, Leave and revoked

    @MainActor
    func testLeaveRemovesOwnerAndReturnsToFirstScreenWhenLast() async throws {
        let clock = GuestTestClock.real()
        let store = GuestAccessStore()
        store.save(try Self.access())
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: try Self.keys("guest"))
        mailbox.respond = { opened in opened.kind == "guest.leave" ? [("guest.revoked", .obj([:]))] : [] }
        let app = GuestApp(store: store, mailbox: { _ in mailbox })
        app.refresh()
        XCTAssertTrue(app.hasAccess)
        await app.leave(ownerInbox: try Self.keys("owner").inbox)
        XCTAssertFalse(app.hasAccess)
        XCTAssertNil(app.revokedNotice)
        XCTAssertEqual(GuestRootRoute.choose(hasDashboard: false, hasGuestAccess: app.hasAccess, wantsOwnLogin: false), .login)
        XCTAssertEqual(mailbox.kinds, ["guest.leave"])
    }

    func testRevokedCopyForOneAndManyBots() {
        let one = GuestRevokedNotice(ownerName: "Eric", bots: [GuestBot(id: "furina", name: "Furina")])
        XCTAssertEqual(one.title, "Eric stopped sharing Furina")
        let many = GuestRevokedNotice(ownerName: "Eric", bots: [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli")])
        XCTAssertEqual(many.title, "Eric stopped sharing their bots with you")
    }

    @MainActor
    func testARevokeWhileOpenShowsTheNotice() async throws {
        let clock = GuestTestClock.real()
        let store = GuestAccessStore()
        store.save(try Self.access())
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: try Self.keys("guest"))
        let app = GuestApp(store: store, mailbox: { _ in mailbox })
        app.refresh()
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { app.revokedNotice != nil }
        XCTAssertEqual(app.revokedNotice?.title, "Eric stopped sharing Furina")
        XCTAssertFalse(app.hasAccess)
    }

    /// Leave racing an owner's revoke while a replacement join landed tears down the dead old session
    /// and lets the replacement's session start, without wiping the replacement's files.
    @MainActor
    func testLeaveRacingARevokeStartsTheReplacementSession() async throws {
        let clock = GuestTestClock.real()
        let old = try Self.access()
        let store = GuestAccessStore()
        store.save(old)
        let downloadsRoot = Self.tempRoot()
        let markerDir = downloadsRoot.appendingPathComponent(old.ownerInbox, isDirectory: true)
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let marker = markerDir.appendingPathComponent("keep.bin")
        try Data([1]).write(to: marker)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: old.keys)
        mailbox.respond = { opened in opened.kind == "guest.leave" ? [("guest.revoked", .obj([:]))] : [] }
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: downloadsRoot)
        app.refresh()
        let oldSession = try XCTUnwrap(app.session(ownerInbox: old.ownerInbox))
        let replacement = GuestAccess(
            ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
            ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_replacement", laneToken: old.laneToken,
            pendingJoin: nil, sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName,
            bots: old.bots, cursor: 0, openTurns: [])
        XCTAssertTrue(store.save(replacement))
        let left = await app.leave(ownerInbox: old.ownerInbox)
        XCTAssertTrue(left)
        XCTAssertEqual(store.access(ownerInbox: old.ownerInbox)?.deviceID, "dev_replacement")
        let current = try XCTUnwrap(app.session(ownerInbox: old.ownerInbox))
        XCTAssertFalse(current === oldSession)
        XCTAssertTrue(current.isLive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNotNil(app.downloads(for: old.ownerInbox))
        current.stop()
    }

    /// Cold reset: the store is unreadable at launch (no records in memory) but old staged copies and
    /// downloads remain on disk; Reset wipes them so a replacement join for the same owner starts clean.
    @MainActor
    func testColdResetWipesOldStagedCopiesBeforeAReplacementJoin() async throws {
        let uploadsRoot = Self.tempRoot()
        let downloadsRoot = Self.tempRoot()
        let old = try Self.access()
        // GuestUploads holds its session weakly. Keep the old owner alive through the async copy.
        let uploadOwner = GuestFakeUploadOwner()
        let oldUploads = GuestUploads(owner: old.ownerInbox, root: uploadsRoot, session: uploadOwner, draft: "chat:c_1")
        _ = try await oldUploads.stage(try Self.sampleFile(10), name: "a.png")
        withExtendedLifetime(uploadOwner) {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: uploadsRoot.appendingPathComponent(old.ownerInbox).path))
        let markerDir = downloadsRoot.appendingPathComponent(old.ownerInbox, isDirectory: true)
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let marker = markerDir.appendingPathComponent("keep.bin")
        try Data([1]).write(to: marker)
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(InMemoryKeychainBackend()) }
        XCTAssertTrue(KeychainHelper.saveGuestAccess(try JSONEncoder().encode([old])))
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let store = GuestAccessStore()
        XCTAssertTrue(store.unreadable)
        XCTAssertTrue(store.all.isEmpty)
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: downloadsRoot, uploadsRoot: uploadsRoot)
        let model = GuestJoinModel(app: app, deviceName: "iPhone", now: { clock.now })
        model.read(try Self.inviteURL())
        await model.join()
        XCTAssertTrue(model.storeUnreadable)
        backend.unreadableAccounts = []
        XCTAssertTrue(model.resetGuestAccess())
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploadsRoot.appendingPathComponent(old.ownerInbox).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        mailbox.respond = Self.welcome
        await model.join()
        guard case .joined(let access) = model.phase else { return XCTFail("\(model.phase)") }
        let session = try XCTUnwrap(app.session(ownerInbox: access.ownerInbox))
        defer { session.stop() }
        let replacement = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                         uploadsRoot: uploadsRoot, now: { clock.now })
        XCTAssertTrue(replacement.uploads.items.isEmpty)
    }

    /// A revoked old session's notice and cleanup are skipped when a replacement sign-in exists.
    @MainActor
    func testAReplacementSignInKeepsItsFilesOutOfAnOldRevoke() async throws {
        let clock = GuestTestClock.real()
        let old = try Self.access()
        let store = GuestAccessStore()
        store.save(old)
        let downloadsRoot = Self.tempRoot()
        let markerDir = downloadsRoot.appendingPathComponent(old.ownerInbox, isDirectory: true)
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let marker = markerDir.appendingPathComponent("keep.bin")
        try Data([1]).write(to: marker)
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: old.keys)
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: downloadsRoot)
        app.refresh()
        let oldSession = try XCTUnwrap(app.session(ownerInbox: old.ownerInbox))
        let replacement = GuestAccess(
            ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
            ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_replacement", laneToken: old.laneToken,
            pendingJoin: nil, sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName,
            bots: old.bots, cursor: 0, openTurns: [])
        XCTAssertTrue(store.save(replacement))
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { oldSession.revoked }
        XCTAssertNil(app.revokedNotice)
        XCTAssertEqual(store.access(ownerInbox: old.ownerInbox)?.deviceID, "dev_replacement")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        oldSession.stop()
        app.session(ownerInbox: old.ownerInbox)?.stop()
    }

    /// A file row's wait handle: a second tap waits on the first, and a cancelled wait never clears a newer one.
    func testAFileRowsWaitHandleSurvivesCancellation() {
        XCTAssertTrue(GuestFileRow.startsWait(nil))
        let running = Task<Void, Never> {}
        XCTAssertFalse(GuestFileRow.startsWait(running))
        running.cancel()
        XCTAssertTrue(GuestFileRow.startsWait(running))
        XCTAssertFalse(GuestFileRow.shouldClearOpening(cancelled: true))
        XCTAssertTrue(GuestFileRow.shouldClearOpening(cancelled: false))
    }

    @MainActor
    func testSharedWithYouRowOnlyWithAccess() throws {
        let app = GuestApp(store: GuestAccessStore(), mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: GuestTestClock()) })
        XCTAssertFalse(app.hasAccess)
        app.store.save(try Self.access())
        XCTAssertTrue(app.hasAccess)
        XCTAssertEqual(GuestSettingsView.botsLine(try Self.access()), "Furina")
        XCTAssertEqual(GuestSettingsView.leaveTitle("Eric"), "Leave Eric's bots")
        XCTAssertEqual(GuestSettingsView.cancelJoinTitle("Eric"), "Cancel joining Eric's bots")
        XCTAssertEqual(GuestSettingsView.cancelJoinQuestion("Eric"), "Cancel joining Eric's bots?")
        app.sessions.values.forEach { $0.stop() }
    }
}
