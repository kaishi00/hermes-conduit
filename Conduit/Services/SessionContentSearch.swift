//
//  SessionContentSearch.swift
//  Conduit
//
//  Full-text chat search for the Chats list. The search field filters the
//  chats Conduit has listed by title and preview at once; this asks Hermes'
//  own `GET /api/sessions/search` (session ids, then message text, then, on
//  newer hosts, titles) for chats whose messages hold the words, so a chat
//  that only *talked about* recycling is found too.
//
//  Request: `?q=<words>&limit=<n>[&profile=<name>]`, the profile in use the
//  way the other session routes take it. Response: `{"results": [row]}`,
//  one row per conversation (Hermes collapses a compression chain onto its
//  live tip): `session_id` (the tip), `lineage_root`, `snippet` (the match
//  marked `>>>like this<<<`), `role`, `source`, `model`, `session_started`;
//  newer hosts add `title`, `last_active`, `archived` and the rest of a list
//  row. No row says which message matched, so a result opens its chat, not
//  a message in it.
//
//  A Hermes without the route (404, 405, 410) is remembered per dashboard
//  connection, another combined dashboard's kept one included, and never
//  asked again on it; other failures keep the list's own matches and say
//  nothing.
//

import Foundation
import SwiftUI

/// A search snippet split into plain text and the words that matched.
struct SessionSearchSnippet: Equatable {
    struct Run: Equatable {
        let text: String
        let isMatch: Bool
    }

    let runs: [Run]

    var plainText: String { runs.map(\.text).joined() }
    var hasMatch: Bool { runs.contains(where: \.isMatch) }

    static let matchStart = ">>>"
    static let matchEnd = "<<<"

    /// Hermes' snippet on one line, with its `>>>…<<<` marks as match runs.
    /// A snippet without marks (a session-id hit's preview, the substring
    /// search short CJK queries take) gets the query's words marked instead.
    static func parse(_ raw: String, query: String) -> SessionSearchSnippet {
        let line = oneLine(raw)
        var runs: [Run] = []
        var remaining = Substring(line)
        var inMatch = false
        while !remaining.isEmpty {
            // Hermes closes every mark it opens, before it opens another: a
            // `>>>` with no `<<<` ahead of the next `>>>` is the message's
            // own text (a Python prompt, a quote), even before a real match.
            let marker = inMatch ? remaining.range(of: matchEnd) : openingMark(in: remaining)
            if let marker {
                append(String(remaining[..<marker.lowerBound]), isMatch: inMatch, to: &runs)
                remaining = remaining[marker.upperBound...]
                inMatch.toggle()
            } else {
                append(String(remaining), isMatch: inMatch, to: &runs)
                remaining = ""
            }
        }
        guard runs.contains(where: \.isMatch) else {
            return SessionSearchSnippet(runs: highlighting(words(in: query), in: line))
        }
        // A stray closing mark outside a match is noise, not text.
        runs = runs.map { Run(text: $0.text.replacingOccurrences(of: matchEnd, with: ""), isMatch: $0.isMatch) }
            .filter { !$0.text.isEmpty }
        return SessionSearchSnippet(runs: merged(runs))
    }

    /// The first `>>>` in `text` that Hermes closed: a `<<<` follows it
    /// before any other `>>>`.
    private static func openingMark(in text: Substring) -> Range<Substring.Index>? {
        var searchStart = text.startIndex
        while let open = text.range(of: matchStart, range: searchStart..<text.endIndex) {
            let rest = text[open.upperBound...]
            guard let close = rest.range(of: matchEnd) else { return nil }
            if let next = rest.range(of: matchStart), next.lowerBound < close.lowerBound {
                searchStart = next.lowerBound
                continue
            }
            return open
        }
        return nil
    }

