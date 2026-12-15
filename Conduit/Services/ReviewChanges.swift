import Foundation

/// What a self-improvement review changed (desktop issue 1757): the memory,
/// user profile and skill writes each review of a chat applied, with the
/// file each landed in, as the Conduit plugin keeps them
/// (`GET /review-changes`, plugin review_changes.py). A review's card lists
/// them when opened, and each one with a file opens it in the Folder's
/// editor, its folder as the root.
struct ReviewChange: Equatable, Identifiable {
    enum Area: String { case memory, user, skill }
    enum Action: String, CaseIterable { case added, changed, removed }

    var id: Int
    var area: Area
    var action: Action
    /// The skill's name.
    var name: String?
    /// The skill's file, when not its SKILL.md.
    var file: String?
    /// What the entry or text reads now (what went, for a removal).
    var text: String?
    /// What it read before a change.
    var before: String?
    /// The file on the host the change landed in, when there still is one.
    var path: String?
    /// The skill's folder.
    var folder: String?

    /// The folder its file opens in: the skill's own, else the file's.
    var openFolder: String? {
        guard let path, !path.isEmpty else { return nil }
        if let folder, !folder.isEmpty { return folder }
        return AppState.parentWorkspacePath(path)
    }
}

struct KeptReview: Equatable {
    var id: String
    /// On the host's clock.
    var at: Date
    /// Hermes' summary as the review's line shows it.
    var summary: String
    var changes: [ReviewChange]
}

enum ReviewChanges {
    static let capability = "review-changes"
    static let path = "/api/plugins/conduit_push/review-changes"

    static func route(sessionIDs: [String], profile: String) -> String {
        var seen = Set<String>()
        let ids = sessionIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        var components = URLComponents()
        components.path = path
        var items = ids.map { URLQueryItem(name: "session_id", value: $0) }
        if !profile.isEmpty, profile != "default" { items.append(URLQueryItem(name: "profile", value: profile)) }
        components.queryItems = items
        return components.string ?? path
    }

    static func parse(_ response: [String: Any]) -> [KeptReview] {
        guard let rows = response["reviews"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let at = row["at"] as? Double, let raw = row["changes"] as? [[String: Any]] else { return nil }
            let changes = raw.enumerated().compactMap { index, change -> ReviewChange? in
                guard let area = (change["area"] as? String).flatMap(ReviewChange.Area.init(rawValue:)),
                      let action = (change["action"] as? String).flatMap(ReviewChange.Action.init(rawValue:)) else { return nil }
                func text(_ key: String) -> String? { (change[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
                let name = text("name")
                if area == .skill, name == nil { return nil }
                return ReviewChange(id: index, area: area, action: action, name: name, file: text("file"), text: text("text"),
                                    before: text("before"), path: text("path"), folder: text("folder"))
            }
            guard !changes.isEmpty else { return nil }
            return KeptReview(id: row["id"] as? String ?? "", at: Date(timeIntervalSince1970: at),
                              summary: row["summary"] as? String ?? "", changes: changes)
        }
    }

    /// A review card's time, as its changes are matched by it.
    enum CardTime: Equatable {
        /// No time at all: the newest review with the card's words.
        case none
        case at(Date)
        /// A time that doesn't read can't bound the match, so the card
        /// shows its line alone rather than another review's changes.
        case unreadable
    }

    static func cardTime(_ timestamp: String) -> CardTime {
        guard !timestamp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        return MessageTimestampFormatter.date(from: timestamp).map(CardTime.at) ?? .unreadable
    }

    /// Whether an open card reads its changes now, and by which time: once,
    /// only while its host keeps them (a capability that lands with the card
    /// already open reads then), never on a time that doesn't read
    /// (issue 4536). Nil: no read.
    static func readsChanges(asked: Bool, hostKeeps: Bool, timestamp: String) -> CardTime? {
        guard !asked, hostKeeps else { return nil }
        let time = cardTime(timestamp)
        return time == .unreadable ? nil : time
    }

    private static func squashed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The kept review a card shows: one whose summary the card's text
    /// holds, nearest the card's time and within ten minutes of it (the
    /// newest, for a card with no time); else the nearest within two minutes.
    static func match(_ reviews: [KeptReview], summary: String, at date: Date?) -> KeptReview? {
        let text = squashed(summary)
        func distance(_ review: KeptReview) -> TimeInterval { date.map { abs(review.at.timeIntervalSince($0)) } ?? 0 }
        func nearest(_ list: [KeptReview]) -> KeptReview? { list.min { distance($0) < distance($1) } }
        let said = reviews.filter { !$0.summary.isEmpty && text.contains(squashed($0.summary)) }
        // "Memory updated" repeats: a card whose own review is gone takes no other one ten minutes away.
        if date == nil, let newest = said.max(by: { $0.at < $1.at }) { return newest }
        if let near = nearest(said), distance(near) <= 600 { return near }
        guard date != nil, let near = nearest(reviews), distance(near) <= 120 else { return nil }
        return near
    }

    /// Where a change landed, as the card names it.
    static func place(_ change: ReviewChange) -> String {
        switch change.area {
        case .memory: return AppLocalization.string("Memory")
        case .user: return AppLocalization.string("User profile", table: .connection)
        case .skill:
            let skill = AppLocalization.string("Skill", table: .connection) + " " + (change.name ?? "")
            return change.file.map { "\(skill) · \($0)" } ?? skill
        }
    }
}

extension AppState {
    /// Whether the open chat's host keeps what its reviews changed.
    var listsReviewChanges: Bool {
        workspacePlugin(farChat).reports(ReviewChanges.capability)
    }

    /// The profile and folder client a review's file opens with.
    var reviewChangesProfile: String { workspaceProfile(far: farChat) }

    /// What the open chat's review with `summary`, shown at `date`, changed;
    /// nil when the host keeps nothing for it.
    func loadReviewChanges(summary: String, at date: Date?) async -> [ReviewChange]? {
        let far = farChat
        let ids = activeChatArtifactSessionIDs
        guard listsReviewChanges, !ids.isEmpty,
              let bridge = workspaceBridge(farDashboard: workspaceFarDashboardID(far)) else { return nil }
        let route = ReviewChanges.route(sessionIDs: ids, profile: workspaceProfile(far: far))
        guard let response = try? await bridge.requestJSON(path: route, method: "GET", body: nil, timeoutMilliseconds: 15_000) else {
            return nil
        }
        return ReviewChanges.match(ReviewChanges.parse(response), summary: summary, at: date)?.changes
    }
}
