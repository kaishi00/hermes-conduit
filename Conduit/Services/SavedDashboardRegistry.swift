//
//  SavedDashboardRegistry.swift
//  Conduit
//
//  Multi-dashboard identity for issue #148: a stable, app-generated UUID —
//  never the normalized URL — is each dashboard's durable identity, so the
//  saved entry survives address changes (Tailnet name moves, port edits) and
//  two servers that both answer on profile "default" / session "default"
//  never share auth state.
//
//  The registry itself carries only metadata (id, label, normalized URL).
//  Every reusable authentication record — connection ticket, password
//  credentials, Cloudflare service token, dashboard cookie mirror — lives in
//  its own Keychain record whose account name embeds the dashboard UUID, so
//  dashboard A's state can never be read or cleared through dashboard B.
//
//  Storage is the Keychain, not UserDefaults: the registry names the servers
//  the user authenticates against, which is connection data and follows the
//  same privacy intent as the records it indexes.
//

import Foundation

/// One saved Hermes dashboard. The UUID is the identity; `normalizedURL` is
/// the current address it was last reached at.
struct SavedDashboard: Codable, Equatable, Identifiable {
    let id: UUID
    var label: String
    var normalizedURL: String
    /// The username that last signed in here, kept through Sign Out so the
    /// next sign-in starts filled in. Registries saved before it decode
    /// without one.
    var username: String?
    /// An address edited in Settings, saved for this dashboard's next
    /// reconnect: the same dashboard (its chats, profiles, appearance) moves
    /// there when it next signs in, never under the session in use.
    /// Registries saved before it decode without one.
    var pendingURL: String?
    /// Part of the combined group (Settings > Saved Dashboards, Combine
    /// Dashboards; multi-instance stage 3). Registries saved before it
    /// decode without one, which is not combined.
    var combined: Bool?
    /// The person named it (Settings > Saved Dashboards, Rename), so
    /// nothing renames it for them. Registries saved before it decode
    /// without one.
    var named: Bool?
    /// What this dashboard's plugin calls its Hermes (the capabilities
    /// route's `name`: the main bot's name, else the host's), kept for the
    /// default name of a dashboard whose address names nothing.
    var hermesName: String?
    /// The capabilities route's `hermes_id` (plugin 0.297+): one id for every
    /// profile and address of a Hermes install, so one saved twice is known
    /// as one (issues 2741, 2761). Registries saved before it decode
    /// without one.
    var hermesID: String?
    /// Committed with the row only on a refused migration copy. The cookie
    /// bytes have no dashboard identity: never guess from the active row.
    struct PendingLegacySession: Codable, Equatable {
        let url: String
        var ticket: Bool
        var cookies: Bool
    }
    var pendingLegacySession: PendingLegacySession?

    var isCombined: Bool { combined == true }
    var isNamed: Bool { named == true }
}

/// What a saved dashboard can sign in with, without typing anything.
enum SavedSignInKind: Equatable {
    /// A saved password behind Face ID or Touch ID.
    case biometric
    /// A saved password.
    case password
    /// A saved session from a browser or single sign-on login.
    case session
    /// Nothing saved: the dashboard needs a sign-in. (Not `none`, which
    /// reads as an Optional's.)
    case signInNeeded

    var canSignInWithoutTyping: Bool { self != .signInNeeded }
}

/// The persisted multi-dashboard registry. `schemaVersion` guards future
/// shape changes; `activeDashboardID` is the dashboard the user last chose —
/// it is set at switch INTENT (before connecting), so a failed switch leaves
/// the target selected with its sign-in/repair surface instead of silently
/// falling back to the outgoing server.
struct SavedDashboardRegistry: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var activeDashboardID: UUID?
    var dashboards: [SavedDashboard]
    // In the same Keychain write as removal, never in preferences. An empty
    // registry with a removal is not a locked upgrade waiting for a password.
    struct LegacyRemoval: Codable, Equatable {
        let address: String
        var otherOwners: Set<UUID>
    }
    var removedLegacyAddresses: [LegacyRemoval]?

    // A fresh registration cannot turn a vetoed legacy source into its own.
    // An original dashboard on the other scheme (including one restored
    // from set-aside storage) can still claim its own records.
    func removedLegacyOwner(of address: String) -> Bool {
        guard let removedLegacyAddresses else { return false }
        let url = (try? ConnectionURLPolicy.normalizedBaseURL(address))
            ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = dashboardID(atNormalizedURL: url)
        return removedLegacyAddresses.contains { removal in
            if removal.address == url || SavedDashboardAddress.isSameListener(removal.address, url) { return true }
            guard SavedDashboardAddress.differsOnlyByScheme(removal.address, url) else { return false }
            if let owner { return !removal.otherOwners.contains(owner) }
            // A recorded owner may have moved. Preserve the original record
            // without authorizing adoption or forwarding it across origins.
            return removal.otherOwners.isDisjoint(with: dashboards.map(\.id))
        }
    }

    mutating func rememberLegacyRemoval(_ url: String) {
        var removals = removedLegacyAddresses ?? []
        guard !removals.contains(where: { SavedDashboardAddress.isSameListener($0.address, url) || $0.address == url }) else { return }
        let owners = dashboards.filter { SavedDashboardAddress.differsOnlyByScheme($0.normalizedURL, url) }
        removals.append(LegacyRemoval(address: url, otherOwners: Set(owners.map(\.id))))
        removedLegacyAddresses = removals
    }

    mutating func retainLegacyRemovals(from stored: SavedDashboardRegistry?) {
        guard let saved = stored?.removedLegacyAddresses else { return }
        var removals = removedLegacyAddresses ?? []
        for item in saved {
            // Merge aliases, not two opposite-scheme removals: the latter
            // revoke distinct owners and neither may grant the other access.
            if let i = removals.firstIndex(where: { $0.address == item.address || SavedDashboardAddress.isSameListener($0.address, item.address) }) {
                removals[i].otherOwners.formUnion(item.otherOwners)
            } else {
                removals.append(item)
            }
        }
        removedLegacyAddresses = removals
    }

    init(activeDashboardID: UUID? = nil, dashboards: [SavedDashboard] = []) {
        self.schemaVersion = Self.currentSchemaVersion
        self.activeDashboardID = activeDashboardID
        self.dashboards = dashboards
    }

    func dashboard(with id: UUID) -> SavedDashboard? {
        dashboards.first { $0.id == id }
    }

    /// The combined group: the dashboards switched on under Combine
    /// Dashboards, once there are two or more of them. One alone is no
    /// group.
    var combinedGroupIDs: Set<UUID> {
        let combined = dashboards.filter(\.isCombined).map(\.id)
        return combined.count >= 2 ? Set(combined) : []
    }

    /// The selected dashboard's display label, if one is selected.
    var activeDashboardLabel: String? {
        activeDashboardID.flatMap { dashboard(with: $0)?.label }
    }

    /// The saved dashboard currently reached at this normalized address.
    /// Normalized URLs are unique in the registry: adoption dedupes by URL,
    /// so two saved entries can never resolve to one server. Another
    /// spelling of a saved address (the host's case, the scheme's own port
    /// written out) is that dashboard too, never a second row (issue 4708).
    func dashboard(atNormalizedURL url: String) -> SavedDashboard? {
        dashboards.first { $0.normalizedURL == url }
            ?? dashboards.first { SavedDashboardAddress.isSameListener(url, $0.normalizedURL) }
    }

    /// The saved dashboard reached at this address, or moving there at its
    /// next reconnect.
    func dashboard(claiming url: String) -> SavedDashboard? {
        dashboard(atNormalizedURL: url)
            ?? dashboards.first { $0.pendingURL == url }
            ?? dashboards.first { $0.pendingURL.map { SavedDashboardAddress.isSameListener(url, $0) } ?? false }
    }

    /// The ID a connection to this address belongs to: the saved dashboard's
    /// UUID when one exists, otherwise nil (the caller registers a new
    /// dashboard on adoption).
    func dashboardID(atNormalizedURL url: String) -> UUID? {
        dashboard(atNormalizedURL: url)?.id
    }

    /// The saved dashboard this address is on the other scheme: its host
    /// began answering on https (or went back to http), so the address is
    /// that dashboard, moved, never a second one beside it (issue 4176).
    func dashboard(onOtherSchemeOf url: String) -> SavedDashboard? {
        dashboards.first { SavedDashboardAddress.differsOnlyByScheme(url, $0.normalizedURL) }
    }
}

