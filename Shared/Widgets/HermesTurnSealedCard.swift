import Foundation

/// The details the Conduit plugin sealed for a card the relay started, for
/// a turn sent from the user's computer (#3605): the chat's title, the bot's
/// name and profile, and the session they belong to. iOS draws that card
/// from what the relay sent, so they ride in its attributes sealed with the
/// pairing's push key (hermes-conduit-notifier `e2e.seal_live_activity`),
/// and the widget extension and Conduit open them here. The key's record
/// says which dashboard the card belongs to.
struct HermesTurnSealedCard: Equatable {
    let title: String
    let profile: String?
    let profileName: String?
    let sessionID: String
    let dashboardID: String?

    /// The type the plugin binds the envelope to (e2e.LIVE_ACTIVITY_KIND).
    static let type = "live_activity.start"

    /// Opens `sealed` with one of this iPhone's pairing keys. Nil when none
    /// opens it, it's stale, or it names a session the card isn't for (a
    /// relay can't move one card's details to another).
    static func open(_ sealed: HermesTurnSealed, sessionIDs: [String], records: [E2EKeyRecord], now: Date = Date()) -> HermesTurnSealedCard? {
        guard let opened = NotificationE2E.openSealed(sealed.object, type: type, records: records, now: now),
              let session = opened.content["session_id"] as? String, sessionIDs.contains(session) else { return nil }
        func text(_ key: String) -> String? {
            let value = (opened.content[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        return HermesTurnSealedCard(
            title: text("title") ?? "",
            profile: text("profile") ?? opened.record.profile,
            profileName: text("profile_name"),
            sessionID: session,
            dashboardID: opened.record.dashboardID
        )
    }

    /// `open` once per envelope in this process: the widget extension draws
    /// a card many times. Only an opened one is kept, so details the
    /// Keychain couldn't read yet (before first unlock) are tried again.
    static func cached(
        _ sealed: HermesTurnSealed, sessionIDs: [String],
        records: () -> [E2EKeyRecord] = { KeychainE2EKeyStore().records() }, now: Date = Date()
    ) -> HermesTurnSealedCard? {
        // The whole envelope, and the card's own chats on every hit: a relay
        // can't reuse one card's opened details for another.
        if let found = cache.value(for: sealed) { return sessionIDs.contains(found.sessionID) ? found : nil }
        guard let opened = open(sealed, sessionIDs: sessionIDs, records: records(), now: now) else { return nil }
        cache.store(opened, for: sealed)
        return opened
    }

    private static let cache = Cache()

    private final class Cache {
        private let lock = NSLock()
        private var entries: [HermesTurnSealed: HermesTurnSealedCard] = [:]

        func value(for key: HermesTurnSealed) -> HermesTurnSealedCard? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func store(_ card: HermesTurnSealedCard, for key: HermesTurnSealed) {
            lock.lock()
            defer { lock.unlock() }
            // A handful of cards live at once; a long run never grows it past this.
            if entries.count >= 32 { entries.removeAll() }
            entries[key] = card
        }
    }
}

/// Each profile's backdrop glow, by dashboard, kept in the App Group so a
/// card the relay started wears its bot's color as Conduit's own cards do
/// (#3605). Conduit writes it as it works the colors out
/// (`AppState.profileGlowColors`); the widget extension reads it. A file,
/// not defaults: the widget extension declares no defaults use.
enum HermesTurnGlows {
    static let fileName = "live-activity-glows.json"
    /// Past this many entries the oldest entries are trimmed.
    static let limit = 256

    private struct Entry: Codable, Equatable {
        let key: String
        let hex: String
    }

    private struct Store: Codable, Equatable {
        var entries: [Entry]

        var dictionary: [String: String] {
            var map: [String: String] = [:]
            for entry in entries { map[entry.key] = entry.hex }
            return map
        }

        static func decode(from data: Data) -> Store? {
            if let store = try? JSONDecoder().decode(Store.self, from: data) {
                return store
            }
            if let legacy = try? JSONDecoder().decode([String: String].self, from: data) {
                return Store(entries: legacy.keys.sorted().map { Entry(key: $0, hex: legacy[$0]!) })
            }
            return nil
        }
    }

    static func key(dashboardID: String?, profile: String) -> String {
        "\(dashboardID ?? "")|\(profile)"
    }

    static func hex(dashboardID: String?, profile: String?, url: URL? = HermesTurnGlows.url) -> String? {
        guard let profile, let url, let glows = read(url) else { return nil }
        return glows[key(dashboardID: dashboardID, profile: profile)]
    }

    /// The file's colors, read again only when it changed: a card asks on
    /// every draw.
    private static func read(_ url: URL) -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        // Looked at under the lock, so the date kept is the read bytes' own.
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let last, last.url == url, last.modified == modified { return last.glows }
        guard modified != nil else { return nil }
        var loaded: (modified: Date?, glows: [String: String])?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url, options: [], error: &coordinationError
        ) { coordinatedURL in
            let currentModified = (try? FileManager.default.attributesOfItem(atPath: coordinatedURL.path))?[.modificationDate] as? Date
            guard let data = try? Data(contentsOf: coordinatedURL),
                  let store = Store.decode(from: data) else { return }
            loaded = (currentModified, store.dictionary)
        }
        guard let loaded else { return nil }
        last = (url, loaded.modified, loaded.glows)
        return loaded.glows
    }

    private static let lock = NSLock()
    private static var last: (url: URL, modified: Date?, glows: [String: String])?

    /// Keeps `colors` (profile to `#rrggbb`) for `dashboardID`, beside the
    /// other dashboards' entries; writes nothing when they're already there.
    static func save(_ colors: [String: String], dashboardID: String?, url: URL? = HermesTurnGlows.url) {
        guard let url, !colors.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forMerging, error: &coordinationError
        ) { coordinatedURL in
            var store = (try? Data(contentsOf: coordinatedURL)).flatMap(Store.decode(from:)) ?? Store(entries: [])
            let existing = store.dictionary
            let changed = colors.contains { profile, hex in
                existing[key(dashboardID: dashboardID, profile: profile)] != hex
            }
            guard changed else { return }
            for (profile, hex) in colors.sorted(by: { $0.key < $1.key }) {
                let entryKey = key(dashboardID: dashboardID, profile: profile)
                store.entries.removeAll { $0.key == entryKey }
                store.entries.append(Entry(key: entryKey, hex: hex))
            }
            if store.entries.count > limit {
                store.entries.removeFirst(store.entries.count - limit)
            }
            guard let data = try? JSONEncoder().encode(store) else { return }
            do {
                try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                let modified = (try? FileManager.default.attributesOfItem(atPath: coordinatedURL.path))?[.modificationDate] as? Date
                last = (url, modified, store.dictionary)
            } catch {
                last = nil
            }
        }
    }

    /// Removes every glow color kept for `dashboardID` (Sign Out, Remove
    /// Dashboard). Other dashboards' entries stay intact.
    static func remove(dashboardID: String?, url: URL? = HermesTurnGlows.url) {
        guard let url else { return }
        let prefix = "\(dashboardID ?? "")|"
        lock.lock()
        defer { lock.unlock() }
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forMerging, error: &coordinationError
        ) { coordinatedURL in
            guard var store = (try? Data(contentsOf: coordinatedURL)).flatMap(Store.decode(from:)) else {
                return
            }
            let before = store.entries.count
            store.entries.removeAll { $0.key.hasPrefix(prefix) }
            guard store.entries.count != before else { return }
            if store.entries.isEmpty {
                try? FileManager.default.removeItem(at: coordinatedURL)
                if last?.url == url { last = nil }
            } else if let data = try? JSONEncoder().encode(store) {
                do {
                    try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    let modified = (try? FileManager.default.attributesOfItem(atPath: coordinatedURL.path))?[.modificationDate] as? Date
                    last = (url, modified, store.dictionary)
                } catch {
                    if last?.url == url { last = nil }
                }
            }
        }
    }

    static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NotificationE2E.appGroup)?
            .appendingPathComponent(fileName)
    }
}
