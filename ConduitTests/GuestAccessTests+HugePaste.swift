//
//  GuestAccessTests+HugePaste.swift
//  ConduitTests
//
//  Text a guest's message can't hold never fills the guest chat's box (issue
//  5388): it goes as a text file through the guest's own uploads where the
//  owner takes files, and is left out with a notice elsewhere. The composer is
//  the real one, over a fake owner's mailbox. The desktop's
//  test/guestHugePaste.test.ts runs the same cases, but for a wall of emoji,
//  which its box takes (it counts them once, and they cost it nothing).
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Conduit

@MainActor
final class GuestPasteBox: ObservableObject {
    @Published var draft = ""
}

struct GuestPasteHost: View {
    @ObservedObject var box: GuestPasteBox
    let model: GuestChatModel

    var body: some View {
        VStack {
            Spacer()
            GuestComposer(model: model, draft: $box.draft)
        }
    }
}

extension GuestAccessTests {
    /// One line of JSON of exactly `length` UTF-16 units, some of its characters of several bytes.
    private static func pasteReport(_ length: Int = 790_608) -> String {
        let head = "{\"about\":\"é 漢 👩‍👩‍👧\",\"frames\":[", frame = "{\"symbol\":\"größe\",\"offset\":4096},", tail = "0]}"
        let room = length - head.utf16.count - tail.utf16.count
        let body = String(repeating: frame, count: room / frame.utf16.count)
        return head + body + String(repeating: " ", count: room - body.utf16.count) + tail
    }

