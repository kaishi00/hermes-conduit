import XCTest
import UIKit
@testable import Conduit

/// Quoting chat text into the composer (#385). Extensions of existing
/// classes, so the CI planner's class inventory is unchanged.
private final class QuoteRecorder {
    var quotes: [String] = []

    @MainActor
    func action(available: Bool = true) -> ChatQuoteAction {
        ChatQuoteAction(owner: self, isAvailable: { available }) { [weak self] text, _, _ in self?.quotes.append(text) }
    }
}

extension ChatTextSelectionTests {
    // MARK: - Quote formatting

    func testBlockquotePrefixesEveryLineAndKeepsBlankLinesInsideTheQuote() {
        XCTAssertEqual(ChatQuote.blockquote("first\n\nsecond\n"), "> first\n>\n> second")
        XCTAssertEqual(ChatQuote.blockquote("\n\n  indented code  \r\nnext"), ">   indented code\n> next")
        XCTAssertEqual(ChatQuote.blockquote(" \n \t\n"), "", "whitespace has nothing to quote")
    }

    func testQuoteGoesBelowTheExistingDraftWithRoomForTheReply() {
        XCTAssertEqual(ChatQuote.inserting("> quoted", into: ""), "> quoted\n\n")
        XCTAssertEqual(ChatQuote.inserting("> quoted", into: "My note  \n"), "My note\n\n> quoted\n\n")
        XCTAssertEqual(ChatQuote.inserting("", into: "unchanged"), "unchanged")
    }

    func testAnExpiredQuestionIsAnsweredUnderItsQuote() {
        // Issue 2850: Hermes stopped waiting, so the tapped choice goes out as a message.
        XCTAssertEqual(ChatQuote.answering("Run the fix?\nOne more cycle.", with: " Yes, run it "),
                       "> Run the fix?\n> One more cycle.\n\nYes, run it")
        XCTAssertEqual(ChatQuote.answering("Which branch?", with: nil), "> Which branch?", "an open question leaves the reply to the user")
        XCTAssertEqual(ChatQuote.answering("Which branch?", with: "  "), "> Which branch?")
        XCTAssertEqual(ChatQuote.answering(" \n", with: "Yes"), "", "nothing to quote, nothing to put in the draft")
        XCTAssertEqual(ChatQuote.inserting(ChatQuote.answering("Run it?", with: "Yes"), into: "Draft"),
                       "Draft\n\n> Run it?\n\nYes\n\n", "it joins what's already typed like any quote")
    }

    func testOwnWordsLeaveOutQuotedLines() {
        XCTAssertEqual(
            ChatQuote.removingQuotedLines(from: "> Ask @researcher\n>\n  > nested\n\nWhat did they mean?"),
            "\nWhat did they mean?"
        )
        XCTAssertEqual(ChatQuote.removingQuotedLines(from: "No quote here"), "No quote here")
        let numbered = QuotedPartsEnvelope.outboundText([
            ComposerQuote(authorName: "H", text: "Ask @writer for a draft"),
            ComposerQuote(authorName: "H", text: "Second", comment: "Ask @editor")
        ], message: "Thanks")
        XCTAssertEqual(
            ChatQuote.removingQuotedLines(from: numbered), "Ask @editor\n\nThanks",
            "A numbered quote's first line is a quote too; its comment is the user's own"
        )
        XCTAssertEqual(
            ChatQuote.removingQuotedLines(from: numbered.replacingOccurrences(of: "\n", with: "\r\n")),
            "Ask @editor\n\nThanks", "a pasted CRLF envelope reads the same"
        )
        XCTAssertEqual(ChatQuote.removingQuotedLines(from: "> quoted\r\nmine\r\nalso mine"), "mine\nalso mine")
    }

    func testExcerptReadsLikePlainText() {
        let markdown = "## Plan\n\n- **First** step\n```swift\nlet x = 1\n```\n1. Done `now`"
        XCTAssertEqual(ChatQuote.excerpt(of: markdown), "Plan First step let x = 1 Done now")
        XCTAssertEqual(ChatQuote.excerpt(of: String(repeating: "a", count: 30), limit: 10), "aaaaaaaaaa…")
    }

    // MARK: - Whole-reply envelope

    func testReplyEnvelopeRoundTripsTheQuoteAndTheMessage() throws {
        let sent = ReplyQuoteEnvelope.outboundText(quoting: "Line one\n\nLine two", message: "My reply")
        XCTAssertEqual(sent, "[Replying to your earlier message]\n> Line one\n>\n> Line two\n\nMy reply")

        let parsed = try XCTUnwrap(ReplyQuoteEnvelope.parse(sent))
        XCTAssertEqual(parsed.quote, "Line one\n\nLine two")
        XCTAssertEqual(parsed.message, "My reply")
    }

    func testReplyEnvelopeWithoutWordsStillParses() throws {
        // A reply quoted with only an attachment carries no words of its own.
        let parsed = try XCTUnwrap(ReplyQuoteEnvelope.parse(
            ReplyQuoteEnvelope.outboundText(quoting: "Earlier", message: "")
        ))
        XCTAssertEqual(parsed.quote, "Earlier")
        XCTAssertEqual(parsed.message, "")
    }

