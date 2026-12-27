//
//  AppState+CombinedDashboards.swift
//  Conduit
//
//  The combined group (multi-instance stage 3): dashboards switched on under
//  Settings > Saved Dashboards > Combine Dashboards. A combined dashboard
//  left while connected keeps its socket and bridge, so a switch back takes
//  them up again: no new ticket, no new socket, and what it showed shows
//  again at once while the usual sync reads it anew.
//

import Combine
import Foundation

/// A combined dashboard's live connection, kept while another dashboard is
/// on screen. Its events go to its own lists (`handleKeptDashboardEvent`),
/// never the dashboard showing; the sync on taking it up brings its chat
/// current.
@MainActor
struct KeptDashboardRuntime {
    let client: HermesClient
    let bridge: DashboardTicketBridge
    let connection: HermesConnection
    let keptAt: Date
    /// The dashboard's own runtime while it's kept (`runtime(for:)`): its
    /// connection, and, switched away from, what it showed (its bots, chat
    /// list, group rooms, live status, Pulse marks, plugin status, read
    /// state), which a switch back shows at once, before its sync reads
    /// them again.
    let runtime: DashboardRuntime

    /// `runtime`: what it showed, for one switched away from. `readLedger`:
    /// the saved read ledger a runtime that never showed (one signed in
    /// quietly) starts from, its dashboard's own: its chats, opened in
    /// place, save their read state under that dashboard (issue 3768).
    init(client: HermesClient, bridge: DashboardTicketBridge, connection: HermesConnection, keptAt: Date,
         runtime: DashboardRuntime? = nil, readLedger: ChatReadLedger? = nil) {
        self.client = client
        self.bridge = bridge
        self.connection = connection
        self.keptAt = keptAt
        let runtime = runtime ?? DashboardRuntime()
        runtime.connection = connection
        runtime.client = client
        runtime.dashboardTicketBridge = bridge
        runtime.isConnected = true
        runtime.isConnecting = false
        runtime.activeProfile = client.profile ?? "default"
        if let readLedger { runtime.chatReadState = ChatReadState(ledger: readLedger) }
        self.runtime = runtime
    }

    /// What it showed when it was switched away from; nil for one signed in
    /// quietly, which never showed.
    var lists: DashboardRuntime? { runtime.keptListsProfile == nil ? nil : runtime }
}

/// What another combined dashboard's plugin said it serves, as read through
/// one kept connection (`bridge`). Its version and running state are kept
/// with its capabilities: a kept runtime that takes this report in place of
/// a read of its own would otherwise read as a plugin with no version,
/// which every version-gated feature counts as too old (issue 3209).
struct KeptPluginReport {
    let bridge: ObjectIdentifier
    let capabilities: Set<String>
    var version: String?
    var runtime: NotifierPluginStatus.Runtime?

    init(bridge: ObjectIdentifier, capabilities: Set<String>, version: String? = nil,
         runtime: NotifierPluginStatus.Runtime? = nil) {
        self.bridge = bridge
        self.capabilities = capabilities
        self.version = version
        self.runtime = runtime
    }

    /// The report in a plugin status route's answer; nil when it doesn't
    /// say what the plugin serves.
    init?(bridge: ObjectIdentifier, response: [String: Any]) {
        guard case .reported(let version, let capabilities) = NotifierPluginStatus.state(from: response) else { return nil }
        self.init(bridge: bridge, capabilities: capabilities, version: version,
                  runtime: NotifierPluginStatus.runtime(from: response))
    }
}

/// Why a combined dashboard beside the one on screen isn't connected.
enum CombinedDashboardTrouble: Equatable {
    /// Its last quiet sign-in failed on the way (the network, the server):
    /// it's tried again while Conduit is on screen.
    case down
    /// It has nothing to sign in with quietly, or its sign-in was refused:
    /// it waits for a tap.
    case signInNeeded
}

/// What the Saved Dashboards row and the dashboard menu say of a combined
/// dashboard other than the one on screen (stage 3c).
enum CombinedDashboardStatus: Equatable {
    case live
    case connecting
    case down
    case signInNeeded

    /// The row's and the menu's words for it.
    var label: String {
        switch self {
        case .live: return AppLocalization.string("Connected in the background")
        case .connecting: return AppLocalization.string("Connecting…")
        case .down: return AppLocalization.string("Can't connect. Trying again.", table: .connection)
        case .signInNeeded: return AppLocalization.string("Sign In required", table: .connection)
        }
    }
}

/// A down combined dashboard's retries in a row, and the one waiting.
struct CombinedDashboardRetry {
    var attempt: Int
    var task: Task<Void, Never>?
}

/// How a quiet sign-in ended.
enum CombinedSignInOutcome {
    case connected
    /// Not wanted any more (signed out, moved, Conduit left): nothing to say.
    case dropped
    case failed(CombinedDashboardTrouble)
}

extension AppState {
    /// Live dashboards at once in the group, the one on screen included
    /// (stage 0's cap). Past it, the one kept longest is let go.
    static let combinedLiveDashboardCap = 4

    /// A live dashboard's runtime: the one on screen's, or a kept one's,
    /// which the surfaces that act on another dashboard read and act on
    /// (no-switch stage 2). Nil for one that isn't connected here, or none.
    func runtime(for dashboardID: UUID?) -> DashboardRuntime? {
        guard let dashboardID else { return nil }
        guard dashboardID != dashboardIDOnScreen else { return runtimeOnScreen }
        return keptDashboardRuntimes[dashboardID]?.runtime
    }

    /// The dashboard a runtime is: the one on screen's, or a kept one's.
    func dashboardID(of runtime: DashboardRuntime) -> UUID? {
        if runtime === runtimeOnScreen { return dashboardIDOnScreen }
        return keptDashboardRuntimes.first { $0.value.runtime === runtime }?.key
    }

    /// Runs `body` on another dashboard's runtime: AppState's forwarders
    /// read and write `runtime` meanwhile, `activeDashboardID` is its
    /// dashboard, and what reacts on screen (their side effects) stays off
    /// unless it's the one on screen. This one is synchronous;
    /// `actAcrossAwaits(onRuntime:_:)` holds the scope across awaits. A Task
    /// made inside carries the scope on (the reducer's deferred publishes).
    func act<T>(onRuntime runtime: DashboardRuntime, _ body: () throws -> T) rethrows -> T {
        let previous = (runtimeInScope, dashboardIDInScope)
        let id = dashboardID(of: runtime)
        runtimeInScope = runtime
        dashboardIDInScope = id
        defer { (runtimeInScope, dashboardIDInScope) = previous }
        let scoped: DashboardRuntime? = runtime === runtimeOnScreen ? nil : runtime
        return try RuntimeScope.$runtime.withValue(scoped) {
            try RuntimeScope.$dashboardID.withValue(scoped == nil ? nil : id) { try body() }
        }
    }

    /// Runs async `body` on another dashboard's runtime, as the synchronous
    /// one does, across its awaits: the scope is the task's
    /// (`RuntimeScope`), so the main actor's other work meanwhile keeps
    /// acting on the screen's, and a Task made inside (a room's polls)
    /// carries it on. The runtime on screen runs `body` unscoped.
    /// (A name of its own: an async context would pick an async overload
    /// for a synchronous scope too.)
    func actAcrossAwaits<T>(onRuntime runtime: DashboardRuntime, _ body: () async throws -> T) async rethrows -> T {
        // A synchronous scope can't be open across an await, so none is.
        guard runtime !== runtimeOnScreen else {
            return try await RuntimeScope.$runtime.withValue(nil) {
                try await RuntimeScope.$dashboardID.withValue(nil) { try await body() }
            }
        }
        let id = dashboardID(of: runtime)
        return try await RuntimeScope.$runtime.withValue(runtime) {
            try await RuntimeScope.$dashboardID.withValue(id) { try await body() }
        }
    }

