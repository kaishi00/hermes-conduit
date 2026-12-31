//
//  CommandPaletteModel.swift
//  Conduit
//
//  The command palette's rows and search: one flat list of things to go to
//  or do, ranked by what was typed. No SwiftUI here, so the tests read it.
//

import Foundation

/// The headings a palette row can sit under, in the order the palette shows them.
enum CommandPaletteGroup: String, CaseIterable, Hashable {
    case commands
    case go
    case chats
    case bots

    var title: String {
        switch self {
        case .commands: return AppLocalization.string("Commands")
        case .go: return AppLocalization.string("Go to", table: .settings)
        case .chats: return AppLocalization.string("Chats")
        case .bots: return AppLocalization.string("Bots")
        }
    }
}

/// One row of the palette: what it shows and how it ranks. Its action lives
/// with the view, looked up by `id`.
struct CommandPaletteCandidate: Equatable, Identifiable {
    let id: String
    let group: CommandPaletteGroup
    let title: String
    var subtitle: String? = nil
    var keywords: String = ""
    let symbol: String
    var glyph: String? = nil
}

enum CommandPaletteSearch {
    /// Lowercased with accents dropped, so "resume" finds "Résumé".
    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }

    private static let wordStarts: Set<Character> = [" ", "\t", "-", "/", "(", "·", ".", ","]

    /// Whether the token starts a word anywhere in the title, not just at its first occurrence.
    private static func hasWordStart(_ token: String, in text: String) -> Bool {
        var from = text.startIndex
        while from < text.endIndex, let range = text.range(of: token, range: from..<text.endIndex) {
            if range.lowerBound != text.startIndex {
                let previous = text[text.index(before: range.lowerBound)]
                if wordStarts.contains(previous) { return true }
            }
            from = range.upperBound
        }
        return false
    }

    private static func inOrder(_ text: String, _ token: String) -> Bool {
        var at = token.startIndex
        for char in text {
            if char == token[at] {
                at = token.index(after: at)
                if at == token.endIndex { return true }
            }
        }
        return false
    }

    private static func score(_ candidate: CommandPaletteCandidate, tokens: [String]) -> Int? {
        let title = fold(candidate.title)
        let rest = fold([candidate.subtitle ?? "", candidate.keywords].joined(separator: " "))
        var total = 0
        for token in tokens {
            var value: Int
            if title.hasPrefix(token) {
                value = 100
            } else if hasWordStart(token, in: title) {
                value = 72
            } else if title.contains(token) {
                value = 46
            } else if rest.contains(token) {
                value = 30
            } else if inOrder(title, token) {
                value = 14
            } else {
                return nil
            }
            total += value
        }
        return total
    }

    private static func rank(_ group: CommandPaletteGroup) -> Int {
        CommandPaletteGroup.allCases.firstIndex(of: group) ?? CommandPaletteGroup.allCases.count
    }

    /// The rows a query matches: Go to and Commands rows when the query is
    /// empty; otherwise matches grouped, best first inside each group.
    static func filter(_ candidates: [CommandPaletteCandidate], query: String) -> [CommandPaletteCandidate] {
        let tokens = fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty {
            return candidates.filter { $0.group == .go || $0.group == .commands }
        }
        let scored: [(candidate: CommandPaletteCandidate, score: Int, at: Int)] = candidates.enumerated().compactMap { at, candidate in
            guard let score = score(candidate, tokens: tokens) else { return nil }
            return (candidate, score, at)
        }
        let sorted = scored.sorted { a, b in
            let ga = rank(a.candidate.group), gb = rank(b.candidate.group)
            if ga != gb { return ga < gb }
            if a.score != b.score { return a.score > b.score }
            return a.at < b.at
        }
        return sorted.map { $0.candidate }
    }
}
