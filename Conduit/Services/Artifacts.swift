import Foundation

/// Something a chat produced that the user may want to open again: a file
/// Hermes sent or wrote, an HTML page it drew, a file the user attached, or a
/// link in a reply. The host's notifier plugin lists them (plugin 0.40+,
/// capability `artifacts`) from the profile's session store.
struct ArtifactItem: Identifiable, Equatable, Hashable {
    enum Kind: String {
        case image, video, audio, page, document, file, link
    }

    enum Source: String {
        /// Sent with a `MEDIA:` tag.
        case delivered
        /// Drawn in place with `::preview{file=…}`.
        case preview
        /// Written by one of Hermes' tools.
        case written
        /// A file the user sent.
        case attached
        /// A web link in a reply.
        case link
    }

    let kind: Kind
    let source: Source
    let name: String
    /// The file on the Hermes host, for everything but links.
    let path: String?
    let url: URL?
    let host: String?
    /// False when the host no longer has the file.
    fileprivate(set) var exists: Bool
    let size: Int64?
    let sessionID: String
    let sessionTitle: String
    /// Hermes' `messages.id` of the message it came from.
    let messageID: Int
    let date: Date
    /// The profile whose store listed it, when that isn't the profile in
    /// use: a bot's (a Bot Chat is kept in the bot's own profile), or
    /// another profile All shows. Its files are read through that profile.
    var otherProfile: String?
    /// That profile's name for the detail line, or for a Bot Chat the bot's.
    var otherProfileLabel: String?
    /// From a bot's Bot Chat: it goes by the bot's name and opens the way
    /// Bots opens it, in its store's profile.
    var isBotChat = false
    /// Saved (issue 2467): when, the user's note, and the copy the host
    /// keeps of a file, which opens once the original is gone. Set only on
    /// the rows of Saved (`ArtifactPinsClient`).
    var savedAt: Date?
    var note: String?
    var keptPath: String?
    /// Another combined dashboard's, listed in All through its kept
    /// connection (Eric, 2026-11-16); nil for the dashboard on screen's.
    /// Its files are read there, and it can't be saved or shown in a chat
    /// here.
    var dashboardID: UUID?
    /// Taken out of the lists with Remove from Artifacts, and listed because
    /// Show Removed is on.
    fileprivate(set) var isRemoved = false
    /// What the host knows it by: its path, else its address as the host
    /// spelled it.
    let hostID: String

    /// The file to open: the original while the host has it, else the
    /// copy kept when it was saved.
    var openPath: String? { exists ? path : keptPath }

    /// Whether a tap can open it: a link, a file still on the host, or a
    /// saved one's kept copy.
    var canOpen: Bool { url != nil && path == nil || openPath != nil }

    /// One path or URL is one artifact, listed at its newest mention, even
    /// when several chats sent it (the host lists it the same way).
    /// Another dashboard's is apart from this one's of the same path.
    var id: String {
        let own = path ?? url?.absoluteString ?? "\(messageID)|\(name)"
        return dashboardID.map { "\($0.uuidString)|\(own)" } ?? own
    }

    var isVisual: Bool { kind == .image || kind == .video }

    /// The row once Delete from Host took its file: a saved one opens its
    /// kept copy from then on.
    var goneFromHost: ArtifactItem {
        var row = self
        row.exists = false
        return row
    }

    init?(_ raw: [String: Any]) {
        guard let kindValue = raw["kind"] as? String, let kind = Kind(rawValue: kindValue),
              let sourceValue = raw["source"] as? String, let source = Source(rawValue: sourceValue),
              let sessionID = raw["session_id"] as? String, !sessionID.isEmpty,
              let messageID = raw["message_id"] as? Int,
              let timestamp = (raw["timestamp"] as? NSNumber)?.doubleValue else { return nil }
        let path = (raw["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let url = (raw["url"] as? String).flatMap(URL.init(string:)).flatMap { url -> URL? in
            guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return url
        }
        // A file needs its path; a link needs a web address.
        if source == .link {
            guard url != nil else { return nil }
        } else {
            guard path != nil else { return nil }
        }
        self.kind = kind
        self.source = source
        let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = name.isEmpty ? (path.map { ($0 as NSString).lastPathComponent } ?? url?.host() ?? "") : name
        self.path = path
        self.url = url
        self.hostID = path ?? raw["url"] as? String ?? ""
        self.isRemoved = raw["removed"] as? Bool ?? false
        self.host = raw["host"] as? String
        // A link has no file to miss.
        self.exists = source == .link || raw["exists"] as? Bool ?? true
        self.size = (raw["size"] as? NSNumber)?.int64Value
        self.sessionID = sessionID
        self.sessionTitle = (raw["session_title"] as? String) ?? ""
        self.messageID = messageID
        self.date = Date(timeIntervalSince1970: timestamp)
    }
}

/// What an Artifacts list reads for a preview: a PDF's first page, or a
/// video's frame, through the host's file route (16 MB at most).
enum ArtifactPreviewPolicy {
    static let readLimit: Int64 = 16 * 1024 * 1024

