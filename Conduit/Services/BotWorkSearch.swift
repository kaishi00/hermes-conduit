//
//  BotWorkSearch.swift
//  Conduit
//
//  Bots' workstreams in the Chats search (Eric, 2026-12-23): by name in a
//  section of their own, by what was said in them under In messages. Browsed,
//  the Chats list still leaves them to their bot, whose chat has them in the
//  bar over its composer and behind All.
//

import Foundation

/// A workstream a Chats search found.
struct BotWorkMatch: Identifiable, Equatable {
    let profile: String
    /// The other combined dashboard its bot is on; nil for the one on screen.
    var farDashboardID: UUID? = nil
    let botName: String
    let sessionID: String
    let title: String
    /// Its number and where it stands: unknown for a resolved one, which
    /// Conduit knows only by its chat until the Resolved list is read.
    var ref = ""
    var status = ""

    var id: String { "\(farDashboardID?.uuidString ?? "")\u{1F}\(profile.lowercased())\u{1F}\(sessionID)" }

    /// Whose it is, at its row's end ("Herta · W12").
    var place: String { ref.isEmpty ? botName : "\(botName) · \(ref)" }
}

enum BotWorkSearch {
    /// Names the search shows before "Show more": few enough to leave the
    /// chats under them in reach.
    static let shownFirst = 3

    /// The workstreams whose name or number holds the query, in their order.
    static func named(_ items: [BotWorkItem], query: String) -> [BotWorkItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return items.filter {
            $0.kind == .workstream && $0.fromCall.isEmpty && !$0.sessionID.isEmpty
                && ($0.shownTitle.matchesChatSearch(query) || $0.ref.matchesChatSearch(query))
        }
    }

    /// A workstream's name out of its chat's in Hermes, which ends in a code
    /// that keeps two of one name apart ("Login bug · 6e69f0b9322f").
    static func name(fromChat title: String) -> String {
        title.replacingOccurrences(of: #" · [0-9a-f]{12}$"#, with: "", options: .regularExpression)
    }
}

extension AppState {
    /// The workstreams a Chats search finds by name, the last changed first:
    /// of the bots whose chats it looks through, other combined dashboards'
    /// too.
    func workstreams(named query: String) -> [BotWorkMatch] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let places: [(profile: String, far: UUID?)]
        if let focus = chatsFarProfileInEffect {
            places = [(focus.profile, focus.dashboardID)]
        } else if isAllProfilesChatsOn {
            places = allProfilesIncluded.map { ($0, nil) } + farContentSearches.map { ($0.profile, $0.dashboardID) }
        } else {
            places = [(activeProfile, nil)]
        }
        return places.flatMap { place -> [(match: BotWorkMatch, at: Date)] in
            guard let items = workStore(for: place.far).snapshot(place.profile)?.items else { return [] }
            return BotWorkSearch.named(items, query: query).map {
                (workMatch($0, profile: place.profile, in: place.far), $0.updatedAt)
            }
        }
        .sorted { $0.at > $1.at }
        .map(\.match)
    }

    /// The workstream a message match was found in; nil for a chat's.
    func workstream(of row: SessionContentSearchRow) -> BotWorkMatch? {
        let far = row.session?.combinedDashboardID ?? row.hit.dashboardID
        let ids = row.hit.identities.union(row.session.map(SessionContentSearch.identities(of:)) ?? [])
        let work = workStore(for: far)
        if let found = work.workstream(forSession: ids) { return workMatch(found.item, profile: found.profile, in: far) }
        guard let profile = work.workstreamProfile(forSession: ids) else { return nil }
        return BotWorkMatch(
            profile: profile, farDashboardID: far,
            botName: workBotDisplayName(profile: profile, work: work, farDashboardID: far),
            sessionID: row.openID, title: BotWorkSearch.name(fromChat: row.title)
        )
    }

    private func workMatch(_ item: BotWorkItem, profile: String, in far: UUID?) -> BotWorkMatch {
        BotWorkMatch(
            profile: profile, farDashboardID: far,
            botName: workBotDisplayName(profile: profile, work: workStore(for: far), farDashboardID: far),
            sessionID: item.sessionID, title: item.shownTitle, ref: item.ref, status: item.titleStatus
        )
    }
}
