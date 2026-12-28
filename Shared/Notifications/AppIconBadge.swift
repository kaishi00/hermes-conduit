import Foundation

/// The number on Conduit's app icon (issue 3458): how many chats wait on the
/// user, each counted once. Shared with the Notification Service Extension,
/// which counts a push in as it arrives so the number moves while Conduit
/// isn't running; Conduit counts again whenever what it knows changes.
///
/// A chat counts when it has a reply the user hasn't seen or an approval or
/// question waiting (Needs you). What Conduit knows (what its Chats list's
/// Unread and Needs you list, nothing else, issue 4295) and the
/// notifications still in Notification Center are both counted, a chat
/// named by both once. A notification for a chat Conduit knows is read, or
/// a wait it knows was answered, is left out (`cleared`), since a chat read
/// on another device keeps its notification here.
enum AppIconBadge {
    enum Mode: String, CaseIterable, Identifiable {
        /// Every chat with an unseen reply or a wait.
        case chats
        /// Chats with an approval or question waiting, and Pulse's cards
        /// that are urgent, due today or overdue (notifier issue 2086).
        case urgent
        /// Only chats with an approval or question waiting.
        case needsYou
        case off

        var id: String { rawValue }
    }

    /// One chat the number counts: the ids it goes by (its runtime and
    /// stored ids, `room:<id>` for a group room) and whether it waits on the
    /// user.
    struct Chat: Codable, Hashable {
        var ids: [String]
        var waits: Bool

        init(ids: [String], waits: Bool) {
            var seen = Set<String>()
            self.ids = ids
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            self.waits = waits
        }

        func shares(_ other: Chat) -> Bool { !Set(ids).isDisjoint(with: other.ids) }
        func shares(_ ids: [String]) -> Bool { !Set(self.ids).isDisjoint(with: ids) }
    }

    /// Whether a listed chat is read: some row this device lists shares its
    /// ids, and none of those rows is unread. `rows` are a list's rows' ids
    /// and their read flag: the list on screen's, or another combined
    /// dashboard's whose chats this phone reads in place (issue 3480).
    static func isRead(_ chat: Chat, rows: [(ids: [String], unread: Bool)]) -> Bool {
        let its = rows.filter { chat.shares($0.ids) }
        return !its.isEmpty && !its.contains { $0.unread }
    }

    /// What Conduit last counted, for the extension to count a push in.
    struct Ledger: Codable, Equatable {
        /// The chats Conduit knows wait on the user.
        var known: [Chat] = []
        /// Notifications' chats Conduit knows are read or answered.
        var cleared: [[String]] = []
    }

    /// A finished reply, failure or task: unread until the chat is opened.
    static let replyTypes: Set<String> = ["response.ready", "turn.failed", "background_task.finished"]
    /// An approval or question (NeedsYouStore.notificationTypes).
    static let waitTypes: Set<String> = ["approval.needed", "input.needed"]

    /// Whether a push of `type` counts under `mode`.
    static func counts(type: String?, mode: Mode) -> Bool {
        guard let type else { return false }
        switch mode {
        case .chats: return replyTypes.contains(type) || waitTypes.contains(type)
        case .urgent, .needsYou: return waitTypes.contains(type)
        case .off: return false
        }
    }

    /// The chat a notification is for, from the extension's chat note
    /// (ReadChatHint) or a push's routing; nil for one that names no chat
    /// or doesn't count under `mode`. A Pulse push is typed as a reply but is
    /// a card on the Pulse screen, not a chat waiting: `pulseDue` counts it.
    static func chat(note: [String: String], mode: Mode) -> Chat? {
        let type = note["type"]
        guard note[ReadChatHint.pulseField] == nil, counts(type: type, mode: mode) else { return nil }
        let room = note["room_id"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "room:\($0)" }
        let chat = Chat(
            ids: [note["session_id"], note["stored_session_id"], room].compactMap { $0 },
            waits: waitTypes.contains(type ?? "")
        )
        return chat.ids.isEmpty ? nil : chat
    }

