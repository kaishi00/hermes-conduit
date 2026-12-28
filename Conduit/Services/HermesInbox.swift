//
//  HermesInbox.swift
//  Conduit
//
//  Hermes scheduled-job Inbox (`cron/inbox.py`, `gateway/session_inbox.py`):
//  profile-scoped finished (and running) cron runs delivered with `--deliver inbox`,
//  with backend-authoritative read state (`last_read_at` watermark) shared across
//  Hermes Desktop, Web, and Conduit.
//

import Foundation

/// One scheduled-job result returned by Hermes' `inbox.list` RPC.
struct HermesInboxItem: Identifiable, Equatable, Sendable {
    let sessionID: String
    let jobID: String
    let jobName: String
    /// Delivery timestamp (Unix seconds from Hermes).
    let deliveredAt: Date
    let preview: String
    var unread: Bool
    /// True while the run session is still executing (`ended_at == nil` and not continued).
    /// Hermes refuses writes (`cron_session_read_only`) until the run finishes.
    let running: Bool
    /// The profile whose store listed it, when All profiles reads several
    /// (issue 4615); nil for the one in use when only it is read.
    var profile: String? = nil
    /// Another combined dashboard's run, listed through its kept connection
    /// beside the screen's while All shows that dashboard's chats; nil for
    /// the dashboard on screen's.
    var dashboardID: UUID? = nil

    /// Unique across the dashboards listed: one session id can name runs on
    /// two of them.
    var id: String { dashboardID.map { "\($0.uuidString)|\(sessionID)" } ?? sessionID }

    var displayName: String {
        let trimmed = jobName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let fallback = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? sessionID : fallback
    }

    /// The preview as the rows draw it: plain text.
    var trimmedPreview: String {
        Self.plainPreview(preview)
    }

    /// Hermes sends the start of the report's Markdown with every run of
    /// whitespace, line breaks too, turned into one space (cron/inbox.py), so
    /// block markers sit in the middle of the line. Those come off here; bold
    /// marks go through the same stripper as a task's rows. What's in code
    /// stays as written (`2**3`). A feed report's row uses this too
    /// (FeedReport.rowPreview), and the desktop has the same rules and test
    /// cases (inboxPreview.ts).
    static func plainPreview(_ raw: String) -> String {
        outsideCode(raw.trimmingCharacters(in: .whitespacesAndNewlines), change: plainProse)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text`, on one line, with `change` made to its prose only. What's in
    /// code is held aside meanwhile and put back as it was, a backtick or a
    /// pipe in it too (issue 5350): just the backticks around it go, or its
    /// fence and language.
    private static func outsideCode(_ text: String, change: (String) -> String) -> String {
        var code: [String] = []
        func putBack(_ text: String) -> String {
            replacing(heldCode, in: text) { index in
                Int(index).flatMap { code.indices.contains($0) ? code[$0] : nil } ?? ""
            }
        }
        func hold(_ regex: NSRegularExpression?, in text: String) -> String {
            replacing(regex, in: text) { inside in
                // A block inside a span is part of the span's text.
                let whole = putBack(inside)
                code.append(whole)
                return "\u{E000}\(code.count - 1)\u{E001}"
            }
        }
        var prose = text.replacingOccurrences(of: #"[\x{E000}\x{E001}]"#, with: "", options: .regularExpression)
        prose = hold(fencedBlock, in: prose)
        prose = hold(codeSpan, in: prose)
        return putBack(change(prose.replacingOccurrences(of: "`", with: "")))
    }

