//
//  AppState+OtherDashboardsPlugin.swift
//  Conduit
//
//  The Conduit plugin on the other combined dashboards, from Settings >
//  Conduit plugin: each one's version as its plugin reports it, and its
//  update, with no switch (Eric, 2026-11-28: "update plugin to multiple
//  dashboards instead of navigating out, change dashboard then going back").
//  A run is the same update the dashboard on screen runs
//  (NotifierPluginUpdater, handed to the host where it can take it), sent
//  through that dashboard's kept connection, and once it's the one on
//  screen, through the screen's.
//

import Foundation

/// Another combined dashboard's plugin as Settings > Conduit plugin lists
/// it: what it last reported, and its update.
struct OtherDashboardPlugin: Equatable {
    var state: NotifierPluginStatus.State = .unknown
    var runtime: NotifierPluginStatus.Runtime?
    var managedBy: String?
    var hostChannel: NotifierPluginHostChannel?
    /// How many times its plugin was told a channel, so a read under way
    /// meanwhile doesn't bring back the one before.
    var channelsTold = 0
    /// A status read under way.
    var checking = false
    var update = NotifierPluginUpdateSlot()
}

extension AppState {
    /// The other combined dashboards Settings > Conduit plugin lists, in
    /// Saved Dashboards order: the group's, but the one on screen.
    var otherCombinedDashboards: [SavedDashboard] {
        let group = savedDashboardRegistry.combinedGroupIDs
        return savedDashboardRegistry.dashboards.filter { group.contains($0.id) && $0.id != dashboardIDOnScreen }
    }

    /// The rows the page shows: the other combined dashboards, and the one
    /// on screen while a run started before it was switched to goes on or
    /// says how it ended.
    var otherDashboardPluginRows: [SavedDashboard] {
        let group = savedDashboardRegistry.combinedGroupIDs
        return savedDashboardRegistry.dashboards.filter { dashboard in
            guard group.contains(dashboard.id) else { return false }
            return dashboard.id != dashboardIDOnScreen || (otherDashboardPlugins[dashboard.id]?.update.state ?? .idle) != .idle
        }
    }

    /// The bridge another dashboard's plugin is reached through: its kept
    /// connection's, or the screen's once it's the one on screen. Nil while
    /// it isn't connected (its socket dropped with a restart, say).
    func otherDashboardBridge(_ id: UUID) -> DashboardTicketBridge? {
        runtime(for: id)?.dashboardTicketBridge
    }

    /// Another dashboard's plugin as a status, with the offered and stable
    /// versions and the notice channel the screen's status knows (one plugin
    /// release, one channel, for every dashboard).
    func otherDashboardPluginStatus(_ id: UUID) -> NotifierPluginStatus {
        var status = runtimeOnScreen.notifierPlugin
        let read = otherDashboardPlugins[id]
        status.state = read?.state ?? .unknown
        status.runtime = read?.runtime
        status.managedBy = read?.managedBy
        status.hostChannel = read?.hostChannel
        status.hostCopy = nil
        return status
    }

    /// Reads what another dashboard's plugin says now. A read that can't
    /// tell keeps what it said before.
    func readOtherDashboardPlugin(_ id: UUID) async {
        guard let bridge = otherDashboardBridge(id) else { return }
        otherDashboardPlugins[id, default: OtherDashboardPlugin()].checking = true
        let told = otherDashboardPlugins[id]?.channelsTold ?? 0
        do {
            let response = try await readKeptDashboardJSON(bridge, path: NotifierPluginStatus.path)
            // Signed out of meanwhile: its row is gone, and stays gone.
            if otherDashboardBridge(id) === bridge {
                let before = otherDashboardPlugins[id]
                takeOtherDashboardPluginReport(response, for: id)
                // Told a channel while this was read: what it kept then stands.
                if let before, before.channelsTold > told { otherDashboardPlugins[id]?.hostChannel = before.hostChannel }
            }
        } catch {
            let state = NotifierPluginStatus.state(from: error)
            if state != .unknown, isCombinedDashboard(id), otherDashboardBridge(id) === bridge {
                otherDashboardPlugins[id, default: OtherDashboardPlugin()].state = state
                otherDashboardPlugins[id]?.runtime = nil
                otherDashboardPlugins[id]?.hostChannel = nil
            }
        }
        otherDashboardPlugins[id]?.checking = false
    }

