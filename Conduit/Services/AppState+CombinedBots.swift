//
//  AppState+CombinedBots.swift
//  Conduit
//
//  All-live stage 4c: Bots Home shows every combined dashboard's bots.
//  Each other dashboard's roster is read through its kept client and
//  shown in the same grid as the dashboard on screen's, mixed in one order
//  for the group kept on this phone (until arranged, each dashboard's in
//  Saved Dashboards order), every portrait with its badge. A portrait's tap
//  opens the bot's chat in place through the kept connection, or switches
//  to that dashboard when it was let go; the portrait stays where it was.
//

import Foundation
import SwiftUI

/// Another combined dashboard's bots, with what they were read through,
/// the pictures it saved on this phone, and when.
struct CombinedDashboardBots: Equatable {
    let client: ObjectIdentifier
    let bots: [BotProfile]
    let avatars: [String: URL]
    let at: Date
    /// Each bot's ring color as its own dashboard gives it (its photo's
    /// colors and the picks made there), by profile (Eric, 2026-11-16: the
    /// far bots' rings took this dashboard's colors).
    var glows: [String: ProfileGlowRGB] = [:]
    /// The bots hidden there, left out of `bots`: their Bot Chats aren't
    /// offered anywhere, the widgets' last chat included, nor taken for an
    /// ordinary chat of their profile.
    var hiddenBots: [BotProfile] = []
}

/// One other dashboard's bots on Bots Home's grid.
struct CombinedDashboardBotsSection: Identifiable, Equatable {
    let dashboardID: UUID
    let badge: V2DashboardBadge
    let bots: [BotProfile]
    let avatars: [String: URL]
    var glows: [String: ProfileGlowRGB] = [:]
    var id: UUID { dashboardID }

    /// A bot's ring color, as its own dashboard draws it.
    @MainActor
    func color(_ bot: BotProfile) -> Color {
        AppState.botColor(bot, glow: glows[bot.name])
    }
}

/// One portrait of Bots Home's grid in a combined group: this dashboard's
/// bot, or another combined dashboard's.
struct CombinedBotsHomeItem: Identifiable {
    enum Kind {
        case own(BotProfile)
        case other(BotProfile, CombinedDashboardBotsSection)
    }

    let dashboardID: UUID?
    let kind: Kind

    var bot: BotProfile {
        switch kind {
        case .own(let bot), .other(let bot, _): return bot
        }
    }

    var id: String { CombinedBotsHomeOrder.key(dashboardID, bot.name) }

    var isOther: Bool {
        if case .other = kind { return true } else { return false }
    }
}

/// Bots Home's order for a combined group's bots: one list of keys (the
/// dashboard and the bot), mixed across the dashboards, kept on this phone.
/// Each Hermes keeps its own order for its own bots, as before; this one
/// only arranges the group's grid. A bot it doesn't name yet goes after the
/// ones it does.
enum CombinedBotsHomeOrder {
    static let storageKey = "CombinedBotsHomeOrder"

    static func key(_ dashboardID: UUID?, _ bot: String) -> String {
        "\(dashboardID?.uuidString ?? "-")|\(bot.lowercased())"
    }

    /// A dragged portrait's name as a key: another dashboard's portrait
    /// carries its key, this dashboard's its bot's name.
    static func key(dragged: String, onScreen: UUID?) -> String {
        isKey(dragged) ? dragged : key(onScreen, dragged)
    }

    /// Whether a dragged name is another dashboard's key (a dashboard id,
    /// or "-", then "|"), rather than a bot's name, which may hold "|".
    static func isKey(_ dragged: String) -> Bool {
        guard let bar = dragged.firstIndex(of: "|") else { return false }
        let head = dragged[..<bar]
        return head == "-" || UUID(uuidString: String(head)) != nil
    }

    static func load(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: storageKey) ?? []
    }

    static func save(_ order: [String], _ defaults: UserDefaults = .standard) {
        defaults.set(order, forKey: storageKey)
    }

    /// `items` in the saved order; the ones it doesn't name follow, as
    /// they came.
    static func ordered<Item>(_ items: [Item], saved: [String], key: (Item) -> String) -> [Item] {
        let place = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let known = items.filter { place[key($0)] != nil }.sorted { place[key($0)]! < place[key($1)]! }
        return known + items.filter { place[key($0)] == nil }
    }

    /// The saved order with `shown` keys it lacks added at the end, in
    /// the order shown.
    static func settled(_ saved: [String], shown: [String]) -> [String] {
        let known = Set(saved)
        return saved + shown.filter { !known.contains($0) }
    }

    /// A shown key holds the earliest place it or any of its twins has in
    /// the order (`twins`: the copies of the same bot on other dashboards
    /// of one Hermes, which the grid doesn't show), and the twins' keys
    /// leave the order, so a switch between two dashboards of one Hermes
    /// moves nothing and a drag moves the place the grid reads. A bot of
    /// the same name on another Hermes is never a twin.
    static func handingOn(_ order: [String], twins: [String: [String]]) -> [String] {
        var order = order
        for (key, copies) in twins {
            let group = Set([key] + copies)
            guard let at = order.firstIndex(where: group.contains) else { continue }
            order[at] = key
            order = order.enumerated().filter { $0.offset == at || !group.contains($0.element) }.map(\.element)
        }
        return order
    }

    /// `dragged` dropped on `target` takes its place, as on the Home
    /// Screen: carried on from before it, it lands just after it, else just
    /// before. Nil, or a target the order lacks: at the end.
    static func moving(_ order: [String], _ dragged: String, onto target: String?) -> [String] {
        guard dragged != target else { return order }
        let carriedOn = target.flatMap { target in
            order.firstIndex(of: dragged).flatMap { from in order.firstIndex(of: target).map { from < $0 } }
        } ?? false
        var order = order.filter { $0 != dragged }
        if let target, let index = order.firstIndex(of: target) {
            order.insert(dragged, at: carriedOn ? index + 1 : index)
        } else {
            order.append(dragged)
        }
        return order
    }
}

