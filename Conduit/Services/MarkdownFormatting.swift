import Foundation

/// The Markdown editors' formatting buttons (desktop#2066, carried in
/// desktop#2090): each formats only the selection, and leaves the rest of
/// the document as it was, byte for byte, except that Bold or Italic on part
/// of a phrase in that mark moves the phrase's own marks to the words kept in
/// it (desktop#2096). The desktop's
/// `desktop/src/renderer/src/state/documentFormat.ts` does the same, so a
/// file formatted on either reads the same on the other. Ranges are UTF-16,
/// as `UITextView.selectedRange` is.
enum MarkdownFormat: CaseIterable, Hashable {
    case heading, bold, italic, link, list, table
}

struct MarkdownFormatEdit: Equatable {
    /// The part of the text to replace, before the edit.
    let range: NSRange
    let replacement: String
    /// The selection after the edit.
    let selection: NSRange

    func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }
}

enum MarkdownFormatting {
    /// The phrase in bold (or italic) around a one-line selection that sits
    /// inside it, not at its marks: from the end of its opening run to the
    /// start of its closing one, in UTF-16. Star runs read as the buttons
    /// write them: two stars toggle bold, an odd run toggles italic. A line
    /// ends at a CR as well as an LF. As desktop's `markedSpan`.
    static func markedSpan(_ source: NSString, _ left: Int, _ right: Int, bold: Bool) -> (open: Int, close: Int)? {
        let length = source.length
        let star = unichar(UInt8(ascii: "*"))
        let backslash = unichar(UInt8(ascii: "\\"))
        func toggles(_ run: Int) -> Bool { bold ? (run / 2) % 2 == 1 : run % 2 == 1 }
        func run(at index: Int) -> Int {
            var count = 0
            while index + count < length && source.character(at: index + count) == star { count += 1 }
            return count
        }
        for index in left..<right where lineBreak(source.character(at: index)) { return nil }
        // A selection ending in an odd run of backslashes would escape the mark put after it.
        if right > left && escaped(source, right, from: left) { return nil }
        var lineStart = left
        while lineStart > 0 && !lineBreak(source.character(at: lineStart - 1)) { lineStart -= 1 }
        var lineEnd = right
        while lineEnd < length && !lineBreak(source.character(at: lineEnd)) { lineEnd += 1 }
        // Stars in a fenced block are code, so its line is wrapped as before. Inline code spans only
        // matter where they cross this phrase: one elsewhere in the paragraph is skipped by the scans.
        let context = codeContext(source, lineStart, lineEnd)
        if context.fenced { return nil }
        let spans = context.spans
        func codeSpan(containing index: Int) -> NSRange? {
            var low = 0
            var high = spans.count - 1
            while low <= high {
                let mid = (low + high) / 2
                let span = spans[mid]
                if index < span.location { high = mid - 1 }
                else if index >= NSMaxRange(span) { low = mid + 1 }
                else { return span }
            }
            return nil
        }
        var on = false
        var open = -1
        var index = lineStart
        while index < left {
            if let span = codeSpan(containing: index) { index = NSMaxRange(span); continue }
            // An escaped star is a literal one.
            if source.character(at: index) == backslash { index += 2; continue }
            guard source.character(at: index) == star else { index += 1; continue }
            let count = run(at: index)
            if index + count > left { return nil }
            // A run that can't open (or close) emphasis where it stands,
            // like the stars in 2 * 3, is literal.
            if toggles(count) && (on ? canClose(source, index, index + count) : canOpen(source, index, index + count)) {
                on.toggle()
                open = index + count
            }
            index += count
        }
        guard on else { return nil }
        index = right
        while index < lineEnd {
            if let span = codeSpan(containing: index) { index = NSMaxRange(span); continue }
            if source.character(at: index) == backslash {
                // An escaped line break still ends the line.
                if index + 1 < length && lineBreak(source.character(at: index + 1)) { return nil }
                index += 2
                continue
            }
            guard source.character(at: index) == star else { index += 1; continue }
            let count = run(at: index)
            // Its mark is the run's first stars, the ones that close the phrase.
            guard toggles(count), canClose(source, index, index + count) else { index += count; continue }
            // A phrase holding a code span (or any stray backtick) can't be split across it; wrap as before.
            if source.range(of: "`", range: NSRange(location: open, length: index - open)).location != NSNotFound
                || spans.contains(where: { $0.location < index && NSMaxRange($0) > open }) { return nil }
            // Only a phrase with no other marks in it: one that holds another
            // (an italic inside the bold) or ends inside the selection is
            // wrapped as before, since splitting it would cross those marks.
            // Underscores count as marks too; an escaped star is no mark.
            let underscore = unichar(UInt8(ascii: "_"))
            var inside = open
            while inside < index {
                if source.character(at: inside) == backslash { inside += 2; continue }
                if source.character(at: inside) == star || source.character(at: inside) == underscore { return nil }
                inside += 1
            }
            return (open, index)
        }
        return nil
    }