    /// Takes another dashboard's capabilities answer: for its row, and for
    /// its kept runtime, so what's gated on its version reads the new one.
    func takeOtherDashboardPluginReport(_ response: [String: Any], for id: UUID) {
        let state = NotifierPluginStatus.state(from: response)
        // A read that lands after its dashboard left the group leaves no row.
        guard state != .unknown, isCombinedDashboard(id) else { return }
        var entry = otherDashboardPlugins[id] ?? OtherDashboardPlugin()
        entry.state = state
        entry.runtime = NotifierPluginStatus.runtime(from: response)
        entry.managedBy = NotifierPluginStatus.managedBy(from: response)
        entry.hostChannel = NotifierPluginHostChannel(from: response)
        if otherDashboardPlugins[id] != entry { otherDashboardPlugins[id] = entry }
        clearSettledOtherDashboardPluginOutcome(id)
        if id != dashboardIDOnScreen, let kept = keptDashboardRuntimes[id] {
            // Tells it which versions to install too.
            keepPluginReport(response, of: kept, for: id)
            // Its feeds may reach the Inbox widget now (DeepSeek on #4844).
            act(onRuntime: runtimeOnScreen) { syncInboxWidgetSources() }
        } else {
            Task { await syncOtherDashboardPluginChannel(id) }
        }
    }

    /// Tells another combined dashboard's plugin which versions to install,
    /// as `syncNotifierPluginChannel` does the one on screen. `report`: its
    /// capabilities answer just read, for one with no row yet.
    func syncOtherDashboardPluginChannel(_ id: UUID, report: [String: Any]? = nil) async {
        guard id != dashboardIDOnScreen, let bridge = otherDashboardBridge(id) else { return }
        var status = otherDashboardPluginStatus(id)
        if let report {
            status.state = NotifierPluginStatus.state(from: report)
            status.managedBy = NotifierPluginStatus.managedBy(from: report)
            status.hostChannel = NotifierPluginHostChannel(from: report)
        }
        let answer = await tellNotifierPluginChannel(status, dashboardID: id) { body in
            try await bridge.requestJSON(path: NotifierPluginHostChannel.path, method: "POST", body: body)
        }
        guard let answer, otherDashboardBridge(id) === bridge, isCombinedDashboard(id) else { return }
        otherDashboardPlugins[id]?.channelsTold += 1
        guard otherDashboardPlugins[id]?.hostChannel != answer else { return }
        otherDashboardPlugins[id]?.hostChannel = answer
        clearSettledOtherDashboardPluginOutcome(id)
    }

    /// A finished outcome on another dashboard's row that its report shows
    /// settled, by the screen's rules (`clearSettledNotifierPluginUpdateOutcome`):
    /// a restart done, a host run finished, or a failure or held scan the
    /// report contradicts once the gateway serves too. A row brought home
    /// reads the screen's fresh status.
    func clearSettledOtherDashboardPluginOutcome(_ id: UUID) {
        guard let outcome = otherDashboardPlugins[id]?.update.state else { return }
        let status = otherDashboardPluginSettlingStatus(id)
        guard status.settles(outcome) else { return }
        if outcome.endedWithoutUpdating {
            guard !status.updateAvailable else { return }
            Task { [weak self] in
                guard let self, await self.otherDashboardGatewayServesNow(id),
                      self.otherDashboardPlugins[id]?.update.state == outcome else { return }
                let status = self.otherDashboardPluginSettlingStatus(id)
                guard status.settles(outcome), !status.updateAvailable else { return }
                self.settleOtherDashboardPluginOutcome(id, updated: true, status: status)
            }
            return
        }
        settleOtherDashboardPluginOutcome(id, updated: !status.updateAvailable, status: status)
    }

