//
//  AppState+WorkstreamReadAhead.swift
//  Conduit
//
//  The workstreams the bar over a bot's composer names are one tap away,
//  and a workstream is mostly opened for the first time: the bot started
//  it, and nothing of it is on the phone. So while the bar or the Work list
//  shows, the newest page of each is read once and kept as the chat's saved
//  copy, which its open draws at once while Hermes resumes it (Eric
//  2026-12-25: "loading workstreams for the first time can take a few
//  seconds").
//
//  Reads ahead wait for the chat on screen and go one at a time, so they
//  never hold up a chat someone opened, and none are made in Low Data Mode
//  or Low Power Mode. The page goes through the plugin's history page, so
//  the open's own read of it sends only what changed since.
//

import Foundation

/// Which workstreams were read ahead this run, and as of when.
struct WorkstreamReadAhead {
    /// How many of a bot's workstreams are read ahead: what waits on the
    /// user, what runs, then the last finished, in the bar's order.
    static let count = 4
    /// Work under way changes all the time, and its open draws an older
    /// page until Hermes' own is in: it's read again only this often. A read
    /// that brought no rows waits as long.
    static let interval: TimeInterval = 300
    /// A copy is dated by this phone and the work by its host, whose clock
    /// can trail: one saved this soon after the work's end may miss it.
    static let clockSlack: TimeInterval = 120

    struct Read: Equatable {
        /// What of the work was read: its `updatedAt` then, or when the copy
        /// already on the phone was saved.
        let asOf: Date
        let at: Date
        /// False for a read that failed or found no messages yet.
        let hasRows: Bool
        /// When its copy was last looked for (`looksForCopy`).
        var lookedAt: Date?
    }

    private(set) var reads: [String: Read] = [:]
    private var reading: Set<String> = []
    /// The saved chats' removals (`OfflineChatCacheStore.removals`) the
    /// reads are as of.
    private var removals: Int?

    /// One pass for each bot at a time: the bar and the Work list both ask.
    mutating func begin(_ scope: String) -> Bool { reading.insert(scope).inserted }
    mutating func end(_ scope: String) { reading.remove(scope) }

    /// Copies were removed since the reads (a chat deleted, Delete Saved
    /// Chats, a sign-out): which ones isn't known here, so each workstream
    /// is looked at again.
    mutating func forgetReads(unless removals: Int) {
        guard self.removals != removals else { return }
        self.removals = removals
        reads.removeAll()
    }

    /// Whether the copy noted for `key` may have made room for newer chats'
    /// since (`OfflineChatCacheStore` keeps the last ones, by count and
    /// size), so its file is worth looking for now. Once per `interval` after
    /// its read: big copies pushing each other out aren't read in turns.
    mutating func looksForCopy(_ key: String, now: Date) -> Bool {
        guard let read = reads[key], read.hasRows,
              now.timeIntervalSince(max(read.at, read.lookedAt ?? read.at)) >= Self.interval else { return false }
        reads[key]?.lookedAt = now
        return true
    }

    /// Its copy is gone: it's read again like one never read.
    mutating func forget(_ key: String) { reads[key] = nil }

    mutating func note(_ key: String, asOf: Date, now: Date, hasRows: Bool = true) {
        reads[key] = Read(asOf: asOf, at: now, hasRows: hasRows)
    }

    /// Whether `item` changed since what was read of it. Work that ended is
    /// due at once: its result is what gets opened next.
    func isDue(_ item: BotWorkItem, key: String, now: Date) -> Bool {
        guard let read = reads[key] else { return true }
        let waited = now.timeIntervalSince(read.at) >= Self.interval
        guard read.asOf != item.updatedAt else { return waited && !read.hasRows }
        return waited || !BotWorkBarList.isGoing(item)
    }

    /// Whether a copy saved at `savedAt` has all of `item`'s work.
    static func hasAll(savedAt: Date, of item: BotWorkItem) -> Bool {
        savedAt >= item.updatedAt.addingTimeInterval(clockSlack)
    }
}

extension AppState {
    /// Reads ahead the workstreams of `profile`'s bot that its bar names, on
    /// the dashboard its work is on (another combined one's, when given).
    /// Cancelled with the view that asked, it reads no further one.
    func readWorkstreamsAhead(profile: String, in farDashboardID: UUID? = nil) async {
        await runOnWorkDashboard(farDashboardID) { [self] in
            await readListedWorkstreamsAhead(profile: profile, farDashboardID: farDashboardID)
        }
    }

