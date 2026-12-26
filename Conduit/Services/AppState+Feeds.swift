//
//  AppState+Feeds.swift
//  Conduit
//
//  Inbox feeds (FeedsClient, plugin 0.258+): the streams the user's own
//  scripts and services post reports to, read from every store the app
//  reads (the profile in use, All's other profiles, each bot's and every
//  other combined dashboard's), so the Inbox lists them with their own
//  unread counts and its button wears a dot for them too.
//

import Foundation

extension AppState {
    /// Whether the host's notifier plugin keeps Inbox feeds.
    var supportsFeeds: Bool {
        notifierPlugin.reports(FeedsClient.capability)
    }

    /// The stores the Inbox reads, as Live Pages' list does: the profile in
    /// use, All's other profiles when All is on, each bot's profile, then
    /// every other combined dashboard whose plugin keeps feeds, profile by
    /// profile through its kept connection. Two hosts' feeds of the same
    /// name stay two rows, each labeled with its host.
    var feedSources: [FeedSource] {
        var sources: [FeedSource] = []
        if supportsFeeds {
            var listed = [activeProfile]
            if isAllProfilesChatsOn {
                listed += allProfilesIncluded.filter { !Self.profilesMatch($0, activeProfile) }
            }
            sources += listed.map { profile in
                FeedSource(profile: profile,
                           label: Self.profilesMatch(profile, activeProfile) ? nil : profileDisplayName(profile))
            }
            for bot in botRoster where !listed.contains(where: { Self.profilesMatch($0, bot.name) }) {
                sources.append(FeedSource(profile: bot.name, label: bot.displayLabel))
            }
        }
        for dashboard in otherCombinedArtifactDashboards
        where runtime(for: dashboard.id)?.notifierPlugin.reports(FeedsClient.capability) == true {
            for profile in dashboard.profiles {
                let label = profile == "default" ? dashboard.name : "\(dashboard.name) · \(profile)"
                sources.append(FeedSource(profile: profile, label: label, dashboardID: dashboard.id))
            }
        }
        return sources
    }

    /// Whether any store the Inbox reads keeps feeds.
    var offersFeeds: Bool {
        supportsFeeds || !feedSources.isEmpty
    }

    /// The Inbox's button and tab wear a dot for unread scheduled-job runs
    /// and for the unread feed reports each feed's Inbox dot setting lets in.
    var inboxHasUnread: Bool {
        inboxUnreadTotal > 0
    }

    /// What the button's label counts: what lights its dot.
    var inboxUnreadTotal: Int {
        inboxUnreadCount + feedsDotCount
    }

    /// Nothing unread at all, a feed's reports that don't light the dot included.
    var isInboxCaughtUp: Bool {
        inboxUnreadCount + feedsUnreadCount == 0
    }

    /// Whether every store of the Inbox's feeds has been read, so a count of
    /// none means none: not while a dashboard hasn't said yet whether it
    /// keeps feeds, nor while a store's first read is out or failed. A
    /// dashboard without feeds has none to wait for.
    var inboxFeedsAreKnown: Bool {
        guard notifierPlugin.state != .unknown,
              !otherCombinedArtifactDashboards.contains(where: { runtime(for: $0.id)?.notifierPlugin.state == .unknown })
        else { return false }
        return feedStoresRead.isSuperset(of: feedSources)
    }

    /// Places' "All caught up": the scheduled jobs and every feed were read,
    /// and none of them has anything unread.
    var showsInboxCaughtUp: Bool {
        inboxLoaded && inboxFeedsAreKnown && isInboxCaughtUp
    }