    /// Settles a row's finished outcome: updated, or gone when an update is
    /// still on offer. A row brought home just goes: the screen's section
    /// above it already shows the version running.
    private func settleOtherDashboardPluginOutcome(_ id: UUID, updated: Bool, status: NotifierPluginStatus) {
        if updated, id != dashboardIDOnScreen {
            let stashed = otherDashboardPlugins[id]?.update.state.stashedEdits ?? false
            otherDashboardPlugins[id]?.update.settle(as: .updated(version: status.runningVersion, stashedEdits: stashed))
        } else {
            otherDashboardPlugins[id]?.update.dismiss()
        }
    }

    private func otherDashboardPluginSettlingStatus(_ id: UUID) -> NotifierPluginStatus {
        id == dashboardIDOnScreen ? notifierPlugin : otherDashboardPluginStatus(id)
    }

    /// Whether another dashboard's gateway serves now, asked once.
    private func otherDashboardGatewayServesNow(_ id: UUID) async -> Bool {
        guard let bridge = otherDashboardBridge(id),
              let json = try? await bridge.requestJSON(path: GatewayRestarter.statusPath) else { return false }
        if json["gateway_running"] == nil { return true }
        return GatewayRestartGatewayStatus(json: json)?.isServing == true
    }

    private func isCombinedDashboard(_ id: UUID) -> Bool {
        savedDashboardRegistry.combinedGroupIDs.contains(id)
    }

    /// Whether another dashboard's plugin waits on an update or its restart
    /// that Conduit can run there. A missing plugin, or one older than
    /// one-tap updates, is installed or updated from its own dashboard.
    func otherDashboardPluginNeedsUpdate(_ id: UUID) -> Bool {
        // A row brought home: the screen's fresh status decides.
        if id == dashboardIDOnScreen {
            let status = notifierPlugin
            guard case .reported = status.state, !status.predatesOneTapUpdate else { return false }
            return status.updateAvailable || status.restartPending
        }
        let status = otherDashboardPluginStatus(id)
        guard case .reported = status.state, !status.predatesOneTapUpdate else { return false }
        return status.updateAvailable || status.restartPending
    }

    /// Why another dashboard's update can't run right now, or nil when it
    /// can: it isn't connected, or a call goes on through it.
    func otherDashboardPluginUpdateBlocker(_ id: UUID) -> String? {
        if otherDashboardBridge(id) == nil { return AppLocalization.string("Connect to this dashboard first.") }
        if isVoiceCallInProgress, liveCallHolds(dashboard: id) {
            return AppLocalization.string("End the call first: Hermes restarts during the update.", table: .notifications)
        }
        return nil
    }

    /// Whether the screen's update could take over a row brought home:
    /// the screen's rules, less the row's own held scan.
    var screenCanTakeOverPluginRun: Bool {
        notifierPluginUpdateBlocker == nil && !activeNotifierPluginUpdate.isInProgress
            && dashboardIDOnScreen.flatMap { otherDashboardPlugins[$0] }?.update.state.isInProgress != true
    }

    func canUpdateOtherDashboardPlugin(_ id: UUID) -> Bool {
        // A row brought home runs as the screen's update: its rules apply.
        if id == dashboardIDOnScreen { return screenCanTakeOverPluginRun }
        return otherDashboardPluginUpdateBlocker(id) == nil && otherDashboardPlugins[id]?.update.state.isInProgress != true
            // Nor beside a run it started while it was the one on screen.
            && runtime(for: id)?.notifierPluginUpdate.state(on: id).isInProgress != true
    }

    /// The dashboards Update All runs on besides the one on screen: each
    /// other combined one whose plugin needs an update that can run now.
    var otherDashboardsDueForPluginUpdate: [UUID] {
        otherCombinedDashboards.map(\.id).filter { id in
            guard otherDashboardPluginNeedsUpdate(id), canUpdateOtherDashboardPlugin(id) else { return false }
            return !(otherDashboardPlugins[id]?.update.state.isScanHeld ?? false)
        }
    }

