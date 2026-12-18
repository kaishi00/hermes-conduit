import Foundation

/// One store the Inbox widget reads: a profile on the dashboard in use, and
/// the name the Inbox gives it (none for the profile in use).
struct InboxWidgetSource: Codable, Equatable {
    let profile: String
    let label: String?
}

/// What the Inbox widget reads with: the dashboard in use, the stores the
/// Inbox reads on it (the profile in use, All's other profiles, each bot's)
/// and a host pass for the dashboard, made as the Pulse widget's. Conduit
/// keeps it in the notifications App Group's Keychain while an Inbox widget
/// is on the Home Screen and the plugin keeps feeds, and removes it
/// otherwise, so the widget reads the unread reports itself without Conduit
/// running.
struct InboxWidgetAccess: Codable, Equatable {
    /// The most stores one read asks, the profile in use first, the other
    /// combined dashboards' after the one in use's.
    static let maximumSources = 8

    let dashboardID: UUID
    let sources: [InboxWidgetSource]
    let pass: LocationHostPass
    /// The other combined dashboards whose feeds the Inbox lists beside the
    /// one in use's, each with a pass of its own; nil in an item saved
    /// before they were read, or with none.
    private let farDashboards: [InboxWidgetOtherDashboard]?

    var others: [InboxWidgetOtherDashboard] { farDashboards ?? [] }

    init(dashboardID: UUID, sources: [InboxWidgetSource], pass: LocationHostPass,
         others: [InboxWidgetOtherDashboard] = []) {
        self.dashboardID = dashboardID
        self.sources = Array(sources.prefix(Self.maximumSources))
        self.pass = pass
        var room = Self.maximumSources - self.sources.count
        var kept: [InboxWidgetOtherDashboard] = []
        for other in others where room > 0 && other.dashboardID != dashboardID && !other.sources.isEmpty {
            let sources = Array(other.sources.prefix(room))
            room -= sources.count
            kept.append(InboxWidgetOtherDashboard(dashboardID: other.dashboardID, sources: sources, pass: other.pass))
        }
        farDashboards = kept.isEmpty ? nil : kept
    }

    /// Each other dashboard's stores, as `dashboard|profile`, whatever
    /// their names or order.
    var otherStores: Set<String> {
        Set(others.flatMap { other in other.sources.map { "\(other.dashboardID.uuidString)|\($0.profile)" } })
    }
}

/// Another combined dashboard the Inbox widget reads: its stores the Inbox
/// lists (each named with that dashboard) and a host pass for it.
struct InboxWidgetOtherDashboard: Codable, Equatable {
    let dashboardID: UUID
    let sources: [InboxWidgetSource]
    let pass: LocationHostPass
}

/// What one read got from another combined dashboard, kept so a later read
/// that can't reach it keeps its count as well as its rows.
struct InboxWidgetOtherRead: Codable, Equatable {
    let dashboardID: UUID
    let profiles: [String]
    let unread: Int
    let more: Bool
}

enum InboxWidgetKeychain {
    static let account = "inbox-access.v1"

    static func load() -> InboxWidgetAccess? { WidgetAccessKeychain.load(account: account) }

    @discardableResult
    static func save(_ access: InboxWidgetAccess) -> Bool { WidgetAccessKeychain.save(access, account: account) }

    static func clear() { WidgetAccessKeychain.clear(account: account) }
}

/// An unread report as the widget shows it.
struct InboxWidgetReport: Codable, Equatable, Identifiable {
    let id: String
    let feedID: String
    let feedName: String
    let title: String
    let critical: Bool
    let at: Date
    let profile: String
    /// The store's name in the Inbox: nil for the profile in use.
    let source: String?
    /// Another combined dashboard's report; nil for the one in use's.
    var dashboardID: UUID? = nil

