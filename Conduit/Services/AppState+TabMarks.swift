import Combine
import Foundation

/// What a tab's dot says (issue 5543): something new to see, or something
/// that waits on the user, which outranks it.
enum TabMark: Equatable {
    case unread
    case needsYou

    /// The mark `tab` wears in `bar`. `dotted` holds the tabs with
    /// something new of their own (Pulse, Inbox, Places). With Bots hidden,
    /// what waits in a bot's chats shows on Sessions, whose profile strip
    /// counts it.
    static func shown(on tab: V2Tab, marks: [V2Tab: TabMark], dotted: Set<V2Tab>, bar: [V2Tab]) -> TabMark? {
        if tab == .chats, marks[.bots] == .needsYou, !bar.contains(.bots) { return .needsYou }
        return marks[tab] ?? (dotted.contains(tab) ? .unread : nil)
    }

    var spoken: String {
        switch self {
        case .unread: return AppLocalization.string("New")
        case .needsYou: return AppLocalization.string("Needs you")
        }
    }
}

/// The dots of the Bots, Sessions and Tasks tabs. Its own observable, so a
/// change redraws the tab bar and not every screen reading AppState.
@MainActor
final class TabMarksStore: ObservableObject {
    @Published private(set) var marks: [V2Tab: TabMark] = [:]
    /// How many boards of `boardsDashboardID` have a task in Blocked.
    private var blockedBoards = 0
    private var boardsDashboardID: UUID?

    func show(_ next: [V2Tab: TabMark]) {
        if next != marks { marks = next }
    }

    /// Counts the lists noted, so an answer older than another is known for one.
    private(set) var boardReports = 0

    /// False when that's what it already held.
    func noteBlocked(_ count: Int, dashboardID: UUID?) -> Bool {
        boardReports += 1
        guard blockedBoards != count || boardsDashboardID != dashboardID else { return false }
        blockedBoards = count
        boardsDashboardID = dashboardID
        return true
    }

    func blocked(on dashboardID: UUID?) -> Int {
        boardsDashboardID == dashboardID ? blockedBoards : 0
    }
}

extension AppState {
    /// The marks as they stand. Bots and Sessions share out what the app
    /// icon's number counts (AppState+AppIconBadge), so a dot never stands
    /// for a chat its tab doesn't show; Tasks wears one while a task sits in
    /// Blocked, which waits on the user, on any board of the dashboard on
    /// screen. All of them follow the state itself: opening the tab clears
    /// nothing.
    func currentTabMarks(
        defaults: UserDefaults = .standard,
        pinnedBotStore: PinnedBotStore? = nil
    ) -> [V2Tab: TabMark] {
        let store = pinnedBotStore ?? .shared
        var marks: [V2Tab: TabMark] = [:]
        let waits = needsYou.everyItem
        let botWaits = waits.filter { waitsInBots($0) }.count
        if botWaits > 0 {
            marks[.bots] = .needsYou
        } else if !botsHomeUnreadChats().isEmpty {
            marks[.bots] = .unread
        }
        if waits.count > botWaits {
            marks[.chats] = .needsYou
        } else if !chatListUnreadRows(in: defaults).isEmpty {
            marks[.chats] = .unread
        }
        if tabMarks.blocked(on: activeDashboardID) > 0 { marks[.tasks] = .needsYou }
        if let pinnedMark = pinnedBotTabMark(waits: waits, store: store) {
            marks[.pinnedBot] = pinnedMark
        }
        return marks
    }

    /// The mark for `.pinnedBot`: `.needsYou` when the resolved pinned bot's
    /// Bot Chat or any of its workstreams has a wait in `needsYou`, else
    /// `.unread` when its Bot Chat has unread messages.
    func pinnedBotTabMark(waits: [NeedsYouItem], store: PinnedBotStore? = nil) -> TabMark? {
        guard case .bot(let bot, let farDashboardID) = resolvedPinnedBot(store: store) else {
            return nil
        }
        let readIDs = botChatReadIDs(bot, dashboardID: farDashboardID)
        if waits.contains(where: { waitsInPinnedBot($0, bot: bot, farDashboardID: farDashboardID, botChatIDs: readIDs) }) {
            return .needsYou
        }
        if isBotChatUnread(bot, dashboardID: farDashboardID) {
            return .unread
        }
        return nil
    }