    func testOrdinaryMessagesAreNotTakenForAReplyEnvelope() {
        XCTAssertNil(ReplyQuoteEnvelope.parse("> a quote typed by hand\n\nreply"))
        XCTAssertNil(ReplyQuoteEnvelope.parse("[Replying to your earlier message]"))
        XCTAssertNil(ReplyQuoteEnvelope.parse("[Replying to your earlier message]\nno quote"))
        XCTAssertNil(ReplyQuoteEnvelope.parse("[Replying to your earlier message]\n> q\nno blank line"))
    }

    func testReplyReferenceRidesWithMessagesButNotSlashCommands() {
        let reference = ComposerReplyReference(authorName: "Hermes", text: "Earlier answer")
        let envelope = "[Replying to your earlier message]\n> Earlier answer\n\n"
        XCTAssertEqual(
            ComposerReplyReference.outboundText("Thanks", hasAttachments: false, replyingTo: reference),
            envelope + "Thanks"
        )
        XCTAssertEqual(
            ComposerReplyReference.outboundText("  /compact", hasAttachments: false, replyingTo: reference),
            "  /compact"
        )
        // What AppState sends as a message rather than a command keeps it.
        XCTAssertEqual(
            ComposerReplyReference.outboundText("/", hasAttachments: false, replyingTo: reference),
            envelope + "/"
        )
        XCTAssertEqual(
            ComposerReplyReference.outboundText("/look", hasAttachments: true, replyingTo: reference),
            envelope + "/look"
        )
        XCTAssertEqual(ComposerReplyReference.outboundText("Thanks", hasAttachments: false, replyingTo: nil), "Thanks")
        XCTAssertEqual(reference.excerpt, "Earlier answer")
    }

    func testRefusedQuotedReplyIsResentOnlyWhileItsChipIsAttached() {
        // After a chat takeover the composer resends its draft only when it
        // rebuilds the refused text, envelope included.
        let reference = ComposerReplyReference(authorName: "Hermes", text: "Earlier answer")
        let refused = ComposerReplyReference.outboundText("Thanks", hasAttachments: false, replyingTo: reference)
        let takeover = ChatTakeoverState(
            sessionID: "s1",
            sessionIDs: ["s1"],
            surface: "desktop",
            refusedText: refused,
            phase: .ready
        )

        XCTAssertTrue(takeover.isRefusedMessage(
            ComposerReplyReference.outboundText("Thanks ", hasAttachments: false, replyingTo: reference)
        ))
        XCTAssertFalse(takeover.isRefusedMessage(
            ComposerReplyReference.outboundText("Thanks", hasAttachments: false, replyingTo: nil)
        ))
    }

    // MARK: - Selection menu and pill

    @MainActor
    func testSelectionMenuOffersQuoteAfterCopyOnlyInsideAChat() throws {
        let bridge = SelectableTextView(text: "Hello quoted world").makeCoordinator()
        let delegate: UITextViewDelegate = bridge
        let textView = SelectableTextView.makeTextView()
        textView.attributedText = NSAttributedString(string: "Hello quoted world")
        let copy = UIAction(title: "Copy") { _ in }
        let lookUp = UIAction(title: "Look Up") { _ in }
        let suggested: [UIMenuElement] = [
            UIMenu(title: "", identifier: .standardEdit, options: .displayInline, children: [copy]),
            lookUp
        ]
        let range = NSRange(location: 6, length: 6)

        // Outside a chat the delegate defers to the system menu.
        XCTAssertNil(delegate.textView?(textView, editMenuForTextIn: range, suggestedActions: suggested) ?? nil)

        // So it does while the composer is locked (saved copy, reconnecting).
        let recorder = QuoteRecorder()
        bridge.quoteAction = recorder.action(available: false)
        XCTAssertNil(delegate.textView?(textView, editMenuForTextIn: range, suggestedActions: suggested) ?? nil)

        bridge.quoteAction = recorder.action()
        let menu = try XCTUnwrap(delegate.textView?(textView, editMenuForTextIn: range, suggestedActions: suggested) ?? nil)
        XCTAssertEqual(menu.children.count, 3)
        XCTAssertEqual((menu.children[0] as? UIMenu)?.identifier, .standardEdit)
        XCTAssertEqual((menu.children[1] as? UIAction)?.title, AppLocalization.string("Quote", table: .chat))
        XCTAssertTrue(menu.children[2] === lookUp)

        // Without a standard edit group, Quote leads.
        let elements = SelectableTextView.Coordinator.editMenuElements([lookUp], adding: [copy])
        XCTAssertTrue(elements.first === copy)
    }

    @MainActor
    func testQuoteHandsTheSelectedTextToTheComposerAndClearsTheSelection() {
        let textView = SelectableTextView.makeTextView()
        textView.attributedText = NSAttributedString(string: "Hello quoted world")
        textView.selectedRange = NSRange(location: 6, length: 6)
        let recorder = QuoteRecorder()

        SelectableTextView.Coordinator.quoteSelection(
            in: textView,
            range: NSRange(location: 6, length: 6),
            with: recorder.action()
        )

        XCTAssertEqual(recorder.quotes, ["quoted"])
        XCTAssertEqual(textView.selectedRange.length, 0)
    }