    static func isPDF(_ path: String) -> Bool { path.lowercased().hasSuffix(".pdf") }

    static func canRead(openPath: String, size: Int64?) -> Bool {
        guard !openPath.isEmpty else { return false }
        guard let size else { return true }
        return size <= readLimit
    }
}

/// The chips over an artifact list.
enum ArtifactFilter: String, CaseIterable, Identifiable, Equatable {
    case all, images, videos, audios, pages, files, links

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return AppLocalization.string("All")
        case .images: return AppLocalization.string("Images", table: .chat)
        case .videos: return AppLocalization.string("Videos", table: .chat)
        case .audios: return AppLocalization.string("Audios", table: .chat)
        case .pages: return AppLocalization.string("Pages", table: .chat)
        case .files: return AppLocalization.string("Files")
        case .links: return AppLocalization.string("Links")
        }
    }

    /// The host's `kind` filter; nil lists everything.
    var hostKind: String? { self == .all ? nil : rawValue }

    /// The five chips a host from before the video and audio groups has.
    static let legacy: [ArtifactFilter] = [.all, .images, .pages, .files, .links]

    /// The chips these hosts serve. Videos and Audios are the host's own
    /// groups; a plugin from before them keeps the five it has (its Images
    /// still lists videos and its Files audio), so the app never asks a
    /// host for a group it would refuse. Every host a list reads is
    /// checked, since All reads other combined dashboards' stores too.
    static func offered(by plugins: [NotifierPluginStatus]) -> [ArtifactFilter] {
        plugins.allSatisfy { $0.reports(ArtifactsClient.videoAudioCapability) } ? allCases : legacy
    }

    static func offered(by plugin: NotifierPluginStatus) -> [ArtifactFilter] {
        offered(by: [plugin])
    }

    func includes(_ kind: ArtifactItem.Kind) -> Bool {
        switch self {
        case .all: return true
        case .images: return kind == .image || kind == .video
        case .videos: return kind == .video
        case .audios: return kind == .audio
        case .pages: return kind == .page
        case .files: return kind == .audio || kind == .document || kind == .file
        case .links: return kind == .link
        }
    }
}

/// An artifact to open as the Artifacts page shows (Places' preview).
struct ArtifactOpenRequest: Equatable {
    let id = UUID()
    let at = Date()
    let item: ArtifactItem

    /// Asked just now: one the page never took (it didn't open) is
    /// forgotten rather than opened by a later visit.
    func isFresh(now: Date = Date()) -> Bool { now.timeIntervalSince(at) < 5 }
}

/// A day's artifacts, under one heading.
struct ArtifactDay: Identifiable {
    let day: Date
    let items: [ArtifactItem]

    var id: Date { day }
}

/// One page of artifacts and where the next one starts.
struct ArtifactPage: Equatable {
    let items: [ArtifactItem]
    /// Nil once the history is read to its start.
    let nextBefore: Int?
}

/// A session store an artifacts list reads: the profile in use, another
/// profile All shows, or a bot's Bot Chat, which is kept in the bot's own
/// profile.
struct ArtifactSource: Equatable {
    let profile: String
    /// The chat's ids; empty reads every chat in the profile.
    let sessionIDs: [String]
    /// The profile's name, or the bot's; nil for the profile in use.
    var label: String?
    var isBotChat = false
    /// A whole profile that is also a bot's: its Bot Chat's ids, whose
    /// rows go by the bot's name.
    var botChatIDs: [String] = []
    var botLabel: String?
    /// Another combined dashboard's store, read through its kept
    /// connection; nil for the dashboard on screen's.
    var dashboardID: UUID?
}