    /// A report row from the plugin's `GET /feeds/reports`; nil for one
    /// whose ids aren't a feed's and a report's (FeedsClient's patterns).
    init?(_ row: [String: Any], source: InboxWidgetSource, dashboardID: UUID? = nil) {
        guard let id = row["id"] as? String, InboxWidgetFeed.isReportID(id),
              let feed = row["feed"] as? String, InboxWidgetFeed.isFeedID(feed),
              let at = (row["at"] as? NSNumber)?.doubleValue else { return nil }
        self.id = id
        feedID = feed
        feedName = InboxWidgetFeed.oneLine(row["feed_name"], limit: 80)
        title = InboxWidgetFeed.oneLine(row["title"], limit: 200)
        critical = row["severity"] as? String == "critical"
        self.at = Date(timeIntervalSince1970: at)
        profile = source.profile
        self.source = source.label
        self.dashboardID = dashboardID
    }

    init(id: String, feedID: String, feedName: String, title: String, critical: Bool, at: Date,
         profile: String, source: String?, dashboardID: UUID? = nil) {
        self.id = id
        self.feedID = feedID
        self.feedName = feedName
        self.title = title
        self.critical = critical
        self.at = at
        self.profile = profile
        self.source = source
        self.dashboardID = dashboardID
    }

    /// Its store, across the dashboards read.
    var storeKey: String { dashboardID.map { "\($0.uuidString)|\(profile)" } ?? profile }
}

/// What the Inbox widget shows: the newest unread reports of the feeds that
/// aren't muted, across the stores it reads, as All unread lists them. Kept
/// as its last good read, for when the host can't be reached.
struct InboxWidgetSnapshot: Codable, Equatable {
    static let currentSchemaVersion = 1
    /// The most reports kept: the large size's rows.
    static let maximumReports = 7

    let schemaVersion: Int
    let dashboardID: UUID
    /// The stores it was read from: a read of others isn't this one's.
    let sources: [InboxWidgetSource]
    let appLanguage: String
    let reports: [InboxWidgetReport]
    /// How many unread reports the stores said, at most `countLimit` each.
    let unread: Int
    /// A store had more than it counted: the count reads "more than".
    let more: Bool
    let readAt: Date
    /// The pass stopped working: Conduit must be opened to sign in again.
    let needsConduit: Bool
    /// What each other combined dashboard gave (its rows are in `reports`,
    /// its count in `unread`); nil when none was read.
    var others: [InboxWidgetOtherRead]? = nil
    /// Whether the one in use's own stores had more than they counted, kept
    /// apart from `more` so another dashboard's going leaves it standing
    /// (Greptile on #4844); nil in a read from before it was kept.
    var ownStoresMore: Bool? = nil

    init(dashboardID: UUID, sources: [InboxWidgetSource], appLanguage: String, reports: [InboxWidgetReport],
         unread: Int, more: Bool, readAt: Date, needsConduit: Bool = false,
         others: [InboxWidgetOtherRead]? = nil, ownStoresMore: Bool? = nil) {
        schemaVersion = Self.currentSchemaVersion
        self.dashboardID = dashboardID
        self.sources = sources
        self.appLanguage = appLanguage
        self.reports = Array(reports.prefix(Self.maximumReports))
        self.unread = unread
        self.more = more
        self.readAt = readAt
        self.needsConduit = needsConduit
        self.others = others
        self.ownStoresMore = ownStoresMore
    }

    /// Read from the stores the access names, on its dashboard: after a
    /// store is added or left out, or All turned off, an older read isn't
    /// shown. A store is its profile: one renamed, or the stores reordered,
    /// is still this read's (shown relabeled).
    func showing(_ access: InboxWidgetAccess) -> Bool {
        dashboardID == access.dashboardID && InboxWidgetFeed.sameStores(sources, access.sources)
    }