/// What the combined Bots Home grid and its one-Hermes evidence were last
/// built from, and what they came to. Each view of Bots Home, Chats' strip
/// and the category lists asks for them several times a redraw, and a
/// hidden tab redraws too, while building them walks every chat's id. The
/// inputs are compared, not tracked: an array nobody wrote to compares at
/// once by its storage, any other one row by row without hashing, and any
/// change, wherever it came from, builds them again. A dashboard with no
/// other dashboard's bots on its grid skips the memo and the evidence.
struct CombinedBotsMemo {
    struct EvidenceInputs: Equatable {
        let activeDashboardID: UUID?
        let registry: SavedDashboardRegistry
        let sessions: [SessionSummary]
        let cronSessions: [SessionSummary]
        let catalog: AllProfilesCatalog
        let waits: [NeedsYouItem]
        let otherWaits: [UUID: [NeedsYouItem]]
        let chats: [UUID: CombinedDashboardChats]
    }

    struct ItemsInputs: Equatable {
        let own: [BotProfile]
        let activeDashboardID: UUID?
        let registry: SavedDashboardRegistry
        let otherBots: [UUID: CombinedDashboardBots]
        let order: [String]
        let evidence: [UUID?: Set<String>]
    }

    var evidence: (inputs: EvidenceInputs, value: [UUID?: Set<String>])?
    var items: (inputs: ItemsInputs, value: [CombinedBotsHomeItem])?
}

extension AppState {
    /// Bots Home's grid while other combined dashboards' bots join it:
    /// every dashboard's bots in the group's one order, this dashboard's
    /// shown ones (`own`, in its own order) among them. Until it's arranged,
    /// each dashboard's in Saved Dashboards order, this one's included.
    func combinedBotsHomeItems(own: [BotProfile]) -> [CombinedBotsHomeItem] {
        // No other dashboard's bots: this one's own, with no evidence to read.
        guard !otherCombinedDashboardsBots.isEmpty else {
            return own.map { CombinedBotsHomeItem(dashboardID: activeDashboardID, kind: .own($0)) }
        }
        let inputs = CombinedBotsMemo.ItemsInputs(
            own: own,
            activeDashboardID: activeDashboardID,
            registry: savedDashboardRegistry,
            otherBots: combinedDashboardBots,
            order: combinedBotsHomeOrder,
            evidence: combinedHermesEvidence
        )
        if let memo = combinedBotsMemo.items, memo.inputs == inputs { return memo.value }
        let items = buildCombinedBotsHomeItems(own: own)
        combinedBotsMemo.items = (inputs, items)
        return items
    }

