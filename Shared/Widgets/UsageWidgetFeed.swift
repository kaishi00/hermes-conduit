import Foundation

/// What the Plan limits widget reads with (issue 2796): the dashboard and
/// profile in use and a host pass for the dashboard, made as the Pulse
/// widget's. Conduit keeps it in the notifications App Group's Keychain
/// while a Plan limits widget is on the Home Screen, and removes it
/// otherwise, so the widget reads Hermes' numbers itself without Conduit
/// running.
struct UsageWidgetAccess: Codable, Equatable {
    let dashboardID: UUID
    /// The profile in use: each profile signs in to its own providers.
    let profile: String
    let pass: LocationHostPass
}

enum UsageWidgetKeychain {
    static let account = "usage-access.v1"

    static func load() -> UsageWidgetAccess? { WidgetAccessKeychain.load(account: account) }

    @discardableResult
    static func save(_ access: UsageWidgetAccess) -> Bool { WidgetAccessKeychain.save(access, account: account) }

    static func clear() { WidgetAccessKeychain.clear(account: account) }
}

/// One window of a plan's limit as the widget shows it: a 5-hour session,
/// a weekly cap.
struct UsageWidgetWindow: Codable, Equatable, Identifiable {
    let label: String
    /// 0 through 100.
    let usedPercent: Double
    let resetsAt: Date?
    var id: String { label }

    var fraction: Double { min(max(usedPercent / 100, 0), 1) }
}

/// One provider that reports a plan limit, as the widget shows it.
struct UsageWidgetProvider: Codable, Equatable, Identifiable {
    let slug: String
    let title: String
    /// A pool's account the windows are of, when it has a name.
    let account: String?
    let windows: [UsageWidgetWindow]
    /// The whole sign-in is rate limited (or every account of a pool is).
    let isLimited: Bool
    /// The soonest reset still ahead when this was read. A pool's real
    /// expiry is `poolResets`: the first account freeing does not free the rest.
    let limitedUntil: Date?
    /// Every still-limited account's reset. Empty for a single sign-in and
    /// for a read saved before the pool kept them. An account with no reset
    /// is `poolHasUntimedLimit`, not an entry here.
    let poolResets: [Date]
    /// A limited account Hermes gave no reset for. The pool stays limited.
    let poolHasUntimedLimit: Bool
    /// These windows were copied from a limited pool account, to show why
    /// the pool is limited. They leave when that account's reset passes,
    /// not when some other account's does.
    let borrowedWhileLimited: Bool
    /// That account's reset, when the windows were borrowed from one.
    let borrowedUntil: Date?
    /// False when a saved read predates `borrowedWhileLimited`, so a missing
    /// field is not proof the windows belong to the provider.
    let borrowingKnown: Bool
    var id: String { slug }

    init(slug: String, title: String, account: String?, windows: [UsageWidgetWindow],
         isLimited: Bool, limitedUntil: Date?, borrowedWhileLimited: Bool = false,
         borrowedUntil: Date? = nil, poolResets: [Date] = [], poolHasUntimedLimit: Bool = false) {
        self.slug = slug
        self.title = title
        self.account = account
        self.windows = windows
        self.isLimited = isLimited
        self.limitedUntil = limitedUntil
        self.poolResets = poolResets
        self.poolHasUntimedLimit = poolHasUntimedLimit
        self.borrowedWhileLimited = borrowedWhileLimited
        self.borrowedUntil = borrowedUntil
        self.borrowingKnown = true
    }

    /// Resets the timeline and the next read both have to know about.
    var resetInstants: [Date] {
        windows.compactMap(\.resetsAt) + poolResets + [limitedUntil, borrowedUntil].compactMap { $0 }
    }