    private func waitsInPinnedBot(
        _ item: NeedsYouItem,
        bot: BotProfile,
        farDashboardID: UUID?,
        botChatIDs: Set<String>
    ) -> Bool {
        guard item.roomID == nil else { return false }
        let itemFar = item.dashboardID.flatMap { $0 == activeDashboardID ? nil : $0 }
        guard itemFar == farDashboardID else { return false }
        guard Self.profilesMatch(bot.name, item.profile) else { return false }
        if item.work != nil || item.asked != nil { return true }
        return !botChatIDs.isDisjoint(with: item.sessionIDs)
    }

    /// Whether a wait is one Bots shows: a workstream's, a group chat's, a
    /// question a bot asked past its turn, or a Bot Chat's. The rest are
    /// Sessions'.
    private func waitsInBots(_ item: NeedsYouItem) -> Bool {
        if item.work != nil || item.roomID != nil || item.asked != nil { return true }
        let far = item.dashboardID.flatMap { $0 == activeDashboardID ? nil : $0 }
        let bots = far.map { farBotRoster(in: $0) } ?? shownBotRoster
        // By owner too: a copied profile's chats can share the original's ids.
        return bots.contains { Self.profilesMatch($0.name, item.profile) && !botChatReadIDs($0, dashboardID: far).isDisjoint(with: item.sessionIDs) }
    }

    func refreshTabMarks() {
        tabMarks.show(currentTabMarks())
    }

    /// A dashboard's boards as Hermes just listed them, with each lane's count.
    func noteKanbanBoards(_ boards: [KanbanBoardMetadata], dashboardID: UUID?) {
        // The Board can show another combined dashboard's in place.
        guard dashboardID == dashboardIDOnScreen else { return }
        let blocked = boards.filter { $0.blockedCount > 0 }.count
        if tabMarks.noteBlocked(blocked, dashboardID: dashboardID) { scheduleAppIconBadgeRefresh() }
    }

    /// Between reads of what the tabs' dots need and no other read brings.
    static let tabMarksEvery: TimeInterval = 60

    /// While Conduit is on screen: the bots and group chats, which are
    /// otherwise read again only while Bots Home shows, and the boards'
    /// counts, one small request. The shell runs it; `shows` says whether a
    /// tab is in the bar, and one that isn't is not read for.
    func runTabMarksPoll(shows: @MainActor (V2Tab) -> Bool) async {
        var boardsAgainAt = Date.distantPast
        // Back on screen, or another dashboard: read now, however lately it was.
        if !botsHomeShowing { botsHomeUnreadReadAt = nil }
        while !Task.isCancelled {
            if isConnected {
                // Side by side: neither waits for the other's slow answer.
                let showsBots = shows(.bots) || shows(.pinnedBot)
                async let bots: Void = readBotsForTabMark(shown: showsBots)
                async let pulse: Void = readPulseDueForBadge()
                // A Hermes without Kanban refuses each read: asked less often.
                if shows(.tasks), Date() >= boardsAgainAt, !(await readBlockedTasks()) {
                    boardsAgainAt = Date().addingTimeInterval(PollCadence.longestPoll - 1)
                }
                await bots
                await pulse
            }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(PollCadence.stretched(Self.tabMarksEvery, by: deviceConditions())))
        }
    }

    private func readBotsForTabMark(shown: Bool) async {
        guard shown else { return }
        // Bots Home asks for group support as it opens; until then no room is listed.
        if groupChatPhase == .idle { await refreshGroupChatSupport() }
        await refreshBotsHomeUnreadIfDue()
    }

    /// Reads the boards' counts; false when they couldn't be read, which
    /// leaves the last ones standing.
    private func readBlockedTasks() async -> Bool {
        guard let bridge = dashboardTicketBridge else { return true }
        let dashboardID = activeDashboardID
        let reports = tabMarks.boardReports
        guard let answer = try? await KanbanService(requester: bridge).fetchBoards() else { return false }
        // The Board listed them meanwhile: its answer is the newer one.
        guard dashboardTicketBridge === bridge, tabMarks.boardReports == reports else { return true }
        noteKanbanBoards(answer.boards, dashboardID: dashboardID)
        return true
    }
}
