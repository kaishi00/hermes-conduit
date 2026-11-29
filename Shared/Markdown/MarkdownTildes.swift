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

    /// Just past an autolink (`<https://example.com/~me>`): a scheme, a
    /// colon, then no spaces or `<` up to the closing `>`.
    private static func autolinkEnd(in characters: [Character], from start: Int) -> Int? {
        var index = start + 1
        var sawScheme = false
        while index < characters.count {
            let character = characters[index]
            if character == ":" { sawScheme = index > start + 1; break }
            guard character.isASCII, character.isLetter || character.isNumber || "+.-".contains(character) else { return nil }
            index += 1
        }
        guard sawScheme else { return nil }
        while index < characters.count {
            let character = characters[index]
            if character == ">" { return index + 1 }
            if character == "<" || character.isWhitespace { return nil }
            index += 1
        }
        return nil
    }
}