    @MainActor
    func testQuotingOnlyWhitespaceKeepsTheSelection() {
        let textView = SelectableTextView.makeTextView()
        textView.attributedText = NSAttributedString(string: "Hello   world")
        textView.selectedRange = NSRange(location: 5, length: 3)
        let recorder = QuoteRecorder()

        SelectableTextView.Coordinator.quoteSelection(
            in: textView,
            range: NSRange(location: 5, length: 3),
            with: recorder.action()
        )

        XCTAssertEqual(recorder.quotes, [])
        XCTAssertEqual(textView.selectedRange, NSRange(location: 5, length: 3))
    }

    @MainActor
    func testQuoteFromTheMenuTakesTheWholeCrossBlockSelection() {
        let selectionCoordinator = MarkdownSelectionCoordinator()
        let descriptors = [
            MarkdownSelectionSegmentDescriptor(id: "first", order: 0, separatorBefore: ""),
            MarkdownSelectionSegmentDescriptor(id: "second", order: 1, separatorBefore: "\n\n")
        ]
        selectionCoordinator.replaceSegments(descriptors, revision: "quote-bridge-v1")
        let view = SelectableTextView(
            text: "First",
            selectionCoordinator: selectionCoordinator,
            selectionSegment: descriptors[0]
        )
        let bridge = view.makeCoordinator()
        let hostView = view.makeUIViewForTests(coordinator: bridge)
        let secondTextView = SelectableTextView.makeTextView()
        secondTextView.attributedText = NSAttributedString(string: "Second")
        selectionCoordinator.register(descriptor: descriptors[1], textView: secondTextView)
        selectionCoordinator.beginSelection(segmentID: "first", offset: 2, windowPoint: .zero)
        selectionCoordinator.updateSelection(segmentID: "second", offset: 3, windowPoint: CGPoint(x: 0, y: 10))
        let recorder = QuoteRecorder()

        SelectableTextView.Coordinator.quoteSelection(
            in: hostView.mountedTextView,
            range: NSRange(location: 2, length: 3),
            with: recorder.action()
        )

        XCTAssertEqual(recorder.quotes, ["rst\n\nSec"])
        XCTAssertFalse(selectionCoordinator.hasActiveSelection)
    }

    @MainActor
    func testPillQuotesTheCrossBlockSelectionOnlyInsideAChat() throws {
        let coordinator = MarkdownSelectionCoordinator()
        let descriptors = [
            MarkdownSelectionSegmentDescriptor(id: "first", order: 0, separatorBefore: ""),
            MarkdownSelectionSegmentDescriptor(id: "second", order: 1, separatorBefore: "\n\n")
        ]
        coordinator.replaceSegments(descriptors, revision: "quote-pill-v1")
        let firstTextView = SelectableTextView.makeTextView()
        firstTextView.attributedText = NSAttributedString(string: "First")
        coordinator.register(descriptor: descriptors[0], textView: firstTextView)
        let secondTextView = SelectableTextView.makeTextView()
        secondTextView.attributedText = NSAttributedString(string: "Second")
        coordinator.register(descriptor: descriptors[1], textView: secondTextView)
        coordinator.beginSelection(segmentID: "first", offset: 2, windowPoint: .zero)
        coordinator.updateSelection(segmentID: "second", offset: 3, windowPoint: CGPoint(x: 0, y: 10))

        let container = MarkdownSelectionHandleContainerView(frame: .zero)
        container.coordinator = coordinator
        XCTAssertEqual(container.quotePill?.accessibilityIdentifier, "selection.quotePill")

        // The selection fixture and other non-chat surfaces have no Quote.
        container.quoteActiveSelection()
        XCTAssertTrue(coordinator.hasActiveSelection)

        // Nor does a chat whose composer is locked.
        let recorder = QuoteRecorder()
        container.quoteAction = recorder.action(available: false)
        container.quoteActiveSelection()
        XCTAssertTrue(coordinator.hasActiveSelection)
        XCTAssertEqual(recorder.quotes, [])

        // A report has no Pin action. The root pill still finds the
        // selected report through a mounted block, before clearing it.
        let host = SelectableTextViewHostView(textView: firstTextView)
        host.replyMessageID = "report"
        var source: String?
        container.quoteAction = ChatQuoteAction(owner: recorder) { text, id, _ in
            recorder.quotes.append(text)
            source = id
        }
        withExtendedLifetime(host) { container.quoteActiveSelection() }
        XCTAssertEqual(source, "report")

        XCTAssertEqual(recorder.quotes, ["rst\n\nSec"])
        XCTAssertFalse(coordinator.hasActiveSelection)
    }
}

extension ComposerDraftStoreTests {
    func testDraftHoldingOnlyAQuotedReplyIsKept() {
        let store = ComposerDraftStore(capacity: 12)
        let key = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "session-a")
        let reference = ComposerReplyReference(authorName: "Hermes", text: "Earlier answer")
        let draft = ComposerDraft(text: "", attachments: [], replyReference: reference)

        XCTAssertFalse(draft.isEmpty)
        store.save(draft, for: key)
        XCTAssertEqual(store.draft(for: key).replyReference, reference)

