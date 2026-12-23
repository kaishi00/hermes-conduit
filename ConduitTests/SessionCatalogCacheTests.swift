import XCTest
@testable import Conduit

final class SessionCatalogCacheTests: XCTestCase {
    func testRejectsStaleCommitAfterSessionRemoval() {
        var cache = SessionCatalogCache()
        let deleted = session(id: "deleted-session", title: "Deleted")
        let loadGeneration = cache.mutationGeneration

        XCTAssertTrue(
            cache.commit(
                liveSessions: [deleted],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: loadGeneration
            )
        )

        cache.removeSessions { $0.id == deleted.id }

        XCTAssertFalse(
            cache.commit(
                liveSessions: [deleted],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: loadGeneration
            )
        )
        XCTAssertTrue(cache.sessions(forKey: "default:exclude").isEmpty)
    }

    /// A read that started later and committed first keeps its rows: the
    /// older one is told so before it writes, and a purge forgets it, so a
    /// read in flight then reads again (issue 2293).
    func testANewerCommittedReadIsNotOverwrittenByAnOlderOne() {
        var cache = SessionCatalogCache()
        let generation = cache.mutationGeneration
        XCTAssertFalse(cache.hasNewerCommit(than: 1, forKey: "default:exclude"))
        XCTAssertTrue(cache.commit(
            liveSessions: [session(id: "renamed", title: "New name")], liveKey: "default:exclude",
            cronSessions: nil, cronKey: "default:cron",
            historyMarkers: [:], at: generation, read: 2
        ))
        XCTAssertTrue(cache.hasNewerCommit(than: 1, forKey: "default:exclude"), "the older read yields")
        XCTAssertFalse(cache.hasNewerCommit(than: 2, forKey: "default:exclude"))
        XCTAssertFalse(cache.hasNewerCommit(than: 3, forKey: "default:exclude"))
        XCTAssertFalse(cache.hasNewerCommit(than: 1, forKey: "analyst:exclude"), "per profile")

        cache.removeAll()
        XCTAssertFalse(cache.hasNewerCommit(than: 1, forKey: "default:exclude"), "a purge holds nothing newer")

        // Two reads that took read 4's newest page (issue 2604): whichever
        // started later keeps its commit, its cron rows being the newer,
        // and a read that sent its own page after 4 outranks both.
        let shared = SessionCatalogCache.ReadOrder(rowsFrom: 4, read: 6)
        XCTAssertTrue(cache.commit(
            liveSessions: [session(id: "a", title: "A")], liveKey: "default:exclude",
            cronSessions: nil, cronKey: "default:cron",
            historyMarkers: [:], at: cache.mutationGeneration, order: shared
        ))
        XCTAssertTrue(cache.hasNewerCommit(than: 4, forKey: "default:exclude"), "the read that sent the page yields")
        XCTAssertFalse(cache.hasNewerCommit(than: SessionCatalogCache.ReadOrder(rowsFrom: 4, read: 7), forKey: "default:exclude"))
        XCTAssertFalse(cache.hasNewerCommit(than: 5, forKey: "default:exclude"), "a read whose own page went out after 4")

        // A later read on that page that reused cached cron, or whose cron
        // request failed, does not hold back the read that fetched cron
        // (#2753 review): the sender writes its fresh cron rows over it.
        let reusedCron = SessionCatalogCache.ReadOrder(rowsFrom: 8, freshCron: false, read: 9)
        XCTAssertTrue(cache.commit(
            liveSessions: [session(id: "b", title: "B")], liveKey: "analyst:exclude",
            cronSessions: nil, cronKey: "analyst:cron",
            historyMarkers: [:], at: cache.mutationGeneration, order: reusedCron
        ))
        XCTAssertFalse(cache.hasNewerCommit(than: 8, forKey: "analyst:exclude"), "the sender fetched cron")
        XCTAssertTrue(cache.hasNewerCommit(
            than: SessionCatalogCache.ReadOrder(rowsFrom: 8, freshCron: false, read: 7),
            forKey: "analyst:exclude"
        ), "between two that reused cron, the later still wins")
        XCTAssertTrue(cache.hasNewerCommit(than: SessionCatalogCache.ReadOrder(rowsFrom: 7, read: 7), forKey: "analyst:exclude"), "an older page yields")
        XCTAssertTrue(cache.commit(
            liveSessions: [session(id: "b", title: "B")], liveKey: "analyst:exclude",
            cronSessions: nil, cronKey: "analyst:cron",
            historyMarkers: [:], at: cache.mutationGeneration, order: SessionCatalogCache.ReadOrder(8)
        ))
        XCTAssertTrue(cache.hasNewerCommit(than: reusedCron, forKey: "analyst:exclude"), "then the later read yields")
    }

