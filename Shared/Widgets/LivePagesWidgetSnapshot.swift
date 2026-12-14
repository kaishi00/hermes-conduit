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

        init(workspace: WidgetWorkspaceID, slug: String, title: String, summary: String, version: Int, updated: Date?) {
            self.slug = slug
            // Picker identity survives renames and republishes. A tap carries
            // no title, profile or path supplied by the page.
            let key = "\(workspace.dashboardID.uuidString)/\(workspace.profile)/\(slug)"
            id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            self.title = Self.oneLine(title, limit: 120)
            self.summary = Self.oneLine(summary, limit: 280)
            self.version = version
            self.updated = updated
        }
    }

    let workspace: WidgetWorkspaceID
    let pages: [Page]

    /// PagesClient supplies newest first. Keep a bounded picker and a
    /// single row per identity, even for a malformed duplicate listing.
    init(workspace: WidgetWorkspaceID, pages: [Page]) {
        self.workspace = workspace
        var seen = Set<String>()
        var unique: [Page] = []
        for page in pages where seen.insert(page.id).inserted {
            unique.append(page)
            if unique.count == 100 { break }
        }
        self.pages = unique
    }

    func resolve(_ link: LivePagesWidgetLink, in current: WidgetWorkspaceID?) -> Page? {
        guard workspace == current else { return nil }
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

    static func read(from url: URL? = production) -> Self? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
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

    init(page: LivePagesWidgetSnapshot.Page) { id = page.id }

    init?(url: URL) {
        let raw = url.absoluteString
        guard raw.hasPrefix(Self.prefix) else { return nil }
        let key = String(raw.dropFirst(Self.prefix.count))
        guard key == Self.list.id || (key.utf8.count == 64 && key.allSatisfy({ "0123456789abcdef".contains($0) })) else { return nil }
        id = key
    }

    var url: URL { URL(string: Self.prefix + id)! }
}
