//
//  ChatListSections.swift
//  Conduit
//
//  The Chats list's collapsible sections (#696): Pinned, then the recent
//  chats by day like Hermes Desktop's sidebar (Today, Yesterday, Last 7
//  days, Older), with Group Chats (desktop#2649) after Today. Pure list
//  shaping, so the day boundaries and the saved open/closed state stay
//  testable without a view.
//

import Foundation

enum ChatListSection: String, CaseIterable, Hashable {
    case groupChats
    case pinned
    case today
    case yesterday
    case lastSevenDays
    case older

    static let dateSections: [ChatListSection] = [.today, .yesterday, .lastSevenDays, .older]

    /// A first launch shows today's and yesterday's chats and closes the
    /// rest (#696).
    static let collapsedByDefault: Set<ChatListSection> = [.lastSevenDays, .older]

    /// The stored form of `collapsedByDefault`, the store's default value.
    static let defaultCollapsedRaw = storageValue(collapsedByDefault)

    var title: String {
        switch self {
        case .groupChats: return ChatListGroupChat.sectionTitle
        case .pinned: return AppLocalization.string("Pinned")
        case .today: return AppLocalization.string("Today", table: .chat)
        case .yesterday: return AppLocalization.string("Yesterday", table: .chat)
        case .lastSevenDays: return AppLocalization.string("Last 7 days", table: .chat)
        case .older: return AppLocalization.string("Older", table: .chat)
        }
    }

    /// The closed sections, stored as "lastSevenDays,older". An empty
    /// string is every section open; unknown names are dropped.
    static func collapsed(from raw: String) -> Set<ChatListSection> {
        Set(raw.split(separator: ",").compactMap { ChatListSection(rawValue: String($0)) })
    }

    static func storageValue(_ collapsed: Set<ChatListSection>) -> String {
        allCases.filter(collapsed.contains).map(\.rawValue).joined(separator: ",")
    }

