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
    /// The other combined dashboard its bot is on, and its name; nil for
    /// the one on screen.
    var farDashboardID: UUID? = nil
    var dashboardName: String? = nil
    let botName: String
    let sessionID: String
    let title: String
    /// Its number and where it stands: unknown for a resolved one, which
    /// Conduit knows only by its chat until the Resolved list is read.
    var ref = ""
    var status = ""

    var id: String { "\(farDashboardID?.uuidString ?? "")\u{1F}\(profile.lowercased())\u{1F}\(sessionID)" }

    /// Whose it is, at its row's end ("Herta · W12"), led by another
    /// dashboard's name, as a chat's match is: both can have a Herta.
    var place: String {
        [dashboardName ?? "", botName, ref].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum BotWorkSearch {
    /// Names the search shows before "Show more": few enough to leave the
    /// chats under them in reach.
    static let shownFirst = 3

    /// The workstreams whose name or number holds the query, in the bar's
    /// order.
    static func named(_ items: [BotWorkItem], query: String) -> [BotWorkItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return BotWorkBarList.inOrder(items.filter {
            $0.kind == .workstream && $0.fromCall.isEmpty && !$0.sessionID.isEmpty
                && ($0.shownTitle.matchesChatSearch(query) || $0.ref.matchesChatSearch(query))
        })
    }

    /// A workstream's name out of its chat's in Hermes, which ends in a code
    /// that keeps two of one name apart ("Login bug · 6e69f0b9322f").
    static func name(fromChat title: String) -> String {
        title.replacingOccurrences(of: #" · [0-9a-f]{12}$"#, with: "", options: .regularExpression)
    }
}

extension AppState {
    /// The workstreams a Chats search finds by name, what's going first,
    /// then the last finished: of the bots whose chats it looks through,
    /// other combined dashboards' too.
    func workstreams(named query: String) -> [BotWorkMatch] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let found = searchedWork.flatMap { place -> [(match: BotWorkMatch, item: BotWorkItem)] in
            guard let items = workStore(for: place.far).snapshot(place.profile)?.items else { return [] }
            return BotWorkSearch.named(items, query: query).map {
                (workMatch($0, profile: place.profile, in: place.far), $0)
            }
        }
        let finished = found.filter { !BotWorkBarList.isGoing($0.item) }.sorted { $0.item.updatedAt > $1.item.updatedAt }
        return (found.filter { BotWorkBarList.isGoing($0.item) } + finished).map(\.match)
    }

    /// The bots whose chats a Chats search looks through, with the other
    /// combined dashboard each is on; none for the one on screen.
    private var searchedWork: [(profile: String, far: UUID?)] {
        if let focus = chatsFarProfileInEffect { return [(focus.profile, focus.dashboardID)] }
        guard isAllProfilesChatsOn else { return [(activeProfile, nil)] }
        return allProfilesIncluded.map { ($0, nil) } + farContentSearches.map { ($0.profile, $0.dashboardID) }
    }

    /// What `followSearchedWork` goes by: the bots a Chats search looks
    /// through, and which of them answer now. A face picked on Chats' strip
    /// changes it with the same words searched.
    var searchedWorkKey: String {
        searchedWork.map { "\(workKey($0))\u{1F}\(workDashboardIsConnected(for: $0.far))" }.joined(separator: "\u{1E}")
    }

    private func workKey(_ place: (profile: String, far: UUID?)) -> String {
        "\(place.far?.uuidString ?? "")\u{1F}\(place.profile)"
    }

    /// The Chats search changed, or whose chats it looks through. Nothing
    /// else reads those bots' work while Chats shows, so each one's is read
    /// as it's first searched: a found workstream would otherwise say where
    /// it stood when its bot was last on screen.
    func followSearchedWork(_ searching: Bool) {
        let were = searchedWorkFollowed
        searchedWorkFollowed = []
        guard searching else { return }
        for place in searchedWork where workDashboardIsConnected(for: place.far) {
            let key = workKey(place)
            searchedWorkFollowed.insert(key)
            guard !were.contains(key), workStore(for: place.far).snapshot(place.profile)?.isOn != false else { continue }
            Task { await runOnWorkDashboard(place.far) { await self.refreshBotWork(profile: place.profile) } }
        }
    }

    /// A bot's work changed. The Chats list works a search's rows out as it
    /// draws, and nothing else it follows did, so it's told to draw.
    func searchedWorkChanged() {
        if !searchedWorkFollowed.isEmpty { objectWillChange.send() }
    }

    /// The workstream a message match was found in; nil for a chat's. Its
    /// own bot's only: two profiles can hold the same chat id.
    func workstream(of row: SessionContentSearchRow) -> BotWorkMatch? {
        let far = row.session?.combinedDashboardID ?? row.hit.dashboardID
        let ids = row.hit.identities.union(row.session.map(SessionContentSearch.identities(of:)) ?? [])
        let work = workStore(for: far)
        let owner = row.hit.profile ?? row.session?.profile ?? (far == nil ? activeProfile : nil)
        if let found = work.workstream(forSession: ids, of: owner) { return workMatch(found.item, profile: found.profile, in: far) }
        guard let profile = work.workstreamProfile(forSession: ids, of: owner) else { return nil }
        return BotWorkMatch(
            profile: profile, farDashboardID: far, dashboardName: far.flatMap { combinedDashboardBadge($0)?.name },
            botName: workBotDisplayName(profile: profile, work: work, farDashboardID: far),
            sessionID: row.openID, title: BotWorkSearch.name(fromChat: row.title)
        )
    }

    private func workMatch(_ item: BotWorkItem, profile: String, in far: UUID?) -> BotWorkMatch {
        BotWorkMatch(
            profile: profile, farDashboardID: far, dashboardName: far.flatMap { combinedDashboardBadge($0)?.name },
            botName: workBotDisplayName(profile: profile, work: workStore(for: far), farDashboardID: far),
            sessionID: item.sessionID, title: item.shownTitle, ref: item.ref, status: item.titleStatus
        )
    }
}
