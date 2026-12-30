//
//  V2ChatsView.swift
//  Conduit
//
//  Chats: the dense session list (Pinned, then Today, Yesterday, Last 7
//  days and Older, each collapsible; child sessions under their parent)
//  and, behind the folder toggle, Projects. The filters are a native
//  pull-down menu and combine (Unread and Chat lists unread
//  chats, Starred narrows either to starred ones); the active ones show as
//  a gold chip in the search field. Filter ▸ Projects leaves the projects
//  you untick out. Rows keep the old drawer's swipes and context menu, plus
//  Star.
//

import SwiftUI
import UIKit

/// One filter in the Chats menu. Starred and the status filters flatten the
/// list to matching rows; Voice, Scheduled and the other sources keep it
/// nested, like the old source filters.
enum V2SessionFilter: Equatable, Hashable {
    case all
    case starred
    case unread
    case needsApproval
    case running
    /// Done chats: not marked done, and marked done.
    case inProgress
    case done
    case voice
    case scheduled
    case source(SessionSource)
    /// One combined dashboard's chats (issue 3899): with All on, the list
    /// shows every combined dashboard's; picking some narrows it to theirs.
    case dashboard(UUID)

    static let menuCases: [V2SessionFilter] = [.all, .starred, .unread, .needsApproval, .running, .inProgress, .done,
                                               .voice, .scheduled]

    init(rawValue: String) {
        switch rawValue {
        case "starred": self = .starred
        case "unread": self = .unread
        case "needsApproval": self = .needsApproval
        case "running": self = .running
        case "inProgress": self = .inProgress
        case "done": self = .done
        case "voice": self = .voice
        case "scheduled": self = .scheduled
        default:
            if rawValue.hasPrefix("source."),
               let source = SessionSource(rawValue: String(rawValue.dropFirst("source.".count))) {
                self = .source(source)
            } else if rawValue.hasPrefix("dashboard."),
                      let id = UUID(uuidString: String(rawValue.dropFirst("dashboard.".count))) {
                self = .dashboard(id)
            } else {
                self = .all
            }
        }
    }

    var rawValue: String {
        switch self {
        case .all: return "all"
        case .starred: return "starred"
        case .unread: return "unread"
        case .needsApproval: return "needsApproval"
        case .running: return "running"
        case .inProgress: return "inProgress"
        case .done: return "done"
        case .voice: return "voice"
        case .scheduled: return "scheduled"
        case .source(let source): return "source.\(source.rawValue)"
        case .dashboard(let id): return "dashboard.\(id.uuidString)"
        }
    }

    var title: String {
        switch self {
        case .all: return AppLocalization.string("All")
        case .starred: return AppLocalization.string("Starred", table: .chat)
        case .unread: return AppLocalization.string("Unread")
        case .needsApproval: return AppLocalization.string("Needs approval", table: .chat)
        case .running: return AppLocalization.string("Running")
        case .inProgress: return AppLocalization.string("In progress")
        case .done: return AppLocalization.string("Done")
        case .voice: return AppLocalization.string("Voice")
        case .scheduled: return AppLocalization.string("Scheduled")
        case .source(let source): return source.label
        // The Chats list names it (V2ChatsView.filterTitle).
        case .dashboard: return AppLocalization.string("Dashboard")
        }
    }

    var symbol: String {
        switch self {
        case .all: return "tray.full"
        case .starred: return "star"
        case .unread: return "circle.fill"
        case .needsApproval: return "checkmark.shield"
        case .running: return "arrow.triangle.2.circlepath"
        case .inProgress: return "circle.dashed"
        case .done: return "checkmark.circle"
        case .voice: return "waveform"
        case .scheduled: return "clock"
        case .source(let source): return source.iconName
        case .dashboard: return "server.rack"
        }
    }

    /// Needs approval and Running come from the gateway's live registry.
    var isLive: Bool { self == .needsApproval || self == .running }

    /// Unread, Needs approval and Running: what state a row is in, rather
    /// than where it came from.
    var isStatus: Bool { self == .unread || isLive }

    /// Starred narrows whatever else is chosen (Starred and Unread lists
    /// starred chats that are unread), where statuses list any of theirs.
    var isScope: Bool { self == .starred }

    /// In progress and Done: whether a chat's work is finished (Done
    /// chats). Either one narrows whatever else is chosen, as Starred does,
    /// and the two together list both.
    var isProgress: Bool { self == .inProgress || self == .done }

    /// A combined dashboard: narrows whatever else is chosen to the chosen
    /// dashboards' chats, and is a browse, as a source is (issue 3899).
    var dashboardID: UUID? {
        if case .dashboard(let id) = self { return id }
        return nil
    }

    /// The source a source filter lists (Scheduled lists cron runs).
    var sessionSource: SessionSource? {
        switch self {
        case .voice: return .voice
        case .scheduled: return .cron
        case .source(let source): return source
        case .all, .starred, .unread, .needsApproval, .running, .inProgress, .done, .dashboard: return nil
        }
    }

    /// Menu order: the fixed filters first, then other sources by name.
    fileprivate var menuRank: (Int, String) {
        if let index = Self.menuCases.firstIndex(of: self) { return (index, "") }
        if case .source(let source) = self { return (Self.menuCases.count, source.rawValue) }
        if case .dashboard(let id) = self { return (Self.menuCases.count + 1, id.uuidString) }
        return (Self.menuCases.count + 2, rawValue)
    }

    var emptyTitle: String {
        switch self {
        case .starred: return AppLocalization.string("No starred chats", table: .chat)
        case .unread: return SessionStatusFilter.unread.emptyTitle
        case .needsApproval: return SessionStatusFilter.needsInput.emptyTitle
        case .running: return SessionStatusFilter.working.emptyTitle
        case .inProgress: return AppLocalization.string("No chats in progress", table: .chat)
        case .done: return AppLocalization.string("No done chats", table: .chat)
        default: return AppLocalization.string("No Sessions", table: .chat)
        }
    }

    var emptyDescription: String {
        switch self {
        case .starred: return AppLocalization.string("Swipe a chat or touch and hold it to star it.", table: .chat)
        case .unread: return SessionStatusFilter.unread.emptyDescription
        case .needsApproval: return SessionStatusFilter.needsInput.emptyDescription
        case .running: return SessionStatusFilter.working.emptyDescription
        case .inProgress: return AppLocalization.string("Every chat here is marked done.", table: .chat)
        case .done: return AppLocalization.string("Swipe a chat or touch and hold it to mark it done.", table: .chat)
        default: return AppLocalization.string("Sessions will appear here once created.", table: .chat)
        }
    }
}

/// The Chats filters, any number at once. A row is listed when it has one of
/// the chosen statuses, comes from one of the chosen sources and, with
/// Starred on, is starred; a group with nothing chosen doesn't narrow. Saved
/// comma-separated under the single filter's old key, so a filter saved by
/// an earlier build reads as itself and "all" as none.
struct V2FilterSelection: Equatable {
    private(set) var filters: Set<V2SessionFilter>

    static let empty = V2FilterSelection(filters: [])

    init(filters: Set<V2SessionFilter>) {
        self.filters = filters.subtracting([.all])
    }

    init(rawValue: String) {
        self.init(filters: Set(rawValue.split(separator: ",").map {
            V2SessionFilter(rawValue: $0.trimmingCharacters(in: .whitespaces))
        }))
    }

    var rawValue: String {
        isEmpty ? V2SessionFilter.all.rawValue : ordered.map(\.rawValue).joined(separator: ",")
    }

    var isEmpty: Bool { filters.isEmpty }

    /// In menu order.
    var ordered: [V2SessionFilter] {
        filters.sorted { $0.menuRank < $1.menuRank }
    }

    var statuses: [V2SessionFilter] { ordered.filter(\.isStatus) }
    var sources: [V2SessionFilter] { ordered.filter { !$0.isStatus && !$0.isScope && !$0.isProgress && $0.dashboardID == nil } }
    /// The chosen combined dashboards (issue 3899).
    var dashboards: [UUID] { ordered.compactMap(\.dashboardID) }
    var scopes: [V2SessionFilter] { ordered.filter(\.isScope) }
    var progress: [V2SessionFilter] { ordered.filter(\.isProgress) }

    /// A status, Starred, In progress or Done is a lookup, not a browse:
    /// the list flattens to the matching rows, project chats included and
    /// no section closed.
    var flattens: Bool { !statuses.isEmpty || !scopes.isEmpty || !progress.isEmpty }

    /// All counts as chosen when nothing else is.
    func contains(_ filter: V2SessionFilter) -> Bool {
        filter == .all ? isEmpty : filters.contains(filter)
    }

    /// Turns one filter on or off; turning All on clears the rest.
    func setting(_ filter: V2SessionFilter, on: Bool) -> V2FilterSelection {
        guard filter != .all else { return on ? .empty : self }
        var changed = filters
        if on { changed.insert(filter) } else { changed.remove(filter) }
        return V2FilterSelection(filters: changed)
    }

    /// While the gateway can't report live status, Needs approval and
    /// Running sit out rather than empty the list.
    var withoutLive: V2FilterSelection {
        V2FilterSelection(filters: filters.filter { !$0.isLive })
    }

    /// Without a plugin that keeps Done marks, In progress and Done sit out.
    var withoutProgress: V2FilterSelection {
        V2FilterSelection(filters: filters.filter { !$0.isProgress })
    }

    /// Only the chosen dashboards in `offered` count: out of All, or with a
    /// dashboard that left the group, the others sit out.
    func keepingDashboards(in offered: Set<UUID>) -> V2FilterSelection {
        V2FilterSelection(filters: filters.filter { $0.dashboardID.map { offered.contains($0) } ?? true })
    }

    /// The other filters, with no dashboard chosen.
    var withoutDashboards: V2FilterSelection { keepingDashboards(in: []) }

    /// What the menu counts beside `filter`: the other group's choices with
    /// `filter` alone in its own group, so with Unread on, Chat counts the
    /// unread chats. Starred narrows every count while it's on, and its own
    /// count is the starred rows among what's chosen.
    func facet(_ filter: V2SessionFilter) -> V2FilterSelection {
        guard filter != .all else { return .empty }
        let chosenDashboards = dashboards.map { V2SessionFilter.dashboard($0) }
        if filter.isScope { return V2FilterSelection(filters: filters.union([filter])) }
        if filter.isProgress { return V2FilterSelection(filters: Set(statuses + sources + scopes + chosenDashboards + [filter])) }
        // A dashboard counts its chats among the other groups' choices.
        if filter.dashboardID != nil { return V2FilterSelection(filters: Set(statuses + sources + scopes + progress + [filter])) }
        let otherGroup = filter.isStatus ? sources : statuses
        return V2FilterSelection(filters: Set(otherGroup + scopes + progress + chosenDashboards + [filter]))
    }

    /// The filter whose empty-list wording fits the selection.
    var emptyStateFilter: V2SessionFilter {
        scopes.first ?? progress.first ?? statuses.first ?? sources.first ?? .all
    }

    /// The rows the selection lists. `everything` is what a status or
    /// Starred looks through when no source is chosen; `hasStatus` answers
    /// for Starred too. Chosen sources keep the listing's
    /// order, with cron runs (Scheduled) woven in by recency.
    func rows(
        everything: @autoclosure () -> [SessionSummary],
        sessions: [SessionSummary],
        cronSessions: [SessionSummary],
        category: (SessionSummary) -> SessionSource,
        hasVoiceCalls: (SessionSummary) -> Bool = { _ in false },
        hasStatus: (V2SessionFilter, SessionSummary) -> Bool
    ) -> [SessionSummary] {
        let kinds = Set(sources.compactMap(\.sessionSource))
        let scopes = self.scopes
        let progress = self.progress
        let listed: [SessionSummary]
        if kinds.isEmpty, !scopes.isEmpty || !progress.isEmpty {
            // A run starred under Scheduled is listed under Starred alone
            // too, not only once it is pinned.
            let rows = everything()
            let ids = Set(rows.map(\.id))
            listed = Self.mergedByRecency(rows, cronSessions.filter { !$0.isArchived && !ids.contains($0.id) })
        } else if kinds.isEmpty {
            listed = everything()
        } else {
            // Cron runs come only from their own list, as under Scheduled.
            let chats = sessions.filter { session in
                guard !session.isArchived else { return false }
                let source = category(session)
                // A chat a call was kept with, or started from, is under
                // Voice too, so every call is listed there.
                return source != .cron && (kinds.contains(source) || (kinds.contains(.voice) && hasVoiceCalls(session)))
            }
            listed = kinds.contains(.cron)
                ? Self.mergedByRecency(chats, cronSessions.filter { !$0.isArchived })
                : chats
        }
        let wanted = statuses
        guard !wanted.isEmpty || !scopes.isEmpty || !progress.isEmpty else { return listed }
        return listed.filter { session in
            (wanted.isEmpty || wanted.contains { hasStatus($0, session) })
                && scopes.allSatisfy { hasStatus($0, session) }
                && (progress.isEmpty || progress.contains { hasStatus($0, session) })
        }
    }

    /// Two lists, each newest first, merged so each keeps its own order. A
    /// row without a time goes after the other list's timed rows.
    static func mergedByRecency(_ first: [SessionSummary], _ second: [SessionSummary]) -> [SessionSummary] {
        var merged: [SessionSummary] = []
        merged.reserveCapacity(first.count + second.count)
        var i = first.startIndex
        var j = second.startIndex
        while i < first.endIndex, j < second.endIndex {
            if (second[j].lastActivityAt ?? -.infinity) > (first[i].lastActivityAt ?? -.infinity) {
                merged.append(second[j])
                j += 1
            } else {
                merged.append(first[i])
                i += 1
            }
        }
        merged.append(contentsOf: first[i...])
        merged.append(contentsOf: second[j...])
        return merged
    }
}

/// Mounts the Chats list behind `.equatable()`, equal by AppState
/// identity: redrawn by its own changes only, while the shell redraws on
/// every publish. Its own small type with a synthesized `==`, so a new
/// member of the list doesn't recompile the app
/// (Conduit/Services/EquatableWrappers.swift).
struct V2ChatsViewGate: View, Equatable {
    @IdentityEquatable var appState: AppState

    var body: some View {
        V2ChatsView(appState: appState)
    }
}

