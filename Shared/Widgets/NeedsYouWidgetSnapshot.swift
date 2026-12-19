import Foundation

/// The widget never stores names, chat IDs, question text, or credentials.
/// These are counts from the last successful read of the workspace on screen.
struct NeedsYouWidgetSnapshot: Codable, Equatable {
    static let lifetime: TimeInterval = 15 * 60
    static let refreshThreshold: TimeInterval = 5 * 60
    static let limit = 99
    let approvals: Int
    let questions: Int
    let workstreams: Int
    let fetchedAt: Date

    init(approvals: Int, questions: Int, workstreams: Int, fetchedAt: Date) {
        self.approvals = min(max(approvals, 0), Self.limit)
        self.questions = min(max(questions, 0), Self.limit)
        self.workstreams = min(max(workstreams, 0), Self.limit)
        self.fetchedAt = fetchedAt
    }

    var total: Int { approvals + questions + workstreams }
    var expiresAt: Date { fetchedAt.addingTimeInterval(Self.lifetime) }

    /// Each category is capped independently. A total above 99 can still
    /// be exact when none of its component counts reached the cap.
    func isCapped(_ category: Int? = nil) -> Bool {
        category.map { $0 >= Self.limit }
            ?? (approvals >= Self.limit || questions >= Self.limit || workstreams >= Self.limit)
    }

    /// The number shown: "+" only where a count reached the cap, as
    /// VoiceOver says "At least" (issue 4976).
    func countText(_ category: Int? = nil, locale: Locale) -> String {
        let number = (category ?? total).formatted(.number.locale(locale))
        return isCapped(category) ? number + "+" : number
    }

    func accessibilityCount(_ category: Int? = nil, language: String, locale: Locale) -> String {
        let number = (category ?? total).formatted(.number.locale(locale))
        guard isCapped(category) else { return number }
        let format = WidgetLocalization.string("At least %@", language: language)
        return String(format: format, locale: locale, number)
    }

    func isFresh(at date: Date) -> Bool {
        (0...Self.limit).contains(approvals)
            && (0...Self.limit).contains(questions)
            && (0...Self.limit).contains(workstreams)
            && fetchedAt <= date && date < expiresAt
    }

    func shouldReplace(_ previous: Self?) -> Bool {
        guard let previous, previous.isFresh(at: fetchedAt) else { return true }
        return approvals != previous.approvals || questions != previous.questions
            || workstreams != previous.workstreams
            || fetchedAt.timeIntervalSince(previous.fetchedAt) >= Self.refreshThreshold
    }

    static let openURL = URL(string: "conduit://widget/needs-you")!

    static func isOpenURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme?.lowercased() == "conduit"
            && components.host?.lowercased() == "widget"
            && components.percentEncodedPath == "/needs-you"
            && components.user == nil && components.password == nil && components.port == nil
            && components.query == nil && components.fragment == nil
    }
}

/// The app is the only writer. Notifiers and widgets do not request or
/// receive a Hermes pass, and a scope change removes the single snapshot.
struct NeedsYouWidgetStore {
    private let file: URL
    private static let filename = "needs-you-v1.json"

    init(directory: URL) { file = directory.appendingPathComponent(Self.filename) }

    static var production: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetSnapshotStore.appGroup)
            .map(Self.init(directory:))
    }

    func read(at date: Date = Date()) -> NeedsYouWidgetSnapshot? {
        guard let data = try? Data(contentsOf: file), data.count <= 1_024,
              let snapshot = try? JSONDecoder().decode(NeedsYouWidgetSnapshot.self, from: data),
              snapshot.isFresh(at: date) else { return nil }
        return snapshot
    }

    @discardableResult
    func publish(_ snapshot: NeedsYouWidgetSnapshot) throws -> Bool {
        guard snapshot.shouldReplace(read(at: snapshot.fetchedAt)) else { return false }
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        return true
    }

    @discardableResult
    func clear() throws -> Bool {
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            return false
        }
    }
}