    /// Whether the dashboard on screen needs the update Update All runs.
    var screenDueForPluginUpdate: Bool {
        let status = notifierPlugin
        guard canUpdateNotifierPlugin, !activeNotifierPluginUpdate.isScanHeld else { return false }
        guard case .reported = status.state, !status.predatesOneTapUpdate else { return false }
        return status.updateAvailable || status.restartPending
    }

    /// Whether every dashboard Update All runs on hands its update to its
    /// host, which sends the notification when it's done.
    var allDueForPluginUpdateRunOnHost: Bool {
        let capability = NotifierPluginUpdater.selfUpdateCapability
        if screenDueForPluginUpdate, !notifierPlugin.reports(capability) { return false }
        return otherDashboardsDueForPluginUpdate.allSatisfy { otherDashboardPluginStatus($0).reports(capability) }
    }

    /// Update All: the dashboard on screen and every other combined one that
    /// needs it, each on its own host at once.
    func updatePluginOnAllDashboards() {
        if screenDueForPluginUpdate { updateNotifierPlugin() }
        for id in otherDashboardsDueForPluginUpdate { updateOtherDashboardPlugin(id) }
    }

    /// Updates the plugin on another combined dashboard's host, then reads
    /// it again. `acceptScan`: Update Anyway on its held scan.
    func updateOtherDashboardPlugin(_ id: UUID, acceptScan: Bool = false) {
        guard id != dashboardIDOnScreen else {
            // A row brought home by a switch (its held scan's Update Anyway):
            // the screen's run takes it over, and the row goes.
            guard screenCanTakeOverPluginRun else { return }
            if otherDashboardPlugins[id]?.update.state.isInProgress != true {
                otherDashboardPlugins[id]?.update = NotifierPluginUpdateSlot()
            }
            return updateNotifierPlugin(acceptScan: acceptScan)
        }
        guard canUpdateOtherDashboardPlugin(id) else { return }
        otherDashboardPluginTasks.removeValue(forKey: id)?.cancel()
        let status = otherDashboardPluginStatus(id)
        let restartOnly = status.updateRunsOnlyRestarts(install: false)
        var slot = otherDashboardPlugins[id]?.update ?? NotifierPluginUpdateSlot()
        let runID = slot.start(on: id, first: restartOnly ? .restartingGateway(nil) : .downloading)
        otherDashboardPlugins[id, default: OtherDashboardPlugin()].update = slot
        let heard = NotifierPluginUpdateHeartbeat()
        // The push goes to the profile its kept connection is on.
        let profile = runtime(for: id)?.activeProfile ?? rememberedActiveProfile(for: id) ?? "default"
        // Kept for the run: its watchdog asks the same host the run did, whatever a later read says.
        let updateParameter = status.updateProfileParameter
        let updater = NotifierPluginUpdater(request: { [weak self] path, method, body in
            guard !heard.stopped else { throw CancellationError() }
            // Its connection drops while the dashboard restarts, and the
            // group signs it in again: each request takes the one it has now.
            guard let self, let bridge = self.otherDashboardBridge(id) else { throw DashboardTicketBridgeError.notReady }
            let timeout = path.hasPrefix("/api/dashboard/agent-plugins") ? 180_000 : 12_000
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        }, install: false, renewSignIn: { [weak self] in
            // A restart that ends the sign-in drops its socket too: the
            // group's quiet sign-in brings a new connection.
            await self?.awaitNewOtherDashboardBridge(id) ?? false
        }, onHost: status.reports(NotifierPluginUpdater.selfUpdateCapability),
           restartOnly: restartOnly,
           acceptScan: acceptScan,
           heldVersion: status.heldVersion,
           profile: profile, profileParameter: updateParameter, report: { [weak self] json in
            self?.takeOtherDashboardPluginReport(json, for: id)
        }, followedJob: { jobID in
            heard.jobID = jobID
        })
        otherDashboardPluginTasks[id] = Task { [weak self] in
            let outcome = await updater.run { state in
                heard.at = Date()
                guard let self, !Task.isCancelled else { return }
                self.otherDashboardPlugins[id]?.update.update(state, run: runID)
            }
            guard let self, !Task.isCancelled else { return }
            var ended = outcome
            switch outcome {
            case .updated, .failed, .runningOnHost:
                // Ready means it reads the new plugin and its gateway serves, as on screen.
                heard.at = Date()
                self.otherDashboardPlugins[id]?.update.update(.updating(.reconnecting), run: runID)
                ended = await self.settleOtherDashboardPluginUpdate(outcome, id: id)
                guard !Task.isCancelled else { return }
            default:
                await self.readOtherDashboardPlugin(id)
                // Cancelled meanwhile: what's stored now is a newer run's.
                guard !Task.isCancelled else { return }
            }
            self.otherDashboardPluginTasks[id] = nil
            self.otherDashboardPluginWatchdogs.removeValue(forKey: id)?.cancel()
            self.otherDashboardPlugins[id]?.update.finish(ended, run: runID, activeDashboardID: id)
            await self.settleBroughtHomeOtherDashboardPluginRow(id)
        }
        watchOtherDashboardPluginUpdate(id, run: runID, heard: heard, profile: profile, parameter: updateParameter)
    }