    /// What's still in force at `now`, or nil when the reset has passed and
    /// nothing else is left. A read the widget kept from before the reset
    /// clears itself the same way the sheet does, without waiting for Hermes.
    /// A borrowed window leaves with its own account. The pool stays limited
    /// while any stored account reset is still ahead, and does not fill the
    /// gap with another account's last reading.
    func current(at now: Date) -> UsageWidgetProvider? {
        let futurePool = poolResets.filter { $0 > now }
        let poolApplies = !poolResets.isEmpty || poolHasUntimedLimit
        let stillLimited = isLimited && (poolApplies
            ? (poolHasUntimedLimit || !futurePool.isEmpty)
            : (limitedUntil.map { $0 > now } ?? true))
        let shownUntil = poolApplies ? futurePool.min() : (stillLimited ? limitedUntil : nil)
        var liveWindows = windows.filter { $0.resetsAt.map { $0 > now } ?? true }
        let borrowedOver = borrowedWhileLimited && (borrowedUntil.map { $0 <= now } ?? !stillLimited)
        if borrowedOver {
            liveWindows = []
        } else if isLimited, !stillLimited, !borrowingKnown {
            liveWindows = liveWindows.filter { $0.resetsAt != nil }
        }
        guard !liveWindows.isEmpty || stillLimited else { return nil }
        return UsageWidgetProvider(
            slug: slug,
            title: title,
            account: account,
            windows: liveWindows,
            isLimited: stillLimited,
            limitedUntil: shownUntil,
            borrowedWhileLimited: borrowedWhileLimited && !borrowedOver && stillLimited,
            borrowedUntil: borrowedOver ? nil : borrowedUntil,
            poolResets: futurePool,
            poolHasUntimedLimit: poolHasUntimedLimit
        )
    }
}

extension UsageWidgetProvider {
    /// How the Limited line names its reset: the time alone when it's later
    /// the same day, otherwise the weekday and time, as Plan limits beside
    /// the chat writes it. A weekly cap's reset days ahead never reads as a
    /// time later today (issue 4465).
    static func limitedResetText(_ until: Date, at now: Date, locale: Locale,
                                 calendar: Calendar = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return calendar.isDate(until, inSameDayAs: now)
            ? until.formatted(style.hour().minute())
            : until.formatted(style.weekday(.abbreviated).hour().minute())
    }
}

extension UsageWidgetProvider {
    private enum CodingKeys: String, CodingKey {
        case slug, title, account, windows, isLimited, limitedUntil, borrowedWhileLimited, borrowedUntil, poolResets, poolHasUntimedLimit
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slug = try container.decode(String.self, forKey: .slug)
        title = try container.decode(String.self, forKey: .title)
        account = try container.decodeIfPresent(String.self, forKey: .account)
        windows = try container.decode([UsageWidgetWindow].self, forKey: .windows)
        isLimited = try container.decode(Bool.self, forKey: .isLimited)
        limitedUntil = try container.decodeIfPresent(Date.self, forKey: .limitedUntil)
        poolResets = try container.decodeIfPresent([Date].self, forKey: .poolResets) ?? []
        poolHasUntimedLimit = try container.decodeIfPresent(Bool.self, forKey: .poolHasUntimedLimit) ?? false
        borrowedUntil = try container.decodeIfPresent(Date.self, forKey: .borrowedUntil)
        if container.contains(.borrowedWhileLimited) {
            borrowedWhileLimited = try container.decode(Bool.self, forKey: .borrowedWhileLimited)
            borrowingKnown = true
        } else {
            // An older read has no provenance. A missing field is not proof
            // the windows are the provider's own.
            borrowedWhileLimited = false
            borrowingKnown = false
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(slug, forKey: .slug)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(account, forKey: .account)
        try container.encode(windows, forKey: .windows)
        try container.encode(isLimited, forKey: .isLimited)
        try container.encodeIfPresent(limitedUntil, forKey: .limitedUntil)
        try container.encode(poolResets, forKey: .poolResets)
        try container.encode(poolHasUntimedLimit, forKey: .poolHasUntimedLimit)
        try container.encodeIfPresent(borrowedUntil, forKey: .borrowedUntil)
        try container.encode(borrowedWhileLimited, forKey: .borrowedWhileLimited)
    }
}

/// What the Plan limits widget shows: the plan limits Hermes reports for
/// the profile in use, as the widget last read them. Kept as its last good
/// read, for when the host can't be reached.
struct UsageWidgetSnapshot: Codable, Equatable {
    static let currentSchemaVersion = 1
    /// The most a medium widget shows.
    static let maximumProviders = 2

