import Foundation

/// The Folder tab's reads and changes (#1389): one root at a time, the open
/// chat's working folder or a project's folder, through the host's notifier
/// plugin (`/workspace/*`, plugin 0.109+). The plugin keeps every path inside
/// the root it's given and leaves out files that hold keys or passwords;
/// file contents are read through Hermes' own `/api/fs/*` routes.
final class WorkspaceFilesClient {
    static let capability = "workspace-files"
    /// `GET /workspace/resolve` (plugin 0.132): where a file a reply names
    /// by its name or a relative path is (issue 1809).
    static let resolveCapability = "workspace-resolve"
    /// The same lookup finds folders and says so (plugin 0.205.5, desktop
    /// issue 686): a found folder comes back with its trailing slash.
    static let resolveFoldersCapability = "workspace-resolve-folders"
    /// `POST /workspace/duplicate` with `to` (plugin 0.164.13): Copy, then
    /// Paste into another folder (issue 1438).
    static let copyCapability = "workspace-copy"
    static let path = "/api/plugins/conduit_push/workspace"

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    /// Sends a POST whose JSON body is already encoded (an upload's, a
    /// large save's), never through the page (issue 2356).
    typealias EncodedRequest = @MainActor (_ path: String, _ body: Data) async throws -> [String: Any]

    enum Failure: Error {
        case malformed
    }

    private let profile: String
    private let explicitProfile: Bool
    private let request: Request
    private let sendEncoded: EncodedRequest?

    /// Without `sendEncoded`, an encoded body goes through `request` as a
    /// dictionary again (tests).
    init(profile: String, explicitProfile: Bool = false, request: @escaping Request, sendEncoded: EncodedRequest? = nil) {
        self.profile = profile
        self.explicitProfile = explicitProfile
        self.request = request
        self.sendEncoded = sendEncoded
    }

    /// A save bigger than this many bytes is encoded off the main thread
    /// and sent as an upload is; a smaller one goes the usual way.
    static let encodedSaveBytes = 64 * 1024

    /// With `answers`, the listing is kept as the plugin gave it, so the
    /// folder opens on it next time (#1533).
    @MainActor
    func list(root: String, path: String, keptIn answers: KeptAnswers? = nil) async throws -> WorkspaceListing {
        try Self.listing(await get("list", ["root": root, "path": path], keptIn: answers) {
            _ = try WorkspaceFilesClient.listing($0, path: path)
        }, path: path)
    }

    /// The listing kept for the folder, or nil.
    @MainActor
    func keptListing(root: String, path: String, in answers: KeptAnswers) -> WorkspaceListing? {
        answers.kept(keptRoute("list", ["root": root, "path": path])).flatMap { try? WorkspaceFilesClient.listing($0, path: path) }
    }

    private static func listing(_ response: [String: Any], path: String) throws -> WorkspaceListing {
        guard let rows = response["entries"] as? [[String: Any]] else { throw Failure.malformed }
        return WorkspaceListing(
            path: response["path"] as? String ?? path,
            entries: rows.compactMap(WorkspaceEntry.init(row:)),
            truncated: response["truncated"] as? Bool ?? false
        )
    }

    @MainActor
    func search(root: String, query: String, contents: Bool = true) async throws -> WorkspaceSearchResult {
        let response = try await get("search", ["root": root, "q": query, "contents": contents ? "true" : "false"])
        guard let names = response["names"] as? [[String: Any]],
              let matches = response["matches"] as? [[String: Any]] else { throw Failure.malformed }
        return WorkspaceSearchResult(
            query: query,
            names: names.compactMap(WorkspaceEntry.init(row:)),
            matches: matches.compactMap(WorkspaceSearchMatch.init(row:)),
            truncated: response["truncated"] as? Bool ?? false
        )
    }

    /// With `answers`, kept as `list` keeps a listing.
    @MainActor
    func recent(root: String, keptIn answers: KeptAnswers? = nil) async throws -> [WorkspaceEntry] {
        try Self.recentEntries(await get("recent", ["root": root], keptIn: answers) {
            _ = try WorkspaceFilesClient.recentEntries($0)
        })
    }

    /// The recent files kept for the folder, or nil.
    @MainActor
    func keptRecent(root: String, in answers: KeptAnswers) -> [WorkspaceEntry]? {
        answers.kept(keptRoute("recent", ["root": root])).flatMap { try? WorkspaceFilesClient.recentEntries($0) }
    }