        store.save(ComposerDraft(text: "", attachments: []), for: key)
        XCTAssertNil(store.draft(for: key).replyReference)
    }

    // MARK: - Message actions (issue 1420)

    private func row(_ id: String, _ role: MessageRole, _ content: String, rowId: Int? = nil) -> ChatMessage {
        ChatMessage(id: id, role: role, content: content, timestamp: "", rowId: rowId)
    }

    @MainActor
    func testScheduledReportSelectionsUseChipsWithoutPinningNotes() throws {
        let name = "ReportQuotes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.setActiveProfileForTesting("default")
        app.activeSessionId = "chat-1"
        let report = "[Cron job \"Daily\" report: shown in the chat, no reply asked for]\nRain today. Wind tomorrow."
        app.messages = [
            row("daily", .system, report),
            row("acted", .system, "[Cronjob \"Daily\" output]\nCheck weather"),
            row("note", .system, "A note"), row("own", .user, report), row("reply", .assistant, "All clear")
        ]
        let action = ChatQuoteAction(owner: app, handler: app.quoteIntoComposer)
        let view = SelectableTextView.makeTextView()
        view.attributedText = NSAttributedString(string: "Rain today. Wind tomorrow.")
        let host = SelectableTextViewHostView(textView: view)
        host.replyMessageID = "daily"
        defer { withExtendedLifetime(host) {} }
        SelectableTextView.Coordinator.quoteSelection(in: view, range: NSRange(location: 0, length: 4), with: action)
        guard case let .reply(first)? = app.composerQuoteRequest?.content else { return XCTFail("Expected a report chip") }
        app.quoteIntoComposer("Wind", inMessage: "daily")
        guard case let .reply(second)? = app.composerQuoteRequest?.content else { return XCTFail("Expected another chip") }
        let chips = first.adding(second).quotes
        XCTAssertEqual(chips.map(\.text), ["Rain", "Wind"])
        XCTAssertTrue(chips.allSatisfy { $0.messageID == "daily" && $0.isPassage })
        for (id, words) in [("acted", "Check"), ("reply", "clear")] {
            app.quoteIntoComposer(words, inMessage: id)
            guard case let .reply(chip)? = app.composerQuoteRequest?.content else { return XCTFail(id) }
            XCTAssertEqual(chip.quotes.first?.messageID, id)
        }
        for id in ["note", "own", "missing"] {
            app.quoteIntoComposer("words", inMessage: id)
            XCTAssertEqual(app.composerQuoteRequest?.content, .text("> words"))
        }
    }

    @MainActor
    func testReportPassagesJumpAndRecoverFromTheBodyOnly() throws {
        let reference = try XCTUnwrap(ComposerReplyReference(quotes: [
            ComposerQuote(authorName: "H", text: "Rain today", comment: "When?"),
            ComposerQuote(authorName: "H", text: "Yes")
        ]))
        let sent = ComposerReplyReference.outboundText("Details?", hasAttachments: false, replyingTo: reference)
        let transcript = [
            row("daily", .system, "[Cron job \"Daily forecast\" report: shown in the chat, no reply asked for]\nMorning: **Rain** today."),
            row("acted", .system, "[Cronjob \"Check\" output]\n- Yes"),
            row("note", .system, "Rain today"), row("sent", .user, sent), row("later", .assistant, "Rain today")
        ]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Rain today", quotedIn: "sent", in: transcript), "daily")
        XCTAssertNil(AppState.quotedReplyMessageID(quote: "Daily forecast", quotedIn: "sent", in: transcript))
        let restored = AppState.recoveringQuotedReplies(reference, sent: sent, in: transcript)
        XCTAssertEqual(restored.quotes.map(\.messageID), ["daily", "acted"])
        XCTAssertEqual(restored.quotes.map(\.isPassage), [true, true])
        XCTAssertEqual(restored.quotes.first?.comment, "When?")
        let whole = [row("older", .assistant, "Rain today"), row("newer", .system, "[Cronjob \"Daily\" output]\nRain today")]
        let passage = AppState.recoveringQuotedReplies(reference, sent: sent, in: whole).quotes.first
        XCTAssertEqual(passage?.messageID, "newer")
        XCTAssertEqual(passage?.isPassage, true)
    }

    @MainActor
    func testReportSelectionAcrossMarkdownBlocksFindsItsSource() {
        let report = row("report", .system, "[Cronjob \"Daily\" output]\nFirst\n\n# **Second**\n- Third\n> Fourth")
        let text = "First\n\nSecond\nThird\nFourth"
        let sent = ReplyQuoteEnvelope.outboundText(quoting: text, message: "More?")
        let transcript = [row("reply", .assistant, "Second"), report, row("sent", .user, sent)]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: text, quotedIn: "sent", in: transcript), "report")
        let reference = ComposerReplyReference(authorName: "H", text: text)
        let restored = AppState.recoveringQuotedReplies(reference, sent: sent, in: transcript)
        XCTAssertEqual(restored.quotes.first?.messageID, "report")
        XCTAssertEqual(restored.quotes.first?.isPassage, true)
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "First\n# Second", quotedIn: "sent", in: transcript), "report")
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Second", quotedIn: "sent", in: transcript), "reply",
                       "A whole match wins over an ambiguous passage; the envelope has no row ID")
    }

    @MainActor
    func testReportLookupKeepsCodeCommentsAndTableCellSeparators() {
        let reply = row("old", .assistant, "Run:\ngit status\nls -l")
        let report = row("new", .system, "[Cronjob \"Daily\" output]\nBefore\n\n```sh\ngit status\n# ls -l\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |")
        let transcript = [reply, report]
        let code = row("code", .assistant, "```sh\n# Yes\n```")
        XCTAssertNil(AppState.quotedReplyMessageID(quote: "Yes", quotedIn: "sent", in: [code]))
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "git status\nls -l", quotedIn: "sent", in: transcript), "old")
        let text = "Before\n\ngit status\n# ls -l\n\nA | B\n1 | 2"
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: text, quotedIn: "sent", in: transcript), "new")
        let reference = ComposerReplyReference(authorName: "H", text: text)
        let restored = AppState.recoveringQuotedReplies(reference, sent: "", in: transcript)
        XCTAssertEqual(restored.quotes.first?.messageID, "new")
        XCTAssertEqual(restored.quotes.first?.isPassage, true)
    }

    @MainActor
    func testQuotedReplyCardFindsTheNewestMatchingReplyAboveIt() {
        let transcript = [
            row("a1", .assistant, "Same answer"),
            row("u1", .user, "thanks"),
            row("a2", .assistant, "Same answer  \n"),
            row("u2", .user, ReplyQuoteEnvelope.outboundText(quoting: "Same answer", message: "why?")),
            row("a3", .assistant, "Same answer")
        ]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Same answer", quotedIn: "u2", in: transcript), "a2")
        XCTAssertNil(AppState.quotedReplyMessageID(quote: "Gone", quotedIn: "u2", in: transcript))
        XCTAssertEqual(
            AppState.quotedReplyMessageID(quote: "Same answer", quotedIn: "pending-1", in: transcript), "a3",
            "A waiting message isn't in the transcript yet; it comes after everything"
        )
    }

    @MainActor
    func testAPassageCardFindsTheReplyThatHoldsIt() {
        let transcript = [
            row("a1", .assistant, "First answer.\nIt has a passage\nover two lines, and more."),
            row("a2", .assistant, "Other answer"),
            row("u1", .user, "Q")
        ]
        XCTAssertEqual(
            AppState.quotedReplyMessageID(quote: "a passage over two lines", quotedIn: "u1", in: transcript), "a1",
            "A passage is found in the reply it came from, line breaks as drawn"
        )
        XCTAssertNil(AppState.quotedReplyMessageID(quote: "not in any", quotedIn: "u1", in: transcript))
        XCTAssertNil(AppState.quotedReplyMessageID(quote: "ok", quotedIn: "u1", in: [row("a1", .assistant, "It is ok."), row("u1", .user, "Q")]),
                     "A passage under four characters is too common to find its reply by")
        let choices = [row("a1", .assistant, "Pick one:\nYes\nNo"), row("a2", .assistant, "Yesterday it rained."), row("u1", .user, "Q")]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Yes", quotedIn: "u1", in: choices), "a1",
                       "unless it's a whole line of one, as its mark is drawn (#4654's review)")
        let headed = [row("a1", .assistant, "# Yes\nThat works."), row("u1", .user, "Q")]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Yes", quotedIn: "u1", in: headed), "a1",
                       "a heading's line reads as drawn, without its mark")
        let nested = [row("a1", .assistant, "> > Yes\n- [x] No"), row("u1", .user, "Q")]
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "Yes", quotedIn: "u1", in: nested), "a1",
                       "nested quote marks are drawn away too")
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "No", quotedIn: "u1", in: nested), "a1",
                       "and a task's checkbox")
        XCTAssertEqual(AppState.quotedReplyMessageID(quote: "ok", quotedIn: "u1",
                                                     in: [row("a1", .assistant, "1. [ ] ok"), row("u1", .user, "Q")]), "a1",
                       "a numbered task's too")
        let marked = [row("a1", .assistant, "**Keep** your `secrets` safe."), row("u1", .user, "Q")]
        XCTAssertEqual(
            AppState.quotedReplyMessageID(quote: "Keep your secrets", quotedIn: "u1", in: marked), "a1",
            "A selection reads the drawn words, without Markdown's marks"
        )
        let linked = [row("a1", .assistant, "Read [the guide](https://example.com) now."), row("u1", .user, "Q")]
        XCTAssertEqual(
            AppState.quotedReplyMessageID(quote: "Read the guide now", quotedIn: "u1", in: linked), "a1",
            "A link reads as its text"
        )
    }

    @MainActor
    func testRetryAsksFirstOnlyWhenTheLatestTurnRanSteps() {
        let quiet = [row("u1", .user, "hi"), row("t1", .tool, ""), row("a1", .assistant, "x"), row("u2", .user, "again"), row("a2", .assistant, "y")]
        XCTAssertFalse(AppState.latestTurnRanTools(in: quiet), "Steps in an earlier turn don't count")
        let busy = [row("u1", .user, "hi"), row("t1", .tool, ""), row("a1", .assistant, "x")]
        XCTAssertTrue(AppState.latestTurnRanTools(in: busy))
    }

    @MainActor
    func testEditAndResendFindsItsTurnByRowIDOrByItsWords() {
        let snapshot = SessionRewindSnapshot(
            turns: [.init(rowID: 3, text: "same"), .init(rowID: 7, text: "other"), .init(rowID: 9, text: "same")],
            revision: 1,
            generation: 1
        )
        let saved = row("u1", .user, "same", rowId: 3)
        XCTAssertEqual(AppState.rewindTurn(for: saved, in: [saved], snapshot: snapshot)?.rowID, 3)

        // Sent here and not reloaded yet: no row id, so the words find it,
        // counting the same words sent after it.
        let first = row("u1", .user, "same")
        let middle = row("u2", .user, "other")
        let last = row("u3", .user, "same ")
        let transcript = [first, middle, last]
        XCTAssertEqual(AppState.rewindTurn(for: first, in: transcript, snapshot: snapshot)?.rowID, 3)
        XCTAssertEqual(AppState.rewindTurn(for: last, in: transcript, snapshot: snapshot)?.rowID, 9)
        XCTAssertEqual(AppState.rewindTurn(for: middle, in: transcript, snapshot: snapshot)?.rowID, 7)
        XCTAssertNil(AppState.rewindTurn(for: row("u4", .user, "never sent"), in: transcript + [row("u4", .user, "never sent")], snapshot: snapshot))
        XCTAssertNil(AppState.rewindTurn(for: row("u5", .user, "gone", rowId: 42), in: [], snapshot: snapshot))
    }

    @MainActor
    func testRetryIsOnlyOnAReplyThatAnswersTheLastMessage() {
        XCTAssertEqual(AppState.retryableReplyID(in: [row("u1", .user, "hi"), row("a1", .assistant, "x")]), "a1")
        XCTAssertNil(
            AppState.retryableReplyID(in: [row("u1", .user, "hi"), row("a1", .assistant, "x"), row("u2", .user, "unanswered")]),
            "/retry would send the unanswered message, not this reply's"
        )
        XCTAssertNil(AppState.retryableReplyID(in: [row("u1", .user, "hi")]))
    }

    func testRestoredWordsGoAboveTheDraftAndASecondChipJoinsTheQuotes() {
        let typed = ComposerDraft(text: "typed since", attachments: [], replyReference: ComposerReplyReference(authorName: "Hermes", text: "kept"))
        let restored = ComposerDraft(text: "my message", attachments: [], replyReference: ComposerReplyReference(authorName: "Hermes", text: "quoted\nreply"))

        let merged = typed.restoring(restored)

        XCTAssertEqual(merged.text, "my message\n\ntyped since")
        XCTAssertEqual(merged.replyReference?.quotes.map(\.text), ["kept", "quoted\nreply"], "The restored quote comes back as a chip after the one kept")

        let plain = ComposerDraft(text: "", attachments: []).restoring(restored)
        XCTAssertEqual(plain.text, "my message")
        XCTAssertEqual(plain.replyReference?.text, "quoted\nreply", "With no chip in the composer, the restored one comes back as a chip")
    }

    @MainActor
    func testRoomReplyingToCardFindsTheMemberMessageAboveIt() {
        func event(_ seq: Int, _ kind: String, _ text: String) -> GroupEvent {
            GroupEvent(
                roomID: "room",
                seq: seq,
                eventID: "e\(seq)",
                kind: kind,
                actor: GroupActor(kind: "member", id: "atlas", profile: "atlas", displayName: "Atlas", connectionID: nil),
                authorityEpoch: nil,
                payload: ["text": .string(text)],
                createdAt: 0
            )
        }
        let events = [
            event(1, "message.member", "The plan"),
            event(2, "message.user", "The plan"),
            event(3, "message.user", GroupRoomReplyQuote.outboundText(quoting: "The plan", author: "Atlas", message: "why?"))
        ]
        XCTAssertEqual(AppState.quotedRoomMessageID(quote: "The plan", quotedIn: "e3", in: events), "e1", "Only a member's message is quoted")
        XCTAssertNil(AppState.quotedRoomMessageID(quote: "Other", quotedIn: "e3", in: events))
    }

    // MARK: - Several quotes, each with a comment (desktop issue 1672)

    private var threeQuotes: ComposerReplyReference {
        ComposerReplyReference(quotes: [
            ComposerQuote(authorName: "Furina", text: "The first passage,\nover two lines", comment: "Why this one?", messageID: "a1", isPassage: true),
            ComposerQuote(authorName: "Furina", text: "A second passage", messageID: "a2", isPassage: true),
            ComposerQuote(authorName: "Furina", text: "Third", comment: "Line one\n\nLine two after a gap")
        ])!
    }

    func testSeveralQuotesTravelAsANumberedListWithTheirComments() {
        let sent = ComposerReplyReference.outboundText("Thanks!", hasAttachments: false, replyingTo: threeQuotes)
        XCTAssertEqual(sent, [
            QuotedPartsEnvelope.marker,
            "1. > The first passage,",
            "   > over two lines",
            "",
            "   Why this one?",
            "",
            "2. > A second passage",
            "",
            "3. > Third",
            "",
            "   Line one",
            "",
            "   Line two after a gap",
            "",
            "Thanks!"
        ].joined(separator: "\n"), "The desktop sends the same text (quote.test.ts)")
    }

    func testSeveralQuotesReadBackAsTheyWereSent() throws {
        let sent = ComposerReplyReference.outboundText("Thanks!\n\nAnd more.", hasAttachments: false, replyingTo: threeQuotes)
        let parsed = try XCTUnwrap(QuotedPartsEnvelope.parse(sent))
        XCTAssertEqual(parsed.parts, [
            QuotedPartsEnvelope.Part(quote: "The first passage,\nover two lines", comment: "Why this one?"),
            QuotedPartsEnvelope.Part(quote: "A second passage", comment: ""),
            QuotedPartsEnvelope.Part(quote: "Third", comment: "Line one\n\nLine two after a gap")
        ])
        XCTAssertEqual(parsed.message, "Thanks!\n\nAnd more.")
        XCTAssertEqual(QuotedMessage.message(of: sent), "Thanks!\n\nAnd more.")
    }

    func testCopyAndARefusedRowKeepTheComments() {
        let sent = ComposerReplyReference.outboundText("Thanks!\n\nAnd more.", hasAttachments: false, replyingTo: threeQuotes)
        XCTAssertEqual(
            QuotedMessage.ownWords(of: sent),
            "Why this one?\n\nLine one\n\nLine two after a gap\n\nThanks!\n\nAnd more."
        )
        let onlyComment = QuotedPartsEnvelope.outboundText([ComposerQuote(authorName: "H", text: "q", comment: "Why?")], message: "")
        XCTAssertEqual(QuotedMessage.ownWords(of: onlyComment), "Why?", "A message that is only a comment still has words to copy")
        XCTAssertEqual(QuotedMessage.ownWords(of: "plain"), "plain")
    }

    func testAQuoteAddedAgainKeepsBothComments() {
        let here = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", comment: "")])!
        let incoming = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", comment: "Why?")])!
        XCTAssertEqual(here.adding(incoming).quotes.map(\.comment), ["Why?"])
        let commented = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", comment: "Mine")])!
        XCTAssertEqual(commented.adding(incoming).quotes.map(\.comment), ["Mine\n\nWhy?"])
        XCTAssertEqual(incoming.adding(incoming).quotes.map(\.comment), ["Why?"])
        XCTAssertEqual(commented.adding(here).quotes.map(\.comment), ["Mine"])
        let fromReply = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", messageID: "a1", isPassage: true)])!
        XCTAssertEqual(fromReply.adding(incoming).quotes.count, 1, "A quote given back matches one quoted again from its reply")
        let otherReply = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", messageID: "a2", isPassage: true)])!
        XCTAssertEqual(fromReply.adding(otherReply).quotes.count, 2)
        let givenBack = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "q", comment: "Mine")])!
        XCTAssertEqual(givenBack.adding(fromReply).quotes.first?.messageID, "a1", "Quoted again, a chip given back takes its reply, so its mark shows")
        XCTAssertEqual(givenBack.adding(fromReply).quotes.first?.comment, "Mine")
    }

    func testQuotesPastNineKeepTheirComments() throws {
        let many = (1...11).map { ComposerQuote(authorName: "H", text: "q\($0)", comment: "c\($0)") }
        let sent = QuotedPartsEnvelope.outboundText(many, message: "")
        let parsed = try XCTUnwrap(QuotedPartsEnvelope.parse(sent))
        XCTAssertEqual(parsed.parts.count, 11)
        XCTAssertEqual(parsed.parts.last, QuotedPartsEnvelope.Part(quote: "q11", comment: "c11"))
        XCTAssertEqual(parsed.message, "")
    }

    func testOnePlainQuoteKeepsTheReplyingToEnvelope() {
        let one = ComposerReplyReference(authorName: "H", text: "Only this")
        XCTAssertEqual(
            ComposerReplyReference.outboundText("ok", hasAttachments: false, replyingTo: one),
            ReplyQuoteEnvelope.outboundText(quoting: "Only this", message: "ok")
        )
        let commented = one.commenting("note", at: 0)
        XCTAssertTrue(ComposerReplyReference.outboundText("ok", hasAttachments: false, replyingTo: commented).hasPrefix(QuotedPartsEnvelope.marker))
        XCTAssertNil(QuotedPartsEnvelope.parse("\(QuotedPartsEnvelope.marker)\nno list here"))
        XCTAssertNil(QuotedPartsEnvelope.parse("1. > a list the user typed"))
    }

    func testQuotesAddUpOnceEachAndGoOneByOne() {
        let first = ComposerReplyReference(authorName: "H", text: "a", messageID: "m1", isPassage: true)
        let both = first.adding(ComposerReplyReference(authorName: "H", text: "b", messageID: "m1", isPassage: true))
        XCTAssertEqual(both.quotes.map(\.text), ["a", "b"])
        XCTAssertEqual(both.adding(first).quotes.count, 2, "A passage already quoted isn't added twice")
        XCTAssertEqual(both.removingQuote(at: 0)?.quotes.map(\.text), ["b"])
        XCTAssertNil(first.removingQuote(at: 0))
    }

    func testRewoundMessageGivesItsQuotesBackWithTheirComments() throws {
        let sent = ComposerReplyReference.outboundText("hi", hasAttachments: false, replyingTo: threeQuotes)
        let restored = try XCTUnwrap(ComposerReplyReference.restoring(sent, authorName: "Furina"))
        XCTAssertEqual(restored.message, "hi")
        XCTAssertEqual(restored.reference.quotes.map(\.comment), ["Why this one?", "", "Line one\n\nLine two after a gap"])
        let plain = try XCTUnwrap(ComposerReplyReference.restoring(ReplyQuoteEnvelope.outboundText(quoting: "whole", message: "hi"), authorName: "Furina"))
        XCTAssertEqual(plain.reference.quotes.map(\.text), ["whole"])
        XCTAssertNil(ComposerReplyReference.restoring("plain words", authorName: "Furina"))
    }

    /// Issue 4524: words that start like the next numbered quote (`3. >`
    /// after two) are escaped on the way out and read back as the message.
    func testWordsThatLookLikeTheNextQuoteStayTheMessage() throws {
        let two = try XCTUnwrap(ComposerReplyReference(quotes: [
            ComposerQuote(authorName: "H", text: "a"), ComposerQuote(authorName: "H", text: "b")
        ]))
        let sent = ComposerReplyReference.outboundText("3. > not a quote", hasAttachments: false, replyingTo: two)
        XCTAssertTrue(sent.hasSuffix("\n3\\. > not a quote"), sent)
        let parsed = try XCTUnwrap(QuotedPartsEnvelope.parse(sent))
        XCTAssertEqual(parsed.parts.map(\.quote), ["a", "b"])
        XCTAssertEqual(parsed.message, "3. > not a quote")
        // Only the next number is escaped.
        let other = ComposerReplyReference.outboundText("1. > fine", hasAttachments: false, replyingTo: two)
        XCTAssertTrue(other.hasSuffix("\n1. > fine"))
        XCTAssertEqual(QuotedPartsEnvelope.parse(other)?.message, "1. > fine")
    }

    /// Issue 4524: quotes given back by Edit and resend or /undo find the
    /// reply they came from again, a passage as a passage, only among the
    /// replies before the message given back.
    @MainActor
    func testGivenBackQuotesFindTheirRepliesAgain() throws {
        let reference = try XCTUnwrap(ComposerReplyReference(quotes: [
            ComposerQuote(authorName: "H", text: "Rotate the keys every month."),
            ComposerQuote(authorName: "H", text: "Whole answer"),
            ComposerQuote(authorName: "H", text: "Nowhere at all")
        ]))
        let sent = ComposerReplyReference.outboundText("hi", hasAttachments: false, replyingTo: reference)
        let transcript = [
            row("a1", .assistant, "Keep secrets out of logs. Rotate the keys every month."),
            row("a2", .assistant, "Whole answer"),
            row("u1", .user, sent),
            row("a3", .assistant, "Nowhere at all, you said.")
        ]
        let found = AppState.recoveringQuotedReplies(reference, sent: sent, in: transcript)
        XCTAssertEqual(found.quotes.map(\.messageID), ["a1", "a2", nil])
        XCTAssertEqual(found.quotes.map(\.isPassage), [true, false, false])
        XCTAssertEqual(found.quotes.map(\.text), reference.quotes.map(\.text))
        // /undo has already taken the message out: every reply left is
        // before it, the last one included.
        let rewound = [row("u0", .user, "What should I do?"), row("a1", .assistant, "Rotate the keys every month.")]
        XCTAssertEqual(AppState.recoveringQuotedReplies(reference, sent: sent, in: rewound).quotes.first?.messageID, "a1")
    }

    /// Issue 4524: where a passage was selected is kept in a stored draft.
    func testAQuotesOccurrenceIsKeptInAStoredDraft() throws {
        let quote = ComposerQuote(authorName: "H", text: "Restart it.", messageID: "m1", isPassage: true,
                                  occurrence: QuoteOccurrence(block: "abc", index: 1))
        let decoded = try JSONDecoder().decode(ComposerQuote.self, from: JSONEncoder().encode(quote))
        XCTAssertEqual(decoded, quote)
        XCTAssertEqual(decoded.occurrence, QuoteOccurrence(block: "abc", index: 1))
        XCTAssertNil(ComposerQuote(authorName: "H", text: "x", occurrence: QuoteOccurrence(block: "abc", index: 1)).occurrence,
                     "a whole reply has no place in it")
    }

    /// Issue 4524: quoted again at another showing, the chip's mark moves
    /// there and keeps its comment.
    func testQuotingAPassageAgainMovesItsMarkToTheShowingQuotedNow() {
        let first = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "the keys", comment: "Mine",
                                                                  messageID: "m1", isPassage: true)])!
        let second = ComposerReplyReference(quotes: [ComposerQuote(authorName: "H", text: "the keys", messageID: "m1", isPassage: true,
                                                                   occurrence: QuoteOccurrence(block: "abc", index: 1))])!
        let moved = first.adding(second)
        XCTAssertEqual(moved.quotes.count, 1)
        XCTAssertEqual(moved.quotes.first?.occurrence, QuoteOccurrence(block: "abc", index: 1))
        XCTAssertEqual(moved.quotes.first?.comment, "Mine")
        XCTAssertNil(moved.adding(first).quotes.first?.occurrence, "back at the first showing")
    }

    func testQuotesAreKeptWithTheirCommentsInAStoredDraft() throws {
        let data = try JSONEncoder().encode(threeQuotes.quotes)
        let decoded = try JSONDecoder().decode([ComposerQuote].self, from: data)
        XCTAssertEqual(decoded, threeQuotes.quotes)
    }

    func testQuoteCommentSheetCanSubmitSendRequiresCommentOrExistingDraftContent() {
        XCTAssertFalse(ComposerQuoteCommentSheet.canSubmitSend(comment: "", canSendWithoutComment: false))
        XCTAssertFalse(ComposerQuoteCommentSheet.canSubmitSend(comment: "   \n ", canSendWithoutComment: false))
        XCTAssertTrue(ComposerQuoteCommentSheet.canSubmitSend(comment: "Tell me more", canSendWithoutComment: false))
        XCTAssertTrue(ComposerQuoteCommentSheet.canSubmitSend(comment: "", canSendWithoutComment: true))
    }
}
