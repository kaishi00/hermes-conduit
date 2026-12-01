import Foundation

/// The bot directory (plugin 0.219+, capability `bot-directory`): which of
/// the user's bots has, maintains or can get a resource, so a bot asks the
/// right teammate. Metadata only, never contents, and discovery only:
/// finding an entry gives a bot nothing (the contents move only through an
/// ask). The bots keep it with `work_directory`; these routes are the
/// user's, who sees each bot's Holds and may widen who finds them, which a
/// bot can only narrow.
struct BotDirectoryClient {
    static let capability = "bot-directory"
    static let holdsPath = "/api/plugins/conduit_push/directory/holds"
    static let policyPath = "/api/plugins/conduit_push/directory/policy"

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]

    enum Failure: Error {
        case malformed
    }

    let request: Request

    /// What `profile`'s bot registered, with the bots that could be picked.
    @MainActor
    func holds(profile: String) async throws -> BotHolds {
        try BotHolds(await request(DashboardPath.withProfile(Self.holdsPath, profile: profile), "GET", nil))
    }

    /// Removes one of `profile`'s entries; other bots stop finding it.
    @MainActor
    func remove(_ id: String, profile: String) async throws {
        let answer = try await request(DashboardPath.withProfile("\(Self.holdsPath)/remove", profile: profile), "POST",
                                       ["id": id])
        guard answer["ok"] as? Bool == true else { throw Failure.malformed }
    }

    /// Sets who may find one of `profile`'s entries, as the user: any level,
    /// widening included. `.category` follows the category's setting.
    @MainActor
    func setVisibility(_ id: String, to visibility: BotDirectoryVisibility, profile: String) async throws -> BotHold {
        let answer = try await request(DashboardPath.withProfile("\(Self.holdsPath)/visibility", profile: profile),
                                       "POST", ["id": id, "visibility": visibility.level.rawValue,
                                                "bots": visibility.bots])
        guard answer["ok"] as? Bool == true, let row = answer["entry"] as? [String: Any],
              let hold = BotHold(row) else { throw Failure.malformed }
        return hold
    }

    /// Each category's setting, one host-wide table (every profile reads the same).
    @MainActor
    func policy(profile: String) async throws -> BotDirectoryPolicy {
        try BotDirectoryPolicy(await request(DashboardPath.withProfile(Self.policyPath, profile: profile), "GET", nil))
    }

    /// Sets who may find a category's entries; answers with its new row.
    @MainActor
    func setPolicy(_ category: String, to level: BotDirectoryLevel, bots: [String], profile: String) async throws
        -> BotDirectoryCategory {
        let answer = try await request(DashboardPath.withProfile(Self.policyPath, profile: profile), "POST",
                                       ["category": category, "level": level.rawValue,
                                        "bots": level == .selected ? bots : []])
        guard answer["ok"] as? Bool == true, let row = answer["category"] as? [String: Any],
              let saved = BotDirectoryCategory(row) else { throw Failure.malformed }
        return saved
    }
}

/// Who may discover an entry besides its owner and the user.
enum BotDirectoryLevel: String, CaseIterable, Identifiable, Sendable {
    case `private` = "private"
    case selected = "selected"
    case myBots = "my_bots"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .private: AppLocalization.string("Private")
        case .selected: AppLocalization.string("Selected bots", table: .bots)
        case .myBots: AppLocalization.string("My bots", table: .bots)
        }
    }

    var caption: String {
        switch self {
        case .private: AppLocalization.string("Only the bot that registered it, and you.", table: .bots)
        case .selected: AppLocalization.string("The bots you pick.", table: .bots)
        case .myBots: AppLocalization.string("All your bots on this Hermes.", table: .bots)
        }
    }
}

/// An entry's own setting: its category's, or a level of its own.
struct BotDirectoryVisibility: Equatable, Sendable {
    enum Level: String, Sendable {
        case category, `private`, selected
        case myBots = "my_bots"
    }