    /// The snippet for a row: matched words semibold in the accent color.
    func attributed(matchColor: Color = .conduitAccent) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if run.isMatch {
                piece.font = .subheadline.weight(.semibold)
                piece.foregroundColor = matchColor
            }
            result += piece
        }
        return result
    }

    /// Newlines and runs of spaces become one space; FTS5's `...` ellipsis
    /// becomes `…`.
    static func oneLine(_ raw: String) -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var line = collapsed
        if line.hasPrefix("...") { line = "…" + line.dropFirst(3) }
        if line.hasSuffix("...") { line = line.dropLast(3) + "…" }
        return line
    }

    private static func words(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
    }

    /// `line` with every case- and diacritic-insensitive occurrence of
    /// `words` as a match run.
    private static func highlighting(_ words: [String], in line: String) -> [Run] {
        guard !line.isEmpty else { return [] }
        var matched: [Range<String.Index>] = []
        for word in words {
            var searchStart = line.startIndex
            while searchStart < line.endIndex,
                  let range = line.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<line.endIndex) {
                matched.append(range)
                searchStart = range.upperBound
            }
        }
        guard !matched.isEmpty else { return [Run(text: line, isMatch: false)] }
        matched.sort { $0.lowerBound < $1.lowerBound }
        var runs: [Run] = []
        var cursor = line.startIndex
        for range in matched {
            let start = max(range.lowerBound, cursor)
            guard start < range.upperBound else { continue }
            append(String(line[cursor..<start]), isMatch: false, to: &runs)
            append(String(line[start..<range.upperBound]), isMatch: true, to: &runs)
            cursor = range.upperBound
        }
        append(String(line[cursor...]), isMatch: false, to: &runs)
        return merged(runs)
    }

    private static func append(_ text: String, isMatch: Bool, to runs: inout [Run]) {
        guard !text.isEmpty else { return }
        runs.append(Run(text: text, isMatch: isMatch))
    }

    private static func merged(_ runs: [Run]) -> [Run] {
        var result: [Run] = []
        for run in runs {
            if let last = result.last, last.isMatch == run.isMatch {
                result[result.count - 1] = Run(text: last.text + run.text, isMatch: run.isMatch)
            } else {
                result.append(run)
            }
        }
        return result
    }
}

/// One conversation Hermes' full-text search found.
struct SessionContentSearchHit: Identifiable, Equatable {
    /// The conversation's live tip, the id that opens it.
    let sessionID: String
    let lineageRootID: String?
    /// Hermes' title for it; "" on hosts that don't send one.
    let title: String
    let snippet: SessionSearchSnippet
    let lastActive: TimeInterval?
    let isArchived: Bool
    /// The profile it was found in, when a search went to more than the
    /// one in use (the Chats list's All view).
    var profile: String? = nil
    /// Another combined dashboard it was found on, through its kept
    /// connection (All in a combined group, no-switch stage 4b).
    var dashboardID: UUID? = nil

    var id: String { sessionID }

    /// The ids a listed chat can carry for this conversation.
    var identities: Set<String> {
        var ids: Set<String> = [sessionID]
        if let lineageRootID, !lineageRootID.isEmpty { ids.insert(lineageRootID) }
        return ids
    }
}

/// A content match as the Chats list shows it: the listed chat it belongs
/// to when Conduit has one, for its title and its row actions.
struct SessionContentSearchRow: Identifiable, Equatable {
    let hit: SessionContentSearchHit
    let session: SessionSummary?
    /// The bot's workstream it was found in: it shows and opens as one.
    var workstream: BotWorkMatch? = nil

    /// Another profile's match carries its profile, as All's list rows do:
    /// two profiles can hold the same chat id.
    var id: String {
        (hit.dashboardID.map { $0.uuidString + "\u{1F}" } ?? "") + (hit.profile.map { $0.lowercased() + "\u{1F}" } ?? "") + openID
    }
    /// The id that opens it: the listed chat's, else Hermes' tip.
    var openID: String { session?.id ?? hit.sessionID }

    var title: String {
        if let title = session?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        let title = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? AppLocalization.string("Untitled conversation") : title
    }
}

enum SessionContentSearch {
    static let path = "/api/sessions/search"
    static let minimumQueryCharacters = 2
    /// Enough to scroll through; Hermes caps a page at 100.
    static let resultLimit = 20
    /// Rows asked of Hermes for those twenty: a worker stored before the
    /// `kanban` tag passes the source filter and is dropped after (hits), so
    /// a query its prompt matches ("task") mustn't crowd real chats out.
    static let searchLimit = resultLimit * 3