    /// A store's feeds: the dashboard on screen's, or another combined
    /// dashboard's through its kept connection, while it has one.
    func feedsClient(for source: FeedSource) -> FeedsClient {
        let visit = dashboardSwitchGeneration
        return FeedsClient(profile: source.profile) { [weak self] path, method, body in
            // A request a switch outdated would read or change another
            // dashboard's feed of the same id.
            guard let self, visit == self.dashboardSwitchGeneration else { throw DashboardTicketBridgeError.notReady }
            let bridge: DashboardTicketBridge?
            if let id = source.dashboardID {
                bridge = id != self.activeDashboardID ? self.keptDashboardRuntimes[id]?.bridge : nil
            } else {
                bridge = self.dashboardTicketBridge
            }
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            let answer = try await bridge.requestJSON(path: path, method: method, body: body,
                                                      timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
            // Reports marked, a feed muted or gone, here or on another
            // combined dashboard it reads: the Inbox widget reads its
            // unread ones again.
            if method != "GET" { self.reloadInboxWidget() }
            return answer
        }
    }

    /// A report's store on the dashboard it was read from: the one on
    /// screen's own connection while it's still that one, else that
    /// dashboard's kept connection (none: its requests fail, never reaching
    /// the dashboard on screen).
    func feedsClient(for row: FeedReportRow) -> FeedsClient {
        let dashboard = row.dashboard ?? row.source.dashboardID
        guard let dashboard else { return feedsClient(for: row.source) }
        // Its dashboard is the one on screen now: its own connection.
        guard dashboard != activeDashboardID else {
            return feedsClient(for: FeedSource(profile: row.source.profile, label: row.source.label))
        }
        return feedsClient(for: FeedSource(profile: row.source.profile, label: row.source.label, dashboardID: dashboard))
    }

    /// A live call's feeds tool, while any store the Inbox reads keeps feeds.
    var feedsVoiceTools: [VoiceHostTool] {
        offersFeeds ? [FeedsVoiceTool.tool] : []
    }

    /// One call of the feeds tool over the Inbox's stores. A report read
    /// aloud is marked read in its store, and every list showing it follows.
    func callFeedsVoiceTool(_ arguments: [String: Any]) async -> [String: String] {
        let visit = dashboardSwitchGeneration
        return await FeedsVoiceTool.run(arguments, sources: feedSources, dashboard: activeDashboardID,
                                        stillCurrent: { [weak self] in self?.dashboardSwitchGeneration == visit },
                                        client: feedsClient(for:)) { [weak self] row in
            guard let self else { return false }
            do {
                try await self.feedsClient(for: row).mark([row.report.id], read: true)
            } catch {
                return false
            }
            var read = row
            read.report.read = true
            NotificationCenter.default.post(name: .conduitFeedReportRead, object: read, userInfo: ["read": true])
            Task { await self.refreshFeeds() }
            return true
        }
    }

    /// Leaving a dashboard (a switch, a sign-out): its feeds, their count
    /// and a report open from it go with it.
    func resetFeedsForDashboardLeave() {
        presentedFeedReport = nil
        FeedsVoiceTool.listed = [:]
        feedsList.leave()
    }

    /// The dashboard's own address, for the address a feed's senders post to.
    func feedDashboardURL(for source: FeedSource) -> String? {
        let id = source.dashboardID ?? activeDashboardID
        return savedDashboardRegistry.dashboards.first { $0.id == id }?.normalizedURL
    }

    /// Asks each dashboard the Inbox reads that hasn't said yet whether it
    /// keeps feeds: until it does, its feeds aren't read and Places can't
    /// say "All caught up". One that answered isn't asked again. `here`: the
    /// dashboard on screen too, whose own connect asks it first.
    func askFeedHosts(here: Bool) async {
        if here, isConnected, notifierPlugin.state == .unknown { await refreshNotifierPluginStatusOnce() }
        for dashboard in otherCombinedArtifactDashboards {
            guard !Task.isCancelled else { return }
            _ = await askKeptPluginReport(dashboard.id)
        }
    }

    /// Reads every store's feeds again (the Inbox, its reader's poll, a
    /// report's push while Conduit is open, a report marked).
    func refreshFeeds() async {
        let sources = feedSources
        syncInboxWidgetSources()
        guard !sources.isEmpty else {
            feedsList.reset()
            return
        }
        await feedsList.reload(sources, on: activeDashboardID, client: feedsClient(for:))
    }

    /// A tapped `feed.report` push: its report opens over the screen, from
    /// its dashboard's store (switching to it first, as a chat's tap does).
    func openFeedReport(_ target: FeedReportTarget) async -> FeedReportOpening {
        let ownership = NotificationDashboardOwnership.resolve(
            targetDashboardID: target.dashboardID,
            hasMalformedDashboardID: target.hasMalformedDashboardID,
            activeDashboardID: activeDashboardID,
            savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id),
            targetGatewayID: target.relayGatewayID,
            activeDashboardGatewayIDs: activeDashboardRelayGatewayIDs
        )
        if case .failClosed(let failure) = ownership {
            switch failure {
            case .unrecognizedDashboard:
                errorMessage = AppLocalization.string("This notification belongs to a dashboard this device doesn't recognize. Add that dashboard again to continue.")
            case .unscopedPush:
                errorMessage = AppLocalization.string("This notification predates multi-dashboard pairing. Update the notifier on the sending gateway and pair it again to continue.")
            }
            return .failed
        }
        // A call's screen comes first, and a switch could end the call: it
        // opens when the call ends, as a room invite does.
        guard !isVoiceCallInProgress else {
            showCallRefusal(AppLocalization.string("This report opens when the call ends."))
            return .afterCall
        }
        // Another combined dashboard kept connected: its report opens in
        // place, read through that connection, as a Pulse card's does.
        if case .switchFirst(let dashboardID) = ownership, isInCombinedGroup(dashboardID),
           isInCombinedGroup(activeDashboardID), keptDashboardRuntimes[dashboardID]?.client.isConnected == true {
            let onScreen = activeDashboardID
            do {
                guard let row = try await readPulseFeedReport(target, on: dashboardID) else { return .retry }
                guard !Task.isCancelled else { return .waiting }
                guard activeDashboardID == onScreen else { return .retry }
                guard !isVoiceCallInProgress else {
                    showCallRefusal(AppLocalization.string("This report opens when the call ends."))
                    return .afterCall
                }
                presentedFeedReport = row
                return .opened
            } catch {
                guard !Task.isCancelled else { return .waiting }
                guard activeDashboardID == onScreen else { return .retry }
                errorMessage = AppLocalization.string("Couldn't open the report: \(FeedsListModel.describe(error))")
                return .failed
            }
        }
        if case .switchFirst(let dashboardID) = ownership {
            // Asked again as the switch's own job starts: a call that came up
            // in between switches nothing and waits too.
            // A call that ends before this goes on still kept the switch
            // from running: the tap waits (and tries again), not "Could not connect".
            var refusedForCall = false
            await switchDashboard(to: dashboardID, stillWanted: { [weak self] in
                guard self?.isVoiceCallInProgress != true else {
                    refusedForCall = true
                    return false
                }
                return true
            })
            if activeDashboardID != dashboardID, refusedForCall || isVoiceCallInProgress {
                showCallRefusal(AppLocalization.string("This report opens when the call ends."))
                return .afterCall
            }
            guard activeDashboardID == dashboardID, !showLogin else {
                errorMessage = AppLocalization.string("Could not connect to that dashboard to open this notification.")
                return .failed
            }
        }
        guard isConnected, notifierPlugin.state != .unknown else { return .waiting }
        let dashboard = activeDashboardID
        let source = FeedSource(profile: target.profile,
                                label: Self.profilesMatch(target.profile, activeProfile) ? nil : profileDisplayName(target.profile))
        do {
            let report = try await feedsClient(for: source).report(target.reportID)
            // A newer tap took over meanwhile: it opens instead.
            guard !Task.isCancelled else { return .waiting }
            guard activeDashboardID == dashboard else { return .retry }
            // A call that started while it was read comes first too.
            guard !isVoiceCallInProgress else {
                showCallRefusal(AppLocalization.string("This report opens when the call ends."))
                return .afterCall
            }
            presentedFeedReport = FeedReportRow(source: source, report: report, dashboard: dashboard)
            return .opened
        } catch {
            guard !Task.isCancelled else { return .waiting }
            guard activeDashboardID == dashboard else { return .retry }
            errorMessage = AppLocalization.string("Couldn't open the report: \(FeedsListModel.describe(error))")
            return .failed
        }
    }