/// Several stores' pages as one list, newest first. Each store pages from
/// its own cursor, so a row shows once no store still paging could hold a
/// newer one: the list stops at the newest of their oldest rows read.
/// The rows each list showed last in this launch, by what it was read for
/// (`ArtifactsListKey`): the page pushed from Sessions and the one pushed
/// from Bots Home are two lists over the same stores, and each opens on the
/// rows the other showed last (other dashboards' and later pages included)
/// rather than on the stores' kept first pages, which a read cut short (the
/// page left mid-refresh) leaves part old (Eric, 2026-11-29). In memory
/// only; a refresh still reads Hermes again.
@MainActor
enum ArtifactsShownFeeds {
    private static var entries: [(key: ArtifactsListKey, feed: ArtifactFeed)] = []
    /// A few lists' worth: the page under each chip, a chat's sheet or two.
    static let limit = 8

    static func feed(for key: ArtifactsListKey) -> ArtifactFeed? {
        entries.last { $0.key == key }?.feed
    }

    /// How many times a dashboard's rows changed, or were forgotten with
    /// every other's: a list read before the last of them may still have
    /// what went, so it isn't kept.
    private static var changes: [UUID?: Int] = [:]
    private static var wipes = 0

    static func mark(for dashboard: UUID?) -> [Int] { [wipes, changes[dashboard, default: 0]] }

    /// `mark`: from before the rows were asked for, nil when they're known
    /// to follow every change.
    static func keep(_ feed: ArtifactFeed, for key: ArtifactsListKey, mark: [Int]? = nil) {
        guard mark.map({ $0 == self.mark(for: key.dashboard) }) ?? true else { return }
        entries.removeAll { $0.key == key }
        entries.append((key, feed))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    /// At Sign Out, Remove Dashboard and a chat's delete: the rows go with
    /// the kept lists they were read beside.
    static func forgetAll() {
        entries.removeAll()
        wipes += 1
    }

    /// After a removal, an Undo or a delete there: another dashboard's rows
    /// are as they were, and may be all it has to show offline.
    ///
    /// `mark`: the one of the list that asked for it, which takes the change
    /// out of its own rows. Returns that list's mark after it: still an old
    /// one when another list's change came before, which it hasn't read.
    @discardableResult
    static func forget(dashboard: UUID?, mark: [Int] = []) -> [Int] {
        let followed = mark == self.mark(for: dashboard)
        entries.removeAll { $0.key.dashboard == dashboard }
        changes[dashboard, default: 0] += 1
        return followed ? self.mark(for: dashboard) : mark
    }
}

struct ArtifactFeed: Equatable {
    struct Cursor: Equatable {
        let source: Int
        let before: Int
    }

    let sources: [ArtifactSource]
    private var read: [[ArtifactItem]]
    private var cursors: [Int?]
    /// How far back each store was read, by its oldest row; nil with none
    /// read yet. Kept apart from the rows: one removed or deleted since was
    /// still read, and the list's cutoff stays where reading got to.
    private var reach: [Date?]

    /// `pages` are the sources' first pages, in order; nil for one that
    /// couldn't be read, which then adds nothing.
    init(sources: [ArtifactSource], pages: [ArtifactPage?]) {
        self.sources = sources
        read = sources.indices.map { index in
            (index < pages.count ? pages[index]?.items : nil).map { Self.tagged($0, from: sources[index]) } ?? []
        }
        cursors = sources.indices.map { index in index < pages.count ? pages[index]?.nextBefore : nil }
        reach = read.map { $0.map(\.date).min() }
    }

    /// The rows to show, newest first, each artifact once.
    var items: [ArtifactItem] {
        let horizon = self.horizon
        var heads = Array(repeating: 0, count: read.count)
        var seen = Set<String>()
        var merged: [ArtifactItem] = []
        while true {
            // The newest next row of any store; a tie goes to the earlier one.
            var pick: Int?
            for index in read.indices where heads[index] < read[index].count {
                if let current = pick, read[current][heads[current]].date >= read[index][heads[index]].date { continue }
                pick = index
            }
            guard let index = pick else { break }
            let item = read[index][heads[index]]
            heads[index] += 1
            if let horizon, item.date < horizon { continue }
            if seen.insert(item.id).inserted { merged.append(item) }
        }
        return merged
    }