enum SavedDashboardAddress {
    /// Whether two normalized addresses are one listener on http and on
    /// https: the same host and path, on the same port or each on its
    /// scheme's own. Another port on that host may be another Hermes.
    static func differsOnlyByScheme(_ first: String, _ second: String) -> Bool {
        guard let first = URL(string: first), let second = URL(string: second),
              let firstScheme = first.scheme?.lowercased(), let secondScheme = second.scheme?.lowercased(),
              Set([firstScheme, secondScheme]) == ["http", "https"],
              let host = first.host?.lowercased(), !host.isEmpty, host == second.host?.lowercased() else { return false }
        let firstPort = first.port ?? defaultPort(firstScheme), secondPort = second.port ?? defaultPort(secondScheme)
        let eachOnItsOwn = firstPort == defaultPort(firstScheme) && secondPort == defaultPort(secondScheme)
        return (firstPort == secondPort || eachOnItsOwn) && path(first) == path(second)
    }

    /// Whether two normalized addresses are one listener spelled two ways on
    /// one scheme: the host in another case, or the scheme's own port
    /// written out (`:443`, `:80`). The path is the same, case included.
    static func isSameListener(_ first: String, _ second: String) -> Bool {
        guard let first = URL(string: first), let second = URL(string: second),
              let scheme = first.scheme?.lowercased(), scheme == second.scheme?.lowercased(),
              let host = first.host?.lowercased(), !host.isEmpty, host == second.host?.lowercased() else { return false }
        return (first.port ?? defaultPort(scheme)) == (second.port ?? defaultPort(scheme)) && path(first) == path(second)
    }

    /// Whether the address is on https, however its scheme is spelled.
    static func isSecure(_ url: String) -> Bool {
        URL(string: url)?.scheme?.lowercased() == "https"
    }

    private static func defaultPort(_ scheme: String) -> Int { scheme == "https" ? 443 : 80 }