    /// An LF or a CR: a CR alone ends a line too, and a CRLF's CR comes first.
    private static func lineBreak(_ unit: unichar) -> Bool {
        unit == unichar(UInt8(ascii: "\n")) || unit == unichar(UInt8(ascii: "\r"))
    }

    /// Whether the character at `index` follows an odd run of backslashes
    /// (counted back to `start`), so the last of them escapes it; an even
    /// run is escaped backslashes, and escapes nothing.
    private static func escaped(_ source: NSString, _ index: Int, from start: Int = 0) -> Bool {
        let backslash = unichar(UInt8(ascii: "\\"))
        var count = 0
        while index - count - 1 >= start && source.character(at: index - count - 1) == backslash { count += 1 }
        return count % 2 == 1
    }

    /// The code spans and fenced-block state for the line at `lineStart..<lineEnd`. A code span
    /// pairs backtick runs of the same length across the paragraph's lines, so a backtick elsewhere
    /// in the paragraph only matters where its span crosses the phrase being split. A line on or
    /// inside a fenced block is `fenced`; broader than CommonMark, as code only ever wraps.
    private static func codeContext(_ source: NSString, _ lineStart: Int, _ lineEnd: Int) -> (fenced: Bool, spans: [NSRange]) {
        let length = source.length
        let carriageReturn = unichar(UInt8(ascii: "\r")), lineFeed = unichar(UInt8(ascii: "\n"))
        let space = unichar(UInt8(ascii: " ")), tab = unichar(UInt8(ascii: "\t"))
        let quote = unichar(UInt8(ascii: ">"))
        let backtick = unichar(UInt8(ascii: "`")), tilde = unichar(UInt8(ascii: "~"))
        let backslash = unichar(UInt8(ascii: "\\"))
        typealias Line = (start: Int, end: Int)
        // The lines either side of one, a CRLF one break.
        func lineBefore(_ start: Int) -> Line? {
            guard start > 0 else { return nil }
            var end = start - 1
            if end > 0 && source.character(at: end) == lineFeed && source.character(at: end - 1) == carriageReturn { end -= 1 }
            var begin = end
            while begin > 0 && !lineBreak(source.character(at: begin - 1)) { begin -= 1 }
            return (begin, end)
        }
        func lineAfter(_ end: Int) -> Line? {
            guard end < length else { return nil }
            var begin = end + 1
            if source.character(at: end) == carriageReturn && begin < length && source.character(at: begin) == lineFeed { begin += 1 }
            var stop = begin
            while stop < length && !lineBreak(source.character(at: stop)) { stop += 1 }
            return (begin, stop)
        }
        // A line's quote marks (its depth, up to `quotes` of them, any more
        // being text) and the indent after them, tabs to four-column stops,
        // and where its text starts.
        func layout(_ line: Line, quotes: Int = .max) -> (depth: Int, indent: Int, text: Int) {
            var at = line.start
            var depth = 0
            var indent = 0
            while at < line.end {
                switch source.character(at: at) {
                case space: indent += 1
                case tab: indent += 4 - indent % 4
                case quote where depth < quotes:
                    // A quote mark's one following space is part of the mark.
                    depth += 1
                    indent = 0
                    if at + 1 < line.end && source.character(at: at + 1) == space { at += 1 }
                default: return (depth, indent, at)
                }
                at += 1
            }
            return (depth, indent, at)
        }
        func blankLine(_ line: Line) -> Bool {
            (line.start..<line.end).allSatisfy { [space, tab].contains(source.character(at: $0)) }
        }
        // A fence: three or more backticks or tildes after the line's quote
        // marks, indent and any list marker; `bare` when nothing follows but
        // blanks, as a closing fence must. `column` is a list item's content
        // column, where its fence's lines must stay.
        func fence(_ line: Line) -> (mark: unichar, count: Int, bare: Bool, depth: Int, indent: Int, column: Int?)? {
            let (lineDepth, indent, text) = layout(line)
            var depth = lineDepth
            var at = text
            var column: Int?
            // Each list marker in turn, as in `- - ~~~`, moves the content
            // column on; a quote after one, as in `- > ~~~`, is a deeper
            // container, its lines measured inside its marks from column 0.
            while true {
                if column != nil, at < line.end, source.character(at: at) == quote {
                    depth += 1
                    at += 1
                    // Blanks after it are the fence's indent inside the quote.
                    while at < line.end && [space, tab].contains(source.character(at: at)) { at += 1 }
                    column = 0
                    continue
                }
                var marker = 0
                while marker < 9 && at + marker < line.end && (48...57).contains(source.character(at: at + marker)) { marker += 1 }
                let bullet = marker == 0 && at < line.end
                    && [unichar(UInt8(ascii: "-")), unichar(UInt8(ascii: "+")), unichar(UInt8(ascii: "*"))].contains(source.character(at: at))
                let ordered = marker > 0 && at + marker < line.end
                    && [unichar(UInt8(ascii: ".")), unichar(UInt8(ascii: ")"))].contains(source.character(at: at + marker))
                let width = bullet ? 1 : ordered ? marker + 1 : 0
                guard width > 0, at + width < line.end, [space, tab].contains(source.character(at: at + width)) else { break }
                var content = (column ?? indent) + width
                at += width
                while at < line.end && [space, tab].contains(source.character(at: at)) {
                    content += source.character(at: at) == tab ? 4 - content % 4 : 1
                    at += 1
                }
                column = content
            }
            guard at < line.end else { return nil }
            let mark = source.character(at: at)
            guard mark == backtick || mark == tilde else { return nil }
            var count = 0
            while at + count < line.end && source.character(at: at + count) == mark { count += 1 }
            guard count >= 3 else { return nil }
            var rest = at + count
            while rest < line.end && [space, tab].contains(source.character(at: rest)) { rest += 1 }
            return (mark, count, rest == line.end, depth, indent, column)
        }
        let current: Line = (lineStart, lineEnd)
        if fence(current) != nil { return (true, []) }
        // Only text with a fence before the line reads its lines from the top.
        let above = NSRange(location: 0, length: lineStart)
        if source.range(of: "```", range: above).location != NSNotFound
            || source.range(of: "~~~", range: above).location != NSNotFound {
            typealias Open = (mark: unichar, count: Int, depth: Int, column: Int?)
            // A fence ends with its quote, or its list item's lines dropping
            // below the item's content column, measured inside the fence's
            // own quote marks: a further > is code, and a line blank but for
            // those marks keeps the item.
            func ends(_ fenced: Open, at row: Line) -> Bool {
                if layout(row).depth < fenced.depth { return true }
                guard let column = fenced.column else { return false }
                let (_, indent, text) = layout(row, quotes: fenced.depth)
                return text < row.end && indent < column
            }
            // It closes only on a bare fence of its kind at its own quote depth,
            // under four columns past its container; any other fence-like
            // line inside it is code.
            var open: Open?
            var first = 0
            while first < length && !lineBreak(source.character(at: first)) { first += 1 }
            var next: Line? = (0, first)
            while let row = next, row.start < lineStart {
                if let fenced = open, ends(fenced, at: row) { open = nil }
                if let fenced = open {
                    if let close = fence(row), close.bare, close.column == nil, close.mark == fenced.mark,
                       close.count >= fenced.count, close.depth == fenced.depth,
                       close.indent < (fenced.column ?? 0) + 4 {
                        open = nil
                    }
                } else if let opening = fence(row) {
                    open = (opening.mark, opening.count, opening.depth, opening.column)
                }
                next = lineAfter(row.end)
            }
            if let fenced = open, !ends(fenced, at: current) { return (true, []) }
        }
        // An ATX heading is a block of its own: one to six #s, then a blank or the line's end.
        func heading(_ line: Line) -> Bool {
            let (_, indent, at) = layout(line)
            var marks = 0
            while at + marks < line.end && source.character(at: at + marks) == unichar(UInt8(ascii: "#")) { marks += 1 }
            return indent < 4 && (1...6).contains(marks)
                && (at + marks == line.end || [space, tab].contains(source.character(at: at + marks)))
        }
        func paragraphLine(_ line: Line) -> Bool { !blankLine(line) && fence(line) == nil && !heading(line) }
        // A heading or blank row is a paragraph of its own.
        var paraStart = lineStart
        var paraEnd = lineEnd
        if !heading(current) && !blankLine(current) {
            var up = lineBefore(lineStart)
            while let row = up, paragraphLine(row) {
                paraStart = row.start
                up = lineBefore(row.start)
            }
            var down = lineAfter(lineEnd)
            while let row = down, paragraphLine(row) {
                paraEnd = row.end
                down = lineAfter(row.end)
            }
        }
        // Pair backtick runs of the same length; an escaped backtick opens nothing, and an
        // unmatched run is literal, as in CommonMark.
        var spans: [NSRange] = []
        var at = paraStart
        while at < paraEnd {
            let unit = source.character(at: at)
            if unit == backslash { at += 2; continue }
            guard unit == backtick else { at += 1; continue }
            var count = 0
            while at + count < paraEnd && source.character(at: at + count) == backtick { count += 1 }
            var search = at + count
            var found = -1
            while search < paraEnd {
                if source.character(at: search) != backtick { search += 1; continue }
                var match = 0
                while search + match < paraEnd && source.character(at: search + match) == backtick { match += 1 }
                if match == count { found = search; break }
                search += match
            }
            if found >= 0 {
                spans.append(NSRange(location: at, length: found + count - at))
                at = found + count
            } else {
                at += count
            }
        }
        return (false, spans)
    }

