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
    private func openBox(_ model: GuestChatModel, draft: String) async throws -> (ReturnKeyTextView, GuestPasteBox) {
        let (view, box) = try await guestBox(model, draft: draft)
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
        try await waitUntil(timeout: 20) { field.text == "First message" }
        XCTAssertEqual(box.draft, "First message")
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
        XCTAssertEqual(model.unsent.map(\.text), ["First message"])

        // Sent again as it is: only the newer words go, and the refused ones still wait.
        mailbox.respond = Self.acceptOnly
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        try await waitUntil(timeout: 20) { mailbox.kinds.filter { $0 == "guest.send" }.count == 2 && !model.sending }
        XCTAssertEqual(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body["text"]?.string, "Next one")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(box.draft, "")
        XCTAssertEqual(model.unsent.map(\.text), ["First message"])

        // Put back takes them out once.
        let id = try XCTUnwrap(model.unsent.first?.id)
        XCTAssertEqual(model.takeUnsent(id), "First message")
        XCTAssertNil(model.takeUnsent(id))
        XCTAssertTrue(model.unsent.isEmpty)
        XCTAssertEqual(GuestComposer.joined("", "First message"), "First message")
        XCTAssertEqual(GuestComposer.joined("Next one", "First message"), "Next one\n\nFirst message")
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
        let (_, opened) = try await openBox(again, draft: "")
        try await waitUntil(timeout: 20) { opened.draft == "First message" }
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
        XCTAssertEqual(model.unsent.map(\.text), ["First message"])
        XCTAssertNil(session.unsent["new:furina"])
    }

    /// The owner stops sharing a bot, then everything: what waited for it goes, and stays gone.
    @MainActor
    func testUnsentWordsAndFilesGoWithTheirBotsSharing() async throws {
        let root = Self.tempRoot()
        let (furina, session, mailbox) = try chatFixture(features: ["files"], uploadsRoot: root)
        defer { session.stop() }
        let zhongli = GuestChatModel(session: session, bot: GuestBot(id: "zhongli", name: "Zhongli"), chat: "c_2", uploadsRoot: root)
        for model in [furina, zhongli] {
            XCTAssertEqual(model.takeLongPaste("words for \(model.bot.id)"), .attached)
            model.keepUnsent("said to \(model.bot.id)")
        }
        let shares: ([String]) -> Void = { ids in
            mailbox.respond = { opened in
                opened.kind == "guest.bots" ? Self.ok(opened, .obj(["bots": .array(ids.map { .obj(["id": .string($0), "name": .string($0)]) })])) : []
            }
        }
        shares(["zhongli"])
        await session.refreshBots()
        XCTAssertEqual(session.access.bots.map(\.id), ["zhongli"])
        XCTAssertTrue(furina.uploads.items.isEmpty)
        XCTAssertTrue(furina.unsent.isEmpty)
        XCTAssertEqual(zhongli.uploads.items.count, 1)
        XCTAssertEqual(zhongli.unsent.map(\.text), ["said to zhongli"])
        // Shared again: nothing from before.
        shares(["furina", "zhongli"])
        await session.refreshBots()
        let owner = GuestFakeUploadOwner()
        let inbox = session.access.ownerInbox
        XCTAssertTrue(GuestUploads(owner: inbox, root: root, session: owner, draft: "chat:c_1").items.isEmpty)
        XCTAssertEqual(GuestUploads(owner: inbox, root: root, session: owner, draft: "chat:c_2").items.count, 1)

        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil(timeout: 20) { session.revoked }
        XCTAssertTrue(session.unsent.isEmpty)
        zhongli.keepUnsent("late")
        XCTAssertTrue(session.unsent.isEmpty)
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
