import CryptoKit
import Foundation

/// A widget can display only the plain text of a page's listing. Neither
/// the document, its storage nor a dashboard pass goes to the extension.
struct LivePagesWidgetSnapshot: Codable, Equatable {
    struct Page: Codable, Identifiable, Equatable {
        let slug: String
        let id: String
        let title: String
        let summary: String
        let version: Int
        let updated: Date?

        private static func oneLine(_ value: String, limit: Int) -> String {
            let line = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
        }

        /// `host` counts the dashboard's moves to another Hermes. The first
        /// host's ids are the ones made before hosts were counted, so a pin
        /// from then keeps its page; after a move a same-slug page is another
        /// page, with another id (issue 4964).
        init(workspace: WidgetWorkspaceID, host: Int = 0, slug: String, title: String, summary: String,
             version: Int, updated: Date?) {
            self.slug = slug
            // Picker identity survives renames and republishes. A tap carries
            // no title, profile or path supplied by the page.
            var key = "\(workspace.dashboardID.uuidString)/\(workspace.profile)/\(slug)"
            if host != 0 { key += "#host-\(host)" }
            id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            self.title = Self.oneLine(title, limit: 120)
            self.summary = Self.oneLine(summary, limit: 280)
            self.version = version
            self.updated = updated
        }
    }

    let workspace: WidgetWorkspaceID
    /// Which of the dashboard's hosts listed these (see Page's `host`); a
    /// file written before hosts were counted has none, the first.
    let host: Int
    let pages: [Page]

    /// PagesClient supplies newest first. Keep a bounded picker and a
    /// single row per identity, even for a malformed duplicate listing.
    init(workspace: WidgetWorkspaceID, host: Int = 0, pages: [Page]) {
        self.workspace = workspace
        self.host = host
        var seen = Set<String>()
        var unique: [Page] = []
        for page in pages where seen.insert(page.id).inserted {
            unique.append(page)
            if unique.count == 100 { break }
        }
        self.pages = unique
    }

    private enum CodingKeys: String, CodingKey { case workspace, host, pages }

    // A persisted ID is not authoritative. Rebuild it from the owning
    // workspace and the page slug, keeping the format of existing pins.
    private struct StoredPage: Decodable {
        let slug: String
        let title: String
        let summary: String
        let version: Int
        let updated: Date?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let workspace = try values.decode(WidgetWorkspaceID.self, forKey: .workspace)
        let host = try values.decodeIfPresent(Int.self, forKey: .host) ?? 0
        var stored = try values.nestedUnkeyedContainer(forKey: .pages)
        var pages: [Page] = []
        var slugs: Set<String> = []
        while !stored.isAtEnd, pages.count < 100 {
            let row = try stored.decode(StoredPage.self)
            // Same slug grammar as PagesClient, without linking it into the widget.
            guard row.slug.range(of: #"^[a-z0-9-]{3,64}$"#, options: .regularExpression) != nil,
                  slugs.insert(row.slug).inserted else { continue }
            pages.append(Page(workspace: workspace, host: host, slug: row.slug, title: row.title,
                              summary: row.summary, version: row.version, updated: row.updated))
        }
        self.init(workspace: workspace, host: host, pages: pages)
    }

    func removing(_ slug: String, from owner: WidgetWorkspaceID) -> Self? {
        guard workspace == owner else { return nil }
        return Self(workspace: workspace, host: host, pages: pages.filter { $0.slug != slug })
    }

    /// A listing the dashboard's earlier host wrote opens nothing on its new one.
    func resolve(_ link: LivePagesWidgetLink, in current: WidgetWorkspaceID?, host: Int) -> Page? {
        guard workspace == current, self.host == host else { return nil }
        return pages.first { $0.id == link.id }
    }

    func selection(pin: String?, limit: Int) -> [Page] {
        if let pin { return pages.first(where: { $0.id == pin }).map { [$0] } ?? [] }
        return Array(pages.prefix(limit))
    }

    static var production: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetSnapshotStore.appGroup)?
            .appendingPathComponent("live-pages-v1.json")
    }

    enum ReadResult: Equatable {
        case available(LivePagesWidgetSnapshot)
        case unavailable
        case accessDenied

        var snapshot: LivePagesWidgetSnapshot? {
            if case let .available(snapshot) = self { return snapshot }
            return nil
        }

        /// WidgetKit chooses when to honor this; do not retry for a real
        /// empty listing, a missing file, or invalid data.
        func retryDate(from date: Date) -> Date? {
            self == .accessDenied ? date.addingTimeInterval(15 * 60) : nil
        }
    }

    static func readResult(from url: URL? = production,
                           load: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ReadResult {
        guard let url else { return .unavailable }
        let data: Data
        do {
            data = try load(url)
        } catch {
            let error = error as NSError
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? error
            if (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoPermission.rawValue)
                || (posix.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(posix.code)) {
                return .accessDenied
            }
            return .unavailable
        }
        guard let snapshot = try? JSONDecoder().decode(Self.self, from: data) else { return .unavailable }
        return .available(snapshot)
    }

    static func read(from url: URL? = production) -> Self? {
        readResult(from: url).snapshot
    }

    /// Only the app writes. Atomic replacement lets WidgetKit read the
    /// previous complete list during a refresh.
    @discardableResult
    static func replace(_ value: Self?, at url: URL? = production) throws -> Bool {
        guard let url else { return false }
        if let value {
            guard read(from: url) != value else { return false }
            try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
        } else {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            try FileManager.default.removeItem(at: url)
        }
        return true
    }
}

struct LivePagesWidgetLink: Identifiable, Equatable {
    let id: String
    static let list = LivePagesWidgetLink(id: "all")
    private static let prefix = "conduit://widget/live-pages/"

    private init(id: String) { self.id = id }

    private static func isPageID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.allSatisfy { "0123456789abcdef".contains($0) }
    }

    init(page: LivePagesWidgetSnapshot.Page) {
        id = Self.isPageID(page.id) ? page.id : Self.list.id
    }

    init?(url: URL) {
        let raw = url.absoluteString
        guard raw.hasPrefix(Self.prefix) else { return nil }
        let key = String(raw.dropFirst(Self.prefix.count))
        guard key == Self.list.id || Self.isPageID(key) else { return nil }
        id = key
    }

    /// Never nil for the ids a link can hold; optional rather than unwrapped.
    var url: URL? { URL(string: Self.prefix + id) }
}

/// A medium or large List widget keeps its browse destination even when
/// the result shrinks to a single row; row taps still open individual pages.
struct LivePagesWidgetPresentation {
    let showsList: Bool

    init(small: Bool, list: Bool, pin: String?) {
        showsList = !small && list && pin == nil
    }

    func destination(for pages: [LivePagesWidgetSnapshot.Page]) -> LivePagesWidgetLink {
        guard !showsList, let page = pages.first else { return .list }
        return LivePagesWidgetLink(page: page)
    }
}