    /// This read under the access's store names: a renamed store's reports
    /// show its new name.
    /// Another combined dashboard's rows and count go once the access no
    /// longer reads the same stores there.
    func relabeled(_ access: InboxWidgetAccess) -> InboxWidgetSnapshot {
        let kept = (others ?? []).filter { read in
            access.others.first { $0.dashboardID == read.dashboardID }
                .map { Set($0.sources.map(\.profile)) == Set(read.profiles) } ?? false
        }
        let keptIDs = Set(kept.map(\.dashboardID))
        var labels = Dictionary(access.sources.map { ($0.profile, $0.label) }, uniquingKeysWith: { first, _ in first })
        for other in access.others {
            for source in other.sources { labels["\(other.dashboardID.uuidString)|\(source.profile)"] = source.label }
        }
        let reports = reports.filter { $0.dashboardID.map(keptIDs.contains) ?? true }.map {
            InboxWidgetReport(id: $0.id, feedID: $0.feedID, feedName: $0.feedName, title: $0.title,
                              critical: $0.critical, at: $0.at, profile: $0.profile,
                              source: labels[$0.storeKey] ?? $0.source, dashboardID: $0.dashboardID)
        }
        let gone = (others ?? []).filter { !keptIDs.contains($0.dashboardID) }
        let unread = gone.reduce(unread) { $0 - $1.unread }
        return InboxWidgetSnapshot(dashboardID: dashboardID, sources: access.sources, appLanguage: appLanguage,
                                   reports: reports, unread: max(0, unread),
                                   more: gone.isEmpty ? more : (ownMore || kept.contains { $0.more }),
                                   readAt: readAt, needsConduit: needsConduit, others: kept.isEmpty ? nil : kept,
                                   ownStoresMore: ownStoresMore)
    }

    /// Whether the one in use's stores had more than they counted.
    private var ownMore: Bool { ownStoresMore ?? (more && !(others ?? []).contains { $0.more }) }

    func with(needsConduit: Bool) -> InboxWidgetSnapshot {
        InboxWidgetSnapshot(dashboardID: dashboardID, sources: sources, appLanguage: appLanguage, reports: reports,
                            unread: unread, more: more, readAt: readAt, needsConduit: needsConduit, others: others,
                            ownStoresMore: ownStoresMore)
    }
}

/// The widget's reports from the plugin's `GET /feeds/reports` (plugin
/// 0.258.0), the route the Inbox's All unread reads, so the two never
/// disagree.
enum InboxWidgetFeed {
    static let path = "/api/plugins/conduit_push/feeds/reports"
    /// The most each store's read counts; the count says "more than" past it.
    static let countLimit = 99

    static func path(profile: String) -> String {
        LocationHostClient.withProfile("\(path)?unread=true&unmuted=true&limit=\(countLimit)", profile: profile)
    }

