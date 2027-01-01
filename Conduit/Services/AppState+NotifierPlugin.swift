//
//  AppState+NotifierPlugin.swift
//  Conduit
//
//  The Conduit plugin's status on this dashboard: its version and the
//  newest one, its changelog and notice channel, and provisioning
//  notification encryption. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - The Conduit plugin's status on this dashboard

    var freshNotifierPluginStatus: NotifierPluginStatus {
        NotifierPluginStatus(
            latestVersion: latestNotifierPluginVersion,
            stableVersion: stableNotifierPluginVersion,
            followsMain: notifierPluginNoticeChannel.followsMain,
            asksToUpdate: notifierPluginNoticeChannel.asksToUpdate
        )
    }

    /// The dashboard|version update notices the user closed with Not now
    /// (AppState+NotifierPluginUpdate.swift).
    var dismissedPluginUpdates: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.dismissedPluginUpdateKey) ?? []) }
        set {
            defaults.set(newValue.sorted(), forKey: Self.dismissedPluginUpdateKey)
            objectWillChange.send()
        }
    }

    /// Dashboards added on this iPhone whose Finish setting up card hasn't
    /// been closed or finished yet (AppState+FinishSetup.swift).
    var dashboardsFinishingSetup: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Self.finishSetupDashboardsKey) ?? []).compactMap(UUID.init(uuidString:))) }
        set {
            defaults.set(newValue.map(\.uuidString).sorted(), forKey: Self.finishSetupDashboardsKey)
            objectWillChange.send()
        }
    }

    /// Asks the plugin what it serves, joining such a read already under
    /// way through the same bridge. The Artifacts list asks from its feed
    /// and from Saved as it opens: one read answers both, and its
    /// follow-on syncs run once.
    func refreshNotifierPluginStatusOnce() async {
        guard let bridge = dashboardTicketBridge else { return }
        let id = ObjectIdentifier(bridge)
        if let shared = notifierPluginStatusSharedRefresh, shared.bridge == id {
            await shared.task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshNotifierPluginStatus()
        }
        notifierPluginStatusSharedRefresh = (id, task)
        await task.value
        if notifierPluginStatusSharedRefresh?.task == task { notifierPluginStatusSharedRefresh = nil }
    }

    /// Asks the plugin what it serves. Cheap, so it runs on every connect.
    func refreshNotifierPluginStatus() async {
        guard let bridge = dashboardTicketBridge else { return }
        // Connected, so the saved dashboards were read: sharing bound to one
        // removed earlier ends first, whatever the status read says.
        endSharingWithRemovedDashboards()
        // The Plan limits widget reads Hermes, not the plugin, so it gets
        // its pass whatever the status read says (issue 2796).
        Task { await saveUsageWidgetAccess() }
        notifierPluginStatusGeneration += 1
        let generation = notifierPluginStatusGeneration
        let state: NotifierPluginStatus.State
        var runtime: NotifierPluginStatus.Runtime?
        var managedBy: String?
        var hermesName: String?
        var hermesID: String?
        var hostChannel: NotifierPluginHostChannel?
        do {
            let response = try await bridge.requestJSON(path: NotifierPluginStatus.path)
            state = NotifierPluginStatus.state(from: response)
            runtime = NotifierPluginStatus.runtime(from: response)
            managedBy = NotifierPluginStatus.managedBy(from: response)
            hermesName = NotifierPluginStatus.hermesName(from: response)
            hermesID = NotifierPluginStatus.hermesID(from: response)
            hostChannel = NotifierPluginHostChannel(from: response)
        } catch {
            state = NotifierPluginStatus.state(from: error)
        }
        // No capabilities route: a plugin older than 0.4, one the dashboard
        // doesn't serve, or none at all. Hermes' plugin list tells them apart.
        var hostCopy: NotifierPluginStatus.HostCopy?
        if state == .predatesCapabilities,
           let hub = try? await bridge.requestJSON(path: NotifierPluginStatus.pluginsHubPath, timeoutMilliseconds: 5_000) {
            hostCopy = NotifierPluginStatus.hostCopy(inPluginsHub: hub)
        }
        // A bridge swapped mid-request belongs to another host, and a failed
        // request says nothing new: keep the last real answer.
        guard bridge === dashboardTicketBridge, generation > notifierPluginStatusAcceptedGeneration,
              state != .unknown else { return }
        notifierPluginStatusAcceptedGeneration = generation
        let couldInviteLinkedPeople = canInviteLinkedPeople
        let couldAnswerRoomApprovals = canAnswerRoomApprovals
        // One write, and none when the host said the same again: every
        // read after a turn answers alike, and each write redrew whatever
        // reads AppState (#828). Skipping it is safe because the setter's
        // one unconditional step, PluginUpdateAsk.setActive, takes the
        // manager Remembered keeps, written below on every read; anything
        // added there that must run on each read belongs here instead.
        var next = notifierPlugin
        // A failed list read keeps what this host's list said before.
        next.hostCopy = state == .predatesCapabilities
            ? hostCopy ?? (next.state == .predatesCapabilities ? next.hostCopy : nil)
            : nil
        next.state = state
        next.runtime = runtime
        if generation > notifierPluginChannelToldGeneration { next.hostChannel = hostChannel }
        if let runtime {
            NotifierPluginStatus.Remembered.remember(
                signInEndsOnRestart: runtime.signInEndsOnRestart,
                reason: runtime.signInEndsOnRestartReason,
                for: activeDashboardID,
                in: defaults
            )
        }
        next.managedBy = NotifierPluginStatus.managedBy(
            after: state, reported: managedBy,
            before: next.managedBy ?? NotifierPluginStatus.Remembered.managedBy(for: activeDashboardID, in: defaults)
        )
        if next != notifierPlugin { notifierPlugin = next }
        // A call begun before the report landed holds its presence now.
        syncHermesCallPresence()
        NotifierPluginStatus.Remembered.remember(notifierPlugin.managedBy, for: activeDashboardID, in: defaults)
        NotifierPluginStatus.Remembered.remember(state, for: activeDashboardID, in: defaults)
        // Its Hermes' own name, for a dashboard whose address names nothing.
        if case .reported = state { noteDashboardHermesName(activeDashboardID, hermesName, hermesID: hermesID) }
        linkedRoomInvitesReported(before: couldInviteLinkedPeople, approvals: couldAnswerRoomApprovals)
        Task {
            await refreshLatestNotifierPluginVersion()
            // The stable version it read may be newer than the host's.
            await syncNotifierPluginChannel()
        }
        clearSettledNotifierPluginUpdateOutcome()
        // Calls declined or missed while this host was out of reach.
        deliverHermesCallOutcomes()
        // Bot Chat holds released as a dashboard was left, now it's back.
        if let dashboard = activeDashboardID { flushPendingVoiceCallLefts(for: dashboard) }
        // Whether calls can ring the Watch, for this host and profile.
        Task { await refreshWatchCallVoices() }
        // Settings Hermes may change: share them, take its requests.
        Task { await syncAgentSettings() }
        // Provider Configuration Profile: apply defaults/enforced settings and report version.
        Task { await syncConfigProfile(force: true) }
        // The new way of working goes on for this host, unless it chose.
        // Named now: by the time it runs another dashboard may be open.
        let reported = notifierPlugin, reportedBy = activeDashboardID
        Task { await turnOnManagedWork(on: reported, bridge: bridge, dashboard: reportedBy) }
        // Preferences shared with this profile's other devices.
        Task { await syncPreferences() }
        // The person's dictation words and corrections, one list per Hermes.
        Task { await connectDictationVocabulary() }
        // Confirmations Hermes is waiting on.
        Task { await syncPresentedScreens(everyProfile: true) }
        await provisionNotificationEncryption(bridge: bridge)
        // Notifications from this dashboard's profiles, without a pairing
        // code, after the rest so connecting doesn't wait on it.
        Task { await pairProfilesAutomatically(bridge: bridge) }
        // Health data catches up once this host is known to serve it.
        Task { await runHealthSync(reason: .connected) }
        // Location waiting to go to this host, and its host pass.
        Task { await locationHostConnected() }
        // The Pulse widget reads Pulse with its own pass (issue 2190).
        Task { await savePulseWidgetAccess() }
        // The Inbox widget reads the feeds with its own pass too.
        Task { await saveInboxWidgetAccess() }
        Task { await runPhoneSync(reason: .connected) }
        // Log to Hermes events that waited for this host.
        Task { await drainShortcutInbox() }
    }

    /// The plugin's capabilities answer read at the end of an update: it
    /// replaces the status right away, and any status read already on its
    /// way (asked of the old plugin) lands under it, so "Finish Update"
    /// doesn't linger until the next refresh (#299).
    func applyNotifierPluginReport(_ json: [String: Any]) {
        let state = NotifierPluginStatus.state(from: json)
        guard state != .unknown else { return }
        notifierPluginStatusGeneration += 1
        notifierPluginStatusAcceptedGeneration = notifierPluginStatusGeneration
        let couldInviteLinkedPeople = canInviteLinkedPeople
        let couldAnswerRoomApprovals = canAnswerRoomApprovals
        var next = notifierPlugin
        next.hostCopy = nil
        next.state = state
        next.runtime = NotifierPluginStatus.runtime(from: json)
        next.hostChannel = NotifierPluginHostChannel(from: json)
        if let runtime = next.runtime {
            NotifierPluginStatus.Remembered.remember(
                signInEndsOnRestart: runtime.signInEndsOnRestart,
                reason: runtime.signInEndsOnRestartReason,
                for: activeDashboardID,
                in: defaults
            )
        }
        next.managedBy = NotifierPluginStatus.managedBy(from: json)
        if next != notifierPlugin { notifierPlugin = next }
        // A call begun before the report landed holds its presence now.
        syncHermesCallPresence()
        NotifierPluginStatus.Remembered.remember(notifierPlugin.managedBy, for: activeDashboardID, in: defaults)
        NotifierPluginStatus.Remembered.remember(state, for: activeDashboardID, in: defaults)
        // An update that brings the name lands it with the report.
        noteDashboardHermesName(activeDashboardID, NotifierPluginStatus.hermesName(from: json),
                                hermesID: NotifierPluginStatus.hermesID(from: json))
        linkedRoomInvitesReported(before: couldInviteLinkedPeople, approvals: couldAnswerRoomApprovals)
        clearSettledNotifierPluginUpdateOutcome()
        // An update that stops (or starts) keeping feeds.
        syncInboxWidgetSources()
    }

    /// Settings home lists a plugin page while this dashboard's plugin
    /// hasn't answered yet (just switched or reconnecting) when it served
    /// it last time, so the rows don't shift when the answer comes. Only
    /// the list: each page reads the plugin's answer itself.
    func settingsListsPluginPage(_ shown: Bool, capability: String) -> Bool {
        if shown { return true }
        guard notifierPlugin.state == .unknown else { return false }
        return NotifierPluginStatus.Remembered.capabilities(for: activeDashboardID, in: defaults).contains(capability)
    }

    /// Reads the latest and stable plugin versions (saved, then from GitHub
    /// at most hourly), so a plugin release is offered without a new
    /// Conduit build.
    private func refreshLatestNotifierPluginVersion() async {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if latestNotifierPluginVersion == nil, let saved = NotifierPluginLatestVersion.cached(in: defaults) {
            applyLatestNotifierPluginVersion(saved)
        }
        if stableNotifierPluginVersion == nil, let saved = NotifierPluginLatestVersion.cachedStable(in: defaults) {
            applyStableNotifierPluginVersion(saved)
        }
        if notifierPluginChangelog == nil, let saved = NotifierPluginChangelog.cached(in: defaults) {
            notifierPluginChangelog = saved
        }
        guard let fetched = await NotifierPluginLatestVersion.refresh(defaults: defaults) else { return }
        if let latest = fetched.latest { applyLatestNotifierPluginVersion(latest) }
        if let stable = fetched.stable { applyStableNotifierPluginVersion(stable) }
        if let changelog = fetched.changelog, changelog != notifierPluginChangelog { notifierPluginChangelog = changelog }
    }

    private func applyLatestNotifierPluginVersion(_ version: String) {
        latestNotifierPluginVersion = version
        guard notifierPlugin.latestVersion != version else { return }
        notifierPlugin.latestVersion = version
        clearSettledNotifierPluginUpdateOutcome()
    }

    private func applyStableNotifierPluginVersion(_ version: String) {
        stableNotifierPluginVersion = version
        guard notifierPlugin.stableVersion != version else { return }
        notifierPlugin.stableVersion = version
    }

    /// Settings > Conduit plugin > Update notices. Every saved dashboard is
    /// told, this one and those Conduit reaches now, the others as they
    /// next connect.
    func setNotifierPluginNoticeChannel(_ channel: NotifierPluginNoticeChannel) {
        notifierPluginNoticeChannel = channel
        defaults.set(channel.rawValue, forKey: NotifierPluginNoticeChannel.key)
        applyNotifierPluginNoticeChannel()
        dashboardsUntoldPluginChannel = Set(savedDashboardRegistry.dashboards.map(\.id)).union([activeDashboardID].compactMap { $0 })
        Task { await syncNotifierPluginChannel() }
        for id in otherCombinedDashboards.map(\.id) { Task { await syncOtherDashboardPluginChannel(id) } }
    }

    /// The saved dashboards the last choice hasn't reached yet.
    private(set) var dashboardsUntoldPluginChannel: Set<UUID> {
        get { Set((defaults.stringArray(forKey: NotifierPluginNoticeChannel.untoldKey) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString).sorted(), forKey: NotifierPluginNoticeChannel.untoldKey) }
    }

    /// Tells this dashboard's plugin which versions to install, when it
    /// should do something else than it does (`NotifierPluginHostChannel.change`).
    func syncNotifierPluginChannel() async {
        guard let bridge = dashboardTicketBridge, let dashboardID = activeDashboardID else { return }
        let answer = await tellNotifierPluginChannel(notifierPlugin, dashboardID: dashboardID) { body in
            try await bridge.requestJSON(path: NotifierPluginHostChannel.path, method: "POST", body: body)
        }
        guard let answer, bridge === dashboardTicketBridge else { return }
        notifierPluginChannelToldGeneration = notifierPluginStatusGeneration
        guard notifierPlugin.hostChannel != answer else { return }
        notifierPlugin.hostChannel = answer
        clearSettledNotifierPluginUpdateOutcome()
    }

    /// A dashboard's capabilities answer, read again when its plugin was told
    /// which versions to install meanwhile: the older answer names the
    /// channel it had before, and acting on that would tell it back.
    func pluginReport(of dashboardID: UUID, read: () async throws -> [String: Any]) async throws -> [String: Any] {
        while true {
            let told = pluginChannelTells[dashboardID]
            let response = try await read()
            if pluginChannelTells[dashboardID] == told { return response }
        }
    }

    func readKeptPluginReport(_ bridge: DashboardTicketBridge, of dashboardID: UUID) async throws -> [String: Any] {
        try await pluginReport(of: dashboardID) {
            try await readKeptDashboardJSON(bridge, path: NotifierPluginStatus.path)
        }
    }

    /// What the plugin on `dashboardID` keeps after it was told, or nil when
    /// there was nothing to tell it or it couldn't be: the next read asks
    /// again. One change at a time: a choice made while one is on its way is
    /// told after it, from what the host kept.
    func tellNotifierPluginChannel(_ status: NotifierPluginStatus, dashboardID: UUID,
                                   post: ([String: Any]) async throws -> [String: Any]) async -> NotifierPluginHostChannel? {
        guard var host = status.hostChannel, !status.isManaged,
              dashboardsBeingToldPluginChannel.insert(dashboardID).inserted else { return nil }
        defer { dashboardsBeingToldPluginChannel.remove(dashboardID) }
        var kept: NotifierPluginHostChannel?
        while true {
            let choice = notifierPluginNoticeChannel
            guard let change = host.change(to: choice, untold: dashboardsUntoldPluginChannel.contains(dashboardID),
                                           stable: status.stableVersionToHold), let body = change.body else {
                // A build that names no stable version can't tell it Stable yet.
                if choice.followsMain || status.stableVersionToHold != nil { dashboardsUntoldPluginChannel.remove(dashboardID) }
                return kept
            }
            guard let response = try? await post(body), let answer = NotifierPluginHostChannel(from: response) else { return kept }
            pluginChannelTells[dashboardID, default: 0] += 1
            kept = answer
            host = answer
            guard notifierPluginNoticeChannel != choice else {
                dashboardsUntoldPluginChannel.remove(dashboardID)
                return kept
            }
        }
    }

    private func applyNotifierPluginNoticeChannel() {
        let followsMain = notifierPluginNoticeChannel.followsMain
        let asksToUpdate = notifierPluginNoticeChannel.asksToUpdate
        guard notifierPlugin.followsMain != followsMain
                || notifierPlugin.asksToUpdate != asksToUpdate else { return }
        notifierPlugin.followsMain = followsMain
        notifierPlugin.asksToUpdate = asksToUpdate
    }

    /// Hands each of this dashboard's paired profiles an end-to-end
    /// encryption key for its notifications (#431), over this dashboard
    /// connection so the key never passes through the push relay. Runs on
    /// every connect and Settings > Notifications visit; pairings that
    /// already have a key are left alone.
    func provisionNotificationEncryption(bridge: DashboardTicketBridge) async {
        let notifications = PushNotificationService.shared
        guard case .reported(_, let capabilities) = notifierPlugin.state,
              capabilities.contains("e2e-notifications"),
              notifications.isEnabled,
              let dashboardID = activeDashboardID else { return }
        let names = Array(Set(profiles + [activeProfile])).sorted()
        await notifications.provisionEncryption(dashboardID: dashboardID, profiles: names) { [weak self] path, method, body in
            // A dashboard switch mid-run stops it: the key would belong to
            // the old dashboard's pairing.
            guard let self, bridge === self.dashboardTicketBridge, self.activeDashboardID == dashboardID else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await bridge.requestJSON(path: path, method: method, body: body)
        }
    }

    /// Settings > Notifications > Rotate: runs provisioning now on this
    /// dashboard's connection (a rotation waits for the next connect when
    /// there is none).
    func provisionNotificationEncryptionNow() async {
        guard let bridge = dashboardTicketBridge else { return }
        await provisionNotificationEncryption(bridge: bridge)
    }

    /// Provisioning now on every connected dashboard: the one on screen,
    /// then each other combined one through its kept connection. For a call
    /// this iPhone couldn't open, which can't say whose it was (issue 5499).
    func provisionNotificationEncryptionOnEveryDashboard() async {
        await provisionNotificationEncryptionNow()
        for (id, kept) in keptDashboardRuntimes where isInCombinedGroup(id) && id != activeDashboardID {
            _ = await askKeptPluginReport(id)
            guard case .reported(_, let capabilities) = kept.runtime.notifierPlugin.state,
                  capabilities.contains("e2e-notifications"),
                  PushNotificationService.shared.isEnabled,
                  let names = await keptDashboardProfileNames(id, kept) else { continue }
            await PushNotificationService.shared.provisionEncryption(dashboardID: id, profiles: names) { [weak self] path, method, body in
                // Let go, reconnected or brought on screen mid-run: its own
                // connect sets its keys up.
                guard let self, self.keptDashboardRuntimes[id]?.bridge === kept.bridge else {
                    throw DashboardTicketBridgeError.notReady
                }
                return try await kept.bridge.requestJSON(path: path, method: method, body: body)
            }
        }
    }
}