    let schemaVersion: Int
    let dashboardID: UUID
    let profile: String
    let appLanguage: String
    let providers: [UsageWidgetProvider]
    /// When the widget read them from Hermes.
    let readAt: Date
    /// The pass stopped working: Conduit must be opened to sign in again.
    let needsConduit: Bool

    init(dashboardID: UUID, profile: String, appLanguage: String, providers: [UsageWidgetProvider],
         readAt: Date, needsConduit: Bool = false) {
        schemaVersion = Self.currentSchemaVersion
        self.dashboardID = dashboardID
        self.profile = profile
        self.appLanguage = appLanguage
        self.providers = Array(providers.prefix(Self.maximumProviders))
        self.readAt = readAt
        self.needsConduit = needsConduit
    }

    func showing(_ access: UsageWidgetAccess) -> Bool {
        dashboardID == access.dashboardID && profile == access.profile
    }

    func with(needsConduit: Bool) -> UsageWidgetSnapshot {
        UsageWidgetSnapshot(dashboardID: dashboardID, profile: profile, appLanguage: appLanguage,
                            providers: providers, readAt: readAt, needsConduit: needsConduit)
    }
}

/// The widget's rows from Hermes' `/api/model/options`, the REST twin of
/// the `model.options` call Settings > Usage reads: the same quota, so the
/// widget and the page never disagree.
enum UsageWidgetFeed {
    /// Only the providers the profile set up, as Settings > Usage asks.
    static let path = "/api/model/options?explicit_only=true"

    static func path(profile: String) -> String {
        LocationHostClient.withProfile(path, profile: profile)
    }

    /// The providers worth a row: each one's own windows, or for a pool the
    /// account Hermes would use (the usable one with the most left), and
    /// whether the sign-in is limited outright. A provider reporting none
    /// of these is left out.
    static func providers(from quotas: [ProviderQuota], now: Date = Date()) -> [UsageWidgetProvider] {
        quotas.compactMap { raw -> UsageWidgetProvider? in
            let quota = raw.current(at: now)
            var limitedUntil: Date?
            var isLimited = false
            if case .account(let resetsAt) = quota.limit {
                isLimited = true
                limitedUntil = resetsAt
            }
            var windows = quota.windows
            var account: String?
            var borrowedWhileLimited = false
            var borrowedUntil: Date?
            var poolResets: [Date] = []
            var poolHasUntimedLimit = false
            if windows.isEmpty, !quota.accounts.isEmpty {
                let signedIn = quota.accounts.filter { $0.state != .unavailable }
                let stillLimited = signedIn.filter { $0.state == .limited }
                // An account whose limit has passed is unknown and windowless.
                // It doesn't free a sibling that is still limited. A ready
                // account with no windows isn't a block.
                let blocked = !stillLimited.isEmpty && signedIn.allSatisfy { account in
                    account.state == .limited || (account.state == .unknown && account.windows.isEmpty)
                }
                let usable = quota.accounts.filter { ($0.state == .ready || $0.state == .unknown) && !$0.windows.isEmpty }
                // A limited account's windows only when the pool is still
                // blocked (its full window is why); never a signed-out
                // account's last numbers, which Settings > Usage doesn't
                // count either.
                if let best = usable.max(by: { mostLeft($0.windows) < mostLeft($1.windows) }) {
                    windows = best.windows
                    account = best.label.isEmpty ? nil : best.label
                } else if blocked, let best = stillLimited.first(where: { !$0.windows.isEmpty }) {
                    // This account's windows only. When they reset, the row
                    // does not switch to another account's last reading.
                    windows = best.windows
                    account = best.label.isEmpty ? nil : best.label
                    borrowedWhileLimited = true
                    borrowedUntil = best.resetsAt
                }
                if !isLimited, blocked {
                    isLimited = true
                    poolResets = stillLimited.compactMap(\.resetsAt).sorted()
                    poolHasUntimedLimit = stillLimited.contains { $0.resetsAt == nil }
                    limitedUntil = poolResets.first
                }
            }
            guard !windows.isEmpty || isLimited else { return nil }
            return UsageWidgetProvider(
                slug: quota.slug,
                title: quota.title,
                account: account,
                windows: windows.map { UsageWidgetWindow(label: $0.label, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt) },
                isLimited: isLimited,
                limitedUntil: limitedUntil,
                borrowedWhileLimited: borrowedWhileLimited,
                borrowedUntil: borrowedUntil,
                poolResets: poolResets,
                poolHasUntimedLimit: poolHasUntimedLimit
            )
        }
    }