    /// The guest's composer on screen with `draft` in its box and the cursor after it. `showing`: the
    /// words the box takes up by itself, for a chat opened again.
    @MainActor
    func guestBox(_ model: GuestChatModel, draft: String, showing: String? = nil) async throws -> (field: UITextView, box: GuestPasteBox) {
        let box = GuestPasteBox()
        box.draft = draft
        let frame = CGRect(x: 0, y: 0, width: 393, height: 480)
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: frame)
        window.frame = frame
        window.rootViewController = UIHostingController(rootView: GuestPasteHost(box: box, model: model))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            UIPasteboard.general.items = []
        }
        func find(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        try await waitUntil(timeout: 20) { find(in: window)?.text == showing ?? draft }
        let field = try XCTUnwrap(find(in: window))
        _ = field.becomeFirstResponder()
        field.selectedRange = NSRange(location: (draft as NSString).length, length: 0)
        return (field, box)
    }

    @MainActor
    private func paste(_ text: String, into field: UITextView) async throws {
        UIPasteboard.general.string = text
        field.paste(nil)
        // A long text can land well after the paste: long enough to see it if it does.
        try await Task.sleep(for: .milliseconds(text.utf16.count > 100_000 ? 3_000 : 500))
    }

    /// An owner who takes every upload and accepts every send.
    private static func takesEverything(_ opened: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        opened.kind == "guest.attach" ? ok(opened, .obj(["stored": .bool(true), "size": .int(1), "name": .string("x")])) : acceptOnly(opened)
    }

    @MainActor
    func testAGuestsHugePasteGoesAsATextFile() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = Self.takesEverything
        let text = Self.pasteReport()
        let (field, box) = try await guestBox(model, draft: "Why? ")
        try await paste(text, into: field)
        XCTAssertEqual(field.text.utf16.count, 5, "none of it reached the box")
        XCTAssertEqual(box.draft.utf16.count, 5)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.uploads.items.count, 1)
        let item = try XCTUnwrap(model.uploads.items.first)
        XCTAssertEqual(PastedText.shownName(item.name), PastedText.displayName)
        XCTAssertEqual(PastedText.shownName("notes.txt"), "notes.txt")
        XCTAssertEqual(item.kind, .file)
        XCTAssertTrue(try String(decoding: Data(contentsOf: item.url), as: UTF8.self) == text, "every character is in the file")

        // It goes with the words, through the guest's own uploads.
        let sent = await model.send(box.draft)
        XCTAssertTrue(sent)
        let message = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body)
        XCTAssertEqual(message["text"]?.string, "Why?")
        XCTAssertEqual(message["files"]?.array?.count, 1)
        XCTAssertEqual(message["files"]?.array?.first?["upload"]?.string, item.id)
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.upload" }.count, GuestFilesProtocol.chunkCount(size: text.utf8.count))
        XCTAssertTrue(model.uploads.items.isEmpty)
    }

    /// An owner whose plugin takes no guest files: nothing is attached or sent for it.
    @MainActor
    func testAGuestsHugePasteIsLeftOutWhereFilesArentTaken() async throws {
        for features in [nil, ["push"]] as [[String]?] {
            let (model, session, mailbox) = try chatFixture(features: features)
            defer { session.stop() }
            let (field, box) = try await guestBox(model, draft: "Why does this fail?")
            field.selectedRange = NSRange(location: 4, length: 4)
            try await paste(Self.pasteReport(), into: field)
            XCTAssertEqual(field.text.utf16.count, 19, "none of it reached the box")
            XCTAssertEqual(box.draft, "Why does this fail?")
            XCTAssertEqual(field.selectedRange, NSRange(location: 4, length: 4))
            XCTAssertEqual(model.notice, AppLocalization.string(
                "This text is too long for the message box and can't be attached as a file right now, so it wasn't added.", table: .chat))
            XCTAssertTrue(model.uploads.items.isEmpty)
            XCTAssertFalse(mailbox.kinds.contains("guest.upload"))
        }
    }

    @MainActor
    func testAGuestsPasteAMessageCanHoldStaysWords() async throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        for text in ["see the log", "größe 漢 👩‍👩‍👧", Self.pasteReport(20_000)] {
            let (field, box) = try await guestBox(model, draft: "Why? ")
            try await paste(text, into: field)
            try await waitUntil(timeout: 20) { field.text.contains(text) }
            XCTAssertTrue(box.draft == field.text)
        }
        XCTAssertTrue(model.uploads.items.isEmpty)
        XCTAssertNil(model.notice)
    }

    /// What the box already holds counts: a second long paste would make a message that can't go.
    @MainActor
    func testAGuestsPastesDontAddUpPastAMessage() async throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let (field, box) = try await guestBox(model, draft: "")
        try await paste(String(repeating: "a", count: 20_000), into: field)
        try await waitUntil(timeout: 20) { box.draft.utf16.count == 20_000 }
        try await paste(String(repeating: "b", count: 20_000), into: field)
        XCTAssertEqual(box.draft.utf16.count, 20_000)
        XCTAssertEqual(model.uploads.items.map(\.size), [20_000])
    }

    /// Emoji cost the box most, and count as two units there: 2,000 go in, 20,000 (a message, as
    /// the owner counts) would freeze it, so they go as a file or are left out.
    @MainActor
    func testAGuestsWallOfEmojiStaysOutOfTheBox() async throws {
        for features in [["files"], []] {
            let (model, session, _) = try chatFixture(features: features)
            defer { session.stop() }
            let (field, box) = try await guestBox(model, draft: "")
            let some = String(repeating: "😀", count: 2_000)
            try await paste(some, into: field)
            try await waitUntil(timeout: 20) { box.draft == some }
            try await paste(String(repeating: "😀", count: 20_000), into: field)
            XCTAssertEqual(box.draft.unicodeScalars.count, 2_000)
            XCTAssertEqual(model.uploads.items.map(\.size), features.isEmpty ? [] : [80_000])
            XCTAssertEqual(model.notice == nil, !features.isEmpty)
        }
    }

    /// The same notice given again counts again, which scrolls it into view again.
    @MainActor
    func testANoticeGivenAgainIsBroughtIntoViewAgain() async throws {
        let (model, session, _) = try chatFixture(features: nil)
        defer { session.stop() }
        XCTAssertEqual(model.takeLongPaste("words"), .refused)
        XCTAssertEqual(model.takeLongPaste("words"), .refused)
        XCTAssertEqual(model.noticesGiven, 2)
    }

    /// Send pressed right after the paste takes the file along.
    @MainActor
    func testAFastSendTakesTheGuestsPasteAlong() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = Self.takesEverything
        let (view, box) = try await guestBox(model, draft: "Why?")
        let field = try XCTUnwrap(view as? ReturnKeyTextView)
        UIPasteboard.general.string = Self.pasteReport()
        field.paste(nil)
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        try await waitUntil(timeout: 20) { mailbox.kinds.contains("guest.send") }
        let message = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body)
        XCTAssertEqual(message["text"]?.string, "Why?")
        XCTAssertEqual(message["files"]?.array?.count, 1)
        try await waitUntil(timeout: 20) { model.uploads.items.isEmpty }
        XCTAssertEqual(box.draft, "")
    }

    /// The paste waits on the draft when the owner doesn't take the send, words and all.
    @MainActor
    func testARefusedSendKeepsTheGuestsPasteAndWords() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = { opened in
            opened.kind == "guest.attach"
                ? [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("upload_budget")]))] : []
        }
        let (view, box) = try await guestBox(model, draft: "Why?")
        let field = try XCTUnwrap(view as? ReturnKeyTextView)
        UIPasteboard.general.string = Self.pasteReport(40_000)
        field.paste(nil)
        XCTAssertEqual(field.onSubmitFromReturn?(), true)
        try await waitUntil(timeout: 20) { model.notice != nil && box.draft == "Why?" }
        XCTAssertFalse(mailbox.kinds.contains("guest.send"))
        XCTAssertEqual(model.uploads.items.count, 1)
        try await waitUntil(timeout: 20) { field.text == "Why?" }
    }

    @MainActor
    func testAGuestsHugeDropIsTakenAsAPaste() async throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        defer { session.stop() }
        let text = Self.pasteReport()
        let (view, box) = try await guestBox(model, draft: "Why? ")
        let field = try XCTUnwrap(view as? ReturnKeyTextView)
        field.takeDrop([NSItemProvider(object: text as NSString)], at: CGPoint(x: 5, y: 8))
        try await waitUntil(timeout: 20) { !model.uploads.items.isEmpty }
        XCTAssertEqual(box.draft, "Why? ")
        XCTAssertEqual(model.uploads.items.map(\.size), [text.utf8.count])

        let words = String(repeating: "dragged ", count: 500)
        field.takeDrop([NSItemProvider(object: words as NSString)], at: CGPoint(x: 5, y: 8))
        try await waitUntil(timeout: 20) { field.text.contains(words) }
        XCTAssertEqual(model.uploads.items.count, 1)
    }

    /// Send waits for a drop still loading, so its file goes with this message, not the next.
    @MainActor
    func testAGuestsSendWaitsForADropStillLoading() async throws {
        let (model, session, mailbox) = try chatFixture(features: ["files"])
        defer { session.stop() }
        mailbox.respond = Self.takesEverything
        let (view, box) = try await guestBox(model, draft: "Why?")
        let field = try XCTUnwrap(view as? ReturnKeyTextView)
        // Loads only once the test says so.
        let gate = DispatchSemaphore(value: 0)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { done in
            DispatchQueue.global().async {
                gate.wait()
                done(Data(String(repeating: "a", count: 40_000).utf8), nil)
            }
            return nil
        }
        field.takeDrop([provider], at: CGPoint(x: 5, y: 8))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(field.onSubmitFromReturn?(), false)
        XCTAssertEqual(box.draft, "Why?")
        gate.signal()
        try await waitUntil(timeout: 20) { !model.uploads.items.isEmpty }
        try await waitUntil(timeout: 20) { field.onSubmitFromReturn?() == true }
        try await waitUntil(timeout: 20) { mailbox.kinds.contains("guest.send") }
        let message = try XCTUnwrap(mailbox.sent.last { $0.opened.kind == "guest.send" }?.opened.body)
        XCTAssertEqual(message["text"]?.string, "Why?")
        XCTAssertEqual(message["files"]?.array?.count, 1)
    }

    /// A guest's paste keeps the limits of a guest's files.
    @MainActor
    func testAGuestsPasteKeepsTheFileLimits() async throws {
        let (model, session, _) = try chatFixture(features: ["files"])
        XCTAssertEqual(model.takeLongPaste(String(repeating: "a", count: GuestFilesProtocol.maxFileBytes + 1)), .refused)
        XCTAssertEqual(model.notice, AppLocalization.string("This file is over 16 MB.", table: .rooms))
        XCTAssertTrue(model.uploads.items.isEmpty)
        for _ in 0..<GuestFilesProtocol.maxFilesPerSend { XCTAssertEqual(model.takeLongPaste("words"), .attached) }
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.takeLongPaste("words"), .refused)
        XCTAssertEqual(model.notice, AppLocalization.string("You can send up to 10 files at a time.", table: .rooms))
        XCTAssertEqual(model.uploads.items.count, 10)
        // Left or revoked: nothing more is kept.
        session.stop()
        model.uploads.wipe()
        XCTAssertEqual(model.takeLongPaste("words"), .refused)
        XCTAssertTrue(model.uploads.items.isEmpty)
    }

    /// The owner counts Unicode scalars, not the characters a reader sees.
    @MainActor
    func testAGuestsMessageIsMeasuredAsTheOwnerCountsIt() async throws {
        let (model, session, mailbox) = try chatFixture(features: nil)
        defer { session.stop() }
        let family = "👩‍👩‍👧"
        XCTAssertEqual(family.unicodeScalars.count, 5)
        let over = await model.send(String(repeating: family, count: 6_401))
        XCTAssertFalse(over)
        XCTAssertEqual(model.notice, AppLocalization.string("This message is too long to send.", table: .rooms))
        XCTAssertFalse(mailbox.kinds.contains("guest.send"))
        let most = await model.send(String(repeating: family, count: 6_400))
        XCTAssertTrue(most)
    }
}
