//
//  SessionCatalogCache.swift
//  Conduit
//
//  The profile-scoped session catalog cache. Moved out of AppState.swift
//  (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

/// Owns the profile-scoped session catalog cache and rejects writes from a
/// load that started before a destructive cache mutation. AppState is
/// main-actor isolated, but every dashboard request can re-enter the actor
/// while it awaits WebKit, so a request must not overwrite a newer purge when
/// it resumes.
struct SessionCatalogCache {
    /// How long a full read of every page (up to 25 of 200 rows) stays
    /// current. The newest page is read on every change, backstop and
    /// return, so the older pages only catch a rename or delete made
    /// elsewhere to a chat past the newest 200; a pull to refresh reads
    /// them at once (issue 853: every 5 minutes, this was the list's
    /// heaviest background read).
    static let fullHistoryRefreshInterval: TimeInterval = 30 * 60
    /// How long the cron rows read beside the live list serve the reads
    /// after it: a scheduled run that finished shows within this.
    static let cronRefreshInterval: TimeInterval = 5 * 60
    /// How long a cron read that failed keeps the reads nobody asked for
    /// (a sync's, the poll's) from sending another. A host slow enough to
    /// time one out was asked the same 10 s query again by every list read
    /// after it (issue 5173).
    static let cronRetryInterval: TimeInterval = 60

    private(set) var sessionsByKey: [String: [SessionSummary]] = [:]
    /// Keys a read has committed rows for since the cache was last emptied
    /// whole (`hasListed`).
    private(set) var listedKeys = Set<String>()
    private(set) var loadedFullHistoryKeys = Set<String>()
    private(set) var fullHistoryLoadedAt: [String: Date] = [:]
    /// Keys whose last walk of every page stopped at the page budget with
    /// more rows still to come, and when. A host with more chats than the
    /// budget holds can never confirm the list's end, so without this every
    /// read walked all 25 pages again, and each page makes the host read
    /// `limit + offset` rows per profile (issue 4081).
    private(set) var walkedToBudgetAt: [String: Date] = [:]
    /// When each cron key's read last failed, until one lands
    /// (`cronRetryInterval`).
    private(set) var cronReadFailedAt: [String: Date] = [:]
    private(set) var mutationGeneration: UInt64 = 0
    /// Bumped by every committed listing, so an early chat-list answer
    /// isn't taken over a newer one another load committed meanwhile.
    private(set) var commits: UInt64 = 0
    /// The newest read (in the order reads started) whose listing each
    /// key holds, so an older read that ends later never writes over it
    /// (issue 2293).
    private(set) var committedReads: [String: ReadOrder] = [:]

    /// Where a read's listing stands among the others: by the read whose
    /// newest page it holds (`rowsFrom`), then by whether it fetched cron
    /// itself, then by the read. Reads that took one newest page
    /// (NewestCatalogPageRead, issue 2604) hold rows of the same age; of
    /// those, one that fetched cron keeps its commit over one that reused
    /// cached cron or whose cron request failed, and of two that fetched,
    /// the one that started later does (#2753 review).
    struct ReadOrder: Comparable {
        let rowsFrom: UInt64
        let freshCron: Bool
        let read: UInt64

        init(rowsFrom: UInt64, freshCron: Bool = true, read: UInt64) {
            self.rowsFrom = rowsFrom
            self.freshCron = freshCron
            self.read = read
        }

        /// A read that sent its own requests, its cron read included. A
        /// read that reused cached cron or got none passes `freshCron: false`.
        init(_ read: UInt64) {
            self.init(rowsFrom: read, read: read)
        }

        static func < (lhs: ReadOrder, rhs: ReadOrder) -> Bool {
            if lhs.rowsFrom != rhs.rowsFrom { return lhs.rowsFrom < rhs.rowsFrom }
            if lhs.freshCron != rhs.freshCron { return !lhs.freshCron }
            return lhs.read < rhs.read
        }
    }

    /// Whether a read committed rows for `key` since the cache was last
    /// emptied whole (a new connection, another dashboard): the dashboard
    /// lists that profile. It outlives `removeValue(forKey:)`, which a pull
    /// to refresh calls before it reads, so a pull whose read fails still
    /// knows the list on screen came from the dashboard (issue 4081).
    func hasListed(_ key: String) -> Bool {
        listedKeys.contains(key)
    }