    /// What a connection's early chat-list read is fenced on: a removal
    /// moves the generation, a committed listing moves the commit count,
    /// and a refused commit moves neither.
    func testRemovalsAndCommittedListingsMoveTheStartupFence() {
        var cache = SessionCatalogCache()
        let start = (cache.mutationGeneration, cache.commits)
        let listed = session(id: "listed", title: "Listed")

        XCTAssertTrue(cache.commit(
            liveSessions: [listed], liveKey: "default:exclude",
            cronSessions: nil, cronKey: "default:cron",
            historyMarkers: [:], at: start.0
        ))
        XCTAssertEqual(cache.commits, start.1 &+ 1)

        cache.removeSessions { $0.id == listed.id }
        XCTAssertNotEqual(cache.mutationGeneration, start.0)

        XCTAssertFalse(cache.commit(
            liveSessions: [listed], liveKey: "default:exclude",
            cronSessions: nil, cronKey: "default:cron",
            historyMarkers: [:], at: start.0
        ))
        XCTAssertEqual(cache.commits, start.1 &+ 1, "a refused commit isn't a listing")

        let generation = cache.mutationGeneration
        cache.removeValue(forKey: "default:exclude")
        XCTAssertNotEqual(cache.mutationGeneration, generation)
        let afterValue = cache.mutationGeneration
        cache.removeAll()
        XCTAssertNotEqual(cache.mutationGeneration, afterValue)
    }

    /// Issue 2810 (#2808's reviews): a retitle with nothing cached under its
    /// key still moves the generation, so a read that started before it
    /// can't commit the old title.
    func testARetitleWithNothingCachedFencesAReadStartedBeforeIt() {
        var cache = SessionCatalogCache()
        let started = cache.mutationGeneration
        cache.updateRows(forKey: "default:exclude") { $0 }
        XCTAssertNotEqual(cache.mutationGeneration, started)
        XCTAssertFalse(cache.commit(
            liveSessions: [session(id: "a", title: "Old title")], liveKey: "default:exclude",
            cronSessions: nil, cronKey: "default:cron",
            historyMarkers: [:], at: started
        ))
    }

    func testRemoveSessionPurgesMatchingAlternateID() {
        var cache = SessionCatalogCache()
        let session = session(
            id: "runtime-id",
            alternateIds: ["stored-id"],
            title: "Conversation"
        )
        let generation = cache.mutationGeneration

        XCTAssertTrue(
            cache.commit(
                liveSessions: [session],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: generation
            )
        )

        cache.removeSessions { ([$0.id] + $0.alternateIds).contains("stored-id") }

        XCTAssertTrue(cache.sessions(forKey: "default:exclude").isEmpty)
    }

    func testRemoveAllClearsCatalogAndHistoryMarker() {
        var cache = SessionCatalogCache()
        let session = session(id: "stored-id", title: "Conversation")

        XCTAssertTrue(
            cache.commit(
                liveSessions: [session],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: cache.mutationGeneration
            )
        )

        cache.removeAll()

        XCTAssertTrue(cache.sessions(forKey: "default:exclude").isEmpty)
        XCTAssertTrue(cache.loadedFullHistoryKeys.isEmpty)
        XCTAssertTrue(cache.fullHistoryLoadedAt.isEmpty)
    }