    /// Hermes session_rules/session_ids.py. Preserve separators only for whole IDs,
    /// not partial words or arbitrary full-text search syntax.
    static func isSessionID(_ text: String) -> Bool {
        text.range(of: #"^(?:[0-9]{8}_[0-9]{6}_[a-f0-9]{6,32}|cron_[A-Za-z0-9_.-]+_[0-9]{8}_[0-9]{6}|bg_(?:[0-9]{6}_)?[a-f0-9]{6}|(?:room|run)_[a-f0-9]{32}|api_[0-9]{9,}_[a-f0-9]{8}|api-[a-f0-9]{16}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})$"#, options: .regularExpression) != nil
    }

    /// A known ID (including a custom one) wins over words. nil means ordinary text;
    /// an empty array means a complete ID that may still be found off-page.
    static func exactRows(_ rows: [SessionSummary], query: String) -> [SessionSummary]? {
        guard !query.isEmpty else { return nil }
        let matches = rows.filter {
            $0.id == query || $0.storedSessionId == query || $0.lineageRootId == query || $0.alternateIds.contains(query)
        }
        return matches.isEmpty && !isSessionID(query) ? nil : matches
    }

    /// The words of `raw` Hermes can search, or nil while there's too little
    /// to ask about.
    static func searchableQuery(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minimumQueryCharacters else { return nil }
        if isSessionID(trimmed) { return trimmed }
        let words = VoiceChatFinder.searchQuery(trimmed)
        return words.isEmpty ? nil : words
    }

    static func path(query: String, profile: String) -> String {
        let encoded = DashboardPath.encodedQueryComponent(query) ?? ""
        // Kanban workers, tool integrations and one-shot runs aren't chats
        // (see SessionSource.hermesInternalSources), so they aren't results.
        return DashboardPath.withProfile(
            "\(path)?q=\(encoded)&limit=\(searchLimit)&exclude_sources=\(SessionSource.nonChatExcludedSources)",
            profile: profile
        )
    }

    /// A Hermes older than the route: it doesn't know the path or the method.
    static func isUnsupported(_ error: Error) -> Bool {
        guard case DashboardTicketBridgeError.http(let status, _) = error else { return false }
        return status == 404 || status == 405 || status == 410
    }

    /// The response's conversations in Hermes' order, one per id, the first
    /// `resultLimit` of them. Nil when the body isn't a search response at
    /// all (a host answering the path with something else).
    static func hits(from response: [String: Any], query: String) -> [SessionContentSearchHit]? {
        guard let rows = response["results"] as? [[String: Any]] else { return nil }
        let exact = isSessionID(query)
        var seen = Set<String>()
        let hits = rows.compactMap { row -> SessionContentSearchHit? in
            let id = (text(row["session_id"]) ?? text(row["id"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            // A worker stored before Hermes tagged them `kanban` passes the
            // source filter; newer hosts send the row's preview to tell one.
            guard !SessionSource.isLegacyKanbanWorker(source: text(row["source"]), preview: text(row["preview"])) else { return nil }
            let root = text(row["lineage_root"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if exact && id != query && root != query { return nil }
            return SessionContentSearchHit(
                sessionID: id,
                lineageRootID: root?.isEmpty == false ? root : nil,
                title: text(row["title"]) ?? "",
                snippet: SessionSearchSnippet.parse(row["snippet"] as? String ?? "", query: query),
                lastActive: epoch(row["last_active"]) ?? epoch(row["session_started"]) ?? epoch(row["started_at"]),
                isArchived: row["archived"] as? Bool ?? false
            )
        }
        return Array(hits.prefix(resultLimit))
    }

    /// The content matches the list doesn't already show: a hit for a chat
    /// among `listed` (the title and preview matches on screen) is dropped,
    /// as is an archived chat the list leaves out. `known` is every chat
    /// Conduit has for the profile, for titles; `allowed`, when set, keeps
    /// only matches among those chats (an active filter).
    ///
    /// In All, `owner` names each chat's profile and a hit's profile is its
    /// tag (else `activeProfile`), so a chat id two profiles share matches
    /// only within its own profile. Another combined dashboard's chat and
    /// hit lead theirs with that dashboard (`scopeKey`), so a chat id two
    /// dashboards share matches only on its own.
    static func rows(
        hits: [SessionContentSearchHit],
        listed: [SessionSummary],
        known: [SessionSummary],
        allowed: [SessionSummary]? = nil,
        activeProfile: String = "",
        owner: (SessionSummary) -> String = { _ in "" }
    ) -> [SessionContentSearchRow] {
        func scoped(_ profile: String, _ ids: [String]) -> [String] {
            let prefix = profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() + "\u{1F}"
            return ids.map { prefix + $0 }
        }
        func keys(_ session: SessionSummary) -> [String] { scoped(owner(session), identities(of: session)) }
        let listedIDs = Set(listed.flatMap(keys))
        var knownByID: [String: SessionSummary] = [:]
        for session in known {
            for id in keys(session) where knownByID[id] == nil { knownByID[id] = session }
        }
        let allowedIDs = allowed.map { Set($0.flatMap(keys)) }
        var shown = Set<String>()
        return hits.compactMap { hit -> SessionContentSearchRow? in
            let profile = scopeKey(dashboard: hit.dashboardID, profile: hit.profile ?? activeProfile)
            let hitIDs = Set(scoped(profile, Array(hit.identities)))
            guard hitIDs.isDisjoint(with: listedIDs) else { return nil }
            if let allowedIDs, hitIDs.isDisjoint(with: allowedIDs) { return nil }
            let session = scoped(profile, [hit.sessionID] + (hit.lineageRootID.map { [$0] } ?? []))
                .lazy.compactMap { knownByID[$0] }.first
            // A call Hermes archived at its end is still a listed row here
            // (#1124); a chat Conduit knows as archived stays out, as before.
            if session?.isArchived ?? hit.isArchived { return nil }
            let row = SessionContentSearchRow(hit: hit, session: session)
            guard shown.insert(row.id).inserted else { return nil }
            return row
        }
    }

    /// The owner a chat or hit is matched under in All: its profile, led by
    /// its dashboard when it's another combined dashboard's.
    static func scopeKey(dashboard: UUID?, profile: String) -> String {
        (dashboard.map { $0.uuidString + "|" } ?? "") + profile
    }

    static func identities(of session: SessionSummary) -> [String] {
        ([session.id, session.storedSessionId, session.lineageRootId].compactMap { $0 } + session.alternateIds)
            .filter { !$0.isEmpty }
    }

    private static func text(_ value: Any?) -> String? {
        if let string = value as? String, !string.isEmpty { return string }
        return jsonNumber(value)?.stringValue
    }

    private static func epoch(_ value: Any?) -> TimeInterval? {
        if let number = jsonNumber(value) {
            let seconds = number.doubleValue
            return seconds > 0 ? seconds : nil
        }
        if let text = value as? String, let seconds = Double(text), seconds > 0 { return seconds }
        return nil
    }

    /// A JSON number, never a JSON true or false, which also arrive as NSNumber.
    private static func jsonNumber(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }
}

/// The dashboard connections whose Hermes has no search route, held weakly:
/// a new connection (another dashboard, a fresh sign-in) is asked again.
@MainActor
final class SessionContentSearchSupport {
    static let shared = SessionContentSearchSupport()

    private let unsupported = NSHashTable<AnyObject>.weakObjects()

    func isUnsupported(_ scope: AnyObject) -> Bool { unsupported.contains(scope) }
    func markUnsupported(_ scope: AnyObject) { unsupported.add(scope) }
}

/// The Chats list's content search: debounced, one request at a time, and
/// only the latest query's answer is kept.
@MainActor
final class SessionContentSearchModel: ObservableObject {
    typealias Requester = @MainActor (String) async throws -> [String: Any]

    /// Where a search goes: the dashboard connection (its identity scopes
    /// the "unsupported" memory), the profile, and how to ask it.
    struct Context {
        let scope: AnyObject
        let profile: String
        /// More profiles to search with it (the Chats list's All view),
        /// one request each, their hits after the profile in use's.
        var otherProfiles: [String] = []
        let request: Requester
        /// The other combined dashboards' profiles to search too, each
        /// through its own kept connection, their hits after these.
        var farSearches: [FarSearch] = []
    }

    /// One profile of another combined dashboard to search, and how to ask it.
    struct FarSearch {
        let dashboardID: UUID
        let profile: String
        /// Its kept connection: another one is a new search, and its own
        /// missing search route is remembered as the screen's is.
        let scope: AnyObject
        let request: Requester

        var key: String { "\(dashboardID.uuidString)|\(profile)|\(String(describing: ObjectIdentifier(scope)))" }
    }

    /// The hits for `resultsQuery`, in Hermes' order.
    @Published private(set) var hits: [SessionContentSearchHit] = []
    /// The query `hits` answer; nil while there are none to show.
    @Published private(set) var resultsQuery: String?
    /// The current query is waiting for its debounce or for Hermes.
    @Published private(set) var isSearching = false

    private let support: SessionContentSearchSupport
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?
    private var generation = 0
    private var currentKey: Key?

    private struct Key: Equatable {
        let query: String
        let profile: String
        let otherProfiles: [String]
        let scope: ObjectIdentifier
        var far: [String] = []
    }

    init(
        support: SessionContentSearchSupport? = nil,
        debounce: Duration = .milliseconds(300),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        // The shared memory by default, so a list rebuilt on the same
        // connection doesn't ask an old Hermes again.
        self.support = support ?? .shared
        self.debounce = debounce
        self.sleep = sleep
    }

    deinit { task?.cancel() }

    /// Follows the search field. A new query cancels the one in flight and
    /// clears its hits; the same query on the same connection and profile
    /// changes nothing. Nil context (not connected) or a short query clears.
    func update(query raw: String, context: Context?) {
        // A Hermes on screen with no search route still lets the other
        // combined dashboards' be searched.
        guard let context, let query = SessionContentSearch.searchableQuery(raw),
              !support.isUnsupported(context.scope)
                || context.farSearches.contains(where: { !support.isUnsupported($0.scope) }) else {
            reset()
            return
        }
        let screenUnsupported = support.isUnsupported(context.scope)
        let key = Key(
            query: query,
            profile: context.profile,
            otherProfiles: context.otherProfiles,
            scope: ObjectIdentifier(context.scope),
            far: context.farSearches.map(\.key)
        )
        guard key != currentKey else { return }
        reset()
        currentKey = key
        // Searching from the first keystroke, debounce included: the list
        // doesn't flash "no results" before Hermes is asked.
        isSearching = true
        generation += 1
        let generation = generation
        let path = SessionContentSearch.path(query: query, profile: context.profile)
        let others: [(profile: String, path: String)] = screenUnsupported ? [] : context.otherProfiles.map {
            (profile: $0, path: SessionContentSearch.path(query: query, profile: $0))
        }
        let support = support
        let far = context.farSearches.filter { !support.isUnsupported($0.scope) }.map { (search: $0, path: SessionContentSearch.path(query: query, profile: $0.profile)) }
        let scope = context.scope
        let request = context.request
        let debounce = debounce
        let sleep = sleep
        task = Task { @MainActor [weak self] in
            do { try await sleep(debounce) } catch { return }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            // The other profiles are asked alongside this one, not one after
            // another behind it; one that fails is left out, as the list's
            // own matches still show (issue 1965).
            let sameHost: [Task<[SessionContentSearchHit], Never>] = others.map { other in
                Task { @MainActor () -> [SessionContentSearchHit] in
                    guard let response = try? await request(other.path) else { return [] }
                    return (SessionContentSearch.hits(from: response, query: query) ?? []).map { hit in
                        var hit = hit
                        hit.profile = other.profile
                        return hit
                    }
                }
            }
            let farSearches: [Task<[SessionContentSearchHit], Never>] = far.map { far in
                // Another combined dashboard's: one that fails, or whose
                // Hermes has no search route, is left out.
                Task { @MainActor () -> [SessionContentSearchHit] in
                    // Marked since the filter above (an older query's 404,
                    // or an answer of its that wasn't a search response):
                    // not asked.
                    guard !support.isUnsupported(far.search.scope) else { return [] }
                    let response: [String: Any]
                    do {
                        response = try await far.search.request(far.path)
                    } catch {
                        if SessionContentSearch.isUnsupported(error) { support.markUnsupported(far.search.scope) }
                        return []
                    }
                    guard let found = SessionContentSearch.hits(from: response, query: query) else {
                        support.markUnsupported(far.search.scope)
                        return []
                    }
                    return found.map { hit in
                        var hit = hit
                        hit.profile = far.search.profile
                        hit.dashboardID = far.search.dashboardID
                        return hit
                    }
                }
            }
            let all: [Task<[SessionContentSearchHit], Never>] = sameHost + farSearches
            let primary: Requester? = screenUnsupported ? nil : request
            await withTaskCancellationHandler {
                await self.collect(
                    primary: primary,
                    path: path,
                    others: sameHost,
                    far: farSearches,
                    query: query,
                    scope: scope,
                    generation: generation
                )
            } onCancel: {
                all.forEach { $0.cancel() }
            }
        }
    }

    /// Publishes this profile's hits as soon as they land, then each other
    /// profile's as it answers, in profile order so rows never reshuffle.
    /// The search reads as running until the last profile answers. The
    /// other combined dashboards' (`far`) go on whatever the one on screen
    /// answered, its search route missing included (nil `primary`).
    private func collect(
        primary: Requester?,
        path: String,
        others: [Task<[SessionContentSearchHit], Never>],
        far: [Task<[SessionContentSearchHit], Never>],
        query: String,
        scope: AnyObject,
        generation: Int
    ) async {
        var hits: [SessionContentSearchHit] = []
        var gathered = far
        if let primary {
            let outcome: Result<[String: Any], Error>
            do { outcome = .success(try await primary(path)) } catch { outcome = .failure(error) }
            // The bridge doesn't stop a request it already sent: an answer
            // for a query the field has moved past is dropped here.
            guard self.generation == generation else { return }
            switch outcome {
            case .success(let response):
                if let primaryHits = SessionContentSearch.hits(from: response, query: query) {
                    hits = primaryHits
                    gathered = others + far
                    self.hits = hits
                    resultsQuery = query
                } else {
                    others.forEach { $0.cancel() }
                    support.markUnsupported(scope)
                }
            case .failure(let error):
                others.forEach { $0.cancel() }
                if SessionContentSearch.isUnsupported(error) {
                    support.markUnsupported(scope)
                } else {
                    // A failed answer settles nothing: the same query,
                    // asked again, is sent again.
                    currentKey = nil
                }
            }
        }
        isSearching = !gathered.isEmpty
        for other in gathered {
            let found = await other.value
            guard self.generation == generation else { return }
            guard !found.isEmpty else { continue }
            hits += found
            self.hits = hits
            resultsQuery = query
        }
        isSearching = false
    }

    /// Drops the hits and any search in flight.
    func reset() {
        generation += 1
        task?.cancel()
        task = nil
        currentKey = nil
        if isSearching { isSearching = false }
        if !hits.isEmpty { hits = [] }
        if resultsQuery != nil { resultsQuery = nil }
    }

    /// Test seam: waits for the search in flight, if any, to settle.
    func waitForPendingSearch() async {
        await task?.value
    }
}

extension AppState {
    /// Where the Chats list's content search goes, while a dashboard is
    /// connected: its bridge, the profile in use, and the bridge's
    /// `requestJSON`, as the other dashboard routes are asked.
    var sessionContentSearchContext: SessionContentSearchModel.Context? {
        sessionContentSearchContext(acrossAllProfiles: false)
    }

    /// The same, and in All every other included profile too.
    func sessionContentSearchContext(acrossAllProfiles: Bool) -> SessionContentSearchModel.Context? {
        guard isConnected, let bridge = dashboardTicketBridge else { return nil }
        let others = acrossAllProfiles ? allProfilesIncluded.filter { !AppState.profilesMatch($0, activeProfile) } : []
        var context = SessionContentSearchModel.Context(scope: bridge, profile: activeProfile, otherProfiles: others) { [weak bridge] path in
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path)
        }
        // All lists the other combined dashboards' chats too: their
        // messages are searched through their kept connections.
        if acrossAllProfiles { context.farSearches = farContentSearches }
        return context
    }

    /// Each other combined dashboard's profiles whose chats All lists, kept
    /// and connected, to search through its kept connection (no-switch
    /// stage 4b).
    var farContentSearches: [SessionContentSearchModel.FarSearch] {
        guard isInCombinedGroup(activeDashboardID) else { return [] }
        return combinedDashboardChats.keys.sorted(by: { $0.uuidString < $1.uuidString }).flatMap { id -> [SessionContentSearchModel.FarSearch] in
            guard id != dashboardIDOnScreen, let kept = keptDashboardRuntimes[id], kept.runtime.isConnected,
                  let profiles = combinedDashboardChats[id]?.profiles else { return [] }
            let bridge = kept.bridge
            return profiles.map { profile in
                SessionContentSearchModel.FarSearch(
                    dashboardID: id, profile: profile, scope: bridge
                ) { [weak self, weak bridge] path in
                    guard let self, let bridge else { throw DashboardTicketBridgeError.notReady }
                    return try await self.readKeptDashboardJSON(bridge, path: path)
                }
            }
        }
    }

    /// Opens a match Hermes found on another combined dashboard that its
    /// list doesn't hold: as a chat link naming that dashboard is routed,
    /// in place through its kept connection, else through a switch there.
    func openFarContentSearchHit(_ hit: SessionContentSearchHit) {
        guard let dashboardID = hit.dashboardID else { return }
        PushNotificationService.shared.routeChatLink(ConduitNotificationTarget(
            profile: hit.profile ?? "default", sessionId: hit.sessionID, dashboardID: dashboardID, type: nil, isChatLink: true
        ))
    }
}

extension StringProtocol {
    /// Whether these words hold a Chats search's query, without case and without accents:
    /// "andre" finds "André" and "André" finds "Andre" (desktop issue 399), as the search
    /// inside messages above already matched.
    func matchesChatSearch<Query: StringProtocol>(_ query: Query) -> Bool {
        range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
