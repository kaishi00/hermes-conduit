//
//  PinnedBotStore.swift
//  Conduit
//
//  Per-dashboard storage and resolution for the optional Pinned Bot tab
//  (`V2Tab.pinnedBot`). Each active dashboard stores an optional explicit
//  pin (`PinnedBotSelection`) naming either one of its own bots or a bot
//  from another combined dashboard. Unpinned dashboards fall back to the
//  `"default"` profile on the active dashboard; an explicit pin whose bot
//  is no longer present in the loaded roster resolves to `.deleted(name:)`.
//

import Combine
import Foundation

/// A bot pinned to the optional Pinned Bot tab for one active dashboard.
struct PinnedBotSelection: Codable, Equatable, Hashable {
    /// Nil when the pinned bot lives on the active dashboard itself; non-nil
    /// when pinning a bot from another combined dashboard.
    let dashboardID: UUID?
    let profileName: String

    static let defaultProfileName = "default"
    static let fallback = PinnedBotSelection(dashboardID: nil, profileName: defaultProfileName)

    /// Matches a candidate bot on `botDashboardID` (nil for the active
    /// dashboard) against this selection, normalizing an explicit reference
    /// to `activeDashboardID` to nil and comparing profile names case-insensitively.
    func matches(profileName: String, botDashboardID: UUID?, activeDashboardID: UUID?) -> Bool {
        let normalizedSelf = dashboardID == activeDashboardID ? nil : dashboardID
        let normalizedOther = botDashboardID == activeDashboardID ? nil : botDashboardID
        return normalizedSelf == normalizedOther
            && self.profileName.caseInsensitiveCompare(profileName) == .orderedSame
    }
}

/// Resolution of a dashboard's pinned bot against loaded rosters.
enum PinnedBotResolution: Equatable {
    /// A live bot matched in either the active dashboard's roster
    /// (`dashboardID == nil`) or another combined dashboard's roster
    /// (`dashboardID != nil`).
    case bot(BotProfile, dashboardID: UUID?)
    /// An explicit pin was stored for the active dashboard, the target
    /// roster has loaded (or the combined dashboard is no longer available),
    /// and the pinned bot is no longer present.
    case deleted(name: String)
    /// Waiting for the relevant roster to load, or no explicit pin is set
    /// and `"default"` is not yet present in the roster.
    case pending(PinnedBotSelection)
}

/// Persists per-dashboard pinned bot selections in `UserDefaults` and
/// publishes changes so the Pinned Bot tab, tab marks, settings sheet and
/// bot context menus stay in sync.
@MainActor
final class PinnedBotStore: ObservableObject {
    static let shared = PinnedBotStore()
    static let key = "conduit.v2.pinnedBots"

    @Published private(set) var selections: [String: PinnedBotSelection]

    private let defaults: UserDefaults
    private var defaultsObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selections = Self.load(from: defaults)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    /// The explicit pin for `activeDashboardID`, or nil when falling back to `"default"`.
    func selection(for activeDashboardID: UUID?) -> PinnedBotSelection? {
        selections[Self.storageKey(for: activeDashboardID)]
    }

    /// Pins `profileName` (from `botDashboardID`, or nil for the active dashboard)
    /// as the Pinned Bot for `activeDashboardID`.
    func pin(profileName: String, botDashboardID: UUID? = nil, for activeDashboardID: UUID?) {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalizedFar = botDashboardID == activeDashboardID ? nil : botDashboardID
        let next = PinnedBotSelection(dashboardID: normalizedFar, profileName: trimmed)
        let bucket = Self.storageKey(for: activeDashboardID)
        guard selections[bucket] != next else { return }
        selections[bucket] = next
        persist()
    }

    /// Clears the explicit pin for `activeDashboardID`, reverting to the `"default"` fallback.
    func unpin(for activeDashboardID: UUID?) {
        let bucket = Self.storageKey(for: activeDashboardID)
        guard selections.removeValue(forKey: bucket) != nil else { return }
        persist()
    }

    /// Whether `(profileName, botDashboardID)` is explicitly pinned for `activeDashboardID`.
    func isPinned(profileName: String, botDashboardID: UUID? = nil, for activeDashboardID: UUID?) -> Bool {
        guard let current = selection(for: activeDashboardID) else { return false }
        return current.matches(profileName: profileName, botDashboardID: botDashboardID, activeDashboardID: activeDashboardID)
    }

    func reload() {
        let stored = Self.load(from: defaults)
        if stored != selections { selections = stored }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(selections) else { return }
        defaults.set(data, forKey: Self.key)
    }

