//
//  GuestAccessTests+EntryPoints.swift
//  ConduitTests
//
//  Guest access stage 5: "Ask Furina in Conduit" (GuestApp.ask) and the
//  share sheet's drafts for a shared bot (GuestApp.openShared), over the
//  real sealed lane and a fake owner's mailbox.
//

import ImageIO
import UIKit
import XCTest
@testable import Conduit

extension GuestAccessTests {
    private struct Entry {
        let app: GuestApp
        let mailbox: GuestFakeOwnerMailbox
        let session: GuestSession
        let inbox: ShareDraftInbox
        let defaults: UserDefaults
        let owner: String

        /// Furina as this device has her now: the owner's bot, and this sharing of it.
        @MainActor var furina: ShareDraftGuest { ShareDraftGuest(owner: owner, bot: "furina", share: session.share(of: "furina")) }
        var sends: [GuestJSON] { mailbox.bodies("guest.send") }
    }

    /// The guest app joined to one owner who shares Furina.
    @MainActor
    private func entry(features: [String]? = ["files"],
                       respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] }) throws -> Entry {
        var access = try Self.access()
        access.featureList = features
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(access))
        // GuestApp's sessions read the real clock.
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: .real(), guest: access.keys)
        mailbox.respond = respond
        let defaults = makeScratchDefaults("GuestEntryPoints")
        let root = Self.tempRoot()
        let inbox = ShareDraftInbox(directory: root.appendingPathComponent("ShareInbox"))
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: root.appendingPathComponent("downloads"),
                           uploadsRoot: root.appendingPathComponent("uploads"), shareDefaults: defaults, shareInbox: inbox)
        app.refresh()
        let session = try XCTUnwrap(app.session(ownerInbox: access.ownerInbox))
        addTeardownBlock { @MainActor in
            for session in app.sessions.values { session.stop() }
            try? FileManager.default.removeItem(at: root)
        }
        return Entry(app: app, mailbox: mailbox, session: session, inbox: inbox, defaults: defaults, owner: access.ownerInbox)
    }

    /// A call started away from the guest's home gets the exact sharing it named, or nothing: never another bot.
    @MainActor
    func testCallChatIsForTheExactSharingOrNothing() async throws {
        let e = try entry()
        XCTAssertTrue(e.session.update { access in
            access.bots = [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "nahida", name: "Nahida")]
            access.botShares = ["furina": "s1", "nahida": "s2"]
        })
        let furina = e.furina
        let chat = try XCTUnwrap(e.app.callChat(furina))
        XCTAssertEqual(chat.bot.id, "furina")
        XCTAssertTrue(chat.session === e.session)
        XCTAssertNil(chat.waitingPrompt)
        // A message on its way in the bot's new chat, which has no name yet, isn't the call's.
        let typed = GuestChatModel(session: e.session, bot: chat.bot, chat: nil)
        let sending = Task { await typed.send("Typed elsewhere") }
        defer { sending.cancel() }
        for _ in 0..<300 where typed.turns.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(typed.turns.count, 1)
        XCTAssertTrue(chat.turns.isEmpty)
        XCTAssertNil(chat.runningTurn)
        XCTAssertNil(e.app.callChat(ShareDraftGuest(owner: "someone-else", bot: "furina", share: "s1")))
        XCTAssertNil(e.app.callChat(ShareDraftGuest(owner: e.owner, bot: "mei", share: "s1")))
        // Shared again since: what named the old sharing doesn't open the new one.
        XCTAssertTrue(e.session.update { $0.botShares = ["furina": "s3", "nahida": "s2"] })
        XCTAssertNil(e.app.callChat(furina))
        XCTAssertNotNil(e.app.callChat(e.furina))
        // Taken back, with another bot still shared.
        let again = e.furina
        XCTAssertTrue(e.session.update { $0.bots = [GuestBot(id: "nahida", name: "Nahida")] })
        XCTAssertNil(e.app.callChat(again))
    }

    /// An owner who takes the turn and answers it.
    private static func answers(_ text: String) -> (RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_siri")]))
                + [("guest.done", .obj(["turn": turn, "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string(text), "usage": .obj([:])]))]
        }
    }

    private static func refuses(_ code: String) -> (RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        { opened in
            guard opened.kind == "guest.send" else { return [] }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
        }
    }

    private static func roster(_ opened: RoomEnvelope.Opened, _ bots: [String]) -> [(String, GuestJSON)] {
        guard opened.kind == "guest.bots" else { return [] }
        return ok(opened, .obj(["bots": .array(bots.map { .obj(["id": .string($0), "name": .string($0.capitalized)]) }),
                                "features": .array([.string("files")])]))
    }

    /// The owner takes Furina back, then shares her again.
    @MainActor
    private func shareAgain(_ e: Entry) async {
        let respond = e.mailbox.respond
        e.mailbox.respond = { Self.roster($0, ["mei"]) }
        await e.session.refreshBots()
        e.mailbox.respond = { Self.roster($0, ["mei", "furina"]) }
        await e.session.refreshBots()
        e.mailbox.respond = { $0.kind == "guest.bots" ? Self.roster($0, ["mei", "furina"]) : respond($0) }
        XCTAssertEqual(e.session.access.bots.map(\.id), ["mei", "furina"])
    }

    @MainActor
    private func uploadsKept(_ e: Entry) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: e.app.uploadsRoot.appendingPathComponent(e.owner).path)) ?? []
    }

    private func soon(_ seconds: TimeInterval = 5) -> Date { Date().addingTimeInterval(seconds) }

    @discardableResult
    private func share(_ guest: ShareDraftGuest, to inbox: ShareDraftInbox, text: String = "Look: https://example.com/menu",
                       files: [(name: String, data: Data)] = []) throws -> ShareDraftPending {
        let staging = try inbox.beginStaging()
        var attachments: [ShareDraftAttachment] = []
        for (index, file) in files.enumerated() {
            let stored = ShareDraftNames.storedName(ordinal: index + 1, pathExtension: (file.name as NSString).pathExtension)
            try file.data.write(to: staging.url.appendingPathComponent(stored))
            attachments.append(ShareDraftAttachment(storedName: stored, displayName: file.name, typeIdentifier: nil, byteCount: Int64(file.data.count)))
        }
        let envelope = ShareDraftEnvelope(createdAt: Date(), workspace: nil, target: .newChat, text: text, attachments: attachments, guest: guest)
        try inbox.commit(envelope, from: staging)
        return try XCTUnwrap(inbox.pending(id: envelope.id))
    }

    // MARK: - Siri

    @MainActor
    func testAskingASharedBotSendsOnceInANewChatAndGivesItsReply() async throws {
        let e = try entry(respond: Self.answers("Tea at four."))
        let asked = try await e.app.ask(e.furina, text: "When is tea?", waitsForAnswer: true, deadline: soon())
        XCTAssertEqual(asked.outcome, .answered("Tea at four."))
        XCTAssertEqual(asked.outcome.text(bot: asked.bot), "Tea at four.")
        XCTAssertEqual(e.sends.count, 1)
        let body = try XCTUnwrap(e.sends.first)
        XCTAssertEqual(body["chat"]?.string, "new")
        XCTAssertEqual(body["bot"]?.string, "furina")
        XCTAssertEqual(body["text"]?.string, "When is tea?")
    }

    @MainActor
    func testAskingWithoutWaitingEndsOnceTheOwnerHasIt() async throws {
        let e = try entry(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_siri")]))
        })
        let sent = try await e.app.ask(e.furina, text: "Remind Eric", waitsForAnswer: false, deadline: soon())
        XCTAssertEqual(sent.outcome, .sent)
        let waiting = try await e.app.ask(e.furina, text: "And the cake", waitsForAnswer: true, deadline: soon(0.5))
        XCTAssertEqual(waiting.outcome, .stillWorking)
    }

    /// No word from the owner isn't a failure to try again: the one turn is kept and asked after.
    @MainActor
    func testAnUnconfirmedAskIsKeptAsOneTurn() async throws {
        let e = try entry()
        let asked = try await e.app.ask(e.furina, text: "Hello?", waitsForAnswer: true, deadline: soon(0.5))
        XCTAssertEqual(asked.outcome, .unconfirmed)
        XCTAssertEqual(e.sends.count, 1)
        XCTAssertEqual(e.session.access.openTurns.map(\.text), ["Hello?"])
    }

    /// iOS or the user ending the run never stops its send halfway.
    @MainActor
    func testAStoppedAskKeepsItsTurn() async throws {
        let e = try entry()
        let run = Task { @MainActor in
            try await e.app.ask(e.furina, text: "Hello?", waitsForAnswer: true, deadline: soon(30))
        }
        try await waitUntil { e.sends.count == 1 }
        run.cancel()
        let result = await run.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(e.session.access.openTurns.map(\.text), ["Hello?"])
        XCTAssertEqual(e.sends.count, 1)
    }

    @MainActor
    func testAskingSaysWhyTheOwnerRefused() async throws {
        let e = try entry(respond: Self.refuses("cap_reached"))
        do {
            _ = try await e.app.ask(e.furina, text: "One more", waitsForAnswer: true, deadline: soon())
            XCTFail("sent")
        } catch let error as ShortcutSendError {
            XCTAssertEqual(error.message, GuestChatModel.refusal("cap_reached", bot: "Furina"))
        }
        XCTAssertTrue(e.session.access.openTurns.isEmpty)
        XCTAssertEqual(e.sends.count, 1)
    }

    /// A bot no longer shared gets nothing, and neither does another in its place.
    @MainActor
    func testAskingABotNoLongerSharedSendsNothing() async throws {
        let e = try entry(respond: Self.answers("Hi"))
        for guest in [ShareDraftGuest(owner: e.owner, bot: "nahida"), ShareDraftGuest(owner: "someone-else", bot: "furina")] {
            do {
                _ = try await e.app.ask(guest, text: "Hello", waitsForAnswer: true, deadline: soon())
                XCTFail("sent")
            } catch let error as ShortcutSendError {
                XCTAssertEqual(error.message, GuestChatModel.refusal("stale_bot", bot: ""))
            }
        }
        XCTAssertTrue(e.mailbox.kinds.isEmpty)
    }

    /// An approval or a question is answered in the chat, never by Siri.
    @MainActor
    func testAskingStopsAtAQuestion() async throws {
        let e = try entry(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_siri")])) + [("guest.prompt", .obj([
                "turn": turn, "n": .int(0), "prompt": .string("p1"), "kind": .string("approval"),
                "text": .string("Send the email?"), "choices": .array([.string("once"), .string("deny")]),
            ]))]
        })
        let asked = try await e.app.ask(e.furina, text: "Email Mei", waitsForAnswer: true, deadline: soon())
        XCTAssertEqual(asked.outcome, .needsInput)
        XCTAssertFalse(e.mailbox.kinds.contains("guest.answer"))
    }

    /// Picked before the owner took Furina back and shared her again: that run says so. The next one, with
    /// words said now, reaches her.
    @MainActor
    func testAskingIsHeldToOneSharing() async throws {
        let e = try entry(respond: Self.answers("Hi"))
        let before = e.furina
        await shareAgain(e)
        XCTAssertNotEqual(e.furina, before)
        do {
            _ = try await e.app.ask(before, text: "Hello", waitsForAnswer: true, deadline: soon())
            XCTFail("sent")
        } catch let error as ShortcutSendError {
            XCTAssertEqual(error.message, GuestChatModel.refusal("stale_bot", bot: ""))
        }
        XCTAssertTrue(e.sends.isEmpty)
        // A saved shortcut finds the bot as she's shared now.
        let listed = SharedBotCatalog.entities(GuestShareTargets.read(from: e.defaults))
        let picked = try XCTUnwrap(SharedBotCatalog.entity(id: e.owner + "|furina", in: listed))
        let asked = try await e.app.ask(picked.guest, text: "Hello", waitsForAnswer: true, deadline: soon())
        XCTAssertEqual(asked.outcome, .answered("Hi"))
    }

    /// A message the owner never got isn't sent again by itself once the bot is shared again.
    @MainActor
    func testAnUnconfirmedAskIsNotResentUnderALaterSharing() async throws {
        for again in [false, true] {
            let e = try entry()
            _ = try await e.app.ask(e.furina, text: "Hello?", waitsForAnswer: false, deadline: soon(0.3))
            let turn = try XCTUnwrap(e.session.access.openTurns.first?.turn)
            if again { await shareAgain(e) }
            e.mailbox.respond = { opened in
                guard opened.kind == "guest.sync" else { return [] }
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unknown")]))]
            }
            e.session.sync(turn: turn, after: -1)
            if again {
                try await waitUntil { e.session.transcripts[turn]?.state == .failed(code: "not_sent", tools: nil) }
                XCTAssertEqual(e.sends.count, 1)
            } else {
                try await waitUntil { e.sends.count == 2 }
                XCTAssertEqual(e.sends.last?["turn"]?.string, turn)
            }
            e.session.stop()
        }
    }

    /// Revoked while it waits: no promise of an answer in a chat that can't be opened.
    @MainActor
    func testARevokeEndsAnAsk() async throws {
        let e = try entry(respond: { opened in
            guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_siri")]))
        })
        let run = Task { @MainActor in
            try await e.app.ask(e.furina, text: "Hello?", waitsForAnswer: true, deadline: soon(30))
        }
        try await waitUntil { !e.session.acceptedTurns.isEmpty }
        try e.mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        let result = await run.result
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual(($0 as? ShortcutSendError)?.message, GuestChatModel.refusal("revoked", bot: "Furina"))
        }
    }

    @MainActor
    func testSiriTellsBotsOfTheSameNameApart() {
        func target(_ owner: String, _ name: String, _ bot: String, _ botName: String) -> SharedBotListing {
            SharedBotListing(guest: ShareDraftGuest(owner: owner, bot: bot), ownerName: name, botName: botName)
        }
        let eric = target("inbox-eric", "Eric", "furina", "Furina"), ana = target("inbox-ana", "Ana", "f|2", "furina ")
        let mei = target("inbox-eric", "Eric", "mei", "Mei")
        XCTAssertEqual(SharedBotCatalog.entities([eric, mei]).map(\.name), ["Furina", "Mei"])
        XCTAssertEqual(SharedBotCatalog.entities([eric, ana, mei]).map(\.name), ["Furina · Eric", "furina  · Ana", "Mei"])
        // One's own chat with a bot called the same.
        XCTAssertEqual(SharedBotCatalog.entities([eric, mei], others: ["furina"]).map(\.name), ["Furina · Eric", "Mei"])
        let listed = SharedBotCatalog.entities([eric, ana])
        XCTAssertEqual(listed.compactMap { SharedBotCatalog.entity(id: $0.id, in: listed) }, listed)
        // A saved pick that's no longer shared keeps its identity, so running it says so.
        XCTAssertEqual(SharedBotCatalog.entity(id: listed[1].id, in: [])?.guest, ana.guest)
        XCTAssertNil(SharedBotCatalog.entity(id: "furina", in: listed))
        // Two owners of one name, a chat already called that, and Send to Hermes's own phrase.
        let twin = target("inbox-eric-2", "Eric", "furina", "Furina")
        XCTAssertEqual(SharedBotCatalog.entities([eric, twin]).map(\.name), ["Furina · Eric", "Furina · Eric 2"])
        XCTAssertEqual(SharedBotCatalog.entities([eric], others: ["Furina", "Furina · Eric"]).map(\.name), ["Furina · Eric 2"])
        XCTAssertEqual(SharedBotCatalog.entities([target("inbox-eric", "Eric", "h", "Hermes")]).map(\.name), ["Hermes · Eric"])
    }

    // MARK: - The share sheet

    /// The sheet and Siri get names and ids, never a key or a token, and lose them on revoke.
    @MainActor
    func testTheShareSheetKnowsNamesOnlyAndForgetsARevokedOwner() async throws {
        let e = try entry()
        XCTAssertEqual(GuestShareTargets.read(from: e.defaults),
                       [SharedBotListing(guest: e.furina, ownerName: "Eric", botName: "Furina")])
        let raw = String(decoding: try XCTUnwrap(e.defaults.data(forKey: GuestShareTargets.key)), as: UTF8.self)
        for secret in [e.session.access.sendToken, e.session.access.laneToken, e.session.access.guestID].compactMap({ $0 }) {
            XCTAssertFalse(raw.contains(secret))
        }
        let opened = await e.app.openShared(try share(e.furina, to: e.inbox), from: e.inbox)
        XCTAssertEqual(opened, .opened)
        try share(e.furina, to: e.inbox, text: "Another")
        try e.mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { e.app.sharedChat == nil && GuestShareTargets.read(from: e.defaults).isEmpty }
        XCTAssertTrue(e.inbox.pending().isEmpty)
        XCTAssertEqual(e.app.revokedNotice?.ownerName, "Eric")
        XCTAssertNil(e.app.shareNotice, "the stopped-sharing notice says it")
    }

    /// Words and files wait in a new chat, and go once, together, when the guest taps Send.
    @MainActor
    func testASharedDraftWaitsForSendThenGoesOnce() async throws {
        let e = try entry(respond: { opened in
            switch opened.kind {
            case "guest.attach": return Self.ok(opened, .obj(["stored": .bool(true), "size": .int(5), "name": .string("menu.png")]))
            case "guest.send": return Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_shared")]))
            default: return []
            }
        })
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        let outcome = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
        XCTAssertEqual(outcome, .opened)
        let shared = try XCTUnwrap(e.app.sharedChat)
        XCTAssertEqual(e.inbox.pending().count, 1, "a quit before Send loses nothing")
        XCTAssertEqual(shared.model.boxWords, "Look: https://example.com/menu")
        XCTAssertEqual(shared.model.uploads.items.map(\.name), ["menu.png"])
        XCTAssertEqual(shared.model.notice, AppLocalization.string("Shared from another app. Review it, then send it."))
        XCTAssertFalse(e.mailbox.kinds.contains { $0 == "guest.send" || $0 == "guest.upload" }, "nothing goes by itself")
        let sent = await shared.model.send(shared.model.boxWords)
        XCTAssertTrue(sent)
        XCTAssertTrue(e.inbox.pending().isEmpty, "sent once, never offered again")
        XCTAssertEqual(e.sends.count, 1)
        let body = try XCTUnwrap(e.sends.first)
        XCTAssertEqual(body["chat"]?.string, "new")
        XCTAssertEqual(body["bot"]?.string, "furina")
        XCTAssertEqual(body["files"]?.array?.count, 1)
        XCTAssertTrue(shared.model.uploads.items.isEmpty)
        XCTAssertEqual(shared.model.chat, "c_shared")
    }

    @MainActor
    func testADraftForABotNoLongerSharedIsDroppedAndSaysSo() async throws {
        let e = try entry()
        let gone = ShareDraftGuest(owner: e.owner, bot: "nahida")
        let outcome = await e.app.openShared(try share(gone, to: e.inbox), from: e.inbox)
        XCTAssertEqual(outcome, .gone)
        XCTAssertNil(e.app.sharedChat)
        XCTAssertEqual(e.app.shareNotice?.message, GuestChatModel.refusal("stale_bot", bot: ""))
        XCTAssertFalse(e.mailbox.kinds.contains("guest.send"))
    }

    /// The owner took the bot back since the list was saved: the draft closes before anything goes.
    @MainActor
    func testABotTakenBackClosesItsSharedDraft() async throws {
        let e = try entry(respond: { opened in
            opened.kind == "guest.bots" ? Self.ok(opened, .obj(["bots": .array([]), "features": .array([.string("files")])])) : []
        })
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        _ = await e.app.openShared(draft, from: e.inbox)
        try await waitUntil { e.app.shareNotice != nil }
        XCTAssertNil(e.app.sharedChat)
        XCTAssertFalse(e.mailbox.kinds.contains("guest.upload"))
        XCTAssertEqual(uploadsKept(e), [], "its files go with the sharing")
    }

    /// Shared before the owner took Furina back and shared her again: the draft never shows, waiting or open.
    @MainActor
    func testASharedDraftNeverReappearsUnderALaterSharing() async throws {
        let e = try entry()
        let file = (name: "menu.png", data: Data("hello".utf8))
        let waiting = try share(e.furina, to: e.inbox, files: [file])
        _ = await e.app.openShared(try share(e.furina, to: e.inbox, text: "Open now", files: [file]), from: e.inbox)
        let open = try XCTUnwrap(e.app.sharedChat).model
        await shareAgain(e)
        // The open one can't send, and closes.
        let sent = await open.send("Open now")
        XCTAssertFalse(sent)
        XCTAssertTrue(open.closed)
        e.app.closeShared()
        XCTAssertNotNil(e.app.shareNotice)
        // The waiting one is dropped, not opened with her as she's shared now.
        let outcome = await e.app.openShared(waiting, from: e.inbox)
        XCTAssertEqual(outcome, .gone)
        XCTAssertNil(e.app.sharedChat)
        let bot = GuestBot(id: "furina", name: "Furina")
        let new = GuestChatModel(session: e.session, bot: bot, chat: nil, uploadsRoot: e.app.uploadsRoot)
        XCTAssertTrue(new.uploads.items.isEmpty)
        XCTAssertEqual(new.boxWords, "")
        XCTAssertTrue(new.unsent.isEmpty)
        XCTAssertEqual(uploadsKept(e), [])
        XCTAssertTrue(e.sends.isEmpty)
        // One shared to her now opens.
        let now = await e.app.openShared(try share(e.furina, to: e.inbox), from: e.inbox)
        XCTAssertEqual(now, .opened)
    }

    /// The owner takes Furina back and keeps sharing Mei: what waited for Furina goes at once and says so, Mei's stays.
    @MainActor
    func testAShareWaitingForABotTakenBackGoesWithoutBeingOpened() async throws {
        let e = try entry()
        await shareAgain(e)
        try share(e.furina, to: e.inbox)
        let mei = try share(ShareDraftGuest(owner: e.owner, bot: "mei", share: e.session.share(of: "mei")), to: e.inbox)
        e.app.refresh()
        XCTAssertEqual(e.inbox.pending().count, 2)
        XCTAssertNil(e.app.shareNotice)
        e.mailbox.respond = { Self.roster($0, ["mei"]) }
        await e.session.refreshBots()
        try await waitUntil { e.inbox.pending().count == 1 }
        XCTAssertEqual(e.inbox.pending().map(\.envelope.id), [mei.envelope.id])
        XCTAssertEqual(e.app.shareNotice?.message, GuestChatModel.refusal("stale_bot", bot: ""))
    }

    /// A photo that finishes loading after Discard isn't kept, and one loading in a share that stays is.
    @MainActor
    func testAFileThatArrivesAfterDiscardIsNotKept() async throws {
        let e = try entry()
        let draft = try share(e.furina, to: e.inbox)
        _ = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
        let model = try XCTUnwrap(e.app.sharedChat).model
        let kept = await model.stage(try Self.sampleFile(10), name: "first.png")
        XCTAssertNotNil(kept)
        let loading = try Self.sampleFile(10)
        e.app.closeShared()
        let late = await model.stage(loading, name: "late.png")
        XCTAssertNil(late)
        XCTAssertEqual(model.takeLongPaste("a file"), .refused)
        XCTAssertTrue(model.uploads.items.isEmpty)
        XCTAssertEqual(uploadsKept(e), [])
    }

    /// A saved shortcut keeps the name of a bot taken back, while its owner still shares another, and no longer.
    @MainActor
    func testASavedShortcutKeepsTheNameOfABotTakenBack() async throws {
        let e = try entry()
        await shareAgain(e)
        e.app.refresh()
        let id = e.owner + "|furina"
        e.mailbox.respond = { Self.roster($0, ["mei"]) }
        await e.session.refreshBots()
        try await waitUntil { GuestShareTargets.read(from: e.defaults).map(\.botName) == ["Mei"] }
        let gone = SharedBotCatalog.entity(id: id, in: SharedBotCatalog.entities(GuestShareTargets.read(from: e.defaults)),
                                           names: GuestShareTargets.names(from: e.defaults))
        XCTAssertEqual(gone?.name, "Furina")
        XCTAssertNil(gone?.ownerName, "it still says she isn't shared")
        XCTAssertEqual(gone?.guest.bot, "furina")
        // Nothing of the owner's is shared any more, though the phone is still their guest.
        e.mailbox.respond = { Self.roster($0, []) }
        await e.session.refreshBots()
        try await waitUntil { GuestShareTargets.names(from: e.defaults).isEmpty }
        XCTAssertTrue(e.app.hasAccess)
    }

    /// Emoji count twice in the box and once in a message: words that fit a message aren't lost with an owner who
    /// takes no files. Longer ones than a message still are, and it says so.
    @MainActor
    func testSharedEmojiThatFitAMessageAreKeptWithoutFiles() async throws {
        for (count, keeps) in [(GuestSession.maxText / 2 + 1, true), (GuestSession.maxText + 1, false)] {
            let e = try entry(features: nil)
            let emoji = String(repeating: "🍰", count: count)
            _ = await e.app.openShared(try share(e.furina, to: e.inbox, text: emoji), from: e.inbox)
            let model = try XCTUnwrap(e.app.sharedChat).model
            XCTAssertEqual(model.boxWords, keeps ? emoji : "")
            XCTAssertEqual(model.notice == AppLocalization.string("Shared from another app. Review it, then send it."), keeps)
            e.session.stop()
        }
    }

    /// A share has a draft of its own: not the bot's new chat's, nor a message Siri sent that isn't confirmed.
    @MainActor
    func testASharedDraftKeepsApartFromTheBotsNewChat() async throws {
        let e = try entry()
        _ = try await e.app.ask(e.furina, text: "Hello?", waitsForAnswer: false, deadline: soon(0.3))
        let bot = GuestBot(id: "furina", name: "Furina")
        let new = GuestChatModel(session: e.session, bot: bot, chat: nil, uploadsRoot: e.app.uploadsRoot)
        XCTAssertEqual(new.takeLongPaste("a file"), .attached)
        new.boxWords = "Half a thought"
        XCTAssertEqual(new.turns.map(\.text), ["Hello?"])
        _ = await e.app.openShared(try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))]), from: e.inbox)
        let shared = try XCTUnwrap(e.app.sharedChat).model
        XCTAssertEqual(shared.uploads.items.map(\.name), ["menu.png"])
        XCTAssertTrue(shared.turns.isEmpty)
        XCTAssertNil(shared.runningTurn)
        XCTAssertEqual(new.uploads.items.count, 1)
        XCTAssertEqual(new.boxWords, "Half a thought")
        e.app.closeShared()
        XCTAssertEqual(new.uploads.items.count, 1)
        XCTAssertEqual(new.boxWords, "Half a thought")
    }

    /// Closed while its file was going, and the owner didn't take it: the share comes back as it was.
    @MainActor
    func testAShareClosedWhileSendingComesBackWhenItsFileIsRefused() async throws {
        let e = try entry(respond: { opened in
            guard opened.kind == "guest.attach" else { return [] }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("upload_budget")]))]
        })
        e.mailbox.sendDelay = 0.2
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        _ = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
        let model = try XCTUnwrap(e.app.sharedChat).model
        let send = Task { @MainActor in await model.send("Look") }
        try await waitUntil { model.sending }
        e.app.closeShared()
        XCTAssertEqual(e.app.sharesUnderWay, [draft.envelope.id])
        let sent = await send.value
        XCTAssertFalse(sent)
        try await waitUntil { e.app.sharesUnderWay.isEmpty }
        XCTAssertTrue(e.app.sharedChat?.model === model)
        XCTAssertEqual(model.uploads.items.map(\.name), ["menu.png"])
        XCTAssertEqual(e.inbox.pending().map(\.envelope.id), [draft.envelope.id], "a quit now loses nothing either")
        XCTAssertFalse(e.mailbox.kinds.contains("guest.send"))
    }

    /// Closed while its message was going, then refused: it comes back with its words. One the owner took stays closed.
    @MainActor
    func testAShareClosedWhileSendingComesBackOnlyWhenRefused() async throws {
        for refused in [true, false] {
            let e = try entry(respond: refused ? Self.refuses("cap_reached") : Self.answers("Hi"))
            e.mailbox.sendDelay = 0.2
            let draft = try share(e.furina, to: e.inbox)
            _ = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
            let model = try XCTUnwrap(e.app.sharedChat).model
            // As the composer sends: refused words are kept for the box.
            model.boxWords = ""
            let send = Task { @MainActor in
                if !(await model.send("Look")) { model.keepUnsent("Look") }
            }
            try await waitUntil { model.sending }
            e.app.closeShared()
            await send.value
            try await waitUntil { e.app.sharesUnderWay.isEmpty }
            if refused {
                XCTAssertTrue(e.app.sharedChat?.model === model)
                XCTAssertEqual(model.unsent, ["Look"])
                XCTAssertTrue(model.hasUnsentDraft, "Done asks before it goes")
                XCTAssertEqual(model.notice, GuestChatModel.refusal("cap_reached", bot: "Furina"))
            } else {
                XCTAssertNil(e.app.sharedChat)
                XCTAssertEqual(model.chat, "c_siri")
            }
            e.session.stop()
        }
    }

    /// Words and files added beside a message the owner hasn't confirmed are asked about on Done, and
    /// throwing them away leaves that message and its own file to go.
    @MainActor
    func testWhatIsAddedAfterAnUnconfirmedShareIsAskedAbout() async throws {
        let e = try entry(respond: { opened in
            guard opened.kind == "guest.attach" else { return [] }
            return Self.ok(opened, .obj(["stored": .bool(true), "size": .int(5), "name": .string("menu.png")]))
        })
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        _ = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
        let model = try XCTUnwrap(e.app.sharedChat).model
        model.boxWords = ""
        let send = Task { @MainActor in _ = await model.send("Look") }
        try await waitUntil { !e.session.access.openTurns.isEmpty }
        XCTAssertFalse(model.hasUnsentDraft, "all of it is on its way")
        XCTAssertEqual(model.takeLongPaste("a file"), .attached)
        XCTAssertTrue(model.hasUnsentDraft)
        model.discardDraft()
        XCTAssertEqual(model.uploads.items.map(\.name), ["menu.png"])
        model.boxWords = "And this"
        XCTAssertTrue(model.hasUnsentDraft)
        model.discardDraft()
        XCTAssertFalse(model.hasUnsentDraft)
        XCTAssertEqual(e.session.access.openTurns.map(\.text), ["Look"])
        e.session.stop()
        await send.value
    }

    /// Opened again after a quit cut it short: its files are there once.
    @MainActor
    func testASharedDraftOpenedAgainHoldsItsFilesOnce() async throws {
        let e = try entry()
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        _ = await e.app.openShared(draft, from: e.inbox)
        e.app.sharedChat = nil
        _ = await e.app.openShared(draft, from: e.inbox)
        XCTAssertEqual(try XCTUnwrap(e.app.sharedChat).model.uploads.items.map(\.name), ["menu.png"])
        XCTAssertEqual(uploadsKept(e).count, 1)
    }

    /// Closed unsent (the sheet asks first): it goes, files and all.
    @MainActor
    func testClosingAnUnsentSharedDraftThrowsItAway() async throws {
        let e = try entry()
        let draft = try share(e.furina, to: e.inbox, files: [("menu.png", Data("hello".utf8))])
        _ = await e.app.openShared(draft, from: e.inbox) { e.inbox.remove(id: draft.envelope.id) }
        let shared = try XCTUnwrap(e.app.sharedChat)
        XCTAssertTrue(shared.model.hasUnsentDraft)
        e.app.closeShared()
        XCTAssertNil(e.app.sharedChat)
        XCTAssertNil(e.app.shareNotice)
        XCTAssertTrue(e.inbox.pending().isEmpty)
        XCTAssertEqual(uploadsKept(e), [])
        XCTAssertTrue(e.sends.isEmpty)
    }

    @MainActor
    func testSharedFilesAndLongTextKeepTheGuestsLimits() async throws {
        // An owner whose plugin takes no files.
        let older = try entry(features: nil)
        _ = await older.app.openShared(try share(older.furina, to: older.inbox, files: [("menu.png", Data("hello".utf8))]), from: older.inbox)
        let plain = try XCTUnwrap(older.app.sharedChat)
        XCTAssertTrue(plain.model.uploads.items.isEmpty)
        XCTAssertEqual(plain.model.boxWords, "Look: https://example.com/menu")
        XCTAssertEqual(plain.model.notice?.hasPrefix("Eric"), true)
        // One that does: a picture the model can't read goes as JPEG, and text past a message's length as a file.
        let e = try entry()
        let tiff = try XCTUnwrap(Self.tiff())
        let long = String(repeating: "a", count: GuestSession.maxText + 1)
        _ = await e.app.openShared(try share(e.furina, to: e.inbox, text: long, files: [("Scan.tiff", tiff)]), from: e.inbox)
        let shared = try XCTUnwrap(e.app.sharedChat)
        XCTAssertEqual(shared.model.boxWords, "")
        XCTAssertEqual(shared.model.uploads.items.first?.name, "Scan.jpg")
        XCTAssertEqual(shared.model.uploads.items.count, 2)
        XCTAssertTrue(PastedText.isPastedText(try XCTUnwrap(shared.model.uploads.items.last?.name)))
    }

    private static func tiff() -> Data? {
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let data = NSMutableData()
        guard let cgImage = picture.cgImage,
              let target = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, cgImage, nil)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }
}
