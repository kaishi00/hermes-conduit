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
    /// that failed waits as long.
    static let interval: TimeInterval = 300

    struct Read: Equatable {
        /// The work's `updatedAt` it was read at; nil when the read failed.
        let updatedAt: Date?
        let at: Date
    }

    private(set) var reads: [String: Read] = [:]
    private var reading: Set<String> = []

    /// One pass for each bot at a time: the bar and the Work list both ask.
    mutating func begin(_ scope: String) -> Bool { reading.insert(scope).inserted }
    mutating func end(_ scope: String) { reading.remove(scope) }

    mutating func note(_ key: String, updatedAt: Date?, now: Date) {
        reads[key] = Read(updatedAt: updatedAt, at: now)
    }

    /// Whether `item` changed since it was last looked at. Work that ended
    /// is due at once: its result is what gets opened next.
    func isDue(_ item: BotWorkItem, key: String, now: Date) -> Bool {
        guard let read = reads[key] else { return true }
        let waited = now.timeIntervalSince(read.at) >= Self.interval
        guard let updatedAt = read.updatedAt else { return waited }
        guard updatedAt != item.updatedAt else { return false }
        return waited || !BotWorkBarList.isGoing(item)
    }

    /// Whether a copy kept at `savedAt` is still good for `item`.
    static func isCurrent(savedAt: Date, for item: BotWorkItem, now: Date) -> Bool {
        savedAt >= item.updatedAt || (BotWorkBarList.isGoing(item) && now.timeIntervalSince(savedAt) < interval)
    }
}

extension AppState {
    /// Reads ahead the workstreams of `profile`'s bot that its bar names, on
    /// the dashboard its work is on (another combined one's, when given).
    func readWorkstreamsAhead(profile: String, in farDashboardID: UUID? = nil) async {
        await runOnWorkDashboard(farDashboardID) { [self] in
            await readListedWorkstreamsAhead(profile: profile, farDashboardID: farDashboardID)
        }
    }

    private func readListedWorkstreamsAhead(profile named: String, farDashboardID: UUID?) async {
        // Without the plugin's history page an old host could answer with
        // the whole chat, which is no read to make ahead.
        guard let dashboardID = activeDashboardID, notifierPlugin.reports(HistoryPage.capability),
              let listed = botWork.snapshot(named)?.items else { return }
        // The profile the chat opens on, which its copy is kept under.
        let profile = notificationProfileID(named) ?? named
        let scope = "\(dashboardID.uuidString)|\(profile)"
        guard workstreamReadAhead.begin(scope) else { return }
        defer { workstreamReadAhead.end(scope) }
        let bridge = dashboardTicketBridge
        for item in BotWorkBarList.items(listed).prefix(WorkstreamReadAhead.count) {
            let key = "\(scope)|\(item.sessionID)"
            guard workstreamReadAhead.isDue(item, key: key, now: Date()) else { continue }
            await waitForChatOnScreenToSettle()
            let conditions = deviceConditions()
            guard isConnected, isSceneActive, !conditions.lowDataMode, !conditions.lowPowerMode,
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
            if let kept, WorkstreamReadAhead.isCurrent(savedAt: kept, for: item, now: Date()) {
                workstreamReadAhead.note(key, updatedAt: item.updatedAt, now: Date())
                continue
            }
            let outcome = await persistedTranscriptOutcome(
                sessionId: item.sessionID, profile: profile, using: bridge, readsAhead: true
            )
            // Another sign-in, or the saved chats deleted meanwhile: these
            // rows went too.
            guard activeDashboardID == dashboardID, dashboardTicketBridge === bridge,
                  offlineChatCache.removals == removals else { return }
            guard case .hydrated(let page) = outcome,
                  transcriptMatchesSession(page, requestedSessionId: item.sessionID, resumedSessionId: item.sessionID) else {
                workstreamReadAhead.note(key, updatedAt: nil, now: Date())
                continue
            }
            // Its own scope's list stays as it is: the one on screen can be
            // another profile's.
            offlineChatCache.record(
                dashboardID: dashboardID,
                profile: profile,
                sessionID: item.sessionID,
                title: item.shownTitle,
                messages: page.messages,
                sessions: [],
                becomesLastOpened: false
            )
            workstreamReadAhead.note(key, updatedAt: item.updatedAt, now: Date())
        }
    }
}
