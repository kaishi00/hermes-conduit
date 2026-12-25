//
//  HugePasteTests.swift
//  ConduitTests
//
//  Text too long for a composer's field never gets into it (issue 5326).
//  While a chat was being read back a paste of any length stayed words, so
//  a 790,608-character report on one line went in whole, and each key after
//  it took most of a second.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Conduit

@MainActor
final class HugePasteTests: XCTestCase {
    /// The two pastes the issue compares.
    private static let reportLength = 790_608
    private static let timelineLength = 28_953

    /// One line of JSON, as Conduit's device reports are, with characters
    /// of two, three and more bytes in it.
    private static func report(_ length: Int = reportLength) -> String {
        let head = "{\"about\":\"é 漢 👩‍👩‍👧\",\"frames\":["
        let frame = "{\"symbol\":\"größe\",\"offset\":4096},"
        let tail = "0]}"
        let room = length - head.utf16.count - tail.utf16.count
        let body = String(repeating: frame, count: room / frame.utf16.count)
        return head + body + String(repeating: " ", count: room - body.utf16.count) + tail
    }

    /// 612 lines of a log.
    private static func timeline() -> String {
        let line = String(repeating: "t", count: 46)
        let text = Array(repeating: line, count: 612).joined(separator: "\n")
        return text + String(repeating: ".", count: timelineLength - text.utf16.count)
    }

    /// The composer behind a field: its draft, what it was offered, and what
    /// it answers.
    private final class Composer {
        var draft = ""
        var offered: [String] = []
        var outcome = LongPasteOutcome.attached
        /// Whether the field said it could hold each.
        var fitted: [Bool] = []
        var coordinator: ComposerPasteTextView.Coordinator?
    }