    /// How many chats: `known` and `delivered` (less the `cleared` ones)
    /// and `arriving` (a push being shown, never cleared), each chat once.
    /// Delivered notifications that share an id are one chat before
    /// `cleared` applies, so a chat read elsewhere is left out whole.
    /// `pulseDue`: how many of Pulse's cards are urgent or due, which only
    /// `.urgent` adds.
    static func count(
        known: [Chat], delivered: [Chat], cleared: [[String]] = [], arriving: Chat? = nil, pulseDue: Int = 0, mode: Mode
    ) -> Int {
        guard mode != .off else { return 0 }
        let wanted = { (chat: Chat) in mode == .chats || chat.waits }
        let kept = merged(delivered.filter(wanted)).filter { group in !cleared.contains { !group.isDisjoint(with: $0) } }
        let others = (known + (arriving.map { [$0] } ?? [])).filter(wanted).map { Set($0.ids) }
        return merged(kept + others).count + (mode == .urgent ? max(0, pulseDue) : 0)
    }

    /// When the newest notification of `chat`'s chat came, joined as `count`
    /// joins them: two that share no id are one chat through a third.
    static func newestDelivery(of chat: Chat, in delivered: [(chat: Chat, at: Date)]) -> Date? {
        guard let group = merged(delivered.map(\.chat)).first(where: { !$0.isDisjoint(with: chat.ids) }) else { return nil }
        return delivered.filter { !group.isDisjoint(with: $0.chat.ids) }.map(\.at).max()
    }

    /// Id sets that share an id, joined (a join can join groups).
    private static func merged(_ chats: [Chat]) -> [Set<String>] { merged(chats.map { Set($0.ids) }) }

    private static func merged(_ sets: [Set<String>]) -> [Set<String>] {
        var groups: [Set<String>] = []
        for ids in sets where !ids.isEmpty {
            var joined = ids
            groups.removeAll { group in
                guard !group.isDisjoint(with: joined) else { return false }
                joined.formUnion(group)
                return true
            }
            groups.append(joined)
        }
        return groups
    }

    /// The ledger once a push for `chat` has shown: a new reply in a chat
    /// read before is unread again.
    static func arrived(_ chat: Chat, in ledger: Ledger) -> Ledger {
        var ledger = ledger
        ledger.cleared.removeAll { chat.shares($0) }
        return ledger
    }

    // MARK: Stored in the App Group