    func sessions(forKey key: String) -> [SessionSummary] {
        sessionsByKey[key] ?? []
    }

    func cachedSessions(forKey key: String) -> [SessionSummary]? {
        sessionsByKey[key]
    }

    /// Returns cached rows to merge unless the dashboard supplied a meaningful
    /// authoritative replacement. An empty response is not safe evidence that
    /// a populated catalog was deleted: it can also represent a transient,
    /// malformed, or profile-mismatched response.
    func cachedSessionsToMerge(
        remoteSessions: [SessionSummary],
        isAuthoritative: Bool,
        forKey key: String
    ) -> [SessionSummary] {
        if isAuthoritative && !remoteSessions.isEmpty {
            return []
        }
        return sessions(forKey: key)
    }

    /// Whether `key`'s listing is due a full read: never read whole, a
    /// forced read, or older than `maxAge` (the cron rows pass
    /// `cronRefreshInterval`). A walk that reached the page budget read as
    /// far as this cache goes, so it is due again only after the same
    /// lifetime: the newest page still reads on every change.
    func shouldLoadFullHistory(
        forKey key: String,
        forceRefresh: Bool,
        maxAge: TimeInterval = Self.fullHistoryRefreshInterval,
        now: Date = Date()
    ) -> Bool {
        guard !forceRefresh else { return true }
        var loadedAt: Date?
        if loadedFullHistoryKeys.contains(key) {
            loadedAt = fullHistoryLoadedAt[key]
        }
        // A host that used to fit in the budget keeps its old whole-read
        // marker after it grows past it. The later of the two clocks is the
        // one that says when this key was last read as far as it goes.
        if let walkedAt = walkedToBudgetAt[key] {
            loadedAt = loadedAt.map { max($0, walkedAt) } ?? walkedAt
        }
        guard let loadedAt else { return true }
        return now.timeIntervalSince(loadedAt) >= maxAge
    }

    static let maximumHistoryPages = 25

    /// Pages the dashboard list reads before it returns. A chat sync needs
    /// only the newest page to pick and resume a chat (a saved chat older
    /// than that page resumes directly), so it leaves a due full read for
    /// after the chat is ready instead of waiting on every page (#417).
    static func pageBudget(fullHistoryDue: Bool, deferringOlderPages: Bool) -> Int {
        fullHistoryDue && !deferringOlderPages ? maximumHistoryPages : 1
    }

    /// Whether a list read sends its own cron read. One not due reuses the
    /// cached rows. A due one a chat sync leaves for after its chat
    /// (`followsTheChat`) reuses them too and is `deferred`: the read that
    /// follows the sync fetches them. With no cron rows cached (`cachedRows`
    /// nil) the read is always sent, so a first list never goes without
    /// them, and a due one isn't left for later over an empty cache either:
    /// there is nothing to list meanwhile, and a read of few rows holds
    /// nothing back.
    ///
    /// A tapped notification's chat waits for no cron read at all, cached
    /// rows or not (`followsTheTap`, issue 5173): a due one is `deferred`
    /// and sent after its open. One that failed moments ago
    /// (`failedLately`) isn't sent again yet, and nothing is owed for it:
    /// the list's later reads send it.
    static func cronReadPlan(
        due: Bool,
        cachedRows: Int?,
        followsTheChat: Bool,
        followsTheTap: Bool = false,
        failedLately: Bool = false
    ) -> (reusesCached: Bool, deferred: Bool) {
        if failedLately { return (true, false) }
        if followsTheTap { return (true, due || cachedRows == nil) }
        guard let cachedRows else { return (false, false) }
        guard due else { return (true, false) }
        let deferred = followsTheChat && cachedRows > 0
        return (deferred, deferred)
    }

    /// Notes a cron read's answer or its failure, without touching the rows.
    mutating func noteCronRead(forKey key: String, failed: Bool, at now: Date = Date()) {
        cronReadFailedAt[key] = failed ? now : nil
    }

    /// Whether `key`'s cron read failed less than `cronRetryInterval` ago.
    func cronReadFailedLately(forKey key: String, now: Date = Date()) -> Bool {
        cronReadFailedAt[key].map { now.timeIntervalSince($0) < Self.cronRetryInterval } ?? false
    }

