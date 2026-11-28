//
//  BotSearch.swift
//  Conduit
//
//  Finding a bot by name: Bots Home's search and the New chat in list.
//  A bot matches when its profile name or the name Conduit shows for it
//  holds what was typed, accents, case and width aside, as Conduit for
//  desktop's bot pickers match (desktop#774 for desktop#610), so "curie"
//  finds "Genix Lab · Qualidade (Curie)" by the part after the dot too.
//

import Foundation

enum BotSearch {
    /// Whether any of `names` holds `query`; an empty query matches all.
    static func matches(_ names: [String], query: String) -> Bool {
        let needle = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return true }
        return names.contains { fold($0).contains(needle) }
    }

    /// A bot by its profile name and the name it shows.
    static func matches(_ bot: BotProfile, query: String) -> Bool {
        matches([bot.name, bot.displayLabel], query: query)
    }

    /// Bots Home offers its search once there are three bots or more: one
    /// or two have large layouts of their own, with nothing to look for.
    static func offered(bots: Int) -> Bool {
        bots >= 3
    }

    /// A query that narrows anything.
    static func isActive(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