    /// No character (the text's edge) counts as blank.
    private static func blank(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return true }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func punctuation(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        return CharacterSet.punctuationCharacters.union(.symbols).contains(scalar)
    }

    /// The whole character (an emoji's both halves) at a UTF-16 index, or
    /// just before it.
    private static func scalar(_ source: NSString, at index: Int) -> Unicode.Scalar? {
        guard index >= 0 && index < source.length else { return nil }
        let unit = source.character(at: index)
        if UTF16.isLeadSurrogate(unit), index + 1 < source.length {
            let trail = source.character(at: index + 1)
            if UTF16.isTrailSurrogate(trail) { return String(utf16CodeUnits: [unit, trail], count: 2).unicodeScalars.first }
        }
        return Unicode.Scalar(unit) ?? "\u{FFFD}"
    }

    private static func scalar(_ source: NSString, before index: Int) -> Unicode.Scalar? {
        guard index >= 1 && index <= source.length else { return nil }
        let unit = source.character(at: index - 1)
        if UTF16.isTrailSurrogate(unit), index >= 2 {
            let lead = source.character(at: index - 2)
            if UTF16.isLeadSurrogate(lead) { return String(utf16CodeUnits: [lead, unit], count: 2).unicodeScalars.first }
        }
        return Unicode.Scalar(unit) ?? "\u{FFFD}"
    }