    private static func recentEntries(_ response: [String: Any]) throws -> [WorkspaceEntry] {
        guard let rows = response["entries"] as? [[String: Any]] else { throw Failure.malformed }
        return rows.compactMap(WorkspaceEntry.init(row:))
    }

    @MainActor
    @discardableResult
    func makeFolder(root: String, in folder: String, name: String) async throws -> WorkspaceEntry? {
        try await change("mkdir", ["root": root, "path": folder, "name": name])
    }

    @MainActor
    @discardableResult
    func makeFile(root: String, in folder: String, name: String, content: String = "") async throws -> WorkspaceEntry? {
        try await change("new-file", ["root": root, "path": folder, "name": name, "content": content])
    }

    /// Refused with 409 when the file changed since `readAt` (its date when
    /// the editor read it); nil saves over whatever is there.
    @MainActor
    @discardableResult
    func save(root: String, path: String, content: String, readAt: Date?) async throws -> WorkspaceEntry? {
        let expected = readAt?.timeIntervalSince1970
        let body: @Sendable () -> [String: Any] = {
            var body: [String: Any] = ["root": root, "path": path, "content": content]
            if let expected { body["expected_mtime"] = expected }
            return body
        }
        guard content.utf8.count > Self.encodedSaveBytes else { return try await change("save", body()) }
        return try await changeEncoded("save", body)
    }

    /// A rename is a move within the same folder.
    @MainActor
    @discardableResult
    func move(root: String, path: String, to folder: String, name: String, replacing: Bool = false) async throws -> WorkspaceEntry? {
        try await change("move", ["root": root, "path": path, "to": folder, "name": name, "overwrite": replacing])
    }

    /// A copy beside `path`, or with `folder` a copy pasted there, keeping
    /// its name when free (`copyCapability`).
    @MainActor
    @discardableResult
    func duplicate(root: String, path: String, into folder: String? = nil) async throws -> WorkspaceEntry? {
        var body: [String: Any] = ["root": root, "path": path]
        if let folder { body["to"] = folder }
        return try await change("duplicate", body)
    }

    @MainActor
    func delete(root: String, path: String) async throws {
        _ = try await request(actionPath("delete"), "POST", ["root": root, "path": path])
    }

    @MainActor
    @discardableResult
    func upload(root: String, in folder: String, name: String, data: Data, replacing: Bool = false) async throws -> WorkspaceEntry? {
        // Up to 25 MB: encoded off the main thread, and sent without the
        // page, which would copy it into a script on the main thread
        // (issue 2356), as a room's files go up.
        try await changeEncoded("upload") {
            ["root": root, "path": folder, "name": name, "data": data.base64EncodedString(), "overwrite": replacing]
        }
    }