    /// A Pulse card's report (plugin 0.260.0), read from ``dashboard``, the
    /// one whose Pulse showed the card when it was tapped: through its kept
    /// connection when that's another combined dashboard, so nothing
    /// switches. nil once that connection was let go (the page has moved to
    /// the dashboard on screen's cards by then). The page presents it, so a
    /// slow read that a later tap, another dashboard or leaving the page outdated shows
    /// nothing; opening it marks it read, and Pulse puts the card away.
    func readPulseFeedReport(_ target: FeedReportTarget, on dashboard: UUID?) async throws -> FeedReportRow? {
        let far = dashboard != activeDashboardID ? dashboard : nil
        if let far, keptDashboardRuntimes[far] == nil { return nil }
        let label: String? = if let far {
            savedDashboardRegistry.dashboards.first { $0.id == far }.map { dashboard in
                let name = dashboard.label.trimmingCharacters(in: .whitespacesAndNewlines)
                return target.profile == "default" ? name : "\(name) · \(target.profile)"
            }
        } else {
            Self.profilesMatch(target.profile, activeProfile) ? nil : profileDisplayName(target.profile)
        }
        let source = FeedSource(profile: target.profile, label: label, dashboardID: far)
        let report = try await feedsClient(for: source).report(target.reportID)
        return FeedReportRow(source: source, report: report, dashboard: dashboard)
    }