    private static func load(from defaults: UserDefaults) -> [String: PinnedBotSelection] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: PinnedBotSelection].self, from: data) else {
            return [:]
        }
        return decoded
    }

    nonisolated static func storageKey(for dashboardID: UUID?) -> String {
        dashboardID?.uuidString ?? "default"
    }

    /// Resolves a dashboard's pinned bot selection against loaded rosters.
    ///
    /// - Parameters:
    ///   - selection: Explicit pin for `activeDashboardID`, or nil to fall back to `"default"`.
    ///   - activeDashboardID: The currently active dashboard ID.
    ///   - ownRoster: Bots currently known for the active dashboard.
    ///   - ownRosterLoaded: Whether the active dashboard's roster has answered for the current connection.
    ///   - combinedRosters: Known bots per other combined dashboard ID.
    ///   - loadedCombinedDashboardIDs: Combined dashboard IDs whose rosters have been read.
    ///   - availableCombinedDashboardIDs: Other dashboard IDs currently in the active dashboard's combined group.
    nonisolated static func resolve(
        selection: PinnedBotSelection?,
        activeDashboardID: UUID?,
        ownRoster: [BotProfile],
        ownRosterLoaded: Bool,
        combinedRosters: [UUID: [BotProfile]] = [:],
        loadedCombinedDashboardIDs: Set<UUID> = [],
        availableCombinedDashboardIDs: Set<UUID> = []
    ) -> PinnedBotResolution {
        guard let selection else {
            if let defaultBot = ownRoster.first(where: {
                $0.name.caseInsensitiveCompare(PinnedBotSelection.defaultProfileName) == .orderedSame
            }) {
                return .bot(defaultBot, dashboardID: nil)
            }
            return .pending(.fallback)
        }

        let targetFarID = selection.dashboardID == activeDashboardID ? nil : selection.dashboardID
        if let farID = targetFarID {
            let farBots = combinedRosters[farID] ?? []
            if let match = farBots.first(where: {
                $0.name.caseInsensitiveCompare(selection.profileName) == .orderedSame
            }) {
                return .bot(match, dashboardID: farID)
            }
            if loadedCombinedDashboardIDs.contains(farID)
                || (ownRosterLoaded && !availableCombinedDashboardIDs.contains(farID)) {
                return .deleted(name: selection.profileName)
            }
            return .pending(selection)
        }

        if let match = ownRoster.first(where: {
            $0.name.caseInsensitiveCompare(selection.profileName) == .orderedSame
        }) {
            return .bot(match, dashboardID: nil)
        }
        return ownRosterLoaded ? .deleted(name: selection.profileName) : .pending(selection)
    }
}

extension AppState {
    /// Whether the active dashboard's bot roster has been loaded (or confirmed unsupported).
    var isOwnBotRosterLoadedForPinnedBot: Bool {
        botRosterVerifiedForCurrentConnection || botModePhase == .available || botModePhase == .gatewayUnsupported
    }

    /// Resolves the pinned bot for the currently active dashboard.
    func resolvedPinnedBot(store: PinnedBotStore? = nil) -> PinnedBotResolution {
        let resolvedStore = store ?? .shared
        var combinedRosters: [UUID: [BotProfile]] = [:]
        var loadedCombined: Set<UUID> = []
        let availableCombined: Set<UUID> = isInCombinedGroup(activeDashboardID)
            ? Set(savedDashboardRegistry.dashboards.map(\.id).filter { $0 != activeDashboardID && isInCombinedGroup($0) })
            : []

        for dashboardID in availableCombined {
            let keptBots = keptDashboardRuntimes[dashboardID]?.runtime.botRoster ?? []
            let cached = combinedDashboardBots[dashboardID]
            let all = keptBots + (cached?.bots ?? []) + (cached?.hiddenBots ?? [])
            if !all.isEmpty {
                combinedRosters[dashboardID] = all
            }
            if keptDashboardRuntimes[dashboardID]?.runtime.botRosterVerifiedForCurrentConnection == true
                || cached != nil {
                loadedCombined.insert(dashboardID)
            }
        }

        return PinnedBotStore.resolve(
            selection: resolvedStore.selection(for: activeDashboardID),
            activeDashboardID: activeDashboardID,
            ownRoster: shownBotRoster,
            ownRosterLoaded: isOwnBotRosterLoadedForPinnedBot,
            combinedRosters: combinedRosters,
            loadedCombinedDashboardIDs: loadedCombined,
            availableCombinedDashboardIDs: availableCombined
        )
    }

    /// Whether the chat currently on screen already belongs to `bot` (its Bot
    /// Chat or one of its workstreams) on `farDashboardID` (nil for the active
    /// dashboard). Used so `.pinnedBot` does not re-open over an active workstream.
    func isShowingPinnedBot(_ bot: BotProfile, dashboardID farDashboardID: UUID?) -> Bool {
        guard activeRoomSurface == nil, !showsPendingNewChat else { return false }
        let normalizedFar = farDashboardID == activeDashboardID ? nil : farDashboardID
        guard farChatDashboardID == normalizedFar else { return false }
        if let activeBot = activeBotChatProfile, Self.profilesMatch(activeBot, bot.name) {
            return true
        }
        if let workstream = activeWorkstream, Self.profilesMatch(workstream.profile, bot.name) {
            return true
        }
        return false
    }

    /// Opens the pinned bot's canonical Bot Chat directly for `.pinnedBot`
    /// without pushing routes onto `.chats` or `.bots` or touching `showSidebar`.
    func openPinnedBotChat(_ bot: BotProfile, dashboardID farDashboardID: UUID?) async {
        if activeRoomSurface != nil {
            closeGroupRoom()
        }
        guard !isShowingPinnedBot(bot, dashboardID: farDashboardID) else { return }

        let normalizedFar = farDashboardID == activeDashboardID ? nil : farDashboardID
        if let farID = normalizedFar {
            if let task = openFarBotChatInPlace(of: bot, in: farID) {
                _ = await task.value
            } else {
                openCombinedBot(bot, in: farID, zooms: false)
            }
            return
        }

        let waited = !(client != nil && isConnected) && isRecoveringConnection
        let keepsCopy = waited && keptBotChatOpenID(of: bot) != nil
        _ = await connectionComesUp(within: keepsCopy ? min(Self.listOpenConnectionWait, Self.keptBotChatConnectionWait) : Self.listOpenConnectionWait)
        guard !Task.isCancelled else { return }
        if !(client != nil && isConnected) {
            _ = await showKeptBotChat(of: bot)
            return
        }
        _ = await openBotChatOrShowItsCopy(bot)
    }
}
