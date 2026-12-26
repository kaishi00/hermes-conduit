//
//  TranscriptDirectives.swift
//  Conduit
//
//  Hermes Desktop's transcript directives in a reply: `::preview{file="…"}`
//  (HTMLPreviewBlock draws it) and a Desktop plugin's card such as
//  hermes-rich-ui's `::richui{id="…"}` (DesktopCardBlock shows it, #1522).
//  Foundation only: the Watch names them for its voice models too.
//

import Foundation

/// Finds Hermes Desktop's transcript directives in a line of a reply. The
/// grammar follows Hermes Desktop's (lib/transcript-directives.ts): the
/// directive starts a word (so `std::preview` isn't one), attributes are
/// `key="value"` or `key='value'`, and a preview without a file stays the
/// text it is. `::preview{file="…"}` draws its file; any other directive is
/// a Desktop plugin's card (#1522), which Conduit names instead of showing
/// the raw line. The plugin's own `::conduit-board{id="…"}` says where a
/// conduit_show board goes in the reply. It is no segment, and nothing says
/// or shows it: the chat cuts the reply there and draws the board between
/// the two parts (`pieces`, issue 3215), and every other surface draws the
/// board from the tool call or not at all. The plugin's
/// `::conduit-pulse{id="…" at="…"}` ends a reply whose turn added something
/// to Pulse, or `{error="…"}` when it couldn't (issue 4193): it is a card
/// segment the chat draws as one line (`PulseAddedDirective`), and a surface
/// that reads the reply says it in its own words or leaves it out.
enum TranscriptDirectives {
    /// The directive the plugin's Desktop half draws (notifier's desktop/plugin.js).
    static let conduitBoardName = "conduit-board"
    /// The plugin's line for what a turn added to Pulse (notifier's pulse_tag).
    static let conduitPulseName = "conduit-pulse"

    enum Segment: Equatable {
        case text(String)
        case preview(file: String)
        case desktopCard(DesktopCardDirective)
        /// A Live Page the plugin keeps (`::page{id="…"}`, PagesClient).
        case page(PageDirective)
    }

    private static let directiveExpression = try! NSRegularExpression(
        pattern: #"(?:^|(?<=\s))::([A-Za-z][\w-]{0,63})\{([^{}\n]{0,1024})\}"#
    )
    private static let attributeExpression = try! NSRegularExpression(
        pattern: #"([A-Za-z][\w-]{0,63})=(?:"([^"]*)"|'([^']*)')"#
    )
    /// A plugin's directive is only attributes, at least one, so prose and
    /// CSS (`::selection{color:red}`) stay text.
    private static let attributesOnlyExpression = try! NSRegularExpression(
        pattern: #"^\s*(?:[A-Za-z][\w-]{0,63}=(?:"[^"]*"|'[^']*')\s*)+$"#
    )
    private static let htmlExpression = try! NSRegularExpression(
        pattern: #"\.(?:html?|xhtml)$"#,
        options: [.caseInsensitive]
    )

