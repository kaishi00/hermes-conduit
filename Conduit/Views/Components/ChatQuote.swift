import SwiftUI

/// Quoting chat text into the composer (issue #385). Two ways in:
///
/// - Selecting text in the transcript and choosing Quote puts the selection
///   in the draft as a Markdown blockquote, ready for a reply underneath.
/// - The Quote button under a reply attaches the whole reply instead: the
///   composer shows a removable "Replying to…" chip and the reply travels
///   with the next message (see `ReplyQuoteEnvelope`).
enum ChatQuote {
    /// `text` as a Markdown blockquote: every line gets `> `, blank lines a
    /// bare `>` so the quote stays one block. Indentation is kept (code and
    /// nested lists in a quoted reply), trailing spaces and surrounding blank
    /// lines are dropped; text with nothing to quote gives "".
    static func blockquote(_ text: String) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        guard let first = lines.firstIndex(where: { !$0.isEmpty }),
              let last = lines.lastIndex(where: { !$0.isEmpty }) else { return "" }
        return lines[first...last]
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
    }

    /// A question Hermes stopped waiting for, answered in a message (issue
    /// 2850): the question as a quote, with `answer` under it. An open
    /// question (no answer) is the quote alone, the reply left to the user.
    /// "" when there is no question to quote.
    static func answering(_ question: String, with answer: String?) -> String {
        let quote = blockquote(question)
        guard !quote.isEmpty else { return "" }
        let answer = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return answer.isEmpty ? quote : "\(quote)\n\n\(answer)"
    }

    /// The draft with `quote` added after whatever is already typed, then an
    /// empty line so the reply starts underneath it.
    static func inserting(_ quote: String, into draft: String) -> String {
        guard !quote.isEmpty else { return draft }
        let kept = draft.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return kept.isEmpty ? "\(quote)\n\n" : "\(kept)\n\n\(quote)\n\n"
    }

    /// `text` without its Markdown quote lines: what the sender wrote
    /// themselves, as opposed to what they quoted. Any `>` line counts, a
    /// hand-typed quote as much as one from Quote, so a bot named only in a
    /// quote is never taken as mentioned. Line breaks come back as `\n`.
    static func removingQuotedLines(from text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .filter { !$0.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix(">") }
            .joined(separator: "\n")
    }

    /// A one-line plain-text preview of a Markdown reply for the chips:
    /// code fences, heading and list markers and emphasis are dropped, so
    /// "## Plan" previews as "Plan".
    static func excerpt(of markdown: String, limit: Int = 200) -> String {
        var words: [String] = []
        var length = 0
        // A Desktop card reads as what it is, a preview as its file (#1522).
        let markdown = TranscriptDirectives.rewriting(
            markdown,
            preview: { TranscriptDirectives.fileName($0) },
            card: { _ in DesktopCardDirective.previewNote },
            page: ReplyHTML.previewNote,
            pulse: { $0.previewNote }
        )
        for rawLine in markdown.components(separatedBy: .newlines) {
            // Enough for the preview; the rest of a long reply isn't excerpted.
            if length > limit { break }
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { continue }
            line = line.replacingOccurrences(
                of: "^(?:>\\s*)*(?:#{1,6}\\s+|[-*+]\\s+(?:\\[[ xX]\\]\\s+)?|\\d+[.)]\\s+)?",
                with: "",
                options: .regularExpression
            )
            line = line.replacingOccurrences(of: "\\*\\*|__|`", with: "", options: .regularExpression)
            if !line.isEmpty {
                words.append(line)
                length += line.count + 1
            }
        }
        let joined = words.joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard joined.count > limit else { return joined }
        return String(joined.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// The whole-reply quote as it travels to Hermes. The reply is sent ahead
/// of the user's words, behind a fixed marker line, as a Markdown quote:
///
///     [Replying to your earlier message]
///     > the earlier reply,
///     > line by line
///
///     the user's message
///
/// Hermes stores the text as sent, so the optimistic bubble and the saved
/// row match, and `parse` turns either back into a compact "Replying to"
/// card instead of repeating the whole reply in the user's bubble. Other
/// clients simply show the quote.
enum ReplyQuoteEnvelope {
    /// Protocol text, deliberately not localized: it is what Hermes and its
    /// model read, and what `parse` recognizes on reload.
    static let marker = "[Replying to your earlier message]"

    static func outboundText(quoting reply: String, message: String) -> String {
        let quote = ChatQuote.blockquote(reply)
        guard !quote.isEmpty else { return message }
        return "\(marker)\n\(quote)\n\n\(message)"
    }

    /// Splits a sent message back into the quoted reply (unquoted) and the
    /// user's own words, or nil when `content` is not an envelope.
    static func parse(_ content: String) -> (quote: String, message: String)? {
        guard content.hasPrefix(marker + "\n") else { return nil }
        var lines = content.dropFirst(marker.count + 1)
            .split(separator: "\n", omittingEmptySubsequences: false)[...]
        var quoted: [Substring] = []
        while let line = lines.first, line.hasPrefix(">") {
            let unquoted = line.dropFirst()
            quoted.append(unquoted.hasPrefix(" ") ? unquoted.dropFirst() : unquoted)
            lines = lines.dropFirst()
        }
        guard !quoted.isEmpty else { return nil }
        if let separator = lines.first {
            guard separator.isEmpty else { return nil }
            lines = lines.dropFirst()
        }
        return (quoted.joined(separator: "\n"), lines.joined(separator: "\n"))
    }
}

/// A whole earlier reply attached to the next message (the composer's
/// "Replying to…" chip).
struct ComposerReplyReference: Equatable {
    let authorName: String
    let text: String
    /// Worked out once: the chip re-renders with every composer update.
    let excerpt: String
    /// A room message's thread: the reply goes in it, so the host reads it
    /// as part of that conversation. Nil in a chat.
    let threadID: String?

    init(authorName: String, text: String, threadID: String? = nil) {
        self.authorName = authorName
        self.text = text
        self.excerpt = ChatQuote.excerpt(of: text)
        self.threadID = threadID
    }

    /// The text to submit for `draft`. A slash command is left alone: the
    /// reply stays attached for the next message instead.
    static func outboundText(
        _ draft: String,
        hasAttachments: Bool,
        replyingTo reference: ComposerReplyReference?
    ) -> String {
        guard let reference, appliesToDraft(draft, hasAttachments: hasAttachments) else { return draft }
        return ReplyQuoteEnvelope.outboundText(quoting: reference.text, message: draft)
    }

    /// False only for what AppState runs as a slash command: a `/` and a
    /// command name, with no attachments. A bare `/`, or a `/…` sent with an
    /// attachment, goes out as a message and carries the reply.
    static func appliesToDraft(_ draft: String, hasAttachments: Bool) -> Bool {
        guard !hasAttachments else { return true }
        let trimmed = draft.drop(while: { $0.isWhitespace })
        guard trimmed.hasPrefix("/") else { return true }
        return trimmed.drop(while: { $0 == "/" }).allSatisfy { $0.isWhitespace }
    }
}

/// One quote on its way from the transcript to the composer. Each request
/// has its own id, so quoting the same text twice still lands twice.
struct ComposerQuoteRequest: Equatable {
    enum Content: Equatable {
        /// Selected text, already a Markdown blockquote, added to the draft.
        case text(String)
        /// A whole reply, attached to the next message as a chip.
        case reply(ComposerReplyReference)
    }

    let id = UUID()
    let content: Content
}

/// A "Replying to" card's tap: the reply it quoted, for the chat or room
/// on screen to scroll to. Each tap has its own id, so tapping the same
/// card again still goes.
struct QuotedReplyJump: Equatable {
    let id = UUID()
    let messageID: String
}

/// Finds the reply a "Replying to" card quoted and scrolls to it: given the
/// quote and the message the card heads, false when the transcript doesn't
/// hold it. A chat and a room each provide one; equal by owner, as
/// ChatQuoteAction, so rows don't re-render when it is made again.
struct QuotedReplyJumpAction: Equatable {
    private let owner: ObjectIdentifier
    @EqualityIgnored private var handler: @MainActor (String, String) -> Bool

    init(owner: AnyObject, handler: @escaping @MainActor (String, String) -> Bool) {
        self.owner = ObjectIdentifier(owner)
        self.handler = handler
    }

    @MainActor
    func callAsFunction(quote: String, quotedIn messageID: String) -> Bool {
        handler(quote, messageID)
    }
}

private struct QuotedReplyJumpActionKey: EnvironmentKey {
    static let defaultValue: QuotedReplyJumpAction? = nil
}

extension EnvironmentValues {
    var quotedReplyJump: QuotedReplyJumpAction? {
        get { self[QuotedReplyJumpActionKey.self] }
        set { self[QuotedReplyJumpActionKey.self] = newValue }
    }
}

/// Puts selected chat text into the composer as a quote. Only the chat
/// screen provides one, so text outside a chat (Kanban logs, voice sheets,
/// the selection fixture) shows no Quote action. Equal by owner, so a
/// re-created value does not count as an environment change and re-run
/// every transcript text view's update. Whether Quote is on right now (the
/// composer can be locked) is asked when the menu or pill appears, for the
/// same reason.
struct ChatQuoteAction: Equatable {
    private let owner: ObjectIdentifier
    @EqualityIgnored private var availability: @MainActor () -> Bool
    @EqualityIgnored private var handler: @MainActor (String) -> Void

    init(
        owner: AnyObject,
        isAvailable: @escaping @MainActor () -> Bool = { true },
        handler: @escaping @MainActor (String) -> Void
    ) {
        self.owner = ObjectIdentifier(owner)
        self.availability = isAvailable
        self.handler = handler
    }

    @MainActor
    var isAvailable: Bool {
        availability()
    }

    @MainActor
    func callAsFunction(_ text: String) {
        handler(text)
    }
}

private struct ChatQuoteActionKey: EnvironmentKey {
    static let defaultValue: ChatQuoteAction? = nil
}

extension EnvironmentValues {
    var chatQuoteAction: ChatQuoteAction? {
        get { self[ChatQuoteActionKey.self] }
        set { self[ChatQuoteActionKey.self] = newValue }
    }
}

/// The compact "Replying to" card at the top of a sent message that quoted
/// a whole reply.
struct ReplyReferenceQuoteCard: View {
    /// Worked out when the card is made, not on every `body` call.
    private let excerpt: String
    /// On the accent-colored user bubble the card uses white text.
    private let onAccentSurface: Bool
    /// Whose message it quoted, in a group room, where there are several.
    private let authorName: String?
    private let quote: String
    /// The message the card heads: in a chat or a room, a tap scrolls to
    /// the reply it quoted (issue 1420).
    private let quotedIn: String?
    @Environment(\.quotedReplyJump) private var jump

    init(quote: String, onAccentSurface: Bool = true, authorName: String? = nil, quotedIn: String? = nil) {
        self.excerpt = ChatQuote.excerpt(of: quote)
        self.onAccentSurface = onAccentSurface
        self.authorName = authorName
        self.quote = quote
        self.quotedIn = quotedIn
    }

    var body: some View {
        if let quotedIn, let jump {
            Button {
                if jump(quote: quote, quotedIn: quotedIn) {
                    Haptics.selection()
                } else {
                    // Taken back, or older than the history loaded.
                    Haptics.warning()
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: AppLocalization.string("Couldn't find the quoted reply in the loaded chat.", table: .chat)
                    )
                }
            } label: {
                card
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(AppLocalization.string("Shows the reply it quoted.", table: .chat)))
        } else {
            card
        }
    }

    private var card: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(primaryColor.opacity(0.7))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                Label(
                    authorName.map { AppLocalization.string("Replying to \($0)") } ?? AppLocalization.string("Replying to", table: .chat),
                    systemImage: "quote.bubble"
                )
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(primaryColor)
                Text(excerpt)
                    .scaledFont(.footnote)
                    .foregroundStyle(primaryColor.opacity(0.82))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(primaryColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var primaryColor: Color {
        onAccentSurface ? .white : .primary
    }
}