    /// Whether a read that started after `read` already committed `key`'s
    /// listing: its rows are newer than any this read could write. `read`
    /// counts as one that sent its own page and fetched cron (ReadOrder(_:)).
    func hasNewerCommit(than read: UInt64, forKey key: String) -> Bool {
        hasNewerCommit(than: ReadOrder(read), forKey: key)
    }

    func hasNewerCommit(than order: ReadOrder, forKey key: String) -> Bool {
        committedReads[key].map { $0 > order } ?? false
    }

    /// Commits a live and cron snapshot only when no cache mutation occurred
    /// during the load that produced it. `read` numbers the load in the
    /// order loads started, as one that sent its own page and fetched cron;
    /// any other passes `order:` (ReadOrder). Check
    /// `hasNewerCommit(than:forKey:)` first.
    @discardableResult
    mutating func commit(
        liveSessions: [SessionSummary],
        liveKey: String,
        cronSessions: [SessionSummary]?,
        cronKey: String,
        historyMarkers: [String: Date],
        budgetWalks: [String: Date] = [:],
        at generation: UInt64,
        read: UInt64? = nil,
        order: ReadOrder? = nil
    ) -> Bool {
        guard generation == mutationGeneration else { return false }
        commits &+= 1
        if let order = order ?? read.map({ ReadOrder($0) }) {
            committedReads[liveKey] = committedReads[liveKey].map { max($0, order) } ?? order
        }
        sessionsByKey[liveKey] = liveSessions
        if !liveSessions.isEmpty { listedKeys.insert(liveKey) }
        if let cronSessions {
            sessionsByKey[cronKey] = cronSessions
        }
        for (key, loadedAt) in historyMarkers {
            loadedFullHistoryKeys.insert(key)
            fullHistoryLoadedAt[key] = loadedAt
            // A whole read settles what a walk to the budget left open.
            walkedToBudgetAt.removeValue(forKey: key)
        }
        for (key, walkedAt) in budgetWalks {
            walkedToBudgetAt[key] = walkedAt
        }
        return true
    }

    mutating func removeAll() {
        mutationGeneration &+= 1
        sessionsByKey.removeAll()
        listedKeys.removeAll()
        // Nothing newer is held, so a read in flight reads again.
        committedReads.removeAll()
        loadedFullHistoryKeys.removeAll()
        fullHistoryLoadedAt.removeAll()
        walkedToBudgetAt.removeAll()
        cronReadFailedAt.removeAll()
    }

    mutating func removeValue(forKey key: String) {
        mutationGeneration &+= 1
        sessionsByKey.removeValue(forKey: key)
        committedReads.removeValue(forKey: key)
        loadedFullHistoryKeys.remove(key)
        fullHistoryLoadedAt.removeValue(forKey: key)
        walkedToBudgetAt.removeValue(forKey: key)
        cronReadFailedAt.removeValue(forKey: key)
    }

    /// A cron run restored here goes into its profile's cached cron rows,
    /// when they're cached, so a list read that reuses them keeps it (issue
    /// 2763). A read in flight from before it doesn't commit over it.
    mutating func keepCronRow(_ row: SessionSummary, forKey key: String, replacing matches: (SessionSummary) -> Bool) {
        guard var rows = sessionsByKey[key] else { return }
        mutationGeneration &+= 1
        rows.removeAll(where: matches)
        sessionsByKey[key] = [row] + rows
    }

    /// Cached rows of `key` changed here (a retitle), when they're cached.
    mutating func updateRows(forKey key: String, _ transform: (SessionSummary) -> SessionSummary) {
        // A read that fetched the old rows mustn't commit them over this,
        // even when the run isn't among the cached rows or none are cached
        // yet (#2800 reviews).
        mutationGeneration &+= 1
        guard let rows = sessionsByKey[key] else { return }
        let updated = rows.map(transform)
        guard updated != rows else { return }
        sessionsByKey[key] = updated
    }

    /// Removes the cached rows `shouldRemove` picks, so a delete takes from
    /// the cache what it takes from the lists (`AppState.isRemovedWith`).
    mutating func removeSessions(where shouldRemove: (SessionSummary) -> Bool) {
        mutationGeneration &+= 1
        for key in sessionsByKey.keys {
            sessionsByKey[key]?.removeAll(where: shouldRemove)
        }
    }
}