    /// When the widget reads again: in `refresh`, or a minute after a
    /// window resets or a limit lifts if one does sooner, so a reset window
    /// doesn't stay up as full.
    static func nextRead(after now: Date, snapshot: UsageWidgetSnapshot?, refresh: TimeInterval) -> Date {
        let regular = now.addingTimeInterval(refresh)
        let resets = (snapshot?.providers ?? []).flatMap(\.resetInstants)
        guard let soonest = resets.filter({ $0 > now }).min() else { return regular }
        return min(regular, soonest.addingTimeInterval(60))
    }

    /// One timeline: the entry dates, and when to read again. Computed once
    /// so the entries and the reload policy share the same next read.
    struct Timeline {
        let dates: [Date]
        let nextRead: Date
    }

    static func timeline(at now: Date, snapshot: UsageWidgetSnapshot?, refresh: TimeInterval,
                         calendar: Calendar = .current) -> Timeline {
        let next = nextRead(after: now, snapshot: snapshot, refresh: refresh)
        let providers = snapshot?.providers ?? []
        let resets = providers.flatMap(\.resetInstants)
        var seen = Set<Date>([now])
        var upcoming = resets.filter { $0 > now && $0 < next && seen.insert($0).inserted }
        // A Limited line naming a reset on another day by its weekday drops
        // the weekday at midnight, when that reset may be today. The line
        // shows what's in force at each entry (a pool's next reset once one
        // passes), so any entry before midnight showing another day counts.
        if let midnight = calendar.dateInterval(of: .day, for: now)?.end, midnight < next {
            let namesAnotherDay = ([now] + upcoming).filter { $0 < midnight }.contains { at in
                providers.contains { provider in
                    guard let shown = provider.current(at: at), shown.isLimited,
                          let until = shown.limitedUntil else { return false }
                    return !calendar.isDate(until, inSameDayAs: at)
                }
            }
            if namesAnotherDay, seen.insert(midnight).inserted {
                upcoming.append(midnight)
            }
        }
        return Timeline(dates: [now] + upcoming.sorted(), nextRead: next)
    }

