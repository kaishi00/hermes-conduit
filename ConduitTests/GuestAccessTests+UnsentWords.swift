//
//  GuestAccessTests+UnsentWords.swift
//  ConduitTests
//
//  A guest's refused message is never lost, never lands on the next one and
//  never goes by itself (issue 5402). The composer is the real one, over a
//  fake owner's mailbox. The desktop's test/guestDrafts.test.ts runs the same
//  cases. The field's height in a long draft is at the end.
//

import SwiftUI
import UIKit
import XCTest
@testable import Conduit

extension GuestAccessTests {
    /// An owner who is busy: every send is refused.
    private static func busy(_ opened: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        guard opened.kind == "guest.send" else { return [] }
        return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
    }

    @MainActor
    private func openBox(_ model: GuestChatModel, draft: String, showing: String? = nil) async throws -> (ReturnKeyTextView, GuestPasteBox) {
        let (view, box) = try await guestBox(model, draft: draft, showing: showing)
        return (try XCTUnwrap(view as? ReturnKeyTextView), box)
    }

    @MainActor
    func testRefusedWordsGoBackInAnEmptyBox() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        mailbox.respond = Self.busy
        let (field, box) = try await openBox(model, draft: "First message")
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        XCTAssertEqual(box.draft, "")
        // The refusal first: the field still shows the words until the screen catches up with the send.
        try await waitUntil(timeout: 20) { model.notice != nil && !model.sending }
        try await waitUntil(timeout: 20) { field.text == "First message" && box.draft == "First message" }
        XCTAssertTrue(model.unsent.isEmpty)
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 1)
    }

    /// The next message was begun while the send was on its way: it, its cursor and what's sent stay the guest's.
    @MainActor
    func testRefusedWordsWaitBesideTheNextDraft() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        mailbox.respond = Self.busy
        let (field, box) = try await openBox(model, draft: "First message")
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        field.text = ""
        field.insertText("Next one")
        field.selectedRange = NSRange(location: 4, length: 0)
        try await waitUntil(timeout: 20) { !model.unsent.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(field.text, "Next one")
        XCTAssertEqual(box.draft, "Next one")
        XCTAssertEqual(field.selectedRange, NSRange(location: 4, length: 0))
        XCTAssertEqual(model.unsent, ["First message"])

        // Sent again as it is: only the newer words go, and the refused ones still wait.
        mailbox.respond = Self.acceptOnly
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        try await waitUntil(timeout: 20) { mailbox.kinds.filter { $0 == "guest.send" }.count == 2 && !model.sending }
        XCTAssertEqual(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body["text"]?.string, "Next one")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(box.draft, "")
        XCTAssertEqual(model.unsent, ["First message"])

        // One more refused joins them; Put back takes them out once.
        field.insertText("Third")
        model.keepUnsent("Second message")
        XCTAssertEqual(model.unsent, ["First message", "Second message"])
        XCTAssertEqual(model.takeUnsent(), "First message\n\nSecond message")
        XCTAssertNil(model.takeUnsent())
        XCTAssertEqual(GuestSession.joined("", "First message"), "First message")
        XCTAssertEqual(GuestSession.joined("Next one", "First message"), "Next one\n\nFirst message")
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 2)
    }

    /// The chat was closed before the refusal came: opened again, its box has the words; another chat's hasn't.
    @MainActor
    func testWordsRefusedAfterTheChatClosedAreInItsBoxNextTime() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        mailbox.respond = Self.busy
        let (field, box) = try await openBox(model, draft: "First message")
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        field.window?.rootViewController = nil
        try await waitUntil(timeout: 20) { !model.unsent.isEmpty }
        XCTAssertEqual(box.draft, "")

        let other = GuestChatModel(session: session, bot: model.bot, chat: "c_2", uploadsRoot: Self.tempRoot())
        XCTAssertTrue(other.unsent.isEmpty)
        let again = GuestChatModel(session: session, bot: model.bot, chat: "c_1", uploadsRoot: Self.tempRoot())
        let (_, opened) = try await openBox(again, draft: "", showing: "First message")
        XCTAssertEqual(opened.draft, "First message")
        XCTAssertTrue(again.unsent.isEmpty)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.send" }.count, 1)
    }

    @MainActor
    func testRefusedWordsFollowANewChatToItsID() async throws {
        let (_, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil, uploadsRoot: Self.tempRoot())
        model.keepUnsent("First message")
        mailbox.respond = { opened in
            opened.kind == "guest.send" ? Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_9")])) : []
        }
        let sent = await model.send("Next one")
        XCTAssertTrue(sent)
        XCTAssertEqual(model.chat, "c_9")
        XCTAssertEqual(model.unsent, ["First message"])
        XCTAssertEqual(session.unsent.count, 1)
    }

    /// Words typed and not sent are in the box when the chat is opened again; words that went aren't.
    @MainActor
    func testTheBoxsWordsAreThereWhenTheChatOpensAgain() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        let reopened = { GuestChatModel(session: session, bot: model.bot, chat: "c_1", uploadsRoot: Self.tempRoot()) }
        let (field, _) = try await openBox(model, draft: "")
        field.insertText("Half a thought")
        try await waitUntil(timeout: 20) { model.boxWords == "Half a thought" }
        field.window?.rootViewController = nil
        let (again, _) = try await openBox(reopened(), draft: "", showing: "Half a thought")
        XCTAssertEqual(again.onSubmitFromReturn?(), true)
        // Closed in the same moment: nothing is left to be sent twice.
        again.window?.rootViewController = nil
        XCTAssertEqual(reopened().boxWords, "")
        try await waitUntil(timeout: 20) { mailbox.kinds.contains("guest.send") }
        let (last, _) = try await openBox(reopened(), draft: "")
        XCTAssertEqual(last.text, "")
    }

    /// Put back while a word is half typed (Japanese, Chinese): it's taken as it stands, nothing is replaced later.
    @MainActor
    func testAHalfTypedWordIsSettledBeforeWordsAreAdded() async throws {
        let (model, session, _) = try chatFixture(features: nil)
        defer { session.stop() }
        let (field, box) = try await openBox(model, draft: "")
        field.insertText("Next ")
        field.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertNotNil(field.markedTextRange)
        let ref = ReturnKeyFieldRef()
        ref.view = field
        XCTAssertEqual(ref.settledText(), "Next かん")
        XCTAssertNil(field.markedTextRange)
        box.draft = GuestSession.joined("Next かん", "First message")
        try await waitUntil(timeout: 20) { field.text == "Next かん\n\nFirst message" }
    }

    /// A call's first words name its chat; what waits in the bot's new chat stays there.
    @MainActor
    func testACallLeavesTheNewChatsDraftAlone() async throws {
        let root = Self.tempRoot()
        let (_, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        let bot = GuestBot(id: "furina", name: "Furina")
        let new = GuestChatModel(session: session, bot: bot, chat: nil, uploadsRoot: root)
        XCTAssertEqual(new.takeLongPaste("a file"), .attached)
        new.keepUnsent("First message")
        new.boxWords = "Next one"
        let call = GuestChatModel(session: session, bot: bot, chat: nil, classic: true, uploadsRoot: root)
        mailbox.respond = { opened in
            opened.kind == "guest.send" ? Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_9")])) : []
        }
        let sent = await call.send("Said aloud")
        XCTAssertTrue(sent)
        XCTAssertEqual(call.chat, "c_9")
        XCTAssertTrue(call.uploads.items.isEmpty)
        XCTAssertTrue(call.unsent.isEmpty)
        XCTAssertEqual(call.boxWords, "")
        // The one closed gets its id late: the new chat opened since keeps what's in its box.
        let again = GuestChatModel(session: session, bot: bot, chat: nil, uploadsRoot: root)
        let late = await new.send(text: "Sent before it closed", uploads: [], voice: nil)
        XCTAssertTrue(late)
        XCTAssertEqual(new.chat, "c_9")
        XCTAssertEqual(again.uploads.items.count, 1)
        XCTAssertEqual(again.unsent, ["First message"])
        XCTAssertEqual(again.boxWords, "Next one")
    }

    /// The owner stops sharing a bot, then everything: what waited for it goes, and stays gone.
    @MainActor
    func testUnsentWordsAndFilesGoWithTheirBotsSharing() async throws {
        let root = Self.tempRoot()
        let (furina, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        let shares: ([String]) -> Void = { ids in
            mailbox.respond = { opened in
                opened.kind == "guest.bots" ? Self.ok(opened, .obj(["bots": .array(ids.map { .obj(["id": .string($0), "name": .string($0)]) }),
                                                                             "features": .array([.string("files")])])) : []
            }
        }
        shares(["furina", "zhongli"])
        await session.refreshBots()
        XCTAssertNil(session.share(of: "furina"), "shared since the join")
        let other = try XCTUnwrap(session.share(of: "zhongli"))
        let zhongli = GuestChatModel(session: session, bot: GuestBot(id: "zhongli", name: "Zhongli"), chat: "c_2", uploadsRoot: root)
        for model in [furina, zhongli] {
            XCTAssertEqual(model.takeLongPaste("words for \(model.bot.id)"), .attached)
            model.keepUnsent("said to \(model.bot.id)")
            model.boxWords = "typed to \(model.bot.id)"
        }
        // A copy from before files noted their bot.
        let inbox = session.access.ownerInbox
        let old = GuestUploads(owner: inbox, root: root, session: session, draft: "chat:c_1")
        try old.stagePaste("from an older version")
        shares(["zhongli"])
        await session.refreshBots()
        XCTAssertEqual(session.access.bots.map(\.id), ["zhongli"])
        XCTAssertTrue(furina.uploads.items.isEmpty)
        XCTAssertTrue(furina.unsent.isEmpty)
        XCTAssertEqual(furina.boxWords, "")
        XCTAssertEqual(zhongli.uploads.items.count, 1)
        XCTAssertEqual(zhongli.unsent, ["said to zhongli"])
        XCTAssertEqual(zhongli.boxWords, "typed to zhongli")
        // What was still on its way when it ended: a refusal, a file.
        furina.keepUnsent("refused late")
        XCTAssertTrue(furina.unsent.isEmpty)
        XCTAssertEqual(furina.takeLongPaste("copied late"), .refused)
        await furina.tick()
        XCTAssertTrue(furina.closed)
        await zhongli.tick()
        XCTAssertFalse(zhongli.closed)
        // Shared again: nothing from before.
        shares(["furina", "zhongli"])
        await session.refreshBots()
        let share = try XCTUnwrap(session.share(of: "furina"))
        XCTAssertEqual(session.share(of: "zhongli"), other)
        let again = GuestChatModel(session: session, bot: furina.bot, chat: "c_1", uploadsRoot: root)
        XCTAssertTrue(again.uploads.items.isEmpty)
        XCTAssertTrue(again.unsent.isEmpty)
        XCTAssertEqual(again.boxWords, "")
        // The new sharing keeps its own over a relaunch, and only its own.
        XCTAssertEqual(again.takeLongPaste("picked now"), .attached)
        let owner = GuestFakeUploadOwner()
        let kept = again.uploads.items.map(\.id)
        XCTAssertEqual(GuestUploads(owner: inbox, root: root, session: owner, draft: "chat:c_1", bot: "furina", share: share).items.map(\.id), kept)
        XCTAssertTrue(GuestUploads(owner: inbox, root: root, session: owner, draft: "chat:c_1", bot: "furina", share: "another").items.isEmpty)
        XCTAssertEqual(GuestUploads(owner: inbox, root: root, session: owner, draft: "chat:c_2", bot: "zhongli", share: other).items.count, 1)

        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil(timeout: 20) { session.revoked }
        XCTAssertTrue(session.unsent.isEmpty)
        zhongli.keepUnsent("late")
        XCTAssertTrue(session.unsent.isEmpty)
    }

    /// Someone signs in again as the same guest before the old session is stopped: a late list to the
    /// old one, without a bot the new one has, deletes none of the new one's files.
    @MainActor
    func testAnEarlierSignInsListLeavesTheNewOnesFiles() async throws {
        let root = Self.tempRoot()
        let (session, mailbox, store, _) = try sessionFixture()
        defer { session.stop() }
        session.start()
        let old = session.access
        // The folder this session knows, as an open chat of it does.
        _ = GuestChatModel(session: session, bot: old.bots[0], chat: "c_1", uploadsRoot: root)
        let new = GuestAccess(ownerInbox: old.ownerInbox, ownerName: old.ownerName, mailbox: old.mailbox, ownerSign: old.ownerSign,
                              ownerSeal: old.ownerSeal, keys: old.keys, deviceID: "dev_replacement", laneToken: old.laneToken, pendingJoin: nil,
                              sendToken: old.sendToken, guestID: old.guestID, guestName: old.guestName, bots: old.bots, cursor: 0, openTurns: [])
        XCTAssertTrue(store.save(new))
        let owner = GuestFakeUploadOwner()
        let picked = GuestUploads(owner: old.ownerInbox, root: root, session: owner, draft: "chat:c_2", bot: "furina", share: "new")
        try picked.stagePaste("picked under the new sign-in")
        mailbox.respond = { opened in
            opened.kind == "guest.bots" ? Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("zhongli"), "name": .string("Zhongli")])])])) : []
        }
        await session.refreshBots()
        XCTAssertTrue(mailbox.kinds.contains("guest.bots"))
        XCTAssertEqual(GuestUploads(owner: old.ownerInbox, root: root, session: owner, draft: "chat:c_2", bot: "furina", share: "new").items.count, 1)
        XCTAssertEqual(store.access(ownerInbox: old.ownerInbox)?.bots.map(\.id), ["furina"])
    }

    /// Typing on in one paragraph past the field's lines: it scrolls, and the cursor comes into view with
    /// each key. A stack asks for the field's height at no width limit too, where a paragraph is one line.
    @MainActor
    func testTheCursorStaysInViewInOneLongParagraph() async throws {
        let (model, session, _) = try chatFixture(features: nil)
        defer { session.stop() }
        let (field, box) = try await openBox(model, draft: "")
        func caretInView() -> Bool {
            guard let end = field.selectedTextRange?.end else { return false }
            let caret = field.caretRect(for: end)
            // Until the field is laid out with a new line, UIKit gives a cursor one point tall at its top.
            return caret.height > 10 && caret.minY >= field.contentOffset.y - 1 && caret.maxY <= field.contentOffset.y + field.bounds.height + 1
        }
        // Word by word over the sixth line and on.
        for word in 1...70 {
            field.insertText("lorem ipsum ")
            try await waitUntil(timeout: 20) { box.draft.count == word * 12 }
            // UIKit scrolls to a new line over a moment: in view once it's there, not one word later.
            try await waitUntil(timeout: 3) { caretInView() }
        }
        try await waitUntil(timeout: 3) { field.isScrollEnabled && caretInView() }
        for length in [2_000, 30_000] {
            box.draft = String(String(repeating: "lorem ipsum dolor ", count: length / 18 + 1).prefix(length))
            try await waitUntil(timeout: 20) { field.text == box.draft && field.isScrollEnabled && caretInView() }
            for _ in 0..<5 {
                field.insertText("a")
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(field.isScrollEnabled)
                try await waitUntil(timeout: 3) { caretInView() }
            }
        }
        // Short again: it stops scrolling, at its start.
        box.draft = "One line"
        try await waitUntil(timeout: 20) { !field.isScrollEnabled && field.contentOffset.y <= 0 }
    }

    /// A long draft's field is as tall as before, grows line by line, and shrinks again.
    @MainActor
    func testALongDraftsFieldKeepsItsHeight() async throws {
        let (model, session, _) = try chatFixture(features: nil)
        defer { session.stop() }
        let (field, box) = try await openBox(model, draft: "One line")
        try await waitUntil(timeout: 20) { field.bounds.height > 0 }
        let font = try XCTUnwrap(field.font)
        let one = field.bounds.height
        let cap = ceil(font.lineHeight * 6)
        box.draft = "One\nTwo\nThree"
        try await waitUntil(timeout: 20) { field.bounds.height > one * 2.5 }
        XCTAssertLessThan(field.bounds.height, cap)
        for text in [String(repeating: "lorem ipsum ", count: 2_000), String(repeating: "a", count: 9_000),
                     String(repeating: "漢字", count: 3_000), String(repeating: "\n", count: 2_500)] {
            box.draft = text
            try await waitUntil(timeout: 20) { field.text == text && abs(field.bounds.height - cap) < 1 && field.isScrollEnabled }
            box.draft = "One line"
            try await waitUntil(timeout: 20) { field.text == "One line" && abs(field.bounds.height - one) < 1 && !field.isScrollEnabled }
        }
        // A start that doesn't fill the field leaves the whole text to be measured.
        let wide = UITextView()
        wide.font = font
        wide.textContainerInset = .zero
        wide.text = String(repeating: "i", count: 2_500)
        XCTAssertFalse(ReturnKeyTextEditor.startOverfills(cap, wide, width: 20_000, font: font))
        XCTAssertTrue(ReturnKeyTextEditor.startOverfills(cap, wide, width: 300, font: font))
        wide.text = "short"
        XCTAssertFalse(ReturnKeyTextEditor.startOverfills(cap, wide, width: 10, font: font))
        // Cut between two halves of an emoji, or inside a joined one: still measured.
        wide.text = "a" + String(repeating: "👩‍👩‍👧", count: 400)
        XCTAssertTrue(ReturnKeyTextEditor.startOverfills(cap, wide, width: 300, font: font))
    }
}
