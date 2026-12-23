import Foundation
import Observation

/// The page owns queued file work, not an individual, recyclable List row.
/// Polling replaces prior reads without interrupting the user's uploads.
@MainActor
@Observable
final class ProjectPinActivity {
    struct Board: Hashable {
        let dashboard: UUID?
        let folder: String
        let profile: String
    }

    @ObservationIgnored private(set) var lifetime = UUID()
    @ObservationIgnored private var latest: UUID?
    @ObservationIgnored private var writeFailure: (board: Board, message: String)?

    /// The board the section shows, as last read, and the list's own
    /// trouble, which each read replaces. Kept here, so a List rebuild
    /// draws them at once.
    private var shown: (board: Board, pins: [ProjectPin]?, failure: String?)?
    /// How many changes each board has on their way.
    private var writing: [Board: Int] = [:]

    /// Another board's rows and trouble never show under this one.
    func pins(on board: Board) -> [ProjectPin]? { shown?.board == board ? shown?.pins : nil }
    func failure(on board: Board) -> String? { shown?.board == board ? shown?.failure : nil }
    func isWriting(_ board: Board) -> Bool { writing[board, default: 0] > 0 }

    /// A read's answer; one that failed keeps the rows already shown.
    func show(_ rows: [ProjectPin]?, failure: String?, on board: Board) {
        shown = (board, rows ?? pins(on: board), failure)
    }

    /// What was wrong with the file last picked or opened. A read says
    /// nothing about it, so it stays until the next pick or open, a List
    /// rebuild included.
    private(set) var fileFailure: String?
    @ObservationIgnored private var fileAttempt = 0

    /// A pick or an open begins (or the board changes): the last one's
    /// message goes, and one still running reports nothing.
    @discardableResult
    func beginFile() -> Int {
        fileAttempt += 1
        fileFailure = nil
        return fileAttempt
    }

    func fileFailed(_ problem: String, attempt: Int) {
        guard attempt == fileAttempt else { return }
        fileFailure = problem
    }

    // A failed write belongs to its board, not to the first (possibly
    // superseded) GET after it. Consume it only when a read actually lands.
    func read(_ board: Board, client: ProjectPinsClient,
              publish: ([ProjectPin]?, String?) -> Void) async {
        guard !Task.isCancelled else { return }
        let token = beginRead()
        let rows: [ProjectPin]?
        var problem: String?
        do {
            rows = try await client.list(folder: board.folder, profile: board.profile)
        } catch {
            if error is CancellationError { return }
            rows = nil
            problem = Self.failureText(error)
        }
        guard accepts(token) else { return }
        if writeFailure?.board == board { problem = writeFailure?.message }
        publish(rows, problem)
        if writeFailure?.board == board { writeFailure = nil }
    }

    func write(_ board: Board, step: @MainActor () async throws -> Void, refresh: () -> Void) async -> String? {
        var problem: String?
        writing[board, default: 0] += 1
        defer { writing[board, default: 1] -= 1 }
        do {
            try await step()
        } catch is CancellationError {
            // Stop the caller without replaying a retired action as a host refusal.
            return Self.failureText(CancellationError())
        } catch {
            problem = Self.failureText(error)
        }
        latest = nil
        if let problem { writeFailure = (board, problem) }
        refresh()
        return problem
    }

    static func failureText(_ error: Error) -> String {
        AppLocalization.string("Couldn’t update the pinboard: \(error.localizedDescription)")
    }

    func beginRead() -> UUID {
        let token = UUID()
        latest = token
        return token
    }

    func accepts(_ token: UUID) -> Bool { latest == token && !Task.isCancelled }

    func canContinue(_ batch: UUID, board: Board, dashboard: UUID?, connected: Bool) -> Bool {
        batch == lifetime && board.dashboard == dashboard && connected && !Task.isCancelled
    }

    /// Read one file at a time. A List rebuild keeps this page-owned queue;
    /// navigation and disconnect retire it, even if the first write succeeds.
    func upload(_ urls: [URL], lifetime batch: UUID, pin: @MainActor (URL) async -> Bool) async {
        for url in urls {
            guard batch == lifetime, !Task.isCancelled else { return }
            guard await pin(url) else { return }
        }
    }

    func invalidate() {
        latest = nil
        lifetime = UUID()
    }
}

/// One item on a project's pinboard: a note, a file or a link.
struct ProjectPin: Identifiable, Equatable {
    enum Kind: String {
        case note, file, link
    }

    let id: String
    var kind: Kind
    var title: String
    var line: String?
    var by: String?
    var pinnedAt: TimeInterval
    var updatedAt: TimeInterval
    /// A note's text.
    var text: String?
    /// A note's or a file's place on the host.
    var path: String?
    var size: Int?
    var url: URL?