    /// Hermes' plan limits for the profile in use, read with the pass
    /// Conduit keeps for the widget and kept as the last good read; that
    /// read when the host can't be reached, and nothing when Conduit hasn't
    /// given the widget a pass (not opened since the widget was added).
    /// A pass refused as signed out after Conduit saved a renewed one is
    /// read once more with the renewed pass (`retried`), so a token that
    /// rotated during the read doesn't ask for Conduit; renewed again during
    /// that retry, the last read stays (with nothing read yet, the widget
    /// says to open Conduit until its next read). `request` reads `path`
    /// with a pass.
    static func read(access: UsageWidgetAccess?, store: UsageWidgetStore?, language: String,
                     currentAccess: () -> UsageWidgetAccess?,
                     retried: Bool = false,
                     request: (LocationHostPass, String) async throws -> [String: Any]) async -> UsageWidgetSnapshot? {
        guard let access else {
            // Conduit took the pass away: nothing of it stays on disk.
            store?.remove()
            return nil
        }
        let previous = store?.read().flatMap { $0.showing(access) ? $0 : nil }
        let providers: [UsageWidgetProvider]
        do {
            let options = try await request(access.pass, path(profile: access.profile))
            providers = Self.providers(from: ProviderQuota.list(from: options))
        } catch LocationHostError.signInRequired {
            let current = currentAccess()
            guard stillShows(access, current) else { return nil }
            // Conduit gave the widget a new sign-in meanwhile (a native
            // token rotated): the old pass's refusal isn't a reason to ask
            // for Conduit, so it reads once more with the new one (once:
            // a pass renewed again meanwhile keeps the last read).
            if let current, current.pass.headers != access.pass.headers {
                guard !retried else { return previous }
                return await read(access: current, store: store, language: language,
                                  currentAccess: currentAccess, retried: true, request: request)
            }
            return previous?.with(needsConduit: true)
                ?? UsageWidgetSnapshot(dashboardID: access.dashboardID, profile: access.profile, appLanguage: language,
                                       providers: [], readAt: Date(), needsConduit: true)
        } catch LocationHostError.http(status: 404, detail: _) where previous == nil {
            // A Hermes without the route reports no plan limits to read. A
            // 404 after a good read (a proxy or a restart) keeps that read.
            providers = []
        } catch {
            guard stillShows(access, currentAccess()) else { return nil }
            return previous
        }
        // Conduit took the pass away or moved to another dashboard or
        // profile meanwhile: this answer is no longer the widget's to show.
        guard stillShows(access, currentAccess()) else { return nil }
        let snapshot = UsageWidgetSnapshot(dashboardID: access.dashboardID, profile: access.profile,
                                           appLanguage: language, providers: providers, readAt: Date())
        try? store?.write(snapshot)
        return snapshot
    }

    /// Conduit still keeps a pass for the dashboard and profile a read was
    /// made for: one saved again for them (each return to the screen stamps
    /// a new one) leaves the read the widget's; another dashboard, another
    /// profile or none doesn't.
    static func stillShows(_ access: UsageWidgetAccess, _ current: UsageWidgetAccess?) -> Bool {
        current?.dashboardID == access.dashboardID && current?.profile == access.profile
    }

    /// What's left of the fullest account-wide window (a model's when it has
    /// no other), as a provider row counts it.
    private static func mostLeft(_ windows: [QuotaWindow]) -> Double {
        let accountWide = windows.filter { !$0.modelScoped }
        let counted = accountWide.isEmpty ? windows : accountWide
        return 1 - (counted.map(\.fraction).max() ?? 1)
    }
}

/// The widget's last good read, in the launcher App Group. Only the widget
/// writes it; Conduit removes it with the access item.
struct UsageWidgetStore {
    static let filename = "usage-v1.json"
    private let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    static var production: UsageWidgetStore? {
        guard let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: WidgetSnapshotStore.appGroup) else { return nil }
        return UsageWidgetStore(directory: directory)
    }

    private var url: URL { directory.appendingPathComponent(Self.filename) }

    func read() -> UsageWidgetSnapshot? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        var loaded: UsageWidgetSnapshot?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url, options: [], error: &coordinationError
        ) { coordinatedURL in
            guard let data = try? Data(contentsOf: coordinatedURL),
                  let snapshot = try? JSONDecoder().decode(UsageWidgetSnapshot.self, from: data),
                  snapshot.schemaVersion == UsageWidgetSnapshot.currentSchemaVersion else { return }
            loaded = snapshot
        }
        return loaded
    }

    func write(_ snapshot: UsageWidgetSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            ])
        }
        var writeError: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            do {
                try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    /// Whether there was one to remove.
    @discardableResult
    func remove() -> Bool {
        var removed = false
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forDeleting, error: &coordinationError
        ) { coordinatedURL in
            guard fileManager.fileExists(atPath: coordinatedURL.path) else { return }
            removed = (try? fileManager.removeItem(at: coordinatedURL)) != nil
        }
        return removed
    }
}