    /// The page to read next: from the store still paging whose rows read
    /// so far reach the least far back. Nil once every store is read.
    var nextCursor: Cursor? {
        var best: Cursor?
        var bestOldest: Date?
        for index in sources.indices {
            guard let before = cursors[index] else { continue }
            // A store with nothing read yet is read before anything else.
            guard let oldest = reach[index] else { return Cursor(source: index, before: before) }
            if bestOldest.map({ oldest > $0 }) ?? true {
                best = Cursor(source: index, before: before)
                bestOldest = oldest
            }
        }
        return best
    }

    /// Adds the page read at `cursor`.
    mutating func append(_ page: ArtifactPage, at cursor: Cursor) {
        guard sources.indices.contains(cursor.source), cursors[cursor.source] == cursor.before else { return }
        read[cursor.source] += Self.tagged(page.items, from: sources[cursor.source])
        cursors[cursor.source] = page.nextBefore
        reach[cursor.source] = (page.items.map(\.date) + [reach[cursor.source]].compactMap { $0 }).min()
    }

    /// After Remove from Artifacts, before the list is read again: gone, or
    /// marked in a list that shows what was removed.
    mutating func noteRemoved(_ ids: Set<String>, showRemoved: Bool) {
        change(ids, keeping: showRemoved) { $0.isRemoved = true }
    }

    /// After Delete from Host: gone, or missing in a list that shows
    /// missing files.
    mutating func noteDeleted(_ ids: Set<String>, showMissing: Bool) {
        change(ids, keeping: showMissing) { $0.exists = false }
    }

    private mutating func change(_ ids: Set<String>, keeping: Bool, _ change: (inout ArtifactItem) -> Void) {
        for index in read.indices {
            read[index] = read[index].compactMap { row in
                guard ids.contains(row.id) else { return row }
                guard keeping else { return nil }
                var row = row
                change(&row)
                return row
            }
        }
    }

    /// Whether one of this dashboard's other profiles lists the artifact
    /// too. A path on this host is the same file there; on a machine of
    /// that profile's own it isn't, and only Hermes can say.
    func lists(_ id: String, outside profile: String) -> Bool {
        sources.indices.contains { index in
            sources[index].dashboardID == nil && sources[index].profile != profile
                && read[index].contains { $0.id == id }
        }
    }

    /// Rows older than this wait: a store still paging may hold newer ones.
    private var horizon: Date? {
        var horizon: Date?
        for index in sources.indices where cursors[index] != nil {
            guard let oldest = reach[index] else { return .distantFuture }
            horizon = max(horizon ?? oldest, oldest)
        }
        return horizon
    }

    static func tagged(_ items: [ArtifactItem], from source: ArtifactSource) -> [ArtifactItem] {
        let botChat = Set(source.botChatIDs)
        guard source.label != nil || !botChat.isEmpty || source.dashboardID != nil else { return items }
        return items.map { item in
            var item = item
            item.dashboardID = source.dashboardID
            // Another dashboard's files are read as their profile there,
            // also a far chat's own (no label: it's the chat on screen).
            if source.dashboardID != nil { item.otherProfile = source.profile }
            if let label = source.label {
                item.otherProfile = source.profile
                item.otherProfileLabel = label
                item.isBotChat = source.isBotChat
            }
            if botChat.contains(item.sessionID) {
                item.isBotChat = true
                item.otherProfileLabel = source.botLabel ?? item.otherProfileLabel
            }
            return item
        }
    }
}

final class ArtifactsClient {
    static let capability = "artifacts"
    /// The host lists videos and audio on their own (`videos` and `audios`
    /// groups), rather than only inside Images and Files.
    static let videoAudioCapability = "artifact-video-audio"
    static let path = "/api/plugins/conduit_push/artifacts"
    static let pageSize = 60
    /// Whether the lists show files no longer on the host (off by default).
    static let showMissingKey = "artifacts.showMissing"

    typealias Request = @MainActor (_ path: String) async throws -> [String: Any]

    enum Failure: Error {
        case malformed
    }

    private let request: Request

    init(request: @escaping Request) {
        self.request = request
    }

