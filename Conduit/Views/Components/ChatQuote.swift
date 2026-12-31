import SwiftUI

/// Quoting chat text into the composer (issue #385). Two ways in, which
/// add up (desktop issue 1672):
///
/// - Selecting text in a reply and choosing Quote attaches the passage.
/// - The Quote button under a reply attaches the whole reply.
///
/// Each shows as a removable chip over the composer, numbered once there
/// are several, with an optional comment, and the quotes travel with the
/// next message (see `ReplyQuoteEnvelope` and `QuotedPartsEnvelope`). A
/// group room holds one quote, which threads its reply.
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
    /// themselves, as opposed to what they quoted. A Quote envelope's quotes
    /// count, single or numbered, and any `>` line, a
    /// hand-typed quote as much as one from Quote, so a bot named only in a
    /// quote is never taken as mentioned. Line breaks come back as `\n`.
    static func removingQuotedLines(from text: String) -> String {
        // A numbered quote's first line (`1. > …`) is a quote too: the
        // envelope's quotes come out first, comments and message stay.
        // Line endings first, so a pasted CRLF envelope parses too.
        QuotedMessage.ownWords(of: text.replacingOccurrences(of: "\r\n", with: "\n"))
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
            written: { TranscriptDirectives.cardPreviewNote($0) },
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

/// Several quotes, or one with a comment, as they travel (desktop issue
/// 1672): a marker line, each quote as a numbered list item holding the
/// quote and, under it, the comment, then the user's own words. Plain
/// Markdown, so Hermes and a client that doesn't parse it read a numbered
/// list of quotes; Conduit draws a numbered card for each. One quote with
/// no comment keeps `ReplyQuoteEnvelope`. The desktop writes and reads the
/// same text (desktop/src/renderer/src/state/quote.ts).
///
///     [Replying to parts of earlier messages]
///     1. > the first passage,
///        > line by line
///
///        what the user says about it
///
///     2. > the second passage
///
///     the user's message
enum QuotedPartsEnvelope {
    /// Protocol text, deliberately not localized, as `ReplyQuoteEnvelope.marker`.
    static let marker = "[Replying to parts of earlier messages]"

    struct Part: Equatable {
        let quote: String
        /// "" when the user wrote none.
        let comment: String
    }

    static func outboundText(_ quotes: [ComposerQuote], message: String) -> String {
        var lines = [marker]
        var number = 0
        for quote in quotes {
            let quoted = ChatQuote.blockquote(quote.text)
            guard !quoted.isEmpty else { continue }
            number += 1
            let head = "\(number). "
            let pad = String(repeating: " ", count: head.count)
            let quotedLines = quoted.components(separatedBy: "\n")
            lines.append(head + quotedLines[0])
            lines.append(contentsOf: quotedLines.dropFirst().map { pad + $0 })
            let comment = commentLines(quote.comment)
            if !comment.isEmpty {
                lines.append("")
                lines.append(contentsOf: comment.map { $0.isEmpty ? "" : pad + $0 })
            }
            lines.append("")
        }
        guard number > 0 else { return message }
        return lines.joined(separator: "\n") + "\n" + escapingNextItem(message, after: number)
    }

    /// The user's words, with a first line that would read as the next
    /// quote (`3. >` after two) escaped as Markdown escapes a list number,
    /// `3\. >`: Markdown still draws `3. >`, and a reader takes it as the
    /// message (issue 4524). `parse` takes the backslash off again.
    private static func escapingNextItem(_ message: String, after count: Int) -> String {
        let number = "\(count + 1)"
        guard message.hasPrefix(number + ". >") else { return message }
        return number + "\\" + message.dropFirst(number.count)
    }

    /// A comment's lines, trailing spaces and surrounding blank lines dropped.
    private static func commentLines(_ comment: String) -> [String] {
        let lines = comment
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        guard let first = lines.firstIndex(where: { !$0.isEmpty }),
              let last = lines.lastIndex(where: { !$0.isEmpty }) else { return [] }
        return Array(lines[first...last])
    }

    /// A sent message's numbered quotes, their comments and the user's own
    /// words, or nil when `content` is not this envelope.
    static func parse(_ content: String) -> (parts: [Part], message: String)? {
        guard content.hasPrefix(marker + "\n") else { return nil }
        let lines = content.dropFirst(marker.count + 1)
            .components(separatedBy: "\n")
        var parts: [Part] = []
        var i = 0
        func unquoted(_ line: Substring) -> String {
            let rest = line.dropFirst()
            return String(rest.hasPrefix(" ") ? rest.dropFirst() : rest)
        }
        while true {
            let head = "\(parts.count + 1). "
            // Items after the first stand after a blank line.
            if !parts.isEmpty, i + 1 < lines.count, lines[i].isEmpty, lines[i + 1].hasPrefix(head + ">") { i += 1 }
            guard i < lines.count, lines[i].hasPrefix(head + ">") else { break }
            let pad = String(repeating: " ", count: head.count)
            var quote = [unquoted(lines[i].dropFirst(head.count))]
            i += 1
            while i < lines.count, lines[i].hasPrefix(pad + ">") {
                quote.append(unquoted(lines[i].dropFirst(pad.count)))
                i += 1
            }
            // The comment: lines indented under the item, after a blank
            // line; blank lines inside it are kept.
            var comment: [String] = []
            while i < lines.count, lines[i].isEmpty {
                var next = i
                while next < lines.count, lines[next].isEmpty { next += 1 }
                guard next < lines.count, lines[next].hasPrefix(pad),
                      lines[next].contains(where: { !$0.isWhitespace }) else { break }
                if !comment.isEmpty { comment.append(contentsOf: Array(repeating: "", count: next - i)) }
                i = next
                while i < lines.count, lines[i].hasPrefix(pad), lines[i].contains(where: { !$0.isWhitespace }) {
                    comment.append(String(lines[i].dropFirst(pad.count)))
                    i += 1
                }
            }
            parts.append(Part(quote: quote.joined(separator: "\n"), comment: comment.joined(separator: "\n")))
        }
        guard !parts.isEmpty else { return nil }
        if i < lines.count {
            guard lines[i].isEmpty else { return nil }
            i += 1
        }
        let message = lines[i...].joined(separator: "\n")
        let number = "\(parts.count + 1)"
        // The writer's escape (`escapingNextItem`): a message typed as
        // "3\. >" itself reads back as "3. >", which no envelope can tell
        // apart; the desktop reads it the same way.
        guard message.hasPrefix(number + "\\. >") else { return (parts, message) }
        return (parts, number + message.dropFirst(number.count + 1))
    }
}

/// A sent message's quotes and the user's own words, from either envelope.
enum QuotedMessage {
    /// The quoted words of each quote, its comment ("" when none), and the
    /// message, or nil when `content` quotes nothing.
    static func parse(_ content: String) -> (parts: [QuotedPartsEnvelope.Part], message: String)? {
        if let parts = QuotedPartsEnvelope.parse(content) { return parts }
        guard let reply = ReplyQuoteEnvelope.parse(content) else { return nil }
        return ([QuotedPartsEnvelope.Part(quote: reply.quote, comment: "")], reply.message)
    }

    /// The user's own words: `content` without the quotes it carries.
    static func message(of content: String) -> String {
        parse(content)?.message ?? content
    }

    /// Everything the user wrote: each quote's comment, in order, then the
    /// message. What Copy takes and a refused row shows, so a message that
    /// is only comments still has words.
    static func ownWords(of content: String) -> String {
        guard let parsed = parse(content) else { return content }
        let comments = parsed.parts.map(\.comment).filter { $0.contains(where: { !$0.isWhitespace }) }
        return (comments + [parsed.message]).filter { $0.contains(where: { !$0.isWhitespace }) }
            .joined(separator: "\n\n")
    }
}

/// One quote waiting in the composer: a whole reply (its Quote button) or a
/// passage selected in it, with the comment the user writes under it.
/// Where in its reply a passage selected inside one block was (issue
/// 4524): that block, by `PinnedPassageMatch.blockKey`, and which of its
/// matches, from 0, so neither another showing in the block nor a copy in
/// another block is marked.
struct QuoteOccurrence: Equatable, Codable {
    let block: String
    let index: Int
}

struct ComposerQuote: Equatable, Codable {
    let authorName: String
    let text: String
    var comment: String
    /// The reply it came from, where a passage is marked with its number
    /// while it waits. Nil for a quote from anywhere else.
    let messageID: String?
    /// A passage of that reply rather than all of it.
    let isPassage: Bool
    /// Which of the passage's places in its reply was selected, for one
    /// selected inside a block: the mark goes there only.
    let occurrence: QuoteOccurrence?
    /// Worked out once: the chip re-renders with every composer update.
    let excerpt: String

    init(authorName: String, text: String, comment: String = "", messageID: String? = nil, isPassage: Bool = false,
         occurrence: QuoteOccurrence? = nil) {
        self.authorName = authorName
        self.text = text
        self.comment = comment
        self.messageID = messageID
        self.isPassage = isPassage
        self.occurrence = isPassage ? occurrence : nil
        self.excerpt = ChatQuote.excerpt(of: text)
    }

    private enum CodingKeys: String, CodingKey {
        case authorName, text, comment, messageID, isPassage, occurrence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            authorName: try container.decode(String.self, forKey: .authorName),
            text: try container.decode(String.self, forKey: .text),
            comment: try container.decodeIfPresent(String.self, forKey: .comment) ?? "",
            messageID: try container.decodeIfPresent(String.self, forKey: .messageID),
            isPassage: try container.decodeIfPresent(Bool.self, forKey: .isPassage) ?? false,
            occurrence: try container.decodeIfPresent(QuoteOccurrence.self, forKey: .occurrence)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(authorName, forKey: .authorName)
        try container.encode(text, forKey: .text)
        if !comment.isEmpty { try container.encode(comment, forKey: .comment) }
        try container.encodeIfPresent(messageID, forKey: .messageID)
        if isPassage { try container.encode(true, forKey: .isPassage) }
        try container.encodeIfPresent(occurrence, forKey: .occurrence)
    }

    var hasComment: Bool {
        comment.contains(where: { !$0.isWhitespace })
    }
}

/// The quotes attached to the next message (the composer's chips): one or
/// more, in the order quoted. A room's reply holds one, with its thread.
struct ComposerReplyReference: Equatable {
    /// Never empty.
    let quotes: [ComposerQuote]
    /// A room message's thread: the reply goes in it, so the host reads it
    /// as part of that conversation. Nil in a chat.
    let threadID: String?

    init(authorName: String, text: String, threadID: String? = nil, messageID: String? = nil, isPassage: Bool = false,
         occurrence: QuoteOccurrence? = nil) {
        self.quotes = [ComposerQuote(authorName: authorName, text: text, messageID: messageID, isPassage: isPassage,
                                     occurrence: occurrence)]
        self.threadID = threadID
    }

    /// Nil for no quotes.
    init?(quotes: [ComposerQuote], threadID: String? = nil) {
        guard !quotes.isEmpty else { return nil }
        self.quotes = quotes
        self.threadID = threadID
    }

    /// The first quote's: a room's one quote, or what a single chip shows.
    var authorName: String { quotes[0].authorName }
    var text: String { quotes[0].text }
    var excerpt: String { quotes[0].excerpt }

    /// The quotes with `other`'s added after them; one already here isn't
    /// added twice, and keeps both comments.
    func adding(_ other: ComposerReplyReference) -> ComposerReplyReference {
        var combined = quotes
        for quote in other.quotes {
            // A quote given back by Edit and resend or /undo has no reply id:
            // it's the same as one quoted again from its reply.
            guard let index = combined.firstIndex(where: {
                $0.text == quote.text && ($0.messageID == quote.messageID || $0.messageID == nil || quote.messageID == nil)
            }) else {
                combined.append(quote)
                continue
            }
            // Quoted again from its reply: the chip takes the reply, so its
            // mark shows, and the showing quoted now, so the mark moves there.
            if let messageID = quote.messageID {
                let was = combined[index]
                combined[index] = ComposerQuote(authorName: was.authorName, text: was.text, comment: was.comment, messageID: messageID,
                                                isPassage: quote.isPassage, occurrence: quote.occurrence)
            }
            let here = combined[index].comment.trimmingCharacters(in: .whitespacesAndNewlines)
            let incoming = quote.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if here.isEmpty {
                combined[index].comment = quote.comment
            } else if !incoming.isEmpty && incoming != here {
                combined[index].comment = combined[index].comment + "\n\n" + quote.comment
            }
        }
        return ComposerReplyReference(quotes: combined, threadID: threadID) ?? self
    }

    /// Without the quote at `index`; nil when it was the last.
    func removingQuote(at index: Int) -> ComposerReplyReference? {
        guard quotes.indices.contains(index) else { return self }
        var remaining = quotes
        remaining.remove(at: index)
        return ComposerReplyReference(quotes: remaining, threadID: threadID)
    }

    /// With `comment` under the quote at `index`.
    func commenting(_ comment: String, at index: Int) -> ComposerReplyReference {
        guard quotes.indices.contains(index) else { return self }
        var changed = quotes
        changed[index].comment = comment
        return ComposerReplyReference(quotes: changed, threadID: threadID) ?? self
    }

    /// The quotes a sent message carried, back as the composer holds them
    /// (Edit and resend, /undo), with its own words; nil when it quotes
    /// nothing.
    static func restoring(_ content: String, authorName: String) -> (reference: ComposerReplyReference, message: String)? {
        guard let parsed = QuotedMessage.parse(content),
              let reference = ComposerReplyReference(quotes: parsed.parts.map {
                  ComposerQuote(authorName: authorName, text: $0.quote, comment: $0.comment)
              }) else { return nil }
        return (reference, parsed.message)
    }

    /// The text to submit for `draft`. A slash command is left alone: the
    /// quotes stay attached for the next message instead. One quote with
    /// no comment goes as `ReplyQuoteEnvelope`, more (or a comment) as
    /// `QuotedPartsEnvelope`.
    static func outboundText(
        _ draft: String,
        hasAttachments: Bool,
        replyingTo reference: ComposerReplyReference?
    ) -> String {
        guard let reference, appliesToDraft(draft, hasAttachments: hasAttachments) else { return draft }
        if reference.quotes.count == 1, !reference.quotes[0].hasComment {
            return ReplyQuoteEnvelope.outboundText(quoting: reference.text, message: draft)
        }
        return QuotedPartsEnvelope.outboundText(reference.quotes, message: draft)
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
        /// Text already a Markdown blockquote, added to the draft (an own
        /// message's Quote, an expired question's answer).
        case text(String)
        /// A reply or a passage of it, attached to the next message as a
        /// chip, after any already there.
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
    /// The selected text, and the reply it was selected in when known.
    /// Where in its block it was selected, for a selection inside one.
    @EqualityIgnored private var handler: @MainActor (String, String?, QuoteOccurrence?) -> Void

    init(
        owner: AnyObject,
        isAvailable: @escaping @MainActor () -> Bool = { true },
        handler: @escaping @MainActor (String, String?, QuoteOccurrence?) -> Void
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
    func callAsFunction(_ text: String, inMessage messageID: String? = nil, occurrence: QuoteOccurrence? = nil) {
        handler(text, messageID, occurrence)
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

/// The composer's quote whose comment sheet is open, by its place among
/// the chips.
struct ComposerQuoteEditTarget: Identifiable, Equatable {
    let index: Int
    var id: Int { index }
}

/// A quote's number, on its chip, its card and its mark in the reply.
struct QuoteNumberBadge: View {
    let number: Int
    var onAccentSurface = false
    /// Read aloud as "Quote 2" where nothing else around it says the
    /// number (a sent message's cards); hidden where the chip's label does.
    var spoken = false

    var body: some View {
        Text(String(number))
            .scaledFont(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(onAccentSurface ? Color.conduitAccent : .white)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(onAccentSurface ? Color.white : Color.conduitAccent, in: Capsule())
            .accessibilityLabel(AppLocalization.string("Quote \(String(number))"))
            .accessibilityHidden(!spoken)
    }
}

/// A quote's comment (desktop issue 1672): the whole quote to read, a field
/// for what the user says about it, and Remove. Done keeps the comment in the
/// composer; Send (or ⌘↩ on an iPad keyboard) saves it and sends right away;
/// Cancel leaves it as it was.
struct ComposerQuoteCommentSheet: View {
    let number: Int
    let quote: ComposerQuote
    let onSave: (String) -> Void
    let onRemove: () -> Void
    var canSendWithoutComment = false
    var onSend: ((String) -> Void)?
    @State private var comment: String
    @FocusState private var commentFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(
        number: Int,
        quote: ComposerQuote,
        onSave: @escaping (String) -> Void,
        onRemove: @escaping () -> Void,
        canSendWithoutComment: Bool = false,
        onSend: ((String) -> Void)? = nil
    ) {
        self.number = number
        self.quote = quote
        self.onSave = onSave
        self.onRemove = onRemove
        self.canSendWithoutComment = canSendWithoutComment
        self.onSend = onSend
        _comment = State(initialValue: quote.comment)
    }

    static func canSubmitSend(comment: String, canSendWithoutComment: Bool) -> Bool {
        canSendWithoutComment || !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSubmitSend: Bool {
        Self.canSubmitSend(comment: comment, canSendWithoutComment: canSendWithoutComment)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(quote.text)
                        .scaledFont(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } header: {
                    Text(AppLocalization.string("Replying to \(quote.authorName)"))
                }
                Section {
                    TextField(AppLocalization.string("Add a comment (optional)"), text: $comment, axis: .vertical)
                        .typedTextFont()
                        .lineLimit(2...6)
                        .focused($commentFocused)
                }
                if let onSend {
                    Section {
                        Button {
                            let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
                            dismiss()
                            onSend(trimmed)
                        } label: {
                            Label(AppLocalization.string("Send"), systemImage: "arrow.up.circle.fill")
                        }
                        .disabled(!canSubmitSend)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                Section {
                    Button(role: .destructive) {
                        onRemove()
                        dismiss()
                    } label: {
                        Text(AppLocalization.string("Remove quote \(String(number))"))
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Quote \(String(number))"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) {
                        onSave(comment.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                }
            }
            .onAppear { commentFocused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The numbered quotes at the top of a sent message (desktop issue 1672):
/// a card for each, a tap away from the reply it quoted, with the comment
/// the user wrote under it.
struct QuotedPartsCards: View {
    let parts: [QuotedPartsEnvelope.Part]
    /// On the accent-colored user bubble the cards use white text.
    var onAccentSurface = true
    /// The message the cards head, for their jump to what they quoted.
    var quotedIn: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        QuoteNumberBadge(number: index + 1, onAccentSurface: onAccentSurface, spoken: true)
                        ReplyReferenceQuoteCard(quote: part.quote, onAccentSurface: onAccentSurface, quotedIn: quotedIn)
                    }
                    if !part.comment.isEmpty {
                        Text(part.comment)
                            // As its field does while it's typed.
                            .typedTextFont(.subheadline, default: .subheadline)
                            .foregroundStyle(onAccentSurface ? Color.white : Color.primary)
                            .padding(.leading, 24)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