    static func isFeedID(_ value: String) -> Bool {
        value.range(of: #"^f_[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }

    static func isReportID(_ value: String) -> Bool {
        value.range(of: #"^r_[0-9a-f]{16}$"#, options: .regularExpression) != nil
    }

    static func oneLine(_ value: Any?, limit: Int) -> String {
        let words = ((value as? String) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count <= limit ? words : String(words.prefix(limit - 1)) + "…"
    }

    /// An answer with no list of reports: not a page, so the read fails
    /// and the last one stays, rather than reading as nothing unread.
    struct MalformedPage: Error {}

    /// One store's answer: its reports and whether it had more than it sent.
    static func page(from answer: [String: Any], source: InboxWidgetSource,
                     dashboardID: UUID? = nil) throws -> (reports: [InboxWidgetReport], more: Bool) {
        guard let rows = answer["reports"] as? [[String: Any]] else { throw MalformedPage() }
        let more = answer["next"] is String
        return (rows.compactMap { InboxWidgetReport($0, source: source, dashboardID: dashboardID) }, more)
    }

    /// Newest first, a report's id breaking a tie, as the plugin orders them.
    static func newestFirst(_ one: InboxWidgetReport, _ two: InboxWidgetReport) -> Bool {
        one.at != two.at ? one.at > two.at : (one.id != two.id ? one.id > two.id : one.storeKey < two.storeKey)
    }

    /// One dashboard's stores, read with its pass: a profile gone since
    /// Conduit saved the list (404, not the first) has no reports.
    static func pages(_ sources: [InboxWidgetSource], pass: LocationHostPass, dashboardID: UUID?,
                      request: (LocationHostPass, String) async throws -> [String: Any]) async throws
        -> [(reports: [InboxWidgetReport], more: Bool)] {
        var pages: [(reports: [InboxWidgetReport], more: Bool)] = []
        for source in sources {
            do {
                pages.append(try page(from: try await request(pass, path(profile: source.profile)),
                                      source: source, dashboardID: dashboardID))
            } catch LocationHostError.http(status: 404, detail: _) where source != sources.first {
                continue
            }
        }
        return pages
    }

    /// The other combined dashboards' unread reports, each read with its
    /// own pass. One that can't be read now (unreachable, signed out, a
    /// store failing) keeps what the last read got from it, rows and count,
    /// rather than a smaller count that would read as reports taken care
    /// of; it never fails the one in use's read.
    static func readOthers(_ access: InboxWidgetAccess, previous: InboxWidgetSnapshot?,
                           request: (LocationHostPass, String) async throws -> [String: Any]) async
        -> (reports: [InboxWidgetReport], reads: [InboxWidgetOtherRead]) {
        var reports: [InboxWidgetReport] = []
        var reads: [InboxWidgetOtherRead] = []
        for other in access.others {
            do {
                let all = merged(try await pages(other.sources, pass: other.pass, dashboardID: other.dashboardID,
                                                 request: request))
                reports += all.reports
                reads.append(InboxWidgetOtherRead(dashboardID: other.dashboardID, profiles: other.sources.map(\.profile),
                                                  unread: all.unread, more: all.more))
            } catch {
                guard let kept = previous?.others?.first(where: { $0.dashboardID == other.dashboardID }) else { continue }
                reports += previous?.reports.filter { $0.dashboardID == other.dashboardID } ?? []
                reads.append(kept)
            }
        }
        return (reports, reads)
    }

    /// The stores' pages as one: newest first (a report's id breaking a
    /// tie, as the plugin orders them), their counts summed.
    static func merged(_ pages: [(reports: [InboxWidgetReport], more: Bool)]) -> (reports: [InboxWidgetReport], unread: Int, more: Bool) {
        let all = pages.flatMap(\.reports).sorted(by: newestFirst)
        return (all, all.count, pages.contains { $0.more })
    }

    /// The unread reports of every store the access names, read with its
    /// pass and kept as the last good read; that read when the host can't
    /// be reached, and nothing when Conduit hasn't given the widget a pass.
    /// A store that can't be read leaves the read as the last one: a
    /// partial count would read as reports taken care of. A pass refused as
    /// signed out after Conduit saved a renewed one is read once more with
    /// the renewed pass (`retried`), as the Plan limits widget does.
    static func read(access: InboxWidgetAccess?, store: InboxWidgetStore?, language: String,
                     currentAccess: () -> InboxWidgetAccess?,
                     retried: Bool = false,
                     request: (LocationHostPass, String) async throws -> [String: Any]) async -> InboxWidgetSnapshot? {
        guard let access else {
            // Conduit took the pass away: nothing of it stays on disk.
            store?.remove()
            return nil
        }
        let previous = store?.read().flatMap { $0.showing(access) ? $0.relabeled(access) : nil }
        let pages: [(reports: [InboxWidgetReport], more: Bool)]
        do {
            pages = try await self.pages(access.sources, pass: access.pass, dashboardID: nil, request: request)
        } catch LocationHostError.signInRequired {
            guard let current = currentAccess(), stillShows(access, current) else { return nil }
            if current.pass.headers != access.pass.headers {
                guard !retried else { return previous?.relabeled(current) }
                return await read(access: current, store: store, language: language,
                                  currentAccess: currentAccess, retried: true, request: request)
            }
            return previous?.relabeled(current).with(needsConduit: true)
                ?? InboxWidgetSnapshot(dashboardID: current.dashboardID, sources: current.sources, appLanguage: language,
                                       reports: [], unread: 0, more: false, readAt: Date(), needsConduit: true)
        } catch {
            guard let current = currentAccess(), stillShows(access, current) else { return nil }
            return previous?.relabeled(current)
        }
        // Conduit took the pass away, moved to another dashboard or changed
        // the stores meanwhile: this answer is no longer the widget's to show.
        // A store renamed meanwhile shows its new name.
        let far = await readOthers(access, previous: previous, request: request)
        guard let current = currentAccess(), stillShows(access, current) else { return nil }
        let all = merged(pages)
        let reports = (all.reports + far.reports).sorted(by: newestFirst)
        let unread = far.reads.reduce(all.unread) { total, read in
            let (sum, overflow) = total.addingReportingOverflow(read.unread)
            return overflow ? Int.max : sum
        }
        let snapshot = InboxWidgetSnapshot(dashboardID: access.dashboardID, sources: access.sources,
                                           appLanguage: language, reports: reports, unread: unread,
                                           more: all.more || far.reads.contains { $0.more }, readAt: Date(),
                                           others: far.reads.isEmpty ? nil : far.reads,
                                           ownStoresMore: all.more).relabeled(current)
        try? store?.write(snapshot)
        return snapshot
    }

    /// Conduit still keeps a pass for the dashboard and stores a read was
    /// made for: one saved again for them (a renewed sign-in) leaves the
    /// read the widget's; another dashboard, other stores or none doesn't.
    /// Nor does another profile in use (the first store): only the others
    /// may be gone without failing the read, so one read with another first
    /// may have skipped the new one's.
    static func stillShows(_ access: InboxWidgetAccess, _ current: InboxWidgetAccess?) -> Bool {
        guard let current else { return false }
        return current.dashboardID == access.dashboardID && sameStores(current.sources, access.sources)
            && current.sources.first?.profile == access.sources.first?.profile
            && current.otherStores == access.otherStores
    }

    /// The same stores, whatever their names or order: a store is its profile.
    static func sameStores(_ one: [InboxWidgetSource], _ two: [InboxWidgetSource]) -> Bool {
        Set(one.map(\.profile)) == Set(two.map(\.profile))
    }
}

/// The widget's last good read, in the launcher App Group. Only the widget
/// writes it; Conduit removes it with the access item.
struct InboxWidgetStore {
    static let filename = "inbox-v1.json"
    private let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    static var production: InboxWidgetStore? {
        guard let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: WidgetSnapshotStore.appGroup) else { return nil }
        return InboxWidgetStore(directory: directory)
    }

    private var url: URL { directory.appendingPathComponent(Self.filename) }

    func read() -> InboxWidgetSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(InboxWidgetSnapshot.self, from: data),
              snapshot.schemaVersion == InboxWidgetSnapshot.currentSchemaVersion else { return nil }
        return snapshot
    }

    func write(_ snapshot: InboxWidgetSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Whether there was one to remove.
    @discardableResult
    func remove() -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        return (try? fileManager.removeItem(at: url)) != nil
    }
}

/// The Inbox widget's tap on a report: it opens on its dashboard and
/// profile, as its push's tap does.
struct InboxWidgetLink: Hashable {
    let dashboardID: UUID
    let profile: String
    let feedID: String
    let reportID: String

    init(dashboardID: UUID, report: InboxWidgetReport) {
        self.dashboardID = dashboardID
        profile = report.profile
        feedID = report.feedID
        reportID = report.id
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "conduit", components.host?.lowercased() == "widget",
              components.percentEncodedPath == "/inbox",
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil else { return nil }
        let items = components.queryItems ?? []
        let known: Set<String> = ["dashboard", "profile", "feed", "report"]
        guard items.count == known.count, Set(items.map(\.name)) == known,
              items.allSatisfy({ $0.value != nil }) else { return nil }
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        guard let dashboard = values["dashboard"].flatMap(UUID.init(uuidString:)),
              let profile = values["profile"], !profile.isEmpty, profile.count <= 512,
              let feed = values["feed"], InboxWidgetFeed.isFeedID(feed),
              let report = values["report"], InboxWidgetFeed.isReportID(report) else { return nil }
        dashboardID = dashboard
        self.profile = profile
        feedID = feed
        reportID = report
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = "conduit"
        components.host = "widget"
        components.path = "/inbox"
        components.queryItems = [
            URLQueryItem(name: "dashboard", value: dashboardID.uuidString),
            URLQueryItem(name: "profile", value: profile),
            URLQueryItem(name: "feed", value: feedID),
            URLQueryItem(name: "report", value: reportID),
        ]
        return components.url!
    }
}