    func testAuthoritativeCommitEvictsSessionOmittedByRemoteCatalog() {
        var cache = SessionCatalogCache()
        let retained = session(id: "retained-id", title: "Retained")
        let deletedRemotely = session(id: "deleted-id", title: "Deleted remotely")

        XCTAssertTrue(
            cache.commit(
                liveSessions: [retained, deletedRemotely],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: cache.mutationGeneration
            )
        )
        XCTAssertTrue(
            cache.commit(
                liveSessions: [retained],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 200)],
                at: cache.mutationGeneration
            )
        )

        XCTAssertEqual(cache.sessions(forKey: "default:exclude"), [retained])
    }

    func testEmptyRemoteCatalogPreservesCachedRowsForLiveMerge() {
        var cache = SessionCatalogCache()
        let cached = session(id: "cached-id", title: "Cached")

        XCTAssertTrue(
            cache.commit(
                liveSessions: [cached],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: cache.mutationGeneration
            )
        )

        XCTAssertEqual(
            cache.cachedSessionsToMerge(
                remoteSessions: [],
                isAuthoritative: true,
                forKey: "default:exclude"
            ),
            [cached]
        )
    }

    /// The dashboard's total counts rows its list leaves out: Furina's
    /// list of 400 said 402, so its third page came back empty, the walk
    /// never counted as whole and every return read all three pages again.
    /// An empty listing page the total falls inside is the list's end; one
    /// with a whole page or more still promised, or that isn't a listing,
    /// or that follows no rows, proves nothing.
    func testAnEmptyPageTheTotalFallsInsideEndsTheChatList() {
        func ends(
            isListing: Bool = true, rowsBefore: Int = 366, offset: Int = 400,
            hasMore: Bool? = nil, nextOffset: Int? = nil, total: Int? = 402
        ) -> Bool {
            AppState.emptyPageEndsTheChatList(
                isListing: isListing, rowsBefore: rowsBefore, offset: offset,
                hasMore: hasMore, nextOffset: nextOffset, total: total
            )
        }
        XCTAssertTrue(ends(), "total 402, nothing at 400: the list ended at 400")
        XCTAssertTrue(ends(total: nil), "no total named, and nothing more to read")
        XCTAssertTrue(ends(hasMore: false, total: 900), "has_more false ends it whatever the total")
        XCTAssertFalse(ends(total: 600), "a whole page more is promised")
        XCTAssertFalse(ends(hasMore: true), "the dashboard says more follows")
        XCTAssertFalse(ends(nextOffset: 600), "a next page is named")
        XCTAssertFalse(ends(hasMore: false, nextOffset: 600), "a next page named outranks has_more false")
        XCTAssertTrue(ends(total: 350), "a total the walk already passed ends it too")
        XCTAssertFalse(ends(isListing: false), "an answer with no sessions list isn't a page")
        XCTAssertFalse(ends(rowsBefore: 0), "nothing listed ahead of it")
        XCTAssertFalse(ends(rowsBefore: 0, offset: 0, total: 0), "an empty first page never replaces the cached list")
    }

    /// A chat sync with a chat opening ahead of the list leaves a due cron
    /// read for after it while cron rows are on hand; any other read sends
    /// a due one, and a list with no cron rows always does.
    func testADueCronReadFollowsTheChatOnlyWithCronRowsOnHand() {
        func plan(due: Bool, cached: Bool, chat: Bool, rows: Int = 3) -> [Bool] {
            let plan = SessionCatalogCache.cronReadPlan(due: due, cachedRows: cached ? rows : nil, followsTheChat: chat)
            return [plan.reusesCached, plan.deferred]
        }
        XCTAssertEqual(plan(due: true, cached: true, chat: true, rows: 0), [false, false], "an empty cron cache: sent now")
        XCTAssertEqual(plan(due: false, cached: true, chat: true, rows: 0), [true, false], "a fresh empty one is still reused")
        XCTAssertEqual(plan(due: true, cached: true, chat: true), [true, true], "left for after the chat")
        XCTAssertEqual(plan(due: true, cached: true, chat: false), [false, false], "sent beside the list")
        XCTAssertEqual(plan(due: false, cached: true, chat: true), [true, false], "not due: nothing owed after")
        XCTAssertEqual(plan(due: false, cached: true, chat: false), [true, false])
        XCTAssertEqual(plan(due: true, cached: false, chat: true), [false, false], "no cron rows to list meanwhile")
        XCTAssertEqual(plan(due: false, cached: false, chat: true), [false, false])
    }

    /// A tapped notification's chat waits for no cron read, with or without
    /// cron rows on hand, and a due one is owed after it (issue 5173).
    func testATapNeverWaitsForACronRead() {
        func plan(due: Bool, rows: Int?) -> [Bool] {
            let plan = SessionCatalogCache.cronReadPlan(due: due, cachedRows: rows, followsTheChat: false, followsTheTap: true)
            return [plan.reusesCached, plan.deferred]
        }
        XCTAssertEqual(plan(due: true, rows: 3), [true, true])
        XCTAssertEqual(plan(due: true, rows: 0), [true, true])
        XCTAssertEqual(plan(due: true, rows: nil), [true, true], "a launch from the notification: none read yet")
        XCTAssertEqual(plan(due: false, rows: 3), [true, false], "not due: nothing owed after")
        let failed = SessionCatalogCache.cronReadPlan(
            due: true, cachedRows: nil, followsTheChat: false, followsTheTap: true, failedLately: true
        )
        XCTAssertTrue(failed.reusesCached)
        XCTAssertFalse(failed.deferred, "one that just failed isn't owed after the open either")
    }

    /// A cron read that failed isn't sent again by the next reads nobody
    /// asked for: each repeated the same slow query on the host.
    func testAFailedCronReadWaitsAMinuteBeforeItGoesAgain() {
        var cache = SessionCatalogCache()
        let failedAt = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(cache.cronReadFailedLately(forKey: "default:cron", now: failedAt))

        cache.noteCronRead(forKey: "default:cron", failed: true, at: failedAt)
        XCTAssertTrue(cache.cronReadFailedLately(forKey: "default:cron", now: failedAt.addingTimeInterval(59)))
        XCTAssertFalse(cache.cronReadFailedLately(forKey: "work:cron", now: failedAt), "another profile's own")
        XCTAssertFalse(cache.cronReadFailedLately(forKey: "default:cron", now: failedAt.addingTimeInterval(60)))
        for rows in [nil, 0, 3] as [Int?] {
            let plan = SessionCatalogCache.cronReadPlan(due: true, cachedRows: rows, followsTheChat: true, failedLately: true)
            XCTAssertTrue(plan.reusesCached)
            XCTAssertFalse(plan.deferred, "nothing is owed right after the sync")
        }

        cache.noteCronRead(forKey: "default:cron", failed: false, at: failedAt)
        XCTAssertFalse(cache.cronReadFailedLately(forKey: "default:cron", now: failedAt))
        cache.noteCronRead(forKey: "default:cron", failed: true, at: failedAt)
        cache.removeAll()
        XCTAssertFalse(cache.cronReadFailedLately(forKey: "default:cron", now: failedAt), "another host starts afresh")
    }

    func testFailedCronFetchDoesNotPoisonTheCronCache() {
        var cache = SessionCatalogCache()
        let live = session(id: "live-id", title: "Live")

        XCTAssertTrue(
            cache.commit(
                liveSessions: [live],
                liveKey: "default:exclude",
                cronSessions: nil,
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": Date(timeIntervalSince1970: 100)],
                at: cache.mutationGeneration
            )
        )

        XCTAssertNil(cache.cachedSessions(forKey: "default:cron"))
        XCTAssertEqual(cache.sessions(forKey: "default:exclude"), [live])
    }

    func testFullHistoryRefreshesAfterCacheLifetime() {
        var cache = SessionCatalogCache()
        let loadedAt = Date(timeIntervalSince1970: 100)

        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "stored-id", title: "Conversation")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": loadedAt],
                at: cache.mutationGeneration
            )
        )

        XCTAssertFalse(
            cache.shouldLoadFullHistory(
                forKey: "default:exclude",
                forceRefresh: false,
                now: loadedAt.addingTimeInterval(1)
            )
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:exclude",
                forceRefresh: false,
                now: loadedAt.addingTimeInterval(SessionCatalogCache.fullHistoryRefreshInterval + 1)
            )
        )
    }

    /// A host with more chats than the 25-page budget never confirms its
    /// end. A walk that stopped at the budget is remembered, so the next
    /// read takes only the newest page until the cache lifetime passes; a
    /// pull still reads every page (issue 4081).
    func testAWalkToThePageBudgetHoldsTheFullReadForItsLifetime() {
        var cache = SessionCatalogCache()
        let walkedAt = Date(timeIntervalSince1970: 100)

        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "newest", title: "Newest")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: [:],
                budgetWalks: ["default:exclude": walkedAt],
                at: cache.mutationGeneration
            )
        )
        XCTAssertFalse(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: false, now: walkedAt.addingTimeInterval(5))
        )
        XCTAssertFalse(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: false, now: walkedAt.addingTimeInterval(10 * 60))
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:exclude",
                forceRefresh: false,
                now: walkedAt.addingTimeInterval(SessionCatalogCache.fullHistoryRefreshInterval + 1)
            )
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: true, now: walkedAt.addingTimeInterval(5)),
            "a pull still reads every page"
        )
        XCTAssertEqual(SessionCatalogCache.pageBudget(fullHistoryDue: false, deferringOlderPages: false), 1)
    }

    /// A walk to the budget still marks the key when every row it returned
    /// was dropped, so an empty result isn't re-walked on every change
    /// (issue 4081).
    func testABudgetWalkIsRememberedEvenWithNoKeptRows() {
        var cache = SessionCatalogCache()
        let walkedAt = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(
            cache.commit(
                liveSessions: [],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: [:],
                budgetWalks: ["default:exclude": walkedAt],
                at: cache.mutationGeneration
            )
        )
        XCTAssertEqual(cache.walkedToBudgetAt["default:exclude"], walkedAt)
        XCTAssertFalse(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: false, now: walkedAt.addingTimeInterval(60))
        )
    }

    /// A host that was once read whole keeps that old marker after it grows
    /// past the page budget: the budget walk's clock is the later one, so
    /// the deep read isn't due again on every change (issue 4081).
    func testABudgetWalkAfterAWholeReadStartsTheWaitAgain() {
        var cache = SessionCatalogCache()
        let wholeReadAt = Date(timeIntervalSince1970: 100)
        // The budget walk lands after the old whole-read marker has already
        // aged past the lifetime: checking right after it is what catches
        // the old code, which kept using the whole-read date.
        let walkedAt = wholeReadAt.addingTimeInterval(SessionCatalogCache.fullHistoryRefreshInterval + 1)
        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "stored", title: "Stored")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": wholeReadAt],
                at: cache.mutationGeneration
            )
        )
        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "newest", title: "Newest")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: [:],
                budgetWalks: ["default:exclude": walkedAt],
                at: cache.mutationGeneration
            )
        )
        XCTAssertFalse(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: false, now: walkedAt.addingTimeInterval(1)),
            "the later budget walk decides, not the stale whole-read date"
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:exclude",
                forceRefresh: false,
                now: walkedAt.addingTimeInterval(SessionCatalogCache.fullHistoryRefreshInterval + 1)
            )
        )
    }

    /// A whole read settles what a walk to the budget left open, as does
    /// removing the key's cached rows (issue 4081).
    func testAWholeReadClearsTheBudgetWalk() {
        var cache = SessionCatalogCache()
        let walkedAt = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "newest", title: "Newest")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: [:],
                budgetWalks: ["default:exclude": walkedAt],
                at: cache.mutationGeneration
            )
        )
        XCTAssertEqual(cache.walkedToBudgetAt["default:exclude"], walkedAt)

        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "newest", title: "Newest")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": walkedAt.addingTimeInterval(1)],
                at: cache.mutationGeneration
            )
        )
        XCTAssertTrue(cache.walkedToBudgetAt.isEmpty)
    }

    func testChatSyncReadsOnlyTheNewestPageWhenAFullReadIsDue() {
        XCTAssertEqual(
            SessionCatalogCache.pageBudget(fullHistoryDue: true, deferringOlderPages: true),
            1
        )
        XCTAssertEqual(
            SessionCatalogCache.pageBudget(fullHistoryDue: true, deferringOlderPages: false),
            SessionCatalogCache.maximumHistoryPages
        )
        XCTAssertEqual(
            SessionCatalogCache.pageBudget(fullHistoryDue: false, deferringOlderPages: false),
            1
        )
        XCTAssertEqual(
            SessionCatalogCache.pageBudget(fullHistoryDue: false, deferringOlderPages: true),
            1
        )
    }

    func testNewestPageAloneLeavesTheFullReadDue() {
        var cache = SessionCatalogCache()
        let loadedAt = Date(timeIntervalSince1970: 100)

        // A non-terminal newest page commits without a history marker.
        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "newest", title: "Newest")],
                liveKey: "default:exclude",
                cronSessions: [],
                cronKey: "default:cron",
                historyMarkers: [:],
                at: cache.mutationGeneration
            )
        )

        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:exclude",
                forceRefresh: false,
                now: loadedAt
            )
        )
    }

    func testTheFullReadWaitsHalfAnHourWhileCronRowsRefreshEveryFiveMinutes() {
        var cache = SessionCatalogCache()
        let loadedAt = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(
            cache.commit(
                liveSessions: [session(id: "stored-id", title: "Conversation")],
                liveKey: "default:exclude",
                cronSessions: [session(id: "cron-id", title: "Cron")],
                cronKey: "default:cron",
                historyMarkers: ["default:exclude": loadedAt, "default:cron": loadedAt],
                at: cache.mutationGeneration
            )
        )
        // Issue 853: the older pages aren't walked every 5 minutes any more.
        XCTAssertEqual(SessionCatalogCache.fullHistoryRefreshInterval, 30 * 60)
        XCTAssertEqual(SessionCatalogCache.cronRefreshInterval, 5 * 60)
        let sixMinutesOn = loadedAt.addingTimeInterval(6 * 60)
        XCTAssertFalse(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: false, now: sixMinutesOn)
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:cron",
                forceRefresh: false,
                maxAge: SessionCatalogCache.cronRefreshInterval,
                now: sixMinutesOn
            )
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(forKey: "default:exclude", forceRefresh: true, now: sixMinutesOn),
            "a pull still reads every page"
        )
    }

    func testCronHistoryRefreshesAfterCacheLifetime() {
        var cache = SessionCatalogCache()
        let loadedAt = Date(timeIntervalSince1970: 100)

        XCTAssertTrue(
            cache.commit(
                liveSessions: [],
                liveKey: "default:exclude",
                cronSessions: [session(id: "cron-id", title: "Cron")],
                cronKey: "default:cron",
                historyMarkers: ["default:cron": loadedAt],
                at: cache.mutationGeneration
            )
        )

        XCTAssertFalse(
            cache.shouldLoadFullHistory(
                forKey: "default:cron",
                forceRefresh: false,
                maxAge: SessionCatalogCache.cronRefreshInterval,
                now: loadedAt.addingTimeInterval(1)
            )
        )
        XCTAssertTrue(
            cache.shouldLoadFullHistory(
                forKey: "default:cron",
                forceRefresh: false,
                maxAge: SessionCatalogCache.cronRefreshInterval,
                now: loadedAt.addingTimeInterval(SessionCatalogCache.cronRefreshInterval + 1)
            )
        )
    }

    private func session(
        id: String,
        alternateIds: [String] = [],
        title: String
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: alternateIds,
            title: title,
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    /// Deleting or archiving a chat drops the kept call archives that list
    /// it and keeps the rest, other profiles' included (issue 2375).
    @MainActor
    func testDeletingAChatDropsOnlyTheKeptCallArchivesThatListIt() throws {
        let suite = "ArchivedCallsDelete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.archivedCallsReads = [
            "default": ArchivedCallsRead(calls: [session(id: "call-1", alternateIds: ["stored-call-1"], title: "Call")],
                                         liveTotal: 4, tags: 1, readAt: Date()),
            "work": ArchivedCallsRead(calls: [session(id: "call-2", title: "Other call")], liveTotal: 2, tags: 1, readAt: Date())
        ]

        appState.removeSessionFromLiveCatalog(session(id: "stored-call-1", title: "Call"))

        XCTAssertEqual(Set(appState.archivedCallsReads.keys), ["work"])
    }

    /// The archived calls read for a catalog read serve the next ones
    /// while fresh and no call was tagged since (issue 2357); the live
    /// list's total is compared once it's read.
    func testArchivedCallsServeAgainOnlyWhileFreshAndUntagged() {
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let read = ArchivedCallsRead(calls: [], liveTotal: 40, tags: 3, readAt: readAt)
        XCTAssertTrue(read.servesAgain(tags: 3, now: readAt.addingTimeInterval(60)))
        XCTAssertFalse(read.servesAgain(tags: 4, now: readAt.addingTimeInterval(60)), "a call tagged since")
        XCTAssertFalse(read.servesAgain(tags: 3, now: readAt.addingTimeInterval(ArchivedCallsRead.lifetime)), "too old")
        XCTAssertFalse(read.servesAgain(tags: 3, now: readAt.addingTimeInterval(-1)), "a clock set back")
        XCTAssertNotEqual(ArchivedCallsRead.key(dashboard: nil, profile: "Work", pages: 1),
                          ArchivedCallsRead.key(dashboard: nil, profile: "work", pages: 25),
                          "a full-history read keeps its own")
    }
}