    /// Publishes another dashboard's runtime's changes as AppState's while
    /// a surface shows it (a far group chat's screen reads it), since only
    /// the one on screen's publish otherwise. Nil, or the one on screen's,
    /// stops it for that surface.
    func republishRuntime(_ runtime: DashboardRuntime?, for surface: String) {
        guard let runtime, runtime !== runtimeOnScreen else {
            surfaceRuntimeChanges[surface] = nil
            return
        }
        guard surfaceRuntimeChanges[surface]?.runtime != ObjectIdentifier(runtime) else { return }
        let changes = runtime.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        surfaceRuntimeChanges[surface] = (ObjectIdentifier(runtime), changes)
    }

    /// Whether this dashboard is in the combined group.
    func isInCombinedGroup(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return savedDashboardRegistry.combinedGroupIDs.contains(id)
    }

    /// Switches a dashboard in or out of the group. Leaving it, or a group
    /// that falls to one, lets the kept connections go.
    func setDashboardCombined(_ id: UUID, _ combined: Bool) {
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }),
              savedDashboardRegistry.dashboards[index].isCombined != combined else { return }
        var registry = savedDashboardRegistry
        registry.dashboards[index].combined = combined ? true : nil
        commitDashboardRegistry(registry)
        letGoKeptRuntimesOutsideTheGroup()
        // Turned on: the group signs in now, not first on the next connect
        // or a switch to it (Eric, 2026-11-16).
        if combined { Task { @MainActor [weak self] in await self?.signInCombinedGroupNow() } }
    }

    /// The person just turned combine on: each dashboard of the group
    /// whose saved password waits on Face ID this launch hasn't had asks
    /// for it now, once, rather than waiting for a switch to it, and the
    /// group signs in beside the one on screen. One with nothing saved
    /// still waits for a tap, and says so.
    func signInCombinedGroupNow() async {
        for dashboard in savedDashboardRegistry.dashboards
        where isInCombinedGroup(dashboard.id) && dashboard.id != activeDashboardID
            && keptDashboardRuntimes[dashboard.id] == nil
            && KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboard.id) == nil
            && !combinedDashboardPasswordSignsInQuietly(dashboard.id) {
            // Nothing saved behind Face ID: that one waits for a tap, the
            // rest still ask. One behind Face ID asks though a saved
            // session could sign it in: the person is there, and the
            // password signs in where a stale session wouldn't.
            guard savedSignInCredentials(dashboardID: dashboard.id)?.requiresFaceID == true else { continue }
            // Cancelled, or no Face ID to be had: the rest wait for a tap.
            guard await unlockCombinedDashboardWithFaceID(dashboard.id) else { break }
        }
        connectOtherCombinedDashboards()
    }

    /// A dashboard left the group, was removed, or the group fell to one:
    /// every kept connection no longer in it goes.
    func letGoKeptRuntimesOutsideTheGroup() {
        let group = savedDashboardRegistry.combinedGroupIDs
        for keptID in Array(keptDashboardRuntimes.keys) where !group.contains(keptID) {
            endLiveCallLosingItsDashboard(keptID)
            dropKeptDashboardRuntime(keptID)
        }
        // Lists that stood through a drop go with the group too.
        for id in Set(combinedDashboardChats.keys).union(combinedDashboardBots.keys).union(combinedDashboardPulse.keys)
            .union(combinedDashboardRooms.keys).union(combinedDashboardGroupsAvailable.keys)
            .union(combinedDashboardNameReads.keys)
            .union(combinedDashboardPluginCapabilities.keys)
        where !group.contains(id) {
            forgetCombinedDashboardLists(id)
        }
        pruneCombinedBotsHomeOrder()
        pruneCombinedPinnedChatOrder()
        // Nor its plugin's row on Settings > Conduit plugin, or an update followed there.
        for id in Array(otherDashboardPlugins.keys) where !group.contains(id) {
            stopFollowingOtherDashboardPluginUpdate(id)
            otherDashboardPlugins.removeValue(forKey: id)
        }
        // Nor is anything said of it, or tried again.
        for id in Set(combinedDashboardTrouble.keys).union(combinedDashboardRetries.keys) where !group.contains(id) {
            clearCombinedDashboardTrouble(id)
        }
        // Nor does the Inbox widget read it any more (CodeRabbit on #4844).
        act(onRuntime: runtimeOnScreen) { syncInboxWidgetSources() }
    }

    /// Before a switch retires the connection: a combined dashboard that is
    /// connected keeps its client and bridge instead of closing them. The
    /// retirement then finds neither and closes nothing.
    /// `roster`: the outgoing dashboard's bots as it showed them, taken
    /// before the switch's preparation clears Bot Mode's state; `work`
    /// their work by lowercased name, and `pluginReport` what its
    /// plugin serves (with its version), taken then too.
    func keepOutgoingDashboardRuntimeIfCombined(
        _ outgoingID: UUID?, switchingTo targetID: UUID, roster: [BotProfile],
        profiles: [String] = [], chats: [SessionSummary] = [], cronIDs: Set<String> = [],
        work: [String: BotWorkSnapshot] = [:], pluginReport: NotifierPluginStatus? = nil,
        glows: [String: ProfileGlowRGB]? = nil, lists: DashboardRuntime? = nil
    ) {
        guard let outgoingID, outgoingID != targetID,
              isInCombinedGroup(outgoingID),
              // An edited address not yet taken up: this connection is to
              // the old one.
              savedDashboardRegistry.dashboard(with: outgoingID)?.pendingURL == nil,
              let client, keptClientIsOpen(client),
              let bridge = dashboardTicketBridge,
              let connection else { return }
        dropKeptDashboardRuntime(outgoingID)
        keep(KeptDashboardRuntime(
            client: client,
            bridge: bridge,
            connection: connection,
            keptAt: Date(),
            runtime: lists
        ), for: outgoingID)
        // Its bots stay on Bots Home from the switch on, read off the
        // roster it had, so the grid never loses them waiting for a read.
        seedCombinedDashboardBots(outgoingID, from: roster, client: client, glows: glows)
        // Their pills too, from the work it read (and what its plugin
        // serves, so the next read needs no second ask). With none read on
        // this visit, what was seeded before it goes: a pill from before the
        // visit (a wait answered meanwhile) never shows until the next read.
        if !work.isEmpty {
            combinedDashboardBotWork[outgoingID] = work
        } else if combinedDashboardBotWork[outgoingID] != nil {
            combinedDashboardBotWork.removeValue(forKey: outgoingID)
        }
        if let pluginReport, case .reported(let version, let capabilities) = pluginReport.state {
            combinedDashboardPluginCapabilities[outgoingID] = KeptPluginReport(
                bridge: ObjectIdentifier(bridge), capabilities: capabilities, version: version, runtime: pluginReport.runtime
            )
        }
        // Its profiles stay on Chats' strip too, from the list it had, and
        // its chats are read for All at once rather than on the next poll
        // (Eric, 2026-11-16, who saw the strip lose them after a switch).
        // Marked as read long ago, so the next pass still asks its Hermes
        // for the list (one made or deleted there meanwhile shows).
        if !profiles.isEmpty {
            keptDashboardProfiles[outgoingID] = (ObjectIdentifier(bridge), profiles, .distantPast)
        }
        // An entry even with no chats listed, so its profiles outlast the
        // kept connection dropping; one not listed yet keeps the chats it
        // had (#2644 review).
        if !chats.isEmpty || !profiles.isEmpty || !cronIDs.isEmpty {
            // Its Private guests' chats stay out, as they do from every read of it.
            let hidden = guestPrivateSessions[outgoingID] ?? []
            let rows = chats.isEmpty
                ? (combinedDashboardChats[outgoingID]?.sessions ?? [])
                : chats.filter { !GuestsClient.isPrivate($0, in: hidden) }.map { row in
                    var row = row
                    row.combinedDashboardID = outgoingID
                    return row
                }
            // Marked as read long ago, so the next pass reads them anew;
            // a read started before now can't overwrite them.
            // A seed with cron ids alone keeps the profiles it had (#2800 review).
            let seededProfiles = !profiles.isEmpty ? profiles
                : chats.isEmpty ? (combinedDashboardChats[outgoingID]?.profiles ?? [])
                : Array(Set(chats.compactMap(\.profile))).sorted()
            combinedDashboardChats[outgoingID] = CombinedDashboardChats(
                bridge: ObjectIdentifier(bridge),
                profiles: seededProfiles,
                sessions: rows,
                at: .distantPast,
                seededAt: Date(),
                // Its cron runs' ids, the evidence it gave as the dashboard
                // on screen (issue 2761). Only its profile on screen's, so
                // the next read still reads every profile's (#2800 review).
                cronIDs: cronIDs.isEmpty ? (combinedDashboardChats[outgoingID]?.cronIDs ?? []) : cronIDs,
                cronAt: cronIDs.isEmpty ? combinedDashboardChats[outgoingID]?.cronAt : nil,
                // A profile the seed holds no rows for wasn't read as empty
                // (with All off the list on screen shows one profile's): a
                // failed read keeps what the widgets stored for it (#3117 review).
                unreadProfiles: Set(seededProfiles.filter { profile in
                    !rows.contains { Self.profilesMatch($0.profile ?? "default", profile) }
                })
            )
        }
        self.client = nil
        dashboardTicketBridge = nil
        // The one on screen counts too, and the target, if kept, is about
        // to be taken up rather than let go: it leaves the kept set itself.
        let allowed = Self.combinedLiveDashboardCap - 1 + (keptDashboardRuntimes[targetID] == nil ? 0 : 1)
        while keptDashboardRuntimes.count > allowed,
              let oldest = keptDashboardRuntimes
                // Never the one a live call or active system PiP card goes on through.
                .filter({ $0.key != targetID && !liveCallHolds(dashboard: $0.key) && !floatingPiPCardHolds(dashboard: $0.key) && !farChatReadHolds(dashboard: $0.key) })
                .min(by: { $0.value.keptAt < $1.value.keptAt })?.key {
            dropKeptDashboardRuntime(oldest)
        }
    }

    /// Puts a connection in the kept set. Its socket dropping lets it go at
    /// once, so the row and the next switch never count on a dead one;
    /// taking it up points its events back at the screen.
    func keep(_ kept: KeptDashboardRuntime, for id: UUID) {
        keptDashboardRuntimes[id] = kept
        resumeContextUploadsPaused(on: id)
        // A live call going on through this dashboard (signed in again
        // quietly after its socket dropped): the client names the call's
        // profile for its sessions, as a reconnect's does.
        // Its plugin report too, which a quiet sign-in's fresh runtime
        // hasn't read: the call's host tools ask it (location reads).
        if liveCallHolds(dashboard: id) {
            // A call still starting has no sessions to name yet.
            if isLiveCallUp { keepCallSessionsOnTheirProfile(voiceCallProfile, for: kept.client) }
            if kept.runtime.notifierPlugin.state == .unknown { readKeptPluginReport(kept, for: id) }
        }
        // Which plugin versions to install, chosen while it was out of
        // reach: its report's read tells it (keepPluginReport).
        else if dashboardsUntoldPluginChannel.contains(id) { readKeptPluginReport(kept, for: id) }
        kept.client.onDisconnected = { [weak self, weak client = kept.client] in
            Task { @MainActor in
                guard let self, let client,
                      self.keptDashboardRuntimes[id]?.client === client else { return }
                // Its chat on screen is saved as it stands, as the screen's
                // own dashboard's is when its socket goes.
                if self.farChatDashboardID == id { self.flushPendingPresentationCache() }
                if self.activeRoomSurface?.dashboardID == id { self.keepOpenRoomOnPhone() }
                // A call still starting on it has nothing to go on through.
                self.endLiveCallStartLosingItsDashboard(id)
                self.dropKeptDashboardRuntime(id, keepingLists: true)
                // Dropped on its own (the network, the server restarting):
                // down, and tried again while Conduit is on screen.
                self.noteCombinedDashboardFailed(id, .down)
            }
        }
        // Its own events reach its own lists, not the screen's (taking it
        // up points them back at the screen, `attachClientEvents`).
        kept.client.onEvent = { [weak self, weak client = kept.client] event in
            guard let self, let client else { return }
            self.handleKeptDashboardEvent(event, from: id, client: client)
        }
        // The chat open in place from this dashboard is the one on screen:
        // its slow requests are listed in Last connection like the screen's
        // own. A kept dashboard with no chat on screen lists none.
        kept.client.onRequestAnswered = { [weak self] method, sentAt, error in
            guard let self, self.farChatDashboardID == id else { return }
            self.noteRequestInTimeline(method, sentAt: sentAt, error: error)
        }
        kept.runtime.botWork.onWorkChanged = { [weak self] in self?.searchedWorkChanged() }
        kept.runtime.botWork.onRefusalGone = { [weak self] in self?.forgetSaidError($0) }
        kept.runtime.botWork.onWorkstreamsChanged = { [weak self] in
            guard let self, self.farChatDashboardID == id else { return }
            self.objectWillChange.send()
        }
        clearCombinedDashboardTrouble(id)
    }

    /// Reads what a kept dashboard's plugin serves into its own runtime,
    /// with none of the screen's follow-on syncs. A failed read, or one
    /// that finds the connection let go or replaced, keeps nothing.
    func readKeptPluginReport(_ kept: KeptDashboardRuntime, for id: UUID) {
        Task { @MainActor [weak self] in
            guard let self, let response = try? await self.readKeptPluginReport(kept.bridge, of: id),
                  self.keptDashboardRuntimes[id]?.bridge === kept.bridge else { return }
            self.keepPluginReport(response, of: kept, for: id)
        }
    }

    /// Takes a kept dashboard's plugin status as read: on its runtime, and
    /// cached for its bridge with its Hermes' name. `ifUnknown`: only while
    /// the runtime still knows nothing (a read that waited for one, where
    /// the refresh on every keep may have answered first); the refresh
    /// itself writes what it read.
    func keepPluginReport(_ response: [String: Any], of kept: KeptDashboardRuntime, for id: UUID, ifUnknown: Bool = false) {
        let state = NotifierPluginStatus.state(from: response)
        guard state != .unknown else { return }
        if ifUnknown, kept.runtime.notifierPlugin.state != .unknown { return }
        let before = kept.runtime.notifierPlugin
        kept.runtime.notifierPlugin.state = state
        kept.runtime.notifierPlugin.runtime = NotifierPluginStatus.runtime(from: response)
        if let report = KeptPluginReport(bridge: ObjectIdentifier(kept.bridge), response: response) {
            combinedDashboardPluginCapabilities[id] = report
            noteDashboardHermesName(id, NotifierPluginStatus.hermesName(from: response),
                                    hermesID: NotifierPluginStatus.hermesID(from: response))
        }
        // The far chat is drawn from this runtime, and the Artifacts page
        // reads every contributing dashboard's plugin too (its Videos and
        // Audios chips), so an answer that changes what it serves publishes
        // wherever it's set, not only for the chat on screen.
        if farChatDashboardID == id || kept.runtime.notifierPlugin != before { objectWillChange.send() }
        Task { await turnOnManagedWork(on: kept.runtime.notifierPlugin, bridge: kept.bridge, dashboard: id) }
        // Its plugin may now report call-ended: send a hold released while
        // this kept dashboard was away (#5060's leftovers).
        flushPendingVoiceCallLefts(for: id)
        // Which versions to install, chosen here while it was away.
        let told = pluginChannelTells[id]
        Task {
            guard pluginChannelTells[id] == told else { return }
            await syncOtherDashboardPluginChannel(id, report: response)
        }
    }

    /// Ensures a kept runtime knows what its plugin serves (from the report
    /// cached for the same bridge, or by reading it). The cached report
    /// carries the plugin's version and running state, so what's gated on a
    /// version (the location voice tool, spoken answers by id) reads as it
    /// does after a read of its own (issue 3209).
    func ensureKeptPluginReport(for id: UUID) {
        guard let kept = keptDashboardRuntimes[id], case .unknown = kept.runtime.notifierPlugin.state else { return }
        if let known = combinedDashboardPluginCapabilities[id],
           known.bridge == ObjectIdentifier(kept.bridge) {
            let before = kept.runtime.notifierPlugin
            kept.runtime.notifierPlugin.state = .reported(version: known.version, capabilities: known.capabilities)
            kept.runtime.notifierPlugin.runtime = known.runtime
            flushPendingVoiceCallLefts(for: id)
            if farChatDashboardID == id || kept.runtime.notifierPlugin != before { objectWillChange.send() }
        } else {
            readKeptPluginReport(kept, for: id)
        }
    }

    /// A kept dashboard's event (no-switch slice 5c). A chat made, renamed
    /// or deleted on its Hermes reads its chats for the Chats list now, not
    /// on the minute's poll. A live call held there hears its jobs' and
    /// turns' events, and a chat followed there (opened in place, or left
    /// mid-reply) takes its turn's events on the kept runtime (no-switch
    /// stage 2). Other chats' turns wait for the switch back, whose sync
    /// brings them current.
    func handleKeptDashboardEvent(_ event: StreamEvent, from id: UUID, client: HermesClient) {
        guard let kept = keptDashboardRuntimes[id], kept.client === client else { return }
        if case .sessionsChanged = event { noteKeptDashboardChatsChanged(id) }
        // A live call going on here while another dashboard shows hears its
        // jobs' and its turns' events, as it does on screen (no-switch
        // stage 2, calls and voice).
        if isLiveCallUp, liveCallHolds(dashboard: id) {
            voiceBackgroundJobSupervisor.observe(event, turnFailure: client.deliveringTurnFailure,
                                                 admissionID: client.deliveringEventAdmissionID)
            if isLocalLiveActive { localLiveTurns.observe(event) }
        }
        if case .sessionsChanged = event {
            // Only the kept dashboard whose Bot Chat is open can read that
            // chat's persisted tail from this signal (covered by the list,
            // it's read once it shows again).
            if chatOnScreenDashboardID == id {
                act(onRuntime: kept.runtime) {
                    guard activeSessionId != nil, activeBotChatProfile != nil else { return }
                    noteCatalogChanged()
                }
            }
            return
        }
        // A chat followed there (its chat on screen, opened in place, or one
        // left mid-reply there) takes its turn's events on its own runtime,
        // as the one on screen's chats take theirs (no-switch stage 2).
        // Read while the client delivers this event, as for the screen's.
        // Its account recovering clears its notice from the chat it names,
        // never every chat's saved one: those are the screen's dashboard's.
        // A clear comes through followed or not, so a saved notice doesn't
        // outlive it (issue 4222).
        var event = event
        var isNoticeClear = false
        if case .noticeClear(let sessionId, let key, _) = event {
            event = .noticeClear(sessionId: sessionId, key: key, everyChat: false)
            isNoticeClear = true
        }
        let routesFloatingCard: Bool
        if isFloatingLiveCardActive, floatingLiveCardDashboardID == id, case .toolComplete = event {
            routesFloatingCard = true
        } else {
            routesFloatingCard = false
        }
        guard isNoticeClear || keptDashboardFollowsChats(id) || routesFloatingCard else { return }
        let turnGeneration = client.deliveringEventGeneration
        let admissionID = client.deliveringEventAdmissionID
        act(onRuntime: kept.runtime) {
            handleStreamEvent(event, turnGeneration: turnGeneration, admissionID: admissionID)
            if case .messageStart(let sessionID) = event,
               let admissionID = admissionStarting(named: admissionID, by: client, in: sessionID) {
                noteQueuedTurnStarted(sessionID: sessionID, admissionID: admissionID)
            }
        }
    }

    /// Reads the kept dashboard's chats `keptDashboardChatsChangeWait` after
    /// a change, at most once per wait: a burst (a turn's title, its
    /// compaction) is one read, and a long turn's steady changes still read
    /// every wait rather than never until it pauses.
    func noteKeptDashboardChatsChanged(_ id: UUID) {
        guard keptDashboardChatsChangeReads[id] == nil else { return }
        let wait = keptDashboardChatsChangeWait
        keptDashboardChatsChangeReads[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.keptDashboardChatsChangeReads[id] = nil
            // Noted only when it reads: off screen, or taken up or let go
            // during the wait, the read stops before asking.
            if self.isSceneActive, self.keptDashboardRuntimes[id] != nil {
                self.noteConnectionStep("Kept dashboard's chats read on its change")
            }
            await self.readOtherCombinedDashboardsChats(force: true, only: id)
        }
    }

    /// The dashboard's kept connection, taken out of the kept set, when it
    /// is still open and on the profile the switch resumes. One that
    /// dropped, or is on another profile, is let go and the switch signs in
    /// as before.
    func takeKeptDashboardRuntime(_ id: UUID, profile: String) -> KeptDashboardRuntime? {
        guard let kept = keptDashboardRuntimes.removeValue(forKey: id) else { return nil }
        // Taken up, its sync reads its chats.
        keptDashboardChatsChangeReads.removeValue(forKey: id)?.cancel()
        // Kept again later through the same connection, its waits read at
        // once rather than wait out the gate of its last far read.
        combinedDashboardWaitsReadAt = combinedDashboardWaitsReadAt.filter { !$0.key.hasPrefix("\(id.uuidString)|") }
        guard isInCombinedGroup(id),
              keptClientIsOpen(kept.client),
              // On another profile, its socket is handed to a client on this
              // one (`keptClient(_:of:on:)`), as a profile switch keeps it.
              (kept.client.profile ?? "default") == profile || kept.client.canHandOffSocket,
              // Still the dashboard's address (an edit since lets it go),
              // however its host's case or default port was spelled.
              let dashboard = savedDashboardRegistry.dashboard(with: id),
              kept.connection.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                == dashboard.normalizedURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                || SavedDashboardAddress.isSameListener(kept.connection.baseUrl, dashboard.normalizedURL) else {
            release(kept)
            return nil
        }
        return kept
    }

    /// A kept dashboard taken up again shows what it showed when it was
    /// left (its bots, chat list, group rooms, live status, Pulse marks,
    /// plugin status), so the switch back opens on them at once rather than
    /// on empty lists filling in; its sync then reads each anew. Lists read
    /// on another profile than the one it resumes stay unused.
    func showKeptLists(of kept: DashboardRuntime) {
        guard kept.keptListsProfile == activeProfile else { return }
        shownRuntime.copyKeptLists(from: kept)
        // Through the forwarders, which act on these changing on screen.
        botModePhase = kept.botModePhase
        botRoster = kept.botRoster
        sessions = kept.sessions
        notifierPlugin = kept.notifierPlugin
        noteConnectionStep("Kept lists shown")
    }

    /// The client a kept connection is taken up with on `profile`: its own,
    /// or, on another profile, a new one its socket is handed to, as a
    /// profile switch keeps the socket. So a pick of another dashboard's
    /// profile lands there at once, never first on the profile it last used
    /// (Eric, 2026-11-16). Nil, with the connection let go, when the socket
    /// can't be handed on; the switch then signs in as before. Sets the
    /// kept bridge as the dashboard's, which the new client authorizes by.
    func keptClient(_ kept: KeptDashboardRuntime, of id: UUID, on profile: String) -> HermesClient? {
        dashboardTicketBridge = kept.bridge
        guard (kept.client.profile ?? "default") != profile else { return kept.client }
        let next = makeClient(connection: kept.connection, profile: profile)
        next.inheritSessionProfiles(from: kept.client)
        noteFollowedChatProfiles(of: id, on: next)
        // A live call that went on through this connection (the switch back
        // to its dashboard) keeps its requests in flight and its sessions
        // on its own profile, as across a profile switch.
        let carriesCall = isLiveCallUp && liveCallDashboardID != nil && liveCallDashboardID == activeDashboardID
        if carriesCall { keepCallSessionsOnTheirProfile(voiceCallProfile, for: next) }
        guard kept.client.handOffSocket(
            to: next, carryingSessions: carriesCall ? callSessionIDs : [], carryingCallRequests: carriesCall
        ) else {
            dashboardTicketBridge = nil
            next.disconnect()
            release(kept)
            return nil
        }
        noteConnectionStep("Kept socket taken up on another profile")
        return next
    }

    /// Signed out of or moved: its kept connection goes, and a quiet sign-in
    /// still out for it keeps nothing it finishes.
    func letGoCombinedDashboard(_ id: UUID) {
        // A live call going on through it ends: nothing carries it now.
        endLiveCallLosingItsDashboard(id)
        if combinedSignInsUnderWay.contains(id) { combinedSignInsCalledOff.insert(id) }
        combinedSignInBridges.removeValue(forKey: id)?.invalidate()
        dropKeptDashboardRuntime(id)
        // A plugin update followed there has nothing left to follow it
        // through, and its last read no longer stands.
        stopFollowingOtherDashboardPluginUpdate(id)
        otherDashboardPlugins[id] = nil
        // Its lists go too, even when its connection had already dropped
        // (they stand through a drop, below).
        forgetCombinedDashboardLists(id)
        // The next pass says what it waits for now.
        clearCombinedDashboardTrouble(id)
    }

    /// `keepingLists`: a connection that dropped by itself (the network, the
    /// server restarting, Conduit off screen past the grace) leaves its
    /// chats, bots and Pulse chip listed as last read until it's back, so
    /// they don't come and go with each blip (Eric, 2026-11-16); a tap
    /// signs in as a switch does. Its waits go either way: a stale one
    /// would ask for an answer that may be given.
    func dropKeptDashboardRuntime(_ id: UUID, keepingLists: Bool = false) {
        guard let kept = keptDashboardRuntimes.removeValue(forKey: id) else { return }
        // Its group chat open in place has nothing left to act on: it closes,
        // its send parked with its dashboard as a switch's is.
        if activeRoomSurface?.dashboardID == id, id != dashboardIDOnScreen { closeRoomSurface(clearingRoomError: false) }
        // Its Pulse shown in place goes back to the one on screen's, so a
        // runtime kept anew later doesn't take the page over unannounced.
        if pulseShownDashboardID == id { pulseShownDashboardID = nil }
        // So do Chats narrowed to one of its profiles, and its Tasks.
        if chatsFarProfile?.dashboardID == id { clearChatsFarProfile() }
        if tasksFarProfile?.dashboardID == id { clearTasksFarProfile() }
        release(kept)
        // A reply followed through its socket ends here, as its chats' do
        // when the screen's socket closes.
        settleKeptChatTurnsAfterDisconnect(of: id)
        closeKeptChats(of: id)
        if isFloatingLiveCardActive, floatingLiveCardDashboardID == id {
            floatingLiveCard.clearForDashboard(id)
        }
        keptDashboardChatsChangeReads.removeValue(forKey: id)?.cancel()
        // Nothing more of its own in Needs you (stage 4a), nor its profiles.
        keptDashboardProfiles.removeValue(forKey: id)
        // Clear per-bridge order read markers whenever a kept bridge goes so a
        // future bridge at the same address reads fresh prefs.
        let bridgePrefix = "\(id.uuidString)|"
        farPinnedOrderReadBridges = farPinnedOrderReadBridges.filter { !$0.key.hasPrefix(bridgePrefix) }
        farPinnedOrderReadInFlight = farPinnedOrderReadInFlight.filter { !$0.hasPrefix(bridgePrefix) }
        forgetFarChatCategoriesRead(id)
        if !keepingLists { forgetCombinedDashboardLists(id) }
        if id != activeDashboardID {
            needsYou.forgetOtherDashboards(otherThan: Set(keptDashboardRuntimes.keys))
        }
    }

    /// A combined dashboard's chats in the Chats list (stage 4b), bots and
    /// group chats on Bots Home (stage 4c) and chip on Pulse (stage 4d) go.
    func forgetCombinedDashboardLists(_ id: UUID) {
        // Uploads queued for its old lists belong to a lifecycle that's over.
        farPinnedOrderLifecycle[id, default: 0] &+= 1
        if combinedDashboardChats[id] != nil { combinedDashboardChats.removeValue(forKey: id) }
        if combinedDashboardBots[id] != nil { combinedDashboardBots.removeValue(forKey: id) }
        if combinedDashboardRooms[id] != nil { combinedDashboardRooms.removeValue(forKey: id) }
        if combinedDashboardGroupsAvailable[id] != nil { combinedDashboardGroupsAvailable.removeValue(forKey: id) }
        if combinedDashboardBotWork[id] != nil { combinedDashboardBotWork.removeValue(forKey: id) }
        combinedDashboardPluginCapabilities.removeValue(forKey: id)
        combinedDashboardNameReads.removeValue(forKey: id)
        if combinedDashboardPulse[id] != nil { combinedDashboardPulse.removeValue(forKey: id) }
        // Its file readers too (#2644 review).
        let prefix = "\(id.uuidString)|"
        keptGatewayMediaResolvers = keptGatewayMediaResolvers.filter { !$0.key.hasPrefix(prefix) }
        gatewayMediaResolvers = gatewayMediaResolvers.filter { $0.key.dashboardID != id }
        if farPinnedChatOrders[id] != nil { farPinnedChatOrders.removeValue(forKey: id) }
        farPinnedOrderReadBridges = farPinnedOrderReadBridges.filter { !$0.key.hasPrefix(prefix) }
        farPinnedOrderReadInFlight = farPinnedOrderReadInFlight.filter { !$0.hasPrefix(prefix) }
        farPinnedOrderRevisions = farPinnedOrderRevisions.filter { !$0.key.hasPrefix(prefix) }
        farPinnedOrderUploads = farPinnedOrderUploads.filter { !$0.key.hasPrefix(prefix) }
        farPinnedOrderUploadTail = farPinnedOrderUploadTail.filter { !$0.key.hasPrefix(prefix) }
        let pinPrefix = "\(id.uuidString)\u{1F}"
        farPinWriteChanges = farPinWriteChanges.filter { !$0.key.hasPrefix(pinPrefix) }
    }

    /// Every kept connection goes: Conduit has been off screen past the
    /// background grace (iOS would suspend the sockets anyway). Signing
    /// out of one dashboard lets only its own go.
    func dropAllKeptDashboardRuntimes(keepingLists: Bool = false) {
        // A quiet sign-in still out keeps nothing it finishes.
        keptDashboardRuntimesGeneration &+= 1
        for id in Array(keptDashboardRuntimes.keys) {
            dropKeptDashboardRuntime(id, keepingLists: keepingLists)
        }
    }

    // MARK: - Every combined dashboard live (stage 3b)

    /// Whether this kept dashboard carries an active system PiP floating live
    /// card, so background grace and cap eviction hold its socket open while
    /// PiP is showing over other apps.
    func floatingPiPCardHolds(dashboard id: UUID) -> Bool {
        isFloatingLiveCardPiPActive && floatingLiveCardDashboardID == id && id != activeDashboardID
    }

    /// Drops kept dashboard runtimes whose sockets aren't held open by an
    /// active live call or an active system PiP floating live card.
    func dropUnheldKeptDashboardRuntimesForBackground() {
        for id in Array(keptDashboardRuntimes.keys)
        where !liveCallHolds(dashboard: id) && !floatingPiPCardHolds(dashboard: id) && !farChatReadHolds(dashboard: id) {
            dropKeptDashboardRuntime(id, keepingLists: true)
        }
    }

    /// Conduit left the screen: the kept connections hold for the same
    /// grace the one on screen gets, so a quick trip to another app keeps
    /// them, then go (iOS suspends their sockets).
    func dropKeptDashboardRuntimesAfterGrace() {
        keptDashboardRuntimesGraceTask?.cancel()
        // A quiet sign-in still out keeps nothing it finishes off screen.
        keptDashboardRuntimesGeneration &+= 1
        guard !keptDashboardRuntimes.isEmpty else {
            keptDashboardRuntimesGraceTask = nil
            return
        }
        let window = BackgroundConnectionGrace.window
        keptDashboardRuntimesGraceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(window)) } catch { return }
            guard let self, !self.isSceneActive else { return }
            self.keptDashboardRuntimesGraceTask = nil
            // Their lists stand until the return reconnects them. One a live
            // call or active system PiP card goes on through stays.
            self.dropUnheldKeptDashboardRuntimesForBackground()
        }
    }

    /// Once the dashboard on screen has connected and its open chat has
    /// opened (at launch, on a return to Conduit, after a switch): every other combined dashboard
    /// not yet kept signs in quietly beside it, up to the cap. One that
    /// needs typing, or a Face ID unlock this launch hasn't had, is left
    /// for a tap.
    /// `only`: a down dashboard's own retry tries it alone, so another's
    /// retry never cuts its wait short.
    /// `leavingWaitingRetries`: the second pass of one connect, after its
    /// sync; the first, once the open chat opened, already tried each one,
    /// so one it left waiting on a retry waits on (no second try at once,
    /// no doubled backoff).
    func connectOtherCombinedDashboards(only: UUID? = nil, leavingWaitingRetries: Bool = false) {
        // Beside any dashboard on screen, one left out of the group
        // included: the group connects when Conduit opens.
        guard combinedDashboardsCanConnect, let activeID = activeDashboardID else { return }
        // The one on screen connected: nothing to say of it or try again,
        // and the group no longer signs in around it as one down.
        clearCombinedDashboardTrouble(activeID)
        if isConnected { combinedScreenUnreachable = nil }
        // Registry order: the Saved Dashboards list as the user sees it.
        // One whose address was edited signs in on its next switch, which
        // settles the move first.
        for dashboard in savedDashboardRegistry.dashboards
        where isInCombinedGroup(dashboard.id) && dashboard.id != activeID && dashboard.pendingURL == nil
            && (only == nil || dashboard.id == only) {
            let id = dashboard.id
            guard keptDashboardRuntimes[id] == nil,
                  !combinedSignInsUnderWay.contains(id),
                  // Its sign-in was refused: it waits for a tap (opening
                  // it), never asked again on its own.
                  !combinedSignInsRefused.contains(id),
                  !(leavingWaitingRetries && combinedDashboardRetries[id]?.task != nil) else { continue }
            // The one on screen counts too. One down past the cap says
            // nothing until its turn: no "trying again" with no retry waiting.
            guard keptDashboardRuntimes.count + combinedSignInsUnderWay.count < Self.combinedLiveDashboardCap - 1 else {
                // Its backoff stands: when its turn comes, a failure waits
                // on from where it was.
                standDownCombinedDashboardRetry(id)
                continue
            }
            guard combinedDashboardSignsInQuietly(id) else {
                // Waits for a tap, and says so.
                noteCombinedDashboardFailed(id, .signInNeeded)
                continue
            }
            startQuietCombinedSignIn(id)
        }
    }

    /// Signs `id` in quietly beside the one on screen, with the pass's
    /// bookkeeping: under way until it ends, a refusal remembered, its
    /// retry stood down when it's dropped.
    private func startQuietCombinedSignIn(_ id: UUID) {
        combinedSignInsUnderWay.insert(id)
        // This pass is its retry: the one waiting goes.
        combinedDashboardRetries[id]?.task?.cancel()
        combinedDashboardRetries[id]?.task = nil
        let generation = keptDashboardRuntimesGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.signInCombinedDashboardQuietly(id)
            self.combinedSignInsUnderWay.remove(id)
            self.combinedSignInsCalledOff.remove(id)
            self.combinedSignInBridges.removeValue(forKey: id)
            if case .failed(let trouble) = outcome, self.isInCombinedGroup(id) {
                self.noteCombinedDashboardFailed(id, trouble)
                if trouble == .signInNeeded { self.combinedSignInsRefused.insert(id) }
            }
            // The one on screen can't be reached: this one opens instead.
            if case .connected = outcome { self.openReachableCombinedDashboardInstead() }
            // Dropped (past the cap meanwhile, or no longer wanted) with
            // no retry waiting: no "trying again" either (issue 2615).
            if case .dropped = outcome, self.keptDashboardRuntimes[id] == nil,
               self.combinedDashboardRetries[id]?.task == nil {
                self.standDownCombinedDashboardRetry(id)
            }
            // Conduit left and came back while it was out: the return's
            // own pass skipped it, so it goes again. A plain failure
            // waits for its switch.
            if generation != self.keptDashboardRuntimesGeneration {
                self.connectOtherCombinedDashboards()
            }
        }
    }

    /// Whether a Watch call could reach another combined dashboard's bots
    /// now: kept connected beside the one on screen, or able to sign in
    /// quietly (Conduit off screen let it go after the grace). Not one
    /// whose sign-in was refused, or whose address was edited.
    func watchCanReachFarDashboard(_ id: UUID) -> Bool {
        guard id != dashboardIDOnScreen, isInCombinedGroup(id),
              savedDashboardRegistry.dashboard(with: id)?.pendingURL == nil else { return false }
        if keptDashboardRuntimes[id] != nil { return keptDashboardRuntimes[id]?.client.isConnected == true }
        return !combinedSignInsRefused.contains(id) && combinedDashboardSignsInQuietly(id)
    }

    /// Another combined dashboard's runtime for a Watch call to one of its
    /// bots: kept connected beside the one on screen, or signed in quietly
    /// now, with Conduit in the pocket, held by the call's start (whose
    /// `farCallStartsInFlight` the caller has counted). Nil when it can't
    /// be reached within `timeout`, or the cap leaves no room.
    func watchFarRuntimeReaching(_ id: UUID, timeout: Duration) async -> DashboardRuntime? {
        var deadline = ContinuousClock.now + timeout
        if watchFarRuntime(id) != nil {
            // Kept beside the screen: its plugin read may never have landed
            // (its bots read failed too), which the call's setup asks. A
            // short wait, as a dashboard whose read keeps failing would
            // otherwise hold every start the whole `timeout`.
            ensureKeptPluginReport(for: id)
            deadline = min(deadline, ContinuousClock.now + .seconds(2))
        } else {
            guard watchCanReachFarDashboard(id), keptDashboardRuntimes[id] == nil else { return nil }
            if !combinedSignInsUnderWay.contains(id) {
                guard keptDashboardRuntimes.count + combinedSignInsUnderWay.count < Self.combinedLiveDashboardCap - 1 else { return nil }
                startQuietCombinedSignIn(id)
            }
            // Its plugin is read as it's kept, the start holding it.
            while !Task.isCancelled, ContinuousClock.now < deadline, combinedSignInsUnderWay.contains(id), watchFarRuntime(id) == nil {
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return nil
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        // The call's setup asks the plugin (its voice tools, the Watch's
        // relay): wait for the read within what's left of `timeout`, the
        // start going on without it. A read still out finishes on its own.
        while !Task.isCancelled, ContinuousClock.now < deadline, watchFarRuntime(id) != nil,
              case .unknown? = keptDashboardRuntimes[id]?.runtime.notifierPlugin.state {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return nil
            }
        }
        guard !Task.isCancelled else { return nil }
        return watchFarRuntime(id)
    }

    /// A Watch call to one of `id`'s bots ended. With Conduit off screen
    /// and the grace already past, the connection it held (or signed in
    /// for it) goes, as the grace would have let it go.
    func watchFarCallEnded(_ id: UUID) {
        // What holds it, asked against the dashboard on screen rather than
        // `liveCallHolds`' `activeDashboardID`: a release made in the far
        // call's scope would read that dashboard as the one acted on.
        let held = (isLiveCallUp && liveCallDashboardID == id) || farCallStartHolds(dashboard: id) || farChatReadHolds(dashboard: id) || watchCallFarDashboardID == id || (isFloatingLiveCardPiPActive && floatingLiveCardDashboardID == id)
        guard !isSceneActive, keptDashboardRuntimesGraceTask == nil, id != dashboardIDOnScreen,
              keptDashboardRuntimes[id] != nil, !held else { return }
        dropKeptDashboardRuntime(id, keepingLists: true)
    }

    /// Whether a combined dashboard can sign in with nobody there: a
    /// browser sign-in's grant, a saved session, or a saved password (one
    /// behind Face ID only once this launch's unlock covers it; until
    /// then its saved session signs it in, as it does the one on screen
    /// when Conduit launches off screen).
    func combinedDashboardSignsInQuietly(_ id: UUID) -> Bool {
        if KeychainHelper.loadNativeOAuthTokens(dashboardID: id) != nil { return true }
        if combinedDashboardPasswordSignsInQuietly(id) { return true }
        return KeychainHelper.loadConnection(dashboardID: id) != nil
    }

    /// Whether a combined dashboard's saved password may be read with
    /// nobody there: one not behind Face ID, or one this launch's unlock
    /// covers.
    private func combinedDashboardPasswordSignsInQuietly(_ id: UUID) -> Bool {
        guard let credentials = savedSignInCredentials(dashboardID: id) else { return false }
        return !credentials.requiresFaceID || faceIDUnlockHolds(for: id, credentials)
    }

    /// Signs one combined dashboard in off screen and keeps it as a switch
    /// would have left it: its own bridge and client, the socket open, its
    /// events fenced until a switch takes it up. Nothing on screen changes,
    /// and a failure leaves it to sign in on its next switch, as today.
    private func signInCombinedDashboardQuietly(_ id: UUID) async -> CombinedSignInOutcome {
        guard let dashboard = savedDashboardRegistry.dashboard(with: id) else { return .dropped }
        // Called off between the pass and this start: nothing is asked of
        // the old address.
        guard !combinedSignInsCalledOff.contains(id) else { return .dropped }
        let generation = keptDashboardRuntimesGeneration
        let baseURL = dashboard.normalizedURL
        let profile = rememberedActiveProfile(for: id) ?? "default"
        let access = KeychainHelper.loadCloudflareAccess(dashboardID: id, for: baseURL)
        let bridge = makeDashboardBridge(normalizedURL: baseURL, dashboardID: id, access: access)
        combinedSignInBridges[id] = bridge
        var client: HermesClient?
        // Signed out, moved to another address or removed meanwhile: what
        // it finishes isn't wanted. Sign Out and a move call it off; a
        // removal takes it out of the registry. No Keychain reads here: it
        // runs on the main actor at each step.
        func stillWanted() -> Bool {
            guard let current = savedDashboardRegistry.dashboard(with: id) else { return false }
            // A Watch call's start holds it: Conduit leaving the screen
            // meanwhile (a new generation) doesn't call it off, and off
            // screen it's still wanted.
            let heldForCall = farCallStartHolds(dashboard: id) || farChatReadHolds(dashboard: id)
            return (generation == keptDashboardRuntimesGeneration || heldForCall)
                && !combinedSignInsCalledOff.contains(id)
                && (isSceneActive || heldForCall)
                && isInCombinedGroup(id)
                && id != activeDashboardID
                && keptDashboardRuntimes[id] == nil
                && current.normalizedURL == baseURL
                && current.pendingURL == nil
        }
        do {
            let ticket: String
            let hasGrant = KeychainHelper.loadNativeOAuthTokens(dashboardID: id) != nil
            // A password behind a Face ID unlock this launch hasn't had
            // stays unread: its saved session signs in below, and with
            // none it waits for a tap.
            if !hasGrant, savedSignInCredentials(dashboardID: id) != nil,
               !combinedDashboardPasswordSignsInQuietly(id),
               KeychainHelper.loadConnection(dashboardID: id) == nil {
                bridge.invalidate()
                return .failed(.signInNeeded)
            }
            if !hasGrant, combinedDashboardPasswordSignsInQuietly(id),
               let credentials = savedSignInCredentials(dashboardID: id) {
                let signedIn = try await NativeAuthClient(baseURL: credentials.baseURL, cloudflareAccess: access)
                    .connect(username: credentials.username, password: credentials.password)
                guard stillWanted() else {
                    bridge.invalidate()
                    return .dropped
                }
                signedIn.commitCookies(dashboardID: id)
                ticket = signedIn.ticket
            } else if let mintTicket = chatResumeLifecycleOperations.mintTicket {
                ticket = try await mintTicket(baseURL)
            } else {
                ticket = try await bridge.mintTicket()
            }
            guard stillWanted() else {
                bridge.invalidate()
                return .dropped
            }
            let connection = HermesConnection(baseUrl: baseURL, ticket: ticket)
            let transportFactory: @MainActor () -> any HermesWebSocketTransport = chatResumeLifecycleOperations.makeTransport ?? { URLSessionWebSocketTransport() }
            let opened = HermesClient(
                connection: connection,
                profile: profile,
                cloudflareAccess: access,
                requestAuthorizer: bridge.requestAuthorizer,
                transportFactory: transportFactory
            )
            client = opened
            try await opened.connect()
            // A switch meanwhile may have kept the dashboard it left: the
            // cap holds, the one on screen counted.
            guard stillWanted(), opened.isConnected,
                  keptDashboardRuntimes.count < Self.combinedLiveDashboardCap - 1 else {
                opened.disconnect()
                bridge.invalidate()
                // Over the cap is no failure: it waits for its turn, as
                // the pass leaves one past the cap.
                return .dropped
            }
            KeychainHelper.saveConnection(connection, dashboardID: id)
            keep(KeptDashboardRuntime(
                client: opened,
                bridge: bridge,
                connection: connection,
                keptAt: Date(),
                readLedger: storedChatReadLedger(dashboardID: id)
            ), for: id)
            // Its chat on screen, opened in place, resumes through it.
            resumeFarChatAfterReconnect(id)
            lifecycleLog.notice("Combined dashboard connected in the background")
            return .connected
        } catch {
            client?.disconnect()
            bridge.invalidate()
            lifecycleLog.notice("Combined dashboard background sign-in failed: \(error.localizedDescription, privacy: .private)")
            guard stillWanted() else { return .dropped }
            return .failed(Self.troubleAfterCombinedSignIn(error))
        }
    }

    // MARK: - Status and retries (stage 3c)

    /// What the Saved Dashboards row and the dashboard menu say of a
    /// combined dashboard other than the one on screen; nil for the one on
    /// screen, one outside the group, or one past the cap waiting its turn.
    func combinedDashboardStatus(_ id: UUID) -> CombinedDashboardStatus? {
        guard isInCombinedGroup(id), id != activeDashboardID else { return nil }
        if keptDashboardRuntimes[id] != nil { return .live }
        if combinedSignInsUnderWay.contains(id) { return .connecting }
        switch combinedDashboardTrouble[id] {
        case .down: return .down
        case .signInNeeded: return .signInNeeded
        case nil: return nil
        }
    }

    /// The longest wait between retries of a down dashboard.
    static let combinedDashboardRetryMaxDelay: TimeInterval = 300

    /// The wait before retry `attempt` (from 1): `base`, doubling each
    /// time, to `combinedDashboardRetryMaxDelay` at most.
    nonisolated static func combinedDashboardRetryDelay(attempt: Int, base: TimeInterval) -> TimeInterval {
        min(base * pow(2, Double(min(max(attempt, 1) - 1, 16))), max(combinedDashboardRetryMaxDelay, base))
    }

    /// A quiet sign-in refused (the password or the grant turned down) waits
    /// for a tap; anything else on the way is down and tried again.
    nonisolated static func troubleAfterCombinedSignIn(_ error: Error) -> CombinedDashboardTrouble {
        switch error {
        case DashboardTicketBridgeError.signInRequired:
            return .signInNeeded
        case AuthClientError.loginFailed(let status, _), AuthClientError.ticketFailed(let status, _):
            return status == 401 || status == 403 ? .signInNeeded : .down
        case DashboardTicketBridgeError.http(let status, _) where status == 401 || status == 403:
            return .signInNeeded
        default:
            return .down
        }
    }

    /// A combined dashboard couldn't connect: the rows and the menu say
    /// why, and one that's down is tried again after a wait that doubles
    /// each time, while Conduit is on screen (a return to Conduit tries
    /// it at once).
    func noteCombinedDashboardFailed(_ id: UUID, _ trouble: CombinedDashboardTrouble) {
        guard isInCombinedGroup(id), id != activeDashboardID else { return }
        if combinedDashboardTrouble[id] != trouble { combinedDashboardTrouble[id] = trouble }
        guard trouble == .down else {
            combinedDashboardRetries.removeValue(forKey: id)?.task?.cancel()
            return
        }
        let attempt = (combinedDashboardRetries[id]?.attempt ?? 0) + 1
        let delay = Self.combinedDashboardRetryDelay(attempt: attempt, base: combinedDashboardRetryBaseDelay)
        combinedDashboardRetries[id]?.task?.cancel()
        let task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.combinedDashboardRetries[id]?.task = nil
            // Off screen, or the one on screen not connected: no pass can
            // try it, so it stops saying "trying again"; the pass that
            // comes once it can (a return, a connect, a reconnect) tries it
            // at once, from where its backoff stood (issue 2615).
            guard self.combinedDashboardsCanConnect else {
                self.standDownCombinedDashboardRetry(id)
                return
            }
            self.connectOtherCombinedDashboards(only: id)
        }
        combinedDashboardRetries[id] = CombinedDashboardRetry(attempt: attempt, task: task)
    }

    /// A pass can sign the others in: Conduit on screen, the one on screen
    /// connected, and a group. Beside any dashboard on screen, one left out
    /// of the group included: the group connects when Conduit opens.
    /// One on screen that can't be reached counts as connected here, so the
    /// rest of the group signs in beside it (issue 3898).
    var combinedDashboardsCanConnect: Bool {
        isSceneActive && activeDashboardID != nil && !savedDashboardRegistry.combinedGroupIDs.isEmpty
            && (isConnected || (combinedScreenUnreachable != nil && combinedScreenUnreachable == activeDashboardID))
    }

    // MARK: - A dashboard on screen that can't be reached (issue 3898)

    /// Failures that say the dashboard's own Hermes can't be reached, which
    /// another dashboard of the group may still be. Not this phone being
    /// offline or refused the local network, where none would answer, and
    /// not a sign-in turned down, which only a sign-in mends.
    nonisolated static func failureOpensAnotherCombinedDashboard(_ failure: ConnectionFailure) -> Bool {
        switch failure {
        case .hostNotFound, .unreachable, .connectionRefused, .timedOut, .dashboardUnavailable:
            return true
        default:
            return false
        }
    }

    /// The combined dashboard on screen couldn't be reached, at launch, on
    /// a return or a switch, or after its reconnects gave up quietly: the
    /// group's others sign in beside it anyway, and the first that
    /// connects opens in its place, so one dashboard down never locks the
    /// group out. The one that's down stays in the group, saying it can't
    /// connect and tried again as any other down there is (issue 3898).
    func noteCombinedScreenFailure(_ failure: ConnectionFailure) {
        guard !isConnected, Self.failureOpensAnotherCombinedDashboard(failure),
              let id = activeDashboardID, isInCombinedGroup(id) else { return }
        combinedScreenUnreachable = id
        if openReachableCombinedDashboardInstead() { return }
        connectOtherCombinedDashboards()
    }

    /// While the dashboard on screen is the one that couldn't be reached:
    /// a combined dashboard kept connected beside it opens in its place,
    /// taking up its kept socket. Whether a switch started.
    @discardableResult
    func openReachableCombinedDashboardInstead() -> Bool {
        guard !isConnected, isSceneActive, let down = activeDashboardID, combinedScreenUnreachable == down else { return false }
        guard let reachable = savedDashboardRegistry.dashboards.first(where: {
            $0.id != down && isInCombinedGroup($0.id) && keptDashboardRuntimes[$0.id]?.client.isConnected == true
        })?.id else { return false }
        lifecycleLog.notice("Combined dashboard on screen can't be reached: opening one of the group that connected")
        let generation = dashboardSwitchGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.switchDashboard(to: reachable, stillWanted: { [weak self] in
                // Nothing else moved meanwhile: the one down still on
                // screen and still down, and no other switch since.
                guard let self else { return false }
                return self.dashboardSwitchGeneration == generation && self.activeDashboardID == down && !self.isConnected
            })
            // The one left behind is tried again beside it, and says so.
            self.connectOtherCombinedDashboards()
        }
        return true
    }

    /// A down dashboard no retry can try for now says nothing ("trying
    /// again" stands only with a retry waiting); its backoff stands, so a
    /// failure when its turn comes waits on from where it was.
    func standDownCombinedDashboardRetry(_ id: UUID) {
        guard combinedDashboardTrouble[id] == .down else { return }
        combinedDashboardTrouble.removeValue(forKey: id)
        combinedDashboardRetries[id]?.task?.cancel()
        combinedDashboardRetries[id]?.task = nil
    }

    /// Connected, on screen, signed out of, or out of the group: nothing
    /// to say of it, and no retry.
    func clearCombinedDashboardTrouble(_ id: UUID) {
        if combinedDashboardTrouble[id] != nil { combinedDashboardTrouble.removeValue(forKey: id) }
        combinedSignInsRefused.remove(id)
        combinedDashboardRetries.removeValue(forKey: id)?.task?.cancel()
    }

    private func keptClientIsOpen(_ client: HermesClient) -> Bool {
        client.isConnected
    }

    /// Lets a kept connection go, on every path that does: the drop, a
    /// take-up that finds it closed, moved or out of the group, and a
    /// socket that can't be handed to another profile.
    private func release(_ kept: KeptDashboardRuntime) {
        kept.client.disconnect()
        kept.bridge.invalidate()
        // Its runtime says so: a scope still holding it (a far call's
        // start, a far open mid-await) reads `isConnected` from it, and
        // would go on against the released client (issue 3165).
        kept.runtime.isConnected = false
        kept.runtime.isConnecting = false
        kept.runtime.botWork.clearRefusals()
        // A surface showing it stops republishing a runtime that's gone.
        let gone = ObjectIdentifier(kept.runtime)
        surfaceRuntimeChanges = surfaceRuntimeChanges.filter { $0.value.runtime != gone }
    }
}