    /// Ask Hermes about a report: a new chat in the report's profile (on
    /// its dashboard), the report's words in the composer for the user to
    /// add to and send. Hermes can read the feed itself (conduit_feeds).
    /// The report stays open until the chat has its words; false when no
    /// chat started (a call refused the switch, or the chat couldn't start,
    /// each saying so).
    @discardableResult
    func askHermes(about row: FeedReportRow) async -> Bool {
        if let id = row.dashboard ?? row.source.dashboardID, id != activeDashboardID {
            guard !refusesCombinedSwitchDuringCall(to: id) else { return false }
            await switchDashboard(to: id)
            guard activeDashboardID == id else { return false }
        }
        if !Self.profilesMatch(row.source.profile, activeProfile) {
            let refusal = AppLocalization.string("End the call to open a chat in another profile.")
            guard !isCallEndingProfileSwitch else {
                showSessionMutationNotice(refusal)
                return false
            }
            guard await switchProfile(to: row.source.profile, reusing: nil, refusingCallsWith: refusal),
                  Self.profilesMatch(row.source.profile, activeProfile) else { return false }
        }
        guard canStartNewChatNow, !isStartingNewChat, !showsPendingNewChat,
              let created = await createNewSessionMarkingStart(), activeSessionId == created else {
            showSessionMutationNotice(AppLocalization.string("Couldn't start a new chat. Check your connection and try again."))
            return false
        }
        presentedFeedReport = nil
        dismissSidebarDrawer()
        prefillComposer(Self.feedReportPrompt(row.report))
        return true
    }

    /// The words Ask Hermes puts in the composer: which feed, the report as
    /// its sender wrote it (title, severity, who filed it when that's Hermes,
    /// body, links), and an ask.
    static func feedReportPrompt(_ report: FeedReport) -> String {
        var lines = [AppLocalization.string("About this report from my \(report.feedName) feed:"), ""]
        lines.append("\(report.title) (\(report.severity.title))")
        if let filedBy = report.filedBy { lines.append(filedBy) }
        let body = report.shownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            lines.append("")
            lines.append(String(body.prefix(4000)))
        }
        for link in report.links {
            lines.append(link.title == link.url.absoluteString ? link.url.absoluteString : "\(link.title): \(link.url.absoluteString)")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}

/// How a tapped report's open went, for its retry loop in ConduitApp.
enum FeedReportOpening: Equatable {
    case opened
    /// Hermes isn't connected yet: the connection tries again.
    case waiting
    /// A call is up: it opens when the call ends.
    case afterCall
    /// The dashboard changed while the report was read.
    case retry
    case failed
}