    init?(row: [String: Any]) {
        guard let id = row["id"] as? String, !id.isEmpty,
              let kind = (row["kind"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
        self.id = id
        self.kind = kind
        title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        line = (row["line"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        by = (row["by"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        pinnedAt = (row["pinned_at"] as? NSNumber)?.doubleValue ?? 0
        updatedAt = (row["updated_at"] as? NSNumber)?.doubleValue ?? 0
        text = row["text"] as? String
        path = (row["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        size = (row["size"] as? NSNumber)?.intValue
        url = (row["url"] as? String).flatMap(URL.init(string:))
    }

    /// What its row says under the title: a note's first words, else its
    /// line, else a link's address.
    var subtitle: String? {
        let words: String?
        switch kind {
        case .note: words = text?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case .file, .link: words = line ?? url?.absoluteString
        }
        guard let words, !words.isEmpty, words != title else { return nil }
        return words
    }

    var systemImage: String {
        switch kind {
        case .note: return "note.text"
        case .file: return "paperclip"
        case .link: return "link"
        }
    }
}

/// A project's pinboard (FEATURE_MAP "Project pinboard"): notes, files and
/// links pinned to the project's folder, which every new chat there starts
/// with. The host's notifier plugin keeps them in the folder's hidden
/// `.conduit/pinned/` (capability `project-pins`), so the desktop's project
/// page shows the same ones, whichever profile reads them.
struct ProjectPinsClient {
    static let capability = "project-pins"
    static let path = "/api/plugins/conduit_push/project-pins"
    /// The host's limits, in characters (Python's len) and bytes.
    static let maxNote = 8000
    static let maxTitle = 120
    static let maxLine = 200
    static let maxURL = 2048
    static let maxFileBytes = 25 * 1024 * 1024

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]

    enum Failure: Error {
        case malformed
    }

    let request: Request

    /// The board of `folder`, the one pinned last first.
    @MainActor
    func list(folder: String, profile: String) async throws -> [ProjectPin] {
        try Self.parse(await request(Self.listPath(folder: folder, profile: profile), "GET", nil))
    }

    /// Pins a note, a link or a file (`data`, with its `name`) to `folder`.
    @MainActor
    func add(_ fields: [String: Any], folder: String, profile: String) async throws {
        try Self.check(await request(Self.actionPath("add", profile: profile), "POST", fields.merging(["folder": folder]) { $1 }))
    }

    /// Changes a pin; one another device changed since `pin` was read is refused (409).
    @MainActor
    func edit(_ pin: ProjectPin, fields: [String: Any], folder: String, profile: String) async throws {
        var body = fields
        body["folder"] = folder
        body["id"] = pin.id
        body["expected_updated_at"] = pin.updatedAt
        try Self.check(await request(Self.actionPath("edit", profile: profile), "POST", body))
    }

    /// Takes a pin off; the host deletes its note or file.
    @MainActor
    func remove(_ pin: ProjectPin, folder: String, profile: String) async throws {
        try Self.check(await request(Self.actionPath("remove", profile: profile), "POST", ["folder": folder, "id": pin.id]))
    }

    static func listPath(folder: String, profile: String) -> String {
        let encoded = DashboardPath.encodedQueryComponent(folder) ?? ""
        return DashboardPath.withExplicitProfile("\(path)?folder=\(encoded)", profile: profile)
    }

    static func actionPath(_ action: String, profile: String) -> String {
        DashboardPath.withExplicitProfile("\(path)/\(action)", profile: profile)
    }

    static func parse(_ response: [String: Any]) throws -> [ProjectPin] {
        guard response["ok"] as? Bool == true, let rows = response["items"] as? [[String: Any]] else {
            throw Failure.malformed
        }
        return rows.compactMap(ProjectPin.init(row:))
    }

    private static func check(_ response: [String: Any]) throws {
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
    }

    /// A note's or a link's fields as the host takes them, trimmed; nil while
    /// what it needs is missing (a note's text, a link's web address).
    static func fields(kind: ProjectPin.Kind, title: String, text: String, line: String) -> [String: Any]? {
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTitle))
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .note:
            guard !body.isEmpty, body.count <= maxNote else { return nil }
            return ["title": title, "text": body]
        case .link:
            guard body.count <= maxURL, let url = URL(string: body), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
            return ["title": title, "url": body,
                    "line": String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLine))]
        case .file:
            return nil
        }
    }

    /// Whether a project has a pinboard: one with a folder of its own
    /// (Home has none).
    static func folder(of project: ProjectSummary) -> String? {
        guard !project.isHome,
              let path = project.primaryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return path
    }
}