    /// Where the file a chat's reply names as `path` (a bare name or a
    /// relative path) is: the chat's folder, else the full path the chat's
    /// own tool calls used for it. Nil when the host has no such file.
    @MainActor
    func resolve(path: String, sessionIDs: [String]) async throws -> String? {
        guard let encoded = DashboardPath.encodedQueryComponent(path) else { return nil }
        let ids = sessionIDs.compactMap { DashboardPath.encodedQueryComponent($0).map { "session_id=\($0)" } }
        let route = DashboardPath.withProfile("\(Self.path)/resolve?" + (["path=\(encoded)"] + ids).joined(separator: "&"),
                                             profile: profile)
        let response = try await request(route, "GET", nil)
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
        // `path: null` is the host's "no such file"; an answer without one
        // is a failed lookup, which falls back to the chat's folder.
        if response["path"] is NSNull { return nil }
        guard let path = response["path"] as? String else { throw Failure.malformed }
        let found = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !found.isEmpty else { return nil }
        // A folder ends in its separator, so the Folder opens it as one.
        // A POSIX name may end in a backslash (issue 2303): only a Windows
        // path's backslash is a separator.
        let windows = found.range(of: #"^[A-Za-z]:\\"#, options: .regularExpression) != nil
        if response["isDirectory"] as? Bool == true, !found.hasSuffix("/"), !(windows && found.hasSuffix("\\")) {
            return found + (windows ? "\\" : "/")
        }
        return found
    }

    // MARK: - Requests

    private func actionPath(_ action: String) -> String {
        scopedPath("\(Self.path)/\(action)")
    }

    private func scopedPath(_ path: String) -> String {
        explicitProfile ? DashboardPath.withExplicitProfile(path, profile: profile)
            : DashboardPath.withProfile(path, profile: profile)
    }

    /// Only an answer `readable` takes is kept, so one the folder can't
    /// read never takes the last one's place.
    @MainActor
    private func get(
        _ action: String, _ query: [String: String], keptIn answers: KeptAnswers? = nil,
        readable: (([String: Any]) throws -> Void)? = nil
    ) async throws -> [String: Any] {
        let path = scopedPath(Self.requestPath(action, query))
        let read = { () async throws -> [String: Any] in
            let response = try await self.request(path, "GET", nil)
            guard response["ok"] as? Bool == true else { throw Failure.malformed }
            try readable?(response)
            return response
        }
        guard let answers else { return try await read() }
        return try await answers.keep(keptRoute(action, query), false, read)
    }

    /// Where an answer is kept: one folder's of many, so only the folders
    /// opened last keep theirs.
    private func keptRoute(_ action: String, _ query: [String: String]) -> String {
        OfflineChatCacheStore.lastOpenedRoutePrefix + scopedPath(Self.requestPath(action, query))
    }

    @MainActor
    private func change(_ action: String, _ body: [String: Any]) async throws -> WorkspaceEntry? {
        try Self.changed(await request(actionPath(action), "POST", body))
    }

    /// `change` with a body `makeBody` builds and encodes off the main
    /// thread.
    @MainActor
    private func changeEncoded(
        _ action: String,
        _ makeBody: @escaping @Sendable () -> [String: Any]
    ) async throws -> WorkspaceEntry? {
        let encoded = try await Task.detached(priority: .userInitiated) {
            try JSONSerialization.data(withJSONObject: makeBody())
        }.value
        let path = actionPath(action)
        guard let sendEncoded else {
            let body = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            return try Self.changed(await request(path, "POST", body))
        }
        return try Self.changed(await sendEncoded(path, encoded))
    }

    private static func changed(_ response: [String: Any]) throws -> WorkspaceEntry? {
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
        return (response["entry"] as? [String: Any]).flatMap(WorkspaceEntry.init(row:))
    }

    static func requestPath(_ action: String, _ query: [String: String]) -> String {
        let items = query.keys.sorted().compactMap { key -> String? in
            guard let value = query[key], let encoded = DashboardPath.encodedQueryComponent(value) else { return nil }
            return "\(key)=\(encoded)"
        }
        return "\(path)/\(action)?\(items.joined(separator: "&"))"
    }
}

struct WorkspaceListing: Equatable {
    var path: String
    var entries: [WorkspaceEntry]
    var truncated: Bool
}

struct WorkspaceSearchMatch: Identifiable, Equatable {
    struct Line: Equatable, Hashable {
        let number: Int
        let text: String
        /// Where the match sits in `text`, in characters.
        let matchStart: Int
        let matchLength: Int
    }

    let path: String
    let name: String
    let lines: [Line]

    var id: String { path }

    init?(row: [String: Any]) {
        guard let path = row["path"] as? String, !path.isEmpty else { return nil }
        self.path = path
        let name = row["name"] as? String ?? ""
        self.name = name.isEmpty ? (path as NSString).lastPathComponent : name
        lines = (row["lines"] as? [[String: Any]] ?? []).compactMap { line in
            guard let number = line["line"] as? Int, let text = line["text"] as? String else { return nil }
            return Line(number: number, text: text,
                        matchStart: max(0, line["matchStart"] as? Int ?? 0),
                        matchLength: max(0, line["matchLength"] as? Int ?? 0))
        }
    }
}

struct WorkspaceSearchResult: Equatable {
    var query: String
    var names: [WorkspaceEntry]
    var matches: [WorkspaceSearchMatch]
    var truncated: Bool

    /// The most names, and the most files with matching lines, one search
    /// lists (the plugin's SEARCH_MAX_RESULTS).
    static let mostListed = 200