    /// A run that ended after its dashboard was switched to: the screen's
    /// status reads the new plugin too, and the row settles by it. A
    /// brought-home row that ends updated goes, as the screen's section
    /// above it shows the version running; one that ended otherwise stays
    /// until that status settles it, or its ×.
    func settleBroughtHomeOtherDashboardPluginRow(_ id: UUID) async {
        guard id == dashboardIDOnScreen else { return }
        await refreshNotifierPluginStatus()
        guard id == dashboardIDOnScreen else { return }
        if case .updated = otherDashboardPlugins[id]?.update.state {
            otherDashboardPlugins[id]?.update.dismiss()
            return
        }
        clearSettledOtherDashboardPluginOutcome(id)
    }

    /// Ends another dashboard's run when its steps go quiet past their
    /// limit, as the screen's watchdog does, and says where the host's
    /// update stands.
    private func watchOtherDashboardPluginUpdate(_ id: UUID, run runID: UUID, heard: NotifierPluginUpdateHeartbeat, profile: String,
                                                 parameter: String) {
        otherDashboardPluginWatchdogs.removeValue(forKey: id)?.cancel()
        let runStarted = Date()
        otherDashboardPluginWatchdogs[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, let slot = self.otherDashboardPlugins[id]?.update, slot.isRun(runID),
                      let limit = NotifierPluginUpdater.stallLimit(for: slot.state) else { return }
                guard Date().timeIntervalSince(heard.at) > limit else { continue }
                heard.stopped = true
                self.otherDashboardPluginTasks.removeValue(forKey: id)?.cancel()
                await self.readOtherDashboardPlugin(id)
                let path = NotifierPluginUpdater.selfUpdateRequestPath(profile: profile, acceptScan: false,
                                                                       parameter: parameter)
                let probe = try? await self.otherDashboardBridge(id)?.requestJSON(path: path)
                guard !Task.isCancelled, self.otherDashboardPlugins[id]?.update.isRun(runID) == true else { return }
                let outcome = await NotifierPluginUpdater.settleStall(
                    job: probe?["job"] as? [String: Any], plugin: self.otherDashboardPluginStatus(id),
                    runStarted: runStarted, followedJobID: heard.jobID
                ) {
                    await self.otherDashboardGatewayComesBack(id)
                }
                guard !Task.isCancelled else { return }
                self.otherDashboardPluginWatchdogs[id] = nil
                self.otherDashboardPlugins[id]?.update.finish(outcome, run: runID, activeDashboardID: id)
                await self.settleBroughtHomeOtherDashboardPluginRow(id)
                return
            }
        }
    }

    /// Reads the plugin again after the host's update, through the
    /// connection the group signs in again, and says how it ended: as the
    /// screen's reconnect does, a failure the report contradicts is an
    /// update, and an update is ready once the gateway serves too.
    private func settleOtherDashboardPluginUpdate(_ outcome: NotifierPluginUpdateState, id: UUID) async -> NotifierPluginUpdateState {
        let started = Date()
        var json: [String: Any]?
        while json == nil, Date().timeIntervalSince(started) < Self.notifierPluginGatewayWaitLimit {
            if let bridge = otherDashboardBridge(id) {
                json = try? await readKeptDashboardJSON(bridge, path: NotifierPluginStatus.path)
            }
            if json == nil {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return outcome }
            }
        }
        guard let json else { return outcome }
        takeOtherDashboardPluginReport(json, for: id)
        var status = otherDashboardPluginStatus(id)
        let updated: Bool
        switch outcome {
        case .updated:
            // A read that raced the restart keeps the old plugin's "restart
            // to finish": ask once more, as the screen does (#299).
            if status.restartPending {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return outcome }
                await readOtherDashboardPlugin(id)
                status = otherDashboardPluginStatus(id)
            }
            if status.restartPending { return .needsDashboardRestart(detail: NotifierPluginUpdateState.detail(nil, stashedEdits: outcome.stashedEdits)) }
            updated = true
        case .failed, .runningOnHost:
            updated = status.settles(outcome) && !status.updateAvailable
        default:
            updated = false
        }
        guard updated else { return outcome }
        guard await otherDashboardGatewayComesBack(id) else {
            if Task.isCancelled { return outcome }
            return .failed(detail: NotifierPluginUpdateState.detail(AppLocalization.string("The plugin is updated, but the gateway didn't come back. Run hermes gateway status on the host.", table: .notifications), stashedEdits: outcome.stashedEdits))
        }
        if case .updated(let version?, _) = outcome { return .updated(version: version, stashedEdits: outcome.stashedEdits) }
        return .updated(version: status.runningVersion, stashedEdits: outcome.stashedEdits)
    }

    /// Whether another dashboard's gateway serves again (Hermes'
    /// `/api/status`), asking until `notifierPluginGatewayWaitLimit`. A
    /// Hermes that doesn't report its gateway there counts as serving.
    private func otherDashboardGatewayComesBack(_ id: UUID) async -> Bool {
        let started = Date()
        while Date().timeIntervalSince(started) < Self.notifierPluginGatewayWaitLimit {
            if let bridge = otherDashboardBridge(id),
               let json = try? await bridge.requestJSON(path: GatewayRestarter.statusPath) {
                if json["gateway_running"] == nil { return true }
                if GatewayRestartGatewayStatus(json: json)?.isServing == true { return true }
            }
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return false }
        }
        return false
    }

    /// Waits for another dashboard's connection to be signed in again (a
    /// bridge other than the one now), up to a minute and a half: the
    /// group's retry signs it in again after its socket drops.
    private func awaitNewOtherDashboardBridge(_ id: UUID) async -> Bool {
        let before = otherDashboardBridge(id).map(ObjectIdentifier.init)
        let started = Date()
        while Date().timeIntervalSince(started) < 90 {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return false }
            if let now = otherDashboardBridge(id), ObjectIdentifier(now) != before { return true }
        }
        return false
    }

    /// Stops following another dashboard's update (Cancel). Hermes finishes
    /// whatever step it already took; the read shows where that left it.
    func cancelOtherDashboardPluginUpdate(_ id: UUID) {
        guard otherDashboardPlugins[id]?.update.state.isInProgress == true else { return }
        stopFollowingOtherDashboardPluginUpdate(id)
        Task { await readOtherDashboardPlugin(id) }
    }

    /// Takes a finished row's outcome away (its ×).
    func dismissOtherDashboardPluginUpdate(_ id: UUID) {
        otherDashboardPlugins[id]?.update.dismiss()
    }

    /// Stops following another dashboard's update: Cancel, and a dashboard
    /// signed out of, moved or out of the group (which forget its row too).
    func stopFollowingOtherDashboardPluginUpdate(_ id: UUID) {
        otherDashboardPluginTasks.removeValue(forKey: id)?.cancel()
        otherDashboardPluginWatchdogs.removeValue(forKey: id)?.cancel()
        otherDashboardPlugins[id]?.update = NotifierPluginUpdateSlot()
    }
}