/// The Chats list, mounted through V2ChatsViewGate.
struct V2ChatsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Followed through `updates`, which holds AppState's changes back
    /// while a chat or a page covers the list or another tab is up.
    private let appState: AppState
    @StateObject private var updates: V2ShownUpdates
    @Environment(\.v2Shell) private var shell
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// The one-time Conduit for desktop card under the last chat (OtherAppOffer).
    @State private var offersDesktop = false
    /// A computer paired from Settings, beside Chats on iPad too, takes the card away at once.
    /// Read through `updates`, not `@AppStorage`, which would redraw the
    /// list on every write to the defaults while it is covered.
    private var pairedComputer: Bool { updates.defaults.bool(forKey: OtherAppOffer.pairedComputerKey) }
    @State private var searchText = ""
    /// Whose only project Projects last opened by itself
    /// (`V2OnlyProjectOpening`).
    @State private var onlyProjectOpening = V2OnlyProjectOpening()
    /// New chat in as a searching sheet, with more bots than its menu holds.
    @State private var showsNewChatInPicker = false
    /// The nest tree the list last showed, reused while its inputs stand
    /// still (see `nestedSections`).
    @State private var nestingCache = V2SessionsNestingCache()
    @FocusState private var searchFocused: Bool
    /// The bar is stacked (profiles on their own row): search is a button
    /// in the controls and opens over the filter row, so the list doesn't
    /// carry a third row of chrome. The bar only reports its layout once it
    /// appears, so this starts from the last layout seen (`barStackedKey`),
    /// and is nil before any: the list leaves its search row out until the
    /// bar says it's one row, rather than show it for a frame and take it
    /// away. Read into state like `collapsedSections`; nothing observes the
    /// key, so it stays out of `updates`.
    @State private var barStacked = UserDefaults.standard.object(forKey: V2ChatsView.barStackedKey) as? Bool
    private static let barStackedKey = "conduit.v2.barStacked"
    /// The magnifier was tapped: the stacked bar shows the field.
    @State private var barSearchOpen = false
    /// The tap that opened the field also focuses it, once; coming back
    /// from a chat leaves the keyboard down.
    @State private var barSearchFocusPending = false
    /// Hermes' full-text search behind the field, for chats whose messages
    /// match ("In messages").
    @StateObject private var contentSearch = SessionContentSearchModel()
    /// The face whose search shows its workstreams past the first few,
    /// until the query changes or a filter is put on or taken off.
    @State private var everyWorkMatchOf: String?
    /// The Live Pages the search finds by title, read once a search starts.
    @StateObject private var pageSearch = PagesListModel()
    /// A found page, open full screen over the list.
    @State private var openPage: PageRow?
    @State private var showArchivedSessions = false
    /// Every pinned reply of the profile (#918).
    @State private var showPinnedReplies = false
    /// Every profile's chats waiting on the user (issue 1705).
    @State private var showNeedsYou = false
    /// Reorder pinned chats, from a pinned row's menu or the Pinned header
    /// (issue 1354).
    @State private var pinnedOrderTarget: PinnedChatsOrderTarget?
    @State private var showProjectCreator = false
    @State private var sessionPendingDeletion: SessionSummary?
    @State private var sessionPendingRename: SessionSummary?
    @State private var projectPendingRename: ProjectSummary?
    @State private var projectPendingDeletion: ProjectSummary?
    /// Repair Connection opened from the top of the list.
    @State private var repairContext: ConnectionRepairContext?
    /// The last activation the reveal served (NestRevealLatch).
    @State private var revealLatch = NestRevealLatch()
    // Saved settings, read and written through `updates` so the list
    // under a chat stays still when anything else writes to the defaults.
    static let presentationKey = "conduit.sessionPresentation"
    static let filterKey = "conduit.v2.sessionFilter"
    /// Expanded parents, remembered per parent across launches.
    static let expandedNestsKey = "conduit.v2.expandedNests"

    private var sessionPresentationRaw: String {
        get { updates.defaults.string(forKey: Self.presentationKey) ?? "sessions" }
        nonmutating set { updates.set(newValue, forKey: Self.presentationKey) }
    }

    private var filterRaw: String {
        get { updates.defaults.string(forKey: Self.filterKey) ?? "all" }
        nonmutating set { updates.set(newValue, forKey: Self.filterKey) }
    }

    private var expandedNestsRaw: String {
        get { updates.defaults.string(forKey: Self.expandedNestsKey) ?? "" }
        nonmutating set { updates.set(newValue, forKey: Self.expandedNestsKey) }
    }

    private var projectChats: ProjectChatsInChats {
        ProjectChatsInChats.stored(in: updates.defaults)
    }

    /// Filter ▸ Projects: projects belong to one profile, so All lists
    /// every project's chats.
    private var filtersProjects: Bool {
        appState.chatListFiltersProjects
    }

    /// The projects Filter ▸ Projects leaves out, for the profile in use.
    /// Only the ones listed now count: a deleted project's leftover id
    /// hides nothing, and until the projects load every chat would look
    /// like one in no project, so nothing is hidden yet.
    private var hiddenProjects: Set<String> {
        appState.chatListHiddenProjects(in: updates.defaults)
    }

    private func setHiddenProjects(_ ids: Set<String>) {
        updates.set(
            HiddenChatProjects.setting(
                ids,
                dashboard: AppState.dashboardPreferenceBucket(appState.activeDashboardID),
                profile: appState.activeProfile,
                in: updates.defaults.object(forKey: HiddenChatProjects.key)
            ),
            forKey: HiddenChatProjects.key
        )
    }

    /// The projects Filter ▸ Projects lists: Home's chats are the ones in
    /// no project, so it stands for those.
    private var filterProjects: [ProjectSummary] {
        appState.chatListFilterProjects
    }

    /// How many of the listed choices are hidden.
    private var hiddenProjectCount: Int {
        hiddenProjects.count
    }

    /// Every dashboard's and profile's hidden sources (Filter ▸ Sources ▸
    /// Show in Chats, issue 3483), read once per use.
    private var hiddenSourceChoice: HiddenChatSources.Choice {
        HiddenChatSources.Choice(updates.defaults.object(forKey: HiddenChatSources.key))
    }

    /// The profile whose hidden sources the menu and the chip show: the
    /// one in use, or All's only profile. All with several names none, and
    /// each row follows its own profile's choice there.
    private var sourceChoiceProfile: String? {
        guard appState.isAllProfilesChatsOn else { return appState.activeProfile }
        let included = appState.allProfilesIncluded
        return included.count == 1 ? included[0] : nil
    }

    /// The sources that profile leaves out.
    private var hiddenSources: Set<SessionSource> {
        guard let profile = sourceChoiceProfile else { return [] }
        return hiddenSourceChoice.hidden(
            dashboard: AppState.dashboardPreferenceBucket(appState.activeDashboardID),
            profile: profile
        )
    }

    private func setHiddenSources(_ sources: Set<SessionSource>) {
        guard let profile = sourceChoiceProfile else { return }
        updates.set(
            HiddenChatSources.setting(
                sources,
                dashboard: AppState.dashboardPreferenceBucket(appState.activeDashboardID),
                profile: profile,
                in: updates.defaults.object(forKey: HiddenChatSources.key)
            ),
            forKey: HiddenChatSources.key
        )
    }

    /// Hidden sources as the bar reports them: none on the Projects page.
    private var shownHiddenSourceCount: Int {
        showingProjects ? 0 : hiddenSources.count
    }

    /// The list is empty because of hidden projects: with them shown, the
    /// selection would list something. Asked only of an empty list.
    private var hidesEverything: Bool {
        guard !isSearching, hiddenProjectCount > 0 || !hiddenSourceChoice.isEmpty else { return false }
        return !uncachedFilterRows(selection, searching: false, hiding: false).isEmpty
    }

    /// Something narrows the list: a filter, a hidden project or a hidden
    /// source. The Projects page lists every project, so hidden ones don't
    /// count there.
    private var narrowsList: Bool {
        !selection.isEmpty || shownHiddenProjectCount > 0 || shownHiddenSourceCount > 0
    }

    /// Hidden projects as the bar reports them: none on the Projects page.
    private var shownHiddenProjectCount: Int {
        showingProjects ? 0 : hiddenProjectCount
    }

    private var mainButtonNewChat: Bool {
        updates.defaults.object(forKey: V2MainButtonPreference.key) as? Bool ?? V2MainButtonPreference.defaultValue
    }
    /// Parsed once per change of the store, not once per parent row.
    @State private var expansionCache = V2NestExpansionCache()
    /// The catalog walks one render shares (#1065).
    @State private var renderMemo = V2ChatsRenderMemo()
    /// A conversation opened from elsewhere whose closed section still has
    /// to open once its row is listed.
    @State private var pendingSectionReveal: String?
    /// The closed list sections (#696), remembered across launches. Read
    /// into state so a tap can animate the change, which an `@AppStorage`
    /// write ignores.
    @State private var collapsedSections = ChatListSection.collapsed(
        from: UserDefaults.standard.string(forKey: V2ChatsView.collapsedSectionsKey) ?? ChatListSection.defaultCollapsedRaw
    )
    /// The list scrolling (iOS 18), when a section's toggle lands at once
    /// (issue 1583).
    @State private var listMoving = false
    /// The last section toggle, so one right after it lands at once.
    @State private var toggleClock = ChatListSectionToggleClock()
    /// Bumped to build the list again when it rests past its end, showing
    /// nothing (issue 1583).
    @State private var listGeneration = 0
    /// All grouped by profile: the closed profile sections, by name.
    @State private var collapsedProfiles = Set(
        (UserDefaults.standard.string(forKey: V2ChatsView.collapsedProfilesKey) ?? "")
            .split(separator: "\n").map(String.init)
    )
    /// All grouped by profile: the sections showing every chat after
    /// "Show more", by name, until the app closes.
    @State private var profilesShowingAll = Set<String>()
    /// Chat categories (issue 3658): the folded headings, by key, on this
    /// device only.
    @State private var collapsedCategories = Set(
        (UserDefaults.standard.string(forKey: ChatCategories.foldedKey) ?? "")
            .split(separator: "\n").map(String.init)
    )

    init(appState: AppState) {
        self.appState = appState
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: Self.defaultsKeys))
    }

    /// The saved settings the list and its top bar read through `updates`.
    static let defaultsKeys = [
        presentationKey, filterKey, expandedNestsKey, V2MainButtonPreference.key,
        ProjectChatsInChats.key, GroupChatsInChats.key, HiddenChatProjects.key, HiddenChatSources.key,
        V2SessionsBarPreferences.Profiles.key, V2SessionsBarPreferences.showsProjectsKey,
        OtherAppOffer.pairedComputerKey,
    ]

    /// Nothing pushed over the list, on the selected tab.
    private var isShown: Bool { visibility.isShown }

    /// What shows the list: its tab, and nothing pushed over it.
    private var visibility: V2ListVisibility {
        V2ListVisibility(shell: shell)
    }

    /// No chat covers the list: none is open, or a wide window shows the
    /// list beside it.
    private var listInView: Bool { appState.showSidebar || shell.isSplit }

    /// The list, or a project's page pushed over it, shows on the selected
    /// tab: their rows' Running and Needs approval follow the live
    /// registry. Split, a project's page stays beside the open chat.
    private var showsLiveRows: Bool { shell.isTabActive && shell.showsChatRows && listInView }

    private var sessionsBar: V2SessionsBarControls {
        V2SessionsBarControls.resolve(defaults: updates.defaults)
    }

    /// Hidden Projects keeps the list on Sessions.
    private var showingProjects: Bool { sessionsBar.presentation == .projects }

    /// All's rows carry their profile's picture, unless the list groups by
    /// profile and the section says it.
    private var badgesRows: Bool {
        appState.isAllProfilesChatsOn && !appState.allProfilesGroupsByProfile
    }

    /// What leads a row's list id: nothing outside All, else its profile.
    private func rowScope(_ session: SessionSummary) -> String {
        // Another dashboard's row is scoped by its dashboard and its own
        // profile, so two of its profiles' chats never share an id.
        guard appState.isAllProfilesChatsOn else { return "" }
        if let dashboard = session.combinedDashboardID {
            return dashboard.uuidString + "\u{1F}" + (session.profile ?? "") + "\u{1F}"
        }
        return appState.rowProfile(session) + "\u{1F}"
    }

    private var rowIdentities: V2ChatRowIdentities {
        renderMemo.identities {
            let catalog = listed
            return V2ChatRowIdentities(catalog.sessions + catalog.cron, scope: rowScope)
        }
    }

    private func disclosureID(_ session: SessionSummary) -> String {
        rowIdentities.disclosureID(session, scope: rowScope(session))
    }

    private func rowID(_ session: SessionSummary) -> String {
        rowIdentities.id(session, scope: rowScope(session))
    }

    private func profileBadge(for session: SessionSummary) -> V2ProfileBadge? {
        guard badgesRows else { return nil }
        // Another combined dashboard's row carries its own profile's
        // picture, as saved for that dashboard, with the dashboard's mark
        // on it (Eric, 2026-11-16: they all showed the dashboard's badge).
        if let dashboardID = session.combinedDashboardID {
            let profile = session.profile ?? "default"
            return V2ProfileBadge(
                profile: profile,
                name: appState.sessionsBotName(profile, on: dashboardID),
                url: appState.farAvatarURL(for: profile, on: dashboardID),
                dashboardID: dashboardID
            )
        }
        let profile = appState.rowProfile(session)
        return V2ProfileBadge(
            profile: profile,
            name: appState.profileDisplayName(profile),
            url: appState.profileAvatarURL(for: profile)
        )
    }

    /// The listed chats and cron runs: the profile in use's, or in All
    /// every included profile's. Worked out once per render.
    private var listed: (sessions: [SessionSummary], cron: [SessionSummary]) {
        // The app icon's number reads the same rows (issue 4295). Grouped by
        // profile, another dashboard's chats get a section of their own.
        renderMemo.listed { appState.chatListRows }
    }

    private var savedSelection: V2FilterSelection {
        V2FilterSelection(rawValue: filterRaw)
    }

    /// A live filter saved while the gateway can't report live status sits
    /// out, so the list doesn't empty out behind a filter nobody can see;
    /// so do In progress and Done when no dashboard the list shows keeps
    /// Done marks.
    private var selection: V2FilterSelection {
        let offered = appState.isShowingChatListDashboards ? Set(appState.chatListDashboardChoices) : []
        let saved = (appState.chatDoneFilterAvailable ? savedSelection : savedSelection.withoutProgress)
            .keepingDashboards(in: offered)
        return appState.liveSessionStatusAvailable ? saved : saved.withoutLive
    }

    private func select(_ newSelection: V2FilterSelection) {
        Haptics.selection()
        // Snaps: re-filtering the whole list isn't worth animating, and an
        // `@AppStorage` write ignored the `withAnimation` it used to sit in.
        filterRaw = newSelection.rawValue
    }

    /// Under Reduce Motion the lists only crossfade.
    private func presentationTransition(from edge: Edge) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    var body: some View {
        // A new render reads the catalog afresh; within it, the list, the
        // filter menu and its counts share each walk.
        let _ = renderMemo.reset()
        // Read once: it walks the catalog, and the bar measures both its
        // layouts.
        let waitingApprovalCount = self.waitingApprovalCount
        ZStack {
            V2Backdrop(isTabRoot: true)
            // Projects sits behind the folder button on the right, so it
            // slides in from the trailing side and Sessions comes back from
            // the leading one. Keyed on the stored value: the tap's
            // `withAnimation` never animated this `@AppStorage` change.
            ZStack {
                if showingProjects {
                    projectsList
                        .transition(presentationTransition(from: .trailing))
                } else {
                    sessionsList
                        .transition(presentationTransition(from: .leading))
                }
            }
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: showingProjects)
            // Rows that may be out of date say they're being read again
            // (issue 2706), over Sessions and Projects alike; inside the
            // profile switch's fade, so it fades and hides with the rows.
            .overlay { ChatListUpdatingPill(isUpdating: appState.showsChatListUpdating(overProjects: showingProjects, hidesPulseHomeChat: true)) }
            .v2ProfileSwitchContent()
        }
        .v2EdgeBar(.top) {
            V2TopBar(lowerLeading: { stackedLeading(waitingApprovalCount: waitingApprovalCount) }) { stacked in
                if !(stacked && showsBarSearch) {
                    trailingControls(stacked: stacked, waitingApprovalCount: waitingApprovalCount)
                        .onAppear { if !stacked { barUnstacked() } }
                }
            }
                // Projects lists the dashboard on screen's projects only:
                // there a far face switches to its dashboard.
                .withAllProfilesChip(farChatsInPlace: !showingProjects)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
        .environmentObject(updates)
        // The feed's every-minute read, drawn by the tab (#2020): Pulse opens
        // from Places now, and its dot still follows new cards.
        .background(PulseFeedReader())
        // Shown and empty, not hidden: a chat pushed over the list finds
        // its bar already in place (`V2ListNavigationBar`). Hidden on a Mac
        // (`V2ListNavigationBarPolicy`, issue 2671).
        .v2ListNavigationBar()
        .navigationTitle(V2Tab.chats.title)
        .background { searchCommand }
        .onChange(of: shell.hasChatBeside, initial: true) { _, beside in
            updates.coalesces = beside
        }
        // Chats left for another tab: a switch Projects asked for stops.
        // Back on Chats with Projects still shown over a far narrowing, it
        // starts again, so Projects lists that face's dashboard.
        .onChange(of: shell.isTabActive) { _, active in
            if active {
                switchToFarProfileForProjects()
            } else {
                Self.projectsLeftGeneration += 1
            }
        }
        // Projects shown while Chats is narrowed to another dashboard's
        // profile: switch there, so the projects listed are the selected
        // face's, not the dashboard on screen's under it. Back to Sessions,
        // or to another tab, before it commits, nothing switches; shown
        // while Chats is on another tab, it waits for Chats to show.
        // Hiding Projects also resets the only-project latch.
        .onChange(of: showingProjects, initial: true) { _, projects in
            if projects {
                switchToFarProfileForProjects()
            } else {
                onlyProjectOpening.projectsHidden()
            }
        }
        .onChange(of: onlyProjectScope) { _, scope in
            onlyProjectOpening.scopeChanged(to: scope)
        }
        // The only project opens by itself, once for each time Projects
        // shows it on a dashboard and profile (`onlyProject`,
        // `V2OnlyProjectOpening`). Not while a profile switch is under
        // way: All turns off before the profile changes, and the outgoing
        // profile's project would open over the incoming one's list.
        // The layout is in the key too: an iPhone split in landscape that
        // turns back to one column opens it then. Nothing opens under a
        // sheet (Show in All, Archived…): the page would wait under it, and
        // a sheet's dismissal isn't observed here, so that visit opens
        // nothing more (FEATURE_MAP Open gaps).
        .onChange(of: onlyProject.map { "\(onlyProjectScope)|\($0.listID)|\(visibility.isShown)|\(onlyProjectSwitching)|\(onlyProjectOnPhoneUnsplit)" }, initial: true) { _, key in
            guard key != nil, let project = onlyProject,
                  onlyProjectOpening.opens(
                      scope: onlyProjectScope,
                      isShown: visibility.isShown,
                      onPhoneUnsplit: onlyProjectOnPhoneUnsplit,
                      switching: onlyProjectSwitching,
                      underASheet: SheetAboveAllHost.topPresenter()?.presentingViewController != nil
                  ) else { return }
            shell.openOnlyProject(project)
        }
        // Projects hidden, from the Settings tap or from a preference another
        // device or window wrote: clear the stored page once it's seen, so
        // showing Projects again doesn't resurrect a page the user was moved
        // off. The resolve step already keeps the list on Sessions until then.
        .onChange(of: sessionsBar.showsProjects, initial: true) { _, shows in
            if V2SessionsBarControls.hidesStoredProjectsPage(sessionPresentationRaw, showsProjects: shows) {
                sessionPresentationRaw = "sessions"
            }
        }
        .onChange(of: visibility, initial: true) { was, now in
            let shown = now.isShown
            updates.follow(now, from: was)
            // Anything over the list (a chat, a page, another tab) puts the
            // keyboard away and keeps the search: SwiftUI otherwise hands
            // focus back to the field on the way back, over the results.
            // A pending ⌘F request goes with it, or the bar's field would
            // take focus on the way back without the key being pressed
            // there.
            if !shown {
                searchFocused = false
                barSearchFocusPending = false
            }
        }
        // Here rather than on the chats list, so an activation that arrives
        // while Projects is shown still opens its section on the way back.
        .onChange(of: appState.activeSessionId) { _, active in
            pendingSectionReveal = active
            revealActiveSection()
        }
        .sheet(isPresented: $showArchivedSessions) {
            ArchivedSessionsSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showPinnedReplies) {
            PinnedRepliesSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showNeedsYou) {
            NeedsYouSheet(store: appState.needsYou)
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(item: $pinnedOrderTarget) { target in
            PinnedChatsOrderSheet(target: target)
                .environmentObject(appState)
        }
        .sheet(item: $repairContext) { context in
            ConnectionRepairSetupSheet(context: context)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showProjectCreator) {
            ProjectCreateSheet()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        // V2 opens on this list, often before the gateway connects: a load
        // then has no client, so Projects loads once it connects, and again
        // each time Projects is shown. The session catalog's own load keeps
        // the project list fresh behind Sessions.
        .task(id: "\(appState.activeProfile)|\(appState.isConnected)|\(showingProjects)|\(shell.isTabActive)|\(projectsProfilesKey)") {
            guard appState.isConnected, showingProjects, shell.isTabActive else { return }
            await refreshShownProjects()
        }
        // The list's first read once the connection is up (a sign-in lands
        // here before its catalog sync has published anything): when that
        // sync settles without a catalog, the list reads it itself. Only
        // while the list shows, like the rest of its updates.
        .task(id: "\(appState.activeProfile)|\(appState.isConnected)|\(appState.turnState == .synchronizing)|\(isShown)") {
            guard isShown else { return }
            await appState.loadSessionCatalogIfNeeded()
        }
        // Running and Needs approval follow the gateway's live registry
        // while the list or a project's page is on screen; a hidden tab or
        // a conversation pushed over them stops polling. The poll slows
        // down while nothing on the list changes (PollCadence). Split, the
        // list column stays on screen beside the open chat (#1353).
        .task(id: "\(appState.activeProfile)|\(showsLiveRows)") {
            guard showsLiveRows else { return }
            await appState.runChatListPolling()
        }
        // All reads every profile's chats on its own, slower poll.
        .task(id: "\(appState.activeProfile)|\(appState.isAllProfilesChatsOn)|\(appState.isConnected)|\(isShown)|\(listInView)") {
            guard appState.isAllProfilesChatsOn, appState.isConnected, isShown, listInView else { return }
            await appState.runAllProfilesCatalogPolling()
        }
        // Searching is looking at the list: it catches up at once.
        .onChange(of: searchText) { _, _ in
            everyWorkMatchOf = nil
            if isShown { appState.noteChatListInteraction() }
        }
        // A filter hides the workstreams found: once it's off, the search
        // starts from the first few again (issue 5306).
        .onChange(of: selection.isEmpty) { _, _ in everyWorkMatchOf = nil }
        // Back in the app over the list: it reads the catalog again if its
        // last read is old (a chat started elsewhere meanwhile).
        .onChange(of: scenePhase) { _, phase in
            // Off screen, a scroll may never report coming to rest.
            if phase != .active { updates.endScrolling() }
            if phase == .active, isShown, listInView {
                appState.chatListBecameActive()
                // All's poll skips its reads while the app is away: back on
                // the list, the other profiles' rows are read now, not on
                // the next 20 s tick.
                appState.refreshAllProfilesCatalog()
            }
        }
        .sheet(item: $projectPendingRename) { project in
            RenameSheet(
                title: AppLocalization.string("Rename project", table: .chat),
                placeholder: AppLocalization.string("Project name", table: .chat),
                initialText: project.title,
                normalize: { SessionRenameOperation.normalizedTitle($0, currentTitle: project.title) }
            ) { name in
                Task { Haptics.mutationCompleted(await appState.renameProject(project, to: name)) }
            }
        }
        .alert("Delete project?", isPresented: Binding(
            get: { projectPendingDeletion != nil },
            set: { if !$0 { projectPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let project = projectPendingDeletion else { return }
                projectPendingDeletion = nil
                Task { Haptics.mutationCompleted(await appState.deleteProject(project)) }
            }
            Button("Cancel", role: .cancel) { projectPendingDeletion = nil }
        } message: {
            Text(AppLocalization.string("This removes \(projectPendingDeletion?.title ?? "") from Hermes. Its folders, files and conversations are kept.", table: .chat))
        }
        .alert("Delete conversation?", isPresented: Binding(
            get: { sessionPendingDeletion != nil },
            set: { if !$0 { sessionPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = sessionPendingDeletion else { return }
                sessionPendingDeletion = nil
                Task { await appState.deleteSession(session) }
            }
            Button("Cancel", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
        .sheet(item: $sessionPendingRename) { session in
            RenameSheet.conversation(session) { title in
                Task { await appState.renameSession(session, to: title) }
            }
        }
    }

    // MARK: - Top bar controls

    /// One glass capsule: Sessions/Projects toggle, Filter (amber dot while
    /// approvals wait), New chat; Pulse, Artifacts, Inbox and Live Pages
    /// open from Places. Under a row of profiles (`stacked`) Search joins
    /// it and Filter leaves it for the labeled pill on the left.
    private func trailingControls(stacked: Bool, waitingApprovalCount: Int) -> some View {
        V2ControlCapsule {
            if stacked {
                Button {
                    Haptics.selection()
                    barSearchFocusPending = true
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { barSearchOpen = true }
                } label: {
                    V2CapsuleIcon(systemImage: "magnifyingglass")
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(AppLocalization.string("Search"))
                .macTooltip(AppLocalization.string("Search"))
            }

            if sessionsBar.showsProjects {
                Button {
                    Haptics.selection()
                    sessionPresentationRaw = showingProjects ? "sessions" : "projects"
                } label: {
                    V2CapsuleIcon(systemImage: "folder", tint: showingProjects ? Color.conduitAccent : nil)
                        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: showingProjects)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(showingProjects ? AppLocalization.string("Show sessions") : AppLocalization.string("Browse projects", table: .chat))
                .macTooltip(showingProjects ? AppLocalization.string("Show sessions") : AppLocalization.string("Browse projects", table: .chat))
            }

            if !stacked {
                filterMenu(waitingApprovalCount: waitingApprovalCount) { filterIcon(waitingApprovalCount: waitingApprovalCount) }
            }

            // The gold button beside the tabs makes new chats instead
            // (Settings > Appearance): voice takes New chat's place here,
            // unless a chat beside the list shows its own.
            if mainButtonNewChat {
                if !shell.hasChatVoiceBeside {
                    V2VoiceButton(context: .home, style: .capsule)
                }
            } else if let focus = appState.chatsFarProfileInEffect {
                // Narrowed to another dashboard's profile: its new chat,
                // made and opened there in place.
                Button {
                    Haptics.medium()
                    appState.startNewChatInFarProfile(focus)
                } label: {
                    V2CapsuleIcon(systemImage: "square.and.pencil")
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(!appState.canTapNewChat)
                .accessibilityLabel(AppLocalization.string("New Chat"))
                .macTooltip(AppLocalization.string("New Chat"))
            } else if appState.isAllProfilesChatsOn && appState.allProfilesIncluded.count > 1 {
                newChatInProfileMenu
            } else {
                Button {
                    Haptics.medium()
                    // All with one profile in it: that one.
                    if appState.isAllProfilesChatsOn, let only = appState.allProfilesIncluded.first {
                        appState.startNewChat(inProfile: only)
                    } else {
                        appState.startNewChat()
                    }
                } label: {
                    V2CapsuleIcon(systemImage: "square.and.pencil")
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(!appState.canTapNewChat)
                .accessibilityLabel(AppLocalization.string("New Chat"))
                .macTooltip(AppLocalization.string("New Chat"))
            }
        }
    }

    /// New Chat in All asks which profile, the one in use first: a menu, or
    /// past what a menu shows comfortably a sheet that searches them
    /// (NewChatInPicker).
    @ViewBuilder
    private var newChatInProfileMenu: some View {
        let included = appState.allProfilesIncluded
        let ordered = included.filter { $0 == appState.activeProfile } + included.filter { $0 != appState.activeProfile }
        if NewChatInPicker.searches(ordered) {
            Button {
                Haptics.selection()
                showsNewChatInPicker = true
            } label: {
                V2CapsuleIcon(systemImage: "square.and.pencil")
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!appState.canTapNewChat)
            .accessibilityLabel(AppLocalization.string("New Chat"))
            .macTooltip(AppLocalization.string("New Chat"))
            .sheet(isPresented: $showsNewChatInPicker) {
                NewChatInPicker(profiles: ordered, name: { appState.profileDisplayName($0) }) { profile in
                    appState.startNewChat(inProfile: profile)
                }
            }
        } else {
            newChatInMenu(ordered)
        }
    }

    private func newChatInMenu(_ ordered: [String]) -> some View {
        Menu {
            Section(AppLocalization.string("New chat in", table: .chat)) {
                ForEach(ordered, id: \.self) { profile in
                    Button {
                        Haptics.medium()
                        appState.startNewChat(inProfile: profile)
                    } label: {
                        Text(appState.profileDisplayName(profile))
                    }
                }
            }
        } label: {
            V2CapsuleIcon(systemImage: "square.and.pencil")
        }
        .menuOrder(.fixed)
        .disabled(!appState.canTapNewChat)
        .accessibilityLabel(AppLocalization.string("New Chat"))
        .macTooltip(AppLocalization.string("New Chat"))
    }

    private var waitingApprovalCount: Int {
        guard appState.liveSessionStatusAvailable else { return 0 }
        return sourceRows(nil).filter { appState.sessionLiveStatus($0) == .needsInput }.count
    }

    /// The stacked bar's second row: the filter pill beside the controls,
    /// or the search field across the row once the magnifier is tapped (or
    /// a search is running). One container, so its appearing says the bar
    /// stacked.
    private func stackedLeading(waitingApprovalCount: Int) -> some View {
        HStack(spacing: 0) {
            if showsBarSearch {
                barSearchField
                    .transition(.opacity)
            } else {
                filterPill(waitingApprovalCount: waitingApprovalCount)
                    .transition(.opacity)
            }
        }
        // Ahead of the bar's spacer, so the pill or the field takes the
        // whole row up to the controls instead of sharing it.
        .layoutPriority(1)
        // Set by the layout that shows, never on disappearing: a chat
        // pushed over the list hides both, and the list keeps its rows.
        .onAppear {
            setBarStacked(true)
            // A query brought over from the list's field keeps the field
            // up while it's edited down to nothing, until Cancel.
            if !searchText.isEmpty { barSearchOpen = true }
        }
    }

    /// The one-row bar took over. A query carries over to the list's
    /// field; an empty open one doesn't come back on the next stack.
    private func barUnstacked() {
        setBarStacked(false)
        barSearchOpen = false
        // A pending focus was meant for the stacked field, which is going.
        // The list's field is the one on screen now, so hand the request to
        // it: dropping it loses a ⌘F the user pressed, and leaving it set
        // focused the bar's field on some later stack nobody asked for.
        if barSearchFocusPending {
            barSearchFocusPending = false
            searchFocused = true
        }
    }

    /// A change (rotation, a profile added) fades the list's search row in
    /// or out with the bar instead of jumping it.
    private func setBarStacked(_ stacked: Bool) {
        guard stacked != barStacked else { return }
        UserDefaults.standard.set(stacked, forKey: Self.barStackedKey)
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { barStacked = stacked }
    }

    /// A query keeps the field up after the keyboard goes away; Cancel
    /// closes it.
    private var showsBarSearch: Bool {
        barSearchOpen || !searchText.isEmpty
    }

    private var barSearchField: some View {
        HStack(spacing: 10) {
            searchCapsule(minHeight: 44)
                .frame(maxHeight: 44)
            Button(AppLocalization.string("Cancel")) {
                searchText = ""
                searchFocused = false
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { barSearchOpen = false }
            }
            .scaledFont(.subheadline.weight(.medium))
            .foregroundStyle(Color.conduitAccent)
            .buttonStyle(.plain)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            // Opened by the magnifier: straight to typing. Not when a
            // running search moved here or the list came back into view.
            if barSearchFocusPending {
                barSearchFocusPending = false
                searchFocused = true
            }
        }
    }

    /// ⌘F, on an iPad keyboard or a Mac: open the list's search and put the
    /// cursor in it, whichever way the bar is laid out. A hidden tab's list
    /// stays mounted, so the action checks that the list is the screen and
    /// nothing is presented over it before it does anything; a chat pushed
    /// over it keeps the key to itself.
    private var searchCommand: some View {
        Button(AppLocalization.string("Search")) { focusSearchFromKeyboard() }
            .keyboardShortcut(ConduitKeyboardShortcut.search.shortcut)
            .frame(width: 1, height: 1)
            .opacity(0.001)
            .accessibilityHidden(true)
    }

    private func focusSearchFromKeyboard() {
        // Not behind a sheet or alert this view (or anything else) presents.
        guard isShown, KeyboardCommands.nothingInFront else { return }
        // Only the stacked bar has a field of its own to open and focus. In
        // the one-row layout the visible field belongs to the list, so a
        // pending focus set here would miss it and then be consumed by some
        // later stack, putting the cursor in the bar's field without the key
        // being pressed there. Focus the on-screen field directly instead.
        if barStacked == true, !showsBarSearch {
            barSearchFocusPending = true
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { barSearchOpen = true }
        } else {
            barSearchFocusPending = false
            searchFocused = true
        }
        appState.noteChatListInteraction()
    }

    /// The filter menu's button where the bar stacks: what the list shows,
    /// by name, so the filters aren't hidden behind an icon. It fills the
    /// row up to the controls.
    private func filterPill(waitingApprovalCount: Int) -> some View {
        filterMenu(waitingApprovalCount: waitingApprovalCount) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 14, weight: .semibold))
                    .conduitFixedGlyph()
                // On a 375 pt phone a long or combined filter shrinks a
                // little before it truncates (issue 2654); the menu names
                // the whole selection.
                Text(showingProjects ? AppLocalization.string("Projects") : selectionTitles(separator: ", "))
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .conduitFixedGlyph()
                if waitingApprovalCount > 0 {
                    Circle()
                        .fill(Color.conduitAttention)
                        .frame(width: 8, height: 8)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
            .conduitGlassControl(cornerRadius: 22, interactive: false)
            .contentShape(Capsule())
        }
    }

    private func filterIcon(waitingApprovalCount: Int) -> some View {
        V2CapsuleIcon(
            systemImage: !narrowsList
                ? "line.3.horizontal.decrease"
                : "line.3.horizontal.decrease.circle.fill",
            dot: waitingApprovalCount > 0 ? Color.conduitAttention : nil
        )
    }

    /// The filter menu behind `button`: UIKit's own menu, held still while
    /// it's open, as SwiftUI's `Menu` scrolled back to the top on every
    /// redraw of this busy list (HeldMenuButton, issue 4891).
    private func filterMenu<MenuButton: View>(waitingApprovalCount: Int, @ViewBuilder button: () -> MenuButton) -> some View {
        HeldMenuButton(
            // With Projects showing, the menu only makes projects.
            accessibilityLabel: showingProjects ? AppLocalization.string("Projects") : AppLocalization.string("Filter", table: .chat),
            accessibilityValue: [
                showingProjects ? nil : spokenSelection,
                waitingApprovalCount > 0 ? AppLocalization.string("\(waitingApprovalCount) waiting for approval", table: .chat) : nil
            ].compactMap { $0 }.joined(separator: ", "),
            items: { refresh in filterMenuItems(refresh: refresh) },
            label: button
        )
    }

    /// The filter menu's items, read as it opens.
    private func filterMenuItems(refresh: @escaping HeldMenu.Refresh) -> [UIMenuElement] {
        if showingProjects {
            return [
                HeldMenu.button(
                    title: AppLocalization.string("New project"),
                    systemImage: "folder.badge.plus",
                    disabled: !canCreateProject
                ) {
                    Haptics.selection()
                    showProjectCreator = true
                }
            ]
        }
        var items: [UIMenuElement] = []
        // Every profile's waiting chats, beside the filters that narrow
        // this list to its own.
        if appState.offersNeedsYouList {
            items.append(HeldMenu.button(title: AppLocalization.string("Needs you"), systemImage: "exclamationmark.bubble") {
                Haptics.selection()
                showNeedsYou = true
            })
        }
        items.append(filterToggle(.all, refresh: refresh))
        items.append(filterToggle(.starred, refresh: refresh))

        items.append(HeldMenu.section(AppLocalization.string("Status"), statusFilters.map { filterToggle($0, refresh: refresh) }))

        if appState.chatDoneFilterAvailable {
            items.append(HeldMenu.section(nil, [filterToggle(.inProgress, refresh: refresh), filterToggle(.done, refresh: refresh)]))
        }

        // In All with combined dashboards: one, several or all of them
        // (issue 3899).
        if appState.isShowingChatListDashboards {
            items.append(HeldMenu.section(
                AppLocalization.string("Dashboards", table: .chat),
                appState.chatListDashboardChoices.map { filterToggle(.dashboard($0), refresh: refresh) }
            ))
        }

        var sources: [UIMenuElement] = sourceFilters.map { filterToggle($0, refresh: refresh) }
        if sourceChoiceProfile != nil, !hideableSources.isEmpty {
            sources.append(sourcesShownMenu(refresh: refresh))
        }
        items.append(HeldMenu.section(AppLocalization.string("Sources", table: .chat), sources))

        if filtersProjects, !filterProjects.isEmpty {
            items.append(HeldMenu.section(nil, [projectsFilterMenu(refresh: refresh)]))
        }

        if appState.isAllProfilesChatsOn {
            items.append(HeldMenu.section(nil, [
                HeldMenu.toggle(
                    id: "chats.filter.groupByProfile",
                    title: AppLocalization.string("Group by profile", table: .chat),
                    systemImage: "rectangle.stack",
                    isOn: appState.allProfilesGroupsByProfile,
                    refresh: refresh
                ) { grouped in
                    Haptics.selection()
                    appState.setAllProfilesGroupsByProfile(grouped)
                }
            ]))
        }

        items.append(HeldMenu.section(nil, [
            HeldMenu.button(title: AppLocalization.string("Archived"), systemImage: "archivebox") {
                Haptics.selection()
                showArchivedSessions = true
            },
            HeldMenu.button(title: AppLocalization.string("Pinned replies", table: .chat), systemImage: "pin") {
                Haptics.selection()
                showPinnedReplies = true
            },
            HeldMenu.button(
                title: AppLocalization.string("Mark all as read"),
                systemImage: "envelope.open",
                // The saved rows aren't the live list it marks.
                disabled: appState.isShowingSavedChatList || !(sourceRows(nil).contains { appState.isSessionUnread($0) }
                    || (GroupChatsInChats.isOn(in: updates.defaults)
                        && appState.chatListGroupChats(openRoomID: nil).contains(where: \.isUnread)))
            ) {
                Haptics.light()
                appState.markAllSessionsRead()
                // Hidden here, they keep their dots in Bots.
                if GroupChatsInChats.isOn(in: updates.defaults) { appState.markChatListGroupChatsRead() }
            }
        ]))
        return items
    }

    /// Its chats and, where it lists them, its group chats.
    private func filterCount(_ option: V2SessionFilter) -> Int {
        let facet = selection.facet(option)
        return filterRows(facet, searching: false).count + groupChats(facet, query: "").count
    }

    /// One filter as a checkable menu item, with the rows it would list
    /// beside what's already chosen. Filters combine, so the menu stays open
    /// while picking; All, which clears them, closes it.
    private func filterToggle(_ option: V2SessionFilter, refresh: @escaping HeldMenu.Refresh) -> UIMenuElement {
        HeldMenu.toggle(
            id: "chats.filter.\(option)",
            title: "\(filterTitle(option)) \(String(filterCount(option)))",
            systemImage: option.symbol,
            isOn: selection.contains(option),
            keepsOpen: option != .all,
            refresh: refresh
        ) { on in
            // All can't be turned off; pick another filter instead.
            guard on || option != .all else { return }
            select(savedSelection.setting(option, on: on))
        }
    }

    /// Filter ▸ Projects: every project ticked to start, one tick each, and
    /// the menu stays open while picking. All leaves it as it is, so a
    /// project hidden here stays hidden until it's ticked again.
    private func projectsFilterMenu(refresh: @escaping HeldMenu.Refresh) -> UIMenuElement {
        HeldMenu.submenu(AppLocalization.string("Projects"), systemImage: "folder") {
            let hidden = hiddenProjects
            let home = appState.projects.first(where: \.isHome)?.title
            let toggles = [projectToggle(
                HiddenChatProjects.noProject,
                title: home ?? AppLocalization.string("Not in a project", table: .chat),
                symbol: home == nil ? "tray" : "house",
                hidden: hidden,
                refresh: refresh
            )] + filterProjects.map { project in
                projectToggle(project.id, title: project.title, symbol: "folder", hidden: hidden, refresh: refresh)
            }
            return [
                HeldMenu.button(
                    title: AppLocalization.string("Show all projects", table: .chat),
                    // Always offered, as Show all sources is: a pick here
                    // redraws only checkmarks (HeldMenu.restated).
                    systemImage: "eye"
                ) {
                    Haptics.selection()
                    setHiddenProjects([])
                },
                HeldMenu.section(nil, toggles)
            ]
        }
    }

    private func projectToggle(_ id: String, title: String, symbol: String, hidden: Set<String>, refresh: @escaping HeldMenu.Refresh) -> UIMenuElement {
        HeldMenu.toggle(
            id: "chats.filter.project.\(id)",
            title: title,
            systemImage: symbol,
            isOn: !hidden.contains(id),
            refresh: refresh
        ) { shown in
            var changed = hiddenProjects
            if shown { changed.remove(id) } else { changed.insert(id) }
            Haptics.selection()
            setHiddenProjects(changed)
        }
    }

    /// Filter ▸ Sources ▸ Show in Chats: every source ticked to start, and
    /// the ones unticked leave the list, for this profile on this dashboard
    /// (issue 3483). Their own filter above still lists them.
    private func sourcesShownMenu(refresh: @escaping HeldMenu.Refresh) -> UIMenuElement {
        HeldMenu.submenu(AppLocalization.string("Show in Chats"), systemImage: "eye") {
            let hidden = hiddenSources
            let toggles = hideableSources.map { source in
                HeldMenu.toggle(
                    id: "chats.filter.shown.\(source.rawValue)",
                    title: source.label,
                    systemImage: V2SessionFilter.source(source).symbol,
                    isOn: !hidden.contains(source),
                    refresh: refresh
                ) { shown in
                    var changed = hiddenSources
                    if shown { changed.remove(source) } else { changed.insert(source) }
                    Haptics.selection()
                    setHiddenSources(changed)
                }
            }
            return [
                HeldMenu.button(
                    title: AppLocalization.string("Show all sources", table: .chat),
                    // Always offered: an open submenu's picks redraw only its
                    // checkmarks, so a dimmed one would stay dimmed after a
                    // source is hidden (HeldMenu.Refresh).
                    systemImage: "eye"
                ) {
                    Haptics.selection()
                    setHiddenSources([])
                },
                HeldMenu.section(nil, toggles)
            ]
        }
    }

    /// The sources Show in Chats offers: the other apps' that have chats
    /// here, and the ones already hidden so they can be ticked again, in
    /// the user's order. Another combined dashboard's rows follow its own
    /// choice, so their sources aren't offered.
    private var hideableSources: [SessionSource] {
        let hidden = hiddenSources
        let listing = SidebarSourceRows.sourcesWithRows(
            sessions: listed.sessions.filter { appState.combinedChatDashboard($0) == nil },
            category: category,
            hasVoiceCalls: hasVoiceCalls
        )
        let ordered = appState.sessionFilterOrder.filter { source in
            HiddenChatSources.isOffered(source) && (listing.contains(source) || hidden.contains(source))
        }
        return ordered + hidden.subtracting(ordered).sorted { $0.rawValue < $1.rawValue }
    }

    private var statusFilters: [V2SessionFilter] {
        V2SessionFilter.menuCases.filter { $0.isStatus && (!$0.isLive || appState.liveSessionStatusAvailable) }
    }

    /// Voice and Scheduled, then the other sources that have rows, in the
    /// user's order.
    private var sourceFilters: [V2SessionFilter] {
        let fixed: [V2SessionFilter] = [.voice, .scheduled]
        let listing = SidebarSourceRows.sourcesWithRows(
            sessions: listed.sessions,
            category: category,
            hasVoiceCalls: hasVoiceCalls
        )
        let others = appState.sessionFilterOrder.filter { source in
            source != .voice && source != .cron && listing.contains(source)
        }
        return fixed + others.map { V2SessionFilter.source($0) }
    }

    /// The chosen filters' names, or All, and what Filter ▸ Projects
    /// hides: how many projects, and Home's chats by name, since those are
    /// in no project.
    private func selectionTitles(separator: String) -> String {
        let hidden = showingProjects ? [] : hiddenProjects
        let hiddenSources = showingProjects ? [] : self.hiddenSources
        let names = selection.isEmpty && hidden.isEmpty && hiddenSources.isEmpty
            ? [V2SessionFilter.all.title]
            : selection.ordered.map(filterTitle)
        var parts = names
        if hidden.contains(HiddenChatProjects.noProject) {
            if let home = appState.projects.first(where: \.isHome)?.title {
                parts.append(AppLocalization.string("\(home) hidden", table: .chat))
            } else {
                parts.append(AppLocalization.string("Chats outside projects hidden", table: .chat))
            }
        }
        let projectCount = hidden.subtracting([HiddenChatProjects.noProject]).count
        if projectCount > 0 {
            parts.append(AppLocalization.string("\(projectCount) projects hidden", table: .chat))
        }
        if hiddenSources.count == 1, let source = hiddenSources.first {
            parts.append(AppLocalization.string("\(source.label) chats hidden", table: .chat))
        } else if hiddenSources.count > 1 {
            parts.append(AppLocalization.string("\(hiddenSources.count) sources hidden", table: .chat))
        }
        return parts.joined(separator: separator)
    }

    /// A filter's name: a dashboard's is its saved name.
    private func filterTitle(_ option: V2SessionFilter) -> String {
        guard let id = option.dashboardID else { return option.title }
        return appState.combinedDashboardBadge(id)?.name ?? option.title
    }

    /// The chosen filters' names as VoiceOver reads them.
    private var spokenSelection: String {
        selectionTitles(separator: ", ")
    }

    // MARK: - Rows

    /// The rows a source lists (cron runs only under Scheduled, plus the
    /// pinned ones in All, #485). Until this profile's live list lands,
    /// the rows it showed last time.
    private func sourceRows(_ source: SessionSource?) -> [SessionSummary] {
        renderMemo.sourceRows(source) {
            SidebarSourceRows.rows(
                sessions: listed.sessions,
                cronSessions: listed.cron,
                source: source,
                category: category,
                isPinned: appState.isSessionPinned,
                hasVoiceCalls: hasVoiceCalls
            )
        }
    }

    /// The row's filter source, worked out once per render: it looks up
    /// the voice tags and voice jobs by every id the row answers to.
    private func category(_ session: SessionSummary) -> SessionSource {
        renderMemo.category(session.nestingIDs.joined(separator: "\u{1F}")) { appState.sessionCategory(for: session) }
    }

    /// A chat with calls, listed under Voice; the calls' chats are worked
    /// out once per render.
    private func hasVoiceCalls(_ session: SessionSummary) -> Bool {
        let filter = renderMemo.voiceCallChats { appState.voiceCallChatFilter() }
        return filter(session)
    }

    private func filterRows(_ selection: V2FilterSelection, searching: Bool) -> [SessionSummary] {
        let farKey = appState.chatsFarProfileInEffect.map { "|far:" + $0.chipID } ?? ""
        return renderMemo.filterRows(selection.rawValue + farKey, searching: searching) {
            uncachedFilterRows(selection, searching: searching)
        }
    }

    /// The rows of the dashboards Filter › Dashboards chose; a row with no
    /// dashboard of its own is the screen's. None chosen keeps every row.
    static func rows(_ rows: [SessionSummary], onDashboards dashboards: Set<UUID>, screen: UUID?) -> [SessionSummary] {
        guard !dashboards.isEmpty else { return rows }
        return rows.filter { session in
            (session.combinedDashboardID ?? screen).map { dashboards.contains($0) } ?? false
        }
    }

    /// The rows of the far profile the strip narrowed All to; none keeps
    /// every row.
    static func rows(_ rows: [SessionSummary], onFarProfile focus: ChatsFarProfileFocus?) -> [SessionSummary] {
        guard let focus else { return rows }
        return rows.filter(focus.lists)
    }

    private func uncachedFilterRows(_ chosen: V2FilterSelection, searching: Bool, hiding: Bool = true) -> [SessionSummary] {
        // The chosen dashboards narrow what the rest lists (issue 3899).
        let selection = chosen.withoutDashboards
        let dashboards = Set(chosen.dashboards)
        var rows: [SessionSummary]
        if selection.isEmpty {
            // Read once, not once per row.
            let projectChats = self.projectChats
            rows = V2ChatsView.allRows(
                sourceRows(nil),
                searching: searching,
                inMainList: { mainListShows($0, projectChats: projectChats) }
            )
        } else {
            rows = selection.rows(
                everything: sourceRows(nil),
                sessions: listed.sessions,
                cronSessions: listed.cron,
                category: category,
                hasVoiceCalls: hasVoiceCalls,
                hasStatus: hasStatus
            )
        }
        rows = Self.rows(rows, onDashboards: dashboards, screen: appState.activeDashboardID)
        // Another dashboard's face picked on the strip: its profile's chats
        // alone, in place (`chatsFarProfileInEffect`).
        rows = Self.rows(rows, onFarProfile: appState.chatsFarProfileInEffect)
        // A search looks through every chat, a hidden project's or
        // source's too, and Needs approval lists every wait, as the amber
        // dot counts them. A source the filter chose lists its chats.
        guard !searching, hiding else { return rows }
        // What the list leaves out, as the app icon's number reads it
        // (AppState.chatListHides, issue 4295).
        let leftOut = appState.chatListHiding(in: updates.defaults)
        guard !leftOut.hidesNothing else { return rows }
        let listsWaits = selection.contains(.needsApproval)
        let chosenSources = Set(selection.sources.compactMap(\.sessionSource))
        return rows.filter { session in
            !appState.chatListHides(
                session,
                leftOut,
                listedWait: listsWaits && hasStatus(.needsApproval, session),
                chosenSources: chosenSources,
                category: category,
                hasVoiceCalls: hasVoiceCalls
            )
        }
    }

    private func hasStatus(_ filter: V2SessionFilter, _ session: SessionSummary) -> Bool {
        switch filter {
        case .starred: return appState.isSessionStarred(session)
        case .unread: return appState.isSessionUnread(session)
        case .needsApproval: return appState.sessionLiveStatus(session) == .needsInput
        case .running: return appState.sessionLiveStatus(session) == .working
        case .inProgress: return !appState.isSessionDone(session)
        case .done: return appState.isSessionDone(session)
        case .all, .voice, .scheduled, .source, .dashboard: return false
        }
    }

    /// A project's conversations live on its page, not in the main list;
    /// a pinned one stays, since pinning asks for it here, and Settings can
    /// list the recent ones or all of them too, by the row's own activity
    /// (a nest's newer call doesn't count). The catalog carries no folder,
    /// so this hides the conversations the project tree is known to hold.
    private func mainListShows(_ session: SessionSummary, projectChats: ProjectChatsInChats) -> Bool {
        guard appState.supportsProjects else { return true }
        return appState.isSessionPinned(session)
            || appState.knownProjectID(for: session) == nil
            || projectChats.shows(lastActivity: session.lastActivityAt)
    }

    /// What All lists. A search looks through every chat, a project's
    /// included, as the status filters do (#708).
    static func allRows(
        _ rows: [SessionSummary],
        searching: Bool,
        inMainList: (SessionSummary) -> Bool
    ) -> [SessionSummary] {
        searching ? rows : rows.filter(inMainList)
    }

    /// A search result's preview led by its project, if it has one.
    static func searchPreview(_ preview: String, projectTitle: String?) -> String {
        guard let projectTitle, !projectTitle.isEmpty else { return preview }
        return preview.isEmpty ? projectTitle : "\(projectTitle) · \(preview)"
    }

    private var displayedSessions: [SessionSummary] { chatSearch.rows }

    private var chatSearch: (rows: [SessionSummary], exact: Bool) {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = filterRows(selection, searching: !query.isEmpty)
        guard !query.isEmpty else { return (rows, false) }
        if let exact = SessionContentSearch.exactRows(rows, query: query) { return (exact, true) }
        return (rows.filter { sessionMatches($0, query: query) }, false)
    }

    /// A project's chat names its project while searching or filtering,
    /// or when Settings lists project chats here, since the main list
    /// doesn't otherwise say where it lives. A filed chat in a day section
    /// names its category too, so one active today, listed over the
    /// headings, still says where it's filed (Eric, 2026-12-10).
    private func rowProjectTitle(_ item: V2ChatsListItem, namesProjects: Bool, namesCategories: Bool) -> String? {
        guard case .session(let node) = item.kind else { return nil }
        let names = [
            namesProjects ? projectTitle(for: node.session) : nil,
            namesCategories ? appState.chatCategory(node.session) : nil,
        ].compactMap { $0 }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    private func projectTitle(for session: SessionSummary) -> String? {
        guard appState.supportsProjects, let projectID = appState.knownProjectID(for: session) else { return nil }
        return appState.projects.first { $0.id == projectID }?.title
    }

    private func sessionMatches(_ session: SessionSummary, query: String) -> Bool {
        // The project name a result shows finds it too.
        [session.title, session.model, session.id, session.preview ?? "", category(session).label]
            .contains { $0.matchesChatSearch(query) }
            || projectTitle(for: session)?.matchesChatSearch(query) == true
            // Another combined dashboard's chats by its name too.
            || appState.combinedChatBadge(session)?.name.matchesChatSearch(query) == true
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whose chats the list shows: All's, the profile in use's, or those of
    /// another combined dashboard's profile picked on the strip.
    private var searchedFace: String {
        appState.chatsFarProfileInEffect?.chipID ?? (appState.isAllProfilesChatsOn ? "" : appState.activeProfile)
    }

    /// Whether the search keeps up with its bots' work: while the list shows
    /// what it finds. Under a chat opened from it, each step of that chat's
    /// work would redraw the whole app; a filter lists no workstreams.
    private func followsWork(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selection.isEmpty && isShown
    }

    /// What the content search follows: the query, where it goes, and whose
    /// work it keeps up with.
    private func contentSearchKey(_ query: String) -> String {
        let bridge = appState.dashboardTicketBridge.map { String(describing: ObjectIdentifier($0)) } ?? "-"
        let others = appState.isAllProfilesChatsOn ? appState.allProfilesIncluded.joined(separator: ",") : ""
        // The other combined dashboards searched with All, by connection.
        let far = appState.isAllProfilesChatsOn ? appState.farContentSearches.map(\.key).joined(separator: ",") : ""
        let work = followsWork(query) ? appState.searchedWorkKey : ""
        return [query, appState.activeProfile, others, String(appState.isConnected), bridge, far, work]
            .joined(separator: "\u{1F}")
    }

    private func updateContentSearch(_ query: String) {
        appState.followSearchedWork(followsWork(query))
        contentSearch.update(
            query: query,
            context: appState.sessionContentSearchContext(acrossAllProfiles: appState.isAllProfilesChatsOn)
        )
    }

    /// What the search's Live Pages are read for: a search under way, and
    /// the stores that keep pages.
    private struct PageSearchReading: Equatable {
        let searching: Bool
        let dashboard: UUID?
        let sources: [PageSource]
        /// A connection that came back reads again: the search may have
        /// started while a store couldn't be reached.
        let bridges: [ObjectIdentifier?]
    }

    private func pageSearchReading(exact: Bool) -> PageSearchReading {
        let searching = !exact && isSearching && !showingProjects
        let sources = searching ? appState.pageSources : []
        return PageSearchReading(searching: searching, dashboard: appState.activeDashboardID,
                                 sources: sources, bridges: sources.map(appState.pageBridge(for:)))
    }

    /// The Live Pages whose title matches, under the chats.
    private var pageMatches: [PageRow] {
        guard isSearching, !showingProjects else { return [] }
        return PagesListModel.titled(pageSearch.rows, query: searchText)
    }

    /// Chats whose messages match and the list above (`displayed`, and the
    /// workstreams found by `named`) doesn't already show. Under a filter,
    /// only chats that filter lists.
    private func contentSearchRows(_ displayed: [SessionSummary], named: [BotWorkMatch]) -> [SessionContentSearchRow] {
        guard isSearching, !contentSearch.hits.isEmpty else { return [] }
        let known = appState.activeProfileSessions + appState.activeProfileCronSessions
            + (appState.isAllProfilesChatsOn
                ? listed.sessions.filter { appState.isOtherProfileRow($0) || $0.combinedDashboardID != nil } : [])
        // Narrowed to a far profile, only what was said there.
        let focus = appState.chatsFarProfileInEffect
        let rows = SessionContentSearch.rows(
            hits: appState.withoutGuestPrivateHits(contentSearch.hits).filter { focus?.lists($0) ?? true },
            listed: displayed,
            known: known,
            allowed: selection.isEmpty ? nil : filterRows(selection, searching: true),
            activeProfile: appState.isAllProfilesChatsOn ? appState.activeProfile : "",
            owner: { session in
                guard appState.isAllProfilesChatsOn else { return "" }
                // Another combined dashboard's row: its own profile, on its dashboard.
                if let far = session.combinedDashboardID {
                    return SessionContentSearch.scopeKey(dashboard: far, profile: session.profile ?? "default")
                }
                return appState.rowProfile(session)
            }
        )
        // A bot's workstream shows as one: its name and its bot's, and no
        // row actions, since its chat is its bot's to manage.
        let alreadyNamed = Set(named.map(\.id))
        let shown = rows.compactMap { row -> SessionContentSearchRow? in
            guard let match = appState.workstream(of: row) else { return row }
            return alreadyNamed.contains(match.id)
                ? nil : SessionContentSearchRow(hit: row.hit, session: nil, workstream: match)
        }
        // Pulse's chat stays behind the Pulse screen, message matches too.
        guard appState.showsPulseScreen, let home = appState.pulseHomeChat else { return shown }
        return shown.filter { row in
            // Another dashboard's match isn't this one's Pulse chat, whatever its id.
            row.session.map { $0.combinedDashboardID != nil || !appState.isPulseHomeChat($0) }
                ?? (row.hit.dashboardID != nil
                    || (row.hit.sessionID != home && appState.canonicalSessionID(for: row.hit.sessionID) != home))
        }
    }

    /// Pinned in the order the person set (issue 1354), then Recent.
    ///
    /// Worked out once per set of inputs and kept: the tree walks the whole
    /// catalog, indexes every id a row answers to and sorts each sibling
    /// group, and the list asks for it on each render and again whenever it
    /// reveals the open chat's parents. Which rows are pinned is resolved
    /// first, so the same answer decides both the tree and whether it can
    /// be reused.
    private func nestedSections(_ displayed: [SessionSummary]) -> (pinned: [SessionNesting.Node], recent: [SessionNesting.Node]) {
        let pinnedIDs = Set(displayed.lazy.filter { appState.isSessionPinned($0) }.map(\.id))
        let key = V2SessionsNestingCache.Key(
            rows: displayed,
            query: searchText,
            flattens: selection.flattens,
            pinnedIDs: pinnedIDs,
            tags: appState.voiceSessionTagsByKey,
            linksRevision: appState.voiceCallChatLinksRevision,
            dashboard: appState.activeDashboardID,
            profile: appState.activeProfile,
            profiles: appState.profiles,
            order: appState.pinnedChatOrder,
            groupsByProfile: appState.allProfilesGroupsByProfile,
            combinedOrder: appState.combinedPinnedChatOrder,
            farOrders: appState.farPinnedChatOrders
        )
        return nestingCache.sections(for: key) {
            let sections = SessionNesting.sections(
                displayed,
                query: searchText,
                statusFilterActive: selection.flattens,
                isPinned: { pinnedIDs.contains($0.id) },
                parentKeyOf: appState.sessionNestingParentKey
            )
            return (appState.arrangePinnedNodes(sections.pinned), sections.recent)
        }
    }

    // MARK: - Sessions list

    private var sessionsList: some View {
        // Worked out once per render: the rows walk the whole catalog.
        let search = chatSearch
        let displayed = search.rows
        let sections = nestedSections(displayed)
        // A copied session ID names a chat, never a room.
        let groupChats = search.exact ? [] : self.groupChats(selection, query: searchText)
        // A filtered message match must already be in filterRows. Never send an ID
        // to every dashboard when a local row or the selection settles the lookup.
        let localOnly = search.exact && (!displayed.isEmpty || !selection.isEmpty || appState.chatsFarProfileInEffect != nil)
        let lookup = showingProjects || localOnly ? "" : searchText
        // A filter lists chats of its kind, and none of them is a workstream.
        let workMatches = search.exact || !selection.isEmpty ? [] : appState.workstreams(named: lookup)
        // One still behind Show more isn't drawn by name yet, so a message
        // found in it shows below.
        let namedWork = everyWorkMatchOf == searchedFace ? workMatches : Array(workMatches.prefix(BotWorkSearch.shownFirst))
        let contentRows = lookup.isEmpty ? [] : contentSearchRows(displayed, named: namedWork).filter {
            !search.exact || $0.hit.identities.contains(lookup.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let pageRows = search.exact ? [] : pageMatches
        let pageReading = pageSearchReading(exact: search.exact)
        let expanded = expandedNestIDs
        let layout = SidebarOfflineLayout.visibility(
            showingProjects: false,
            // Browsing, a list with no chats says so over the group chats.
            displayedSessionsEmpty: displayed.isEmpty && workMatches.isEmpty && contentRows.isEmpty && pageRows.isEmpty
                && (groupChats.isEmpty || sectionsCollapsible),
            isLoadingList: appState.isLoadingChatList
        )
        // The sections the list draws, worked out once: the rows read
        // them, and so does the reorder motion's value, so the two can't
        // drift apart.
        let byProfile = layout.liveSections && appState.allProfilesGroupsByProfile
        let profiles = byProfile ? profileGroups(sections) : []
        let dashboards = byProfile ? combinedDashboardGroups(sections) : []
        // Chat categories (issue 3658): once a chat is filed, a heading
        // per category under Pinned; every chat active today, filed or
        // not, over the headings and the older days under them.
        let categorized: CategorizedChats = byProfile ? (today: [], headings: [], unfiled: sections.recent) : categoryGroups(sections.recent)
        let dateGroups: (above: [ChatListSection.DateGroup], below: [ChatListSection.DateGroup]) = byProfile
            ? (above: [], below: [])
            : ChatListSection.dayGroups(today: categorized.today, unfiled: categorized.unfiled)
        // Every row's id, section after section in the order the list
        // draws them (rows a collapsed section or a profile's "Show more"
        // hides included): a chat with a new message moving into Today,
        // or a nest a new job lifted there, changes it even when its place
        // among the recent roots didn't. In All by profile, profile-major.
        let motionOrder = V2ChatsListItem.order(
            byProfile
                ? profiles.map(\.items) + dashboards.map(\.items)
                : [sections.pinned] + dateGroups.above.map(\.nodes) + categorized.headings.map(\.items) + dateGroups.below.map(\.nodes),
            expanded: expanded,
            rowID: rowID, disclosureID: disclosureID
        )
        return List {
            if barStacked == false {
                searchField
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
            }

            // After the first connection to a dashboard added here.
            if appState.showsFinishSetup && !isSearching {
                V2FinishSetupCard()
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 12, trailing: 16))
            }

            // A failed connection: the app opens here, not on a composer,
            // so the composer's Repair Connection is offered here too,
            // searching or not.
            if appState.showsConnectionRepair {
                V2ConnectionRepairCard(identifier: "chats.repair-connection") { repairContext = $0 }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 12, trailing: 16))
            }

            if layout.loadingState {
                ProgressView(AppLocalization.string("Loading chats…"))
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if layout.emptyState && !contentSearch.isSearching {
                // Only a catalog Hermes answered says "No Sessions": right
                // after a sign-in the list is empty until its first read
                // lands, and a failed read says it failed. Hidden projects
                // are worked out once: it walks the catalog again.
                let hidesEverything = self.hidesEverything
                SessionListPlaceholderView(
                    placeholder: SessionListPlaceholder.resolve(
                        hasRows: false,
                        hasOfflineCopy: false,
                        catalogPhase: appState.sessionCatalogPhase,
                        isRefreshing: appState.isRefreshingSessionCatalog,
                        filteredOutRows: !listed.sessions.isEmpty || !listed.cron.isEmpty
                    ),
                    emptyTitle: hidesEverything
                        ? AppLocalization.string("No chats to show", table: .chat)
                        : selection.emptyStateFilter.emptyTitle,
                    emptyDescription: hidesEverything
                        ? (hiddenProjectCount > 0 && !hiddenSources.isEmpty
                            ? AppLocalization.string("The chats here are hidden in Filter > Projects and Filter > Sources > Show in Chats. Tick them again to show them.", table: .chat)
                            : hiddenProjectCount > 0
                            ? AppLocalization.string("The chats here are hidden in Filter > Projects. Tick them again to show them.", table: .chat)
                            // The menu here hides nothing: another
                            // profile's or dashboard's choice did it.
                            // Another dashboard's profile shown in place:
                            // its Sources are changed on its own dashboard.
                            : appState.chatsFarProfileInEffect != nil
                                ? AppLocalization.string("This profile's chats are hidden in its Filter > Sources > Show in Chats. Switch to its dashboard to tick them again.", table: .chat)
                            : sourceChoiceProfile == nil || hiddenSources.isEmpty
                                ? AppLocalization.string("The chats here are hidden in their profile's Filter > Sources > Show in Chats. Pick the profile to tick them again.", table: .chat)
                                : AppLocalization.string("The chats here are hidden in Filter > Sources > Show in Chats. Tick them again to show them.", table: .chat))
                        : isSearching
                            ? AppLocalization.string("Try a different search.", table: .chat)
                            : selection.emptyStateFilter.emptyDescription,
                    retry: { Task { await appState.refreshSessionCatalog() } }
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            // Over the chats, which can run long, and a few until asked for:
            // neither buries the other.
            if layout.liveSections && !workMatches.isEmpty {
                Section {
                    ForEach(namedWork) { match in
                        workstreamRow(match)
                    }
                    if workMatches.count > namedWork.count {
                        workstreamsShowMoreRow(hiddenCount: workMatches.count - namedWork.count)
                    }
                } header: {
                    sectionHeader(AppLocalization.string("Workstreams"))
                }
            }

            if byProfile {
                // A section per profile, its pinned chats first; then a
                // section per other combined dashboard's profile, under its
                // badge.
                ForEach(profiles, id: \.profile) { group in
                    profileSection(group.profile, nodes: group.items, expanded: expanded)
                }
                ForEach(dashboards, id: \.id) { group in
                    combinedDashboardSection(group.dashboardID, profile: group.profile, nodes: group.items, expanded: expanded)
                }
                if !groupChats.isEmpty { groupChatsSection(groupChats) }
            } else {
                if layout.liveSections && !sections.pinned.isEmpty {
                    collapsibleSection(.pinned, nodes: sections.pinned, expanded: expanded)
                }

                if layout.liveSections {
                    let shown = categorized.headings.compactMap(\.name)
                    ForEach(dateGroups.above) { group in
                        collapsibleSection(group.section, nodes: group.nodes, expanded: expanded)
                    }
                    // Under the pinned chats and today's (issue 5660).
                    if !groupChats.isEmpty { groupChatsSection(groupChats) }
                    ForEach(categorized.headings) { heading in
                        categorySection(heading, shown: shown, expanded: expanded)
                    }
                    ForEach(dateGroups.below) { group in
                        collapsibleSection(group.section, nodes: group.nodes, expanded: expanded)
                    }
                }
            }

            if layout.liveSections && (!contentRows.isEmpty || contentSearch.isSearching) {
                Section {
                    ForEach(contentRows) { row in
                        if let match = row.workstream {
                            workstreamRow(match, snippet: row.hit.snippet)
                        } else {
                            contentSearchRow(row)
                        }
                    }
                } header: {
                    contentSearchHeader
                }
            }

            // Live Pages by title, under the chats (Eric, 2026-12-08).
            if layout.liveSections && !pageRows.isEmpty {
                Section {
                    ForEach(pageRows) { row in
                        Button {
                            Haptics.light()
                            openPage = row
                        } label: {
                            PageMatchRow(row: row)
                        }
                        .buttonStyle(.plain)
                        .v2ListRow()
                    }
                } header: {
                    sectionHeader(AppLocalization.string("Live Pages"))
                }
            }

            // Once, under the last chat: Conduit for desktop, where it
            // hasn't used this host (OtherAppOffer).
            if offersDesktop && !pairedComputer && layout.liveSections && !isSearching {
                ConduitDesktopCard {
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { offersDesktop = false }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Scrolling the list puts the keyboard away; the search stays.
        .scrollDismissesKeyboard(.immediately)
        .environment(\.defaultMinListRowHeight, 1)
        // A chat with a new message glides up to its new place, unless the
        // list's rows keep changing: then they land at once (issue 4081).
        .modifier(V2ReorderSettleHold(order: motionOrder, reduceMotion: reduceMotion, holds: listMoving || isSearching))
        // Right after launch the connection and the catalog publish many
        // times a second: a scroll draws them once it rests.
        .v2HoldsUpdatesWhileScrolling(updates)
        .modifier(V2SectionListRecovery(moving: $listMoving, generation: $listGeneration))
        .id(listGeneration)
        .refreshable {
            appState.refreshAllProfilesCatalog()
            // The other combined dashboards' chats only show in All.
            let others = Task {
                guard appState.isAllProfilesChatsOn else { return }
                await appState.readOtherCombinedDashboardsChats(force: true)
            }
            await appState.refreshSessionCatalog()
            await appState.allProfilesCatalogTask?.value
            await others.value
        }
        .onAppear {
            revealActiveNestAncestors()
            revealActiveSection()
        }
        // The group chats over the chats, and their unread dots.
        .task(id: groupChatsPollID) {
            guard groupChatsPollID != nil else { return }
            await appState.runChatListGroupChatsPoll()
        }
        // Private guests' chats are theirs: read which they are, so the list leaves them out.
        .task(id: "guests|\(appState.activeDashboardID?.uuidString ?? "")|\(appState.isConnected)|\(scenePhase == .active)") {
            guard appState.isConnected, scenePhase == .active else { return }
            await appState.refreshGuestPrivateSessions()
        }
        // Again on coming back to the app, so a later day counts in a long session.
        .task(id: "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.isConnected)|\(scenePhase == .active)") {
            guard appState.isConnected, scenePhase == .active else { return }
            let offer = await OtherAppOffer.shouldOfferDesktop(appState.dashboardTicketBridge)
            // Only the check still current decides.
            guard !Task.isCancelled else { return }
            offersDesktop = offer
        }
        .onChange(of: contentSearchKey(lookup), initial: true) { _, _ in updateContentSearch(lookup) }
        .task(id: pageReading) {
            let reading = pageReading
            guard reading.searching else { return }
            // No store keeps pages any more: the ones found before go.
            guard !reading.sources.isEmpty else { return pageSearch.reset() }
            await pageSearch.reload(reading.sources, client: appState.pagesClient(for:))
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            // A page opened from the search is the last dashboard's, as in Live Pages.
            openPage = nil
            pageSearch.reset()
        }
        .sheet(item: $openPage) { row in
            appState.pageViewer(row)
        }
        .onChange(of: appState.activeSessionId) { _, _ in revealActiveNestAncestors() }
        .onChange(of: displayed) { _, _ in
            revealActiveNestAncestors()
            revealActiveSection()
        }
        .onChange(of: appState.pinnedSessionIDs) { _, _ in revealActiveNestAncestors() }
        // A renamed category stays folded under its new name (AppState+ChatCategories).
        .onChange(of: appState.listedChatCategories) { _, _ in
            collapsedCategories = Set(
                (UserDefaults.standard.string(forKey: ChatCategories.foldedKey) ?? "")
                    .split(separator: "\n").map(String.init)
            )
        }
        .onChange(of: appState.voiceSessionTagsByKey) { _, _ in revealActiveNestAncestors() }
        .onChange(of: appState.voiceCallChatLinksRevision) { _, _ in revealActiveNestAncestors() }
        .onChange(of: appState.activeProfile) { _, _ in
            revealLatch = NestRevealLatch()
            revealActiveNestAncestors()
        }
    }

    static let collapsedSectionsKey = "conduit.v2.collapsedChatSections"
    static let collapsedProfilesKey = "conduit.v2.collapsedProfileSections"

    /// A search or a status filter is a lookup: every section shows its
    /// matches, and the saved open/closed state waits for the browse. The
    /// status filters don't narrow Projects' Pinned section.
    private var sectionsCollapsible: Bool {
        !isSearching && (showingProjects || !selection.flattens)
    }

    private func isCollapsed(_ section: ChatListSection) -> Bool {
        sectionsCollapsible && collapsedSections.contains(section)
    }

    private func toggleSection(_ section: ChatListSection, rows: Int, haptic: Bool = true) {
        if haptic { Haptics.selection() }
        var collapsed = collapsedSections
        if collapsed.contains(section) { collapsed.remove(section) } else { collapsed.insert(section) }
        UserDefaults.standard.set(ChatListSection.storageValue(collapsed), forKey: Self.collapsedSectionsKey)
        withSectionToggleAnimation(rows: rows) {
            collapsedSections = collapsed
        }
    }

    /// A section's rows slide in and out only on a list at rest, for a
    /// short section, once the last toggle's slide is over; otherwise they
    /// land at once, which kept a Mac's list from going blank when sections
    /// were toggled quickly while it scrolled (issue 1583).
    private func withSectionToggleAnimation(rows: Int, _ change: () -> Void) {
        let animates = toggleClock.animates(listMoving: listMoving, rows: rows)
        withListToggle(animates: animates, reduceMotion: reduceMotion, change)
    }

    /// A list section whose header opens and closes it (#696).
    private func collapsibleSection(
        _ section: ChatListSection,
        nodes: [SessionNesting.Node],
        expanded: Set<String>
    ) -> some View {
        // The rows it draws open, an open nest's children included, which
        // decide whether a toggle slides (issue 1583).
        let items = V2ChatsListItem.items(nodes, expanded: expanded, rowID: rowID, disclosureID: disclosureID)
        return Section {
            if !isCollapsed(section) {
                listRows(items, movesPinned: section == .pinned && dragsPinned, namesCategories: section != .pinned)
            }
        } header: {
            if section == .pinned {
                pinnedHeader(nodes.map(\.session), rows: items.count)
            } else {
                collapsibleHeader(section, count: nodes.count, rows: items.count)
            }
        }
    }

    /// What the group chats' poll reads for; nil while nothing shows them.
    private var groupChatsPollID: String? {
        guard appState.isConnected, scenePhase == .active, isShown, listInView,
              GroupChatsInChats.lists(in: updates.defaults, searching: isSearching) else { return nil }
        return "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.isAllProfilesChatsOn)"
    }

    private func groupChats(_ selection: V2FilterSelection, query: String) -> [ChatListGroupChat] {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard GroupChatsInChats.lists(in: updates.defaults, searching: searching) else { return [] }
        var openRoomID: String?
        if case .room(let id) = openBeside { openRoomID = id }
        return ChatListGroupChat.matching(
            appState.chatListGroupChats(openRoomID: openRoomID),
            selection: selection,
            activeDashboardID: appState.activeDashboardID,
            query: query
        )
    }

    /// Group chats among the chats (desktop#2649), as Bots Home's rows: the
    /// first few until Show more, or every match of a search or Unread.
    private func groupChatsSection(_ chats: [ChatListGroupChat]) -> some View {
        let preview = sectionsCollapsible ? ChatListGroupChat.preview(chats) : chats
        let hidden = chats.count - preview.count
        let shown = profilesShowingAll.contains(Self.groupChatsShowAllKey) ? chats : preview
        return Section {
            if !isCollapsed(.groupChats) {
                ForEach(shown) { chat in
                    switch chat.kind {
                    case .hosted(let room): GroupRosterRow(room: room)
                    case .copy(let copy): RoomCopyRosterRow(copy: copy)
                    case .far(let tile): CombinedRoomRosterRow(tile: tile)
                    }
                }
                .moveDisabled(true)
                if hidden > 0 {
                    profileShowMoreRow(Self.groupChatsShowAllKey, hiddenCount: hidden, kind: .groupChats)
                }
            }
        } header: {
            // Closed, it still says that one has something new.
            collapsibleHeader(.groupChats, count: chats.count, rows: shown.count, unread: chats.contains(where: \.isUnread))
        }
    }

    /// Group Chats' place among the profiles and headings showing all:
    /// neither has a line break in its name.
    private static let groupChatsShowAllKey = "groupChats\n"

    /// All grouped by profile: each included profile's rows, its pinned
    /// ones first, in the strip's order.
    private func profileGroups(
        _ sections: (pinned: [SessionNesting.Node], recent: [SessionNesting.Node])
    ) -> [(profile: String, items: [SessionNesting.Node])] {
        AllProfilesChats.groups(
            // Another combined dashboard's rows have sections of their own.
            (sections.pinned + sections.recent).filter { $0.session.combinedDashboardID == nil },
            profiles: appState.allProfilesIncluded,
            fallback: appState.activeProfile,
            owner: { appState.rowProfile($0.session) }
        )
    }

    /// The other combined dashboards' rows, a group per dashboard and
    /// profile, in Saved Dashboards order and each dashboard's profile
    /// order, for All's sections by profile.
    private func combinedDashboardGroups(
        _ sections: (pinned: [SessionNesting.Node], recent: [SessionNesting.Node])
    ) -> [(id: String, dashboardID: UUID, profile: String, items: [SessionNesting.Node])] {
        var byDashboard: [UUID: [SessionNesting.Node]] = [:]
        for node in sections.pinned + sections.recent {
            guard let id = appState.combinedChatDashboard(node.session) else { continue }
            byDashboard[id, default: []].append(node)
        }
        guard !byDashboard.isEmpty else { return [] }
        return appState.savedDashboardRegistry.dashboards.flatMap { dashboard -> [(id: String, dashboardID: UUID, profile: String, items: [SessionNesting.Node])] in
            guard let nodes = byDashboard[dashboard.id] else { return [] }
            let order = appState.combinedDashboardChats[dashboard.id]?.profiles ?? []
            var byProfile: [String: [SessionNesting.Node]] = [:]
            var seen: [String] = []
            for node in nodes {
                let profile = node.session.profile ?? "default"
                let key = order.first { appState.profilesMatch($0, profile) } ?? profile
                if byProfile[key] == nil { seen.append(key) }
                byProfile[key, default: []].append(node)
            }
            let profiles = order.filter { byProfile[$0] != nil } + seen.filter { !order.contains($0) }
            return profiles.map { profile in
                ("\(dashboard.id.uuidString)\u{1F}\(profile)", dashboard.id, profile, byProfile[profile] ?? [])
            }
        }
    }

    /// One profile of another combined dashboard: its chats under the
    /// dashboard's badge and name and the profile's: its pinned chats first
    /// (uncapped and reorderable), then its newest few until "Show more", as a
    /// profile's section lists them (desktop#1427).
    private func combinedDashboardSection(
        _ dashboardID: UUID,
        profile: String,
        nodes: [SessionNesting.Node],
        expanded: Set<String>
    ) -> some View {
        let key = "dashboard\u{1F}" + dashboardID.uuidString + "\u{1F}" + profile
        return Section {
            let preview = AllProfilesChats.preview(
                nodes,
                showsAll: !sectionsCollapsible,
                isPinned: { appState.isSessionPinned($0.session) },
                isOpen: holdsOpenChat,
                activity: ChatListSection.latestActivity(in:)
            )
            let showsAll = profilesShowingAll.contains(key)
            listRows(
                V2ChatsListItem.items(showsAll ? nodes : preview.shown, expanded: expanded, rowID: rowID, disclosureID: disclosureID),
                movesPinned: dragsPinned
            )
            if preview.hidden > 0 {
                profileShowMoreRow(key, hiddenCount: preview.hidden)
            }
        } header: {
            combinedDashboardSectionHeader(dashboardID, profile: profile)
                .reorderPinnedChatsMenu(isOn: nodes.filter { appState.isSessionPinned($0.session) }.count > 1) {
                    pinnedOrderTarget = PinnedChatsOrderTarget(scope: .farProfile(dashboardID: dashboardID, profile: profile))
                }
        }
    }

    private func combinedDashboardSectionHeader(_ dashboardID: UUID, profile: String) -> some View {
        let name = appState.combinedDashboardBadge(dashboardID)?.name ?? ""
        return HStack(spacing: 8) {
            CombinedDashboardBadge(dashboardID: dashboardID, size: 20)
            Text(verbatim: name)
                .lineLimit(1)
            // Its main profile goes unnamed: the dashboard's name says it.
            if !profile.isEmpty, profile.lowercased() != "default" {
                Text(verbatim: appState.farBotName(profile, on: dashboardID))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
        .scaledFont(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(nil)
        .padding(.horizontal, 16)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .listRowInsets(EdgeInsets())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func isProfileCollapsed(_ profile: String) -> Bool {
        sectionsCollapsible && collapsedProfiles.contains(profile)
    }

    private func toggleProfileSection(_ profile: String, rows: Int, haptic: Bool = true) {
        if haptic { Haptics.selection() }
        var collapsed = collapsedProfiles
        if collapsed.contains(profile) { collapsed.remove(profile) } else { collapsed.insert(profile) }
        collapsed = collapsed.filter { name in appState.profiles.contains(name) }
        UserDefaults.standard.set(collapsed.sorted().joined(separator: "\n"), forKey: Self.collapsedProfilesKey)
        withSectionToggleAnimation(rows: rows) {
            collapsedProfiles = collapsed
        }
    }

    /// One profile's chats under its picture and name, opening and closing
    /// like the date sections.
    private func profileSection(
        _ profile: String,
        nodes: [SessionNesting.Node],
        expanded: Set<String>
    ) -> some View {
        // Its pinned chats lead it, and move among themselves; then its
        // newest few until "Show more", unless a search or a status filter
        // is looking through all of them (a source filter is still a
        // browse, so it keeps the cap).
        let preview = AllProfilesChats.preview(
            nodes,
            showsAll: !sectionsCollapsible,
            isPinned: { appState.isSessionPinned($0.session) },
            isOpen: holdsOpenChat,
            activity: ChatListSection.latestActivity(in:)
        )
        let showsAll = profilesShowingAll.contains(profile)
        let items = V2ChatsListItem.items(showsAll ? nodes : preview.shown, expanded: expanded, rowID: rowID, disclosureID: disclosureID)
        return Section {
            if !isProfileCollapsed(profile) {
                listRows(items, movesPinned: dragsPinned)
                // Only while the cap hides something: a profile that shrank
                // to five gets no "Show fewer" that changes nothing.
                if preview.hidden > 0 {
                    profileShowMoreRow(profile, hiddenCount: preview.hidden)
                }
            }
        } header: {
            profileSectionHeader(profile, count: nodes.count, rows: items.count)
                .reorderPinnedChatsMenu(isOn: nodes.filter { appState.isSessionPinned($0.session) }.count > 1) {
                    pinnedOrderTarget = PinnedChatsOrderTarget(profile: profile)
                }
        }
    }

    /// The open chat, or one nested under it, stays listed past the
    /// preview, so a wide window never highlights a hidden row.
    private func holdsOpenChat(_ node: SessionNesting.Node) -> Bool {
        AllProfilesChats.holdsOpen(node, isOpen: { appState.isOpenChatRow($0) })
    }

    /// "Show 12 more" under a profile's newest chats, "Show fewer" once
    /// they're all listed.
    private func profileShowMoreRow(_ profile: String, hiddenCount: Int, kind: ShowMoreKind = .profile) -> some View {
        let showsAll = profilesShowingAll.contains(profile)
        return Button {
            Haptics.selection()
            withSectionToggleAnimation(rows: hiddenCount) {
                if showsAll { profilesShowingAll.remove(profile) } else { profilesShowingAll.insert(profile) }
            }
        } label: {
            Label(
                showsAll
                    ? AppLocalization.string("Show fewer")
                    : AppLocalization.string("Show \(hiddenCount) more"),
                systemImage: showsAll ? "chevron.up" : "chevron.down"
            )
            .scaledFont(.subheadline.weight(.medium))
            .foregroundStyle(Color.conduitAccent)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .moveDisabled(true)
        .accessibilityHint(showMoreHint(kind, showsAll: showsAll))
    }

    private enum ShowMoreKind { case profile, category, groupChats }

    private func showMoreHint(_ kind: ShowMoreKind, showsAll: Bool) -> String {
        switch kind {
        case .profile:
            return AppLocalization.string(showsAll
                ? "Lists only this profile's newest chats."
                : "Lists every chat of this profile.")
        case .category:
            return AppLocalization.string(showsAll
                ? "Lists only this category's newest chats."
                : "Lists every chat in this category.", table: .chat)
        case .groupChats:
            return AppLocalization.string(showsAll
                ? "Lists only the first group chats."
                : "Lists every group chat.", table: .chat)
        }
    }

    // MARK: - Chat categories (issue 3658)

    /// The recent roots active today, filed or not, over the headings
    /// (Eric, 2026-12-10); the older ones under their categories' headings;
    /// and the older ones in none, in list order. A search or a status
    /// filter is a lookup and lists every match by day, as does a list
    /// with nothing filed.
    private typealias CategorizedChats = (
        today: [SessionNesting.Node],
        headings: [BotCategorySection<SessionNesting.Node>],
        unfiled: [SessionNesting.Node]
    )

    /// In All with combined dashboards, a heading gathers its chats from
    /// every one of them (issue 3899).
    private func categoryGroups(_ recent: [SessionNesting.Node]) -> CategorizedChats {
        let categories = appState.listedChatCategories
        guard sectionsCollapsible, !categories.chats.isEmpty else { return (today: [], headings: [], unfiled: recent) }
        return ChatListSection.categorized(recent, categories: categories, category: { appState.listedChatCategory($0.session, in: categories) })
    }

    private func isCategoryCollapsed(_ name: String) -> Bool {
        sectionsCollapsible && collapsedCategories.contains(BotCategories.key(name))
    }

    private func toggleCategory(_ name: String, rows: Int, haptic: Bool = true) {
        if haptic { Haptics.selection() }
        var collapsed = collapsedCategories
        let key = BotCategories.key(name)
        if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
        UserDefaults.standard.set(collapsed.sorted().joined(separator: "\n"), forKey: ChatCategories.foldedKey)
        withSectionToggleAnimation(rows: rows) {
            collapsedCategories = collapsed
        }
    }

    /// One category's chats, newest first, its newest few until "Show
    /// more", under a heading that folds and, held, renames, moves or
    /// deletes it. Pinned chats stay in Pinned.
    private func categorySection(
        _ heading: BotCategorySection<SessionNesting.Node>,
        shown: [String],
        expanded: Set<String>
    ) -> some View {
        let name = heading.name ?? ""
        let key = "category\u{1F}" + BotCategories.key(name)
        let preview = AllProfilesChats.preview(
            heading.items,
            showsAll: false,
            isPinned: { _ in false },
            isOpen: holdsOpenChat,
            activity: ChatListSection.latestActivity(in:)
        )
        let showsAll = profilesShowingAll.contains(key)
        let listed = showsAll ? heading.items : preview.shown
        let items = V2ChatsListItem.items(listed, expanded: expanded, rowID: rowID, disclosureID: disclosureID)
        // A folded heading, or one past Show more, never hides an unread
        // reply or an approval waiting.
        let marks = ChatCategories.hiddenMarks(
            all: heading.items,
            shown: listed,
            collapsed: isCategoryCollapsed(name),
            key: { rowScope($0.session) + $0.id },
            isUnread: { signals($0).isUnread },
            isWaiting: { signals($0).liveStatus == .needsInput }
        )
        return Section {
            if !isCategoryCollapsed(name) {
                listRows(items)
                if preview.hidden > 0 {
                    profileShowMoreRow(key, hiddenCount: preview.hidden, kind: .category)
                }
            }
        } header: {
            categoryHeader(name, count: heading.items.count, rows: items.count, shown: shown, marks: marks)
        }
    }

    private func signals(_ node: SessionNesting.Node) -> (isUnread: Bool, liveStatus: SessionLiveStatus?) {
        SessionNesting.signals(node, isUnread: appState.isSessionUnread, liveStatus: appState.sessionLiveStatus)
    }

    private func categoryHeader(
        _ name: String,
        count: Int,
        rows: Int,
        shown: [String],
        marks: (unreadCount: Int, waitingCount: Int)
    ) -> some View {
        let collapsed = isCategoryCollapsed(name)
        let index = shown.firstIndex { BotCategories.same($0, name) } ?? 0
        return HStack(spacing: 4) {
            Button {
                toggleCategory(name, rows: rows)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .scaledFont(.caption.weight(.semibold))
                        .conduitFixedGlyph()
                    Text(verbatim: name)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.bold))
                        .conduitFixedGlyph()
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                    if marks.unreadCount > 0 {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 8, height: 8)
                    }
                    if marks.waitingCount > 0 {
                        Text(AppLocalization.string("\(marks.waitingCount) to approve", table: .chat))
                            .foregroundStyle(Color.conduitAttention)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if collapsed {
                        Text(count, format: .number)
                            .monospacedDigit()
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue((collapsed
                ? Text(AppLocalization.string("Collapsed")) + Text(verbatim: ", ") + Text(count, format: .number)
                : Text(AppLocalization.string("Expanded")))
                + (marks.unreadCount > 0 ? Text(verbatim: ", ") + Text(AppLocalization.string("Unread")) : Text(verbatim: ""))
                + (marks.waitingCount > 0 ? Text(verbatim: ", ") + Text(AppLocalization.string("\(marks.waitingCount) to approve", table: .chat)) : Text(verbatim: "")))
            .accessibilityActions { categoryMenu(name, index: index, shown: shown) }

            Menu {
                categoryMenu(name, index: index, shown: shown)
            } label: {
                Image(systemName: "ellipsis")
                    .scaledFont(.footnote.weight(.semibold))
                    .conduitFixedGlyph()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityLabel(Text(verbatim: name) + Text(verbatim: ", ") + Text(AppLocalization.string("More")))
            .accessibilityIdentifier("chats.category.more.\(BotCategories.key(name))")
        }
        .scaledFont(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(nil)
        .listRowInsets(EdgeInsets())
        .contextMenu { categoryMenu(name, index: index, shown: shown) }
    }

    @ViewBuilder
    private func categoryMenu(_ name: String, index: Int, shown: [String]) -> some View {
        Button {
            appState.chatCategoryPrompt = .rename(name)
        } label: {
            Label(AppLocalization.string("Rename…"), systemImage: "pencil")
        }
        if index > 0 {
            Button {
                appState.moveChatCategory(name, by: -1, shown: shown)
            } label: {
                Label(AppLocalization.string("Move Earlier"), systemImage: "arrow.up")
            }
        }
        if index < shown.count - 1 {
            Button {
                appState.moveChatCategory(name, by: 1, shown: shown)
            } label: {
                Label(AppLocalization.string("Move Later"), systemImage: "arrow.down")
            }
        }
        Divider()
        Button(role: .destructive) {
            appState.chatCategoryPrompt = .delete(name)
        } label: {
            Label(AppLocalization.string("Delete Category"), systemImage: "trash")
        }
    }

    private func profileSectionHeader(_ profile: String, count: Int, rows: Int) -> some View {
        let name = appState.profileDisplayName(profile)
        let collapsible = sectionsCollapsible
        let collapsed = isProfileCollapsed(profile)
        return Button {
            toggleProfileSection(profile, rows: rows)
        } label: {
            HStack(spacing: 8) {
                ProfileAvatarView(
                    profile: profile,
                    displayName: name,
                    url: appState.profileAvatarURL(for: profile),
                    size: 20
                )
                Text(name)
                    .lineLimit(1)
                if collapsible {
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.bold))
                        .conduitFixedGlyph()
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                }
                Spacer(minLength: 6)
                if collapsed {
                    Text(count, format: .number)
                        .monospacedDigit()
                }
            }
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!collapsible)
        .listRowInsets(EdgeInsets())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(AppLocalization.string("\(name) profile", table: .chat)))
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(collapsible
            ? (collapsed
                ? Text(AppLocalization.string("Collapsed")) + Text(verbatim: ", ") + Text(count, format: .number)
                : Text(AppLocalization.string("Expanded")))
            : Text(verbatim: ""))
    }

    /// The section's name and a chevron that turns with it; a closed
    /// section counts the chats it hides. While a search or status filter
    /// keeps every section open it is a plain header.
    @ViewBuilder
    private func collapsibleHeader(_ section: ChatListSection, count: Int, rows: Int, unread: Bool = false) -> some View {
        if sectionsCollapsible {
            let collapsed = isCollapsed(section)
            Button {
                toggleSection(section, rows: rows)
            } label: {
                HStack(spacing: 6) {
                    Text(section.title)
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.bold))
                        .conduitFixedGlyph()
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                    Spacer(minLength: 6)
                    if collapsed, unread {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 8, height: 8)
                    }
                    if collapsed {
                        Text(count, format: .number)
                            .monospacedDigit()
                    }
                }
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(nil)
                .padding(.leading, 16)
                .padding(.trailing, 16)
                .padding(.vertical, 2)
                // The whole strip is the tap target, at the 44 pt minimum.
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(section.title))
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(collapsed
                ? Text(AppLocalization.string("Collapsed")) + Text(verbatim: ", ") + Text(count, format: .number)
                    + Text(verbatim: unread ? ", " + AppLocalization.string("Unread") : "")
                : Text(AppLocalization.string("Expanded")))
            .accessibilityHint(AppLocalization.string(collapsed
                ? "Shows the chats in this section."
                : "Hides the chats in this section."))
        } else {
            sectionHeader(section.title)
        }
    }

    /// The Pinned header, whose touch-and-hold menu (and VoiceOver action)
    /// reorders pinned chats: in All's unified Pinned section across every
    /// combined dashboard and profile (desktop#1427), else the profile in use's.
    private func pinnedHeader(_ pinned: [SessionSummary], rows: Int) -> some View {
        let combined = appState.isAllProfilesChatsOn && !appState.allProfilesGroupsByProfile
        let own = pinned.filter { !appState.isOtherProfileRow($0) && $0.combinedDashboardID == nil }.count
        return collapsibleHeader(.pinned, count: pinned.count, rows: rows)
            .reorderPinnedChatsMenu(isOn: combined ? pinned.count > 1 : own > 1) {
                pinnedOrderTarget = combined
                    ? PinnedChatsOrderTarget(scope: .combined)
                    : PinnedChatsOrderTarget(profile: appState.activeProfile)
            }
    }

    /// Opens the section holding a conversation opened from elsewhere (a
    /// notification, a widget, a new chat), so returning to the list shows
    /// its row; a section closed while it stays open stays closed, and a
    /// launch opens the list the way it was left. An activation whose row
    /// hasn't been listed yet waits for the list to bring it.
    private func revealActiveSection() {
        guard let active = pendingSectionReveal, active == appState.activeSessionId else {
            pendingSectionReveal = nil
            return
        }
        guard !showingProjects, sectionsCollapsible else { return }
        if appState.allProfilesGroupsByProfile {
            // The open chat is always the profile in use's.
            pendingSectionReveal = nil
            if let profile = AllProfilesChats.profile(named: appState.activeProfile, in: appState.allProfilesIncluded),
               collapsedProfiles.contains(profile) {
                // A reveal isn't a tap on the header: it lands at once.
                toggleProfileSection(profile, rows: .max, haptic: false)
            }
            return
        }
        let sections = nestedSections(displayedSessions)
        let categorized = categoryGroups(sections.recent)
        if let heading = categorized.headings.first(where: { $0.items.contains(where: holdsOpenChat) }) {
            pendingSectionReveal = nil
            let name = heading.name ?? ""
            if collapsedCategories.contains(BotCategories.key(name)) {
                // A reveal isn't a tap on the header: it lands at once.
                toggleCategory(name, rows: .max, haptic: false)
            }
            return
        }
        let days = ChatListSection.dayGroups(today: categorized.today, unfiled: categorized.unfiled)
        guard let section = ChatListSection.section(
            of: active,
            pinned: sections.pinned,
            recent: days.above + days.below
        ) else { return }
        pendingSectionReveal = nil
        if collapsedSections.contains(section) {
            // A reveal isn't a tap on the header: it lands at once.
            toggleSection(section, rows: .max, haptic: false)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.leading, 16)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets())
            .accessibilityAddTraits(.isHeader)
    }

    /// "In messages", with a spinner while Hermes is still searching.
    private var contentSearchHeader: some View {
        HStack(spacing: 6) {
            sectionHeader(AppLocalization.string("In messages", table: .chat))
                .fixedSize()
            if contentSearch.isSearching {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(AppLocalization.string("Searching messages", table: .chat))
            }
            Spacer(minLength: 0)
        }
        .listRowInsets(EdgeInsets())
    }

    /// A bot's workstream the search found: its name, whose it is, and where
    /// it stands, or the matching line when its messages were what matched.
    private func workstreamRow(_ match: BotWorkMatch, snippet: SessionSearchSnippet? = nil) -> some View {
        Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            appState.openWorkstream(session: match.sessionID, profile: match.profile, in: match.farDashboardID)
        } label: {
            V2ContentMatchRow(
                title: match.title,
                time: match.place,
                snippet: snippet ?? SessionSearchSnippet(runs: [.init(text: match.status, isMatch: false)]),
                selection: .chat(
                    isActive: appState.isOnScreen(workstream: match.sessionID, profile: match.profile, in: match.farDashboardID),
                    beside: openBeside
                )
            )
        }
        .buttonStyle(.plain)
        .v2ListRow()
    }

    private func workstreamsShowMoreRow(hiddenCount: Int) -> some View {
        Button {
            Haptics.selection()
            withSectionToggleAnimation(rows: hiddenCount) { everyWorkMatchOf = searchedFace }
        } label: {
            Label(AppLocalization.string("Show \(hiddenCount) more"), systemImage: "chevron.down")
                .scaledFont(.subheadline.weight(.medium))
                .foregroundStyle(Color.conduitAccent)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// A chat Hermes found by its messages: its title, then the matching
    /// line with the match picked out. A listed chat keeps its row actions.
    @ViewBuilder
    private func contentSearchRow(_ row: SessionContentSearchRow) -> some View {
        let button = Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            if let session = row.session, session.combinedDashboardID != nil {
                // Another combined dashboard's chat opens as its row does.
                appState.openListedSession(session)
            } else if row.hit.dashboardID != nil {
                appState.openFarContentSearchHit(row.hit)
            } else if let session = row.session, appState.isOtherProfileRow(session) {
                appState.openListedSession(session)
            } else if row.session != nil {
                appState.requestOpenSession(row.openID)
            } else if let owner = row.hit.profile, !AppState.profilesMatch(owner, appState.activeProfile) {
                // Another profile's chat All hasn't listed: its link's way.
                appState.openOtherProfileChat(row.hit.sessionID, inProfile: owner)
            } else {
                // Older than any listed row: the link route opens it and
                // refreshes the list, as a job link does.
                appState.openAppLink(.session(id: row.openID))
            }
        } label: {
            V2ContentMatchRow(
                title: row.title,
                time: contentMatchTime(row),
                snippet: row.hit.snippet,
                starter: row.session.flatMap { appState.guestStarterLine(for: $0) } ?? appState.guestStarterLine(for: row.hit),
                isUnread: row.session.map { appState.isSessionUnread($0) } ?? false,
                isStarred: row.session.map { appState.isSessionStarred($0) } ?? false,
                isDone: row.session.map { appState.isSessionDone($0) } ?? false,
                selection: .chat(
                    isActive: row.openID == appState.activeSessionId && row.hit.profile == nil && row.hit.dashboardID == nil
                        && !(row.session.map(appState.isOtherProfileRow) ?? false),
                    beside: openBeside
                )
            )
        }
        .buttonStyle(.plain)
        if let session = row.session {
            button
                .onAppear { appState.warmSavedCopy(of: session) }
                .accessibilityHint(AppLocalization.string("Swipe or touch and hold for conversation actions."))
                .v2ListRow()
                .sessionActions(
                    appState: appState,
                    session: session,
                    nest: nil,
                    // Another combined dashboard's chat: its row's actions.
                    onRename: { sessionPendingRename = session },
                    onDelete: { sessionPendingDeletion = session }
                )
        } else {
            button.v2ListRow()
        }
    }

    /// A match's time, led in All by the other profile it was found in.
    private func contentMatchTime(_ row: SessionContentSearchRow) -> String {
        let time = row.session?.updatedLabel ?? ""
        // Another combined dashboard's match, listed or not: its dashboard's
        // name and its bot's, so it never reads as this one's. Named by that
        // dashboard's own roster like its Bots screen (key planner, title Riri).
        if let far = row.session?.combinedDashboardID ?? row.hit.dashboardID {
            let profile = row.session?.profile ?? row.hit.profile
            let place = [appState.combinedDashboardBadge(far)?.name, profile.map { appState.farBotName($0, on: far) }]
                .compactMap { $0 }.joined(separator: " · ")
            return [place, time].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let owner = row.session.map { appState.isOtherProfileRow($0) ? appState.rowProfile($0) : nil } ?? row.hit.profile
        guard let owner, !AppState.profilesMatch(owner, appState.activeProfile) else { return time }
        let name = appState.profileDisplayName(owner)
        return time.isEmpty ? name : "\(name) · \(time)"
    }

    /// "Search Home" names the profile the list belongs to.
    private var searchPrompt: String {
        if showingProjects { return AppLocalization.string("Search projects", table: .chat) }
        if appState.isAllProfilesChatsOn { return AppLocalization.string("Search all profiles", table: .chat) }
        let name = appState.profileDisplayName(appState.activeProfile)
        return AppLocalization.string("Search \(name)", table: .chat)
    }

    /// The 40 pt glass search capsule, with the active filters as one
    /// removable gold chip inside it ("Unread · Chat"). While typing, Cancel
    /// beside it clears the search and puts the keyboard away; Search on
    /// the keyboard or a scroll puts it away and keeps the search.
    private var searchField: some View {
        HStack(spacing: 10) {
            searchCapsule(minHeight: 40)
            if searchFocused {
                Button(AppLocalization.string("Cancel")) {
                    searchText = ""
                    searchFocused = false
                }
                .scaledFont(.subheadline.weight(.medium))
                .foregroundStyle(Color.conduitAccent)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: searchFocused)
    }

    private func searchCapsule(minHeight: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if narrowsList {
                Button {
                    // The chip names hidden projects too, so it clears them.
                    if shownHiddenProjectCount > 0 { setHiddenProjects([]) }
                    if shownHiddenSourceCount > 0 { setHiddenSources([]) }
                    select(.empty)
                } label: {
                    HStack(spacing: 4) {
                        Text(selectionTitles(separator: " · "))
                            .scaledFont(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "xmark")
                            .scaledFont(.caption2.weight(.bold))
                    }
                    .foregroundStyle(Color.black.opacity(0.85))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.conduitAccent, in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(AppLocalization.string("Remove filter \(spokenSelection)", table: .chat))
                .transition(.scale(scale: 0.6, anchor: .leading).combined(with: .opacity))
            }
            TextField(searchPrompt, text: $searchText)
                .textFieldStyle(.plain)
                .scaledFont(.subheadline)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear search"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: minHeight)
        .conduitGlassSurface(cornerRadius: minHeight / 2)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: selection)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: hiddenProjectCount)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: hiddenSources)
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
    }

    // MARK: - Nested rows

    /// Stored as "profile<TAB>nestKey" lines: nest keys are session ids,
    /// which another profile can reuse.
    private var expansionPrefix: String { appState.activeProfile + "\t" }

    private var expandedNestIDs: Set<String> {
        expansionCache.ids(in: expandedNestsRaw, prefix: expansionPrefix)
    }

    private func setExpanded(_ key: String, _ expanded: Bool) {
        let prefix = expansionPrefix
        let all = expandedNestsRaw.split(separator: "\n").map(String.init)
        var own = Set(all.filter { $0.hasPrefix(prefix) })
        let others = all.filter { !$0.hasPrefix(prefix) }
        let line = prefix + key
        if expanded { own.insert(line) } else { own.remove(line) }
        // Bounded per profile so years of expansions don't grow the default
        // forever, and one profile never evicts another's.
        expandedNestsRaw = (others + own.sorted().suffix(200)).joined(separator: "\n")
    }

    /// One List row per item, so the List builds only the rows on screen.
    /// `movesPinned`: the section's pinned chats move by dragging, a hold
    /// then a move (issue 1354); a hold that stays still opens the menu,
    /// and a swipe starts before either.
    private func listRows(_ items: [V2ChatsListItem], movesPinned: Bool = false, namesCategories: Bool = false) -> some View {
        // Read once, not once per row. A search or a filter looks through
        // project chats whatever the setting, so it names them too.
        let namesProjects = isSearching || !selection.isEmpty || projectChats != .hidden
        let pinned: [Bool] = movesPinned ? items.map { item in
            guard case .session(let node) = item.kind else { return false }
            return appState.isSessionPinned(node.session)
        } : []
        let movable: [Bool] = zip(items, pinned).map { item, isPinned in
            guard isPinned, case .session(let node) = item.kind else { return false }
            return !appState.isSavedChatRow(node.session)
        }
        let movableIDs = Set(zip(items, movable).compactMap { item, canMove in canMove ? item.id : nil })
        // Counted among every pinned chat shown, so one that can't move
        // keeps its place.
        let shown = zip(items, pinned).compactMap { item, isPinned -> SessionSummary? in
            guard isPinned, case .session(let node) = item.kind else { return nil }
            return node.session
        }
        let move: ((IndexSet, Int) -> Void)? = movableIDs.count > 1 ? { source, destination in
            guard source.allSatisfy({ movable.indices.contains($0) && movable[$0] }),
                  let offsets = PinnedChatOrder.movableOffsets(fromOffsets: source, toOffset: destination, movable: pinned) else { return }
            appState.movePinnedChats(shown, fromOffsets: offsets.source, toOffset: offsets.destination)
        } : nil
        // A nest's expander slides by the section toggle rule, counting
        // the rows it opens or closes: every descendant (issue 1583).
        var nestRows: [String: Int] = [:]
        for item in items {
            if case .nest(let node, let key, _) = item.kind {
                nestRows[key] = node.sessionsInNest.count - 1
            }
        }
        let toggleNest: (String, Bool) -> Void = { key, expanded in
            withSectionToggleAnimation(rows: nestRows[key] ?? .max) {
                setExpanded(key, expanded)
            }
        }
        return ForEach(items) { item in
            V2ChatsRow(
                item: item,
                projectTitle: rowProjectTitle(item, namesProjects: namesProjects, namesCategories: namesCategories),
                profileBadge: profileBadge(for:),
                onRename: { sessionPendingRename = $0 },
                onDelete: { sessionPendingDeletion = $0 },
                onReorderPinned: { session in
                    if appState.isAllProfilesChatsOn && !appState.allProfilesGroupsByProfile {
                        pinnedOrderTarget = PinnedChatsOrderTarget(scope: .combined)
                    } else if let far = appState.combinedChatDashboard(session) {
                        pinnedOrderTarget = PinnedChatsOrderTarget(scope: .farProfile(dashboardID: far, profile: session.profile ?? "default"))
                    } else {
                        pinnedOrderTarget = PinnedChatsOrderTarget(profile: appState.rowProfile(session))
                    }
                },
                setExpanded: toggleNest
            )
            .moveDisabled(!movableIDs.contains(item.id))
        }
        .onMove(perform: move)
    }

    /// Pinned chats move by dragging while the list shows all of them: not
    /// during a search or under a filter, whose rows are a lookup.
    private var dragsPinned: Bool {
        !isSearching && (showingProjects || selection.isEmpty)
    }

    /// "3 jobs · 1 running · 1 to approve": the count names jobs when every
    /// child is one, else sessions.
    static func nestSummary(
        _ node: SessionNesting.Node,
        category: (SessionSummary) -> SessionSource,
        liveStatus: (SessionSummary) -> SessionLiveStatus?
    ) -> String {
        let descendants = node.sessionsInNest.filter { $0.id != node.session.id }
        let count = descendants.count
        let allJobs = !descendants.isEmpty && descendants.allSatisfy { category($0) == .voiceJob }
        var parts = [allJobs
            ? AppLocalization.string("\(count) jobs", table: .chat)
            : AppLocalization.string("\(count) sessions")]
        let runningCount = descendants.filter { liveStatus($0) == .working }.count
        if runningCount > 0 { parts.append(AppLocalization.string("\(runningCount) running")) }
        let approvalCount = descendants.filter { liveStatus($0) == .needsInput }.count
        if approvalCount > 0 { parts.append(AppLocalization.string("\(approvalCount) to approve", table: .chat)) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Reveal

    /// Expands the parents of the open conversation so returning to the
    /// list shows its row (the drawer's NestRevealLatch rules).
    private func revealActiveNestAncestors() {
        let displayed = displayedSessions
        let sections = nestedSections(displayed)
        let nest = SessionNesting.ancestorKeys(of: appState.activeSessionId ?? "", in: sections.pinned + sections.recent, key: disclosureID)
        guard let toExpand = revealLatch.reveal(
            active: appState.activeSessionId,
            ancestors: nest.keys,
            listHasRows: !displayed.isEmpty,
            rowIsListed: nest.rowIsListed,
            hiddenAncestors: nest.keys.subtracting(expandedNestIDs)
        ) else { return }
        // A reveal isn't a tap on the expander: it lands at once (issue 1583).
        withSectionToggleAnimation(rows: .max) {
            for key in toExpand { setExpanded(key, true) }
        }
    }

    // MARK: - Projects

    /// Projects listing one project and nothing else to pick (Home alone,
    /// usually): the page Projects opens by itself, so the list isn't a
    /// tap on its only row each time (Michel, 2026-12-21). Back from it,
    /// the list stays, with New Project in its heading.
    private var onlyProject: ProjectSummary? {
        guard showingProjects, !isSearching, appState.isConnected else { return nil }
        let all = appState.isAllProfilesChatsOn
        return V2OnlyProjectOpening.project(
            in: shownProjects,
            loading: all ? appState.allProfilesProjectsLoading : appState.projectsLoading,
            readFromHermes: appState.shownProjectsReadFromHermes
        )
    }

    /// Whose Projects the only project was opened for, so a pop back to
    /// the list leaves it there until Projects shows again or lists
    /// another dashboard's or profile's projects.
    private var onlyProjectScope: String {
        "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.activeProfile)|\(appState.isAllProfilesChatsOn)"
    }

    /// The iPhone in one column: the only layout where it opens by itself.
    private var onlyProjectOnPhoneUnsplit: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !shell.isSplit
    }

    /// A profile switch under way, picked on the strip or in AppState, or
    /// Projects switching to a far profile Chats was narrowed to (#5175).
    private var onlyProjectSwitching: Bool {
        appState.isProfileSwitching
            || shell.isPickingProfile
            || (appState.chatsFarProfileInEffect != nil && !appState.isVoiceCallInProgress)
    }

    private var displayedProjects: [ProjectSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let projects = shownProjects
        guard !query.isEmpty else { return projects }
        return projects.filter { project in
            project.title.matchesChatSearch(query)
                || appState.shownPreviews(of: project).contains { $0.title.matchesChatSearch(query) }
        }
    }

    private var projectsList: some View {
        let pinned = appState.arrangePinned(SidebarPinnedSessions.forProjectsView(
            sourceRows(nil),
            query: searchText,
            isPinned: appState.isSessionPinned,
            matches: sessionMatches
        ), session: { $0 })
        let unreadProjects = appState.projectsWithUnread(in: shownProjects)
        return List {
            if barStacked == false {
                searchField
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
            }

            if !pinned.isEmpty {
                Section {
                    if !isCollapsed(.pinned) {
                        listRows(pinned.map { V2ChatsListItem.leaf($0, id: rowID($0)) }, movesPinned: dragsPinned)
                    }
                } header: {
                    pinnedHeader(pinned, rows: pinned.count)
                }
            }

            // Before the gateway connects the list hasn't loaded yet, which
            // isn't "no projects".
            // Under All, until every listed profile's read settles.
            let loading = appState.isAllProfilesChatsOn ? appState.allProfilesProjectsLoading : appState.projectsLoading
            let loadFailed = appState.isAllProfilesChatsOn ? appState.allProfilesProjectsLoadFailed : appState.projectsLoadFailed
            if (loading || !appState.isConnected) && displayedProjects.isEmpty && !isSearching {
                ProgressView(AppLocalization.string("Loading projects…"))
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if displayedProjects.isEmpty && !isSearching && loadFailed {
                ContentUnavailableView {
                    Label(AppLocalization.string("Couldn’t Load Projects", table: .chat), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(AppLocalization.string("Hermes didn’t answer. Pull down or try again.", table: .chat))
                } actions: {
                    Button(AppLocalization.string("Try Again")) {
                        Task { await refreshShownProjects() }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if displayedProjects.isEmpty && !(isSearching && !pinned.isEmpty) {
                ContentUnavailableView {
                    Label(isSearching ? AppLocalization.string("No Matching Projects", table: .chat) : AppLocalization.string("No Projects", table: .chat),
                          systemImage: "folder")
                } description: {
                    Text(!isSearching
                        ? AppLocalization.string("Projects you make here or in Hermes Desktop show here.", table: .chat)
                        : AppLocalization.string("Try a different search.", table: .chat))
                } actions: {
                    if !isSearching {
                        Button(AppLocalization.string("New Project")) {
                            Haptics.selection()
                            showProjectCreator = true
                        }
                        .disabled(!canCreateProject)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if !displayedProjects.isEmpty {
                let shown = displayedProjects
                Section {
                    ForEach(shown, id: \.listID) { project in
                        projectRow(project, isUnread: unreadProjects.contains(project.listID), shown: shown)
                            // Home leads every order; a search's rows are a lookup.
                            .moveDisabled(project.isHome || isSearching)
                    }
                    .onMove(perform: isSearching ? nil : { source, destination in
                        moveProjects(shown, fromOffsets: source, toOffset: destination)
                    })
                } header: {
                    projectsHeader
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Scrolling the list puts the keyboard away; the search stays.
        .scrollDismissesKeyboard(.immediately)
        .environment(\.defaultMinListRowHeight, 1)
        // Pinned chats glide when their order changes, as in Chats, under
        // the ids their rows draw with (profile-scoped under All, issue 3894),
        // and land at once while the list's rows keep changing (issue 4081).
        .modifier(V2ReorderSettleHold(
            order: pinned.map(rowID),
            reduceMotion: reduceMotion,
            holds: listMoving || isSearching
        ))
        .v2HoldsUpdatesWhileScrolling(updates)
        .modifier(V2SectionListRecovery(moving: $listMoving, generation: $listGeneration))
        .id(listGeneration)
        .refreshable {
            await refreshShownProjects()
        }
    }

    /// Under All, Projects lists every profile All lists (desktop issue
    /// 1165); otherwise the profile in use's.
    /// In the order the heading's sort button picks (ProjectOrder).
    private var shownProjects: [ProjectSummary] {
        appState.arrangedProjects(appState.isAllProfilesChatsOn ? appState.allProfilesProjectListing : appState.projects)
    }

    /// What Projects lists from: the profiles All lists, while All is on.
    private var projectsProfilesKey: String {
        appState.isAllProfilesChatsOn ? appState.allProfilesIncluded.joined(separator: "\u{1F}") : ""
    }

    private func refreshShownProjects() async {
        if appState.isAllProfilesChatsOn {
            await appState.refreshAllProfilesProjects()
        } else {
            await appState.refreshProjects()
        }
    }

    /// Projects shown from the saved list say nothing yet about whether
    /// this Hermes takes new ones.
    private var canCreateProject: Bool {
        appState.supportsProjects && !appState.projectsSeededFromSavedList
    }

    /// The Projects heading, with New Project at its end (issue 1661): the
    /// project goes to the profile whose projects this lists.
    private var projectsHeader: some View {
        HStack(spacing: 0) {
            sectionHeader(AppLocalization.string("Projects"))
            projectSortMenu
            // Bots Home's glass +, as New Group Chat's heading has it.
            V2AddButton(title: AppLocalization.string("New Project")) {
                Haptics.selection()
                showProjectCreator = true
            }
            .disabled(!canCreateProject)
            .padding(.trailing, 16)
            .padding(.vertical, 4)
        }
        .listRowInsets(EdgeInsets())
    }

    /// Recent, Name or Custom (Reinhard's request, Eric 2026-12-05): a
    /// menu in place rather than a Settings row. A drag or Move Earlier or
    /// Later picks Custom too.
    private var projectSortMenu: some View {
        Menu {
            Picker(AppLocalization.string("Sort Projects", table: .chat), selection: Binding(
                get: { appState.projectOrder.sort },
                set: { sort in
                    Haptics.selection()
                    withAnimation(reduceMotion ? nil : .snappy) { appState.setProjectSort(sort) }
                }
            )) {
                ForEach(ProjectSort.allCases) { sort in
                    Text(sort.title).tag(sort)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(AppLocalization.string("Sort Projects", table: .chat)))
        .accessibilityValue(Text(appState.projectOrder.sort.title))
        .macTooltip(AppLocalization.string("Sort Projects", table: .chat))
        .padding(.trailing, 4)
    }

    /// A project dragged in place: the List's offsets count Home, which leads.
    private func moveProjects(_ shown: [ProjectSummary], fromOffsets source: IndexSet, toOffset destination: Int) {
        let homes = shown.prefix { $0.isHome }.count
        let offsets = IndexSet(source.compactMap { $0 >= homes ? $0 - homes : nil })
        guard offsets.count == source.count, !offsets.isEmpty else { return }
        Haptics.selection()
        appState.moveProjects(fromOffsets: offsets, toOffset: max(0, destination - homes), shown: shown)
    }

    private func moveProject(_ project: ProjectSummary, by step: Int, shown: [ProjectSummary]) {
        Haptics.selection()
        withAnimation(reduceMotion ? nil : .snappy) { appState.moveProject(project, by: step, shown: shown) }
    }

    @ViewBuilder
    private func projectMoveActions(_ project: ProjectSummary, shown: [ProjectSummary]) -> some View {
        if !isSearching, ProjectOrder.canMove(project, by: -1, shown: shown) {
            Button {
                moveProject(project, by: -1, shown: shown)
            } label: {
                Label(AppLocalization.string("Move Earlier"), systemImage: "arrow.up")
            }
        }
        if !isSearching, ProjectOrder.canMove(project, by: 1, shown: shown) {
            Button {
                moveProject(project, by: 1, shown: shown)
            } label: {
                Label(AppLocalization.string("Move Later"), systemImage: "arrow.down")
            }
        }
    }

    private func projectRow(_ project: ProjectSummary, isUnread: Bool, shown: [ProjectSummary]) -> some View {
        NavigationLink(value: V2Route.project(project)) {
            V2ProjectRow(project: project, chatCount: appState.shownChatCount(of: project), runningCount: runningCount(project), isUnread: isUnread,
                         profiles: appState.isAllProfilesChatsOn ? project.listedProfiles : nil)
        }
        .accessibilityHint(appState.isProjectEditable(project)
            ? AppLocalization.string("Opens the conversations in this project. Swipe or touch and hold to rename or delete it.", table: .chat)
            : AppLocalization.string("Opens the conversations in this project.", table: .chat))
        .contextMenu {
            projectMoveActions(project, shown: shown)
            if appState.isProjectEditable(project) {
                projectActions(project)
            }
        }
        .accessibilityActions {
            projectMoveActions(project, shown: shown)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if appState.isProjectEditable(project) {
                // Not a destructive role: that removes the row before the
                // confirmation is answered, and on a Mac it can blank the list (#1364).
                Button {
                    Haptics.warning()
                    projectPendingDeletion = project
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
                .disabled(appState.isProjectMutationInFlight)
                Button {
                    Haptics.selection()
                    Task { @MainActor in projectPendingRename = project }
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }
                .tint(.conduitAccent)
                .disabled(appState.isProjectMutationInFlight)
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .overlay(alignment: .bottom) { V2RowDivider(leadingInset: 60) }
    }

    @ViewBuilder
    private func projectActions(_ project: ProjectSummary) -> some View {
        Button {
            Haptics.selection()
            Task { @MainActor in projectPendingRename = project }
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        .disabled(appState.isProjectMutationInFlight)
        Button(role: .destructive) {
            Haptics.warning()
            projectPendingDeletion = project
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(appState.isProjectMutationInFlight)
    }

    /// Running conversations among the ones the project tree lists.
    private func runningCount(_ project: ProjectSummary) -> Int {
        appState.shownPreviews(of: project).filter { appState.sessionLiveStatus($0) == .working }.count
    }
}

// MARK: - List rows

/// Choose one representative per scoped conversation across the entire catalog.
struct V2ChatRowIdentities {
    private struct Segment: Hashable {
        let scope: String
        let durable: String
    }

    private var olderSegments: Set<Segment> = []
    private var ambiguousSegments: Set<Segment> = []
    private var olderRuntimeIDs: Set<String> = []
    private var retainedRoots: [String: SessionSummary] = [:]

    private static func conversation(_ session: SessionSummary) -> String {
        let root = session.lineageRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.flatMap { $0.isEmpty ? nil : $0 } ?? session.durableKey
    }

    static func base(_ session: SessionSummary) -> String {
        let key = conversation(session)
        return key.hasPrefix("#") || key.hasPrefix("nest:") ? "#" + key : key
    }

    init(_ catalog: [SessionSummary], scope: (SessionSummary) -> String) {
        var representatives: [String: SessionSummary] = [:]
        var runtimeBySegment: [Segment: String] = [:]
        for row in catalog {
            let prefix = scope(row)
            let segment = Segment(scope: prefix, durable: row.durableKey)
            if let runtime = runtimeBySegment.updateValue(row.id, forKey: segment), runtime != row.id {
                ambiguousSegments.insert(segment)
            }
            let key = prefix + Self.base(row)
            guard let other = representatives[key] else {
                representatives[key] = row
                continue
            }
            guard other.id != row.id else { continue }
            func preference(_ session: SessionSummary) -> (Int, TimeInterval, String, String) {
                let isRoot = session.durableKey == Self.conversation(session) || session.id == Self.conversation(session)
                return (isRoot ? 0 : 1, session.lastActivityAt ?? -.infinity, session.durableKey, session.id)
            }
            let older: SessionSummary
            if preference(row) > preference(other) {
                older = other
                representatives[key] = row
            } else {
                older = row
            }
            if older.durableKey == Self.conversation(older) || older.id == Self.conversation(older) {
                if let existing = retainedRoots[key] {
                    if preference(older) > preference(existing) { retainedRoots[key] = older }
                } else {
                    retainedRoots[key] = older
                }
            }
            olderSegments.insert(Segment(scope: prefix, durable: older.durableKey))
            olderRuntimeIDs.insert(prefix + older.id)
        }
    }

    func id(_ session: SessionSummary, scope: String) -> String {
        let segment = Segment(scope: scope, durable: session.durableKey)
        if ambiguousSegments.contains(segment) {
            return olderRuntimeIDs.contains(scope + session.id) ? scope + "#runtime:" + session.id : scope + Self.base(session)
        }
        return scope + (olderSegments.contains(segment) ? "#segment:" + session.durableKey : Self.base(session))
    }

    /// The disclosure a row's own nest is saved under. The row the base
    /// key names keeps the conversation's key whether or not the retained
    /// root is listed: its jobs hang off it either way, so a root that
    /// comes or goes must not collapse it. A root listed beside it gets a
    /// key of its own, off the segment's durable id so a runtime-id
    /// rotation keeps it, and the two nests open apart when both own jobs.
    func disclosureID(_ session: SessionSummary, scope: String) -> String {
        let key = scope + Self.base(session)
        let row = id(session, scope: scope)
        guard let root = retainedRoots[key], session.id == root.id else { return row }
        return key + "#root:" + session.durableKey
    }
}

/// One row of the Chats list. A nest used to be one block of a varying
/// number of rows (the row, its "3 jobs" line, its open children), so on
/// every redraw the List built every row of the list just to count them.
/// With one List row per item it builds only the rows on screen.
struct V2ChatsListItem: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A conversation at the top of its nest, or on its own.
        case session(SessionNesting.Node)
        /// The "3 jobs · 1 running" line under a parent: its expander.
        case nest(SessionNesting.Node, key: String, isExpanded: Bool)
        /// An open nest's descendant, on the parent's thread line. The
        /// last one draws the hairline that closes the nest.
        case child(SessionSummary, depth: Int, parentTitle: String, isLast: Bool)
    }

    let id: String
    let kind: Kind

    /// A row with nothing nested under it (the pinned chats over Projects).
    static func leaf(_ session: SessionSummary, id: String? = nil) -> V2ChatsListItem {
        V2ChatsListItem(id: id ?? V2ChatRowIdentities.base(session), kind: .session(SessionNesting.Node(session: session, children: [])))
    }

    /// The rows of `nodes` in list order: each node, its "3 jobs" line
    /// when it has children, and, when `expanded` holds its nest key, its
    /// descendants depth first. A conversation's row keeps its id whether
    /// it sits at the top or in a nest, so moving between them is a move.
    /// The ids of `groups`' rows, group after group, each as `items`
    /// lists it: the value the list's reorder motion watches.
    static func order(
        _ groups: [[SessionNesting.Node]],
        expanded: Set<String>,
        rowID: (SessionSummary) -> String = V2ChatRowIdentities.base,
        disclosureID: ((SessionSummary) -> String)? = nil
    ) -> [String] {
        groups.flatMap { items($0, expanded: expanded, rowID: rowID, disclosureID: disclosureID) }.map(\.id)
    }

    static func items(
        _ nodes: [SessionNesting.Node],
        expanded: Set<String>,
        rowID: (SessionSummary) -> String = V2ChatRowIdentities.base,
        disclosureID: ((SessionSummary) -> String)? = nil
    ) -> [V2ChatsListItem] {
        var items: [V2ChatsListItem] = []
        for node in nodes {
            items.append(V2ChatsListItem(id: rowID(node.session), kind: .session(node)))
            guard !node.children.isEmpty else { continue }
            let key = disclosureID?(node.session) ?? rowID(node.session)
            let isExpanded = expanded.contains(key)
            items.append(V2ChatsListItem(id: "nest:" + key, kind: .nest(node, key: key, isExpanded: isExpanded)))
            guard isExpanded else { continue }
            let descendants = descendants(of: node.children, depth: 0)
            for (index, entry) in descendants.enumerated() {
                items.append(V2ChatsListItem(
                    id: rowID(entry.session),
                    kind: .child(
                        entry.session,
                        depth: entry.depth,
                        parentTitle: node.session.title,
                        isLast: index == descendants.count - 1
                    )
                ))
            }
        }
        return items
    }

    private static func descendants(of nodes: [SessionNesting.Node], depth: Int) -> [(session: SessionSummary, depth: Int)] {
        nodes.flatMap { node in
            [(session: node.session, depth: depth)] + descendants(of: node.children, depth: depth + 1)
        }
    }
}

/// A Chats list row: its list traits (clear background, hidden separator,
/// insets, its own hairline) and its swipe and menu actions, around the
/// row's content, which compares on what it shows (`V2ChatsRowContent`).
struct V2ChatsRow: View {
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    let item: V2ChatsListItem
    /// The project a listed project chat sits in, named before its preview.
    let projectTitle: String?
    /// All: the picture of the profile a row belongs to.
    let profileBadge: (SessionSummary) -> V2ProfileBadge?
    let onRename: (SessionSummary) -> Void
    let onDelete: (SessionSummary) -> Void
    /// Opens Reorder pinned chats from a pinned row's menu.
    let onReorderPinned: (SessionSummary) -> Void
    /// Opens or closes the nest with this key.
    let setExpanded: (String, Bool) -> Void

    init(
        item: V2ChatsListItem,
        projectTitle: String?,
        profileBadge: @escaping (SessionSummary) -> V2ProfileBadge?,
        onRename: @escaping (SessionSummary) -> Void,
        onDelete: @escaping (SessionSummary) -> Void,
        onReorderPinned: @escaping (SessionSummary) -> Void,
        setExpanded: @escaping (String, Bool) -> Void
    ) {
        self.item = item
        self.projectTitle = projectTitle
        self.profileBadge = profileBadge
        self.onRename = onRename
        self.onDelete = onDelete
        self.onReorderPinned = onReorderPinned
        self.setExpanded = setExpanded
    }

    /// The list re-runs its body as a chat is pushed over it or popped off
    /// it (the shell's covered flag), with new closures each time. Drawn as
    /// the pop's finger lifted, every row's content held its first frame
    /// (iPhone 16 Pro Max, 2026-11-15), so the content sits behind
    /// `.equatable()`. The list traits and actions stay out here, on the
    /// row itself: inside an `EquatableView` they never reached the List,
    /// and the rows drew black with system insets.
    var body: some View {
        let content = V2ChatsRowContent(item: item, projectTitle: projectTitle, profileBadge: profileBadge, setExpanded: setExpanded)
            .equatable()
        switch item.kind {
        case .session(let node):
            let session = node.session
            content
                .v2ListRow(divider: node.children.isEmpty, dividerInset: V2SessionRow.iconTextInset)
                .sessionActions(
                    appState: appState,
                    session: session,
                    // Worked out when an action shows, not on every re-run
                    // of the list (2 ms a pop at finger lift).
                    nest: SessionNesting.readToggleInputs(
                        for: node,
                        aggregateIsUnread: SessionNesting.signals(
                            node,
                            isUnread: appState.isSessionUnread,
                            liveStatus: appState.sessionLiveStatus
                        ).isUnread
                    ),
                    // Far rows carry their open chat's menu and this
                    // dashboard's swipes, run on their own dashboard.
                    isSavedRow: appState.isSavedChatRow(session),
                    onRename: { onRename(session) },
                    onDelete: { onDelete(session) },
                    onReorderPinned: { onReorderPinned(session) }
                )
        case .nest(_, _, let isExpanded):
            content
                .v2ListRow(divider: !isExpanded, dividerInset: V2SessionRow.iconTextInset)
        case .child(let session, _, _, let isLast):
            content
                .v2ListRow(divider: isLast, dividerInset: V2SessionRow.iconTextInset)
                .sessionActions(
                    appState: appState,
                    session: session,
                    nest: nil,
                    isSavedRow: appState.isSavedChatRow(session),
                    onRename: { onRename(session) },
                    onDelete: { onDelete(session) }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// What a Chats row shows. Compared on its item and project title, it
/// redraws for those or a draw of the list's updates, which it observes
/// itself, never because the list re-ran. The closures write the list's
/// own state, the same storage whichever render made them.
struct V2ChatsRowContent: View, Equatable {
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2OpenBeside) private var openBeside
    let item: V2ChatsListItem
    let projectTitle: String?
    let profileBadge: (SessionSummary) -> V2ProfileBadge?
    let setExpanded: (String, Bool) -> Void

    init(
        item: V2ChatsListItem,
        projectTitle: String?,
        profileBadge: @escaping (SessionSummary) -> V2ProfileBadge?,
        setExpanded: @escaping (String, Bool) -> Void
    ) {
        self.item = item
        self.projectTitle = projectTitle
        self.profileBadge = profileBadge
        self.setExpanded = setExpanded
    }

    nonisolated static func == (lhs: V2ChatsRowContent, rhs: V2ChatsRowContent) -> Bool {
        lhs.item == rhs.item && lhs.projectTitle == rhs.projectTitle
    }

    var body: some View {
        let _ = TranscriptPerf.note(.chatsListRowBody)
        switch item.kind {
        case .session(let node):
            sessionRow(node)
        case .nest(let node, let key, let isExpanded):
            nestDisclosure(node, key: key, isExpanded: isExpanded)
        case .child(let session, let depth, let parentTitle, _):
            childRow(session, depth: depth, parentTitle: parentTitle)
        }
    }

    /// A top-level row. Its dot speaks for the whole nest, so a closed
    /// nest never hides an unread reply.
    private func sessionRow(_ node: SessionNesting.Node) -> some View {
        let session = node.session
        let preview = appState.v2RowPreview(for: session)
        let hasChildren = !node.children.isEmpty
        let signals = SessionNesting.signals(
            node,
            isUnread: appState.isSessionUnread,
            liveStatus: appState.sessionLiveStatus
        )
        return Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            appState.openListedSession(session)
        } label: {
            V2SessionRow(
                title: session.title,
                time: session.updatedLabel,
                preview: V2ChatsView.searchPreview(preview, projectTitle: projectTitle),
                status: appState.v2RowStatus(for: session),
                isUnread: signals.isUnread,
                isStarred: appState.isSessionStarred(session),
                isDone: appState.isSessionDone(session),
                isMuted: appState.sessionMute(session) != nil,
                selection: selection(session),
                icon: appState.sessionCategory(for: session),
                hasNestBelow: hasChildren,
                profileBadge: profileBadge(session),
                dashboardBadge: appState.combinedChatBadge(session)
            )
        }
        .buttonStyle(.plain)
        // Its saved copy comes into memory as it shows, so a tap opens on it
        // without a read on the main thread.
        .onAppear { appState.warmSavedCopy(of: session) }
        .accessibilityHint({
            guard let far = session.combinedDashboardID else {
                return AppLocalization.string("Swipe or touch and hold for conversation actions.")
            }
            return appState.opensCombinedChatInPlace(session, in: far)
                ? AppLocalization.string("Opens the chat, without switching", table: .chat)
                : AppLocalization.string("Switches to that dashboard and opens the chat", table: .chat)
        }())
        .v2SelectedTrait(selection(session))
    }

    /// The parent's summary of what sits under it, and its expander.
    private func nestDisclosure(_ node: SessionNesting.Node, key: String, isExpanded: Bool) -> some View {
        let summary = V2ChatsView.nestSummary(
            node,
            category: appState.sessionCategory,
            liveStatus: appState.sessionLiveStatus
        )
        return Button {
            Haptics.light()
            setExpanded(key, !isExpanded)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.bold))
                    .conduitFixedGlyph()
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(summary)
                    .scaledFont(.footnote.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, V2SessionRow.iconTextInset)
            .padding(.bottom, 11)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
        .accessibilityLabel(Text(node.session.title) + Text(verbatim: ", ") + Text(summary))
        .accessibilityHint(SessionList.nestExpanderHint(isExpanded: isExpanded))
        .accessibilityValue(Text(AppLocalization.string(isExpanded ? "Expanded" : "Collapsed")))
    }

    /// An expanded child: one line on the parent's 1.5 pt thread line.
    private func childRow(_ session: SessionSummary, depth: Int, parentTitle: String) -> some View {
        let status = appState.v2RowStatus(for: session)
        let isUnread = appState.isSessionUnread(session)
        let isStarred = appState.isSessionStarred(session)
        let isDone = appState.isSessionDone(session)
        let isMuted = appState.sessionMute(session) != nil
        let rowSelection = selection(session, faintAlone: false)
        // Another combined dashboard's chat nested under its parent: badged,
        // and it only opens, as its own row does.
        let dashboardBadge = appState.combinedChatBadge(session)
        return Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            appState.openListedSession(session)
        } label: {
            HStack(spacing: 7) {
                Rectangle()
                    .fill(Color.primary.opacity(0.16))
                    .frame(width: 1.5)
                    .padding(.leading, 34 + CGFloat(min(depth, 3)) * 14)
                    .padding(.trailing, 6)
                V2StatusGlyph(status: status == .none ? .source(appState.sessionCategory(for: session)) : status)
                if let dashboardBadge {
                    CombinedDashboardBadge.Mark(badge: dashboardBadge, size: 14)
                        .accessibilityHidden(true)
                }
                Text(session.title)
                    .scaledFont(.subheadline.weight(isUnread ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .opacity(isDone ? 0.5 : 1)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .scaledFont(.caption2)
                        .foregroundStyle(Color.green)
                        .accessibilityHidden(true)
                }
                if isStarred {
                    Image(systemName: "star.fill")
                        .scaledFont(.caption2)
                        .foregroundStyle(Color.conduitAccent)
                        .accessibilityHidden(true)
                }
                if isMuted {
                    Image(systemName: "bell.slash.fill")
                        .scaledFont(.caption2)
                        .foregroundStyle(Color.primary.opacity(0.45))
                        .accessibilityHidden(true)
                }
                Text(status.actionWord ?? session.updatedLabel)
                    .scaledFont(.footnote)
                    .foregroundStyle(status.actionWord == nil ? Color.primary.opacity(0.45) : status.color)
                    .lineLimit(1)
            }
            .padding(.trailing, 16)
            .frame(minHeight: 36)
            .v2RowSelection(rowSelection)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { appState.warmSavedCopy(of: session) }
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(session.title))
        .accessibilityValue(Text([
            AppLocalization.string("From \(parentTitle)"),
            dashboardBadge?.name,
            isUnread ? AppLocalization.string("Unread") : nil,
            isStarred ? AppLocalization.string("Starred", table: .chat) : nil,
            isDone ? AppLocalization.string("Done") : nil,
            isMuted ? AppLocalization.string("Notifications muted", table: .chat) : nil,
            status.accessibilityWord,
            session.updatedLabel
        ].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityHint({
            guard dashboardBadge != nil, let far = session.combinedDashboardID else {
                return AppLocalization.string("Swipe or touch and hold for conversation actions.")
            }
            return appState.opensCombinedChatInPlace(session, in: far)
                ? AppLocalization.string("Opens the chat, without switching", table: .chat)
                : AppLocalization.string("Switches to that dashboard and opens the chat", table: .chat)
        }())
        .accessibilityAddTraits(.isButton)
        .v2SelectedTrait(rowSelection)
    }

    /// The open chat's mark: a phone's faint shade, or beside the chat on a
    /// split window the highlight. Another profile's row in All is never
    /// the open chat, whatever its id.
    private func selection(_ session: SessionSummary, faintAlone: Bool = true) -> V2RowSelection {
        .chat(
            isActive: appState.isOpenChatRow(session),
            beside: openBeside,
            faintAlone: faintAlone
        )
    }
}

// MARK: - Row actions

extension View {
    /// The conversation actions every V2 session row carries: the context
    /// menu (Rename, Pin, Star, Read, Move to Project, Archive, Delete) and the
    /// drawer's swipes. A saved row (the list as it showed last time, up
    /// while Conduit connects) takes none: they would act on a list Hermes
    /// hasn't sent yet.
    func sessionActions(
        appState: AppState,
        session: SessionSummary,
        nest: @autoclosure @escaping () -> NestReadToggle?,
        excludingProjectID: String? = nil,
        isSavedRow: Bool = false,
        onRename: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onChanged: @escaping () -> Void = {},
        onReorderPinned: (() -> Void)? = nil
    ) -> some View {
        modifier(V2SessionActions(
            appState: appState,
            session: session,
            nest: nest,
            excludingProjectID: excludingProjectID,
            isSavedRow: isSavedRow,
            onRename: onRename,
            onDelete: onDelete,
            onChanged: onChanged,
            onReorderPinned: onReorderPinned
        ))
    }
}

/// The row's actions. Its body runs with every row each time the list
/// re-runs (a chat pushed or popped over it), so it only places the
/// menu and the swipes: what they say (Pin or Unpin, the localized
/// labels, the nest's read state) is worked out in their own views,
/// which draw when the menu or a swipe shows (6 ms a pop at finger lift
/// on an iPhone 16 Pro Max, 2026-11-15).
private struct V2SessionActions: ViewModifier {
    /// Not followed here: the row redraws its actions, so a Chats row
    /// under a pushed chat waits with its list.
    let appState: AppState
    let session: SessionSummary
    let nest: () -> NestReadToggle?
    let excludingProjectID: String?
    let isSavedRow: Bool
    let onRename: () -> Void
    let onDelete: () -> Void
    let onChanged: () -> Void
    let onReorderPinned: (() -> Void)?
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.v2BesideChatFits) private var besideChatFits

    func body(content: Content) -> some View {
        content
            .contextMenu {
                // Beside a chat in a window with the room: this one opens
                // and that one stays in a pane beside it (all-live stage 2).
                // Another profile's row in All opens with a switch, which
                // closes the pane: not offered there.
                if !appState.isSavedChatRow(session), besideChatFits, openBeside == .chat, appState.canOpenBeside(session) {
                    Button {
                        Haptics.selection()
                        appState.openBeside(session)
                    } label: {
                        Label(AppLocalization.string("Open Beside", table: .chat), systemImage: "rectangle.split.2x1")
                    }
                }
                // Another combined dashboard's row: the menu its open
                // chat's title has (SessionActionMenuItems' far items),
                // each running on that dashboard or keeping its own state.
                if !isSavedRow {
                    V2SessionMenuItems(
                        session: session,
                        excludingProjectID: excludingProjectID,
                        nest: nest,
                        onRename: onRename,
                        onDelete: onDelete,
                        onChanged: onChanged,
                        onReorderPinned: onReorderPinned
                    )
                }
            }
            // Far rows swipe as this dashboard's do: Pin, Star, Done and
            // the read toggle, Archive and Delete all run on (or keep the
            // state of) the row's own dashboard (Eric 2026-12-17 "remove
            // the remaining dashboard switches").
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if !isSavedRow {
                    V2SessionLeadingSwipes(appState: appState, session: session, nest: nest)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !isSavedRow {
                    V2SessionTrailingSwipes(appState: appState, session: session, onDelete: onDelete, onChanged: onChanged)
                }
            }
    }
}

/// The row's touch-and-hold menu, read when it opens.
private struct V2SessionMenuItems: View {
    let session: SessionSummary
    let excludingProjectID: String?
    let nest: () -> NestReadToggle?
    let onRename: () -> Void
    let onDelete: () -> Void
    let onChanged: () -> Void
    let onReorderPinned: (() -> Void)?

    var body: some View {
        SessionActionMenuItems(
            session: session,
            excludingProjectID: excludingProjectID,
            nest: nest(),
            onRename: onRename,
            onDelete: onDelete,
            onChanged: onChanged,
            onReorderPinned: onReorderPinned
        )
    }
}

/// Swiping right: Pin, Star, Done and the read toggle, each with its
/// short swipe label: iOS lays these out at their labels' full width and
/// never wraps or shrinks them, so four long labels run off the screen.
private struct V2SessionLeadingSwipes: View {
    let appState: AppState
    let session: SessionSummary
    let nest: () -> NestReadToggle?

    var body: some View {
        let pinned = appState.isSessionPinned(session)
        let starred = appState.isSessionStarred(session)
        Button {
            Haptics.light()
            appState.toggleSessionPinned(session)
        } label: {
            Label(
                pinned ? AppLocalization.string("Unpin (swipe)", table: .chat) : AppLocalization.string("Pin"),
                systemImage: pinned ? "pin.slash" : "pin"
            )
        }
        .tint(.conduitAccent)

        Button {
            Haptics.light()
            appState.toggleSessionStarred(session)
        } label: {
            Label(
                starred ? AppLocalization.string("Unstar (swipe)", table: .chat) : AppLocalization.string("Star (swipe)", table: .chat),
                systemImage: starred ? "star.slash" : "star"
            )
        }
        .tint(.yellow)

        if appState.canMarkSessionDone(session) {
            DoneToggleButton(session: session, inSwipe: true)
                .tint(.green)
        }

        ReadStateToggleButton(session: session, nest: nest(), inSwipe: true)
            .tint(.blue)
    }
}

/// Swiping left: Archive and Delete.
private struct V2SessionTrailingSwipes: View {
    let appState: AppState
    let session: SessionSummary
    let onDelete: () -> Void
    let onChanged: () -> Void

    var body: some View {
        let busy = appState.isSessionMutationInFlight
        Button {
            Task {
                let archived = await appState.archiveSession(session)
                Haptics.mutationCompleted(archived)
                if archived { onChanged() }
            }
        } label: {
            Label("Archive", systemImage: "archivebox")
        }
        .tint(.orange)
        .disabled(busy)

        // Not a destructive role: that removes the row before the
        // confirmation is answered, and on a Mac it can blank the list (#1364).
        Button {
            Haptics.warning()
            onDelete()
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .tint(.red)
        .disabled(busy)
    }
}

// MARK: - Project row

/// A project in the Projects view: colored folder tile, title, path in
/// monospace, conversation count, a running line, and "Discovered" for a
/// repo Hermes found on its own. The gold unread dot on the tile's corner
/// says a chat in it has a reply the user hasn't seen, apart from Running.
struct V2ProjectRow: View {
    let project: ProjectSummary
    /// Nil where it would count a Private guest's chats.
    let chatCount: Int?
    let runningCount: Int
    var isUnread = false
    /// Under All, the profiles that have the project, on a line of their own.
    var profiles: [String]? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            V2ProjectTile(project: project, size: 44)
                .overlay(alignment: .topTrailing) {
                    if isUnread {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 12, height: 12)
                            .offset(x: 3, y: -3)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(project.title)
                        .scaledFont(.body.weight(.semibold))
                        .lineLimit(1)
                    if project.isAuto {
                        Text("Discovered")
                            .scaledFont(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
                    }
                }
                if let path = project.primaryPath, !path.isEmpty {
                    Text(path)
                        .scaledFont(.footnote.monospaced())
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let profiles, !profiles.isEmpty {
                    V2ProjectProfilesLine(profiles: profiles)
                }
                if runningCount > 0 {
                    HStack(spacing: 5) {
                        V2StatusGlyph(status: .running)
                        Text("\(runningCount) running")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(V2SessionStatus.running.color)
                    }
                }
            }
            Spacer(minLength: 6)
            if let chatCount {
                Text(String(chatCount))
                    .scaledFont(.subheadline.monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.45))
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(accessibilityValue))
    }

    private var accessibilityValue: String {
        [
            isUnread ? AppLocalization.string("Unread") : nil,
            chatCount.map { count in AppLocalization.string("\(count) conversations") },
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }
}

/// Under All, the profiles a Projects row lists, below its name (desktop
/// issue 1165): one profile's picture and name, or several pictures and
/// their names.
struct V2ProjectProfilesLine: View {
    @EnvironmentObject private var appState: AppState
    @ScaledMetric(relativeTo: .footnote) private var avatarSize: CGFloat = 16
    let profiles: [String]

    var body: some View {
        let names = profiles.map { appState.profileDisplayName($0) }
        HStack(spacing: 5) {
            HStack(spacing: -4) {
                ForEach(Array(profiles.prefix(3).enumerated()), id: \.offset) { index, profile in
                    ProfileAvatarView(
                        profile: profile,
                        displayName: names[index],
                        url: appState.profileAvatarURL(for: profile),
                        size: avatarSize
                    )
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: ListFormatter.localizedString(byJoining: names))
                .scaledFont(.footnote)
                .foregroundStyle(Color.primary.opacity(0.58))
                .lineLimit(1)
        }
    }
}

/// A project's colored folder tile (Home gets a house).
struct V2ProjectTile: View {
    let project: ProjectSummary
    let size: CGFloat

    var color: Color { Self.color(for: project) }

    static func color(for project: ProjectSummary) -> Color {
        if let hex = project.colorHex?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty {
            return BotAvatarView.color(for: hex, name: project.title)
        }
        return project.isHome ? .conduitAccent : .orange
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        Image(systemName: project.isHome ? "house" : "folder")
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.16), in: shape)
            .overlay(shape.strokeBorder(color.opacity(0.35), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// The expanded nest keys of one profile, parsed from the stored lines only
/// when those lines or the profile change.
final class V2NestExpansionCache {
    private var raw: String?
    private var prefix: String?
    private var cached: Set<String> = []

    func ids(in raw: String, prefix: String) -> Set<String> {
        if raw == self.raw, prefix == self.prefix { return cached }
        self.raw = raw
        self.prefix = prefix
        cached = Set(raw.split(separator: "\n").compactMap { line in
            line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : nil
        })
        return cached
    }
}

/// The Sessions nest tree, kept between renders while the things it is
/// built from stand still. Its key is every input the tree reads: the rows
/// the list shows, the search and filter, which of those rows are pinned,
/// the voice tags and call links that decide a row's parent, the dashboard
/// and profile those tags are read for,
/// the person's pinned order and whether profiles are grouped. An equal
/// key is the same tree, so nothing outlives the state it was read from.
@MainActor
final class V2SessionsNestingCache {
    struct Key: Equatable {
        var rows: [SessionSummary]
        var query: String
        var flattens: Bool
        var pinnedIDs: Set<String>
        var tags: [String: [String: VoiceSessionTag]]
        var linksRevision: Int
        /// Voice tags are read by dashboard and profile, and profile names
        /// repeat across Hermes servers.
        var dashboard: UUID?
        var profile: String
        var profiles: [String]
        var order: PinnedChatOrder
        var groupsByProfile: Bool
        var combinedOrder: [String] = []
        var farOrders: [UUID: PinnedChatOrder] = [:]
    }

    private var key: Key?
    private var value: (pinned: [SessionNesting.Node], recent: [SessionNesting.Node])?

    func sections(
        for key: Key,
        build: () -> (pinned: [SessionNesting.Node], recent: [SessionNesting.Node])
    ) -> (pinned: [SessionNesting.Node], recent: [SessionNesting.Node]) {
        if key == self.key, let value { return value }
        let built = build()
        self.key = key
        self.value = built
        return built
    }
}

/// What one render of the Chats list works out from the catalog, shared
/// by the list, the filter menu and the menu's counts. Right after launch
/// the catalog publishes many times a second, and each render used to walk
/// it a dozen times (the menu alone once per filter). Emptied at the start
/// of every render, so nothing outlives the state it was read from.
@MainActor
final class V2ChatsRenderMemo {
    private var sources: [SessionSource?: [SessionSummary]] = [:]
    private var categories: [String: SessionSource] = [:]
    private var filtered: [String: [SessionSummary]] = [:]
    private var listed: (sessions: [SessionSummary], cron: [SessionSummary])?
    private var voiceCallChats: ((SessionSummary) -> Bool)?
    private var statusCounts: [String: [SessionStatusFilter: Int]] = [:]

    private var rowIdentities: V2ChatRowIdentities?

    func identities(_ make: () -> V2ChatRowIdentities) -> V2ChatRowIdentities {
        if let rowIdentities { return rowIdentities }
        let result = make()
        rowIdentities = result
        return result
    }

    func reset() {
        rowIdentities = nil
        listed = nil
        voiceCallChats = nil
        sources.removeAll(keepingCapacity: true)
        categories.removeAll(keepingCapacity: true)
        filtered.removeAll(keepingCapacity: true)
        statusCounts.removeAll(keepingCapacity: true)
    }

    /// Every status filter's count among a source's rows, by source.
    func statusCounts(_ source: String, _ make: () -> [SessionStatusFilter: Int]) -> [SessionStatusFilter: Int] {
        if let counts = statusCounts[source] { return counts }
        let counts = make()
        statusCounts[source] = counts
        return counts
    }

    func sourceRows(_ source: SessionSource?, _ make: () -> [SessionSummary]) -> [SessionSummary] {
        if let rows = sources[source] { return rows }
        let rows = make()
        sources[source] = rows
        return rows
    }

    func listed(_ make: () -> (sessions: [SessionSummary], cron: [SessionSummary])) -> (sessions: [SessionSummary], cron: [SessionSummary]) {
        if let listed { return listed }
        let made = make()
        listed = made
        return made
    }

    func voiceCallChats(_ make: () -> (SessionSummary) -> Bool) -> (SessionSummary) -> Bool {
        if let voiceCallChats { return voiceCallChats }
        let made = make()
        voiceCallChats = made
        return made
    }

    func category(_ key: String, _ make: () -> SessionSource) -> SessionSource {
        if let category = categories[key] { return category }
        let category = make()
        categories[key] = category
        return category
    }

    func filterRows(_ selection: String, searching: Bool, _ make: () -> [SessionSummary]) -> [SessionSummary] {
        let key = searching ? selection + "\u{1F}searching" : selection
        if let rows = filtered[key] { return rows }
        let rows = make()
        filtered[key] = rows
        return rows
    }
}

/// A failed connection's Repair Connection, at the top of the screens the
/// app opens on (Bots Home and Sessions) rather than only on a composer.
struct V2ConnectionRepairCard: View {
    @EnvironmentObject private var appState: AppState
    /// Each screen's own, for UI tests.
    let identifier: String
    /// Opens the repair, on the screen's own sheet: it outlives the card,
    /// which goes once the connection is back.
    let onRepair: (ConnectionRepairContext?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = appState.errorMessage, !error.isEmpty {
                Text(error)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                Haptics.light()
                onRepair(appState.beginConnectionRepair())
            } label: {
                Label("Repair Connection", systemImage: "wrench.and.screwdriver")
                    .scaledFont(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(.conduitAccent)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel("Repair Connection")
            .accessibilityHint("Test and fix the failed connection, then reconnect")
        }
        .padding(14)
        .settingsCard()
    }
}

/// Holds a list's reorder motion while its rows keep changing, so a host
/// that changes every few seconds lands them at once instead of animating
/// the whole list through every read (issue 4081). A change on a quiet list
/// still glides; because the burst is noticed in `onChange`, the change that
/// closes a pair still uses the previous decision, and the changes after it
/// land at once.
struct V2ReorderSettleHold<Order: Equatable>: ViewModifier {
    /// The ids of the rows the list draws, in order: what its reorder
    /// motion watches. A project page's lanes are groups of ids, so this
    /// is the same shape `reorderMotion` takes, not always a flat list.
    let order: Order
    let reduceMotion: Bool
    let holds: Bool
    @State private var clock = ChatListReorderSettleClock()
    /// Every change, so a burst restarts the wait for quiet.
    @State private var changes = 0

    func body(content: Content) -> some View {
        content
            .reorderMotion(order, reduceMotion: reduceMotion, holds: holds || clock.holds)
            .onChange(of: order) { _, _ in
                clock.noteChange()
                changes &+= 1
            }
            .task(id: changes) {
                guard changes > 0, clock.holds else { return }
                try? await Task.sleep(for: .seconds(ChatListReorderSettle.quietInterval))
                guard !Task.isCancelled else { return }
                clock.settle()
            }
    }
}

/// Tells the Chats list whether it scrolls, so a section's toggle lands at
/// once while it does, and builds the list again when it rests past its
/// end showing nothing, as a relaunch did (issue 1583).
struct V2SectionListRecovery: ViewModifier {
    @Binding var moving: Bool
    @Binding var generation: Int
    @State private var pastEnd = false
    /// Off screen, a scroll may never report coming to rest.
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                moving = phase != .idle
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                ChatListSectionToggle.restsPastEnd(
                    visibleMinY: geometry.visibleRect.minY,
                    contentHeight: geometry.contentSize.height
                )
            } action: { _, past in
                pastEnd = past
            }
            // A list that clamps itself does so within a frame or a
            // slide: only one still past its end after that is built
            // again.
            .task(id: pastEnd && !moving) {
                guard pastEnd, !moving else { return }
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, pastEnd, !moving else { return }
                generation += 1
            }
            .onDisappear { moving = false }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { moving = false }
            }
    }
}

/// A toggle's change, slid on the open/close spring or landed at once
/// (issue 1583).
@MainActor
func withListToggle(animates: Bool, reduceMotion: Bool, _ change: () -> Void) {
    if animates {
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion), change)
    } else {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
}

/// Projects opening its only project by itself (FEATURE_MAP "The only
/// project opening by itself"): which project may open, and the latch that
/// opens it once for each time Projects shows a dashboard's and profile's
/// list. Back to the list leaves it there; Projects shown anew, or another
/// dashboard's or profile's list (All on or off counts as its own), opens
/// it again.
struct V2OnlyProjectOpening: Equatable {
    /// The scope whose only project was opened last; nil once Projects
    /// goes or lists another scope.
    private(set) var openedFor: String?

    /// The one project listed, once Hermes' list is in: not loading, not
    /// the saved list's seed, and the newest read didn't fail (a failed
    /// refresh keeps its rows).
    static func project(in projects: [ProjectSummary], loading: Bool, readFromHermes: Bool) -> ProjectSummary? {
        guard !loading, readFromHermes, projects.count == 1 else { return nil }
        return projects.first
    }

    mutating func projectsHidden() { openedFor = nil }

    /// Another scope listed: its only project, and this one's on coming
    /// back to it, open again.
    mutating func scopeChanged(to scope: String) {
        if openedFor != scope { openedFor = nil }
    }

    /// Whether the only project opens now: Projects on screen on an
    /// unsplit iPhone, no sheet over it, no profile switch under way, and
    /// not opened yet for this scope. Records the scope when it does.
    mutating func opens(scope: String, isShown: Bool, onPhoneUnsplit: Bool, switching: Bool, underASheet: Bool = false) -> Bool {
        guard isShown, onPhoneUnsplit, !switching, !underASheet, openedFor != scope else { return false }
        openedFor = scope
        return true
    }
}

extension V2ChatsView {
    /// The switch Projects asks for over a far narrowing, on the Chats tab
    /// only (see `projectsSwitchStillWanted`).
    private func switchToFarProfileForProjects() {
        guard showingProjects, shell.isTabActive,
              let focus = appState.chatsFarProfileInEffect else { return }
        let stillWanted = Self.projectsSwitchStillWanted(defaults: updates.defaults)
        Task { @MainActor in
            guard await appState.switchToFarProfileForProjects(stillShowsProjects: stillWanted),
                  stillWanted() else { return }
            // Picked by the name its own list gives (issue 2646), as
            // the strip's far tap does.
            if !appState.profilesMatch(appState.activeProfile, focus.profile),
               let listed = appState.profiles.first(where: { appState.profilesMatch($0, focus.profile) }) {
                shell.pickProfile(listed)
            }
        }
    }

    /// Counts the times Chats was left for another tab (Tasks, Settings,
    /// any): a switch Projects asked for stops, as on going back to
    /// Sessions, since it was asked for Projects only.
    @MainActor static var projectsLeftGeneration = 0

    /// Whether the switch Projects started over a far narrowing still
    /// stands: Projects still shown on the Chats tab, and no pick on any
    /// strip since (the newer pick, `V2ProfileStrip.farPickGeneration`).
    @MainActor
    static func projectsSwitchStillWanted(defaults: UserDefaults) -> () -> Bool {
        let pick = V2ProfileStrip.farPickGeneration
        let left = projectsLeftGeneration
        return {
            V2ProfileStrip.farPickGeneration == pick
                && projectsLeftGeneration == left
                && V2SessionsBarControls.resolve(defaults: defaults).presentation == .projects
        }
    }
}
