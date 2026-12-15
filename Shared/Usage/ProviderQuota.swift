//
//  ProviderQuota.swift
//  Conduit
//
//  Each signed-in provider's subscription quota, as Hermes reports it on
//  `model.options` rows (and their REST twin, `/api/model/options`): its
//  windows (a 5-hour session, a weekly cap), a pool's accounts, and a rate
//  limit. Settings > Usage, every provider row and the Plan limits widget
//  (issue 2796) read it, so it's in Shared/ for the widget to compile.
//

import Foundation

/// One subscription window: e.g. a 5-hour session or a weekly cap.
struct QuotaWindow: Equatable, Identifiable {
    /// Hermes' own name for the window ("Session", "Weekly").
    let label: String
    /// 0 through 100.
    let usedPercent: Double
    let resetsAt: Date?
    /// The window caps one model family, not the whole account.
    let modelScoped: Bool
    var id: String { label }

    var fraction: Double { min(max(usedPercent / 100, 0), 1) }
}

struct QuotaAccount: Equatable, Identifiable {
    enum State: String {
        case ready, limited, unknown, unavailable
    }

    let id: String
    /// May be empty: the page then numbers the account.
    let label: String
    let windows: [QuotaWindow]
    let state: State
    let resetsAt: Date?
}

/// A provider's rate limit from its credential pool.
enum ProviderRateLimit: Equatable {
    /// The whole login is limited, until `resetsAt` when Hermes knows it.
    case account(resetsAt: Date?)
    /// Only these models are, each until its time.
    case models([LimitedModel])

    struct LimitedModel: Equatable, Identifiable {
        let model: String
        let resetsAt: Date?
        var id: String { model }
    }

    /// Still in force at `now`. A limit with no reset stays, on the account
    /// and on a model, because Hermes doesn't know when it lifts. One whose
    /// reset has passed is gone. Hermes Desktop drops an untimed model
    /// entry; this keeps it, so a limit with no time doesn't disappear.
    func live(at now: Date) -> ProviderRateLimit? {
        switch self {
        case .account(let resetsAt):
            if let resetsAt, resetsAt <= now { return nil }
            return self
        case .models(let models):
            let live = models.filter { model in
                guard let resetsAt = model.resetsAt else { return true }
                return resetsAt > now
            }
            return live.isEmpty ? nil : .models(live)
        }
    }
}

/// A provider's quota in one line, for its row in a Model list.
struct ProviderQuotaSummary: Equatable {
    /// 0 through 1 of the tightest window left; nil when limited outright.
    let left: Double?
    let resetsAt: Date?

    var isLimited: Bool { left == nil || left == 0 }

    /// The context ring's dot for the chat's provider (issue 3847): under a
    /// fifth left, or limited, as its row's quota line colours it.
    enum Alert: Equatable {
        case low, out
    }

    var alert: Alert? {
        guard !isLimited, let left else { return .out }
        return left < 0.2 ? .low : nil
    }
}

struct ProviderQuota: Equatable, Identifiable {
    let slug: String
    let title: String
    /// A single-account provider's windows.
    let windows: [QuotaWindow]
    /// A multi-account pool's accounts, each with its own windows.
    let accounts: [QuotaAccount]
    let limit: ProviderRateLimit?
    var id: String { slug }

