import Foundation

/// A Live Page: a named, self-contained HTML document Hermes publishes with
/// `conduit_page_publish` and keeps updating, as Claude's artifacts are. Each
/// publish adds a version and the older ones stay readable; the page keeps
/// a little data of its own on the host (`window.hermes.storage`), so a
/// tracker or a checklist remembers what the user did. The host's notifier
/// plugin keeps them per profile (capability `pages`). Called Pages in the
/// code and on the host, Live Pages on screen: the Artifacts list's Pages
/// chip already names the HTML files Hermes drew.
struct PageSummary: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let description: String
    let createdAt: Date?
    let updatedAt: Date?
    /// The version a page opens on.
    let current: Int
    let versionCount: Int
    /// A reply's card kept as a page (KeptCards), drawn as that card rather
    /// than as HTML.
    let isCard: Bool

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, PagesClient.isPageID(id) else { return nil }
        self.id = id
        let title = (raw["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = title.isEmpty ? id : title
        description = (raw["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        createdAt = PagesClient.date(raw["created_at"])
        updatedAt = PagesClient.date(raw["updated_at"]) ?? createdAt
        let versions = raw["versions"] as? [[String: Any]]
        current = (raw["current"] as? NSNumber)?.intValue ?? versions?.compactMap { ($0["n"] as? NSNumber)?.intValue }.max() ?? 1
        versionCount = (raw["version_count"] as? NSNumber)?.intValue ?? versions?.count ?? 1
        isCard = raw["kind"] as? String == "card"
    }
}

/// One publish of a page.
struct PageVersion: Identifiable, Equatable, Hashable {
    let number: Int
    let createdAt: Date?
    let size: Int?
    let note: String?

    var id: Int { number }

    init?(_ raw: [String: Any]) {
        guard let number = (raw["n"] as? NSNumber)?.intValue, number > 0 else { return nil }
        self.number = number
        createdAt = PagesClient.date(raw["created_at"])
        size = (raw["size"] as? NSNumber)?.intValue
        note = (raw["note"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
}

/// A page with its versions (`GET /pages/{id}`), newest first.
struct PageMeta: Equatable {
    let summary: PageSummary
    let versions: [PageVersion]

    init?(_ raw: [String: Any]) {
        guard let summary = PageSummary(raw) else { return nil }
        self.summary = summary
        versions = ((raw["versions"] as? [[String: Any]]) ?? []).compactMap(PageVersion.init)
            .sorted { $0.number > $1.number }
    }
}

/// The plugin's pages routes (`/pages`, beside `/artifacts`) for one profile,
/// whose store keeps the page: the profile in use for the list, a chat's
/// own (a bot's for its Bot Chat) for a card in it.
struct PagesClient {
    static let capability = "pages"
    static let path = "/api/plugins/conduit_push/pages"
    static let filePath = "/api/plugins/conduit_push/artifacts/file"

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]

    enum Failure: Error, Equatable {
        case malformed
        /// A data key the host would refuse (`[A-Za-z0-9._-]{1,128}`).
        case badKey
        /// The page or the version is gone from the host (404).
        case gone
        /// Over one of the host's limits (413).
        case tooLarge
    }

    let profile: String
    let request: Request
    /// Its plugin writes a card's words and tables out (CardExportAccess).
    var exports = false

    @MainActor
    func list() async throws -> [PageSummary] {
        let answer = try await send(route(), "GET")
        guard Self.isOK(answer), let rows = answer["pages"] as? [[String: Any]] else { throw Failure.malformed }
        return Self.newestFirst(rows.compactMap(PageSummary.init))
    }

    @MainActor
    func meta(_ id: String) async throws -> PageMeta {
        let answer = try await send(route(id), "GET")
        guard Self.isOK(answer), let meta = PageMeta(answer["page"] as? [String: Any] ?? answer) else {
            throw Failure.malformed
        }
        return meta
    }

    /// A version's HTML; the current one without `version`.
    @MainActor
    func html(_ id: String, version: Int? = nil) async throws -> String {
        let answer = try await send(route(id, "html", query: version.map { "v=\($0)" }), "GET")
        // The route answers text/html, which the dashboard's reader hands
        // back under `value`; a plugin that wraps it in JSON says `html`.
        guard let html = (answer["value"] as? String) ?? (answer["html"] as? String),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.malformed }
        return html
    }

    /// Keeps a chat's card as a page: a new one, or the page the same card
    /// was kept as before.
    @MainActor
    func keep(_ markup: String, sessionIDs: [String]) async throws -> PageMeta {
        let answer = try await send(route(), "POST", ["markup": markup, "sessions": Array(sessionIDs.prefix(4))])
        guard Self.isOK(answer), let meta = PageMeta(answer["page"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return meta
    }

    /// A card page's version, compiled; the current one without `version`.
    @MainActor
    func card(_ id: String, version: Int? = nil) async throws -> KeptCard {
        try Self.kept(await send(route(id, "card", query: version.map { "v=\($0)" }), "GET"))
    }

    /// A card page with its live values asked again, unless they're younger
    /// than `maxAge` seconds.
    @MainActor
    func refresh(_ id: String, maxAge: TimeInterval) async throws -> KeptCard {
        try Self.kept(await send(route(id, "refresh"), "POST", ["max_age": maxAge]))
    }

    private static func kept(_ answer: [String: Any]) throws -> KeptCard {
        guard isOK(answer), let card = KeptCard(answer["page"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return card
    }

    @MainActor
    func delete(_ id: String) async throws {
        let answer = try await send(route(id), "DELETE")
        guard Self.isOK(answer) else { throw Failure.malformed }
    }

    /// Everything the page has saved, by key.
    @MainActor
    func data(_ id: String) async throws -> [String: Any] {
        let answer = try await send(route(id, "data"), "GET")
        guard Self.isOK(answer) else { throw Failure.malformed }
        return answer["data"] as? [String: Any] ?? [:]
    }

    /// Saves `value` (any JSON) under `key`.
    @MainActor
    func setData(_ id: String, key: String, value: Any) async throws {
        guard Self.isDataKey(key) else { throw Failure.badKey }
        let answer = try await send(route(id, "data", key), "PUT", ["value": value])
        guard Self.isOK(answer) else { throw Failure.malformed }
    }

    @MainActor
    func removeData(_ id: String, key: String) async throws {
        guard Self.isDataKey(key) else { throw Failure.badKey }
        let answer = try await send(route(id, "data", key), "DELETE")
        guard Self.isOK(answer) else { throw Failure.malformed }
    }

    /// The file at `path` as this profile's Artifacts list it, or nil when
    /// no chat of the profile's lists it (`GET /artifacts/file`): what
    /// `window.hermes.openFile` may open. `exists` false is a file the host
    /// no longer has.
    @MainActor
    func file(_ path: String) async throws -> ArtifactItem? {
        guard let encoded = DashboardPath.encodedQueryComponent(path) else { throw Failure.malformed }
        let answer = try await request(DashboardPath.withExplicitProfile(Self.filePath + "?path=" + encoded, profile: profile), "GET", nil)
        guard Self.isOK(answer), let file = answer["file"] else { throw Failure.malformed }
        if file is NSNull { return nil }
        guard let row = file as? [String: Any], let item = ArtifactItem(row), item.path != nil else { throw Failure.malformed }
        return item
    }

    /// The request, with the host's 404 and 413 told apart from other failures.
    @MainActor
    private func send(_ path: String, _ method: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        do {
            return try await request(path, method, body)
        } catch DashboardTicketBridgeError.http(let status, _) where status == 404 || status == 410 {
            throw Failure.gone
        } catch DashboardTicketBridgeError.http(let status, _) where status == 413 {
            throw Failure.tooLarge
        }
    }

    /// `/pages`, or a page's route under it, for this client's profile.
    func route(_ id: String? = nil, _ parts: String..., query: String? = nil) -> String {
        var path = Self.path
        for part in ([id].compactMap { $0 } + parts) {
            path += "/" + (part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? part)
        }
        if let query { path += "?" + query }
        return DashboardPath.withExplicitProfile(path, profile: profile)
    }

    /// An answer without `ok`, or with it true, is the host's answer.
    private static func isOK(_ answer: [String: Any]) -> Bool {
        answer["ok"] as? Bool ?? true
    }

    /// The only Pages endpoint whose successful response can be raw HTML.
    static func isHTMLRoute(_ route: String, serving version: Int) -> Bool {
        guard let parts = URLComponents(string: route) else { return false }
        for item in parts.queryItems ?? [] where item.name == "v" {
            guard item.value == String(version) else { return false }
        }
        let resource = parts.percentEncodedPath
        guard resource.hasPrefix(path + "/"), resource.hasSuffix("/html") else { return false }
        return isPageID(String(resource.dropFirst(path.count + 1).dropLast("/html".count)))
    }

    /// The host's page ids: a slug and a suffix, `[a-z0-9-]{3,64}`.
    static func isPageID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9-]{3,64}$"#, options: .regularExpression) != nil
    }

    /// The keys the host keeps a page's data under.
    static func isDataKey(_ key: String) -> Bool {
        // "." and ".." would be read as path steps: `data/..` is the page's own route.
        key != "." && key != ".."
            && key.range(of: #"^[A-Za-z0-9._-]{1,128}$"#, options: .regularExpression) != nil
    }

    /// The pages, the one changed last first.
    static func newestFirst(_ pages: [PageSummary]) -> [PageSummary] {
        pages.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    /// A time as the host writes it: seconds since 1970, or ISO 8601.
    static func date(_ raw: Any?) -> Date? {
        if let number = raw as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue) }
        guard let text = raw as? String, !text.isEmpty else { return nil }
        if let seconds = Double(text) { return Date(timeIntervalSince1970: seconds) }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// One store the Live Pages list reads: a profile's pages on the
/// dashboard on screen, or on another combined dashboard through its kept
/// connection, as Artifacts' sources are.
struct PageSource: Equatable, Hashable {
    let profile: String
    /// The profile's, the bot's or the dashboard's name; nil for the profile in use.
    var label: String?
    /// Another combined dashboard's store; nil for the one on screen's.
    var dashboardID: UUID?
}

/// A page in the list, with the store that keeps it: two profiles may
/// each keep a page of the same id.
struct PageRow: Identifiable, Equatable, Hashable {
    let source: PageSource
    let page: PageSummary
    /// The list's reset it was read under: the dashboard on screen has no
    /// id of its own in `source`, so this tells its page from another
    /// dashboard's of the same profile and id after a switch.
    var listing = 0

    var id: String { "\(source.dashboardID?.uuidString ?? "")|\(source.profile)|\(page.id)" }
}

/// The Live Pages list: read from each store, searched here, a delete shown
/// at once and put back if the host refuses it.
@MainActor
final class PagesListModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var rows: [PageRow] = []
    @Published private(set) var phase: Phase = .idle
    /// The stores the rows were read for, so another profile's or
    /// dashboard's list never shows under these.
    private(set) var sources: [PageSource] = []
    private var generation = 0
    /// The pages taken off by `delete`, each with the newest read begun by
    /// the time the host deleted it (`.max` until it has): that read, or an
    /// older one, may answer with the page still listed.
    private var removed: [PageRow.ID: Int] = [:]
    private var pendingDeletes: Set<PageRow> = []

    struct ReloadReceipt {
        fileprivate let generation: Int
        fileprivate let answered: Set<PageSource>
    }
    /// Counts the resets, so a delete that answers after one leaves the
    /// next dashboard's list alone.
    private var resets = 0

    func shown(query: String) -> [PageRow] {
        Self.matching(rows, query: query)
    }

    /// The list's search: the title, the description and the store's name.
    static func matching(_ rows: [PageRow], query: String) -> [PageRow] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return rows }
        return rows.filter {
            $0.page.title.localizedCaseInsensitiveContains(words)
                || $0.page.description.localizedCaseInsensitiveContains(words)
                || ($0.source.label?.localizedCaseInsensitiveContains(words) ?? false)
        }
    }

    /// The Chats search's Live Pages: by title alone, accents and case
    /// folded as its chats are (`matchesChatSearch`).
    static func titled(_ rows: [PageRow], query: String) -> [PageRow] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return [] }
        return rows.filter { $0.page.title.matchesChatSearch(words) }
    }

    /// The rows, the page changed last first, whichever store keeps it.
    static func newestFirst(_ rows: [PageRow]) -> [PageRow] {
        rows.sorted {
            let left = $0.page.updatedAt ?? .distantPast, right = $1.page.updatedAt ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }

    /// Discovery and refresh take the same path. An unanswered capability
    /// request isn't an authoritative empty list (including on pull-to-refresh).
    func reloadAvailablePages(in app: AppState) async {
        if app.isConnected, app.notifierPlugin.state == .unknown {
            let visit = app.dashboardSwitchGeneration
            let before = generation
            await app.refreshNotifierPluginStatusOnce()
            guard !Task.isCancelled, visit == app.dashboardSwitchGeneration, before == generation else { return }
        }
        let stores = app.pageSources
        if stores.isEmpty, app.notifierPlugin.state == .unknown {
            reset()
            // Nothing here says why: the dashboard may be up and only its
            // plugin's status unanswered.
            phase = .failed(AppLocalization.string("Hermes didn’t answer. Pull down or try again.", table: .chat))
            return
        }
        await reloadPages(stores, in: app)
    }

    /// Reads every store again; a refresh keeps the rows it shows until the
    /// stores answer. A store that can't be read keeps the rows it showed,
    /// and the list fails only when none answered.
    func reload(_ sources: [PageSource], client: (PageSource) -> PagesClient) async {
        _ = await reloadWithReceipt(sources, client: client)
    }

    func reloadWithReceipt(_ sources: [PageSource], client: (PageSource) -> PagesClient) async -> ReloadReceipt? {
        generation += 1
        let reading = generation
        if self.sources != sources {
            rows = rows.filter { sources.contains($0.source) }
            self.sources = sources
        }
        if rows.isEmpty { phase = .loading }
        var read: [PageRow] = []
        var failure: Error?
        var answered: Set<PageSource> = []
        for source in sources {
            do {
                let pages = try await client(source).list()
                guard reading == generation, !Task.isCancelled else { return nil }
                read += pages.map { PageRow(source: source, page: $0, listing: resets) }
                answered.insert(source)
            } catch {
                guard reading == generation, !Task.isCancelled, !(error is CancellationError) else { return nil }
                failure = failure ?? error
                read += rows.filter { $0.source == source }
            }
        }
        guard reading == generation, !Task.isCancelled else { return nil }
        rows = Self.newestFirst(read.filter { (removed[$0.id] ?? 0) < reading })
        // A read begun after a delete is the host's word on that page.
        removed = removed.filter { $0.value >= reading }
        if let failure, answered.isEmpty {
            phase = .failed(Self.describe(failure))
        } else {
            phase = .loaded
        }
        return ReloadReceipt(generation: reading, answered: answered)
    }

    /// An empty array is an authoritative empty listing. Nil means keep
    /// the widget's last snapshot rather than publishing an optimistic one.
    func widgetPages(for profile: String, after receipt: ReloadReceipt?) -> [PageSummary]? {
        func isActive(_ source: PageSource) -> Bool {
            source.dashboardID == nil && source.profile == profile
        }
        guard let receipt, receipt.generation == generation,
              receipt.answered.contains(where: isActive),
              !pendingDeletes.contains(where: { isActive($0.source) }) else { return nil }
        return rows.filter { isActive($0.source) }.map(\.page)
    }

    /// Takes the page off the list at once; it comes back if the host
    /// keeps it. Returns whether the host deleted it, or nil when there is
    /// nothing to say: a delete that failed after the list was reset
    /// (another dashboard), or one asked for a page the list no longer
    /// holds (a confirmation still up over that reset, or a page a refresh
    /// already took off), which is never sent. The page is found by its
    /// id: a refresh under the confirmation may have changed its title or
    /// date, and it is still the page asked for; one listed since a reset
    /// is another dashboard's, never it.
    @discardableResult
    func delete(_ asked: PageRow, with client: PagesClient) async -> Bool? {
        guard let index = rows.firstIndex(where: { $0.id == asked.id && $0.listing == asked.listing }) else { return nil }
        let row = rows[index]
        // A read that began before the host deleted it would list the page
        // again when it answers, until the next refresh: every read leaves
        // it out while the delete is under way, and those begun by the time
        // it finished do after.
        removed[row.id] = .max
        pendingDeletes.insert(row)
        rows.remove(at: index)
        let began = resets
        defer { if began == resets { pendingDeletes.remove(row) } }
        do {
            try await client.delete(row.page.id)
            if began == resets { removed[row.id] = generation }
            return true
        } catch PagesClient.Failure.gone {
            // Gone already, as asked.
            if began == resets { removed[row.id] = generation }
            return true
        } catch {
            guard began == resets else { return nil }
            removed[row.id] = nil
            guard sources.contains(row.source), !rows.contains(where: { $0.id == row.id }) else { return false }
            rows.insert(row, at: min(index, rows.count))
            return false
        }
    }

    /// Forgets the rows: another dashboard or a sign-out.
    func reset() {
        generation += 1
        resets += 1
        rows = []
        sources = []
        removed = [:]
        pendingDeletes = []
        phase = .idle
    }

    static func describe(_ error: Error) -> String {
        // An answer Conduit can't read is most likely another plugin version's.
        if let failure = error as? PagesClient.Failure, failure == .malformed {
            return AppLocalization.string("Update the Conduit plugin")
        }
        return error.localizedDescription
    }
}