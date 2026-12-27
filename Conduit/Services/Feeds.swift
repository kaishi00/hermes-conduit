import Foundation

/// Inbox feeds: read-only streams the user's own scripts and services post
/// reports to (a backup job, Home Assistant, a server check), through the
/// notifier plugin's feed listener (capability `feeds`, plugin 0.258+). A
/// feed has its own unread count and push setting; a report keeps the
/// fields its sender wrote (title, Markdown body, severity, links) and
/// stays unread until it's opened or marked. Feeds live in each profile's
/// plugin store, so one with the same name on two hosts stays two feeds.
enum FeedSeverity: String, CaseIterable, Hashable {
    case info
    case warning
    case critical

    var title: String {
        switch self {
        case .info: return AppLocalization.string("Info")
        case .warning: return AppLocalization.string("Warning")
        case .critical: return AppLocalization.string("Critical")
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .critical: return "exclamationmark.octagon.fill"
        }
    }
}

/// How a feed's new reports reach the phone. A critical report notifies on
/// a Badge only feed too; Off and a muted feed send none.
enum FeedPush: String, CaseIterable, Hashable {
    case off
    case badge
    case notify
    case timeSensitive = "time-sensitive"

    var title: String {
        switch self {
        case .off: return AppLocalization.string("Off")
        case .badge: return AppLocalization.string("Badge only")
        case .notify: return AppLocalization.string("Notify")
        case .timeSensitive: return AppLocalization.string("Time-sensitive")
        }
    }
}

/// Which of a feed's unread reports light the Inbox dot, kept with the feed
/// on its host (plugin field `inbox_dot`), so every device follows it. It's
/// separate from FeedPush, and changes no count but the dot's.
enum FeedInboxDot: String, CaseIterable, Hashable {
    case all
    case warning
    case critical
    case never

    var title: String {
        switch self {
        case .all: return AppLocalization.string("All reports")
        case .warning: return AppLocalization.string("Warning and critical")
        case .critical: return AppLocalization.string("Critical only")
        case .never: return AppLocalization.string("Never")
        }
    }
}

struct FeedLink: Hashable {
    let title: String
    let url: URL
}

/// A feed as `GET /feeds` lists it, with its token and the path its
/// senders post to (nil when the listener can't reach its profile).
struct FeedSummary: Identifiable, Hashable {
    let id: String
    let name: String
    let group: String
    let token: String
    /// The old token still works until then, after a rotate that kept it.
    let oldTokenUntil: Date?
    let pinned: Bool
    let muted: Bool
    let push: FeedPush
    let keepDays: Int
    let keepReports: Int
    let reports: Int
    let unread: Int
    let criticalUnread: Int
    /// nil from a plugin without the setting (or with a choice this build
    /// doesn't know): its settings leave the choice out.
    let inboxDot: FeedInboxDot?
    /// How many of its unread reports light the Inbox dot, as the host
    /// counts them; every one from a plugin without the setting.
    let dotUnread: Int
    /// Whether the user lets Hermes file its own reports in it; nil from a
    /// plugin without that, whose settings leave the switch out.
    let hermesReports: Bool?
    let latestTitle: String?
    let latestSeverity: FeedSeverity?
    let latestAt: Date?
    let path: String?

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, FeedsClient.isFeedID(id),
              let name = raw["name"] as? String else { return nil }
        self.id = id
        self.name = name
        group = raw["group"] as? String ?? ""
        token = raw["token"] as? String ?? ""
        oldTokenUntil = FeedsClient.date(raw["old_token_until"])
        pinned = raw["pinned"] as? Bool ?? false
        muted = raw["muted"] as? Bool ?? false
        push = (raw["push"] as? String).flatMap(FeedPush.init(rawValue:)) ?? .badge
        keepDays = (raw["keep_days"] as? NSNumber)?.intValue ?? 30
        keepReports = (raw["keep_reports"] as? NSNumber)?.intValue ?? 5000
        reports = (raw["reports"] as? NSNumber)?.intValue ?? 0
        let unreadCount = (raw["unread"] as? NSNumber)?.intValue ?? 0
        unread = unreadCount
        criticalUnread = (raw["critical_unread"] as? NSNumber)?.intValue ?? 0
        inboxDot = (raw["inbox_dot"] as? String).flatMap(FeedInboxDot.init(rawValue:))
        dotUnread = (raw["dot_unread"] as? NSNumber)?.intValue ?? unreadCount
        hermesReports = raw["hermes_reports"] as? Bool
        let latest = raw["latest"] as? [String: Any]
        latestTitle = latest?["title"] as? String
        latestSeverity = (latest?["severity"] as? String).flatMap(FeedSeverity.init(rawValue:))
        latestAt = FeedsClient.date(latest?["at"])
        path = raw["path"] as? String
    }
}