    /// `model.options`' providers that report a quota or a limit, in the
    /// catalog's order. Hermes answers from its cache (stale snapshots are
    /// left out there) and refreshes it in the background.
    static func list(from options: [String: Any]) -> [ProviderQuota] {
        let rows = options["providers"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return rows.compactMap { row -> ProviderQuota? in
            guard let quota = ProviderQuota(row: row), seen.insert(quota.slug).inserted else { return nil }
            return quota
        }
    }

    /// The chat's provider's quota first (nil when it reports none), then
    /// every other provider's in the catalog's order: the Context sheet's
    /// Plan limits (issue 3847). Matched by slug, as the chat names it.
    static func planLimits(_ quotas: [ProviderQuota], provider: String) -> (inUse: ProviderQuota?, others: [ProviderQuota]) {
        let wanted = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let inUse = wanted.isEmpty ? nil : quotas.first { $0.slug.lowercased() == wanted }
        return (inUse, quotas.filter { $0.slug != inUse?.slug })
    }

    /// The quota still in force at `now`. A window or a rate limit whose
    /// reset has passed has rolled over: Hermes can keep serving the
    /// snapshot from before that reset, and showing it says you're limited
    /// when you aren't ("resets 13 hours ago"). Hermes Desktop drops those
    /// (`providerLimit`, `liveUsageWindows`). A limit or window with no
    /// reset stays, because Hermes doesn't know when it lifts. A pool
    /// account marked limited only until a time that has passed isn't
    /// limited; that time passing isn't a fresh reading of its quota.
    func current(at now: Date = Date()) -> ProviderQuota {
        ProviderQuota(
            slug: slug,
            title: title,
            windows: Self.liveWindows(windows, at: now),
            accounts: accounts.map { Self.liveAccount($0, at: now) },
            limit: limit.flatMap { $0.live(at: now) }
        )
    }

    /// What a provider's row in a Model list says of its quota: how much
    /// is left of its tightest window still in force, or that it's limited.
    /// A pool counts the account Hermes can still use with the most left, as
    /// Hermes moves to it; a window on one model family counts only when the
    /// provider has no other. Nil when nothing usable is reported yet. A
    /// reset that has passed is left out first (`current(at:)`).
    var summary: ProviderQuotaSummary? { summary(at: Date()) }

    func summary(at now: Date) -> ProviderQuotaSummary? {
        current(at: now).summaryAsStored
    }

    /// The summary of whatever this value already holds, with no reset check.
    /// `summary(at:)` is what callers want; this is that, after `current(at:)`.
    private var summaryAsStored: ProviderQuotaSummary? {
        if case .account(let resetsAt) = limit {
            return ProviderQuotaSummary(left: nil, resetsAt: resetsAt)
        }
        if let tightest = Self.tightest(windows) { return tightest }
        let usable = accounts.filter { $0.state == .ready || $0.state == .unknown }.compactMap { Self.tightest($0.windows) }
        // Of two as full, the one that resets sooner, as it frees first.
        if let best = usable.max(by: { ($0.left ?? 0, -($0.resetsAt?.timeIntervalSince1970 ?? .infinity)) < ($1.left ?? 0, -($1.resetsAt?.timeIntervalSince1970 ?? .infinity)) }) {
            return best
        }
        // Nothing left to use, and an account is still limited: the pool is,
        // until the soonest of those. An account whose limit has passed is
        // unknown and windowless; it doesn't make a still-limited sibling
        // look free. A ready account with no windows isn't a block.
        let signedIn = accounts.filter { $0.state != .unavailable }
        let stillLimited = signedIn.filter { $0.state == .limited }
        let blocked = !stillLimited.isEmpty && signedIn.allSatisfy { account in
            account.state == .limited || (account.state == .unknown && account.windows.isEmpty)
        }
        if blocked {
            return ProviderQuotaSummary(left: nil, resetsAt: stillLimited.compactMap(\.resetsAt).min())
        }
        return nil
    }

    /// Include a current entry: on iOS 27.2 a future-only explicit timeline
    /// can draw immediately at its first reset, hiding a window too early.
    /// `resets` must be later than `now` and sorted, as `pendingResets(after:)`
    /// gives them.
    static func timelineDates(from now: Date, resets: [Date]) -> [Date] {
        [now] + resets
    }

    /// Resets still ahead of `now`, soonest first. An open sheet schedules
    /// a redraw at each, so a limit clears when it lifts without a new read.
    func pendingResets(after now: Date) -> [Date] {
        var dates: [Date] = windows.compactMap(\.resetsAt)
        for account in accounts {
            if let resetsAt = account.resetsAt { dates.append(resetsAt) }
            dates.append(contentsOf: account.windows.compactMap(\.resetsAt))
        }
        switch limit {
        case .account(let resetsAt):
            if let resetsAt { dates.append(resetsAt) }
        case .models(let models):
            dates.append(contentsOf: models.compactMap(\.resetsAt))
        case nil:
            break
        }
        return dates.filter { $0 > now }.sorted()
    }

    /// A window whose reset has passed has rolled over. One with no reset stays.
    private static func liveWindows(_ windows: [QuotaWindow], at now: Date) -> [QuotaWindow] {
        windows.filter { window in
            guard let resetsAt = window.resetsAt else { return true }
            return resetsAt > now
        }
    }

    /// A limited account whose reset has passed isn't limited. Its windows
    /// that rolled over go too. The account stays, so a pool still lists it.
    private static func liveAccount(_ account: QuotaAccount, at now: Date) -> QuotaAccount {
        let expired = account.resetsAt.map { $0 <= now } ?? false
        return QuotaAccount(
            id: account.id,
            label: account.label,
            windows: liveWindows(account.windows, at: now),
            state: (account.state == .limited && expired) ? .unknown : account.state,
            resetsAt: expired ? nil : account.resetsAt
        )
    }

    private static func tightest(_ windows: [QuotaWindow]) -> ProviderQuotaSummary? {
        let accountWide = windows.filter { !$0.modelScoped }
        let counted = accountWide.isEmpty ? windows : accountWide
        // The fullest window; of two as full, the one that resets later holds longer.
        guard let window = counted.max(by: {
            ($0.fraction, $0.resetsAt?.timeIntervalSince1970 ?? 0) < ($1.fraction, $1.resetsAt?.timeIntervalSince1970 ?? 0)
        }) else { return nil }
        return ProviderQuotaSummary(left: 1 - window.fraction, resetsAt: window.resetsAt)
    }

    private static func windows(_ value: Any?) -> [QuotaWindow] {
        var seen = Set<String>()
        return (value as? [[String: Any]] ?? []).compactMap { window in
            guard let label = (window["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty, seen.insert(label).inserted,
                  let used = window["used_percent"] as? NSNumber, used.doubleValue.isFinite else { return nil }
            return QuotaWindow(
                label: label,
                usedPercent: used.doubleValue,
                resetsAt: date(window["resets_at"]),
                modelScoped: window["scope"] as? String == "model"
            )
        }
    }

    private static func limit(_ value: Any?) -> ProviderRateLimit? {
        guard let limit = value as? [String: Any] else { return nil }
        switch limit["scope"] as? String {
        case "account":
            return .account(resetsAt: date(limit["resets_at"]))
        case "models":
            let models = (limit["models"] as? [String: Any] ?? [:])
                .map { ProviderRateLimit.LimitedModel(model: $0.key, resetsAt: date($0.value)) }
                .sorted { $0.model < $1.model }
            return models.isEmpty ? nil : .models(models)
        default:
            return nil
        }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return HermesTimestamp.parse(text)
    }
}

extension ProviderQuota {
    /// One `model.options` provider row's quota, or nil when it reports
    /// none: the Model lists read it from the row they show.
    init?(row: [String: Any]) {
        // Spelled as ProviderInfo reads a row, so every row it lists can carry one.
        guard let slug = (row["slug"] as? String ?? row["id"] as? String ?? row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !slug.isEmpty else { return nil }
        let usage = row["usage"] as? [String: Any] ?? [:]
        let windows = Self.windows(usage["windows"])
        var accountIDs = Set<String>()
        let accounts = (usage["accounts"] as? [[String: Any]] ?? []).enumerated().compactMap { index, account -> QuotaAccount? in
            // Ids name rows on screen, so a missing or repeated one gets its position.
            let given = (account["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var id = given.flatMap { accountIDs.contains($0) ? nil : $0 } ?? "account-\(index)"
            var suffix = 1
            while !accountIDs.insert(id).inserted {
                suffix += 1
                id = "account-\(index)-\(suffix)"
            }
            return QuotaAccount(
                id: id,
                label: (account["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                windows: Self.windows(account["windows"]),
                state: QuotaAccount.State(rawValue: account["state"] as? String ?? "") ?? .unknown,
                resetsAt: Self.date(account["resets_at"])
            )
        }
        let limit = Self.limit(row["limit"])
        guard !windows.isEmpty || !accounts.isEmpty || limit != nil else { return nil }
        let name = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(slug: slug, title: name.isEmpty ? slug : name, windows: windows, accounts: accounts, limit: limit)
    }
}
