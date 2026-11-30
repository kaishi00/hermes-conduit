//
//  MarkdownTildes.swift
//  Conduit
//
//  Only ~~two tildes~~ strike text. In Korean and Japanese a lone ~ is a
//  range or "about" (10~20분, 3~5個, ~¥500), and Foundation's Markdown
//  parser pairs any two of them into a strikethrough that drops both
//  (issue 3532, desktop issue 825). Every place that hands text to
//  `AttributedString(markdown:)` escapes them first, as Hermes Desktop
//  does (escapeLoneTildes) and as Conduit for desktop's parser is set up
//  (remark-gfm's singleTilde: false).
//

import Foundation

enum MarkdownTildes {
    /// The text with each lone `~` (one not beside another `~`) escaped as
    /// `\~`, so it draws as itself. Runs of two or more are left alone, so
    /// `~~struck~~` and a `~~~` fence read as before. Code spans and
    /// `<autolinks>` are skipped, since an escape shows there, as is a `~`
    /// already escaped.
    static func escapingLone(_ text: String) -> String {
        guard text.contains("~") else { return text }
        let characters = Array(text)
        var result = ""
        result.reserveCapacity(text.utf8.count + 8)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\":
                // An escape keeps the character after it as written.
                result.append(character)
                if index + 1 < characters.count { result.append(characters[index + 1]) }
                index += 2
            case "`":
                let run = runLength(of: "`", in: characters, from: index)
                if let close = codeSpanEnd(in: characters, from: index + run, run: run) {
                    result.append(contentsOf: characters[index..<close])
                    index = close
                } else {
                    // No closing run: the backticks are text.
                    result.append(contentsOf: characters[index..<(index + run)])
                    index += run
                }
            case "<":
                if let close = autolinkEnd(in: characters, from: index) {
                    result.append(contentsOf: characters[index..<close])
                    index = close
                } else {
                    result.append(character)
                    index += 1
                }
            case ":" where bareLinkFollows(characters, at: index),
                 "w" where bareLinkFollows(characters, at: index):
                // A bare address is linked as written, `\~` and all, so its
                // tildes are left alone; the parser takes them with the link.
                // It ends at a space, a `<`, or a `)` it didn't open: the
                // end of a link's `(address)` or of the brackets around it.
                var end = index
                var depth = 0
                while end < characters.count, !characters[end].isWhitespace, characters[end] != "<" {
                    // An escaped `\(` or `\)` is the address's own, never a
                    // bracket that opens or closes (issue 3557).
                    if characters[end] == "\\", end + 1 < characters.count, !characters[end + 1].isWhitespace {
                        end += 2
                        continue
                    }
                    if characters[end] == "(" { depth += 1 }
                    if characters[end] == ")" {
                        if depth == 0 { break }
                        depth -= 1
                    }
                    end += 1
                }
                result.append(contentsOf: characters[index..<end])
                index = end
            case "~":
                let run = runLength(of: "~", in: characters, from: index)
                if run == 1 { result.append("\\") }
                result.append(contentsOf: characters[index..<(index + run)])
                index += run
            default:
                result.append(character)
                index += 1
            }
        }
        return result
    }

    /// Whether a bare address the parser links starts here: the `://`
    /// after `http`, `https` or `ftp` (`https://example.com/~me`), the only
    /// schemes it links bare (issue 3557), or `www.` at the start of a word.
    private static func bareLinkFollows(_ characters: [Character], at index: Int) -> Bool {
        func matches(_ text: String) -> Bool {
            let mark = Array(text)
            return index + mark.count <= characters.count && Array(characters[index..<(index + mark.count)]) == mark
        }
        if characters[index] == ":" {
            guard index > 0, matches("://") else { return false }
            var start = index
            while start > 0, characters[start - 1].isASCII, characters[start - 1].isLetter { start -= 1 }
            return Self.bareSchemes.contains(String(characters[start..<index]).lowercased())
        }
        guard matches("www.") else { return false }
        return index == 0 || characters[index - 1].isWhitespace || "(*_".contains(characters[index - 1])
    }

    private static let bareSchemes: Set<String> = ["http", "https", "ftp"]

    private static func runLength(of mark: Character, in characters: [Character], from start: Int) -> Int {
        var end = start
        while end < characters.count, characters[end] == mark { end += 1 }
        return end - start
    }

    /// Where a code span opened by `run` backticks ends: just past the next
    /// run of exactly that many, or nil when there's none.
    private static func codeSpanEnd(in characters: [Character], from start: Int, run: Int) -> Int? {
        var index = start
        while index < characters.count {
            guard characters[index] == "`" else { index += 1; continue }
            let length = runLength(of: "`", in: characters, from: index)
            if length == run { return index + length }
            index += length
        }
        return nil
    }

    /// Just past an autolink: `<https://example.com/~me>` (a scheme of a
    /// letter then 1 to 31 letters, digits, `+`, `.` or `-`, a colon,
    /// then no spaces or `<`) or `<kei~chan@example.com>` (an address with
    /// no spaces), both as CommonMark reads them.
    private static func autolinkEnd(in characters: [Character], from start: Int) -> Int? {
        var close = start + 1
        while close < characters.count, characters[close] != ">" {
            if characters[close] == "<" || characters[close].isWhitespace { return nil }
            close += 1
        }
        guard close < characters.count else { return nil }
        let inside = characters[(start + 1)..<close]
        if let colon = inside.firstIndex(of: ":") {
            let scheme = inside[inside.startIndex..<colon]
            // CommonMark's scheme is 2 to 32 characters (issue 3557).
            if scheme.count >= 2, scheme.count <= 32, let first = scheme.first, first.isASCII, first.isLetter,
               scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }) {
                return close + 1
            }
        }
        if isEmailAddress(String(inside)) { return close + 1 }
        return nil
    }

    /// CommonMark's email autolink address: a local part of letters, digits
    /// and `.!#$%&'*+/=?^_`{|}~-`, then `@` and dot-separated labels of
    /// letters, digits and inner hyphens, at most 63 characters each. A
    /// `~` after the `@` makes it text, so it's escaped.
    private static func isEmailAddress(_ text: String) -> Bool {
        text.range(
            of: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$"#,
            options: .regularExpression
        ) != nil
    }
}