    /// The line split into text, previews and Desktop cards, or nil when it
    /// holds none. A line that was only a hidden board is empty.
    static func segments(in line: String) -> [Segment]? {
        guard line.contains("::") else { return nil }
        let nsLine = line as NSString
        var segments: [Segment] = []
        var cursor = 0
        let codeSpans = inlineCodeSpans(in: line)
        for match in directiveExpression.matches(in: line, range: NSRange(location: 0, length: nsLine.length)) {
            // One in a code span is an example.
            guard !codeSpans.contains(where: { $0.location < match.range.location && match.range.location < NSMaxRange($0) }) else { continue }
            let name = nsLine.substring(with: match.range(at: 1))
            let body = nsLine.substring(with: match.range(at: 2))
            let segment: Segment
            if name == conduitBoardName {
                // Conduit's own board for Desktop: hidden, with the text around it kept.
                // Only attributes make one, as for a plugin's card.
                guard isAttributesOnly(body) else { continue }
                appendText(nsLine.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), to: &segments)
                cursor = NSMaxRange(match.range)
                continue
            } else if name == "page" {
                // Quoted as every directive is, or written bare (`id=abc v=2`).
                guard let page = PageDirective(body: body, attributes: attributes(in: body)) else { continue }
                segment = .page(page)
            } else if name == "preview" {
                guard let file = attributes(in: body)["file"]?.trimmingCharacters(in: .whitespaces),
                      !file.isEmpty else { continue }
                segment = .preview(file: file)
            } else {
                guard isAttributesOnly(body) else { continue }
                segment = .desktopCard(DesktopCardDirective(
                    name: name,
                    attributes: attributes(in: body),
                    source: nsLine.substring(with: match.range)
                ))
            }
            appendText(nsLine.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), to: &segments)
            segments.append(segment)
            cursor = NSMaxRange(match.range)
        }
        guard cursor > 0 else { return nil }
        appendText(nsLine.substring(from: cursor), to: &segments)
        // Text either side of a hidden board line reads as one run.
        return segments.reduce(into: []) { joined, segment in
            if case .text(let next) = segment, case .text(let previous)? = joined.last {
                joined[joined.count - 1] = .text(previous + " " + next)
            } else {
                joined.append(segment)
            }
        }
    }

    /// Whether the file draws in place; anything else gets a file card.
    static func isHTML(_ path: String) -> Bool {
        htmlExpression.firstMatch(in: path, range: NSRange(location: 0, length: (path as NSString).length)) != nil
    }

    /// `text` for a voice model telling the user about a reply: it can say
    /// a file or a card is in the chat without reading the directive out.
    static func naming(in text: String) -> String {
        rewriting(
            text,
            preview: { file in "(a file in the chat: \(fileName(file)))" },
            card: { card in "(a card in the chat made for Hermes Desktop, from \(card.plugin))" },
            written: { title in title.map { "(a card in the chat: \($0))" } ?? "(a card in the chat)" },
            page: "(a page in the chat)",
            pulse: { added in added.error == nil ? "(a line in the chat says it was added to Pulse)" : "(a line in the chat says it was not added to Pulse)" }
        )
    }

    /// `text` with each directive written as `preview` and `card` say, and
    /// each card the reply wrote as a `ui` block as `written` says of its
    /// title, each page it wrote in HTML as `page` (ReplyHTML), its other
    /// tags taken off; nil drops it. The plugin's Pulse line is written as
    /// `pulse` says, and dropped by default: the reply's own words say what
    /// was added. A line left empty goes; a fenced code block is code.
    static func rewriting(_ text: String, preview: (String) -> String?, card: (DesktopCardDirective) -> String?,
                          written: (String?) -> String?, page: String?,
                          pulse: (PulseAddedDirective) -> String? = { _ in nil }) -> String {
        let text = ReplyHTML.withoutTags(ReplyHTML.pagesSaid(writtenCardsSaid(text, as: written), as: page))
        return rewritingLines(text) { line in
            guard let segments = segments(in: line) else { return line }
            let kept = segments.compactMap { segment -> String? in
                switch segment {
                case .text(let value): return value
                case .preview(let file): return preview(file)
                case .desktopCard(let directive):
                    if let added = PulseAddedDirective(directive) { return pulse(added) }
                    return card(directive)
                case .page: return page
                }
            }
            return kept.isEmpty ? nil : kept.joined(separator: " ")
        }
    }

    // MARK: Cards a reply writes (a fenced `ui` block, ReplyCards)

    /// Whether a fenced block's language makes it a card.
    static func isCardLanguage(_ language: String) -> Bool {
        language.trimmingCharacters(in: .whitespaces).lowercased() == "ui"
    }

    /// Whether a fence's opening line opens a card.
    static func opensCard(_ line: String) -> Bool {
        let opening = line.trimmingCharacters(in: .whitespaces)
        guard let mark = opening.first else { return false }
        return isCardLanguage(String(opening.drop { $0 == mark }))
    }

    enum CardPiece: Equatable {
        case text(String)
        /// The markup in a `ui` block.
        case card(String)
    }

    /// `text` cut at its `ui` blocks, one still open running to the end; one
    /// inside another fence is an example.
    static func cardPieces(in text: String) -> [CardPiece] {
        guard text.range(of: #"(?im)^[ \t]*(?:`{3,}|~{3,})[ \t]*ui[ \t]*\r?$"#, options: .regularExpression) != nil else {
            return [.text(text)]
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var pieces: [CardPiece] = []
        var run: [String] = []
        var fence = CodeFence()
        var index = 0
        while index < lines.count {
            let isInside = fence.isOpen
            let isFenced = fence.isCode(lines[index])
            guard !isInside, isFenced, opensCard(lines[index]) else {
                run.append(lines[index])
                index += 1
                continue
            }
            if !run.isEmpty { pieces.append(.text(run.joined(separator: "\n"))) }
            run = []
            let start = index
            index += 1
            while index < lines.count {
                _ = fence.isCode(lines[index])
                index += 1
                if !fence.isOpen { break }
            }
            let markup = lines[(start + 1)..<(fence.isOpen ? index : index - 1)]
            pieces.append(.card(markup.joined(separator: "\n")))
        }
        if !run.isEmpty { pieces.append(.text(run.joined(separator: "\n"))) }
        return pieces
    }

    /// Whether the reply writes a card.
    static func writesCard(_ text: String) -> Bool {
        cardPieces(in: text).contains { piece in
            if case .card = piece { return true }
            return false
        }
    }

    /// The title a block gives its card.
    static func cardTitle(_ markup: String) -> String? {
        let expression = try! NSRegularExpression(
            pattern: #"<Card\b[^>]*?\btitle=(?:"([^"\n]{1,120})"|'([^'\n]{1,120})')"#, options: [.caseInsensitive])
        let whole = markup as NSString
        guard let match = expression.firstMatch(in: markup, range: NSRange(location: 0, length: whole.length)) else { return nil }
        let range = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
        return whole.substring(with: range)
    }

    /// `text` with each card it writes as `said` names it; nil drops it.
    static func writtenCardsSaid(_ text: String, as said: (String?) -> String?) -> String {
        let pieces = cardPieces(in: text)
        guard pieces != [.text(text)] else { return text }
        return pieces.compactMap { piece -> String? in
            switch piece {
            case .text(let words): return words
            case .card(let markup): return said(cardTitle(markup))
            }
        }.joined(separator: "\n")
    }

    /// `text` without the plugin's hidden board lines, every other
    /// directive kept as written.
    static func removingBoards(from text: String) -> String {
        guard text.contains("::\(conduitBoardName){") else { return text }
        return rewritingLines(text) { line in
            guard let segments = segments(in: line) else { return line }
            let nsLine = line as NSString
            let codeSpans = inlineCodeSpans(in: line)
            let boards = directiveExpression.matches(in: line, range: NSRange(location: 0, length: nsLine.length)).filter { match in
                nsLine.substring(with: match.range(at: 1)) == conduitBoardName
                    && isAttributesOnly(nsLine.substring(with: match.range(at: 2)))
                    && !codeSpans.contains(where: { $0.location < match.range.location && match.range.location < NSMaxRange($0) })
            }
            guard !boards.isEmpty else { return line }
            // A line that was only the board goes, as the transcript drops it.
            guard !segments.isEmpty else { return nil }
            var kept = line
            for match in boards.reversed() {
                kept = (kept as NSString).replacingCharacters(in: match.range, with: "")
            }
            return kept.replacingOccurrences(of: #"(?<=\S)[ \t]{2,}(?=\S)"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
    }

    /// The `id` of each board line the chat takes as one (hides), in order:
    /// not in code, a quote or a table, where it's shown as written.
    static func boardIDs(in text: String) -> [String] {
        guard text.contains("::\(conduitBoardName){") else { return [] }
        return readLines(text).flatMap { $0.reads ? boardIDs(inLine: $0.line) : [] }
    }

    /// The `id` of each board line in one line the chat reads directives in.
    private static func boardIDs(inLine line: String) -> [String] {
        guard segments(in: line) != nil else { return [] }
        let nsLine = line as NSString
        let codeSpans = inlineCodeSpans(in: line)
        var ids: [String] = []
        for match in directiveExpression.matches(in: line, range: NSRange(location: 0, length: nsLine.length)) {
            let body = nsLine.substring(with: match.range(at: 2))
            guard nsLine.substring(with: match.range(at: 1)) == conduitBoardName, isAttributesOnly(body),
                  !codeSpans.contains(where: { $0.location < match.range.location && match.range.location < NSMaxRange($0) }),
                  let id = attributes(in: body)["id"] else { continue }
            ids.append(id.trimmingCharacters(in: .whitespaces))
        }
        return ids
    }

    /// A reply cut at its board lines: the text between them, and each
    /// board where its line was.
    enum BoardPiece: Equatable {
        case text(String)
        case board(String)
    }

    /// `text` cut at the lines naming a board in `ids`, each board once,
    /// at the first line that names it (issue 3215). Such a line leaves the
    /// text, any words on it staying before the board; a part with nothing
    /// to show is left out, and the blank lines a cut leaves at a part's
    /// ends go. A line in a fenced block, a quote or a table is never a
    /// cut, so each part is whole Markdown. Without a board to place, the
    /// text is one piece.
    static func pieces(in text: String, placing ids: [String]) -> [BoardPiece] {
        var left = Set(ids)
        guard !left.isEmpty, text.contains("::\(conduitBoardName){") else { return [.text(text)] }
        var pieces: [BoardPiece] = []
        var run: [String] = []
        func endRun() {
            let part = run.joined(separator: "\n").trimmingCharacters(in: .newlines)
            run = []
            // Another board's line left in the part is hidden, and shows nothing.
            if !removingBoards(from: part).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pieces.append(.text(part))
            }
        }
        for (line, reads) in readLines(text) {
            let placed = reads && !left.isEmpty ? boardIDs(inLine: line).filter { left.remove($0) != nil } : []
            guard !placed.isEmpty else {
                run.append(line)
                continue
            }
            let words = removingBoards(from: line)
            if !words.isEmpty { run.append(words) }
            endRun()
            pieces.append(contentsOf: placed.map(BoardPiece.board))
        }
        endRun()
        return pieces
    }

    /// `text` with `rewrite` applied to each line the chat would read
    /// directives in (`readLines`). nil drops the line.
    private static func rewritingLines(_ text: String, _ rewrite: (String) -> String?) -> String {
        guard text.contains("::") else { return text }
        return readLines(text).compactMap { $0.reads ? rewrite($0.line) : $0.line }.joined(separator: "\n")
    }

    /// `text`'s lines, each with whether the chat reads directives in it.
    /// A fenced code block is code, a quoted directive an example, and a
    /// table's lines (header, rule and rows) table text: the chat shows all
    /// three as written.
    private static func readLines(_ text: String) -> [(line: String, reads: Bool)] {
        // Line endings normalized as the parser does, so its table check sees the same lines.
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var fence = CodeFence()
        var tableEnd = -1
        var result: [(line: String, reads: Bool)] = []
        result.reserveCapacity(lines.count)
        for index in lines.indices {
            let line = lines[index]
            if fence.isCode(line) { result.append((line, false)); continue }
            if index > tableEnd, isTableHeader(lines, at: index) {
                // The parser reads the rows that follow while each is a table row.
                tableEnd = index + 1
                while tableEnd + 1 < lines.count, isTableRow(lines[tableEnd + 1]) { tableEnd += 1 }
            }
            let reads = index > tableEnd && !line.trimmingCharacters(in: .whitespaces).hasPrefix(">")
            result.append((line, reads))
        }
        return result
    }

    /// A file's name from its path.
    static func fileName(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    /// Whether `lines[index]` heads a Markdown table (the next line is its
    /// rule); MarkdownParser reads tables by the same test. A rule's cell is
    /// one or more dashes with an optional colon at either end (`:--`,
    /// `--:`, `:-:`), as GitHub Flavored Markdown reads it. A quote line
    /// heads none, even with a rule under it: it is the quote that ended the
    /// table before it (issue 4180).
    static func isTableHeader(_ lines: [String], at index: Int) -> Bool {
        guard index + 1 < lines.count, lines[index].contains("|"),
              !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") else { return false }
        return lines[index + 1].trimmingCharacters(in: .whitespaces).range(of: #"^\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)+\|?$"#, options: .regularExpression) != nil
    }

    /// Whether a line after a table's rule is one of its rows: it holds a
    /// pipe, isn't blank and doesn't start a quote (a `>` line ends the
    /// table, as in GitHub Flavored Markdown). MarkdownParser reads rows by
    /// the same test.
    static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return line.contains("|") && !trimmed.isEmpty && !trimmed.hasPrefix(">")
    }

    private static func isAttributesOnly(_ body: String) -> Bool {
        attributesOnlyExpression.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) != nil
    }

    private static func attributes(in body: String) -> [String: String] {
        let nsBody = body as NSString
        var attributes: [String: String] = [:]
        for match in attributeExpression.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) {
            let name = nsBody.substring(with: match.range(at: 1)).lowercased()
            let valueRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
            attributes[name] = valueRange.location != NSNotFound ? nsBody.substring(with: valueRange) : ""
        }
        return attributes
    }

    /// Ranges of code spans: a run of backticks closed by the next run of
    /// the same length, as Markdown reads them (`` `x` `` and ``` `` x `` ```).
    private static func inlineCodeSpans(in line: String) -> [NSRange] {
        guard line.contains("`") else { return [] }
        let nsLine = line as NSString
        var runs: [NSRange] = []
        var index = 0
        while index < nsLine.length {
            guard nsLine.character(at: index) == 0x60 else { index += 1; continue }
            let start = index
            while index < nsLine.length, nsLine.character(at: index) == 0x60 { index += 1 }
            runs.append(NSRange(location: start, length: index - start))
        }
        var spans: [NSRange] = []
        var next = 0
        while next < runs.count {
            let open = runs[next]
            guard let close = runs[(next + 1)...].firstIndex(where: { $0.length == open.length }) else { next += 1; continue }
            spans.append(NSRange(location: open.location, length: NSMaxRange(runs[close]) - open.location))
            next = close + 1
        }
        return spans
    }

    /// Text between directives, dropped when it is only list markers,
    /// emphasis or punctuation a directive left behind ("- ", "**", a
    /// numbered item's "2."), as around a MEDIA: tag.
    private static func appendText(_ text: String, to segments: inout [Segment]) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains(where: { !$0.isWhitespace && !GatewayMediaTags.leftoverMarkers.contains($0) }) else { return }
        if segments.isEmpty, trimmed.range(of: #"^\d{1,9}[.)]$"#, options: .regularExpression) != nil { return }
        segments.append(.text(trimmed))
    }
}

/// A Live Page a reply shows: `::page{id="<id>"}`, optionally `v="<n>"`
/// for one version. The host writes the values quoted; bare ones read too.
struct PageDirective: Equatable, Hashable {
    let id: String
    /// Nil follows the page's current version.
    let version: Int?

    init(id: String, version: Int? = nil) {
        self.id = id
        self.version = version
    }

    /// Nil unless the body names a well-formed page id (`[a-z0-9-]{3,64}`)
    /// and, if any, a whole version number.
    init?(body: String, attributes: [String: String]) {
        func bare(_ name: String) -> String? {
            // Any bare run, so one that is no id or whole number (`v=1.5`)
            // fails the checks below as its quoted form does, and isn't
            // read as left out.
            guard let range = body.range(of: #"(?:^|\s)"# + name + #"=([^\s"'=]+)(?=\s|$)"#, options: .regularExpression)
            else { return nil }
            return String(body[range]).split(separator: "=", maxSplits: 1).last.map(String.init)
        }
        guard let id = (attributes["id"] ?? bare("id"))?.trimmingCharacters(in: .whitespaces),
              id.range(of: #"^[a-z0-9-]{3,64}$"#, options: .regularExpression) != nil else { return nil }
        let versionText = (attributes["v"] ?? bare("v"))?.trimmingCharacters(in: .whitespaces)
        var version: Int?
        if let versionText {
            guard let number = Int(versionText), number > 0 else { return nil }
            version = number
        }
        self.init(id: id, version: version)
    }
}

/// One `::name{…}` directive Conduit doesn't draw itself.
struct DesktopCardDirective: Equatable, Hashable {
    /// The directive's name, `richui` in `::richui{id="…"}`.
    let name: String
    let attributes: [String: String]
    /// The directive as the reply wrote it.
    let source: String

    /// Who made the card, as its plugin calls itself where known.
    var plugin: String {
        name == "richui" ? "hermes-rich-ui" : name
    }

    /// hermes-rich-ui's card id, when the directive names a well-formed
    /// one (its store's `ru-<12 hex>`).
    var richUICardID: String? {
        guard name == "richui", let id = attributes["id"],
              id.range(of: #"^ru-[0-9a-f]{12}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }
}

/// The plugin's line for what a turn added to Pulse, read from its
/// directive: `::conduit-pulse{id="12" at="1796374800"}` (the item, and when
/// it comes up, epoch seconds) or `::conduit-pulse{error="pulse_off"}` (why
/// Pulse didn't take it). Anything else under that name isn't one, and
/// stays a card like any other plugin's.
struct PulseAddedDirective: Equatable {
    /// When it comes up; nil for a refusal.
    let at: Date?
    /// Why it wasn't added (the plugin's code); nil once added.
    let error: String?

    init?(_ directive: DesktopCardDirective) {
        guard directive.name == TranscriptDirectives.conduitPulseName else { return nil }
        if let error = directive.attributes["error"]?.trimmingCharacters(in: .whitespaces), !error.isEmpty {
            self.at = nil
            self.error = error
            return
        }
        guard let id = directive.attributes["id"], Int(id) != nil,
              let seconds = directive.attributes["at"].flatMap(TimeInterval.init), seconds > 0 else { return nil }
        self.at = Date(timeIntervalSince1970: seconds)
        self.error = nil
    }
}

/// Fenced code blocks, line by line: a directive inside one is code, shown
/// and said as written. The closer is the opener's mark, at least as long,
/// with nothing after it.
struct CodeFence {
    private var open: (mark: Character, length: Int)?

    /// Whether the last line read left a fenced block open.
    var isOpen: Bool { open != nil }

    /// Whether `line` is a fence line or inside a fenced block. Call it
    /// for every line, in order.
    mutating func isCode(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let mark = trimmed.first, mark == "`" || mark == "~" {
            let run = trimmed.prefix { $0 == mark }.count
            if let fence = open {
                if mark == fence.mark, run >= fence.length, trimmed.dropFirst(run).allSatisfy(\.isWhitespace) { open = nil }
                return true
            }
            if run >= 3, !(mark == "`" && trimmed.dropFirst(run).contains("`")) {
                open = (mark, run)
                return true
            }
        }
        return open != nil
    }
}