    private func readListedWorkstreamsAhead(profile named: String, farDashboardID: UUID?) async {
        // Without the plugin's history page an old host could answer with
        // the whole chat, which is no read to make ahead.
        guard let dashboardID = activeDashboardID, notifierPlugin.reports(HistoryPage.capability),
              let work = botWork.snapshot(named), work.isOn else { return }
        // The profile the chat opens on, which its copy is kept under.
        let profile = notificationProfileID(named) ?? named
        let scope = "\(dashboardID.uuidString)|\(profile)"
        guard workstreamReadAhead.begin(scope) else { return }
        defer { workstreamReadAhead.end(scope) }
        let bridge = dashboardTicketBridge
        workstreamReadAhead.forgetReads(unless: offlineChatCache.removals)
        for item in BotWorkBarList.items(work.items).prefix(WorkstreamReadAhead.count) {
            let key = "\(scope)|\(item.sessionID)"
            if workstreamReadAhead.looksForCopy(key, now: Date()),
               !offlineChatCache.hasTranscript(item.sessionID, dashboardID: dashboardID, profile: profile) {
                workstreamReadAhead.forget(key)
            }
            guard workstreamReadAhead.isDue(item, key: key, now: Date()) else { continue }
            await waitForChatOnScreenToSettle()
            let conditions = deviceConditions()
            guard !Task.isCancelled, isConnected, isSceneActive, !conditions.lowDataMode, !conditions.lowPowerMode,
                  activeDashboardID == dashboardID, dashboardTicketBridge === bridge else { return }
            // The one open, or followed since it was left, has its rows.
            guard !isOnScreen(workstream: item.sessionID, profile: named, in: farDashboardID),
                  !backgroundChats.contains(where: {
                      $0.dashboardID == dashboardID && $0.profile == profile && $0.answers(to: item.sessionID)
                  }) else { continue }
            let removals = offlineChatCache.removals
            // In memory from here too, so the tap reads no file.
            let kept = await withCheckedContinuation { (answer: CheckedContinuation<Date?, Never>) in
                offlineChatCache.readTranscript(item.sessionID, dashboardID: dashboardID, profile: profile) {
                    answer.resume(returning: $0?.savedAt)
                }
            }
            // Deleted while its copy was looked for: the page would leave its
            // rows on the phone again.
            guard offlineChatCache.removals == removals else { return }
            // One from an earlier run, or from its last open. Work that
            // changed since a read of this run is read again.
            if let kept, workstreamReadAhead.reads[key] == nil {
                let hasAll = WorkstreamReadAhead.hasAll(savedAt: kept, of: item)
                // Noted as what it is, so one that misses the latest of work
                // under way is read again once it's old enough.
                workstreamReadAhead.note(key, asOf: hasAll ? item.updatedAt : kept, now: kept)
                guard workstreamReadAhead.isDue(item, key: key, now: Date()) else { continue }
            }
            let askedAt = Date()
            let outcome = await persistedTranscriptOutcome(
                sessionId: item.sessionID, profile: profile, using: bridge, readsAhead: true
            )
            // Another sign-in, or the saved chats deleted meanwhile: these
            // rows went too.
            guard activeDashboardID == dashboardID, dashboardTicketBridge === bridge,
                  offlineChatCache.removals == removals else { return }
            guard case .hydrated(let page) = outcome,
                  transcriptMatchesSession(page, requestedSessionId: item.sessionID, resumedSessionId: item.sessionID),
                  !OfflineChatCacheStore.keptRows(of: page.messages).isEmpty else {
                // Cancelled mid-read, it wasn't the host that didn't answer.
                guard !Task.isCancelled else { return }
                workstreamReadAhead.note(key, asOf: item.updatedAt, now: Date(), hasRows: false)
                continue
            }
            // Its own scope's list stays as it is: the one on screen can be
            // another profile's. Opened and left while it was read, its copy
            // is the newer one.
            offlineChatCache.record(
                dashboardID: dashboardID,
                profile: profile,
                sessionID: item.sessionID,
                title: item.shownTitle,
                messages: page.messages,
                sessions: [],
                becomesLastOpened: false,
                isWorkstream: true,
                keepingCopySavedSince: askedAt
            )
            workstreamReadAhead.note(key, asOf: item.updatedAt, now: Date())
        }
    }
}