    private static let modeKey = "conduit.notifications.badgeMode"
    private static let pulseDueKeyPrefix = "conduit.notifications.pulseDue."
    private static let ledgerKey = "conduit.notifications.badgeLedger"
    private static let ledgerLock = NSLock()
    private static let ledgerQueue = DispatchQueue(label: "com.milim.relay.badge-ledger", qos: .utility)

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    static var defaultLedgerLockURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: NotificationE2E.appGroup)?
            .appendingPathComponent("conduit-badge-ledger.lock")
    }

    static var mode: Mode {
        get { NotificationSharedSettings.defaults?.string(forKey: modeKey).flatMap(Mode.init(rawValue:)) ?? .chats }
        set { NotificationSharedSettings.defaults?.set(newValue.rawValue, forKey: modeKey) }
    }

    /// How many of each dashboard's Pulse cards are urgent or due, by its id,
    /// as its plugin last said: in Pulse's feed, or in a Pulse push the
    /// extension opened. Kept in every mode, so picking Urgent and due only
    /// has a number at once. A key for each dashboard, so the app and the
    /// extension never write over each other's.
    static func pulseDue(in defaults: UserDefaults? = NotificationSharedSettings.defaults) -> [String: Int] {
        var due: [String: Int] = [:]
        for (key, value) in defaults?.dictionaryRepresentation() ?? [:] where key.hasPrefix(pulseDueKeyPrefix) {
            due[String(key.dropFirst(pulseDueKeyPrefix.count))] = value as? Int
        }
        return due
    }

    /// Notes what `dashboardID`'s plugin said; nil for one that says
    /// nothing (an older plugin, no Pulse, or a dashboard removed). Whether
    /// that changed anything.
    @discardableResult
    static func notePulseDue(
        _ count: Int?, dashboardID: String?, in defaults: UserDefaults? = NotificationSharedSettings.defaults
    ) -> Bool {
        guard let defaults, let id = dashboardID.flatMap(UUID.init(uuidString:))?.uuidString else { return false }
        let key = pulseDueKeyPrefix + id
        // Pulse lists a hundred cards: a number past that is a mistake.
        let count = count.map { min(max($0, 0), 100) }
        guard defaults.object(forKey: key) as? Int != count else { return false }
        if let count { defaults.set(count, forKey: key) } else { defaults.removeObject(forKey: key) }
        return true
    }

    static var ledger: Ledger {
        get {
            withLedgerLock(lockURL: defaultLedgerLockURL) {
                readLedgerUnlocked(from: NotificationSharedSettings.defaults)
            }
        }
        set {
            withLedgerLock(lockURL: defaultLedgerLockURL) {
                writeLedgerUnlocked(newValue, to: NotificationSharedSettings.defaults)
            }
        }
    }

    /// Writes `ledger` on a dedicated serial background queue so `@MainActor`
    /// callers (`AppState.refreshAppIconBadge`) never perform `open`/`flock`
    /// I/O on the main thread while preserving strict write order.
    static func persistLedger(
        _ ledger: Ledger,
        defaults: UserDefaults? = NotificationSharedSettings.defaults,
        lockURL: URL? = defaultLedgerLockURL,
        onQueue: (@Sendable () -> Void)? = nil
    ) async {
        let box = UncheckedBox(value: defaults)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ledgerQueue.async {
                onQueue?()
                withLedgerLock(lockURL: lockURL) {
                    writeLedgerUnlocked(ledger, to: box.value)
                }
                continuation.resume()
            }
        }
    }

    /// Reads, transforms, and writes `ledger` atomically across threads and
    /// processes (app and Notification Service Extension). Only writes when
    /// `transform` produces a changed value, so an unreadable/empty group
    /// read never overwrites a real ledger.
    @discardableResult
    static func updateLedger(
        defaults: UserDefaults? = NotificationSharedSettings.defaults,
        lockURL: URL? = defaultLedgerLockURL,
        _ transform: (Ledger) -> Ledger
    ) -> Ledger {
        withLedgerLock(lockURL: lockURL) {
            let stored = readLedgerUnlocked(from: defaults)
            let updated = transform(stored)
            if updated != stored {
                writeLedgerUnlocked(updated, to: defaults)
            }
            return updated
        }
    }

    private static func readLedgerUnlocked(from defaults: UserDefaults?) -> Ledger {
        guard let data = defaults?.data(forKey: ledgerKey) else { return Ledger() }
        return (try? JSONDecoder().decode(Ledger.self, from: data)) ?? Ledger()
    }

    private static func writeLedgerUnlocked(_ ledger: Ledger, to defaults: UserDefaults?) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        defaults?.set(data, forKey: ledgerKey)
    }

    /// Coordinates both in-process threads (via `NSLock`) and cross-process
    /// writers (via bounded `flock`, retried every 10 ms until a 100 ms
    /// deadline and breaking immediately on non-contention errors so a
    /// suspended process never stalls the extension). The deadline, not an
    /// attempt count, bounds the wait: on a loaded device each sleep can run
    /// long, and ten of them added up to most of a second.
    private static func withLedgerLock<T>(lockURL: URL?, _ body: () -> T) -> T {
        ledgerLock.withLock {
            guard let lockURL else { return body() }
            let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
            guard descriptor >= 0 else { return body() }
            defer { close(descriptor) }
            var locked = false
            let deadline = DispatchTime.now() + .milliseconds(100)
            while true {
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
                let err = errno
                guard err == EWOULDBLOCK || err == EAGAIN, DispatchTime.now() < deadline else { break }
                usleep(10_000)
            }
            defer { if locked { flock(descriptor, LOCK_UN) } }
            return body()
        }
    }
}

extension AppIconBadge {
    /// Whether a notification is a Pulse push the extension opened.
    static func isPulse(userInfo: [AnyHashable: Any]) -> Bool {
        ReadChatHint.read(userInfo)?[ReadChatHint.pulseField] != nil
    }

    /// The chat a delivered (or arriving) notification is for: the
    /// extension's chat note, else a plaintext push's own routing.
    static func chat(userInfo: [AnyHashable: Any], mode: Mode) -> Chat? {
        guard mode != .off else { return nil }
        if let note = ReadChatHint.read(userInfo) {
            return chat(note: note.compactMapValues { $0 as? String }, mode: mode)
        }
        guard userInfo[NotificationE2E.userInfoKey] == nil, NotificationE2E.routingStub(userInfo) != nil else { return nil }
        return chat(note: ReadChatHint.note(NotificationE2E.plaintextRouting(userInfo)), mode: mode)
    }
}
