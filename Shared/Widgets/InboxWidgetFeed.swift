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
    /// The most stores one read asks, the profile in use first.
    static let maximumSources = 8

    let dashboardID: UUID
    let sources: [InboxWidgetSource]
    let pass: LocationHostPass

    init(dashboardID: UUID, sources: [InboxWidgetSource], pass: LocationHostPass) {
        self.dashboardID = dashboardID
        self.sources = Array(sources.prefix(Self.maximumSources))
        self.pass = pass
    }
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

    /// A report row from the plugin's `GET /feeds/reports`; nil for one
    /// whose ids aren't a feed's and a report's (FeedsClient's patterns).
    init?(_ row: [String: Any], source: InboxWidgetSource) {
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
    }

    init(id: String, feedID: String, feedName: String, title: String, critical: Bool, at: Date,
         profile: String, source: String?) {
        self.id = id
        self.feedID = feedID
        self.feedName = feedName
        self.title = title
        self.critical = critical
        self.at = at
        self.profile = profile
        self.source = source
    }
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

    init(dashboardID: UUID, sources: [InboxWidgetSource], appLanguage: String, reports: [InboxWidgetReport],
         unread: Int, more: Bool, readAt: Date, needsConduit: Bool = false) {
        schemaVersion = Self.currentSchemaVersion
        self.dashboardID = dashboardID
        self.sources = sources
        self.appLanguage = appLanguage
        self.reports = Array(reports.prefix(Self.maximumReports))
        self.unread = unread
        self.more = more
        self.readAt = readAt
        self.needsConduit = needsConduit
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
    func relabeled(_ access: InboxWidgetAccess) -> InboxWidgetSnapshot {
        guard sources != access.sources else { return self }
        let labels = Dictionary(access.sources.map { ($0.profile, $0.label) }, uniquingKeysWith: { first, _ in first })
        let reports = reports.map {
            InboxWidgetReport(id: $0.id, feedID: $0.feedID, feedName: $0.feedName, title: $0.title,
                              critical: $0.critical, at: $0.at, profile: $0.profile,
                              source: labels[$0.profile] ?? $0.source)
        }
        return InboxWidgetSnapshot(dashboardID: dashboardID, sources: access.sources, appLanguage: appLanguage,
                                   reports: reports, unread: unread, more: more, readAt: readAt,
                                   needsConduit: needsConduit)
    }

    func with(needsConduit: Bool) -> InboxWidgetSnapshot {
        InboxWidgetSnapshot(dashboardID: dashboardID, sources: sources, appLanguage: appLanguage, reports: reports,
                            unread: unread, more: more, readAt: readAt, needsConduit: needsConduit)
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
    static func page(from answer: [String: Any], source: InboxWidgetSource) throws -> (reports: [InboxWidgetReport], more: Bool) {
        guard let rows = answer["reports"] as? [[String: Any]] else { throw MalformedPage() }
        let more = answer["next"] is String
        return (rows.compactMap { InboxWidgetReport($0, source: source) }, more)
    }

    /// The stores' pages as one: newest first (a report's id breaking a
    /// tie, as the plugin orders them), their counts summed.
    static func merged(_ pages: [(reports: [InboxWidgetReport], more: Bool)]) -> (reports: [InboxWidgetReport], unread: Int, more: Bool) {
        let all = pages.flatMap(\.reports).sorted {
            $0.at != $1.at ? $0.at > $1.at : ($0.id != $1.id ? $0.id > $1.id : $0.profile < $1.profile)
        }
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
        var pages: [(reports: [InboxWidgetReport], more: Bool)] = []
        do {
            for source in access.sources {
                do {
                    pages.append(try page(from: try await request(access.pass, path(profile: source.profile)), source: source))
                } catch LocationHostError.http(status: 404, detail: _) where source != access.sources.first {
                    // A profile gone since Conduit saved the list has no reports.
                    continue
                }
            }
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
        guard let current = currentAccess(), stillShows(access, current) else { return nil }
        let all = merged(pages)
        let snapshot = InboxWidgetSnapshot(dashboardID: access.dashboardID, sources: access.sources,
                                           appLanguage: language, reports: all.reports, unread: all.unread,
                                           more: all.more, readAt: Date()).relabeled(current)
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
