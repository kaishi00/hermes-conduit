//
//  ProjectOrder.swift
//  Conduit
//
//  How the Projects list is ordered (Reinhard's request, Eric 2026-12-05):
//  Recent (by each project's latest chat), Name, or Custom, picked from the
//  sort button on the Projects heading. Home leads every order. Custom is
//  the person's own: a project dragged in place or moved with Move Earlier
//  or Later, which picks Custom from whatever order was showing, and a
//  project it doesn't name yet (one just made, or a folder Hermes found)
//  goes first, newest first, where it's looked for.
//
//  A project is its main folder, as a project's page gathers it across
//  profiles (Whose project page), and its id when it has none. Hermes keeps
//  no order for projects, so the choice is kept per dashboard and synced as
//  `projects.order`, which Conduit for desktop reads and writes too:
//
//      {"sort": "custom", "order": ["/srv/app", "p_1a2b3c"]}
//

import Foundation

enum ProjectSort: String, CaseIterable, Identifiable {
    case recent, name, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recent: return AppLocalization.string("Recent")
        case .name: return AppLocalization.string("Name")
        case .custom: return AppLocalization.string("Custom")
        }
    }
}

struct ProjectOrder: Equatable {
    static let storageKey = "conduit.projectOrder.v1"
    static let syncKey = "projects.order"

    var sort: ProjectSort
    /// Custom's order, by key (`key(of:)`); the ones it doesn't name go first.
    private(set) var order: BotOrder

    init(sort: ProjectSort = .recent, keys: [String] = []) {
        self.sort = sort
        self.order = BotOrder(names: keys, kind: .rooms)
    }

    /// One dashboard's: `scope` is its bucket (AppState.dashboardPreferenceBucket).
    static func storageKey(scope: String?) -> String {
        scope.map { "\(storageKey).\($0)" } ?? storageKey
    }

    /// From a synced or saved value: an unknown sort reads as Recent.
    init(value: Any?) {
        let object = value as? [String: Any] ?? [:]
        let keys = (object["order"] as? [Any] ?? []).compactMap { ProjectAcrossProfiles.folderKey($0 as? String) }
        self.init(sort: (object["sort"] as? String).flatMap(ProjectSort.init(rawValue:)) ?? .recent, keys: keys)
    }

    /// The value saved and synced; nil for Recent with no order kept.
    var value: [String: Any]? {
        guard sort != .recent || !order.isEmpty else { return nil }
        return ["sort": sort.rawValue, "order": order.names]
    }

    init(defaults: UserDefaults, scope: String?) {
        self.init(value: defaults.dictionary(forKey: Self.storageKey(scope: scope)))
    }

    func save(to defaults: UserDefaults, scope: String?) {
        let key = Self.storageKey(scope: scope)
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    var keys: [String] { order.names }

    /// A project's place in an order: its main folder, else its id.
    static func key(of project: ProjectSummary) -> String {
        ProjectAcrossProfiles.folderKey(project.primaryPath) ?? project.id
    }

    /// When a project last had a chat: Hermes' own time, else its newest preview's. With one of `hidden`
    /// (Private guests' chats) among its newest, that time can be theirs: the newest other preview's.
    static func lastActivity(of project: ProjectSummary, hiding hidden: Set<String> = []) -> TimeInterval? {
        if !hidden.isEmpty {
            let shown = project.previewSessions.filter { !GuestsClient.isPrivate($0, in: hidden) }
            if shown.count < project.previewSessions.count { return shown.compactMap(\.lastActivityAt).max() }
        }
        return project.lastActive ?? project.previewSessions.compactMap(\.lastActivityAt).max()
    }

    /// `projects` as the list shows them: Home first, then the rest in this order.
    func arranged(_ projects: [ProjectSummary], hiding hidden: Set<String> = []) -> [ProjectSummary] {
        let rest = projects.filter { !$0.isHome }
        let ordered: [ProjectSummary]
        switch sort {
        case .recent: ordered = Self.byRecent(rest, hiding: hidden)
        case .name: ordered = rest.sorted(by: Self.byName)
        case .custom: ordered = order.arrange(Self.byRecent(rest, hiding: hidden), name: Self.key(of:))
        }
        return projects.filter(\.isHome) + ordered
    }

    /// Newest activity first; ones with none last, by name.
    private static func byRecent(_ projects: [ProjectSummary], hiding hidden: Set<String>) -> [ProjectSummary] {
        projects.sorted { a, b in
            switch (lastActivity(of: a, hiding: hidden), lastActivity(of: b, hiding: hidden)) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return byName(a, b)
            }
        }
    }

    private static func byName(_ a: ProjectSummary, _ b: ProjectSummary) -> Bool {
        let compared = a.title.localizedStandardCompare(b.title)
        return compared == .orderedSame ? key(of: a) < key(of: b) : compared == .orderedAscending
    }

    /// Custom from what `shown` shows: the order itself while Custom is
    /// picked, else the shown order, so a first move moves nothing else.
    private func customBase(shown: [String]) -> BotOrder {
        sort == .custom ? order : BotOrder(names: shown, kind: .rooms)
    }

    /// Custom after `project` moves `step` places (Move Earlier is -1)
    /// among the projects `shown` (Home left out); the same order at
    /// either end.
    func moving(_ project: ProjectSummary, by step: Int, shown: [ProjectSummary]) -> ProjectOrder {
        let keys = shown.filter { !$0.isHome }.map(Self.key(of:))
        let moved = Self.key(of: project)
        guard let index = keys.firstIndex(of: moved), keys.indices.contains(index + step) else { return self }
        let target = index + step
        // Down: before the one after the neighbour (or at the end).
        let before: String? = step < 0 ? keys[target] : (keys.indices.contains(target + 1) ? keys[target + 1] : nil)
        let next = customBase(shown: keys).moving(moved, before: before, shown: keys)
        return ProjectOrder(sort: .custom, keys: next.names)
    }

    /// Custom after a List's `onMove` among the projects `shown` (Home left out).
    func moving(fromOffsets source: IndexSet, toOffset destination: Int, shown: [ProjectSummary]) -> ProjectOrder {
        let keys = shown.filter { !$0.isHome }.map(Self.key(of:))
        let next = customBase(shown: keys).moving(fromOffsets: source, toOffset: destination, shown: keys)
        return ProjectOrder(sort: .custom, keys: next.names)
    }

    /// Whether `project` can move `step` places among `shown`.
    static func canMove(_ project: ProjectSummary, by step: Int, shown: [ProjectSummary]) -> Bool {
        let keys = shown.filter { !$0.isHome }.map(key(of:))
        guard !project.isHome, let index = keys.firstIndex(of: key(of: project)) else { return false }
        return keys.indices.contains(index + step)
    }
}
