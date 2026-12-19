import Foundation

/// The Markdown editors' formatting buttons (desktop#2066, carried in
/// desktop#2090): each formats only the selection, and leaves the rest of
/// the document as it was, byte for byte. The desktop's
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
    /// write them: two stars toggle bold, an odd run toggles italic. As
    /// desktop's `markedSpan`.
    static func markedSpan(_ source: NSString, _ left: Int, _ right: Int, bold: Bool) -> (open: Int, close: Int)? {
        let length = source.length
        let star = unichar(UInt8(ascii: "*"))
        let newline = unichar(UInt8(ascii: "\n"))
        let backslash = unichar(UInt8(ascii: "\\"))
        func toggles(_ run: Int) -> Bool { bold ? (run / 2) % 2 == 1 : run % 2 == 1 }
        func run(at index: Int) -> Int {
            var count = 0
            while index + count < length && source.character(at: index + count) == star { count += 1 }
            return count
        }
        for index in left..<right where source.character(at: index) == newline { return nil }
        var lineStart = left
        while lineStart > 0 && source.character(at: lineStart - 1) != newline { lineStart -= 1 }
        var on = false
        var open = -1
        var index = lineStart
        while index < left {
            // An escaped star is a literal one.
            if source.character(at: index) == backslash { index += 2; continue }
            guard source.character(at: index) == star else { index += 1; continue }
            let count = run(at: index)
            if index + count > left { return nil }
            if toggles(count) { on.toggle(); open = index + count }
            index += count
        }
        guard on else { return nil }
        index = right
        while index < length && source.character(at: index) != newline {
            if source.character(at: index) == backslash { index += 2; continue }
            guard source.character(at: index) == star else { index += 1; continue }
            let count = run(at: index)
            // Its mark is the run's first stars, the ones that close the phrase.
            guard toggles(count) else { index += count; continue }
            // Only a phrase with no other marks in it: one that holds another
            // (an italic inside the bold) or ends inside the selection is
            // wrapped as before, since splitting it would cross those marks.
            // An escaped star is no mark.
            var inside = open
            while inside < index {
                if source.character(at: inside) == backslash { inside += 2; continue }
                if source.character(at: inside) == star { return nil }
                inside += 1
            }
            return (open, index)
        }
        return nil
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
                return replace(span.open - markLength, span.close + markLength, value,
                               headLength, headLength + (selected as NSString).length)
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