    var level: Level
    var bots: [String] = []
}

/// The directory's categories, in the plugin's order, with their names.
enum BotDirectoryCategories {
    static let all = ["documents", "identity", "health", "finance", "access", "inventories", "knowledge", "duties"]

    static func title(_ category: String) -> String {
        switch category {
        case "documents": AppLocalization.string("Documents", table: .bots)
        case "identity": AppLocalization.string("Identity documents", table: .bots)
        case "health": AppLocalization.string("Health")
        case "finance": AppLocalization.string("Finance", table: .bots)
        case "access": AppLocalization.string("Accounts and access", table: .bots)
        case "inventories": AppLocalization.string("Inventories", table: .bots)
        case "knowledge": AppLocalization.string("Knowledge", table: .bots)
        case "duties": AppLocalization.string("Duties", table: .bots)
        default: category
        }
    }
}

/// A bot the directory knows, by profile and the name it shows.
struct BotDirectoryBot: Identifiable, Equatable, Sendable {
    let profile: String
    let name: String
    var id: String { profile }

    init?(_ row: [String: Any]) {
        guard let profile = row["profile"] as? String, !profile.isEmpty else { return nil }
        self.profile = profile
        let name = (row["name"] as? String) ?? ""
        self.name = name.isEmpty ? profile : name
    }
}

/// One entry of a bot's Holds list.
struct BotHold: Identifiable, Equatable, Sendable {
    enum Relation: String, Sendable {
        case has, maintains
        case canGet = "can_get"
    }

    enum Standing: Equatable, Sendable {
        case confirmed(Date)
        case needsConfirmation(since: Date)
        case noLongerHeld
        case moved(to: String?)
    }

    let id: String
    let title: String
    let summary: String
    let relation: Relation
    let category: String
    let sensitive: Bool
    let via: String
    /// Where it stands now, its own setting or its category's: who finds it.
    let level: BotDirectoryLevel
    let levelBots: [String]
    /// The entry's own setting, as the user or its bot left it.
    let own: BotDirectoryVisibility
    let standing: Standing
    /// The daily existence check of a local file: nil when it has none.
    /// Lower confidence than a confirmation, and never one.
    let fileCheck: FileCheck?

