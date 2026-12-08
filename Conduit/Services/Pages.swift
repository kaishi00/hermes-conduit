import Foundation

/// A Live Page: a named, self-contained HTML document Hermes publishes with
/// `page_publish` and keeps updating, as Claude's artifacts are. Each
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

    /// The host's page ids: a slug and a suffix, `[a-z0-9-]{3,64}`.
    static func isPageID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9-]{3,64}$"#, options: .regularExpression) != nil
    }

    /// The keys the host keeps a page's data under.
    static func isDataKey(_ key: String) -> Bool {
        key.range(of: #"^[A-Za-z0-9._-]{1,128}$"#, options: .regularExpression) != nil
    }

    /// The pages, the one changed last first.
    static func newestFirst(_ pages: [PageSummary]) -> [PageSummary] {
        pages.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    /// The list's search: the title and the description.
    static func matching(_ pages: [PageSummary], query: String) -> [PageSummary] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return pages }
        return pages.filter {
            $0.title.localizedCaseInsensitiveContains(words) || $0.description.localizedCaseInsensitiveContains(words)
        }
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

/// The Live Pages list: read from the host, searched here, a delete shown
/// at once and put back if the host refuses it.
@MainActor
final class PagesListModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var pages: [PageSummary] = []
    @Published private(set) var phase: Phase = .idle
    /// The profile the rows were read for, so another profile's list never
    /// shows under this one.
    private(set) var profile: String?
    private var generation = 0

    func shown(query: String) -> [PageSummary] {
        PagesClient.matching(pages, query: query)
    }

    /// Reads the list again; a refresh keeps the rows it shows until the host answers.
    func reload(_ client: PagesClient) async {
        generation += 1
        let reading = generation
        if profile != client.profile {
            pages = []
            profile = client.profile
        }
        if pages.isEmpty { phase = .loading }
        do {
            let read = try await client.list()
            guard reading == generation else { return }
            pages = read
            phase = .loaded
        } catch {
            guard reading == generation, !(error is CancellationError) else { return }
            phase = .failed(Self.describe(error))
        }
    }

    /// Takes the page off the list at once; it comes back if the host
    /// keeps it. Returns whether the host deleted it.
    @discardableResult
    func delete(_ page: PageSummary, with client: PagesClient) async -> Bool {
        guard let index = pages.firstIndex(of: page) else { return false }
        pages.remove(at: index)
        do {
            try await client.delete(page.id)
            return true
        } catch PagesClient.Failure.gone {
            // Gone already, as asked.
            return true
        } catch {
            guard client.profile == profile, !pages.contains(where: { $0.id == page.id }) else { return false }
            pages.insert(page, at: min(index, pages.count))
            return false
        }
    }

    /// Forgets the rows: another dashboard or a sign-out.
    func reset() {
        generation += 1
        pages = []
        profile = nil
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