    /// The day section an activity instant falls in. Today and Yesterday
    /// are calendar days; Last 7 days is the five days before those, so
    /// the three together span a week.
    static func dateSection(for activity: TimeInterval, now: Date, calendar: Calendar) -> ChatListSection {
        let startOfToday = calendar.startOfDay(for: now)
        let date = Date(timeIntervalSince1970: activity)
        if date >= startOfToday { return .today }
        if let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday),
           date >= startOfYesterday {
            return .yesterday
        }
        if let startOfWeek = calendar.date(byAdding: .day, value: -6, to: startOfToday),
           date >= startOfWeek {
            return .lastSevenDays
        }
        return .older
    }

    struct DateGroup: Identifiable, Equatable {
        let section: ChatListSection
        let nodes: [SessionNesting.Node]

        var id: ChatListSection { section }
    }

    /// The recent roots split by day, in list order, empty sections left
    /// out. A nest files under its newest row, so a parent whose call ran
    /// today sits in Today. A root without a timestamp follows the root
    /// before it, since the list is newest first; one at the very top goes
    /// in `first`, Today unless the list continues one below Today.
    static func byDate(
        _ nodes: [SessionNesting.Node],
        first: ChatListSection = .today,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [DateGroup] {
        var buckets: [ChatListSection: [SessionNesting.Node]] = [:]
        for (node, section) in zip(nodes, sectionsOf(nodes, first: first, now: now, calendar: calendar)) {
            buckets[section, default: []].append(node)
        }
        return dateSections.compactMap { section in
            buckets[section].map { DateGroup(section: section, nodes: $0) }
        }
    }

    /// Each root's day section, in order: a root without a timestamp
    /// follows the root before it, and one at the very top is `first`.
    private static func sectionsOf(
        _ nodes: [SessionNesting.Node],
        first: ChatListSection = .today,
        now: Date,
        calendar: Calendar
    ) -> [ChatListSection] {
        var previous = first
        return nodes.map { node in
            let section = latestActivity(in: node)
                .map { dateSection(for: $0, now: now, calendar: calendar) } ?? previous
            previous = section
            return section
        }
    }

    /// The recent roots split around the category headings: every root
    /// active today, filed or not, over them, newest first, so the list
    /// opens on what just happened (Eric, 2026-12-10, over today's unfiled
    /// chats alone from 2026-12-05); the rest, older, for the headings and
    /// the older day sections under them.
    static func aroundHeadings(
        _ nodes: [SessionNesting.Node],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (today: [SessionNesting.Node], older: [SessionNesting.Node]) {
        var today: [SessionNesting.Node] = []
        var older: [SessionNesting.Node] = []
        for (node, section) in zip(nodes, sectionsOf(nodes, now: now, calendar: calendar)) {
            if section == .today { today.append(node) } else { older.append(node) }
        }
        return (today, older)
    }

    /// The recent roots once a chat is filed: today's, filed or not, for
    /// the band over the headings; the older filed ones under their
    /// headings; the older ones in none, for the day sections under them.
    /// Only the older roots are filed, so a chat is never in both places.
    static func categorized(
        _ nodes: [SessionNesting.Node],
        categories: ChatCategories,
        category: (SessionNesting.Node) -> String?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (today: [SessionNesting.Node], headings: [BotCategorySection<SessionNesting.Node>], unfiled: [SessionNesting.Node]) {
        let split = aroundHeadings(nodes, now: now, calendar: calendar)
        let filed = categories.sections(split.older, category: category)
        return (today: split.today, headings: filed.headings, unfiled: filed.unfiled)
    }

    /// The day sections around the headings: today's roots, filed or not,
    /// as Today over them; the older roots in no category by day under
    /// them. With a Today band none of those is in Today, so a root without
    /// a timestamp at their top joins Yesterday. With no chat filed every
    /// root is in `unfiled`, and its Today goes above too: what comes
    /// between (Group Chats, the headings) is under Today either way.
    static func dayGroups(
        today: [SessionNesting.Node],
        unfiled: [SessionNesting.Node],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (above: [DateGroup], below: [DateGroup]) {
        guard !today.isEmpty else {
            let days = byDate(unfiled, now: now, calendar: calendar)
            let above = days.prefix { $0.section == .today }
            return (Array(above), Array(days.dropFirst(above.count)))
        }
        return ([DateGroup(section: .today, nodes: today)], byDate(unfiled, first: .yesterday, now: now, calendar: calendar))
    }

    /// The section listing the row `active` identifies, its own row or
    /// one nested under a root there; nil when no listed row answers.
    static func section(of active: String, pinned: [SessionNesting.Node], recent: [DateGroup]) -> ChatListSection? {
        if SessionNesting.ancestorKeys(of: active, in: pinned).rowIsListed { return .pinned }
        return recent.first { SessionNesting.ancestorKeys(of: active, in: $0.nodes).rowIsListed }?.section
    }

    /// The newest activity in a nest: the row's own or any row below it.
    static func latestActivity(in node: SessionNesting.Node) -> TimeInterval? {
        node.children.reduce(node.session.lastActivityAt) { latest, child in
            switch (latest, latestActivity(in: child)) {
            case let (left?, right?): return max(left, right)
            case let (left, right): return left ?? right
            }
        }
    }
}

/// Whether the Chats list also shows the chats that live in a project,
/// which otherwise appear only on the project's page (and in search). A
/// listed one names its project under the title, as search does.
enum ProjectChatsInChats: String, CaseIterable, Identifiable {
    /// Only on the project's page, unless pinned.
    case hidden
    /// The ones active today or yesterday.
    case recent
    case all

    static let key = "conduit.v2.projectChatsInChats"
    /// Recent, on every install that hasn't picked one (issue 1583). An
    /// install from before #1317 kept Off without picking it, which left
    /// today's project chats out of Chats with no Today to find them under.
    static let defaultValue = ProjectChatsInChats.recent
    /// Where #1317 kept that Off. Read no more; cleared at launch.
    static let retiredDeviceDefaultKey = "conduit.v2.projectChatsDeviceDefault"

    var id: String { rawValue }

    static func stored(_ raw: String?) -> ProjectChatsInChats {
        raw.flatMap(ProjectChatsInChats.init(rawValue:)) ?? defaultValue
    }

    /// The choice, or Recent when none was made.
    static func stored(in defaults: UserDefaults) -> ProjectChatsInChats {
        stored(defaults.string(forKey: key))
    }

    /// Whether a project's chat with this last activity is listed. A chat
    /// without a time isn't recent.
    func shows(lastActivity: TimeInterval?, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        switch self {
        case .hidden: return false
        case .all: return true
        case .recent:
            guard let lastActivity else { return false }
            let section = ChatListSection.dateSection(for: lastActivity, now: now, calendar: calendar)
            return section == .today || section == .yesterday
        }
    }
}

/// Whether the Chats list has the Group Chats section (issue 5660). Hidden,
/// the rooms stay in Bots, and a search of Chats still finds them by name.
enum GroupChatsInChats {
    static let key = "conduit.v2.groupChatsInChats"
    static let defaultValue = true

    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    /// Whether the list looks for them at all.
    static func lists(in defaults: UserDefaults, searching: Bool) -> Bool {
        searching || isOn(in: defaults)
    }
}

/// The projects whose chats Chats leaves out (Filter ▸ Projects), kept per
/// dashboard and profile since each profile has its own projects (and two
/// hosts' "default" profiles aren't the same one). Chats in no project
/// (Home's) are one more choice. Saved as "dashboard|profile" → project
/// ids; `dashboard` is the dashboard's bucket
/// (AppState.dashboardPreferenceBucket).
enum HiddenChatProjects {
    static let key = "conduit.v2.hiddenChatProjects"
    /// Stands for the chats in no project.
    static let noProject = "~no-project"

    /// The entry's name: nil `dashboard` is the profile alone, as saved
    /// before choices were kept per dashboard.
    static func owner(dashboard: String?, profile: String) -> String {
        dashboard.map { "\($0)|\(profile)" } ?? profile
    }

    static func ids(in stored: Any?, dashboard: String? = nil, profile: String) -> Set<String> {
        Set((stored as? [String: [String]])?[owner(dashboard: dashboard, profile: profile)] ?? [])
    }

    /// `stored` with `profile`'s choice replaced; an empty one is dropped.
    static func setting(_ ids: Set<String>, dashboard: String? = nil, profile: String, in stored: Any?) -> [String: [String]] {
        var all = stored as? [String: [String]] ?? [:]
        all[owner(dashboard: dashboard, profile: profile)] = ids.isEmpty ? nil : ids.sorted()
        return all
    }

    /// `stored` with the choices saved before they were kept per dashboard
    /// moved to `dashboard`'s, the one they were made on; nil when there
    /// are none. A profile name holds no "|".
    static func adoptingUnscoped(_ stored: Any?, into dashboard: String) -> [String: [String]]? {
        guard let all = stored as? [String: [String]], all.keys.contains(where: { !$0.contains("|") }) else { return nil }
        var adopted: [String: [String]] = [:]
        for (name, ids) in all {
            if name.contains("|") {
                adopted[name] = ids
            } else {
                let scoped = owner(dashboard: dashboard, profile: name)
                adopted[scoped] = adopted[scoped] ?? all[scoped] ?? ids
            }
        }
        return adopted
    }

    /// Whether a row in `projectID` (nil: in no project) is left out. A
    /// pinned one stays, since pinning asks for it in Chats.
    /// `listedWait` is a wait for approval while Needs approval is on: it
    /// lists every wait, as the amber dot counts them.
    static func hides(projectID: String?, pinned: Bool, listedWait: Bool = false, hidden: Set<String>) -> Bool {
        !pinned && !listedWait && hidden.contains(projectID ?? noProject)
    }
}

/// The sources whose chats Chats leaves out (Filter ▸ Sources ▸ Show in
/// Chats, issue 3483): Telegram and iMessage read in their own apps, say.
/// Kept per dashboard and profile, as hidden projects are, under the same
/// "dashboard|profile" names (HiddenChatProjects.owner), as source names.
/// Conduit's own chats, voice and scheduled runs aren't offered: those
/// have their own filters and aren't another app's.
enum HiddenChatSources {
    static let key = "conduit.v2.hiddenChatSources"
    static let syncKey = "app.hidden_chat_sources"

    /// Whether a source can be hidden: a platform's or another program's,
    /// not Conduit's own chats, voice or scheduled runs.
    static func isOffered(_ source: SessionSource) -> Bool {
        switch source {
        case .chat, .voice, .voiceJob, .cron: return false
        default: return true
        }
    }

    static func sources(in stored: Any?, dashboard: String, profile: String) -> Set<SessionSource> {
        Choice(stored).hidden(dashboard: dashboard, profile: profile)
    }

    /// `stored` with the profile's choice replaced; an empty one is dropped.
    static func setting(
        _ sources: Set<SessionSource>, dashboard: String, profile: String, in stored: Any?
    ) -> [String: [String]] {
        var all = stored as? [String: [String]] ?? [:]
        let names = sources.filter(isOffered).map(\.rawValue).sorted()
        all[HiddenChatProjects.owner(dashboard: dashboard, profile: profile)] = names.isEmpty ? nil : names
        return all
    }

    /// Every dashboard's and profile's choice, read once for a whole list:
    /// All with several profiles asks each row's own profile.
    struct Choice {
        static let empty = Choice(nil)

        private let byOwner: [String: Set<SessionSource>]

        init(_ stored: Any?) {
            byOwner = ((stored as? [String: [String]]) ?? [:]).compactMapValues { names in
                let sources = Set(names.compactMap(SessionSource.init(rawValue:)).filter(HiddenChatSources.isOffered))
                return sources.isEmpty ? nil : sources
            }
        }

        var isEmpty: Bool { byOwner.isEmpty }

        /// A row's tag comes from Hermes as written while a choice is saved
        /// under the listed profile's name, so "Work" finds "work"'s choice
        /// (issue 3498).
        func hidden(dashboard: String, profile: String) -> Set<SessionSource> {
            if let exact = byOwner[HiddenChatProjects.owner(dashboard: dashboard, profile: profile)] { return exact }
            let prefix = "\(dashboard)|"
            return byOwner.first { key, _ in
                key.hasPrefix(prefix) && AppState.profilesMatch(String(key.dropFirst(prefix.count)), profile)
            }?.value ?? []
        }
    }

    /// Whether a row from `source` is left out. A pinned one stays, as with
    /// hidden projects; so does a wait Needs approval lists, and a row from
    /// a source the filter has chosen, since choosing it asks for it.
    static func hides(
        source: SessionSource, pinned: Bool, listedWait: Bool = false, chosen: Bool = false, hidden: Set<SessionSource>
    ) -> Bool {
        !pinned && !listedWait && !chosen && hidden.contains(source)
    }
}

/// Opening or closing a section without leaving the list blank (issue
/// 1583). On a Mac, closing and opening sections quickly while the list
/// still scrolled blanked the whole list, headers included, until a
/// relaunch: the rows' animated insert and delete ran against the
/// scroll's momentum and each other, and the list could rest past its
/// shortened end.
enum ChatListSectionToggle {
    /// A section with more rows than this opens and closes at once: a
    /// slide of hundreds of rows draws for no one and is the costliest
    /// update the list makes.
    static let animatedRowLimit = 60
    /// About the open/close spring's length: a toggle sooner than this
    /// after the last lands at once, not over the slide still running.
    static let settleInterval: TimeInterval = 0.5

    /// Whether a toggle slides its rows: only on a list at rest, for a
    /// section of a few rows, once the last toggle's slide has ended.
    static func animates(listMoving: Bool, rows: Int, sinceLastToggle: TimeInterval) -> Bool {
        !listMoving && rows <= animatedRowLimit && sinceLastToggle >= settleInterval
    }

    /// A list at rest that shows none of its content: scrolled past its
    /// end after its rows went away. The list is built again, at its top.
    static func restsPastEnd(visibleMinY: CGFloat, contentHeight: CGFloat) -> Bool {
        contentHeight > 0 && visibleMinY >= contentHeight
    }
}

/// A list's last toggle that opened or closed rows, for the settle rule:
/// each list (the Chats list, a project page) keeps its own.
struct ChatListSectionToggleClock: Equatable {
    private(set) var last = Date.distantPast

    /// Whether this toggle slides its rows, and it becomes the last.
    mutating func animates(listMoving: Bool, rows: Int, now: Date = Date()) -> Bool {
        defer { last = now }
        return ChatListSectionToggle.animates(
            listMoving: listMoving,
            rows: rows,
            sinceLastToggle: now.timeIntervalSince(last)
        )
    }
}

/// A list whose rows keep changing lands them at once instead of animating
/// the whole list through every change (issue 4081). The Chats list glides a
/// chat that moves up; on a host that adds a session every few seconds, and
/// whose every change event is a full catalog read, each read changes some
/// row's id and the list animates again, over the slide still running. A
/// list caught mid-slide can draw fewer rows than it holds.
enum ChatListReorderSettle {
    /// Changes closer together than this are the list being rebuilt, not
    /// one thing moving a row.
    static let burstInterval: TimeInterval = 0.7
    /// How long the list must be quiet before its rows glide again.
    static let quietInterval: TimeInterval = 0.7

    /// Whether a change `since` the last one is part of a burst.
    static func isBurst(sinceLastChange: TimeInterval) -> Bool {
        sinceLastChange < burstInterval
    }
}

/// A list's own burst memory, for the settle rule: each list (the Chats
/// list, the Projects page, a project page) keeps its own.
struct ChatListReorderSettleClock: Equatable {
    private(set) var lastChange = Date.distantPast
    private(set) var holds = false

    /// Notes a change to the rows the list draws and says whether its
    /// reorder motion holds for it. The first change, and any change after
    /// a quiet spell, glides; a change that follows another closely holds.
    @discardableResult
    mutating func noteChange(now: Date = Date()) -> Bool {
        let since = now.timeIntervalSince(lastChange)
        lastChange = now
        if ChatListReorderSettle.isBurst(sinceLastChange: since) { holds = true }
        return holds
    }

    /// Once the list has been quiet long enough, its rows glide again.
    /// Says whether the motion still holds.
    @discardableResult
    mutating func settle(now: Date = Date()) -> Bool {
        guard holds else { return false }
        guard now.timeIntervalSince(lastChange) >= ChatListReorderSettle.quietInterval else { return true }
        holds = false
        return false
    }
}