    /// Closed by a fence at least as long as the one that opened it; a block
    /// the preview cut short runs to the end. The last group is the code.
    private static let fencedBlock = try? NSRegularExpression(
        pattern: #"(?<!\S)((`|~)\2{2,})[^ `]*(?!\S) *(.*?) *(?:(?<!\S)\1\2*(?!\S)|$)"#
    )
    /// Closed by as many backticks as opened it, so fewer inside are its
    /// text. The last group is the code.
    private static let codeSpan = try? NSRegularExpression(pattern: "(?<!`)(`+)(?!`)(.*?)(?<!`)\\1(?!`)")
    /// Where `outsideCode` held a piece of code, by its place in the list.
    private static let heldCode = try? NSRegularExpression(pattern: #"\x{E000}([0-9]+)\x{E001}"#)

    /// Each match of `regex` replaced by what `replacement` makes of its
    /// last group.
    private static func replacing(
        _ regex: NSRegularExpression?,
        in text: String,
        with replacement: (String) -> String
    ) -> String {
        guard let regex else { return text }
        let source = text as NSString
        var result = ""
        var end = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: end, length: match.range.location - end))
            result += replacement(source.substring(with: match.range(at: match.numberOfRanges - 1)))
            end = NSMaxRange(match.range)
        }
        return result + source.substring(from: end)
    }

    /// `plainPreview`'s rules for text with no code in it.
    private static func plainProse(_ prose: String) -> String {
        func strip(_ text: String, _ pattern: String, _ template: String = "") -> String {
            text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        // Headings: any at the start, "##" and deeper further in ("# 4" stays).
        var text = strip(prose, "^ *(?:#{1,6} |> |[-*+] )+")
        text = strip(text, "(?<![^ ])#{2,6} ")
        text = strip(text, "!?\\[([^\\]]*)\\]\\([^()\\s]*\\)", "$1")
        // A table, known by its dashed row: its pipes become separators.
        let dashes = "\\|(?: ?(?::-+:?|-+:|-{2,}) ?\\|)+"
        if text.range(of: dashes, options: .regularExpression) != nil {
            text = strip(text, dashes)
            text = strip(text, " *\\|(?: *\\|)* *", " · ")
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        }
        text = strip(text, " {2,}", " ")
        return KanbanFullTextFormatter.plainPreview(text)
    }

    static func decode(from dict: [String: Any]) -> HermesInboxItem? {
        guard let sessionID = (dict["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else {
            return nil
        }
        let jobID = (dict["job_id"] as? String) ?? ""
        let jobName = (dict["job_name"] as? String) ?? jobID
        let deliveredSeconds: Double
        if let d = dict["delivered_at"] as? Double {
            deliveredSeconds = d
        } else if let i = dict["delivered_at"] as? Int {
            deliveredSeconds = Double(i)
        } else if let n = dict["delivered_at"] as? NSNumber {
            deliveredSeconds = n.doubleValue
        } else {
            deliveredSeconds = 0
        }
        let preview = (dict["preview"] as? String) ?? ""
        let unread = (dict["unread"] as? Bool) ?? false
        let running = (dict["running"] as? Bool) ?? false
        return HermesInboxItem(
            sessionID: sessionID,
            jobID: jobID,
            jobName: jobName,
            deliveredAt: Date(timeIntervalSince1970: deliveredSeconds),
            preview: preview,
            unread: unread,
            running: running
        )
    }
}

/// The runs that arrived on one day, as the Inbox groups them (issue 5309).
struct HermesInboxDay: Identifiable, Equatable, Sendable {
    /// The day's start; nil for runs Hermes gave no delivery time.
    let day: Date?
    var items: [HermesInboxItem]
    /// How many groups of this day come before it: a list out of order can
    /// hold one day twice.
    var repetition = 0

    /// The day's, not a run's: one that comes or goes leaves the day's other
    /// rows as they are.
    var id: String { "\(day?.timeIntervalSince1970 ?? 0)#\(repetition)" }

    /// The runs by day, in the list's order.
    static func grouping(_ items: [HermesInboxItem], calendar: Calendar = .current) -> [HermesInboxDay] {
        var days: [HermesInboxDay] = []
        for item in items {
            let day = item.deliveredAt.timeIntervalSince1970 > 0 ? calendar.startOfDay(for: item.deliveredAt) : nil
            if let last = days.last, last.day == day {
                days[days.count - 1].items.append(item)
            } else {
                days.append(HermesInboxDay(day: day, items: [item], repetition: days.filter { $0.day == day }.count))
            }
        }
        return days
    }
}

/// Decoded payload of Hermes' `inbox.list` RPC.
struct HermesInboxListResponse: Equatable, Sendable {
    let items: [HermesInboxItem]
    let unreadCount: Int

    static let defaultLimit = 200

    static func decode(from value: AnyCodable) -> HermesInboxListResponse {
        guard let dict = value.anyValue as? [String: Any] else {
            return HermesInboxListResponse(items: [], unreadCount: 0)
        }
        let rawItems = (dict["items"] as? [Any]) ?? []
        let items = rawItems.compactMap { entry -> HermesInboxItem? in
            guard let itemDict = entry as? [String: Any] else { return nil }
            return HermesInboxItem.decode(from: itemDict)
        }
        // Gateway-authored numbers can be outside `Int`'s range:
        // `exactIntValue` rejects those instead of trapping, and the decoded
        // items stand in when the count can't be read.
        let unreadCount = HermesClient.exactIntValue(AnyCodable(optionalJSONObject: dict["unread_count"]))
            .map { max(0, $0) } ?? items.filter(\.unread).count
        return HermesInboxListResponse(items: items, unreadCount: unreadCount)
    }
}

extension HermesInboxListResponse {
    /// Several profiles' lists as one (All profiles, issue 4615): newest
    /// first, each run tagged with the profile that listed it, the unread
    /// counts added.
    static func merging(_ lists: [(profile: String, response: HermesInboxListResponse)]) -> HermesInboxListResponse {
        var items: [HermesInboxItem] = []
        for (profile, response) in lists {
            items += response.items.map { item in
                var tagged = item
                tagged.profile = profile
                return tagged
            }
        }
        // Same-second runs keep one order whichever profile answered first.
        items.sort {
            if $0.deliveredAt != $1.deliveredAt { return $0.deliveredAt > $1.deliveredAt }
            if ($0.profile ?? "") != ($1.profile ?? "") { return ($0.profile ?? "") < ($1.profile ?? "") }
            return $0.sessionID < $1.sessionID
        }
        // A count no profile could hold saturates rather than traps (CodeRabbit on #4738).
        let unread = lists.reduce(0) { sum, list in
            let (total, overflow) = sum.addingReportingOverflow(list.response.unreadCount)
            return overflow ? Int.max : total
        }
        return HermesInboxListResponse(items: items, unreadCount: unread)
    }
}

extension HermesInboxListResponse {
    /// The screen's list with the other combined dashboards' beside it,
    /// each run tagged with its dashboard and profile, newest first, the
    /// unread counts added. `kept`: the runs a dashboard showed last whose
    /// list couldn't be read now, kept as they were rather than dropped.
    func addingFar(
        _ lists: [(dashboard: UUID, profile: String, response: HermesInboxListResponse)],
        kept: [HermesInboxItem] = []
    ) -> HermesInboxListResponse {
        guard !lists.isEmpty || !kept.isEmpty else { return self }
        var items = self.items
        var unread = unreadCount
        func add(_ count: Int) {
            let (total, overflow) = unread.addingReportingOverflow(count)
            unread = overflow ? Int.max : total
        }
        // A run already listed (one Hermes saved twice, read through both
        // addresses) is listed once, the first time, so a read or open of
        // it never reaches the other copy's dashboard (Greptile on #4844).
        var listed = Set(items.map(\.sessionID))
        for list in lists {
            var droppedUnread = 0
            for item in list.response.items {
                guard listed.insert(item.sessionID).inserted else {
                    if item.unread { droppedUnread += 1 }
                    continue
                }
                var tagged = item
                tagged.profile = list.profile
                tagged.dashboardID = list.dashboard
                items.append(tagged)
            }
            add(max(0, list.response.unreadCount - droppedUnread))
        }
        // A kept run stands only where no list read now has it: the screen's
        // and a live far list's copy win over a down twin's last one (GLM
        // and DeepSeek on #4844).
        let keptShown = kept.filter { listed.insert($0.sessionID).inserted }
        items += keptShown
        add(keptShown.filter(\.unread).count)
        items.sort {
            if $0.deliveredAt != $1.deliveredAt { return $0.deliveredAt > $1.deliveredAt }
            let lhs = $0.dashboardID?.uuidString ?? "", rhs = $1.dashboardID?.uuidString ?? ""
            if lhs != rhs { return lhs < rhs }
            if ($0.profile ?? "") != ($1.profile ?? "") { return ($0.profile ?? "") < ($1.profile ?? "") }
            return $0.sessionID < $1.sessionID
        }
        return HermesInboxListResponse(items: items, unreadCount: unread)
    }
}

/// Identifies one optimistic read/unread write, so answers for overlapping
/// toggles on the same session can't settle each other.
struct HermesInboxWriteToken: Equatable, Sendable {
    fileprivate let id: Int
}

/// Pure, scope-isolated state for the active dashboard's Hermes Inbox.
/// Mirrors Hermes Desktop's `apps/desktop/src/store/inbox.ts`: optimistic
/// read/unread writes are held in `pendingWrites` so an in-flight `inbox.list`
/// response cannot repaint stale read state over an unconfirmed user toggle.
struct HermesInboxState: Equatable {
    /// Whether `inbox.list` is known to exist on the connected server.
    /// `.unknown` until the first answer: a cold launch hasn't asked yet, so
    /// callers that only gate navigation (the V2 shell) must not treat it as
    /// unsupported. `.unsupported` is the server's `-32601` answer.
    enum Availability: Equatable, Sendable {
        case unknown
        case available
        case unsupported
    }

    /// Current `(dashboard, profile)` scope key.
    private(set) var scope: String = ""
    private(set) var availability: Availability = .unknown
    /// True once this dashboard answered `inbox.list`; false otherwise (an
    /// older server's `-32601` included).
    var available: Bool { availability == .available }
    /// True once the connected server answered `-32601` for `inbox.list`.
    var unsupported: Bool { availability == .unsupported }
    /// True once the current scope's first list landed.
    private(set) var loaded: Bool = false
    /// Non-nil when the current scope's first list failed (nothing to show yet).
    private(set) var loadError: String? = nil
    /// Non-nil when a later list read failed while showing cached rows; the
    /// rows stay and the page says the refresh failed until one succeeds.
    private(set) var refreshError: String? = nil
    private(set) var items: [HermesInboxItem] = []
    private(set) var unreadCount: Int = 0
    /// Bumped by every settled read-state write, so a list started before a
    /// write can't repaint the read state it already replaced.
    private(set) var readStateEpoch: Int = 0
    /// `sessionID -> desired unread` for in-flight `inbox.read` writes.
    private(set) var pendingWrites: [String: Bool] = [:]
    /// `sessionID -> unread` as the server last had it before the in-flight
    /// write chain started, so a failure after overlapping toggles restores
    /// the server's state rather than a superseded optimistic value.
    private(set) var pendingBaselines: [String: Bool] = [:]
    /// `sessionID -> write` for the newest in-flight write, so an older
    /// answer can't confirm or roll back a newer toggle.
    private(set) var pendingWriteTokens: [String: HermesInboxWriteToken] = [:]
    private var nextWriteTokenID: Int = 0

    static func scopeKey(dashboardID: UUID?, profile: String) -> String {
        scopeKey(dashboardID: dashboardID, profiles: [profile])
    }

    /// The scope of the profiles read together (All profiles, issue 4615):
    /// the same set in any order is one scope, so a switch between two of
    /// them keeps the rows.
    static func scopeKey(dashboardID: UUID?, profiles: [String]) -> String {
        let names = Set(profiles.map { profile -> String in
            let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "default" : trimmed.lowercased()
        })
        let listed = names.isEmpty ? "default" : names.sorted().joined(separator: "\u{0001}")
        return "\(dashboardID?.uuidString ?? "")\u{0000}\(listed)"
    }

    /// Switches to a new `(dashboard, profile)` scope, dropping cached items
    /// and pending writes from the previous scope. Keeps availability across
    /// profile switches on the same dashboard; resets it when switching
    /// dashboards (`resetAvailability: true`).
    mutating func enterScope(_ nextScope: String, resetAvailability: Bool = false) {
        if resetAvailability {
            availability = .unknown
        }
        guard scope != nextScope else { return }
        scope = nextScope
        items = []
        unreadCount = 0
        loaded = false
        loadError = nil
        refreshError = nil
        pendingWrites = [:]
        pendingBaselines = [:]
        pendingWriteTokens = [:]
    }

    /// Clears everything the signed-out session showed without waiting for a
    /// scope change (`AppState+Connection.disconnect()`). Availability goes
    /// back to unknown so the next sign-in rediscovers the feature.
    mutating func resetForSignOut() {
        availability = .unknown
        items = []
        unreadCount = 0
        loaded = false
        loadError = nil
        refreshError = nil
        pendingWrites = [:]
        pendingBaselines = [:]
        pendingWriteTokens = [:]
    }

    /// The state as displayed, without in-flight write settlement. A kept
    /// dashboard's copy takes this: the write's owner (and its rollback)
    /// stays on the dashboard it was made on, so the copy must not force an
    /// unconfirmed read state over later `inbox.list` answers. Any toggle
    /// still waiting goes back to the value Hermes had, since its answer can
    /// no longer reach this copy.
    func settledSnapshot() -> HermesInboxState {
        var copy = self
        for (sessionID, baseline) in pendingBaselines {
            guard let index = copy.items.firstIndex(where: { $0.sessionID == sessionID }),
                  copy.items[index].unread != baseline else { continue }
            copy.items[index].unread = baseline
            copy.unreadCount = Self.stepped(copy.unreadCount, up: baseline)
        }
        copy.pendingWrites = [:]
        copy.pendingBaselines = [:]
        copy.pendingWriteTokens = [:]
        return copy
    }

    /// Applies an `inbox.list` response if it belongs to the live scope and no
    /// read-state write settled while it was in flight (`fetchedAtEpoch`).
    /// Returns false when the response must be dropped and read again.
    @discardableResult
    mutating func applyList(_ response: HermesInboxListResponse, inScope targetScope: String, fetchedAtEpoch: Int? = nil) -> Bool {
        guard scope == targetScope else { return false }
        if let fetchedAtEpoch, fetchedAtEpoch != readStateEpoch { return false }
        var adjustedUnread = response.unreadCount
        var merged: [HermesInboxItem] = []
        merged.reserveCapacity(response.items.count)

        for var item in response.items {
            if let desiredUnread = pendingWrites[item.sessionID] {
                if item.unread == desiredUnread {
                    pendingWrites.removeValue(forKey: item.sessionID)
                    pendingBaselines.removeValue(forKey: item.sessionID)
                    pendingWriteTokens.removeValue(forKey: item.sessionID)
                } else {
                    adjustedUnread = Self.stepped(adjustedUnread, up: desiredUnread)
                    item.unread = desiredUnread
                }
            }
            merged.append(item)
        }
        // An item this window no longer lists keeps its pending write: a
        // write is settled above by a list item that matches it, or by its
        // RPC (`confirmOptimisticRead`, `rollbackOptimisticRead`), never by
        // the item's absence from a list.

        items = merged
        unreadCount = max(0, adjustedUnread)
        availability = .available
        loaded = true
        loadError = nil
        refreshError = nil
        return true
    }

    /// Records that the server does not implement `inbox.list` (`-32601`).
    mutating func applyUnsupported(inScope targetScope: String) {
        guard scope == targetScope else { return }
        availability = .unsupported
        items = []
        unreadCount = 0
        loaded = false
        loadError = nil
        refreshError = nil
        pendingWrites = [:]
        pendingBaselines = [:]
        pendingWriteTokens = [:]
    }

    /// Records a list load failure. After a landed list, transient failures
    /// keep the currently displayed items so the page doesn't blank out, and
    /// say the refresh failed until one succeeds.
    mutating func applyError(_ message: String, inScope targetScope: String) {
        guard scope == targetScope else { return }
        if !loaded {
            loadError = message
        } else {
            refreshError = message
        }
    }

    /// Optimistically marks a session read (`read == true`) or unread (`read == false`).
    /// Returns the write's token when the item existed and its state changed;
    /// pass it back to `confirmOptimisticRead` or `rollbackOptimisticRead`.
    mutating func beginOptimisticRead(sessionID: String, read: Bool, inScope targetScope: String) -> HermesInboxWriteToken? {
        guard scope == targetScope else { return nil }
        let desiredUnread = !read
        guard let index = items.firstIndex(where: { $0.sessionID == sessionID }),
              items[index].unread != desiredUnread else {
            return nil
        }
        // The first write of a chain keeps the server's state before any of
        // them landed, so the last failure restores that instead of a
        // superseded optimistic value.
        if pendingWrites[sessionID] == nil {
            pendingBaselines[sessionID] = items[index].unread
        }
        nextWriteTokenID &+= 1
        let token = HermesInboxWriteToken(id: nextWriteTokenID)
        items[index].unread = desiredUnread
        unreadCount = Self.stepped(unreadCount, up: desiredUnread)
        pendingWrites[sessionID] = desiredUnread
        pendingWriteTokens[sessionID] = token
        return token
    }

    /// Confirms an optimistic write succeeded.
    mutating func confirmOptimisticRead(sessionID: String, unread: Bool, token: HermesInboxWriteToken, inScope targetScope: String) {
        guard scope == targetScope else { return }
        guard pendingWriteTokens[sessionID] == token else {
            if pendingWrites[sessionID] != nil {
                // A newer write is still in flight: keep its override, and
                // make this answer the baseline a later failure restores.
                pendingBaselines[sessionID] = unread
            } else {
                // No write is pending: a newer toggle's rollback already
                // settled, and this answer is Hermes' state for the item.
                applyServerUnread(unread, sessionID: sessionID)
                readStateEpoch &+= 1
            }
            return
        }
        pendingWrites.removeValue(forKey: sessionID)
        pendingBaselines.removeValue(forKey: sessionID)
        pendingWriteTokens.removeValue(forKey: sessionID)
        applyServerUnread(unread, sessionID: sessionID)
        readStateEpoch &+= 1
    }

    /// Rolls back a failed optimistic write if the scope is still live and no
    /// newer write superseded it, restoring the server's state from before
    /// the write chain started.
    mutating func rollbackOptimisticRead(sessionID: String, read: Bool, token: HermesInboxWriteToken, inScope targetScope: String) {
        guard scope == targetScope, pendingWriteTokens[sessionID] == token else { return }
        pendingWrites.removeValue(forKey: sessionID)
        pendingWriteTokens.removeValue(forKey: sessionID)
        let baseline = pendingBaselines.removeValue(forKey: sessionID) ?? read
        readStateEpoch &+= 1
        guard let index = items.firstIndex(where: { $0.sessionID == sessionID }),
              items[index].unread == !read else { return }
        // Count only the change the row actually shows: the chain may have
        // left it on the value being restored already.
        if items[index].unread != baseline {
            unreadCount = Self.stepped(unreadCount, up: baseline)
            items[index].unread = baseline
        }
    }

    /// A count one up or one down: never below zero, and a count already at
    /// `Int.max` (a sum across profiles that overflowed) stays there.
    static func stepped(_ count: Int, up: Bool) -> Int {
        if up { return count == .max ? .max : count + 1 }
        return max(0, count - 1)
    }

    /// Puts one row on `unread` as the server reported it, counting only a
    /// real change to what's displayed.
    private mutating func applyServerUnread(_ unread: Bool, sessionID: String) {
        guard let index = items.firstIndex(where: { $0.sessionID == sessionID }),
              items[index].unread != unread else { return }
        items[index].unread = unread
        unreadCount = Self.stepped(unreadCount, up: unread)
    }

    /// Takes a run Hermes deleted off the list, and its unread off the count
    /// (issue 5336). A list asked for before that would bring the row back,
    /// so it's dropped and read again, as after a read-state write.
    mutating func forget(_ item: HermesInboxItem, inScope targetScope: String) {
        guard scope == targetScope else { return }
        readStateEpoch &+= 1
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        if items[index].unread { unreadCount = Self.stepped(unreadCount, up: false) }
        items.remove(at: index)
        pendingWrites.removeValue(forKey: item.sessionID)
        pendingBaselines.removeValue(forKey: item.sessionID)
        pendingWriteTokens.removeValue(forKey: item.sessionID)
    }

    /// True if `sessionID` is a known Inbox item that is still running on the server.
    func isRunningSession(_ sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return items.contains { $0.sessionID == sessionID && $0.running }
    }
}