    /// With `answers`, the store's list as it opens (`keptRoute`) is kept
    /// as Hermes gave it, so the list opens on it next time (#1533).
    @MainActor
    func page(_ source: ArtifactSource, filter: ArtifactFilter = .all, query: String = "",
              showMissing: Bool = true, showRemoved: Bool = false, before: Int? = nil,
              keptIn answers: KeptAnswers? = nil) async throws -> ArtifactPage {
        let path = Self.requestPath(profile: source.profile, sessionIDs: source.sessionIDs, filter: filter, query: query,
                                    showMissing: showMissing, showRemoved: showRemoved, before: before)
        // What was removed shows for a look, never as the list opens.
        guard before == nil, !showRemoved, let answers,
              let route = Self.keptRoute(source, filter: filter, query: query, showMissing: showMissing) else {
            return try Self.parse(await request(path), showMissing: showMissing)
        }
        // Only an answer the list can read is kept.
        return try Self.parse(await answers.keep(route, false) {
            let answer = try await self.request(path)
            _ = try ArtifactsClient.parse(answer)
            return answer
        }, showMissing: showMissing)
    }

    /// The route a store's list is kept under as it opens, of every kind
    /// and unsearched: its first page's request. A chat's own (a Bot
    /// Chat's included) is one of many, kept for the chats opened last.
    /// Nil for a filtered or searched list, which isn't kept.
    static func keptRoute(_ source: ArtifactSource, filter: ArtifactFilter, query: String, showMissing: Bool) -> String? {
        guard filter == .all, query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let path = requestPath(profile: source.profile, sessionIDs: source.sessionIDs, filter: .all, query: "",
                               showMissing: showMissing, before: nil)
        return source.sessionIDs.isEmpty ? path : OfflineChatCacheStore.lastOpenedRoutePrefix + path
    }

    /// The store's list as it opened last time, or nil when none is kept.
    @MainActor
    static func keptPage(_ source: ArtifactSource, filter: ArtifactFilter, query: String, showMissing: Bool,
                         in answers: KeptAnswers) -> ArtifactPage? {
        guard let route = keptRoute(source, filter: filter, query: query, showMissing: showMissing) else { return nil }
        return answers.kept(route).flatMap { try? parse($0, showMissing: showMissing) }.map { page in
            ArtifactPage(items: page.items.filter { !$0.isRemoved }, nextBefore: page.nextBefore)
        }
    }

    /// A kept answer without the rows of the chats `sessionIDs` name, as
    /// Hermes lists it once they're deleted, or nil when it has none.
    static func answer(_ answer: [String: Any], withoutRowsOf sessionIDs: Set<String>) -> [String: Any]? {
        guard let rows = answer["items"] as? [[String: Any]] else { return nil }
        let left = rows.filter { !sessionIDs.contains($0["session_id"] as? String ?? "") }
        guard left.count < rows.count else { return nil }
        var answer = answer
        answer["items"] = left
        return answer
    }

    /// What a profile's kept lists follow, by the host's ids.
    enum KeptChange {
        case removed(Set<String>)
        /// `was`: when each that was out before that removal had been taken
        /// out; it's listed again only by a mention after that.
        case restored(Set<String>, was: [String: Double])
        case deleted(Set<String>)

        var hostIDs: Set<String> {
            switch self {
            case .removed(let ids), .restored(let ids, _), .deleted(let ids): return ids
            }
        }
    }

    private static func hostID(_ row: [String: Any]) -> String {
        row["path"] as? String ?? row["url"] as? String ?? ""
    }

    /// Where the answer kept for `route` has its rows, or nil when it's not
    /// a list of artifacts: the page's or a chat's own, or Saved.
    private static func keptRows(_ route: String) -> String? {
        let prefix = OfflineChatCacheStore.lastOpenedRoutePrefix
        let asked = route.hasPrefix(prefix) ? String(route.dropFirst(prefix.count)) : route
        if asked.hasPrefix("\(path)?") { return "items" }
        return asked.hasPrefix("\(ArtifactPinsClient.path)?") ? "pins" : nil
    }

    /// Whether what's kept for `route` is a list of artifacts, or Saved.
    static func isKeptList(_ route: String) -> Bool { keptRows(route) != nil }