    /// CommonMark's flanking rules for the star run at `from..<to`: whether
    /// it can open emphasis. A run after an odd run of backslashes is
    /// escaped. As desktop's `canOpen`.
    static func canOpen(_ source: NSString, _ from: Int, _ to: Int) -> Bool {
        let before = scalar(source, before: from), after = scalar(source, at: to)
        return !escaped(source, from) && !blank(after)
            && (!punctuation(after) || blank(before) || punctuation(before))
    }

    /// Whether the star run at `from..<to` can close emphasis.
    static func canClose(_ source: NSString, _ from: Int, _ to: Int) -> Bool {
        let before = scalar(source, before: from), after = scalar(source, at: to)
        return !escaped(source, from) && !blank(before)
            && (!punctuation(before) || blank(after) || punctuation(after))
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        String(text.reversed().drop { $0.isWhitespace }.reversed())
    }

    private static func trimmingLeadingWhitespace(_ text: String) -> String {
        String(text.drop { $0.isWhitespace })
    }

    static let tableTemplate = "| Column 1 | Column 2 |\n| --- | --- |\n|  |  |"

    static func edit(_ text: String, selection: NSRange, format: MarkdownFormat) -> MarkdownFormatEdit {
        let source = text as NSString
        let length = source.length
        let left = max(0, min(selection.location, length))
        let right = max(left, min(selection.location + max(0, selection.length), length))
        let selected = source.substring(with: NSRange(location: left, length: right - left))
        func replace(_ from: Int, _ to: Int, _ value: String, _ start: Int, _ end: Int) -> MarkdownFormatEdit {
            // Kept inside the replacement: blank lines take no marker, so
            // the marker's length can run past them.
            let valueLength = (value as NSString).length
            let first = min(max(0, start), valueLength)
            let last = min(max(first, end), valueLength)
            return MarkdownFormatEdit(range: NSRange(location: from, length: to - from), replacement: value,
                                      selection: NSRange(location: from + first, length: last - first))
        }
        func character(at index: Int) -> unichar? {
            index >= 0 && index < length ? source.character(at: index) : nil
        }
        let star = unichar(UInt8(ascii: "*"))
        let newlineCharacter = unichar(UInt8(ascii: "\n"))
        func newline(from index: Int) -> Int? {
            guard index < length else { return nil }
            let found = source.range(of: "\n", range: NSRange(location: index, length: length - index))
            return found.location == NSNotFound ? nil : found.location
        }

        switch format {
        case .bold, .italic:
            let mark = format == .bold ? "**" : "*"
            let markLength = (mark as NSString).length
            // Two stars mean bold; only an odd run around the selection holds italic.
            var pairs = 0
            while character(at: left - pairs - 1) == star && character(at: right + pairs) == star { pairs += 1 }
            if !selected.isEmpty, (format == .bold ? pairs >= 2 : pairs % 2 == 1) {
                return replace(left - markLength, right + markLength, selected, 0, (selected as NSString).length)
            }
            // Part of a phrase already in this mark: that part leaves it, the rest keeps it (desktop#2096).
            if !selected.isEmpty, let span = markedSpan(source, left, right, bold: format == .bold) {
                let before = source.substring(with: NSRange(location: span.open, length: left - span.open))
                let after = source.substring(with: NSRange(location: right, length: span.close - right))
                let kept = trimmingTrailingWhitespace(before)
                let space = String(before.dropFirst(kept.count))
                let rest = trimmingLeadingWhitespace(after)
                let lead = String(after.dropLast(rest.count))
                // A closing mark goes before the blank and an opening one after it, so both still count.
                let head = (kept.isEmpty ? "" : mark + kept + mark) + space
                let value = head + selected + lead + (rest.isEmpty ? "" : mark + rest + mark)
                let headLength = (head as NSString).length
                let selectedLength = (selected as NSString).length
                // Each mark the split writes must still count where it lands
                // (not before a comma or after a backslash); where one
                // wouldn't, the selection is wrapped as before.
                let written = value as NSString
                let closes = markLength + (kept as NSString).length
                let opens = headLength + selectedLength + (lead as NSString).length
                if (kept.isEmpty || canClose(written, closes, closes + markLength))
                    && (rest.isEmpty || canOpen(written, opens, opens + markLength)) {
                    return replace(span.open - markLength, span.close + markLength, value,
                                   headLength, headLength + selectedLength)
                }
            }
            let words = selected.isEmpty ? "text" : selected
            return replace(left, right, mark + words + mark, markLength, markLength + (words as NSString).length)
        case .link:
            var label = selected.isEmpty ? "Link text" : selected
            label = label.replacingOccurrences(of: #"[\[\]\\]"#, with: #"\\$0"#, options: .regularExpression)
            label = label.replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
            let value = "[" + label + "](https://)"
            let valueLength = (value as NSString).length
            // The placeholder address is selected, to type over.
            return replace(left, right, value, valueLength - 9, valueLength - 1)
        case .table, .heading, .list:
            break
        }
        // A selection running up to a new line leaves the line after it alone.
        let last = right > left ? right - 1 : right
        if format == .table {
            // Never replaces the prose selected: a table of its own after its line.
            let at = newline(from: last) ?? length
            let prefix = at == 0 ? "" : "\n\n"
            // A blank line already after the selection stays the table's only one.
            let value = prefix + tableTemplate + (at < length && character(at: at + 1) != newlineCharacter ? "\n" : "")
            let prefixLength = (prefix as NSString).length
            return replace(at, at, value, prefixLength + 2, prefixLength + 10)
        }
        var from = 0
        if left > 0 {
            let before = source.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: left))
            from = before.location == NSNotFound ? 0 : before.location + 1
        }
        let limit = newline(from: last) ?? length
        let lines = source.substring(with: NSRange(location: from, length: limit - from))
        let marker = format == .heading ? "## " : "- "
        let blank = lines.isEmpty ? (format == .heading ? "Heading" : "Item") : lines
        // Split by UTF-16, as the ranges are: a Windows line's "\r\n" is one Character.
        let value = (blank as NSString).components(separatedBy: "\n").map { line -> String in
            if line.isEmpty { return line }
            if format == .heading, let hashes = line.range(of: #"^#{1,6} "#, options: .regularExpression) {
                return line.replacingCharacters(in: hashes, with: marker)
            }
            return line.hasPrefix(marker) ? line : marker + line
        }.joined(separator: "\n")
        return replace(from, limit, value, (marker as NSString).length, (value as NSString).length)
    }
}