    private static func path(_ url: URL) -> String {
        // As written: an encoded slash is another path, not a separator.
        var path = url.path(percentEncoded: true)
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

// MARK: - Label derivation

enum SavedDashboardLabel {
    /// The longest name Rename keeps.
    static let maxLength = 40

    /// Whether an address says nothing about which Hermes it is: an IP
    /// literal or localhost, whose derived label is the address itself
    /// (every dashboard on a home network starts with "1").
    static func addressNamesNothing(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL)?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else { return true }
        if host.contains(":") || host == "localhost" { return true }
        return host.first?.isNumber == true && host.dropFirst().allSatisfy { $0.isNumber || $0 == "." }
    }

    /// The name a dashboard the person hasn't named goes by: its Hermes'
    /// own name when its address names nothing and the plugin gave one,
    /// else the address's (derive), unique among `existingLabels`.
    static func automatic(for dashboard: SavedDashboard, existingLabels: [String]) -> String {
        let hermes = (dashboard.hermesName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hermes.isEmpty, addressNamesNothing(dashboard.normalizedURL) else {
            return derive(from: dashboard.normalizedURL, existingLabels: existingLabels)
        }
        return unique(String(hermes.prefix(maxLength)), among: existingLabels)
    }

    /// A badge's mark for each dashboard of a group, in order: the first
    /// letter of its name, or, where two names start alike, its place in
    /// the group (1, 2, 3). Should a place number match another's letter
    /// (a name starting "2"), every badge is its place, so no two read the
    /// same.
    static func badgeLetters(_ names: [String]) -> [String] {
        let letters = names.map { name in
            name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
        }
        let marks = letters.enumerated().map { index, letter in
            letters.filter { $0 == letter }.count > 1 ? String(index + 1) : letter
        }
        return Set(marks).count == marks.count ? marks : names.indices.map { String($0 + 1) }
    }

    /// `base`, or "base 2", "base 3"… when another dashboard has it.
    static func unique(_ base: String, among existingLabels: [String]) -> String {
        guard existingLabels.contains(base) else { return base }
        var candidate = base
        var counter = 2
        while existingLabels.contains(candidate) {
            candidate = "\(base) \(counter)"
            counter += 1
        }
        return candidate
    }

    /// Derives an initial display label from a dashboard address. A DNS host
    /// contributes its first label ("mac.tailnet.ts.net" → "Mac"); an IP
    /// literal stays whole ("192.168.1.5"). `existingLabels` disambiguates
    /// duplicates ("Mac", "Mac 2"), so two addresses can never render as two
    /// indistinguishable rows.
    static func derive(from baseURL: String, existingLabels: [String] = []) -> String {
        let host = URL(string: baseURL)?.host?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let base: String
        if let host, !host.isEmpty {
            // IPv6 literals (any colon) and dotted-quad IPv4 stay whole; a
            // DNS host contributes its first label.
            if host.contains(":") {
                base = host
            } else {
                let looksLikeIP = host.dropFirst().allSatisfy { $0.isNumber || $0 == "." } && host.first?.isNumber == true
                if looksLikeIP {
                    base = host
                } else {
                    let firstLabel = host.split(separator: ".").first.map(String.init) ?? host
                    base = firstLabel.localizedCapitalized
                }
            }
        } else {
            base = AppLocalization.string("Dashboard")
        }
        return unique(base, among: existingLabels)
    }
}

// MARK: - Secure store

/// Keychain-backed registry persistence. The record is written LAST during
/// migration — its presence is the idempotency gate, so a migration that dies
/// halfway leaves no registry and the next launch retries from legacy state.
///
/// A record this build can't read (a newer build's shape, a newer
/// `schemaVersion`, or damage) is never taken for none: it isn't migrated
/// or saved over, and what this build can't read is set aside for one that
/// can (issue 4706). One dashboard this build can't read leaves the others.
enum SavedDashboardRegistryStore {
    static let keychainAccount = "hermes-conduit.dashboard-registry.v1"

    /// The registry record as this build reads it.
    enum Stored: Equatable {
        /// No record: nothing saved yet.
        case absent
        /// Read whole.
        case registry(SavedDashboardRegistry)
        /// The dashboards this build can read; `rest` is the record with
        /// only the ones it can't.
        case partly(SavedDashboardRegistry, rest: Data)
        /// Nothing in it readable here.
        case unreadable(Data)

        var registry: SavedDashboardRegistry? {
            switch self {
            case .registry(let registry), .partly(let registry, _): return registry
            case .absent, .unreadable: return nil
            }
        }

        var isPartly: Bool {
            if case .partly = self { return true }
            return false
        }
    }

    static func read() -> Stored {
        guard let data = KeychainHelper.loadDashboardRegistryData() else { return .absent }
        return decode(data)
    }

    static func load() -> SavedDashboardRegistry? {
        read().registry
    }

    static func decode(_ data: Data) -> Stored {
        guard let lossy = try? JSONDecoder().decode(LossyRegistry.self, from: data),
              lossy.schemaVersion <= SavedDashboardRegistry.currentSchemaVersion else { return .unreadable(data) }
        var registry = SavedDashboardRegistry(activeDashboardID: lossy.activeDashboardID, dashboards: lossy.dashboards)
        registry.removedLegacyAddresses = lossy.removedLegacyAddresses
        guard !lossy.unreadableIndices.isEmpty else { return .registry(registry) }
        return .partly(registry, rest: rest(of: data, keeping: lossy.unreadableIndices) ?? data)
    }

    /// The record with only these dashboards: what a later build gets back.
    /// Keys sorted, so the same rest reads the same each launch.
    private static func rest(of data: Data, keeping indices: [Int]) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = object["dashboards"] as? [Any] else { return nil }
        object["dashboards"] = indices.filter { entries.indices.contains($0) }.map { entries[$0] }
        object["activeDashboardID"] = nil
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Whether something set aside may hold a dashboard a build could
    /// restore: a record that isn't JSON at all holds none (issue 4710), and
    /// neither does a bare null, number, string or a list of those (issue
    /// 5208). Any object counts, whatever its keys: a later build's list.
    static var mayRestoreSetAside: Bool {
        guard let records = readableSetAside() else { return true }
        return mayRestoreSetAside(records)
    }

    static func mayRestoreSetAside(_ records: [Data]) -> Bool {
        records.contains { record in
            (try? JSONSerialization.jsonObject(with: record, options: [.fragmentsAllowed])).map(holdsObject) ?? false
        }
    }

    private static func holdsObject(_ value: Any) -> Bool {
        if value is [String: Any] { return true }
        return (value as? [Any])?.contains(where: holdsObject) ?? false
    }

    /// What earlier launches set aside, each a record (or part of one) a
    /// build couldn't read. An uncertain read also looks empty here. Use
    /// readableSetAside() before any adoption, retirement or replacement.
    static func setAsideRecords() -> [Data] {
        readableSetAside() ?? []
    }

    /// nil means ownership and removal history are both uncertain.
    static func readableSetAside() -> [Data]? {
        guard let data = KeychainHelper.loadSetAsideDashboardRegistryData() else {
            return KeychainHelper.setAsideDashboardRegistryIsAbsent ? [] : nil
        }
        return (try? JSONDecoder().decode([Data].self, from: data)) ?? [data]
    }

    /// Keeps what this build can't read, for a build that can, beside
    /// whatever an earlier launch set aside. Whether it's kept.
    @discardableResult
    static func setAside(_ data: Data) -> Bool {
        guard var records = readableSetAside() else { return false }
        guard !records.contains(data) else { return true }
        records.append(data)
        return saveSetAside(records)
    }

    @discardableResult
    private static func saveSetAside(_ records: [Data]) -> Bool {
        guard !records.isEmpty else {
            KeychainHelper.clearSetAsideDashboardRegistry()
            // A delete the Keychain refused leaves the records there.
            return KeychainHelper.setAsideDashboardRegistryIsAbsent
        }
        guard let data = try? JSONEncoder().encode(records) else { return false }
        return KeychainHelper.saveSetAsideDashboardRegistryData(data)
    }

    /// The dashboards set aside by an earlier build that this one can read,
    /// back in the registry beside those saved since (one at the same
    /// address is already back). What it still can't read stays aside, and
    /// so does everything while the registry with them back isn't saved, or
    /// while what came back can't be taken out of what's aside.
    static func restoringSetAside(into registry: SavedDashboardRegistry) -> SavedDashboardRegistry {
        let records = setAsideRecords()
        guard !records.isEmpty else { return registry }
        var merged = registry
        // What each record leaves aside once it's back: nothing, the part
        // still unreadable, or all of it.
        var leaves: [Data: Data?] = [:]
        // A row skipped for one at its address with another id: its scoped
        // password, cookies and ticket go to the row kept (Eric 2026-12-16,
        // issue 4710), so a second spelling of one address loses nothing.
        var moves: [(from: UUID, to: UUID, record: Data)] = []
        // Restore vetoes before rows, independent of the order of the records.
        // A failed registry write must not expose an old sign-in to adoption.
        let decoded = records.map { ($0, decode($0)) }
        for (_, stored) in decoded { merged.retainLegacyRemovals(from: stored.registry) }
        let beforeRows = merged
        for (record, stored) in decoded {
            for dashboard in stored.registry?.dashboards ?? [] where merged.dashboard(with: dashboard.id) == nil {
                let owner: UUID
                if let kept = merged.dashboard(atNormalizedURL: dashboard.normalizedURL) {
                    owner = kept.id
                    if !moves.contains(where: { $0.from == dashboard.id }) { moves.append((dashboard.id, kept.id, record)) }
                } else {
                    owner = dashboard.id
                    merged.dashboards.append(dashboard)
                }
                // The kept row inherits the restored owner's rights, not just
                // its scoped data. Never elevate a source vetoed in its own record.
                if var removals = merged.removedLegacyAddresses,
                   stored.registry?.removedLegacyOwner(of: dashboard.normalizedURL) != true {
                    for i in removals.indices where SavedDashboardAddress.differsOnlyByScheme(removals[i].address, dashboard.normalizedURL) {
                        removals[i].otherOwners.insert(owner)
                    }
                    merged.removedLegacyAddresses = removals
                }
            }
            switch stored {
            case .partly(_, let rest): leaves[record] = .some(rest)
            case .unreadable: leaves[record] = .some(record)
            // (decode never gives .absent: that's only no record at all.)
            case .registry, .absent: leaves[record] = .some(nil)
            }
        }
        // The registry first: a restore that can't be saved waits, whole,
        // for the next launch, rather than show rows a removal couldn't keep
        // out.
        if merged != registry, !save(merged) { return beforeRows }
        // A record whose skipped row's sign-in couldn't move stays aside
        // whole, so the next launch tries the move again.
        for move in moves where !KeychainHelper.moveScopedRecords(from: move.from, to: move.to) {
            leaves[move.record] = .some(move.record)
        }
        // Only the records restored here leave: one that save set aside (the
        // main record's unreadable part) stays.
        guard let now = readableSetAside() else {
            if merged != registry { save(beforeRows) }
            return beforeRows
        }
        var left: [Data] = []
        for record in now {
            let leaving = leaves[record] ?? .some(record)
            if let leaving, !left.contains(leaving) { left.append(leaving) }
        }
        if left != now, !saveSetAside(left) {
            // What came back is still aside, so a removal would come back
            // from it: the registry goes back to what it was, and the
            // restore waits for the next launch.
            // Roll back the rows, never the removal vetoes used by adoption.
            if merged != registry { save(beforeRows) }
            return beforeRows
        }
        return merged
    }

    /// The ids of the rows set aside that a removal of `id` at
    /// `normalizedURL` takes out, read without writing: while that write is
    /// refused they're a removed dashboard's, not saved ones.
    static func setAsideIDs(matching id: UUID, normalizedURL: String) -> Set<UUID> {
        var ids = Set<UUID>()
        for record in setAsideRecords() {
            guard let object = (try? JSONSerialization.jsonObject(with: record)) as? [String: Any],
                  let entries = object["dashboards"] as? [Any] else { continue }
            for case let entry as [String: Any] in entries {
                guard let entryID = (entry["id"] as? String).flatMap(UUID.init(uuidString:)) else { continue }
                let url = entry["normalizedURL"] as? String
                if entryID == id || url.map({ $0 == normalizedURL || SavedDashboardAddress.isSameListener($0, normalizedURL) }) ?? false {
                    ids.insert(entryID)
                }
            }
        }
        return ids
    }

    /// Takes a removed dashboard out of what's set aside, by its id and by
    /// its address, so a restore can't bring it back (issue 4710). Entries
    /// this build can't read stay unless their id or address is the removed
    /// one's; a record that isn't JSON, or JSON of another shape, stays as it
    /// is. The ids of the rows taken out (another id at that address has
    /// scoped records of its own to clear), nil when what's aside couldn't
    /// be written without them.
    static func forgetSetAside(_ id: UUID, normalizedURL: String) -> Set<UUID>? {
        guard let records = readableSetAside() else { return nil }
        guard !records.isEmpty else { return [] }
        var kept: [Data] = []
        var forgotten = Set<UUID>()
        for record in records {
            guard var object = (try? JSONSerialization.jsonObject(with: record)) as? [String: Any],
                  let entries = object["dashboards"] as? [Any] else {
                kept.append(record)
                continue
            }
            let left = entries.filter { entry in
                guard let entry = entry as? [String: Any] else { return true }
                let entryID = (entry["id"] as? String).flatMap(UUID.init(uuidString:))
                let url = entry["normalizedURL"] as? String
                let matches = entryID == id
                    || url.map { $0 == normalizedURL || SavedDashboardAddress.isSameListener($0, normalizedURL) } ?? false
                if matches, let entryID { forgotten.insert(entryID) }
                return !matches
            }
            guard left.count != entries.count else {
                kept.append(record)
                continue
            }
            // The last row may share this record with another removal's
            // only veto. Keep that history even if the main write fails.
            if left.isEmpty, object["removedLegacyAddresses"] == nil { continue }
            if left.isEmpty { object["activeDashboardID"] = nil }
            object["dashboards"] = left
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
            kept.append(data)
        }
        guard kept != records else { return forgotten }
        return saveSetAside(kept) ? forgotten : nil
    }

    /// The ids of the dashboards this build can't read, in the main record
    /// and set aside, so a sweep for removed dashboards doesn't take one of
    /// them for removed. Nil while one has no id to read: then which are
    /// saved isn't known. A record that isn't JSON holds none a build could
    /// read.
    static func unreadableDashboardIDs() -> Set<UUID>? {
        guard var records = readableSetAside() else { return nil }
        switch read() {
        case .partly(_, let rest): records.append(rest)
        case .unreadable(let record): records.append(record)
        case .absent, .registry: break
        }
        var ids = Set<UUID>()
        for record in records {
            // Not JSON at all: no build reads a dashboard from it. JSON of
            // another shape may be a later build's.
            guard let parsed = try? JSONSerialization.jsonObject(with: record, options: [.fragmentsAllowed]) else { continue }
            guard let entries = (parsed as? [String: Any])?["dashboards"] as? [Any] else { return nil }
            for entry in entries {
                guard let id = ((entry as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
                ids.insert(id)
            }
        }
        return ids
    }

    /// The registry read entry by entry, so one dashboard this build can't
    /// read doesn't take the rest with it.
    private struct LossyRegistry: Decodable {
        var schemaVersion: Int
        var activeDashboardID: UUID?
        var dashboards: [SavedDashboard] = []
        var removedLegacyAddresses: [SavedDashboardRegistry.LegacyRemoval]?
        var unreadableIndices: [Int] = []

        private enum CodingKeys: String, CodingKey { case schemaVersion, activeDashboardID, dashboards, removedLegacyAddresses }

        /// Any value, read past.
        private struct Skipped: Decodable {
            init(from decoder: Decoder) throws {}
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            activeDashboardID = try? container.decodeIfPresent(UUID.self, forKey: .activeDashboardID)
            removedLegacyAddresses = try container.decodeIfPresent([SavedDashboardRegistry.LegacyRemoval].self, forKey: .removedLegacyAddresses)
            var entries = try container.nestedUnkeyedContainer(forKey: .dashboards)
            while !entries.isAtEnd {
                let index = entries.currentIndex
                if let dashboard = try? entries.decode(SavedDashboard.self) {
                    dashboards.append(dashboard)
                } else {
                    _ = try entries.decode(Skipped.self)
                    unreadableIndices.append(index)
                }
            }
        }
    }

    /// Whether the registry was written. A record there this build can't
    /// read in full is set aside first, and while it can't be, it isn't
    /// written over.
    @discardableResult
    static func save(_ registry: SavedDashboardRegistry) -> Bool {
        let stored = read()
        switch stored {
        case .unreadable(let record):
            guard setAside(record) else { return false }
        case .partly(_, let rest):
            guard setAside(rest) else { return false }
        case .absent:
            guard KeychainHelper.dashboardRegistryIsAbsent else { return false }
        case .registry:
            break
        }
        // A save from a locked launch may race ahead of foreground recovery.
        var registry = registry
        if stored.registry?.removedLegacyAddresses != nil,
           !KeychainHelper.legacySignInRecordsAbsent || !KeychainHelper.legacySessionIsAbsent(cookiesOnly: false) {
            registry.retainLegacyRemovals(from: stored.registry)
        }
        guard let data = try? JSONEncoder().encode(registry) else { return false }
        return KeychainHelper.saveDashboardRegistryData(data)
    }
}

// MARK: - Legacy migration

/// The pre-multi-dashboard auth state, read once from the legacy global
/// Keychain records. Every field is optional: real installs carry partial
/// state (browser-auth dashboards have no password credentials, Face ID
/// setups still carry the ticket, clean installs have nothing).
struct LegacyDashboardState: Equatable {
    var connection: HermesConnection?
    var credentials: DashboardCredentials?
    var cookieMirror: Data?
    var cloudflare: CloudflareAccessKeychainRecord?
    var rememberedDashboardURL: String?

    /// Whether anything at all was stored under the legacy layout.
    var isEmpty: Bool {
        connection == nil && credentials == nil && cookieMirror == nil && cloudflare == nil
    }

    /// The address the legacy dashboard was reached at. Password credentials
    /// are the most authoritative (they were saved against a normalized
    /// URL); the saved connection ticket and the Cloudflare origin follow;
    /// the remembered dashboard URL is the last resort. Cookies alone can
    /// never establish an address.
    var derivedDashboardURL: String? {
        if let baseURL = credentials?.baseURL, !baseURL.isEmpty { return baseURL }
        if let baseURL = connection?.baseUrl, !baseURL.isEmpty { return baseURL }
        if let origin = cloudflare?.origin, !origin.isEmpty { return origin }
        if let remembered = rememberedDashboardURL, !remembered.isEmpty { return remembered }
        return nil
    }
}

enum SavedDashboardMigration {
    /// The exact writes a migration performs, in order. Scoped records are
    /// written FIRST, the registry LAST, and legacy records are retired only
    /// after the complete new state is committed — at every crash point the
    /// old state still works and the next launch retries (or, once the
    /// registry exists, lazily finishes the retirement).
    struct Plan: Equatable {
        var dashboardID: UUID
        var normalizedURL: String
        var label: String
        var writesConnection: Bool
        var writesCredentials: Bool
        var writesCookies: Bool
        var writesCloudflare: Bool
        /// True when the legacy chat-resume server identity (a URL) should be
        /// relabeled to the dashboard UUID so the upgrade does not trigger a
        /// one-time runtime teardown.
        var relabelsServerIdentity: Bool
        var createsRegistry: Bool
        var retiresLegacy: Bool

        static let none = Plan(
            dashboardID: UUID(),
            normalizedURL: "",
            label: "",
            writesConnection: false,
            writesCredentials: false,
            writesCookies: false,
            writesCloudflare: false,
            relabelsServerIdentity: false,
            createsRegistry: false,
            retiresLegacy: false
        )
    }

    enum Outcome: Equatable {
        /// A registry already existed: nothing to do (legacy leftovers are
        /// retired lazily).
        case alreadyMigrated(retireLegacy: Bool)
        /// No legacy state at all: commit an empty registry so clean installs
        /// never re-run migration.
        case cleanInstall
        case migrated(Plan)
    }

    /// Pure decision function. `existingRegistry` nil means "no registry yet".
    /// `legacy` carries the current global-record state; `storedServerIdentity`
    /// is the raw chat-resume identity key value (URL-shaped in legacy
    /// builds, UUID-shaped after a relabel).
    static func outcome(
        legacy: LegacyDashboardState,
        existingRegistry: SavedDashboardRegistry?,
        storedServerIdentity: String?,
        normalizedLegacyURL: String?
    ) -> Outcome {
        if existingRegistry != nil {
            // Registry present: migration already committed. The only work
            // left is retiring whatever legacy records still exist.
            return .alreadyMigrated(retireLegacy: !legacy.isEmpty)
        }
        guard !legacy.isEmpty, let rawURL = legacy.derivedDashboardURL else {
            // Nothing to migrate (clean install, or unusable fragments with
            // no address): commit the empty registry so this branch never
            // re-runs, and let the caller retire whatever fragments exist.
            return legacy.isEmpty ? .cleanInstall : .alreadyMigrated(retireLegacy: true)
        }
        let normalized = normalizedLegacyURL
            ?? (try? ConnectionURLPolicy.normalizedBaseURL(rawURL))
            ?? rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = SavedDashboardLabel.derive(from: normalized)
        // Relabel the server identity only when it currently names THIS
        // address (the common upgrade path). A stored identity for a
        // different URL means the user last used another server; leave it —
        // the next connection boundary handles the switch.
        let identityMatchesURL = storedServerIdentity
            .flatMap(AppState.normalizedChatResumeServerIdentity) == normalized
            || storedServerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        return .migrated(Plan(
            dashboardID: UUID(),
            normalizedURL: normalized,
            label: label,
            writesConnection: legacy.connection != nil,
            writesCredentials: legacy.credentials != nil,
            writesCookies: legacy.cookieMirror != nil,
            writesCloudflare: legacy.cloudflare != nil,
            relabelsServerIdentity: identityMatchesURL,
            createsRegistry: true,
            retiresLegacy: true
        ))
    }
}

// MARK: - Orchestrator

@MainActor
enum SavedDashboardMigrator {
    /// Loads the registry, running the legacy migration when no registry
    /// exists yet. Called once per launch, before AppState hydrates its
    /// connection. Idempotent, retryable, and crash-safe by construction:
    /// see `SavedDashboardMigration.outcome`.
    static func loadRegistry(defaults: UserDefaults = .standard) -> SavedDashboardRegistry {
        let stored = SavedDashboardRegistryStore.read()
        switch stored {
        case .unreadable(let record):
            // A record this build can't read at all (a newer build's, or
            // damaged) is not no record: nothing is migrated or saved over
            // it, and it's set aside for a build that can (issue 4706).
            // Dashboards added meanwhile are saved beside it.
            SavedDashboardRegistryStore.setAside(record)
            return SavedDashboardRegistry()
        case .partly(_, let rest):
            SavedDashboardRegistryStore.setAside(rest)
        case .absent:
            // A temporarily unreadable registry may contain a removal veto.
            guard KeychainHelper.dashboardRegistryIsAbsent else { return SavedDashboardRegistry() }
        case .registry:
            break
        }
        defer {
            // A refused delete or an uncertain read keeps the veto for the
            // next launch. Only confirmed absence retires it.
            for key in [cancelledSessionKey, cancelledCookiesKey] where defaults.bool(forKey: key) {
                if KeychainHelper.legacySessionIsAbsent(cookiesOnly: key == cancelledCookiesKey) {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        // A failed read can hide a removal even when the main list is readable.
        guard let aside = SavedDashboardRegistryStore.readableSetAside() else {
            return stored.registry ?? SavedDashboardRegistry()
        }
        // Non-JSON debris cannot own a session or a veto. On an upgrade
        // with no main record the legacy ticket must still migrate.
        let read = stored.registry ?? (SavedDashboardRegistryStore.mayRestoreSetAside(aside) ? SavedDashboardRegistry() : nil)
        // An empty registry beside an old password is an upgrade that ran on
        // a locked phone with only that password saved, which it couldn't
        // read: migrate again now that it can.
        // Not when that registry is only what this build could read of it,
        // or dashboards are set aside: the password may be one's it couldn't.
        // A record set aside that no build could restore doesn't hold it.
        if let read,
           !(read.dashboards.isEmpty && read.removedLegacyAddresses == nil && !legacyMayBelongElsewhere(stored)
             && KeychainHelper.loadCredentials() != nil) {
            // What an earlier build set aside and this one can read is back.
            var existing = SavedDashboardRegistryStore.restoringSetAside(into: read)
            // The password record is adoptLeftoverCredentials' to retire:
            // still unreadable, it waits for a load that can read it. While
            // dashboards are set aside, or still in the main record when
            // setting them aside failed, it may be one of theirs.
            // Read after the restore above: once every record is back, an
            // unmatched password belongs to nothing.
            guard let remaining = SavedDashboardRegistryStore.readableSetAside() else { return existing }
            for record in remaining { existing.retainLegacyRemovals(from: SavedDashboardRegistryStore.decode(record).registry) }
            let keeping = legacyMayBelongElsewhere(stored)
            adoptLeftoverCredentials(into: existing, keepingUnmatched: keeping)
            // The old ticket, cookies and Cloudflare token may be a set-aside
            // dashboard's too: they wait with the password (issue 4710).
            let cloudflareMayGo = adoptLeftoverCloudflare(into: existing, keepingUnmatched: keeping)
            if !keeping {
                let pending = retryLegacySession(in: &existing, defaults: defaults)
                if !LegacyDashboardReader.read(defaults: defaults).isEmpty {
                    LegacyDashboardReader.retireLegacy(
                        keepingCredentials: true, keepingCloudflare: !cloudflareMayGo, pending: pending
                    )
                }
            }
            if existing.removedLegacyAddresses != nil, KeychainHelper.legacySignInRecordsAbsent,
               KeychainHelper.legacySessionIsAbsent(cookiesOnly: false) {
                existing.removedLegacyAddresses = nil
                SavedDashboardRegistryStore.save(existing)
            }
            return existing
        }
        var legacy = LegacyDashboardReader.read(defaults: defaults)
        // An initial registry write may itself have failed. The next
        // migration would allocate a new UUID, but the veto belongs to the
        // single legacy source, not to its intended destination.
        let sessionCancelled = defaults.bool(forKey: cancelledSessionKey)
        if sessionCancelled || defaults.bool(forKey: cancelledCookiesKey) {
            if sessionCancelled { legacy.connection = nil }
            legacy.cookieMirror = nil
            KeychainHelper.retireLegacySession(keepingTicket: !sessionCancelled, keepingCookies: false)
        }
        let outcome = SavedDashboardMigration.outcome(
            legacy: legacy,
            existingRegistry: nil,
            storedServerIdentity: defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            normalizedLegacyURL: nil
        )
        switch outcome {
        case .alreadyMigrated(let retireLegacy):
            // Unreachable with a nil registry except for the fragment branch:
            // commit the empty registry so the decision is terminal, and
            // retire the unusable fragments.
            if retireLegacy {
                LegacyDashboardReader.retireLegacy(keepingCredentials: legacy.credentials == nil)
            }
            let registry = SavedDashboardRegistry()
            SavedDashboardRegistryStore.save(registry)
            return registry
        case .cleanInstall:
            let registry = SavedDashboardRegistry()
            SavedDashboardRegistryStore.save(registry)
            return registry
        case .migrated(let plan):
            return execute(plan: plan, legacy: legacy, defaults: defaults)
        }
    }

    /// Applies a migration plan. Ordering is load-bearing: every dashboard-
    /// scoped secure record is written before the registry commits, and the
    /// legacy records are deleted only after the registry is durable.
    static func execute(
        plan: SavedDashboardMigration.Plan,
        legacy: LegacyDashboardState,
        defaults: UserDefaults
    ) -> SavedDashboardRegistry {
        var copiedTicket = true
        if let connection = legacy.connection, plan.writesConnection {
            copiedTicket = KeychainHelper.saveConnection(connection, dashboardID: plan.dashboardID)
        }
        // A copy the Keychain refused keeps its old record (issue 4972): the
        // password waits for adoptLeftoverCredentials, the Cloudflare token
        // for adoptLeftoverCloudflare, as an unreadable password already does.
        var copiedCredentials = true
        if let credentials = legacy.credentials, plan.writesCredentials {
            copiedCredentials = KeychainHelper.saveCredentials(credentials, dashboardID: plan.dashboardID)
        }
        var copiedCookies = true
        if let cookies = legacy.cookieMirror, plan.writesCookies {
            copiedCookies = KeychainHelper.saveDashboardCookies(cookies, dashboardID: plan.dashboardID)
        }
        var copiedCloudflare = true
        if let cloudflare = legacy.cloudflare, plan.writesCloudflare {
            // Bound to the dashboard's own spelling of its address when the
            // token is for the same listener (":443", host case), so the
            // scoped read's exact origin check finds it, as
            // adoptLeftoverCloudflare does (#4978). A token for another
            // address keeps its origin and stays unread, as before.
            let record = SavedDashboardAddress.isSameListener(cloudflare.origin, plan.normalizedURL)
                ? CloudflareAccessKeychainRecord(
                    clientID: cloudflare.clientID, clientSecret: cloudflare.clientSecret, origin: plan.normalizedURL
                )
                : cloudflare
            copiedCloudflare = KeychainHelper.saveCloudflareKeychainRecord(record, dashboardID: plan.dashboardID)
        }
        if plan.relabelsServerIdentity {
            defaults.set(plan.dashboardID.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        }
        var dashboard = SavedDashboard(
            id: plan.dashboardID,
            label: plan.label,
            normalizedURL: plan.normalizedURL
        )
        if !copiedTicket || !copiedCookies {
            dashboard.pendingLegacySession = .init(url: plan.normalizedURL, ticket: !copiedTicket, cookies: !copiedCookies)
        }
        let registry = SavedDashboardRegistry(
            activeDashboardID: plan.dashboardID,
            dashboards: [dashboard]
        )
        // Not saved (a record there it can't set aside): the legacy records
        // stay for the next launch to migrate again.
        guard SavedDashboardRegistryStore.save(registry) else {
            // Until commit even copies that landed have live global sources.
            // An explicit sign-out must be able to cancel those as well.
            var unsaved = registry
            if plan.writesConnection || plan.writesCookies {
                unsaved.dashboards[0].pendingLegacySession = .init(
                    url: plan.normalizedURL, ticket: plan.writesConnection, cookies: plan.writesCookies
                )
            }
            return unsaved
        }
        if plan.retiresLegacy {
            // A password not read here may only be unreadable: earlier
            // builds saved it readable only while unlocked, and a call can
            // launch Conduit on a locked phone. It stays until a later load
            // reads it (adoptLeftoverCredentials).
            LegacyDashboardReader.retireLegacy(
                keepingCredentials: legacy.credentials == nil || !copiedCredentials,
                keepingCloudflare: !copiedCloudflare, pending: dashboard.pendingLegacySession
            )
        }
        return registry
    }

    // A sign-out can meet both a refused registry save and a refused
    // delete. A nonsecret veto survives that launch; it can only prevent a
    // retry, never authorize one. There is only one legacy session.
    static let cancelledSessionKey = "conduit.cancelledLegacySession"
    static let cancelledCookiesKey = "conduit.cancelledLegacyCookies"

    /// The one migration owner may no longer be active. A removed or moved
    /// dashboard never gives its former session to a replacement (#5024).
    private static func retryLegacySession(
        in registry: inout SavedDashboardRegistry, defaults: UserDefaults
    ) -> SavedDashboard.PendingLegacySession? {
        guard let index = registry.dashboards.firstIndex(where: { $0.pendingLegacySession != nil }),
              var pending = registry.dashboards[index].pendingLegacySession else { return nil }
        let dashboard = registry.dashboards[index]
        if !defaults.bool(forKey: cancelledSessionKey),
           SavedDashboardAddress.isSameListener(pending.url, dashboard.normalizedURL) {
            if defaults.bool(forKey: cancelledCookiesKey) { pending.cookies = false }
            KeychainHelper.retryLegacySession(&pending, dashboardID: dashboard.id)
        } else {
            pending.ticket = false
            pending.cookies = false
        }
        let remaining = pending.ticket || pending.cookies ? pending : nil
        if remaining != dashboard.pendingLegacySession {
            registry.dashboards[index].pendingLegacySession = remaining
            SavedDashboardRegistryStore.save(registry)
        }
        return remaining
    }

    /// Whether the legacy records may belong to a dashboard this build
    /// can't read yet: one still in the main record (`stored` partly read)
    /// or set aside where a build could restore it. Launch and the
    /// foreground retry decide by it alike (issue 4710).
    static func legacyMayBelongElsewhere(_ stored: SavedDashboardRegistryStore.Stored = SavedDashboardRegistryStore.read()) -> Bool {
        stored.isPartly || SavedDashboardRegistryStore.mayRestoreSetAside
    }

    /// A legacy password left by a migration that ran on a locked phone
    /// joins the dashboard saved for its address, unless that dashboard
    /// has a password of its own by now. Once read, the legacy record goes,
    /// unless no dashboard saved has its address and it's `keepingUnmatched`
    /// (dashboards set aside may hold it).
    static func adoptLeftoverCredentials(into registry: SavedDashboardRegistry, keepingUnmatched: Bool = false) {
        guard let credentials = KeychainHelper.loadCredentials() else { return }
        if registry.removedLegacyOwner(of: credentials.baseURL) {
            guard !keepingUnmatched else { return }
            KeychainHelper.clearCredentials()
            return
        }
        let normalized = (try? ConnectionURLPolicy.normalizedBaseURL(credentials.baseURL))
            ?? credentials.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dashboardID = registry.dashboardID(atNormalizedURL: normalized) else {
            if !keepingUnmatched && registry.removedLegacyAddresses == nil { KeychainHelper.clearCredentials() }
            return
        }
        // A copy the Keychain refused keeps the only one for the next try
        // (issue 4972).
        if KeychainHelper.loadCredentials(dashboardID: dashboardID) == nil,
           !KeychainHelper.saveCredentials(credentials, dashboardID: dashboardID) {
            return
        }
        KeychainHelper.clearCredentials()
    }

    /// A legacy password, or with `cloudflare` a Cloudflare token, kept for
    /// a dashboard's address because its copy was refused goes when the
    /// dashboard's own is cleared (a sign-out, a removal), so a later load
    /// never adopts it back (issue 4972). A password the Keychain can't
    /// read now stays, as it does for adoptLeftoverCredentials.
    static func forgetLeftovers(atNormalizedURL url: String, password: Bool = true, cloudflare: Bool) {
        if password, let credentials = KeychainHelper.loadCredentials(),
           SavedDashboardAddress.isSameListener((try? ConnectionURLPolicy.normalizedBaseURL(credentials.baseURL)) ?? credentials.baseURL, url) {
            KeychainHelper.clearCredentials()
        }
        if cloudflare, let record = KeychainHelper.loadCloudflareKeychainRecord(),
           SavedDashboardAddress.isSameListener(record.origin, url) {
            KeychainHelper.clearCloudflareAccess()
        }
    }

    /// The Cloudflare token a migration couldn't copy joins the dashboard
    /// saved for its address, bound to that dashboard's own spelling of it,
    /// unless that dashboard has one of its own. Once the dashboard has a
    /// token the old record is gone, so turning the token off stays off.
    /// Keep refused copies and unmatched records during removal cleanup.
    static func adoptLeftoverCloudflare(into registry: SavedDashboardRegistry, keepingUnmatched: Bool = false) -> Bool {
        // A removal can leave a different listener's only token waiting
        // for its own row. Neither a failed read nor no match retires it.
        let keepUnmatched = registry.removedLegacyAddresses != nil
        guard let record = KeychainHelper.loadCloudflareKeychainRecord() else { return !keepUnmatched }
        if registry.removedLegacyOwner(of: record.origin) {
            guard !keepingUnmatched else { return false }
            KeychainHelper.clearCloudflareAccess()
            return true
        }
        guard let dashboard = registry.dashboard(atNormalizedURL: record.origin) else { return !keepUnmatched }
        if KeychainHelper.loadCloudflareKeychainRecord(dashboardID: dashboard.id) == nil {
            let bound = CloudflareAccessKeychainRecord(
                clientID: record.clientID, clientSecret: record.clientSecret, origin: dashboard.normalizedURL
            )
            guard KeychainHelper.saveCloudflareKeychainRecord(bound, dashboardID: dashboard.id) else { return false }
        }
        KeychainHelper.clearCloudflareAccess()
        return true
    }
}

/// Reads and retires the legacy global auth records. Kept separate from the
/// KeychainHelper scoped APIs so the multi-server paths can never accidentally
/// reach for global state: only migration and lazy cleanup touch these.
enum LegacyDashboardReader {
    static func read(defaults: UserDefaults) -> LegacyDashboardState {
        LegacyDashboardState(
            connection: KeychainHelper.loadConnection(),
            credentials: KeychainHelper.loadCredentials(),
            cookieMirror: KeychainHelper.loadDashboardCookies(),
            cloudflare: KeychainHelper.loadCloudflareKeychainRecord(),
            rememberedDashboardURL: defaults.string(forKey: "conduit.dashboardURL")
        )
    }

    /// Deletes the legacy global records. The installation-wide push
    /// registration is deliberately untouched: push pairing is per-device,
    /// not per-dashboard.
    static func retireLegacy(
        keepingCredentials: Bool = false, keepingCloudflare: Bool = false,
        pending: SavedDashboard.PendingLegacySession? = nil
    ) {
        KeychainHelper.retireLegacySession(keepingTicket: pending?.ticket == true, keepingCookies: pending?.cookies == true)
        if !keepingCredentials {
            KeychainHelper.clearCredentials()
        }
        if !keepingCloudflare {
            KeychainHelper.clearCloudflareAccess()
        }
    }
}
