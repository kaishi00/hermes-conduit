//
//  AppState+SessionCatalog.swift
//  Conduit
//
//  Reading the session catalog: deferred catalog pages, a profile's
//  sessions, archived and cron sessions, and which profile a session
//  belongs to. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Reading the session catalog

    /// Reads the older pages, or the cron rows, a chat sync left out, after it. Quiet on
    /// failure: the drawer keeps the newest page, and the read goes again
    /// once, a little later. Right after a launch the dashboard page is
    /// busy with the launch's other reads, and a page of this one that got
    /// no answer in its 12 s left the whole list waiting for the next list
    /// load, which came 45 s on (Gridania, 2026-12-16).
    func loadDeferredCatalogPages(after client: HermesClient, profile: String, dashboardID: UUID?) {
        let afterSwitch = profileSwitchFollowUpStart()
        Task { @MainActor [weak self] in
            await afterSwitch?()
            // The read this one took: when a list read started after it (a
            // pull, a showing, a sync), during it or since, that read owns
            // the list, so this doesn't go again.
            var ownRead: UInt64?
            for attempt in 0..<2 {
                if attempt > 0 {
                    do { try await Task.sleep(for: self?.deferredCatalogRetryDelay ?? .seconds(2)) } catch { return }
                }
                // A sync abandoned for another profile or dashboard leaves the
                // read to that workspace's own sync.
                guard let self, self.client === client,
                      self.activeProfile == profile,
                      self.activeDashboardID == dashboardID else { return }
                if let ownRead {
                    guard self.sessionListReadTicket == ownRead else { return }
                    self.noteConnectionStep("Chat list read again after its failed read")
                }
                let readBefore = attempt == 0 ? self.sessionListReadTicket : nil
                let listed = await self.loadSessions(
                    forceRefresh: false,
                    requiredViewportTransitionGeneration: nil,
                    reportsFailure: false,
                    yieldsToNewerReads: true,
                    joinsReadInFlight: true
                )
                guard !listed, let readBefore else { return }
                ownRead = readBefore &+ 1
            }
        }
    }


    /// The dashboard endpoint is authoritative. `session.list` is only a
    /// legacy fallback because it is backed by the gateway's current runtime
    /// database and can otherwise leak or omit profile history.
    ///
    /// A full read (not forced, every page) may join one already under way
    /// for the same catalog (`joinsReadInFlight`, CatalogReadInFlight),
    /// unless that one yields to newer reads and could end without rows.
    /// Any read of the newest page alone that may join takes the newest
    /// page already going out instead (NewestCatalogPageRead, issue 2604).
    func profileCatalog(
        using client: HermesClient,
        forceRefresh: Bool = false,
        deferringOlderPages: Bool = false,
        yieldsToNewerReads: Bool = false,
        joinsReadInFlight: Bool = false,
        cronFollowsTheChat: Bool = false,
        cronFollowsTheTap: Bool = false,
        cronWaitsAfterFailure: Bool = false
    ) async throws -> ProfileCatalogLoad {
        let isFullRead = !forceRefresh && !deferringOlderPages
        let key = CatalogReadKey(
            profile: activeProfile,
            dashboardID: activeDashboardID,
            client: ObjectIdentifier(client)
        )
        if isFullRead, joinsReadInFlight, let running = catalogReadInFlight, running.key == key {
            sessionCatalogLog.notice(
                "Chat list read joins the one under way (\(running.joinedReads + 1, privacy: .public) joined)"
            )
            return try await running.join()
        }
        // A read that yields to newer ones may end without rows, so none
        // waits on it. Any read that doesn't join also takes the one before
        // it out of the slot, so nothing joins that one any more: a read
        // asked for after a newer one started (a pull's older pages) must
        // not take an older read's answer, which after the newer commit is
        // that commit's cache.
        let leader = isFullRead && !yieldsToNewerReads ? CatalogReadInFlight(key: key) : nil
        catalogReadInFlight = leader
        do {
            let load = try await readProfileCatalog(
                using: client,
                forceRefresh: forceRefresh,
                deferringOlderPages: deferringOlderPages,
                yieldsToNewerReads: yieldsToNewerReads,
                sharesNewestPage: joinsReadInFlight,
                cronFollowsTheChat: cronFollowsTheChat,
                cronFollowsTheTap: cronFollowsTheTap,
                cronWaitsAfterFailure: cronWaitsAfterFailure
            )
            finishCatalogRead(leader, with: .success(load))
            return load
        } catch {
            finishCatalogRead(leader, with: .failure(error))
            throw error
        }
    }

    private func finishCatalogRead(_ leader: CatalogReadInFlight?, with result: Result<ProfileCatalogLoad, Error>) {
        guard let leader else { return }
        if catalogReadInFlight === leader { catalogReadInFlight = nil }
        leader.finish(result)
    }

    private func readProfileCatalog(
        using client: HermesClient,
        forceRefresh: Bool,
        deferringOlderPages: Bool,
        yieldsToNewerReads: Bool,
        sharesNewestPage: Bool,
        cronFollowsTheChat: Bool,
        cronFollowsTheTap: Bool,
        cronWaitsAfterFailure: Bool
    ) async throws -> ProfileCatalogLoad {
        catalogReadSequence &+= 1
        let readSequence = catalogReadSequence
        if let loadCatalog = chatResumeLifecycleOperations.loadCatalog {
            return ProfileCatalogLoad(
                sessions: try await loadCatalog(client, forceRefresh),
                olderPagesDeferred: deferringOlderPages && chatResumeLifecycleOperations.catalogHasOlderPages
            )
        }
        let profile = activeProfile
        // The read's commit lost to changes made meanwhile every time.
        var lostEveryCommit = false
        if let dashboardTicketBridge {
            do {
                let cacheKey = "\(profile):exclude"
                let cronKey = "\(profile):cron"
                let maximumCatalogRetries = 3
                var catalogRetryCount = 0
                while true {
                    let generation = sessionCatalogCache.mutationGeneration
                    let shouldLoadHistory = sessionCatalogCache.shouldLoadFullHistory(
                        forKey: cacheKey,
                        forceRefresh: forceRefresh
                    )
                    // Cron sessions come from a separate request (the main
                    // query excludes them). Decide now and send it alongside
                    // the live list rather than after it (#417): the two are
                    // independent, and every round trip counts on a slow link.
                    // The commit below still rejects the pair if the cache
                    // changed while either was in flight.
                    //
                    // A chat sync with a chat opening ahead of the list
                    // (`cronFollowsTheChat`) leaves a due cron read for
                    // after it, as it leaves the older pages, while cron
                    // rows are on hand to list: sent beside the chat, the
                    // 200 cron rows held its history back about a second
                    // (1.35 to 1.48 s against 0.30 to 0.68 s, Gridania
                    // 2026-12-04). A tapped notification's open waits for
                    // no cron rows, forced read or not
                    // (`cronFollowsTheTap`): they held a tap 10 to 30 s on a
                    // host with 3,965 cron chats (issue 5173). The forced
                    // read after that open asked for its chat, not for
                    // them, so it waits out a failure as an unforced one
                    // does (`cronWaitsAfterFailure`).
                    let cronPlan = SessionCatalogCache.cronReadPlan(
                        due: sessionCatalogCache.shouldLoadFullHistory(
                            forKey: cronKey,
                            forceRefresh: forceRefresh,
                            maxAge: SessionCatalogCache.cronRefreshInterval
                        ),
                        cachedRows: sessionCatalogCache.cachedSessions(forKey: cronKey)?.count,
                        followsTheChat: cronFollowsTheChat && !forceRefresh,
                        followsTheTap: cronFollowsTheTap,
                        failedLately: (!forceRefresh || cronWaitsAfterFailure)
                            && sessionCatalogCache.cronReadFailedLately(forKey: cronKey)
                    )
                    let reusesCachedCron = cronPlan.reusesCached
                    async let cronFetch: [SessionSummary]? = reusesCachedCron
                        ? nil
                        : timedCronCatalogFetch(profile: profile, cronKey: cronKey, using: dashboardTicketBridge)
                    let liveStartedAt = Date()
                    let scopedResult: DashboardSessionCatalog
                    // The read whose newest page this one holds: an earlier
                    // one when it took that read's page.
                    let rowsFrom: UInt64
                    do {
                        let listed = try await dashboardSessionPages(
                            profile: profile,
                            maximumPages: SessionCatalogCache.pageBudget(
                                fullHistoryDue: shouldLoadHistory,
                                deferringOlderPages: deferringOlderPages
                            ),
                            using: dashboardTicketBridge,
                            read: readSequence,
                            sharesNewestPage: sharesNewestPage
                        )
                        scopedResult = listed.catalog
                        rowsFrom = listed.read
                    } catch {
                        noteConnectionStep("Chat list", since: liveStartedAt, error: error)
                        throw error
                    }
                    let scoped = scopedResult.sessions.filter {
                        sessionBelongsToProfile($0, profile: profile)
                    }
                    let olderPagesDeferred = shouldLoadHistory
                        && deferringOlderPages
                        && !scopedResult.isAuthoritative
                    noteConnectionStep(
                        olderPagesDeferred
                            ? "Chat list, newest \(scoped.count) rows"
                            : "Chat list, \(scoped.count) rows",
                        since: liveStartedAt
                    )

                    let fetchedCronSessions = await cronFetch
                    // Merged with the cached rows as they stand after the
                    // cron wait, so rows another read committed meanwhile
                    // (a full read's older pages) aren't written back out.
                    let cached = sessionCatalogCache.cachedSessionsToMerge(
                        remoteSessions: scoped,
                        isAuthoritative: scopedResult.isAuthoritative,
                        forKey: cacheKey
                    ).filter {
                        sessionBelongsToProfile($0, profile: profile)
                    }
                    let merged = uniqueSessions(scoped + cached)
                    let cachedCronSessions = sessionCatalogCache.cachedSessions(forKey: cronKey)?.filter {
                        sessionBelongsToProfile($0, profile: profile)
                    }
                    let publishedCronSnapshot = self.cronSessions.filter {
                        sessionBelongsToProfile($0, profile: profile)
                    }
                    var didFetchCronSessions = false
                    let cronSessions: [SessionSummary]?
                    if reusesCachedCron, let cachedCronSessions {
                        cronSessions = cachedCronSessions
                    } else if let fetchedCronSessions {
                        cronSessions = fetchedCronSessions
                        didFetchCronSessions = true
                    } else {
                        // Keep a previous cron snapshot if one exists, but
                        // do not cache an empty result for a failed request.
                        cronSessions = nil
                    }
                    // Where this read's rows stand among the others': after
                    // the read whose newest page it holds, and among reads
                    // holding the same page, one that fetched cron goes after
                    // one that reused cached cron or got none (#2753 review).
                    let commitOrder = SessionCatalogCache.ReadOrder(
                        rowsFrom: rowsFrom,
                        freshCron: didFetchCronSessions,
                        read: readSequence
                    )

                    // A delete/archive/disconnect can run while either request
                    // is suspended. Never let this attempt overwrite the
                    // newer cache state; retry from the authoritative source.
                    guard profile == activeProfile,
                          self.dashboardTicketBridge === dashboardTicketBridge,
                          self.client === client else {
                        throw DashboardTicketBridgeError.notReady
                    }
                    // Up to 25 pages take a while: a read started meanwhile
                    // saw newer rows, so this one must not land after it.
                    if yieldsToNewerReads, readSequence != catalogReadSequence {
                        noteConnectionStep("Chat list set aside: a newer read started")
                        throw CatalogReadSuperseded()
                    }
                    // Nor does any read write over the cached rows of one
                    // that started after it and already committed: a host
                    // delete or rename that one saw would come back (issue
                    // 2293). It answers with those newer rows instead (a
                    // chat sync still picks its chat from them).
                    if sessionCatalogCache.hasNewerCommit(than: commitOrder, forKey: cacheKey) {
                        noteConnectionStep("Chat list: a newer read's rows stand")
                        return ProfileCatalogLoad(
                            sessions: sessionCatalogCache.sessions(forKey: cacheKey).filter {
                                sessionBelongsToProfile($0, profile: profile)
                            },
                            // Not proof the list is whole, a full read's
                            // included: the newer read may have listed only
                            // its newest page, so the rows already listed
                            // stay and the older pages are read after.
                            olderPagesDeferred: shouldLoadHistory,
                            cronFromCache: true
                        )
                    }

                    let combined = uniqueSessions(
                        merged + (cronSessions ?? cachedCronSessions ?? publishedCronSnapshot)
                    )
                    if !combined.isEmpty || shouldLoadHistory == false {
                        var historyMarkers: [String: Date] = [:]
                        if scopedResult.isAuthoritative && !scoped.isEmpty {
                            historyMarkers[cacheKey] = Date()
                        }
                        if didFetchCronSessions {
                            historyMarkers[cronKey] = Date()
                        }
                        var budgetWalks: [String: Date] = [:]
                        if scopedResult.reachedPageBudget {
                            // The host has more chats than the budget holds;
                            // this is true even when every row it returned
                            // was dropped (another profile's, or one with no
                            // messages), so don't keep walking for an empty
                            // result either. Its list can never be confirmed
                            // whole, so a change shouldn't walk the same 25
                            // pages again (issue 4081).
                            budgetWalks[cacheKey] = Date()
                        }
                        guard sessionCatalogCache.commit(
                            liveSessions: combined,
                            liveKey: cacheKey,
                            cronSessions: cronSessions,
                            cronKey: cronKey,
                            historyMarkers: historyMarkers,
                            budgetWalks: budgetWalks,
                            at: generation,
                            order: commitOrder
                        ) else {
                            catalogRetryCount += 1
                            noteConnectionStep("Chat list read again: the kept list changed meanwhile (\(catalogRetryCount) of \(maximumCatalogRetries))")
                            guard catalogRetryCount < maximumCatalogRetries else {
                                sessionCatalogLog.warning(
                                    "Dashboard catalog mutation retry budget exhausted for \(profile, privacy: .private(mask: .hash))."
                                )
                                lostEveryCommit = true
                                break
                            }
                            continue
                        }
                        sessionCatalogLog.notice("Dashboard catalog for \(profile, privacy: .private(mask: .hash)): \(combined.count, privacy: .public) sessions; \(self.sourceSummary(combined), privacy: .public)")
                        // Only rows fetched just now carry the host's current
                        // pin flags; cached ones may predate a change.
                        applyHostPins(scoped + (fetchedCronSessions ?? []), profile: profile, using: dashboardTicketBridge)
                        return ProfileCatalogLoad(
                            sessions: combined,
                            // A newest page that turned out to be the whole
                            // list is authoritative and already marked loaded.
                            olderPagesDeferred: olderPagesDeferred,
                            cronFromCache: true,
                            fetchedCron: didFetchCronSessions,
                            cronDeferred: cronPlan.deferred
                        )
                    } else {
                        // A walk to the budget with no rows to commit still
                        // read as far as this cache goes. Record it so the
                        // next change doesn't walk all 25 pages again for
                        // an empty result (issue 4081). The rows themselves
                        // still come from the gateway fallback below.
                        if scopedResult.reachedPageBudget {
                            sessionCatalogCache.commit(
                                liveSessions: [],
                                liveKey: cacheKey,
                                cronSessions: nil,
                                cronKey: cronKey,
                                historyMarkers: [:],
                                budgetWalks: [cacheKey: Date()],
                                at: generation,
                                order: commitOrder
                            )
                        }
                        break
                    }
                }
            } catch {
                guard profile == activeProfile,
                      self.dashboardTicketBridge === dashboardTicketBridge,
                      self.client === client else {
                    throw DashboardTicketBridgeError.notReady
                }
                // The deferred read only tops up a list the dashboard already
                // gave; the gateway's list must not replace it.
                if yieldsToNewerReads { throw error }
                // Nor does the gateway's list replace one the dashboard gave
                // this run: it holds the gateway's newest chats alone, so a
                // read that timed out on a busy host left the list a few
                // rows long, its older pinned chats gone, until the next
                // read that answered put them back (issue 4081). The rows
                // listed stay, and the failure is the read's answer, so a
                // change stays pending and is read again.
                if sessionCatalogCache.hasListed("\(profile):exclude") {
                    sessionCatalogLog.error("Dashboard history failed; keeping the list it gave: \(LogRedaction.message(error), privacy: .public)")
                    noteConnectionStep("Chat list kept: the dashboard's read failed")
                    throw error
                }
                sessionCatalogLog.error("Dashboard history failed; using gateway fallback: \(LogRedaction.message(error), privacy: .public)")
                // Keep older dashboard installations usable; the gateway is
                // still an authoritative fallback when the history endpoint is
                // unavailable.
            }
        }
        // A retry budget or an empty page can also land here. The deferred
        // read only tops up the dashboard's list, so it never takes the
        // gateway's instead.
        if yieldsToNewerReads {
            throw CatalogReadSuperseded()
        }
        // A read whose commit kept losing to changes made meanwhile fails
        // too once the dashboard has listed this profile: none of its rows
        // landed, so the change it read for stays pending and is read again.
        // An empty listing is not that: a profile whose chats all went
        // still takes the gateway's answer, as before, so a pull clears it.
        if lostEveryCommit, dashboardTicketBridge != nil, sessionCatalogCache.hasListed("\(profile):exclude") {
            noteConnectionStep("Chat list kept: the read lost to changes made meanwhile")
            throw CatalogReadSuperseded()
        }
        let fallbackStartedAt = Date()
        do {
            let listed: [SessionSummary]
            if let gatewayChatList = chatResumeLifecycleOperations.gatewayChatList {
                listed = try await gatewayChatList(client)
            } else {
                listed = try await client.sessions()
            }
            let fallbackSessions = listed.filter {
                sessionBelongsToProfile($0, profile: profile) && $0.messageCount != 0
            }
            noteConnectionStep(
                "Chat list from the gateway, \(fallbackSessions.count) rows",
                since: fallbackStartedAt
            )
            return ProfileCatalogLoad(sessions: fallbackSessions, olderPagesDeferred: false)
        } catch {
            noteConnectionStep("Chat list from the gateway", since: fallbackStartedAt, error: error)
            throw error
        }
    }

    /// The cron half of the catalog, run concurrently with the live list,
    /// already scoped to `profile`. A failure is nil, never an empty list: the
    /// caller keeps the previous cron snapshot rather than caching "no cron
    /// runs".
    ///
    /// Both requests share one dashboard page, so they share its fate: a
    /// request that stalls the page fails the other one too, and the live list
    /// then takes the gateway fallback. They start together with the same
    /// deadline, so a cron stall can only catch a live request that is about
    /// to time out anyway.
    private func timedCronCatalogFetch(
        profile: String,
        cronKey: String,
        using bridge: DashboardTicketBridge
    ) async -> [SessionSummary]? {
        let startedAt = Date()
        do {
            let sessions = try await dashboardCronSessions(profile: profile, using: bridge).filter {
                sessionBelongsToProfile($0, profile: profile)
            }
            if dashboardTicketBridge === bridge { sessionCatalogCache.noteCronRead(forKey: cronKey, failed: false) }
            noteConnectionStep("Cron runs, \(sessions.count) rows", since: startedAt)
            return sessions
        } catch {
            // Cancelled because the live list failed (leaving the scope
            // cancels this child) or the whole sync was abandoned. That is
            // not a cron failure, so the timeline doesn't list it as one.
            if !(error is CancellationError) && !Task.isCancelled {
                if dashboardTicketBridge === bridge { sessionCatalogCache.noteCronRead(forKey: cronKey, failed: true) }
                noteConnectionStep("Cron runs", since: startedAt, error: error)
            }
            return nil
        }
    }

    /// A profile-scoped request may still return rows from another profile on
    /// older dashboards. Never let an explicitly tagged foreign session enter
    /// this profile's catalog or become selectable through its socket.
    func sessionBelongsToProfile(_ session: SessionSummary, profile: String) -> Bool {
        guard let owner = session.profile,
              !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        return profilesMatch(owner, profile)
    }

    func profilesMatch(_ lhs: String, _ rhs: String) -> Bool {
        Self.profilesMatch(lhs, rhs)
    }

    nonisolated static func profilesMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// The live list's pages and the archived calls beside them, and the
    /// catalog read whose requests they came from. The newest page alone
    /// may come from one already going out (`sharesNewestPage`,
    /// NewestCatalogPageRead), and is otherwise sent for others to take.
    private func dashboardSessionPages(
        profile: String,
        maximumPages: Int,
        using bridge: DashboardTicketBridge,
        read: UInt64,
        sharesNewestPage: Bool
    ) async throws -> (catalog: DashboardSessionCatalog, read: UInt64) {
        let dashboardID = activeDashboardID
        guard maximumPages == 1 else {
            let catalog = try await dashboardSessions(
                profile: profile, dashboardID: dashboardID, maximumPages: maximumPages, using: bridge
            )
            return (catalog, read)
        }
        let key = NewestCatalogPageRead.Key(profile: profile, dashboardID: dashboardID, bridge: ObjectIdentifier(bridge))
        let fence = startupReadFence(for: bridge, chatList: true)
        if sharesNewestPage, let running = newestCatalogPageRead, running.serves(key, fence: fence) {
            sessionCatalogLog.notice(
                "Chat list's newest page: takes the one going out (\(running.waitingReads + 1, privacy: .public) waiting)"
            )
            return (try await running.answer(), running.read)
        }
        let sent = NewestCatalogPageRead(key: key, fence: fence, read: read)
        newestCatalogPageRead = sent
        sent.start({ [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.dashboardSessions(
                profile: profile, dashboardID: dashboardID, maximumPages: 1, using: bridge
            )
        }, ended: { [weak self, weak sent] in
            if let self, let sent, self.newestCatalogPageRead === sent { self.newestCatalogPageRead = nil }
        })
        return (try await sent.answer(), read)
    }

    private func dashboardSessions(
        profile: String,
        dashboardID: UUID?,
        maximumPages: Int,
        using bridge: DashboardTicketBridge
    ) async throws -> DashboardSessionCatalog {
        var sessions: [SessionSummary] = []
        var isAuthoritative = false
        var reachedPageBudget = false
        // Sent alongside the live list: the plugin archives a standalone
        // call when it ends, which Conduit still lists with its calls. The
        // archived pages read last time serve again (issue 2357) while
        // they're under 5 minutes old, no call was tagged since, and the
        // live list holds as many chats as then: a call archived meanwhile
        // leaves it, so its total moves and they're read again.
        let callsKey = ArchivedCallsRead.key(dashboard: dashboardID, profile: profile, pages: maximumPages)
        let tagCount = voiceSessionTagsByKey[voiceHistoryKey(profile: profile)]?.count ?? 0
        let kept = archivedCallsReads[callsKey].flatMap {
            $0.servesAgain(tags: tagCount, now: Date()) ? $0 : nil
        }
        let archivedRead: Task<[SessionSummary]?, Never>? = kept != nil ? nil : Task { [weak self] in
            await self?.archivedVoiceCallSessions(profile: profile, maximumPages: maximumPages, using: bridge)
        }
        defer { archivedRead?.cancel() }
        var liveTotal: Int?

        for page in 0..<maximumPages {
            let offset = page * 200
            let response = try await startupReads.read(
                profileSessionsPath(profile, offset: offset),
                through: bridge,
                fence: startupReadFence(for: bridge, chatList: true)
            )
            let batch = response["sessions"] as? [Any] ?? []
            let normalizedBatch = await dashboardOwnedSessions(batch, profile: profile)
            sessions += normalizedBatch

            let rawHasMore = response["has_more"] ?? response["hasMore"]
            let explicitHasMore = rawHasMore.map { booleanValue($0) }
            let nextOffset = Self.integerValue(response["next_offset"] ?? response["nextOffset"])
            let total = Self.integerValue(response["total"])
            if page == 0 { liveTotal = total }
            let hasExplicitTerminalSignal = explicitHasMore == false
                || (nextOffset.map { $0 <= offset } ?? false)
                || (total.map { offset + batch.count >= $0 } ?? false)
            let hasMore = !hasExplicitTerminalSignal && (
                explicitHasMore == true
                    || (nextOffset ?? 0) > offset
                    || (total.map { offset + batch.count < $0 } ?? false)
                    || batch.count == 200
            )
            // In the timeline: a whole read that can't say it reached the
            // end is read whole again on the next return, so what the last
            // page said is kept with it.
            func noteEndNotConfirmed() {
                guard maximumPages > 1 else { return }
                let said = [
                    total.map { "total \($0)" },
                    explicitHasMore.map { "has_more \($0)" },
                    nextOffset.map { "next_offset \($0)" }
                ].compactMap { $0 }.joined(separator: ", ")
                noteConnectionStep(
                    "Chat list's end not confirmed: page \(page + 1) had \(batch.count) rows at \(offset)"
                        + (said.isEmpty ? ", and named no end" : " (\(said))")
                )
            }
            if batch.isEmpty {
                // An empty page is the end only when it's a listing that
                // follows this walk's own rows and whose total, if it names
                // one, stops short of the page after it: the dashboard
                // counts rows its list then leaves out, so a list of 400
                // says 402 and its third page has none. Anything else is
                // not proof that the full catalog was read: preserve older
                // rows and retry a complete load later instead of evicting
                // the cached suffix.
                isAuthoritative = Self.emptyPageEndsTheChatList(
                    isListing: response["sessions"] is [Any],
                    rowsBefore: sessions.count,
                    offset: offset,
                    hasMore: explicitHasMore,
                    nextOffset: nextOffset,
                    total: total
                )
                if !isAuthoritative { noteEndNotConfirmed() }
                break
            }
            if !hasMore {
                isAuthoritative = hasExplicitTerminalSignal && !normalizedBatch.isEmpty
                if !isAuthoritative { noteEndNotConfirmed() }
                break
            }
            // The last page allowed, with more still to come. Only a walk
            // of all the pages reports this: a one-page newest read ends at
            // its own last page by design.
            if page == maximumPages - 1 {
                reachedPageBudget = maximumPages > 1
                noteEndNotConfirmed()
            }
        }

        // A failed read keeps the call rows the list showed before, so the
        // live list's authority doesn't hang on this one.
        let tags = voiceSessionTagsByKey[voiceHistoryKey(profile: profile)] ?? [:]
        let listedIDs = Set(sessions.map(\.id))
        var archivedCalls: [SessionSummary]?
        if let kept, let liveTotal, kept.liveTotal == liveTotal {
            archivedCalls = kept.calls
        } else {
            if let archivedRead {
                archivedCalls = await archivedRead.value
            } else {
                // Kept, but the live list moved (or says no total): read now.
                archivedCalls = await archivedVoiceCallSessions(profile: profile, maximumPages: maximumPages, using: bridge)
            }
            if let archivedCalls, let liveTotal {
                archivedCallsReads[callsKey] = ArchivedCallsRead(
                    calls: archivedCalls, liveTotal: liveTotal, tags: tagCount, readAt: Date()
                )
            } else {
                archivedCallsReads[callsKey] = nil
            }
        }
        let calls = archivedCalls ?? (self.sessions + self.cronSessions).filter {
            var archived = $0
            archived.isArchived = true
            return Self.isArchivedVoiceChat(archived, tags: tags) && sessionBelongsToProfile($0, profile: profile)
                && !listedIDs.contains($0.id)  // used since: the live read has it fresh
        }
        return DashboardSessionCatalog(
            sessions: V2FilterSelection.mergedByRecency(sessions, calls),
            isAuthoritative: isAuthoritative,
            reachedPageBudget: reachedPageBudget
        )
    }

    /// Whether a page with no rows, at `offset` in a walk that listed
    /// `rowsBefore` rows ahead of it, is the chat list's end. The dashboard's
    /// `total` counts rows its list leaves out, so a walk can reach a page
    /// the total promised rows on and find none: with the total short of the
    /// page after it (or none named) and no next page named, the list ended
    /// on the page before. Until this, such a list was never read whole in
    /// the cache's eyes, and every return walked all of it again.
    nonisolated static func emptyPageEndsTheChatList(
        isListing: Bool,
        rowsBefore: Int,
        offset: Int,
        hasMore: Bool?,
        nextOffset: Int?,
        total: Int?,
        pageSize: Int = 200
    ) -> Bool {
        guard isListing, offset > 0, rowsBefore > 0, hasMore != true else { return false }
        if let nextOffset, nextOffset > offset { return false }
        if hasMore == false { return true }
        if let total, total >= offset + pageSize { return false }
        return true
    }

    /// What a saved call row ends with: the plugin ends the rows it writes.
    nonisolated static let voiceCallEndReason = "conduit_voice"

    /// A call row, a chat a Classic voice call started, or a voice job's
    /// chat, archived by the plugin when the call ended or once Hermes
    /// answered the job (#1124): Hermes Desktop's list leaves it out,
    /// Conduit keeps listing it with its calls. One the user archived, or
    /// one used since, isn't one.
    nonisolated static func isArchivedVoiceChat(_ session: SessionSummary, tags: [String: VoiceSessionTag]) -> Bool {
        guard session.isArchived, session.isAutoArchived == true else { return false }
        if session.endReason == voiceCallEndReason { return true }
        let ids = [session.id, session.storedSessionId].compactMap { $0 } + session.alternateIds
        return ids.contains { id in tags[id].map { $0.kind == .classic || $0.kind == .job } ?? false }
    }

    /// The archived pages' voice chats, as deep as the live list reads,
    /// listed as unarchived. Nil when a read failed or wasn't a listing.
    private func archivedVoiceCallSessions(
        profile: String,
        maximumPages: Int,
        using bridge: DashboardTicketBridge
    ) async -> [SessionSummary]? {
        var calls: [SessionSummary] = []
        let tags = voiceSessionTagsByKey[voiceHistoryKey(profile: profile)] ?? [:]
        do {
            for page in 0..<maximumPages {
                let response = try await bridge.requestJSON(path: archivedSessionsPath(profile, offset: page * 200))
                guard let batch = response["sessions"] as? [Any] else { return nil }
                calls += await dashboardOwnedSessions(batch, profile: profile)
                    .filter { Self.isArchivedVoiceChat($0, tags: tags) }
                    .map { session in
                        var listed = session
                        listed.isArchived = false
                        return listed
                    }
                let offset = page * 200
                let nextOffset = Self.integerValue(response["next_offset"] ?? response["nextOffset"])
                let total = Self.integerValue(response["total"])
                let done = (nextOffset.map { $0 <= offset } ?? false) || (total.map { offset + batch.count >= $0 } ?? false)
                let hasMore = !done && (booleanValue(response["has_more"] ?? response["hasMore"]) || batch.count == 200)
                if !hasMore || batch.isEmpty { break }
            }
        } catch {
            return nil
        }
        return calls
    }

    func dashboardArchivedSessions(
        profile: String,
        using bridge: DashboardTicketBridge
    ) async throws -> [SessionSummary] {
        var sessions: [SessionSummary] = []
        let tags = voiceSessionTagsByKey[voiceHistoryKey(profile: profile)] ?? [:]
        for page in 0..<SessionCatalogCache.maximumHistoryPages {
            let offset = page * 200
            let response = try await bridge.requestJSON(path: archivedSessionsPath(profile, offset: offset))
            let batch = response["sessions"] as? [Any] ?? []
            // Archived calls are listed with the chats instead.
            sessions += await dashboardOwnedSessions(batch, profile: profile)
                .filter { !Self.isArchivedVoiceChat($0, tags: tags) }

            let nextOffset = Self.integerValue(response["next_offset"] ?? response["nextOffset"])
            let total = Self.integerValue(response["total"])
            let hasMore = booleanValue(response["has_more"] ?? response["hasMore"])
                || (nextOffset ?? 0) > offset
                || (total.map { offset + batch.count < $0 } ?? false)
                || batch.count == 200
            if !hasMore || batch.isEmpty { break }
        }
        return sessions
    }

    /// How many chats the read ahead of the list asks for on Jump to latest
    /// activity: enough to pass a few bot chats, workstreams or Pulse's.
    static let newestChatsReadLimit = 20

    /// The profile's newest chats, read beside the chat list on Jump to
    /// latest activity so its pick needn't wait for the whole page
    /// (`latestChatBeforeList`). Not cached or published: the list does that.
    func newestChatsBeforeList(profile: String, dashboardID: UUID?, using client: HermesClient) async throws -> [SessionSummary] {
        if let loadNewestChats = chatResumeLifecycleOperations.loadNewestChats {
            return try await loadNewestChats(client)
        }
        guard let bridge = bridgeForSync(dashboardID: dashboardID, client: client) else {
            throw DashboardTicketBridgeError.notReady
        }
        let response = try await bridge.requestJSON(path: profileSessionsPath(profile, limit: Self.newestChatsReadLimit))
        let batch = response["sessions"] as? [Any] ?? []
        return await dashboardOwnedSessions(batch, profile: profile)
            .filter { sessionBelongsToProfile($0, profile: profile) }
    }

    /// The sync's own dashboard's bridge, or nil once a switch has put in
    /// another dashboard or client: that bridge is another host's.
    func bridgeForSync(dashboardID: UUID?, client: HermesClient) -> DashboardTicketBridge? {
        guard activeDashboardID == dashboardID, self.client === client else { return nil }
        return dashboardTicketBridge
    }

    func profileSessionsPath(_ profile: String, offset: Int = 0, limit: Int = 200) -> String {
        DashboardPath.withExplicitProfile(
            "/api/profiles/sessions?limit=\(limit)&offset=\(offset)&min_messages=1&archived=exclude&order=recent&exclude_sources=\(SessionSource.chatListExcludedSources)",
            profile: profile
        )
    }

    private func archivedSessionsPath(_ profile: String, offset: Int = 0) -> String {
        DashboardPath.withExplicitProfile(
            "/api/profiles/sessions?limit=200&offset=\(offset)&min_messages=1&archived=only&order=recent&exclude_sources=\(SessionSource.chatListExcludedSources)",
            profile: profile
        )
    }

    /// Fetch cron sessions separately. The main profileSessionsPath excludes
    /// cron (and Kanban workers), so cron sessions never appear in the normal
    /// dashboard query. This dedicated path uses source=cron to populate
    /// the cron tab in the sidebar.
    private func dashboardCronSessions(
        profile: String,
        using bridge: DashboardTicketBridge
    ) async throws -> [SessionSummary] {
        let response = try await bridge.requestJSON(path: cronSessionsPath(profile, offset: 0))
        let batch = response["sessions"] as? [Any] ?? []
        return await dashboardOwnedSessions(batch, profile: profile)
    }

    /// The official profile-session endpoint always tags every row with its
    /// owning profile. Do not substitute the requested profile here: doing so
    /// can relabel a foreign or malformed aggregate row and leak it into the
    /// selected workspace. The socket fallback remains profile-scoped and may
    /// still supply its known client profile to the normalizer.
    ///
    /// A page is up to 200 rows, and converting it took up to 26 ms on main
    /// at launch, while the Chats list was scrolling: it runs off the main
    /// actor, in order, like large socket frames (`decodeInBackground`).
    private func dashboardOwnedSessions(_ batch: [Any], profile: String) async -> [SessionSummary] {
        await Self.convertDashboardPage(batch, profile: profile)
    }

    /// Nonisolated and async: runs on the generic executor, off main.
    nonisolated private static func convertDashboardPage(_ batch: [Any], profile: String) async -> [SessionSummary] {
        dashboardOwnedSessions(batch, profile: profile)
    }

    nonisolated static func dashboardOwnedSessions(_ batch: [Any], profile: String) -> [SessionSummary] {
        MessageNormalizer.normalizeSessions(
            AnyCodable.from(["sessions": batch]),
            profile: nil
        ).filter { session in
            guard let owner = session.profile else { return false }
            // Hermes Desktop's sidebar uses min_messages=1. Keep the explicit
            // client-side guard as well for older servers that ignore the
            // query parameter; malformed empty shadow rows must not leak into
            // a profile's visible catalog.
            return profilesMatch(owner, profile) && session.messageCount != 0
        }
    }

    func cronSessionsPath(_ profile: String, offset: Int = 0, limit: Int = 200) -> String {
        DashboardPath.withExplicitProfile(
            "/api/profiles/sessions?limit=\(limit)&offset=\(offset)&min_messages=1&archived=exclude&order=recent&source=cron",
            profile: profile
        )
    }

    /// Hermes Desktop requests only persisted sessions with at least one
    /// message, but keeps a first turn visible while it is still in flight and
    /// the database row has not caught up yet. Retain only that live row; idle
    /// zero-message drafts and malformed profile shadows stay hidden.
    func activeTurnCatalogSession() -> SessionSummary? {
        guard turnState.isRunning, let activeSessionId else { return nil }
        return (sessions + cronSessions).first { session in
            sessionBelongsToProfile(session, profile: activeProfile)
                && (session.id == activeSessionId || session.alternateIds.contains(activeSessionId))
        }
    }

    /// The cron rows a list read shows for `profile`. A read through the
    /// catalog cache shows the cache's, which hold the best-ranked read's (a
    /// read that fetched cron outranks one on the same newest page that
    /// reused cached cron, #2759), plus the rows the list keeps whatever the
    /// host says (`kept`: the running chat, a new chat awaiting its row).
    /// Any other read (the gateway's list) shows its own.
    func cronRowsToList(
        _ loaded: [SessionSummary],
        keeping kept: [SessionSummary],
        profile: String,
        fromCache: Bool
    ) -> [SessionSummary] {
        guard fromCache, sessionCatalogLoaderOverride == nil,
              let cached = sessionCatalogCache.cachedSessions(forKey: "\(profile):cron") else { return loaded }
        return uniqueSessions(
            kept.filter { $0.source == .cron }
                + cached.filter { sessionBelongsToProfile($0, profile: profile) }
        )
    }

    /// A list read that lost its listing to a newer one may still have
    /// fetched the newer cron rows: a later chat sync that took its newest
    /// page reused cached cron, or got none. Its rows reach the cache
    /// (ReadOrder), and from there the list (#2759 review). Only a read
    /// that fetched cron relists, and only over a listing that took its
    /// cron rows from the cache too: the gateway's fills none (issue 2763).
    func relistCachedCron(after load: ProfileCatalogLoad, profile: String) {
        guard load.fetchedCron, sessionListListedCronFromCache else { return }
        let kept = activeTurnCatalogSession().map { [$0] } ?? []
        let listed = cronRowsToList(cronSessions, keeping: kept, profile: profile, fromCache: true)
        guard listed != cronSessions else { return }
        chatListCatalogGeneration &+= 1
        catalogChangeSignal.noteListChanged(at: chatSyncNow())
        cronSessions = listed
    }

    /// The rows a list read records in the identity index: its own
    /// non-cron rows, and the cron rows it lists, less those kept here
    /// whatever the host says and not in what it read (issue 2763).
    static func identityRows(
        listedSessions: [SessionSummary],
        listedCron: [SessionSummary],
        kept: [SessionSummary],
        read: [SessionSummary]
    ) -> [SessionSummary] {
        let readIDs = Set(read.map(\.id))
        let keptIDs = Set(kept.filter { $0.source == .cron && !readIDs.contains($0.id) }.map(\.id))
        return listedSessions.filter { $0.source != .cron }
            + listedCron.filter { !keptIDs.contains($0.id) }
    }

    func uniqueSessions(_ values: [SessionSummary]) -> [SessionSummary] {
        var seen = Set<String>()
        return values.filter { session in
            // All's own identity, so a row tagged "Default" and one tagged
            // "default" are one chat: two rows with one id draw as one row
            // in the list (issue 4081).
            seen.insert(AllProfilesChats.rowIdentity(session, fallback: activeProfile)).inserted
        }
    }

    private func sourceSummary(_ values: [SessionSummary]) -> String {
        Dictionary(grouping: values, by: \.source)
            .map { "\($0.key.rawValue)=\($0.value.count)" }
            .sorted()
            .joined(separator: ", ")
    }
}

/// The archived pages' calls as last read for a profile (issue 2357), with
/// what they were read under: the live list's total, and how many calls
/// were tagged.
struct ArchivedCallsRead {
    let calls: [SessionSummary]
    let liveTotal: Int
    let tags: Int
    let readAt: Date

    /// How long a read serves the catalog reads after it.
    static let lifetime: TimeInterval = SessionCatalogCache.cronRefreshInterval

    static func key(dashboard: UUID?, profile: String, pages: Int) -> String {
        "\(dashboard?.uuidString ?? "-")|\(profile.lowercased())|\(pages)"
    }

    /// Whether this read may serve again, before the live list's total is
    /// compared.
    func servesAgain(tags: Int, now: Date) -> Bool {
        self.tags == tags && now.timeIntervalSince(readAt) < Self.lifetime && now >= readAt
    }
}