    private func buildCombinedBotsHomeItems(own: [BotProfile]) -> [CombinedBotsHomeItem] {
        let (shown, twins) = combinedBotsHomeGroup(own: own)
        // Only this dashboard's bots: its own order, as before the group.
        let othersShown = shown.containsOther
        guard othersShown || !twins.isEmpty else { return shown }
        // A bot kept as another dashboard's copy than before (a switch
        // between two dashboards of one Hermes) takes the place its twins
        // were saved at, so a switch moves nothing.
        let place = Dictionary(combinedBotsHomeOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func savedKey(_ item: CombinedBotsHomeItem) -> String {
            ([item.id] + (twins[item.id] ?? []))
                .compactMap { id in place[id].map { (id, $0) } }
                .min { $0.1 < $1.1 }?.0 ?? item.id
        }
        return CombinedBotsHomeOrder.ordered(shown, saved: combinedBotsHomeOrder, key: savedKey)
    }

    /// Each bot Bots Home shows to the keys of its copies on other
    /// dashboards of one Hermes, which it leaves out (issue 2640), from the
    /// rosters as they are now: the settle, a drag and Chats' strip read it.
    var combinedBotsHomeTwins: [String: [String]] {
        combinedBotsHomeGroup(own: shownBotRoster.filter { !$0.isHiddenByMeta }).twins
    }

    /// The group's bots, one copy per Hermes, in Saved Dashboards order,
    /// with each kept bot's twins.
    private func combinedBotsHomeGroup(own: [BotProfile]) -> (kept: [CombinedBotsHomeItem], twins: [String: [String]]) {
        let others = otherCombinedDashboardsBots
        let mine = own.map { CombinedBotsHomeItem(dashboardID: activeDashboardID, kind: .own($0)) }
        guard !others.isEmpty else { return (mine, [:]) }
        var items: [CombinedBotsHomeItem] = []
        var mineListed = false
        for dashboard in savedDashboardRegistry.dashboards {
            if dashboard.id == activeDashboardID {
                items += mine
                mineListed = true
            } else if let section = others.first(where: { $0.dashboardID == dashboard.id }) {
                items += section.bots.map { CombinedBotsHomeItem(dashboardID: dashboard.id, kind: .other($0, section)) }
            }
        }
        if !mineListed { items = mine + items }
        return Self.oneCopyPerHermes(items, evidence: combinedHermesEvidence)
    }

    /// What each dashboard of the group lists that only its Hermes could:
    /// its chats' ids and its waits' (Hermes' and the plugin's ids are
    /// random), so two dashboards sharing one are one Hermes saved at two
    /// addresses, bots or none (issue 2741). Bot Chats join in
    /// `oneHermesGroups`' callers.
    var combinedHermesEvidence: [UUID?: Set<String>] {
        // Always as the screen sees the group: the dashboard on screen's
        // own lists are its evidence, and every other dashboard's is what
        // was read through its kept connection. Read in another
        // dashboard's scope, the one on screen would have none, and could
        // never be found to be that dashboard's twin (issue 3210).
        guard actingOnRuntimeOnScreen else { return act(onRuntime: runtimeOnScreen) { combinedHermesEvidence } }
        let inputs = CombinedBotsMemo.EvidenceInputs(
            activeDashboardID: activeDashboardID,
            registry: savedDashboardRegistry,
            sessions: sessions,
            cronSessions: cronSessions,
            catalog: allProfilesCatalog,
            waits: needsYou.items,
            otherWaits: needsYou.otherDashboards,
            chats: combinedDashboardChats
        )
        if let memo = combinedBotsMemo.evidence, memo.inputs == inputs { return memo.value }
        let evidence = buildCombinedHermesEvidence()
        combinedBotsMemo.evidence = (inputs, evidence)
        return evidence
    }

    private func buildCombinedHermesEvidence() -> [UUID?: Set<String>] {
        // On a dashboard outside the group, the group's own are still kept
        // and answered in place: they have their evidence, it has none.
        let onScreenIsCombined = isInCombinedGroup(activeDashboardID)
        // A row with no id of its own goes by its place in the list
        // (normalizeSessions): a number any Hermes could give.
        func hostIDs<S: Sequence>(_ ids: S) -> Set<String> where S.Element == String {
            Set(ids.filter { !$0.isEmpty && Int($0) == nil })
        }
        func ids(_ rows: [SessionSummary]) -> Set<String> {
            hostIDs(rows.flatMap { [$0.id, $0.storedSessionId].compactMap { $0 } })
        }
        // The active lists carry kept dashboards' rows too; only its own
        // count for it, its other profiles' (All's catalog) included. A
        // kept dashboard's cache is all its own, each row marked with its id.
        let catalog = allProfilesCatalog.dashboardID == activeDashboardID ? allProfilesCatalog.sessions : []
        let own = (sessions + cronSessions + catalog).filter { $0.combinedDashboardID == nil }
        var evidence: [UUID?: Set<String>] = [:]
        if onScreenIsCombined {
            evidence[activeDashboardID] = ids(own).union(needsYou.items.map { "wait\u{1F}\($0.hostKey)" })
        }
        for dashboard in savedDashboardRegistry.dashboards where dashboard.id != activeDashboardID && isInCombinedGroup(dashboard.id) {
            // Its cron runs count as the dashboard on screen's do (issue 2761).
            let chats = combinedDashboardChats[dashboard.id].map { ids($0.sessions).union(hostIDs($0.cronIDs)) } ?? []
            let waits = (needsYou.otherDashboards[dashboard.id] ?? []).map { "wait\u{1F}\($0.hostKey)" }
            evidence[dashboard.id] = chats.union(waits)
        }
        return Self.addingHermesIDs(evidence, registry: savedDashboardRegistry.dashboards)
    }

    /// Each dashboard whose plugin names its Hermes install (plugin 0.297+)
    /// gives that id as evidence too: two with one id are one Hermes from
    /// the start, whatever their lists share (issues 2741, 2761). Only
    /// dashboards that already have evidence, so the group's own.
    /// What marks a plugin-reported Hermes id among a dashboard's evidence.
    nonisolated static let hermesIDEvidencePrefix = "hermes\u{1F}"

    nonisolated static func addingHermesIDs(_ evidence: [UUID?: Set<String>], registry: [SavedDashboard]) -> [UUID?: Set<String>] {
        var evidence = evidence
        for dashboard in registry {
            guard let hermes = dashboard.hermesID, evidence.keys.contains(dashboard.id) else { continue }
            evidence[dashboard.id, default: []].insert(hermesIDEvidencePrefix + hermes)
        }
        return evidence
    }

    /// Dashboards whose ids overlap are one Hermes, and so are two that
    /// each overlap a third (lists read at different times): each to its
    /// Hermes' number. A dashboard with no ids has none.
    static func oneHermesGroups(_ ids: [UUID?: Set<String>]) -> [UUID?: Int] {
        let known = ids.filter { !$0.value.isEmpty }
        var hermes: [UUID?: Int] = [:]
        for (at, dashboard) in known.keys.enumerated() { hermes[dashboard] = at }
        var merged = true
        while merged {
            merged = false
            for a in known.keys {
                for b in known.keys where !(known[a] ?? []).isDisjoint(with: known[b] ?? []) {
                    guard let ha = hermes[a], let hb = hermes[b], ha != hb else { continue }
                    let from = max(ha, hb), to = min(ha, hb)
                    for (d, h) in hermes where h == from { hermes[d] = to }
                    merged = true
                }
            }
        }
        return hermes
    }

    /// One Hermes saved at two addresses answers both with one roster: its
    /// bots show once, as this dashboard's, else as the first dashboard's in
    /// Saved Dashboards order, as a chat given twice does (issue 2640). Two
    /// dashboards are one Hermes when a bot of each has the same Bot Chat
    /// (its registry id is the host's own), or a chat or a wait in their
    /// lists (`evidence`, issue 2741); bots of one name on two Hermes that
    /// share none both show.
    /// `twins`: each kept bot's key to the keys of its copies left out.
    static func oneCopyPerHermes(
        _ items: [CombinedBotsHomeItem],
        evidence: [UUID?: Set<String>] = [:]
    ) -> (kept: [CombinedBotsHomeItem], twins: [String: [String]]) {
        var chats = evidence
        for item in items {
            if let id = item.bot.canonicalSession?.id { chats[item.dashboardID, default: []].insert(id) }
        }
        let hermes = oneHermesGroups(chats)
        func oneHermes(_ a: UUID?, _ b: UUID?) -> Bool {
            a == b || (hermes[a] != nil && hermes[a] == hermes[b])
        }
        // This dashboard's come first in `items` only when it heads Saved
        // Dashboards: take them first so its copy is the one kept.
        let first = items.filter { if case .own = $0.kind { return true } else { return false } }
        var kept: [CombinedBotsHomeItem] = []
        var dropped = Set<String>()
        var twins: [String: [String]] = [:]
        for item in first + items.filter({ if case .own = $0.kind { return false } else { return true } }) {
            let name = item.bot.name.lowercased()
            if let twin = kept.first(where: { $0.dashboardID != item.dashboardID && $0.bot.name.lowercased() == name && oneHermes($0.dashboardID, item.dashboardID) }) {
                dropped.insert(item.id)
                twins[twin.id, default: []].append(item.id)
            } else {
                kept.append(item)
            }
        }
        return (dropped.isEmpty ? items : items.filter { !dropped.contains($0.id) }, twins)
    }

    /// Every other dashboard of the group has its bots on the grid: until
    /// then the grid keeps its starting order (Saved Dashboards order)
    /// rather than fixing a partial one.
    var combinedBotsHomeRostersIn: Bool {
        savedDashboardRegistry.dashboards.allSatisfy { dashboard in
            dashboard.id == activeDashboardID || !isInCombinedGroup(dashboard.id)
                || !(combinedDashboardBots[dashboard.id]?.bots.isEmpty ?? true)
        }
    }

    /// The grid as shown names every bot the order lacks: they keep the
    /// place they have now, so a switch never moves them.
    func settleCombinedBotsHomeOrder(_ shown: [String]) {
        // A dashboard out of the group (removed, or no longer combined)
        // leaves the order with its bots, whether or not every roster is in.
        let kept = combinedBotsHomeOrderInGroup
        let settled = combinedBotsHomeRostersIn
            ? CombinedBotsHomeOrder.settled(CombinedBotsHomeOrder.handingOn(kept, twins: combinedBotsHomeTwins), shown: shown) : kept
        guard settled != combinedBotsHomeOrder else { return }
        combinedBotsHomeOrder = settled
        CombinedBotsHomeOrder.save(settled, defaults)
    }

    /// The saved order without the keys of dashboards out of the group.
    /// "-" is a dashboard with no saved entry: not one that left.
    var combinedBotsHomeOrderInGroup: [String] {
        let group = Set(savedDashboardRegistry.dashboards.map(\.id).filter { isInCombinedGroup($0) }.map(\.uuidString))
        return combinedBotsHomeOrder.filter { key in
            key.split(separator: "|", maxSplits: 1).first.map { $0 == "-" || group.contains(String($0)) } ?? false
        }
    }

    /// The group changed: a dashboard that left takes its bots out of the
    /// order at once, not only when a mixed grid next draws.
    func pruneCombinedBotsHomeOrder() {
        let kept = combinedBotsHomeOrderInGroup
        guard kept != combinedBotsHomeOrder else { return }
        combinedBotsHomeOrder = kept
        CombinedBotsHomeOrder.save(kept, defaults)
    }

    /// A portrait of the mixed grid dropped on another (`onto`, its key),
    /// or at the end (nil). Either may be this dashboard's or another's.
    func moveCombinedBot(_ dragged: String, onto target: String?, shown: [String]) {
        let saved = combinedBotsHomeRostersIn
            ? CombinedBotsHomeOrder.handingOn(combinedBotsHomeOrder, twins: combinedBotsHomeTwins) : combinedBotsHomeOrder
        let order = CombinedBotsHomeOrder.settled(saved, shown: shown)
        let moved = CombinedBotsHomeOrder.moving(
            order,
            CombinedBotsHomeOrder.key(dragged: dragged, onScreen: activeDashboardID),
            onto: target
        )
        guard moved != combinedBotsHomeOrder else { return }
        combinedBotsHomeOrder = moved
        CombinedBotsHomeOrder.save(moved, defaults)
        // The Watch's Home lists a group's bots in this order too.
        shareWatchCallVoices()
    }

    /// How long another dashboard's roster stands before a read again.
    static let combinedDashboardBotsMaxAge: TimeInterval = 300

    /// Reads each other combined dashboard's bots through its kept client.
    /// Quiet on failure: a roster that can't be read keeps what it showed.
    /// `maxAge`: how old a stored roster may be and still stand (Bots Home
    /// asks sooner, for its unread dots).
    func readOtherCombinedDashboardsBots(force: Bool = false, maxAge: TimeInterval = combinedDashboardBotsMaxAge,
                                         now: Date = Date()) async {
        let kept = keptDashboardRuntimes.filter { isInCombinedGroup($0.key) && $0.key != activeDashboardID }
        // One that dropped by itself keeps its last list until it's back;
        // out of the group or opened here, it goes.
        if combinedDashboardBots.keys.contains(where: { !isInCombinedGroup($0) || $0 == activeDashboardID }) {
            combinedDashboardBots = combinedDashboardBots.filter { isInCombinedGroup($0.key) && $0.key != activeDashboardID }
        }
        for (id, runtime) in kept.sorted(by: { $0.value.keptAt < $1.value.keptAt }) {
            guard isSceneActive else { return }
            let client = ObjectIdentifier(runtime.client)
            if !force, let last = combinedDashboardBots[id], last.client == client,
               now.timeIntervalSince(last.at) < maxAge { continue }
            let removals = offlineChatCache.removals
            let asked = nextKeptAnswerTurn()
            let snapshot: BotRosterSnapshot?
            if let keptDashboardBotRosterReader {
                snapshot = try? await keptDashboardBotRosterReader(runtime.client)
            } else {
                snapshot = try? await runtime.client.botRoster()
            }
            // Let go, opened, or out of the group while the read was out.
            guard let snapshot, keptDashboardRuntimes[id]?.client === runtime.client, activeDashboardID != id,
                  isInCombinedGroup(id) else { continue }
            // A read started later already stored its roster: keep that one.
            if let stored = combinedDashboardBots[id], stored.at > now { continue }
            // Kept on the phone for that dashboard, as its own visit keeps
            // it, so the next launch's grid has its bots from the first frame.
            // An empty answer (a Hermes still starting) keeps the copy it
            // had, on the phone and on the grid while the grid shows it.
            if snapshot.bots.isEmpty, combinedDashboardBotsAreKeptCopy(id) { continue }
            if !snapshot.bots.isEmpty {
                keepFarRead(KeptBotRoster(bots: BotProfile.displayOrder(snapshot.bots), desktopGroups: snapshot.desktopGroups)
                    .cappingPictures(), as: KeptRoute.botRoster, profile: KeptRoute.everyProfile, dashboardID: id,
                    removals: removals, turn: asked)
            }
            let bots = BotProfile.displayOrder(snapshot.bots.filter { !$0.isHiddenByMeta })
            let avatars = profileAppearanceStore.loadAvatarURLs(dashboardID: id)
            combinedDashboardBots[id] = CombinedDashboardBots(
                client: client,
                bots: bots,
                avatars: avatars,
                at: now,
                glows: combinedDashboardGlows(id, bots: bots, avatars: avatars),
                hiddenBots: snapshot.bots.filter(\.isHiddenByMeta)
            )
            // A bot first seen there starts with its Bot Chat read (issue 4349).
            seedBotsHomeReadBaselines(bots: bots, dashboardID: id)
            readUnreadBotsWork(on: id, bots: snapshot.bots)
            // Its Bot Chats in Siri, Spotlight and the widgets.
            publishCombinedWidgetWorkspaces()
        }
    }

    /// Stands in for a kept client on a roster from the phone's copy: no
    /// client is it, so the first read through one always runs.
    static let keptRosterStandIn = NSObject()

    /// Another dashboard's bots on the grid are the phone's copy, not yet
    /// read through its kept client this run.
    func combinedDashboardBotsAreKeptCopy(_ id: UUID) -> Bool {
        combinedDashboardBots[id]?.client == ObjectIdentifier(Self.keptRosterStandIn)
    }

    /// A launch (or a visit here) with another combined dashboard's bots not
    /// read yet this run: its roster as the phone kept it, from its last
    /// visit or its last read through a kept connection, so Bots Home draws
    /// the whole group in its order from the first frame rather than this
    /// dashboard's bots alone, the others joining seconds later (Eric,
    /// 2026-12-16, "make the app feel snappier"; Gridania: 7 of 13 bots for
    /// 2.7 s). A read through the kept client replaces it.
    func seedOtherCombinedDashboardsBotsFromKept() {
        guard isInCombinedGroup(activeDashboardID) else { return }
        for dashboard in savedDashboardRegistry.dashboards
        where dashboard.id != activeDashboardID && isInCombinedGroup(dashboard.id) && combinedDashboardBots[dashboard.id] == nil
            // An address edited and not taken up yet keeps no connection to
            // replace the old host's copy.
            && dashboard.pendingURL == nil {
            // A Face ID-protected dashboard's copy shows only once this
            // launch's Face ID holds for it, as its own saved copy does.
            if let credentials = savedSignInCredentials(dashboardID: dashboard.id), credentials.requiresFaceID,
               !faceIDUnlockHolds(for: dashboard.id, credentials) { continue }
            guard let roster = keptRead(KeptBotRoster.self, KeptRoute.botRoster, profile: KeptRoute.everyProfile,
                                        dashboardID: dashboard.id) else { continue }
            let kept = StarterFaces.assign(roster.bots).map { bot in
                var bot = bot
                bot.isKeptCopy = true
                return bot
            }
            seedCombinedDashboardBots(dashboard.id, from: kept, clientID: ObjectIdentifier(Self.keptRosterStandIn),
                                      now: .distantPast)
        }
    }

    /// A dashboard just left, kept connected: its bots as it showed them,
    /// so Bots Home has them before the first read through the kept client.
    /// `glows`: the ring colors it drew them in; worked out from its
    /// pictures when not given.
    func seedCombinedDashboardBots(_ id: UUID, from roster: [BotProfile], client: HermesClient,
                                   glows: [String: ProfileGlowRGB]? = nil, now: Date = Date()) {
        seedCombinedDashboardBots(id, from: roster, clientID: ObjectIdentifier(client), glows: glows, now: now)
    }

    private func seedCombinedDashboardBots(_ id: UUID, from roster: [BotProfile], clientID: ObjectIdentifier,
                                           glows: [String: ProfileGlowRGB]? = nil, now: Date) {
        let bots = BotProfile.displayOrder(roster.filter { !$0.isHiddenByMeta })
        let hidden = roster.filter(\.isHiddenByMeta)
        // Every bot hidden there is still a roster to keep: the widgets
        // drop those bots' Bot Chats from the switch on.
        guard !bots.isEmpty || !hidden.isEmpty else { return }
        let avatars = profileAppearanceStore.loadAvatarURLs(dashboardID: id)
        combinedDashboardBots[id] = CombinedDashboardBots(
            client: clientID,
            bots: bots,
            avatars: avatars,
            at: now,
            // A color it gave a bot before and doesn't give now (a picture
            // it couldn't read yet) stays, rather than the name's stand-in.
            glows: (glows ?? combinedDashboardGlows(id, bots: bots, avatars: avatars))
                .merging(combinedDashboardBots[id]?.glows ?? [:]) { now, _ in now },
            hiddenBots: hidden
        )
    }

    /// Another combined dashboard's ring colors, as it gives them on its
    /// own screen (`profileGlowColors`): its pictures' colors, the picks
    /// made there, in its profiles' order, so no two of its bots share one.
    func combinedDashboardGlows(_ id: UUID, bots: [BotProfile], avatars: [String: URL]) -> [String: ProfileGlowRGB] {
        var order = otherCombinedDashboardProfiles(id) ?? []
        for bot in bots where !order.contains(bot.name) { order.append(bot.name) }
        var palettes: [String: [ProfileGlowRGB]] = [:]
        for profile in order {
            guard let url = Self.avatar(in: avatars, for: profile) else { continue }
            if let known = profileGlowPalettes.byURL[url] {
                palettes[profile] = known
                continue
            }
            guard let image = ProfileAvatarImageCache.image(at: url)?.cgImage else { continue }
            let colors = ProfileGlowPalette.colors(from: image)
            profileGlowPalettes.byURL[url] = colors
            palettes[profile] = colors
        }
        let picked = profileAppearanceStore.loadGlowColors(dashboardID: id).compactMapValues(ProfileGlowRGB.init(hex:))
        return ProfileGlowAssignment.assign(order: order, palettes: palettes, picked: picked)
    }

    /// The other combined dashboards' sections, in Saved Dashboards order.
    /// Only while the dashboard on screen is in the group.
    var otherCombinedDashboardsBots: [CombinedDashboardBotsSection] {
        guard isInCombinedGroup(activeDashboardID) else { return [] }
        return savedDashboardRegistry.dashboards.compactMap { dashboard in
            guard dashboard.id != activeDashboardID, isInCombinedGroup(dashboard.id),
                  let read = combinedDashboardBots[dashboard.id], !read.bots.isEmpty,
                  let badge = combinedDashboardBadge(dashboard.id) else { return nil }
            return CombinedDashboardBotsSection(
                dashboardID: dashboard.id,
                badge: V2DashboardBadge(letter: badge.letter, colorIndex: badge.colorIndex, name: badge.name),
                bots: read.bots,
                avatars: read.avatars,
                glows: read.glows
            )
        }
    }

    /// Opens another combined dashboard's bot. Kept connected, its Bot Chat
    /// opens in place on its own runtime, with no switch (during a call
    /// too), as its Chats row opens it. Only a dashboard whose kept
    /// connection was let go still switches there (through a new sign-in),
    /// then opens the bot's chat as a link to it opens.
    /// `zooms`: the chat grows out of the portrait (not when it opens
    /// beside the grid).
    func openCombinedBot(_ bot: BotProfile, in dashboardID: UUID, zooms: Bool = true) {
        if openCombinedBotInPlace(bot, in: dashboardID, zooms: zooms) { return }
        guard !refusesCombinedSwitchDuringCall(to: dashboardID) else { return }
        // The chat grows out of the portrait as this dashboard's do: the
        // portrait stays where it is through the switch (the group's one
        // order), now this dashboard's, under the same name.
        if zooms { botZoom.tap(bot.name) }
        // Each tap counts, so a second combined tap during the switch is the
        // later choice over the first.
        botChatOpenRequests &+= 1
        let request = botChatOpenRequests
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Its chat opens as soon as this connection has read the roster
            // that names it, beside the sync rather than after it (Eric,
            // 2026-11-16: still noticeable), as a tap while connecting does.
            await self.switchToCombinedDashboardUntilSettled(dashboardID, readyEarly: {
                self.botRosterVerifiedForCurrentConnection && Self.linkedBot(named: bot.name, in: self.botRoster) != nil
            })
            // Another dashboard picked meanwhile owns the screen.
            guard self.activeDashboardID == dashboardID else {
                // No chat comes: the arm goes, so a namesake here never
                // zooms another open.
                if zooms { self.botZoom.openFailed(bot.name) }
                return
            }
            // A list tap or link made during the switch is the later
            // choice (`botChatOpenRequests`); its own open owns the zoom.
            guard request == self.botChatOpenRequests else { return }
            // The tap's own request carries on, so a tap landing before the
            // link's task starts is the later choice, not lost to a second
            // count (issue 2792).
            self.openLinkedBotChat(bot.name, inDashboard: dashboardID, counted: request)
        }
    }