/// One report, as the sender wrote it.
struct FeedReport: Identifiable, Hashable {
    let id: String
    let feedID: String
    let feedName: String
    let at: Date
    let title: String
    let body: String
    let severity: FeedSeverity
    let links: [FeedLink]
    var read: Bool
    /// One Hermes filed itself, by the host's own mark (`by`), never by what
    /// the text says.
    let byHermes: Bool

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, FeedsClient.isReportID(id),
              let feedID = raw["feed"] as? String,
              let title = raw["title"] as? String else { return nil }
        self.id = id
        self.feedID = feedID
        feedName = raw["feed_name"] as? String ?? ""
        at = FeedsClient.date(raw["at"]) ?? Date(timeIntervalSince1970: 0)
        self.title = title
        body = raw["body"] as? String ?? ""
        severity = (raw["severity"] as? String).flatMap(FeedSeverity.init(rawValue:)) ?? .info
        links = ((raw["links"] as? [[String: Any]]) ?? []).compactMap { link in
            // Only the web: a sender's link never opens another app's scheme.
            guard let text = link["url"] as? String, let url = URL(string: text), Self.opensOnTap(url) else { return nil }
            let title = (link["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? text
            return FeedLink(title: title, url: url)
        }
        read = raw["read"] as? Bool ?? false
        byHermes = raw["by"] as? String == "hermes"
    }

    /// The line the host ends a report of Hermes' own with, for an app that
    /// doesn't know `by`.
    private static let hermesSigned = "*Filed by Hermes*"

    /// The body as it's shown: without that line, since the app says who
    /// filed it in its own words (`filedBy`).
    var shownBody: String {
        guard byHermes else { return body }
        if body == Self.hermesSigned { return "" }
        let footer = "\n\n" + Self.hermesSigned
        return body.hasSuffix(footer) ? String(body.dropLast(footer.count)) : body
    }

    /// What Read Aloud says: the title, then the text as it's shown. The
    /// links are for tapping, so they aren't said.
    var spoken: String {
        [title, shownBody].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// "Filed by Hermes" for a report Hermes filed itself; nil for a script's.
    var filedBy: String? {
        byHermes ? AppLocalization.string("Filed by Hermes") : nil
    }

    /// A link a report may open: the web only, in its links and its body alike.
    static func opensOnTap(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// The body as Conduit draws it. Its sender is outside Conduit, so
    /// opening a report fetches nothing and runs nothing: a picture is a
    /// link to it (named by its alt text), a line that is only a link
    /// stays a link rather than a picture, a line of HTML (a page) shows as
    /// the text written, and a `::` directive (a card, a Live Page) is
    /// split by a zero-width space so it reads the same but draws nothing.
    /// Code blocks are left as they are, read by the parser's own fence
    /// rules so the two never disagree on where one ends. The page draws
    /// it with diagrams and formulas as their source (no page that loads a
    /// script), `markupDrawsInPlace` off. Nil when the parser would still
    /// draw something that fetches (a line read differently from it, as in
    /// a math block holding a fence): the page shows the body as plain text.
    static func drawnBody(_ body: String) -> String? {
        let drawn = linkedBody(body)
        return drawsNothingFetched(MarkdownParser.parse(drawn)) ? drawn : nil
    }

    /// The start of a report's body as its row draws it: one plain line, as
    /// a scheduled job's preview is. Heading, quote and list markers come
    /// off each line first, while the lines are still there to tell.
    static func rowPreview(_ body: String) -> String {
        let line = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
            .replacingOccurrences(of: "(?m)^ {0,3}(?:#{1,6} +|> ?|[-*+] +|[0-9]+[.)] +)", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return HermesInboxItem.plainPreview(line)
    }

    private static func drawsNothingFetched(_ blocks: [MarkdownBlock]) -> Bool {
        blocks.allSatisfy { block in
            switch block {
            case .image, .htmlPage, .htmlPreview, .livePage, .desktopCard: return false
            case .fold(let summary, let body, _):
                return marksNoPicture([summary]) && drawsNothingFetched(MarkdownParser.parse(body))
            case .columns(let columns):
                return marksNoPicture(columns) && columns.allSatisfy { drawsNothingFetched(MarkdownParser.parse($0)) }
            case .heading(_, let text), .paragraph(let text), .callout(_, let text):
                return marksNoPicture([text])
            case .quote(let lines): return marksNoPicture(lines.map(\.text))
            case .unorderedList(let items, _), .orderedList(let items, _, _): return marksNoPicture(items)
            case .table(let headers, _, let rows): return marksNoPicture(headers + rows.flatMap { $0 })
            case .math, .code, .divider: return true
            }
        }
    }

    /// No picture inside a line's text (`[![…](…) Open](…)`), as the
    /// line's text draws them.
    private static func marksNoPicture(_ texts: [String]) -> Bool {
        !texts.contains(where: drawsInlinePicture)
    }

    /// Whether a block's text may draw a web picture: any `![` left in it.
    /// The body's own pictures are links by now, so one left is one the
    /// rewrite didn't read as the text draws it (a formula marked first can
    /// hide the `]` ending a picture's words, a callout joins its quote's
    /// lines), and the report shows as plain text rather than track each
    /// way InlineMarkdownContent.attributed marks a picture. Every picture
    /// it marks has a `![` in the text, and marking a formula or joining
    /// lines makes none.
    static func drawsInlinePicture(_ text: String) -> Bool {
        text.contains("![")
    }

    private static func linkedBody(_ body: String) -> String {
        var fence: MarkdownFence?
        return body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if open.closes(trimmed) { fence = nil }
                return line
            }
            if let opened = MarkdownFence.opening(trimmed) {
                fence = opened
                return line
            }
            if trimmed.hasPrefix("<") {
                // Inline code, its fence longer than any run of backticks in it.
                let ticks = String(repeating: "`", count: (longestBacktickRun(trimmed) + 1))
                let indent = line.prefix { $0 == " " || $0 == "\t" }
                return "\(indent)\(ticks) \(trimmed) \(ticks)"
            }
            let linked = line.replacingOccurrences(of: #"!\[([^\]]*)\]\(([^)]*)\)"#, with: "[$1]($2)", options: .regularExpression)
                .replacingOccurrences(of: #"\[\]\("#, with: "[\(AppLocalization.string("Image"))](", options: .regularExpression)
            let split = splittingDirectives(linked)
            if trimmed.range(of: #"^https?://\S+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return "[\(trimmed)](\(trimmed))"
            }
            return split
        }.joined(separator: "\n")
    }

    private static let directive = try? NSRegularExpression(pattern: #"::(?=[A-Za-z][\w-]*\{)"#)

    /// A directive (`::name{`) split by a zero-width space, outside code
    /// spans (drawn as written there): an address's `::` (IPv6) stays too.
    private static func splittingDirectives(_ line: String) -> String {
        guard line.contains("::"), let directive else { return line }
        let code = ReplyHTML.codeSpans(in: line)
        let result = NSMutableString(string: line)
        let matches = directive.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
        for match in matches.reversed() where !code.contains(where: { NSLocationInRange(match.range.location, $0) }) {
            result.replaceCharacters(in: match.range, with: ":\u{200B}:")
        }
        return result as String
    }

    private static func longestBacktickRun(_ text: String) -> Int {
        var longest = 0, run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest
    }
}

/// The host's feed listener: where it listens and whether it answers.
struct FeedListener: Hashable {
    enum State: String {
        case listening
        /// Another program has its port.
        case taken
        case off
    }

    let enabled: Bool
    let port: Int
    /// auto, local or network.
    let bind: String
    /// The address it binds (127.0.0.1 is this host only).
    let host: String
    let state: State

    init(_ raw: [String: Any]?) {
        enabled = raw?["enabled"] as? Bool ?? false
        port = (raw?["port"] as? NSNumber)?.intValue ?? 8650
        bind = raw?["bind"] as? String ?? "auto"
        host = raw?["host"] as? String ?? "127.0.0.1"
        state = (raw?["state"] as? String).flatMap(State.init(rawValue:)) ?? .off
    }

    /// Only programs on the Hermes host itself can reach it.
    var hostOnly: Bool { host == "127.0.0.1" || host == "localhost" }
}

/// What `GET /feeds` answers for one profile.
struct FeedsListing: Hashable {
    let feeds: [FeedSummary]
    let listener: FeedListener
}

/// A page of reports, newest first, and the cursor for the next.
struct FeedReportsPage: Hashable {
    let reports: [FeedReport]
    let next: String?
}

/// The plugin's `/feeds` routes for one profile.
struct FeedsClient {
    static let capability = "feeds"
    static let path = "/api/plugins/conduit_push/feeds"

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]

    enum Failure: Error, Equatable {
        case malformed
        /// The feed or report is gone (404, 410).
        case gone
        /// The host refused it, with its reason.
        case refused(String)
    }

    let profile: String
    let request: Request

    @MainActor
    func list() async throws -> FeedsListing {
        let answer = try await send(route(), "GET")
        guard let rows = answer["feeds"] as? [[String: Any]] else { throw Failure.malformed }
        return FeedsListing(feeds: rows.compactMap(FeedSummary.init),
                            listener: FeedListener(answer["listener"] as? [String: Any]))
    }

    @MainActor
    func create(name: String, push: FeedPush) async throws -> FeedSummary {
        let answer = try await send(route(), "POST", ["name": name, "push": push.rawValue])
        guard let feed = FeedSummary(answer["feed"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return feed
    }

    /// Changes the named fields (name, group, pinned, muted, push, inbox_dot,
    /// hermes_reports, keep_days, keep_reports).
    @MainActor
    func update(_ id: String, _ changes: [String: Any]) async throws -> FeedSummary {
        let answer = try await send(route(id), "PATCH", changes)
        guard let feed = FeedSummary(answer["feed"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return feed
    }

    @MainActor
    func rotate(_ id: String, keepOld: Bool) async throws -> FeedSummary {
        let answer = try await send(route(id, "rotate"), "POST", ["keep_old": keepOld])
        guard let feed = FeedSummary(answer["feed"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return feed
    }

    @MainActor
    func delete(_ id: String) async throws {
        _ = try await send(route(id), "DELETE")
    }

    /// Newest first; `feed` nil reads every feed of the profile, and
    /// `unmuted` leaves muted feeds out, as All unread does.
    @MainActor
    func reports(feed: String?, unread: Bool = false, severity: FeedSeverity? = nil, query: String? = nil,
                 unmuted: Bool = false, before: String? = nil, limit: Int = 50) async throws -> FeedReportsPage {
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if let feed { items.append(URLQueryItem(name: "feed", value: feed)) }
        if unread { items.append(URLQueryItem(name: "unread", value: "true")) }
        if unmuted { items.append(URLQueryItem(name: "unmuted", value: "true")) }
        if let severity { items.append(URLQueryItem(name: "severity", value: severity.rawValue)) }
        if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let before { items.append(URLQueryItem(name: "before", value: before)) }
        var components = URLComponents()
        components.queryItems = items
        let answer = try await send(route("reports", query: components.percentEncodedQuery), "GET")
        guard let rows = answer["reports"] as? [[String: Any]] else { throw Failure.malformed }
        return FeedReportsPage(reports: rows.compactMap(FeedReport.init), next: answer["next"] as? String)
    }

    @MainActor
    func report(_ id: String) async throws -> FeedReport {
        let answer = try await send(route("reports", id), "GET")
        guard let report = FeedReport(answer["report"] as? [String: Any] ?? [:]) else { throw Failure.malformed }
        return report
    }

    @MainActor
    func mark(_ ids: [String], read: Bool) async throws {
        _ = try await send(route("reports", "mark"), "POST", ["ids": ids, "read": read])
    }

    /// Marks read what was filed up to `upTo` (what the user saw), of one
    /// feed or every one (`unmuted`: every one but a muted one).
    @MainActor
    func readAll(feed: String?, upTo: Date, unmuted: Bool = false) async throws {
        var body: [String: Any] = ["up_to": upTo.timeIntervalSince1970]
        if let feed { body["feed"] = feed }
        if unmuted { body["unmuted"] = true }
        _ = try await send(route("reports", "read-all"), "POST", body)
    }

    @MainActor
    func saveListener(enabled: Bool? = nil, port: Int? = nil, bind: String? = nil) async throws -> FeedListener {
        var body: [String: Any] = [:]
        if let enabled { body["enabled"] = enabled }
        if let port { body["port"] = port }
        if let bind { body["bind"] = bind }
        let answer = try await send(route("listener"), "PUT", body)
        return FeedListener(answer["listener"] as? [String: Any])
    }

    @MainActor
    private func send(_ path: String, _ method: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        let answer: [String: Any]
        do {
            answer = try await request(path, method, body)
        } catch DashboardTicketBridgeError.http(let status, _) where status == 404 || status == 410 {
            throw Failure.gone
        } catch DashboardTicketBridgeError.http(let status, let detail) where (400..<500).contains(status) {
            throw Failure.refused(Self.reason(detail))
        }
        guard answer["ok"] as? Bool ?? true else { throw Failure.malformed }
        return answer
    }

    /// The host's words for a refusal: its JSON `detail`, else the text.
    static func reason(_ detail: Any?) -> String {
        if let text = detail as? String {
            if let data = text.data(using: .utf8),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let said = object["detail"] as? String { return said }
            return text
        }
        return ""
    }

    func route(_ parts: String..., query: String? = nil) -> String {
        var path = Self.path
        for part in parts {
            path += "/" + (part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? part)
        }
        if let query, !query.isEmpty { path += "?" + query }
        return DashboardPath.withExplicitProfile(path, profile: profile)
    }

    static func isFeedID(_ id: String) -> Bool {
        id.range(of: #"^f_[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }

    static func isReportID(_ id: String) -> Bool {
        id.range(of: #"^r_[0-9a-f]{16}$"#, options: .regularExpression) != nil
    }

    static func date(_ raw: Any?) -> Date? {
        (raw as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    /// The address a sender posts to: the dashboard's host at the
    /// listener's port, or this host only when it listens on loopback.
    static func address(path: String, listener: FeedListener, dashboardURL: String?) -> String {
        let dashboardHost = dashboardURL.flatMap { URLComponents(string: $0)?.host }
        let host = listener.hostOnly ? "127.0.0.1"
            : (listener.host == "0.0.0.0" ? (dashboardHost ?? "127.0.0.1") : listener.host)
        // An IPv6 host keeps one pair of brackets, whether or not the dashboard's address gave it one.
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let shown = bare.contains(":") ? "[\(bare)]" : bare
        return "http://\(shown):\(listener.port)\(path)"
    }

    /// A line to paste in a terminal or a script that posts one report.
    static func curl(address: String, token: String) -> String {
        "curl -H \"Authorization: Bearer \(token)\" -H \"Content-Type: application/json\" "
            + "-d '{\"title\": \"Hello from my script\", \"severity\": \"info\"}' \(address)"
    }
}

enum FeedSettingsDraft {
    /// A field of a feed's settings once the host's value moved from `old`
    /// to `new` (renamed in a chat, read as the settings opened): one the
    /// user hasn't touched follows it, so Done never sends the old value
    /// back; one they're editing stays theirs.
    static func following<Value: Equatable>(_ draft: Value, from old: Value, to new: Value) -> Value {
        draft == old ? new : draft
    }
}

/// When a feed's settings close under the Inbox list (#4413, #4423): a
/// feed tapped on the list is listed as they open, so they close once it
/// isn't; New Feed's wait for the list to read the new feed first. Either
/// closes once the list leaves the dashboard they opened on (its `leaves`
/// count moved on, issue 4437), or reads another one, so a new feed the
/// list never read can't keep them over another dashboard's Inbox, one
/// with no feeds included.
struct FeedSettingsListing: Equatable {
    /// What the settings see of the list.
    struct Seen: Equatable {
        var listed: Bool
        var dashboard: UUID?
        /// The list's `leaves`: every dashboard leave counts one.
        var leaves: Int = 0
    }

    /// The list has held the feed since the settings opened.
    private(set) var listedOnce: Bool
    /// The dashboard they opened on: the list's, or the one on screen when
    /// the list hasn't read one yet (New Feed before the Inbox's first
    /// read); nil with none at all.
    let openedOn: UUID?
    /// The list's `leaves` when they opened.
    let openedAtLeaves: Int

    init(listedOnce: Bool, openedOn: UUID?, openedAtLeaves: Int = 0) {
        self.listedOnce = listedOnce
        self.openedOn = openedOn
        self.openedAtLeaves = openedAtLeaves
    }

    /// Whether the settings close on what they see now.
    mutating func closes(_ seen: Seen) -> Bool {
        if seen.leaves != openedAtLeaves { return true }
        if let openedOn, let dashboard = seen.dashboard, dashboard != openedOn { return true }
        if seen.listed {
            listedOnce = true
            return false
        }
        return listedOnce
    }
}

/// One profile's feeds the Inbox reads: the dashboard on screen's, or
/// another combined dashboard's through its kept connection.
struct FeedSource: Hashable {
    let profile: String
    /// The host's or profile's name, shown on its feeds; nil for the profile in use.
    /// Not part of its identity: a store renamed (a profile that becomes the one in
    /// use) keeps its cached feeds, listener and edits.
    @EqualityIgnored var label: String? = nil
    /// Another combined dashboard; nil for the one on screen.
    var dashboardID: UUID? = nil
}

/// A feed in the Inbox, with the store that keeps it: two hosts may each
/// have a feed of the same name, and each keeps its own.
struct FeedRow: Identifiable, Hashable {
    let source: FeedSource
    var feed: FeedSummary

    var id: String { "\(source.dashboardID?.uuidString ?? "")|\(source.profile)|\(feed.id)" }
}

/// Feeds that share a folder (their group name), listed together.
struct FeedFolder: Identifiable, Hashable {
    /// As the first of its feeds in the list's order spells it.
    let name: String
    /// Its feeds, in the list's order: none pinned or muted.
    let rows: [FeedRow]

    var id: String { Self.key(name) }
    var unread: Int { rows.reduce(0) { $0 + $1.feed.unread } }
    var hasCriticalUnread: Bool { rows.contains { $0.feed.criticalUnread > 0 } }

    /// One folder for every casing of a name.
    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// A report in a list, with its store.
struct FeedReportRow: Identifiable, Hashable {
    let source: FeedSource
    var report: FeedReport
    /// The dashboard it was read from: its store's for another combined
    /// dashboard's, else the one on screen then. A switch since doesn't
    /// move it (Ask Hermes goes back there; a mark reads its kept
    /// connection or fails).
    var dashboard: UUID? = nil

    var id: String { "\(source.dashboardID?.uuidString ?? "")|\(source.profile)|\(report.id)" }
}

/// A report list read again over its stores (desktop#1692): a store that
/// answered takes its first page and next page; one whose read failed
/// keeps the rows and next page it had, as the feeds list keeps a store it
/// can't read; a store the list no longer reads goes.
enum FeedReportsReread {
    /// What the rows on screen answer: the dashboard and the filters.
    struct Key: Equatable {
        let dashboard: UUID?
        let severity: FeedSeverity?
        let unreadOnly: Bool
    }

    enum Answer {
        case read(FeedSource, [FeedReportRow], next: String?)
        case failed(FeedSource)
    }

    /// What the last finished read, and each Load More since, left: a read
    /// starting while another is on its way (the view's cursors empty
    /// meanwhile) still keeps a failed store's next page from here.
    struct Kept: Equatable {
        private(set) var key: Key?
        private(set) var cursors: [FeedSource: String] = [:]
        /// Stores whose last Load More failed: a read again that keeps one's
        /// next page offers Try Again for it again, since its last row may
        /// already be on screen and won't ask for the page by itself.
        private(set) var moreFailed: Set<FeedSource> = []

        /// A read for `key` finished with `answers` over the rows `shown`.
        /// `dropsKept`: a kept row (from a store whose read failed) the list
        /// no longer shows, such as a feed muted since in All unread.
        mutating func finish(_ key: Key, shown: [FeedReportRow], answers: [Answer],
                             dropsKept: (FeedReportRow) -> Bool = { _ in false })
            -> (rows: [FeedReportRow], cursors: [FeedSource: String], moreFailed: Bool) {
            let same = self.key == key
            self.key = key
            let merged = FeedReportsReread.merge(shown: same ? shown : [], cursors: same ? cursors : [:], answers: answers)
            var failed = Set<FeedSource>()
            for case .failed(let source) in answers { failed.insert(source) }
            let rows = merged.rows.filter { !(failed.contains($0.source) && dropsKept($0)) }
            // A failed store whose kept rows all went keeps its next page:
            // Load More reads it with the stores at the floor, so older
            // reports of its other feeds come with it, and a page with none
            // clears it (#4650's review, `storesToPage`).
            let next = merged.cursors
            cursors = next
            moreFailed = same ? moreFailed.filter { failed.contains($0) && next[$0] != nil } : []
            return (rows, next, !moreFailed.isEmpty)
        }

        /// Load More read `source`'s next page.
        mutating func pageRead(_ source: FeedSource, next: String?) {
            cursors[source] = next
            moreFailed.remove(source)
        }

        /// Load More's page from `source` failed; its cursor stays.
        mutating func pageFailed(_ source: FeedSource) {
            moreFailed.insert(source)
        }
    }

    /// What the list shows, newest first: a store with more pages hides
    /// nothing older than its oldest report read, so another store's older
    /// ones wait for that store's next page. `paged`: the stores with a next
    /// page as the last finished read (and Load More since) left them, not
    /// a read still on its way, so rows don't show and go again while one
    /// is (issue 4522).
    static func shown(_ loaded: [FeedReportRow], paged: some Collection<FeedSource>) -> [FeedReportRow] {
        let floors = paged.compactMap { source in
            loaded.lazy.filter { $0.source == source }.map(\.report.at).min()
        }
        guard let floor = floors.max() else { return loaded }
        return loaded.filter { $0.report.at >= floor }
    }

    /// The stores Load More reads next: those whose oldest report read is
    /// the list's floor (as `shown` takes it), and those with a next page
    /// but no row shown, such as a failed store whose kept rows all went.
    /// Those set no floor, so a page of theirs that comes back empty never
    /// leaves the others unread with no row left to ask for more (#4657's
    /// review); the desktop's `storesToPage` does the same.
    static func storesToPage(_ loaded: [FeedReportRow], cursors: [FeedSource: String]) -> [FeedSource] {
        let oldest = Dictionary(uniqueKeysWithValues: cursors.keys.map { source in
            (source, loaded.lazy.filter { $0.source == source }.map(\.report.at).min())
        })
        let floor = oldest.values.compactMap { $0 }.max()
        return cursors.keys.filter { source in
            guard let at = oldest[source] ?? nil else { return true }
            return at == floor
        }
    }

    /// The page Mark All as Read was tapped on: its marks land on the rows
    /// shown only while the page still shows that read's rows. The filters
    /// and dashboard alone can match again after a round trip (A, then B,
    /// then A) whose reads brought in other rows, so the read counts too
    /// (issue 4522).
    struct MarkedPage: Equatable {
        let key: Key
        let reading: Int
    }

    /// Successful Mark All as Read marks on the rows shown, so a failed read
    /// right after, which keeps a store's rows, keeps them read: each store's
    /// reports up to the newest it marked, the feed's alone on a feed's page.
    static func applyingMarks(_ marks: [(source: FeedSource, upTo: Date)], feed: String?,
                              to rows: [FeedReportRow]) -> [FeedReportRow] {
        rows.map { row in
            guard marks.contains(where: { $0.source == row.source && row.report.at <= $0.upTo }),
                  feed.map({ $0 == row.report.feedID }) ?? true else { return row }
            var marked = row
            marked.report.read = true
            return marked
        }
    }

    static func merge(shown: [FeedReportRow], cursors: [FeedSource: String], answers: [Answer])
        -> (rows: [FeedReportRow], cursors: [FeedSource: String]) {
        var rows: [FeedReportRow] = []
        var next: [FeedSource: String] = [:]
        for answer in answers {
            switch answer {
            case .read(let source, let read, let cursor):
                rows += read
                next[source] = cursor
            case .failed(let source):
                // Under the store as it answers now: a label renamed since shows.
                rows += shown.filter { $0.source == source }
                    .map { FeedReportRow(source: source, report: $0.report, dashboard: $0.dashboard) }
                next[source] = cursors[source]
            }
        }
        return (rows, next)
    }
}

/// The Inbox's feeds, read from each store.
@MainActor
final class FeedsListModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    @Published private(set) var rows: [FeedRow] = [] {
        didSet { onRowsChange?(rows) }
    }
    @Published private(set) var listeners: [FeedSource: FeedListener] = [:]
    /// The stores whose feeds were read here at least once, one whose last
    /// read failed since included: no rows from any other means nothing.
    private(set) var storesRead: Set<FeedSource> = [] {
        didSet { onStoresRead?(storesRead) }
    }
    @Published private(set) var phase: Phase = .idle
    /// The dashboard the rows were read on: a store's key names only its
    /// profile, so another dashboard's rows never carry over.
    private(set) var dashboard: UUID?
    private var generation = 0
    /// Each store's changes made here (a mute, a rename): a read that
    /// started before one keeps the change rather than its older copy.
    private var edits: [FeedSource: Int] = [:]
    /// AppState's unread and dot counts follow the rows.
    var onRowsChange: (([FeedRow]) -> Void)?
    /// AppState's `feedStoresRead` follows it.
    var onStoresRead: ((Set<FeedSource>) -> Void)?

    var unread: Int { Self.unread(rows) }

    /// What All unread counts: every feed's unread but a muted one's.
    static func unread(_ rows: [FeedRow]) -> Int {
        rows.filter { !$0.feed.muted }.reduce(0) { $0 + $1.feed.unread }
    }

    /// What the Inbox dot counts: each feed's reports that light it under
    /// its own setting, a muted feed's left out as in All unread.
    static func dotUnread(_ rows: [FeedRow]) -> Int {
        rows.filter { !$0.feed.muted }.reduce(0) { $0 + $1.feed.dotUnread }
    }

    /// The feed list's order: pinned, then the rest, then muted; within
    /// each, unread first, then by name.
    static func ordered(_ rows: [FeedRow]) -> [FeedRow] {
        rows.sorted { left, right in
            func rank(_ row: FeedRow) -> Int { row.feed.muted ? 2 : (row.feed.pinned ? 0 : 1) }
            if rank(left) != rank(right) { return rank(left) < rank(right) }
            if (left.feed.unread > 0) != (right.feed.unread > 0) { return left.feed.unread > 0 }
            let order = left.feed.name.localizedStandardCompare(right.feed.name)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
    }

    /// The feeds section's parts: pinned feeds (on top, wherever their
    /// folder), each folder of the rest, then the feeds in none. A folder is
    /// the feeds sharing a group name, any casing, on any store the Inbox
    /// reads, so two hosts' "Servers" are one folder whose rows name their
    /// host. Muted feeds stay out: they have a section of their own.
    static func sections(_ rows: [FeedRow]) -> (pinned: [FeedRow], folders: [FeedFolder], loose: [FeedRow]) {
        let active = ordered(rows).filter { !$0.feed.muted }
        let pinned = active.filter(\.feed.pinned)
        let rest = active.filter { !$0.feed.pinned }
        var folders: [String: FeedFolder] = [:]
        var loose: [FeedRow] = []
        for row in rest {
            let name = row.feed.group.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                loose.append(row)
                continue
            }
            let key = FeedFolder.key(name)
            folders[key] = FeedFolder(name: folders[key]?.name ?? name, rows: (folders[key]?.rows ?? []) + [row])
        }
        let sorted = folders.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (pinned, sorted, loose)
    }

    /// Every folder name in use, for a feed's settings to offer.
    static func folderNames(_ rows: [FeedRow]) -> [String] {
        var seen: [String: String] = [:]
        for row in ordered(rows) {
            let name = row.feed.group.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, seen[FeedFolder.key(name)] == nil { seen[FeedFolder.key(name)] = name }
        }
        return seen.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The search over feed names, their groups and their host's name.
    static func matching(_ rows: [FeedRow], query: String) -> [FeedRow] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return rows }
        return rows.filter {
            $0.feed.name.localizedCaseInsensitiveContains(words)
                || $0.feed.group.localizedCaseInsensitiveContains(words)
                || ($0.source.label?.localizedCaseInsensitiveContains(words) ?? false)
        }
    }

    /// Reads every store again; one that can't be read keeps its rows, and
    /// the list fails only when none answered.
    func reload(_ sources: [FeedSource], on dashboard: UUID?, client: (FeedSource) -> FeedsClient) async {
        if dashboard != self.dashboard {
            reset()
            self.dashboard = dashboard
        }
        generation += 1
        let reading = generation
        // With its rows goes the word that a store was read, at once: a wider
        // read can take over before this one ends.
        storesRead.formIntersection(sources)
        rows = rows.filter { sources.contains($0.source) }
        if rows.isEmpty, phase != .loaded { phase = .loading }
        var read: [FeedRow] = []
        var heard: [FeedSource: FeedListener] = [:]
        var failure: Error?
        var answered: Set<FeedSource> = []
        var stamps: [FeedSource: Int] = [:]
        for source in sources {
            stamps[source] = edits[source, default: 0]
            do {
                let listing = try await client(source).list()
                guard reading == generation else { return }
                read += listing.feeds.map { FeedRow(source: source, feed: $0) }
                heard[source] = listing.listener
                answered.insert(source)
            } catch {
                guard reading == generation, !(error is CancellationError) else { return }
                failure = failure ?? error
                // Kept under the store's name now (a store's label isn't its identity).
                read += rows.filter { $0.source == source }.map { FeedRow(source: source, feed: $0.feed) }
                heard[source] = listeners[source]
            }
        }
        guard reading == generation else { return }
        let changed = Set(stamps.filter { edits[$0.key, default: 0] != $0.value }.keys)
        let named = Dictionary(sources.map { ($0, $0) }, uniquingKeysWith: { first, _ in first })
        read = read.filter { !changed.contains($0.source) }
            + rows.filter { changed.contains($0.source) }.map { FeedRow(source: named[$0.source] ?? $0.source, feed: $0.feed) }
        for source in changed { heard[source] = listeners[source] }
        rows = Self.ordered(read)
        listeners = heard
        // A store changed here meanwhile kept its rows from before, so this
        // read of it doesn't count.
        storesRead.formUnion(answered.subtracting(changed))
        if let failure, answered.isEmpty, !sources.isEmpty {
            phase = .failed(Self.describe(failure))
        } else {
            phase = .loaded
        }
    }

    /// Whether a change asked for on `dashboard` still belongs here: one
    /// that answers after a switch is the dashboard left's, and shows on
    /// the next read there rather than in this list.
    private func owns(_ dashboard: UUID?) -> Bool {
        dashboard == self.dashboard
    }

    /// A feed the host changed (a rename, a rotate, a setting): shown at
    /// once, on the dashboard it was asked on.
    func replace(_ feed: FeedSummary, in source: FeedSource, askedOn dashboard: UUID?) {
        guard owns(dashboard) else { return }
        edits[source, default: 0] += 1
        guard let index = rows.firstIndex(where: { $0.source == source && $0.feed.id == feed.id }) else {
            rows = Self.ordered(rows + [FeedRow(source: source, feed: feed)])
            return
        }
        rows[index].feed = feed
        rows = Self.ordered(rows)
    }

    /// Whether a feed a page opened is still on the list: a dashboard or
    /// profile switch takes the list (and with it every feed it held), as
    /// does the feed deleted, here or elsewhere. A store whose read failed
    /// keeps its feeds listed.
    func lists(_ row: FeedRow) -> Bool {
        rows.contains { $0.id == row.id }
    }

    /// Whether a folder's page still stands: its folder is listed, or one
    /// of the feeds it showed last is (a feed moved out keeps the page, with
    /// the name the folder had); a switch taking the list closes it.
    func listsFolder(_ id: String, shown: [FeedRow]) -> Bool {
        Self.sections(rows).folders.contains { $0.id == id } || shown.contains { lists($0) }
    }

    func remove(_ feedID: String, in source: FeedSource, askedOn dashboard: UUID?) {
        guard owns(dashboard) else { return }
        edits[source, default: 0] += 1
        rows.removeAll { $0.source == source && $0.feed.id == feedID }
    }

    /// The listener as the host took it (turned on, a new port).
    func setListener(_ listener: FeedListener, for source: FeedSource, askedOn dashboard: UUID?) {
        guard owns(dashboard) else { return }
        edits[source, default: 0] += 1
        listeners[source] = listener
    }

    /// Dashboard leaves so far (`leave()`): a feed's settings opened before
    /// one close at it, whether or not the next dashboard's list reads.
    @Published private(set) var leaves = 0

    /// The list leaves its dashboard (a switch, a sign-out).
    func leave() {
        reset()
        leaves += 1
    }

    func reset() {
        generation += 1
        edits = [:]
        dashboard = nil
        rows = []
        listeners = [:]
        storesRead = []
        phase = .idle
    }

    static func describe(_ error: Error) -> String {
        switch error as? FeedsClient.Failure {
        case .malformed: return AppLocalization.string("Update the Conduit plugin")
        case .refused(let reason) where !reason.isEmpty: return reason
        case .gone: return AppLocalization.string("This feed is gone from its host.")
        default: return error.localizedDescription
        }
    }
}

/// A tapped `feed.report` push: the report to open, and where it lives.
struct FeedReportTarget: Identifiable, Equatable {
    let feedID: String
    let reportID: String
    var profile: String = "default"
    var dashboardID: UUID? = nil
    /// The push named a dashboard that isn't a UUID: it opens nothing.
    var hasMalformedDashboardID = false
    var relayGatewayID: String? = nil

    var id: String { "\(dashboardID?.uuidString ?? "-"):\(profile):\(reportID)" }

    /// A routing payload's report: type `feed.report` with a `feed` whose
    /// ids are as the relay checks them (relay/src/server.mjs
    /// FEED_ID_PATTERN and REPORT_ID_PATTERN); nil for anything else.
    static func parse(_ payload: [String: Any]) -> FeedReportTarget? {
        guard payload["type"] as? String == "feed.report",
              let feed = payload["feed"] as? [String: Any],
              let feedID = feed["id"] as? String, FeedsClient.isFeedID(feedID),
              let reportID = feed["report"] as? String, FeedsClient.isReportID(reportID)
        else { return nil }
        let rawDashboardID = (payload["dashboard_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dashboardID = rawDashboardID.isEmpty ? nil : UUID(uuidString: rawDashboardID)
        let gatewayID = (payload["gateway_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profile = (payload["profile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return FeedReportTarget(
            feedID: feedID,
            reportID: reportID,
            profile: profile.isEmpty ? "default" : profile,
            dashboardID: dashboardID,
            hasMalformedDashboardID: !rawDashboardID.isEmpty && dashboardID == nil,
            relayGatewayID: gatewayID.isEmpty ? nil : gatewayID
        )
    }

    /// The report a Pulse card is about (plugin 0.260.0, pulse_feeds): its
    /// subject, "feed:<profile>:<feed id>:<report id>"; nil for any other.
    /// The dashboard is the one whose Pulse the card is on.
    static func pulseSubject(_ subject: String) -> FeedReportTarget? {
        let parts = subject.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4, parts[0] == "feed" else { return nil }
        let feedID = parts[parts.count - 2], reportID = parts[parts.count - 1]
        let profile = parts[1..<(parts.count - 2)].joined(separator: ":")
        guard !profile.isEmpty, FeedsClient.isFeedID(feedID), FeedsClient.isReportID(reportID) else { return nil }
        return FeedReportTarget(feedID: feedID, reportID: reportID, profile: profile)
    }
}