    private var windows: [UIWindow] = []
    private var composers: [Composer] = []

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows = []
        // The coordinator's bindings hold the composer that holds it.
        composers.forEach { $0.coordinator = nil }
        composers = []
        UIPasteboard.general.items = []
    }

    /// The chat composer's field as it is on screen, holding `draft`.
    private func makeField(_ draft: String = "") -> (field: ImagePasteTextView, composer: Composer) {
        let composer = Composer()
        composer.draft = draft
        composers.append(composer)
        let field = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        let coordinator = ComposerPasteTextView.Coordinator(ComposerPasteTextView(
            text: Binding(get: { composer.draft }, set: { composer.draft = $0 }),
            isFocused: .constant(true),
            measuredHeight: .constant(160),
            enabled: true,
            onPastedImage: { _ in XCTFail("words aren't a picture") },
            onPastedImageError: { XCTFail($0) },
            editorIdentity: UUID()
        ))
        composer.coordinator = coordinator
        field.text = draft
        field.delegate = coordinator
        field.onLongTextPaste = { text, fitsField in
            composer.offered.append(text)
            composer.fitted.append(fitsField)
            return composer.outcome
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(field)
        window.makeKeyAndVisible()
        windows.append(window)
        _ = field.becomeFirstResponder()
        field.selectedRange = NSRange(location: (draft as NSString).length, length: 0)
        return (field, composer)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Lengths in the messages: a failure must not print the text itself.
    private func assertSame(_ got: String?, _ expected: String, _ what: String, line: UInt = #line) {
        XCTAssertTrue(got == expected, "\(what): \(got?.utf16.count ?? -1) of \(expected.utf16.count) units", line: line)
    }

    // MARK: The chat's composer

    /// Pastes into the real composer of a chat in `turnState`, after the
    /// words "Why? ". The field's text once it settled, and the draft the
    /// composer kept as it went.
    private func pasteInChat(_ text: String, turnState: TurnState) async throws -> (field: String, draft: ComposerDraft) {
        let suite = "HugePasteTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.isConnected = true
        appState.activeSessionId = "huge-paste"
        appState.turnState = turnState
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 320)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 320))
        }
        window.rootViewController = UIHostingController(rootView: ComposerBar(appState: appState))
        window.makeKeyAndVisible()
        windows.append(window)

        func composerField(in view: UIView) -> ImagePasteTextView? {
            if let field = view as? ImagePasteTextView { return field }
            return view.subviews.lazy.compactMap { composerField(in: $0) }.first
        }
        await waitUntil("a field that takes text") { composerField(in: window)?.isEditable == true }
        let field = try XCTUnwrap(composerField(in: window))
        field.insertText("Why? ")
        try await Task.sleep(for: .milliseconds(300))
        let key = appState.composerDraftKeyOnScreen
        UIPasteboard.general.string = text
        field.paste(nil)
        try await Task.sleep(for: .seconds(2))
        let shown = field.text ?? ""
        // Leaving the screen, the composer keeps its draft.
        window.rootViewController = nil
        await waitUntil("the draft kept") { !appState.composerDraftStore.peek(key).isEmpty }
        let draft = appState.composerDraftStore.peek(key)
        addTeardownBlock { draft.attachments.forEach { ComposerBar.discardStagedFile($0) } }
        return (shown, draft)
    }

    /// Issue 5326's paste: back in the app, the chat still being read back.
    func testAHugePasteWhileTheChatIsReadBackIsAttached() async throws {
        let text = Self.report()
        let (field, draft) = try await pasteInChat(text, turnState: .synchronizing)
        XCTAssertEqual(field.utf16.count, 5, "none of it reached the field")
        XCTAssertEqual(draft.text.utf16.count, 5)
        XCTAssertEqual(draft.attachments.count, 1)
        assertSame(draft.attachments.first.flatMap { PastedText.text(of: $0) }, text, "attached")
    }

    /// An ordinary long one stays words there, to wait as a message.
    func testAnOrdinaryLongPasteWhileTheChatIsReadBackStaysWords() async throws {
        let text = Self.timeline()
        let (field, draft) = try await pasteInChat(text, turnState: .synchronizing)
        assertSame(field, "Why? " + text, "in the field")
        assertSame(draft.text, "Why? " + text, "in the draft")
        XCTAssertTrue(draft.attachments.isEmpty)
    }

    func testLongPastesInAnOpenChatAreAttached() async throws {
        for text in [Self.timeline(), Self.report()] {
            let (field, draft) = try await pasteInChat(text, turnState: .idle)
            XCTAssertEqual(field, "Why? ")
            assertSame(draft.attachments.first.flatMap { PastedText.text(of: $0) }, text, "attached")
        }
    }

    // MARK: The Paste command

    func testALongPasteCopiedAsWordsIsOffered() async {
        for text in [Self.timeline(), Self.report()] {
            let (field, composer) = makeField("Why? ")
            UIPasteboard.general.string = text
            field.paste(nil)
            await waitUntil("\(text.utf16.count) units offered") { !composer.offered.isEmpty }
            XCTAssertEqual(composer.offered.count, 1)
            assertSame(composer.offered.first, text, "offered")
            XCTAssertEqual(composer.fitted, [text.utf16.count < 50_000])
            XCTAssertEqual(field.text.utf16.count, 5, "none of it reached the field")
            XCTAssertEqual(composer.draft, "Why? ")
        }
    }

    /// The share sheet's Copy on a .json file: its own type alone.
    func testALongPasteCopiedAsATextFileIsOffered() async {
        for length in [Self.timelineLength, Self.reportLength] {
            let text = Self.report(length)
            let (field, composer) = makeField("Why? ")
            UIPasteboard.general.setItems([[UTType.json.identifier: Data(text.utf8)]])
            field.paste(nil)
            await waitUntil("\(length) units offered") { !composer.offered.isEmpty }
            XCTAssertEqual(composer.offered.count, 1)
            assertSame(composer.offered.first, text, "offered")
            XCTAssertEqual(field.text.utf16.count, 5, "none of it reached the field")
        }
    }

    /// The route a keyboard action pastes by.
    func testHugeTextFromAnItemProviderIsCaughtOnItsWayIn() async {
        let text = Self.report()
        let (field, composer) = makeField("Why? ")
        field.paste(itemProviders: [NSItemProvider(object: text as NSString)])
        await waitUntil("the words offered") { !composer.offered.isEmpty }
        assertSame(composer.offered.first, text, "offered")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(field.text.utf16.count, 5, "none of it reached the field")
        XCTAssertEqual(composer.offered.count, 1)
    }

    /// Words only the text system can read (here RTF) are caught on their
    /// way in.
    func testHugeFormattedTextIsCaughtOnItsWayIn() async throws {
        let text = String(repeating: "formatted words ", count: 5_000)
        let rtf = try NSAttributedString(string: text).data(
            from: NSRange(location: 0, length: text.utf16.count),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        let (field, composer) = makeField("Why? ")
        UIPasteboard.general.setItems([[UTType.rtf.identifier: rtf]])
        field.paste(nil)
        await waitUntil("the words offered") { !composer.offered.isEmpty }
        XCTAssertGreaterThan(composer.offered.first?.utf16.count ?? 0, PastedText.fieldLimit)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(field.text, "Why? ")
        XCTAssertEqual(composer.offered.count, 1)
    }

    func testAShortPasteGoesInTheFieldAsBefore() async {
        for text in ["see the log", "größe 漢 👩‍👩‍👧", String(repeating: "a", count: 3_000)] {
            let (field, composer) = makeField("Why? ")
            UIPasteboard.general.string = text
            field.paste(nil)
            await waitUntil("the words in the field") { field.text != "Why? " }
            XCTAssertTrue(composer.offered.isEmpty, "\(text.utf16.count) units stay words")
            XCTAssertTrue(field.text.contains(text))
            XCTAssertEqual(composer.draft, field.text, "the draft has them too")
        }
    }

    func testARefusedPasteLeavesTheDraftAndItsSelection() async {
        let (field, composer) = makeField("Why does this fail?")
        composer.outcome = .refused
        field.selectedRange = NSRange(location: 4, length: 4)
        UIPasteboard.general.string = Self.report()
        field.paste(nil)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(composer.offered.count, 1)
        XCTAssertEqual(field.text, "Why does this fail?")
        XCTAssertEqual(field.selectedRange, NSRange(location: 4, length: 4))
        XCTAssertEqual(composer.draft, "Why does this fail?")
    }

    func testAnAttachedPasteReplacesTheSelection() async {
        let (field, composer) = makeField("Why does this fail?")
        field.selectedRange = NSRange(location: 4, length: 5)
        UIPasteboard.general.string = Self.report()
        field.paste(nil)
        await waitUntil("the selection gone") { field.text == "Why this fail?" }
        XCTAssertEqual(composer.draft, "Why this fail?")
    }

    // MARK: Every other way in

    func testTheFieldTurnsAwayAnyTextPastItsLimit() async {
        let (field, composer) = makeField("Why does this fail?")
        let end = NSRange(location: 19, length: 0)
        let most = String(repeating: "a", count: PastedText.fieldLimit - 19)
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: end, replacementText: "a"), true)
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: end, replacementText: most), true)
        XCTAssertTrue(composer.offered.isEmpty)
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: end, replacementText: most + "a"), false)
        XCTAssertEqual(composer.offered.map(\.utf16.count), [PastedText.fieldLimit - 18])
        XCTAssertEqual(composer.fitted, [false])

        // What it would have replaced goes with it, unless it was refused.
        composer.outcome = .refused
        let words = NSRange(location: 4, length: 5)
        let huge = String(repeating: "a", count: PastedText.fieldLimit)
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: words, replacementText: huge), false)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(field.text, "Why does this fail?")
        composer.outcome = .attached
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: words, replacementText: huge), false)
        await waitUntil("the replaced words gone") { field.text == "Why this fail?" }
        XCTAssertEqual(composer.draft, "Why this fail?")
    }

    /// A room's field and the full editor share this one.
    func testARoomsFieldTurnsAwayTextPastItsLimit() {
        var draft = ""
        var offered: [Int] = []
        let editor = ReturnKeyTextEditor(
            text: Binding(get: { draft }, set: { draft = $0 }),
            isFocused: .constant(false),
            accessibilityLabel: "Message the room",
            canSubmitFromReturn: false,
            onSubmitFromReturn: { false }
        )
        let coordinator = ReturnKeyTextEditor.Coordinator(editor)
        let field = ReturnKeyTextView()
        let start = NSRange(location: 0, length: 0)
        let huge = String(repeating: "a", count: PastedText.fieldLimit + 1)
        XCTAssertTrue(coordinator.textView(field, shouldChangeTextIn: start, replacementText: huge), "a field with no composer to ask")
        field.onLongTextPaste = { text, _ in
            offered.append(text.utf16.count)
            return .attached
        }
        XCTAssertTrue(coordinator.textView(field, shouldChangeTextIn: start, replacementText: "words"))
        XCTAssertFalse(coordinator.textView(field, shouldChangeTextIn: start, replacementText: huge))
        XCTAssertEqual(offered, [PastedText.fieldLimit + 1])
    }

    /// Pastes the composer keeps as words can't pile up past the limit.
    func testLongPastesDontPileUpPastTheLimit() async {
        let (field, composer) = makeField(String(repeating: "a", count: 30_000))
        composer.outcome = .refused
        let more = String(repeating: "b", count: 25_000)
        UIPasteboard.general.string = more
        field.paste(nil)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(composer.fitted, [false])
        XCTAssertEqual(field.text.utf16.count, 30_000)
        // Over all of it, it fits.
        field.selectedRange = NSRange(location: 0, length: 30_000)
        composer.outcome = .field
        field.paste(nil)
        await waitUntil("the paste over the selection") { field.text.utf16.count == 25_000 }
        XCTAssertEqual(composer.fitted, [false, true])
    }

    /// A draft already past the limit (an older one restored) can still be
    /// typed in, and its words dragged within it stay in it.
    func testADraftPastTheLimitCanStillBeEdited() {
        let long = String(repeating: "a", count: 60_000)
        let (field, composer) = makeField(long + "end")
        composer.outcome = .refused
        let end = NSRange(location: 60_003, length: 0)
        XCTAssertEqual(composer.coordinator?.textView(field, shouldChangeTextIn: end, replacementText: "b"), true)
        field.layoutIfNeeded()
        field.scrollRangeToVisible(end)
        field.moveDraggedWords(from: NSRange(location: 0, length: 60_000), to: field.caretRect(for: field.endOfDocument).origin)
        XCTAssertEqual(field.text.utf16.count, 60_003, "nothing is lost")
        XCTAssertTrue(composer.offered.isEmpty)
    }

    func testARefusedDropLeavesTheSelection() async {
        let (field, composer) = makeField("Why does this fail?")
        composer.outcome = .refused
        field.selectedRange = NSRange(location: 4, length: 4)
        field.takeDrop([NSItemProvider(object: Self.report() as NSString)], at: CGPoint(x: 5, y: 10))
        await waitUntil("the words offered") { !composer.offered.isEmpty }
        await waitUntil("the selection back") { field.selectedRange == NSRange(location: 4, length: 4) }
        XCTAssertEqual(field.text, "Why does this fail?")
    }

    func testHugeDroppedWordsGoToTheComposer() async {
        let (field, composer) = makeField("Why? ")
        let text = Self.report()
        field.takeDrop([NSItemProvider(object: text as NSString)], at: CGPoint(x: 5, y: 10))
        await waitUntil("the words offered") { !composer.offered.isEmpty }
        assertSame(composer.offered.first, text, "offered")
        XCTAssertEqual(field.text, "Why? ")

        // An ordinary long drop stays words.
        let words = String(repeating: "dragged ", count: 500)
        field.takeDrop([NSItemProvider(object: words as NSString)], at: CGPoint(x: 5, y: 10))
        await waitUntil("the words in the field") { field.text.contains(words) }
        XCTAssertEqual(composer.offered.count, 1)
    }

    // MARK: Where it goes

    func testWhereALongPasteGoes() {
        let long = String(repeating: "a", count: 3_001)
        let most = String(repeating: "a", count: PastedText.fieldLimit)
        let huge = most + "a"
        func goes(_ text: String, takesFiles: Bool, attachesPastes: Bool, limit: Int = 16) -> PastedText.Destination {
            PastedText.destination(
                of: text, fitsField: PastedText.fitsField(text), takesFiles: takesFiles, attachesPastes: attachesPastes, limitMegabytes: limit
            )
        }
        // An open chat, or a room that stores files.
        XCTAssertEqual(goes(long, takesFiles: true, attachesPastes: true), .attachment)
        XCTAssertEqual(goes(huge, takesFiles: true, attachesPastes: true), .attachment)
        // A chat being read back keeps an ordinary long paste as words.
        XCTAssertEqual(goes(long, takesFiles: true, attachesPastes: false), .field)
        XCTAssertEqual(goes(most, takesFiles: true, attachesPastes: false), .field)
        XCTAssertEqual(goes(huge, takesFiles: true, attachesPastes: false), .attachment)
        // A chat on its way, or a room that can't store files.
        XCTAssertEqual(goes(most, takesFiles: false, attachesPastes: false), .field)
        XCTAssertEqual(goes(huge, takesFiles: false, attachesPastes: false), .noFiles)
        // Over the attachment limit.
        let over = String(repeating: "a", count: 1024 * 1024 + 1)
        XCTAssertEqual(goes(over, takesFiles: true, attachesPastes: true, limit: 1), .overAttachmentLimit)
        XCTAssertEqual(goes(over, takesFiles: true, attachesPastes: true, limit: 2), .attachment)
    }

    func testWhatTheFieldHolds() {
        let limit = PastedText.fieldLimit
        XCTAssertTrue(PastedText.fieldHolds(adding: limit, to: 0, replacing: 0))
        XCTAssertFalse(PastedText.fieldHolds(adding: limit + 1, to: 0, replacing: 0))
        XCTAssertFalse(PastedText.fieldHolds(adding: limit, to: 1, replacing: 0))
        XCTAssertTrue(PastedText.fieldHolds(adding: limit, to: 1, replacing: 1))
        // Typing and short pastes go in whatever it holds.
        XCTAssertTrue(PastedText.fieldHolds(adding: 3_000, to: limit * 2, replacing: 0))
        XCTAssertFalse(PastedText.fieldHolds(adding: 3_001, to: limit * 2, replacing: 0))
    }

    func testAHugePasteKeepsEveryCharacterInItsFile() throws {
        let text = Self.report()
        guard case .staged(let attachment) = PastedText.stage(text, limitMegabytes: 16) else {
            return XCTFail("the paste wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(attachment) }
        assertSame(PastedText.text(of: attachment), text, "read back")
        XCTAssertTrue(PastedText.isPastedText(attachment))
    }
}