    /// The portrait's tap, in place: the bot as its own dashboard names it
    /// (its kept runtime's roster, else Bots Home's read), its Bot Chat
    /// opened on that dashboard's runtime across its awaits. The chat grows
    /// out of the portrait where it stands, under its combined key, since
    /// no switch makes it one of this dashboard's. False when its dashboard
    /// isn't kept connected: the tap switches.
    private func openCombinedBotInPlace(_ bot: BotProfile, in dashboardID: UUID, zooms: Bool) -> Bool {
        guard let runtime = farBotChatRuntime(in: dashboardID) else { return false }
        let far = Self.linkedBot(named: bot.name, in: farBotRoster(in: dashboardID)) ?? bot
        let zoomKey = CombinedBotsHomeOrder.key(dashboardID, bot.name)
        ensureKeptPluginReport(for: dashboardID)
        widgetLaunchCoordinator.supersede()
        if zooms { botZoom.tap(zoomKey) }
        // Each tap counts: an open still waiting on a switch or a link
        // stands down for this one.
        botChatOpenRequests &+= 1
        let request = botChatOpenRequests
        let writes = errorMessageWrites
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.actAcrossAwaits(onRuntime: runtime) {
                await self.openBotChatOutcome(for: far)
            }
            switch outcome {
            case .opened, .restoreFailed:
                // Its chat comes forward over the grid, as a link's does.
                self.dismissSidebarDrawer()
            case .superseded:
                // A newer tap owns the zoom, its own arm included.
                if zooms, request == self.botChatOpenRequests { self.botZoom.openFailed(zoomKey) }
            case .failed:
                // A newer tap owns the zoom and what the grid says.
                guard request == self.botChatOpenRequests else { return }
                if zooms { self.botZoom.openFailed(zoomKey) }
                // The grid still shows: it says why, as this dashboard's
                // portraits do (`openBotChatFromList`).
                if let error = self.errorMessage, self.errorMessageWrites != writes {
                    self.botsListNotice = error
                    self.errorMessage = nil
                } else {
                    self.botsListNotice = AppLocalization.string("Could not open \(far.displayLabel)'s Bot Chat.")
                }
            }
        }
        return true
    }

    /// What another combined dashboard's plugin serves, read once per kept
    /// connection. Nil when it can't be read.
    func combinedDashboardCapabilities(_ id: UUID, _ runtime: KeptDashboardRuntime) async -> Set<String>? {
        let bridge = ObjectIdentifier(runtime.bridge)
        if let known = combinedDashboardPluginCapabilities[id], known.bridge == bridge { return known.capabilities }
        guard let response = try? await readKeptDashboardJSON(runtime.bridge, path: NotifierPluginStatus.path),
              keptDashboardRuntimes[id]?.bridge === runtime.bridge,
              let report = KeptPluginReport(bridge: bridge, response: response) else { return nil }
        // With its version, which a kept runtime taking this report reads
        // its version-gated features by (issue 3209).
        combinedDashboardPluginCapabilities[id] = report
        noteDashboardHermesName(id, NotifierPluginStatus.hermesName(from: response),
                                hermesID: NotifierPluginStatus.hermesID(from: response))
        return report.capabilities
    }

    /// Reads another combined dashboard's bot's work through its kept
    /// connection, as this dashboard's portraits read theirs each time
    /// Bots Home shows (Eric, 2026-11-16). Quiet on failure: its pill keeps
    /// what it showed.
    func refreshCombinedDashboardBotWork(_ id: UUID, profile: String) async {
        guard id != activeDashboardID, isInCombinedGroup(id), let runtime = keptDashboardRuntimes[id],
              let capabilities = await combinedDashboardCapabilities(id, runtime),
              capabilities.contains(BotWorkstreamsClient.capability) else { return }
        let bridge = runtime.bridge
        // Kept anew (opened and left again) while the read was out: the
        // work that switch seeded is newer than this read.
        let keptAt = runtime.keptAt
        let parameter = capabilities.contains(DashboardPath.dashboardProfilesCapability)
            ? DashboardPath.conduitProfileParameter : "profile"
        let client = BotWorkstreamsClient(profile: profile, parameter: parameter) { [weak self] path, _, _ in
            guard let self else { throw DashboardTicketBridgeError.notReady }
            return try await self.readKeptDashboardJSON(bridge, path: path)
        }
        guard let snapshot = try? await client.list(holding: combinedDashboardBotWork[id]?[profile.lowercased()]),
              // Let go, opened, or out of the group while the read was out.
              keptDashboardRuntimes[id]?.bridge === bridge, keptDashboardRuntimes[id]?.keptAt == keptAt,
              activeDashboardID != id, isInCombinedGroup(id) else { return }
        combinedDashboardBotWork[id, default: [:]][profile.lowercased()] = snapshot
    }

    /// Another combined dashboard's bot's pill on Bots Home, worked out as
    /// this dashboard's are: its work as last read, and the waits in its
    /// chats that Needs you read there (none of its workstreams').
    func combinedBotStatus(_ bot: BotProfile, in id: UUID) -> BotPortraitStatus {
        let snapshot = combinedDashboardBotWork[id]?[bot.name.lowercased()]
        return .of(snapshot, chats: BotLiveChats(waiting: combinedBotChatWaits(bot, in: id).count))
    }

    /// The waits in another combined dashboard's bot's chats, newest first,
    /// leaving out its workstreams' (its work counts those).
    func combinedBotChatWaits(_ bot: BotProfile, in id: UUID) -> [NeedsYouItem] {
        let known = combinedDashboardBotWork[id]?[bot.name.lowercased()]?.knownSessionIDs ?? []
        return (needsYou.otherDashboards[id] ?? []).filter {
            $0.roomID == nil && $0.asked == nil && Self.profilesMatch($0.profile, bot.name)
                && Set($0.sessionIDs).isDisjoint(with: known)
        }
        .sorted { $0.since > $1.since }
    }

    /// Another combined dashboard's portrait in Bots Home's mixed grid, by
    /// its key (CombinedBotsHomeOrder.key).
    func combinedBotsHomeBot(forKey key: String) -> (bot: BotProfile, section: CombinedDashboardBotsSection)? {
        guard CombinedBotsHomeOrder.isKey(key) else { return nil }
        for section in otherCombinedDashboardsBots {
            if let bot = section.bots.first(where: { CombinedBotsHomeOrder.key(section.dashboardID, $0.name) == key }) {
                return (bot, section)
            }
        }
        return nil
    }

    /// The bot of your own other Hermes, over an own Link, that another
    /// combined dashboard's bot is to this Hermes: the room started on Bots
    /// Home brings it as New Group Chat does (Eric, 2026-11-16: dragging a
    /// far bot onto one here started no room). The Link whose bots are
    /// most of that dashboard's, so a profile name two Hermes share goes to
    /// the right one; nil when none or two Links tie, or it can't join a
    /// room another Hermes hosts.
    func ownHermesBot(forCombined bot: BotProfile, in dashboardID: UUID) -> OwnHermesBot? {
        let own = invitableOwnBots
        let theirs = Set((combinedDashboardBots[dashboardID]?.bots ?? []).map { $0.name.lowercased() })
        let named = own.filter { Self.profilesMatch($0.profile, bot.name) }
        let scored = Set(named.map(\.linkID)).map { link in
            (link, own.filter { $0.linkID == link && theirs.contains($0.profile.lowercased()) }.count)
        }
        .sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 > 0, scored.count == 1 || scored[1].1 < best.1,
              let found = named.first(where: { $0.linkID == best.0 }), found.ready else { return nil }
        return found
    }

    /// The chat wait its Needs you pill opens: only when none of its
    /// workstreams waits, as this dashboard's portraits; else the pill
    /// opens its overview, where that work is.
    func combinedBotChatWaitThePillOpens(_ bot: BotProfile, in id: UUID) -> NeedsYouItem? {
        let snapshot = combinedDashboardBotWork[id]?[bot.name.lowercased()]
        guard (snapshot?.isOn == true ? snapshot?.needsYouCount ?? 0 : 0) == 0 else { return nil }
        return combinedBotChatWaits(bot, in: id).first
    }

    /// Another combined dashboard's bot's overview. Kept connected, it shows
    /// in place, with no switch (during a call too): `show` gets the bot as
    /// its own dashboard names it and that dashboard's id, and the sheet
    /// reads and acts on its work through its kept connection. Only a
    /// dashboard whose kept connection was let go switches there first,
    /// and then `show` gets the bot as that dashboard, now on screen,
    /// lists it, with no id.
    func openCombinedBotOverview(
        _ bot: BotProfile,
        in dashboardID: UUID,
        show: @escaping (BotProfile, UUID?) -> Void
    ) {
        if farBotChatRuntime(in: dashboardID) != nil {
            ensureKeptPluginReport(for: dashboardID)
            show(Self.linkedBot(named: bot.name, in: farBotRoster(in: dashboardID)) ?? bot, dashboardID)
            return
        }
        guard !refusesCombinedSwitchDuringCall(to: dashboardID) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.switchToCombinedDashboardUntilSettled(dashboardID)
            guard self.activeDashboardID == dashboardID else { return }
            show(self.shownBotRoster.first { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame } ?? bot, nil)
        }
    }

    /// Switches to another combined dashboard and returns as soon as the
    /// switch's sync settles there, not after the reads that follow it
    /// (Eric, 2026-11-16: opening another dashboard's bot took too long).
    /// Its bot, its Needs you row and its Pulse chip all open this way
    /// (#2644 review). Returns early on cancellation too; the caller checks
    /// which dashboard is on screen.
    /// `readyEarly`: what lets the open go before the sync settles, once
    /// the dashboard is connected (a bot's chat needs only its roster read).
    /// `stillWanted`: asked before the switch and while waiting for its
    /// sync, so a newer navigation there stops it taking the screen.
    func switchToCombinedDashboardUntilSettled(_ dashboardID: UUID, readyEarly: (() -> Bool)? = nil,
                                               stillWanted: @escaping () -> Bool = { true }) async {
        let switching = CombinedSwitchUnderWay()
        Task { @MainActor in
            await self.switchDashboard(to: dashboardID, stillWanted: stillWanted)
            switching.finished = true
        }
        while !switching.finished, !Task.isCancelled, stillWanted(), activeDashboardID != dashboardID
                || (chatSyncSettledDashboardID != dashboardID && !(isConnected && readyEarly?() == true)) {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }
}

/// A switch an open of another dashboard's bot started, until it returns.
@MainActor
private final class CombinedSwitchUnderWay {
    var finished = false
}

extension Array where Element == CombinedBotsHomeItem {
    /// Another combined dashboard's bot is among them: Bots Home then draws
    /// the group's mixed grid (issue 3490).
    var containsOther: Bool { contains(where: \.isOther) }
}

/// Bots Home's search decisions, kept out of the views so they're tested
/// (issue 3490).
enum BotsHomeSearch {
    /// Every bot Bots Home can show, for whether search is offered: the
    /// group's grid (`items`, one copy per Hermes) and this dashboard's
    /// hidden bots.
    static func botCount(items: [CombinedBotsHomeItem], hidden: Int) -> Int {
        items.count + hidden
    }

    /// Whether this dashboard's matches wear its badge and offer no
    /// Reorder Bots: whenever another dashboard's bots are on Bots Home,
    /// matching the query or not, as in the group's mixed grid.
    static func isMixed(items: [CombinedBotsHomeItem]) -> Bool {
        items.containsOther
    }
}