    struct FileCheck: Equatable, Sendable {
        let present: Bool
        let at: Date
    }
    let found: Int
    let asked: Int

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String, !id.isEmpty, let title = row["title"] as? String,
              let category = row["category"] as? String,
              let visibility = row["visibility"] as? [String: Any] else { return nil }
        self.id = id
        self.title = title
        summary = (row["summary"] as? String) ?? ""
        relation = Relation(rawValue: (row["relation"] as? String) ?? "") ?? .has
        self.category = category
        sensitive = row["sensitive"] as? Bool ?? false
        via = (row["via"] as? String) ?? ""
        level = BotDirectoryLevel(rawValue: (visibility["level"] as? String) ?? "") ?? .private
        levelBots = (visibility["bots"] as? [String]) ?? []
        own = BotDirectoryVisibility(
            level: BotDirectoryVisibility.Level(rawValue: (visibility["own"] as? String) ?? "") ?? .category,
            bots: level == .selected ? levelBots : [])
        let confirmed = Self.date(row["confirmed_at"]) ?? .distantPast
        switch row["flag"] as? String {
        case "no_longer_held": standing = .noLongerHeld
        case "moved": standing = .moved(to: (row["flag_detail"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        default:
            standing = row["needs_confirmation"] as? Bool == true ? .needsConfirmation(since: confirmed)
                : .confirmed(confirmed)
        }
        if let checked = Self.date(row["checked_at"]) {
            fileCheck = FileCheck(present: row["check_ok"] as? Bool ?? false, at: checked)
        } else {
            fileCheck = nil
        }
        found = (row["found"] as? NSNumber)?.intValue ?? 0
        asked = (row["asked"] as? NSNumber)?.intValue ?? 0
    }

    private static func date(_ value: Any?) -> Date? {
        guard let seconds = (value as? NSNumber)?.doubleValue, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// A bot's Holds: its entries, its limit and the bots a setting can pick.
struct BotHolds: Equatable, Sendable {
    let entries: [BotHold]
    let limit: Int
    let bots: [BotDirectoryBot]

    init(_ response: [String: Any]) throws {
        guard response["ok"] as? Bool == true, let rows = response["entries"] as? [[String: Any]] else {
            throw BotDirectoryClient.Failure.malformed
        }
        entries = rows.compactMap(BotHold.init)
        limit = (response["limit"] as? NSNumber)?.intValue ?? 60
        bots = ((response["bots"] as? [[String: Any]]) ?? []).compactMap(BotDirectoryBot.init)
    }

    init(entries: [BotHold], limit: Int, bots: [BotDirectoryBot]) {
        self.entries = entries
        self.limit = limit
        self.bots = bots
    }
}

/// One category's row of the policy table.
struct BotDirectoryCategory: Identifiable, Equatable, Sendable {
    let category: String
    let sensitive: Bool
    let level: BotDirectoryLevel
    let defaultLevel: BotDirectoryLevel
    let bots: [String]
    var id: String { category }

    init?(_ row: [String: Any]) {
        guard let category = row["category"] as? String, !category.isEmpty,
              let level = BotDirectoryLevel(rawValue: (row["level"] as? String) ?? "") else { return nil }
        self.category = category
        sensitive = row["sensitive"] as? Bool ?? false
        self.level = level
        defaultLevel = BotDirectoryLevel(rawValue: (row["default"] as? String) ?? "") ?? (sensitive ? .private : .myBots)
        bots = level == .selected ? ((row["bots"] as? [String]) ?? []) : []
    }
}

/// The category policy table, with the bots a Selected bots row can pick.
struct BotDirectoryPolicy: Equatable, Sendable {
    var categories: [BotDirectoryCategory]
    let bots: [BotDirectoryBot]

    init(_ response: [String: Any]) throws {
        guard response["ok"] as? Bool == true, let rows = response["categories"] as? [[String: Any]] else {
            throw BotDirectoryClient.Failure.malformed
        }
        categories = rows.compactMap(BotDirectoryCategory.init)
        bots = ((response["bots"] as? [[String: Any]]) ?? []).compactMap(BotDirectoryBot.init)
    }

    /// `saved` in place of the row it changed.
    mutating func replace(_ saved: BotDirectoryCategory) {
        categories = categories.map { $0.category == saved.category ? saved : $0 }
    }
}

extension AppState {
    /// Whether the dashboard on screen's plugin keeps the bot directory.
    var supportsBotDirectory: Bool {
        notifierPlugin.reports(BotDirectoryClient.capability)
    }

    /// Whether `farDashboardID`'s plugin keeps it (nil: the one on screen).
    func servesBotDirectory(on farDashboardID: UUID?) -> Bool {
        guard let farDashboardID else { return supportsBotDirectory }
        return runtime(for: farDashboardID)?.notifierPlugin.reports(BotDirectoryClient.capability) ?? false
    }

    /// The directory of `farDashboardID` (nil: the dashboard on screen),
    /// read through its own connection.
    func botDirectoryClient(on farDashboardID: UUID? = nil) -> BotDirectoryClient {
        BotDirectoryClient(request: { [weak self] path, method, body in
            guard let self else { throw DashboardTicketBridgeError.notReady }
            let bridge: DashboardTicketBridge?
            if let id = farDashboardID, id != self.activeDashboardID {
                bridge = self.keptDashboardRuntimes[id]?.bridge
            } else {
                bridge = self.dashboardTicketBridge
            }
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 20_000)
        })
    }
}