    /// What to say of a search that stopped early, nil for a whole one.
    /// Only a full list is one a narrower search would shorten; with less,
    /// or nothing, part of the folder was never read.
    var partialNote: String? {
        guard truncated else { return nil }
        return max(names.count, matches.count) >= Self.mostListed
            ? AppLocalization.string("Showing the first matches. Search for something more specific to find the rest.", table: .chat)
            : AppLocalization.string("The search stopped before it reached the whole folder. There may be matches deeper inside.", table: .chat)
    }
}

extension WorkspaceEntry {
    init?(row: [String: Any]) {
        guard let name = row["name"] as? String, let path = row["path"] as? String,
              !name.isEmpty, !path.isEmpty else { return nil }
        self.init(
            name: name,
            path: path,
            isDirectory: row["isDirectory"] as? Bool ?? false,
            size: (row["size"] as? NSNumber)?.int64Value,
            modified: (row["mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        )
    }

    /// The folder holding it.
    var folder: String {
        (path as NSString).deletingLastPathComponent
    }
}

/// A folder the Folder tab can open: the chat's own, or a project's.
struct WorkspaceRoot: Identifiable, Equatable, Hashable {
    enum Kind: Equatable, Hashable {
        case chat
        case project
        /// Opened with Open Folder… (issue 1438).
        case opened
    }

    let path: String
    let title: String
    let kind: Kind

    var id: String { path }
}

/// A file to show in the Folder tab: one a reply named (a tapped path), or
/// a search match at its line.
struct WorkspaceReveal: Equatable, Identifiable {
    let id = UUID()
    /// Equal by id: tapping the same path again reveals it again.
    @EqualityIgnored var path: String
    @EqualityIgnored var line: Int?
}

/// File paths in a reply, made tappable: they open in the Folder tab.
/// Inline code that names a path (`docs/guide.md`, `/srv/app/main.py`,
/// `~/notes.txt`, `src/app/`), and in plain text only a path with a folder
/// and a file type (`meta-app-review/tutorial.md`), so ordinary words with a
/// slash ("and/or") stay text. A name like `owner/repo` (a GitHub
/// repository, a Docker image, a model) isn't a path: drawn as a link, it
/// opened the Folder on a file the host never had (issue 1585).
enum WorkspacePathLinks {
    static let maxLength = 512

    /// The link for inline code holding a path, or nil.
    static func url(forCode code: String) -> URL? {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPathShaped(text, needsFolder: false) else { return nil }
        return ConduitAppLink.file(path: text).url
    }

    /// The Folder link for a Markdown link whose destination is a file on
    /// the Hermes host (`[report](clients/acme/report.xlsx)`, `/srv/a.md`,
    /// `~/a.md`, `file:///srv/a.md`), or nil for a web address, an anchor or
    /// any other scheme. Without it the system would look for the file on
    /// this device (issue 1809).
    static func url(forLink link: URL) -> URL? {
        guard let path = hostPath(forLink: link) else { return nil }
        return ConduitAppLink.file(path: path).url
    }

    private static func hostPath(forLink link: URL) -> String? {
        let scheme = link.scheme?.lowercased()
        var path: String
        if scheme == "file" {
            // `file:///srv/a.md`; a `file://host/…` names another machine.
            guard link.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true else { return nil }
            path = link.path
            // `file:///C:/work/a.md` on a Windows host.
            if path.range(of: #"^/[A-Za-z]:/"#, options: .regularExpression) != nil { path.removeFirst() }
        } else if scheme == nil || (scheme?.count == 1 && scheme?.first?.isLetter == true) {
            // No scheme, or a Windows drive read as one (`C:/work/a.md`).
            let raw = link.absoluteString
            guard !raw.hasPrefix("#"), !raw.hasPrefix("?"), !raw.hasPrefix("//") else { return nil }
            // A `#L12` or `?` after the file isn't part of its name.
            let cut = raw.firstIndex(where: { $0 == "#" || $0 == "?" }) ?? raw.endIndex
            path = String(raw[..<cut])
            path = path.removingPercentEncoding ?? path
        } else {
            return nil
        }
        path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path.count <= maxLength, !path.contains("://"),
              path.rangeOfCharacter(from: .newlines) == nil,
              path.rangeOfCharacter(from: .letters) != nil else { return nil }
        if scheme == "file" { return path }
        let rooted = path.hasPrefix("/") || path.hasPrefix("~/") || path.hasPrefix("./") || path.hasPrefix("../")
            || path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if rooted { return path }
        // A relative link needs a file type, so `[docs](guide)` or
        // `[site](example.com/page)` stay as they were.
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, fileTypes.contains(ext), name.count > ext.count + 1 else { return nil }
        // `example.com/a.html` is a site written without its scheme.
        if path.contains("/"), startsWithWebHost(path) { return nil }
        return path
    }

    /// Endings that make a link's first segment a web host, not a folder.
    private static let webSuffixes: Set<String> = [
        "com", "org", "net", "io", "dev", "app", "ai", "co", "edu", "gov", "me", "info", "uk", "de",
    ]

    /// Ranges of plain text that name a path, with each one's link.
    static func links(inText text: String) -> [(range: NSRange, url: URL)] {
        guard text.contains("/"), text.contains("."), let pattern = tokenPattern else { return [] }
        let string = text as NSString
        var found: [(NSRange, URL)] = []
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            var range = match.range
            var token = string.substring(with: range)
            // A sentence's last word keeps its period out of the path.
            while let last = token.last, ".,;:!?)".contains(last) {
                token.removeLast()
                range.length -= (String(last) as NSString).length
            }
            guard isPathShaped(token, needsFolder: true) else { continue }
            found.append((range, ConduitAppLink.file(path: token).url))
        }
        return found
    }

    /// Whether `text` reads as a file path: one token, no web address, and
    /// either a folder (`/`) or a known file type. Plain text needs both.
    static func isPathShaped(_ text: String, needsFolder: Bool) -> Bool {
        guard !text.isEmpty, text.count <= maxLength,
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !text.contains("://"), !text.hasPrefix("@"), !text.contains("`"),
              text.rangeOfCharacter(from: .letters) != nil else { return false }
        let hasFolder = text.contains("/") && text != "/" && !text.hasSuffix("//")
        // `vercel.app/docs` or `example.com/a.html` is a site written
        // without its scheme.
        if hasFolder, startsWithWebHost(text) { return false }
        let name = (text as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let hasType = !ext.isEmpty && fileTypes.contains(ext) && name.count > ext.count + 1
        if needsFolder { return hasFolder && hasType }
        if WorkspaceDocumentPolicy.isEnvironmentFile(text) { return true }
        // In code: a folder path (`src/app/`), or a file name with a known type.
        if hasType { return true }
        guard hasFolder else { return false }
        // A folder in code with no file type: rooted (`/srv/app`, `~/notes`,
        // `./out`), or relative and shaped like a path rather than a ratio
        // or a command option, with a trailing slash (`src/app/`) or three
        // parts (`src/app/models`). Two bare parts (`coleam00/excalidraw-skill`,
        // `github/awesome-copilot`) name a repository, an image or a model
        // far more often than a folder (issue 1585).
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../") { return true }
        guard text.range(of: #"^[\w.~-]+(/[\w.@+-]+)+/?$"#, options: .regularExpression) != nil else { return false }
        return text.hasSuffix("/") || text.split(separator: "/").count >= 3
    }

    /// Whether a path's first part is a web host (`example.com/…`).
    private static func startsWithWebHost(_ path: String) -> Bool {
        guard let first = path.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init),
              first.contains("."), !first.hasPrefix(".") else { return false }
        return webSuffixes.contains((first as NSString).pathExtension.lowercased())
    }

    /// Nil only if the pattern were mistyped: plain text then links nothing.
    private static let tokenPattern = try? NSRegularExpression(
        pattern: #"(?<![\w/@:.~-])(?:~/|\.{1,2}/|/)?[\w@+.-]+(?:/[\w@+.-]+)+\.[A-Za-z0-9]{1,8}[.,;:!?)]*"#
    )

    /// File types common enough in replies to read as files rather than
    /// words ("e.g." or "v1.2" aren't).
    static let fileTypes: Set<String> = [
        "md", "markdown", "txt", "rtf", "pdf", "csv", "tsv", "json", "jsonl", "yaml", "yml", "toml", "ini", "xml",
        "html", "htm", "css", "scss", "js", "mjs", "cjs", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "swift", "kt",
        "java", "c", "h", "cpp", "hpp", "cs", "php", "sh", "zsh", "bash", "sql", "lua", "r", "ipynb", "log",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "mp3", "m4a", "wav", "mp4", "mov", "zip", "tar", "gz",
        "docx", "xlsx", "pptx", "key", "pages", "numbers", "env", "conf", "cfg", "lock", "vue", "svelte", "dart",
    ]
}