    /// Which of `hostIDs` the answer kept for `route` lists.
    static func kept(_ hostIDs: Set<String>, in answer: [String: Any], for route: String) -> Set<String> {
        guard let key = keptRows(route), let rows = answer[key] as? [[String: Any]] else { return [] }
        return hostIDs.intersection(rows.map(hostID))
    }

    /// The answer kept for `route` after `change`, or nil when it changes
    /// nothing there. A row that goes stays in the answer, marked, and the
    /// list leaves it out as it opens (`keptPage`): putting it back finds it
    /// there. Saved only follows a delete, and opens its copy from then on.
    static func answer(_ answer: [String: Any], keptFor route: String, after change: KeptChange) -> [String: Any]? {
        guard let key = keptRows(route), var rows = answer[key] as? [[String: Any]],
              !kept(change.hostIDs, in: answer, for: route).isEmpty else { return nil }
        for index in rows.indices where change.hostIDs.contains(hostID(rows[index])) {
            switch change {
            case .deleted:
                rows[index]["exists"] = false
            case .removed:
                guard key == "items" else { return nil }
                rows[index]["removed"] = true
            case .restored(_, let was):
                guard key == "items" else { return nil }
                let sent = (rows[index]["timestamp"] as? NSNumber)?.doubleValue ?? 0
                if let before = was[hostID(rows[index])], sent <= before { continue }
                rows[index]["removed"] = nil
            }
        }
        var answer = answer
        answer[key] = rows
        return answer
    }

    @MainActor
    func page(profile: String, sessionIDs: [String] = [], filter: ArtifactFilter = .all, query: String = "",
              showMissing: Bool = true, before: Int? = nil) async throws -> ArtifactPage {
        try Self.parse(await request(Self.requestPath(
            profile: profile, sessionIDs: sessionIDs, filter: filter, query: query, showMissing: showMissing,
            before: before
        )), showMissing: showMissing)
    }

    /// `sessionIDs` names one chat by every id it's known by; empty reads
    /// every chat in the profile.
    static func requestPath(profile: String, sessionIDs: [String], filter: ArtifactFilter, query: String,
                            showMissing: Bool = true, showRemoved: Bool = false, before: Int?) -> String {
        var parameters = ["limit=\(pageSize)"]
        for id in sessionIDs.sorted() {
            if let encoded = DashboardPath.encodedQueryComponent(id) { parameters.append("session_id=\(encoded)") }
        }
        if let kind = filter.hostKind { parameters.append("kind=\(kind)") }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty, let encoded = DashboardPath.encodedQueryComponent(words) {
            parameters.append("q=\(encoded)")
        }
        // The host leaves them out (plugin 0.51.8+), so a history of
        // deleted files doesn't leave pages mostly empty.
        if !showMissing { parameters.append("missing=hide") }
        if showRemoved { parameters.append("removed=show") }
        if let before { parameters.append("before=\(before)") }
        return DashboardPath.withExplicitProfile("\(path)?\(parameters.joined(separator: "&"))", profile: profile)
    }

    static func parse(_ response: [String: Any], showMissing: Bool = true) throws -> ArtifactPage {
        guard response["ok"] as? Bool == true, let rows = response["items"] as? [[String: Any]] else {
            throw Failure.malformed
        }
        // An older plugin lists missing files whatever it was asked.
        let items = rows.compactMap { ArtifactItem($0) }.filter { showMissing || $0.exists }
        // Each artifact once, so list identity holds whatever the host sends.
        return ArtifactPage(items: merged([], with: items), nextBefore: response["next_before"] as? Int)
    }

    /// `older` appended to `items`, each artifact once (its newest mention
    /// stays, which the earlier page holds).
    static func merged(_ items: [ArtifactItem], with older: [ArtifactItem]) -> [ArtifactItem] {
        var seen = Set(items.map(\.id))
        return items + older.filter { seen.insert($0.id).inserted }
    }

    /// Items grouped by the calendar day they came from, newest first.
    static func days(_ items: [ArtifactItem], calendar: Calendar = .current) -> [ArtifactDay] {
        var order: [Date] = []
        var groups: [Date: [ArtifactItem]] = [:]
        for item in items {
            let day = calendar.startOfDay(for: item.date)
            if groups[day] == nil { order.append(day) }
            groups[day, default: []].append(item)
        }
        return order.map { ArtifactDay(day: $0, items: groups[$0] ?? []) }
    }
}
