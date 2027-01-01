//
//  ConduitPluginViews.swift
//  Conduit
//
//  The Conduit plugin on the dashboard's host: Settings > Conduit plugin
//  (version, what it powers, Update or Install), the update notice over the
//  main screen, and the update's confirmation and progress
//  (AppState+NotifierPluginUpdate.swift).
//

import SwiftUI
import UIKit

/// One-line status for the Settings home row.
enum NotifierPluginSummary {
    @MainActor
    static func detail(_ status: NotifierPluginStatus, update: NotifierPluginUpdateState) -> String {
        if update.isInProgress { return AppLocalization.string("Updating…") }
        switch status.state {
        case .unknown:
            return AppLocalization.string("Not checked yet")
        case .predatesCapabilities:
            // A managed host has the plugin; this dashboard doesn't run it.
            if status.isNotServed || status.isManaged { return AppLocalization.string("Installed but not running") }
            return AppLocalization.string("Not installed or out of date", table: .notifications)
        case .reported:
            let version = status.runningVersion ?? status.version ?? "?"
            if status.updateAvailable { return AppLocalization.string("\(version) · Update available", table: .notifications) }
            if status.restartPending { return AppLocalization.string("\(version) · Restart to finish updating", table: .notifications) }
            // Not "up to date": a managed plugin can be behind; the host decides.
            if status.isManaged { return AppLocalization.string("\(version) · Managed by the host", table: .notifications) }
            return AppLocalization.string("\(version) · Up to date", table: .notifications)
        }
    }
}

/// The features Conduit uses from the plugin, by capability id, and what
/// the user calls them.
enum NotifierPluginFeature: CaseIterable {
    case chatTakeover, savedCalls, liveVoiceContext, geminiLive, qwenLive, gptLive, grokLive
    case encryptedNotifications, pairing, hermesCalls, agentSettings, healthSync, updates

    /// Every capability id the feature needs.
    var capabilities: [String] {
        switch self {
        case .chatTakeover: return ["session-takeover", "desktop-views"]
        case .savedCalls: return ["voice-sessions", "voice-tags", "voice-summary"]
        case .liveVoiceContext: return ["memory", "personality", "web-search"]
        case .geminiLive: return ["gemini-live"]
        case .qwenLive: return ["qwen-live"]
        case .gptLive: return ["gpt-live"]
        case .grokLive: return ["grok-live"]
        case .encryptedNotifications: return ["e2e-notifications"]
        case .pairing: return ["pairing"]
        case .hermesCalls: return ["hermes-calls"]
        case .agentSettings: return ["conduit-settings"]
        case .healthSync: return ["health-sync"]
        case .updates: return [NotifierPluginUpdater.selfRestartCapability]
        }
    }

    @MainActor
    var title: String {
        switch self {
        case .chatTakeover: return AppLocalization.string("Taking chats over from Hermes Desktop", table: .notifications)
        case .savedCalls: return AppLocalization.string("Saved voice calls", table: .notifications)
        case .liveVoiceContext: return AppLocalization.string("Memory, personality and web search in live voice", table: .notifications)
        case .geminiLive: return AppLocalization.string("Gemini Live")
        case .qwenLive: return AppLocalization.string("Qwen Live")
        case .gptLive: return AppLocalization.string("GPT-Live")
        case .grokLive: return AppLocalization.string("Grok Live")
        case .encryptedNotifications: return AppLocalization.string("Encrypted notifications", table: .notifications)
        case .pairing: return AppLocalization.string("Pairing from Conduit", table: .notifications)
        case .hermesCalls: return AppLocalization.string("Calls from Hermes")
        case .agentSettings: return AppLocalization.string("Let Hermes change settings")
        case .healthSync: return AppLocalization.string("Health data", table: .notifications)
        case .updates: return AppLocalization.string("Updates from Conduit", table: .notifications)
        }
    }

    func isServed(by status: NotifierPluginStatus) -> Bool {
        capabilities.allSatisfy { status.reports($0) }
    }
}

/// Settings > Conduit plugin.
struct ConduitPluginSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @State private var confirming = false
    @State private var showsCommands = false
    /// Starts true so the first render reads as checking, not as a failure.
    @State private var checking = true

    var body: some View {
        let status = appState.notifierPlugin
        let update = appState.activeNotifierPluginUpdate
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Conduit plugin"), symbol: "puzzlepiece.extension", tint: .conduitAura) {
                Text("The plugin on your Hermes host serves Conduit's notifications, live voice, calls from Hermes and more. Each dashboard's host has its own copy.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if appState.savedDashboardRegistry.dashboards.count > 1, let label = appState.savedDashboardRegistry.activeDashboardLabel {
                    SettingsMetricRow(label: AppLocalization.string("Dashboard"), value: label, lineLimit: 1)
                }
                SettingsMetricRow(
                    label: AppLocalization.string("Version"),
                    value: status.runningVersion ?? "—",
                    valueColor: status.updateRecommended || status.restartPending ? .orange : .secondary
                )
                Text(verbatim: statusText(status))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                // What the plugin can't do on this Hermes right now (its
                // `degraded` list), one line each.
                if case .reported = status.state {
                    ForEach(status.runtime?.degraded ?? [], id: \.self) { code in
                        Label {
                            Text(verbatim: NotifierPluginStatus.degradedText(code))
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("settings.plugin.degraded.\(code)")
                    }
                }
                if status.updateAvailable, let notes = NotifierPluginReleaseNotes(changelog: appState.notifierPluginChangelog, status: status) {
                    if let summary = notes.summary {
                        Text(verbatim: summary)
                            .scaledFont(.footnote)
                            .foregroundStyle(notes.hasSecurityFixes ? Color.orange : Color.secondary)
                    }
                    if !notes.changes.isEmpty {
                        DisclosureGroup {
                            NotifierPluginChangesList(changes: notes.changes)
                                .padding(.top, 8)
                        } label: {
                            Text(verbatim: AppLocalization.string("What's new in \(notes.version)", table: .notifications))
                                .scaledFont(.subheadline.weight(.semibold))
                        }
                        .accessibilityIdentifier("settings.plugin.whatsNew")
                    }
                }
                if showsAction(status, update: update) {
                    Button { confirming = true } label: {
                        Label(actionTitle(status), systemImage: "arrow.down.circle")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .frame(minHeight: 44)
                    }
                    .disabled(!appState.canUpdateNotifierPlugin)
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
                    .accessibilityIdentifier("settings.plugin.update")
                    if let blocker = appState.notifierPluginUpdateBlocker {
                        blockerText(blocker, identifier: "settings.plugin.updateBlocker")
                    }
                }
                NotifierPluginUpdateStatusView()
                // A held scan's Update Anyway says why it can't run now too (a call, a restart).
                if update.isScanHeld, let blocker = appState.notifierPluginUpdateBlocker {
                    blockerText(blocker, identifier: "settings.plugin.updateAnywayBlocker")
                }
            }

            OtherDashboardsPluginSection()

            ConduitSettingsSection(title: AppLocalization.string("Update notices", table: .notifications), symbol: "bell.badge", tint: .conduitAccent) {
                ConduitMenuPicker(
                    value: noticeChannel,
                    choices: NotifierPluginNoticeChannel.allCases.map { (id: $0, title: Self.title(of: $0)) },
                    onSelect: { channel in
                        Haptics.selection()
                        appState.setNotifierPluginNoticeChannel(channel)
                    }
                ) {
                    Text("Ask to update for").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("settings.plugin.notices")
                // A plugin that keeps the choice follows it for the whole
                // host, and Never can put it on the stable version too.
                SettingsScopeLine(status.hostChannel != nil ? .host : .device)
                Text(verbatim: noticeChannelDetail)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if let held = hostChannelDetail {
                    Text(verbatim: held)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                } else if !status.isManaged {
                    // A plugin that doesn't keep the choice: Hermes' own daily
                    // plugin update installs the newest version whichever one
                    // is made here (issue 5289).
                    Text(AppLocalization.string("This choice is only about Conduit's notices. Hermes may also update its plugins by itself, to the newest version. To turn that off, run hermes plugins auto-update off on the dashboard's host.", table: .notifications))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if case .reported = status.state {
                ConduitSettingsSection(title: AppLocalization.string("What it does here", table: .notifications), symbol: "checklist", tint: .conduitAccent) {
                    ForEach(NotifierPluginFeature.allCases, id: \.self) { feature in
                        let served = feature.isServed(by: status)
                        HStack(spacing: 10) {
                            Image(systemName: served ? "checkmark.circle.fill" : "minus.circle")
                                .foregroundStyle(served ? Color.green : Color.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: feature.title)
                                .scaledFont(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(Text(served
                            ? AppLocalization.string("Supported")
                            : status.isManaged ? AppLocalization.string("Not on this host") : AppLocalization.string("Update needed")))
                    }
                }
            }

            ConfigProfileSettingsSection(sync: appState.configProfile)
            // A managed host's plugin is the host's to update: no commands
            // that would replace the copy it pinned. Turning on a copy the
            // dashboard doesn't run replaces nothing, so those steps stay.
            if !status.isManaged || status.state == .predatesCapabilities {
                ConduitSettingsSection(title: AppLocalization.string("Do it manually", table: .notifications), symbol: "terminal", tint: .conduitAura) {
                    DisclosureGroup(isExpanded: $showsCommands) {
                        VStack(alignment: .leading, spacing: 12) {
                            if status.isNotServed || status.isManaged {
                                NotificationSetupCommand(step: 1, title: AppLocalization.string("Turn on the notifier", table: .notifications), command: "hermes plugins enable conduit_push")
                            } else if status.offersInstall {
                                NotificationSetupCommand(step: 1, title: AppLocalization.string("Install the notifier"), command: "hermes plugins install \(NotifierPluginStatus.repository) --enable")
                            } else {
                                NotificationSetupCommand(step: 1, title: AppLocalization.string("Update the notifier"), command: "hermes plugins update conduit_push")
                            }
                            NotificationSetupCommand(step: 2, title: AppLocalization.string("Restart the gateway"), command: "hermes gateway restart")
                            Text("Then restart the Hermes dashboard, so it serves the new plugin.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                    } label: {
                        Text("Run these on the dashboard's host when Conduit can't update it, such as on an older Hermes.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(Text(AppLocalization.string("Conduit plugin")))
        .notifierPluginUpdateConfirmation(isPresented: $confirming, install: isInstall(status))
        // The one-time manual update, and turning on an unserved copy: their
        // steps open by themselves.
        .onChange(of: status.needsManualUpdate(after: update) || status.isNotServed
                   || (status.isManaged && status.state == .predatesCapabilities), initial: true) { _, needed in
            if needed { showsCommands = true }
        }
        // Asked again on every visit and dashboard switch.
        .task(id: appState.activeDashboardID) {
            checking = true
            await appState.refreshNotifierPluginStatus()
            if !Task.isCancelled { checking = false }
        }
    }

    private static func title(of channel: NotifierPluginNoticeChannel) -> String {
        switch channel {
        case .everyVersion: return AppLocalization.string("Every new version", table: .notifications)
        case .stableOnly: return AppLocalization.string("Stable versions only", table: .notifications)
        case .never: return AppLocalization.string("Never")
        }
    }

    /// The choice as this dashboard keeps it (`NotifierPluginHostChannel`).
    private var noticeChannel: NotifierPluginNoticeChannel {
        appState.notifierPlugin.shownChannel(for: appState.notifierPluginNoticeChannel)
    }

    /// What the choice does to Hermes' own nightly plugin update here. Nil
    /// where the plugin doesn't keep one.
    private var hostChannelDetail: String? {
        switch appState.notifierPlugin.hostChannel {
        case .stable(let version):
            return AppLocalization.string("On this dashboard, Hermes' own nightly plugin update stops at \(version) until you update Conduit.", table: .notifications)
        case .latest:
            return AppLocalization.string("On this dashboard, Hermes' own nightly plugin update brings the newest version.", table: .notifications)
        case .unset, nil:
            return nil
        }
    }

    private var noticeChannelDetail: String {
        if appState.notifierPlugin.isManaged {
            return AppLocalization.string("This dashboard's host keeps the plugin up to date, so Conduit doesn't ask to update it here. This choice is for your other dashboards.", table: .notifications)
        }
        guard noticeChannel.asksToUpdate else {
            return AppLocalization.string("Conduit doesn't ask you to update, even for security fixes. An update you start still asks for its restart.", table: .notifications)
        }
        if appState.notifierPlugin.heldVersion != nil {
            return AppLocalization.string("Conduit asks you to update only to the stable plugin version.", table: .notifications)
        }
        return noticeChannel.followsMain
            ? AppLocalization.string("Conduit asks you to update whenever a new plugin version is out.", table: .notifications)
            : AppLocalization.string("Conduit asks you to update only when a plugin version is marked stable, or this app needs a newer one. You can still update here any time.", table: .notifications)
    }

    private func isInstall(_ status: NotifierPluginStatus) -> Bool {
        status.offersInstall
    }

    private func showsAction(_ status: NotifierPluginStatus, update: NotifierPluginUpdateState) -> Bool {
        // A held scan's row offers Update Anyway; a plain Update would only be held again.
        if case .scanHeld = update { return false }
        guard !update.isInProgress else { return false }
        return status.updateAvailable || status.restartPending
    }

    private func actionTitle(_ status: NotifierPluginStatus) -> String {
        if isInstall(status) { return AppLocalization.string("Install or Update", table: .notifications) }
        if status.restartPending && !status.updateAvailable { return AppLocalization.string("Finish Update") }
        return AppLocalization.string("Update to \(status.offeredVersion)", table: .notifications)
    }

    private func statusText(_ status: NotifierPluginStatus) -> String {
        switch status.state {
        case .unknown:
            return checking
                ? AppLocalization.string("Checking this dashboard's notifier…", table: .notifications)
                : appState.isConnected
                    ? AppLocalization.string("Couldn't reach this dashboard's notifier. Open this page again to retry.", table: .notifications)
                    : AppLocalization.string("Connect to this dashboard to check its notifier.", table: .notifications)
        case .predatesCapabilities:
            if status.isNotServed || status.isManaged {
                return AppLocalization.string("Installed on this dashboard's host, but the dashboard doesn't run it. Turn it on in Hermes, then restart the gateway and the dashboard.")
            }
            return AppLocalization.string("Missing or out of date on this dashboard's host, so features like taking chats over from Hermes Desktop won't work.")
        case .reported:
            if status.updateAvailable { return AppLocalization.string("Version \(status.offeredVersion) is available.") }
            if status.restartPending {
                return appState.notifierPluginOnlyDashboardLeft
                    ? AppLocalization.string("The new plugin is on the host, and only the dashboard still runs the old one. Restart the dashboard on the host once.")
                    : AppLocalization.string("The new plugin is on the host. Hermes needs a restart to use it.")
            }
            if let managedBy = status.managedBy { return NotifierPluginStatus.managedText(managedBy) }
            return AppLocalization.string("Up to date on this dashboard's host")
        }
    }

    /// Why an update can't run now, under the button that would start it:
    /// one look for both, Update and a held scan's Update Anyway (issue 3042).
    private func blockerText(_ blocker: String, identifier: String) -> some View {
        Text(verbatim: blocker)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(identifier)
    }
}

/// The other combined dashboards' plugins on Settings > Conduit plugin:
/// each one's version and Update, and Update All for every dashboard that
/// needs one, the one on screen included, with no switch (Eric, 2026-11-28).
struct OtherDashboardsPluginSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @State private var confirmingAll = false

    var body: some View {
        let others = appState.otherDashboardPluginRows
        if !others.isEmpty {
            let allCount = appState.otherDashboardsDueForPluginUpdate.count + (appState.screenDueForPluginUpdate ? 1 : 0)
            ConduitSettingsSection(title: AppLocalization.string("Other dashboards", table: .notifications), symbol: "square.stack.3d.up", tint: .conduitAccent) {
                Text(verbatim: AppLocalization.string("Your combined dashboards, each with its own copy of the plugin. Update them here without switching.", table: .notifications))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                ForEach(others) { dashboard in
                    OtherDashboardPluginRow(dashboard: dashboard)
                }
                if allCount > 1 {
                    Button { confirmingAll = true } label: {
                        Label(AppLocalization.string("Update All (\(allCount))", table: .notifications), systemImage: "arrow.down.circle")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .frame(minHeight: 44)
                    }
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.16))
                    .accessibilityIdentifier("settings.plugin.updateAll")
                    .confirmationDialog(
                        Text(AppLocalization.string("Update the plugin on every dashboard that needs it?", table: .notifications)),
                        isPresented: $confirmingAll,
                        titleVisibility: .visible
                    ) {
                        Button(AppLocalization.string("Update All", table: .notifications)) {
                            appState.updatePluginOnAllDashboards()
                        }
                        Button(AppLocalization.string("Cancel"), role: .cancel) {}
                    } message: {
                        // A notification comes only from a host that runs the update itself.
                        if appState.allDueForPluginUpdateRunOnHost {
                            Text(verbatim: AppLocalization.string("Each host updates its plugin, then restarts its gateway and dashboard once running chats finish. You'll get a notification as each one is done.", table: .notifications))
                        } else {
                            Text("Hermes updates the plugin, then restarts its gateway and dashboard once running chats finish. Chats and messaging channels reconnect by themselves.")
                        }
                    }
                }
            }
            // Asked on every visit, and as each one connects.
            .task(id: others.map { "\($0.id)\(appState.combinedDashboardStatus($0.id) == .live)" }.joined()) {
                await withTaskGroup(of: Void.self) { group in
                    for dashboard in others where appState.combinedDashboardStatus(dashboard.id) == .live
                        && appState.otherDashboardPlugins[dashboard.id]?.update.state.isInProgress != true {
                        group.addTask { await appState.readOtherDashboardPlugin(dashboard.id) }
                    }
                }
            }
        }
    }
}

/// One other combined dashboard's plugin: its name, version, what it waits
/// on, Update, and its run, as the dashboard on screen's shows them.
private struct OtherDashboardPluginRow: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let dashboard: SavedDashboard
    @State private var confirming = false

    var body: some View {
        let id = dashboard.id
        let status = appState.otherDashboardPluginStatus(id)
        let entry = appState.otherDashboardPlugins[id]
        let update = entry?.update.state ?? .idle
        let connection = appState.combinedDashboardStatus(id)
        VStack(alignment: .leading, spacing: 6) {
            SettingsMetricRow(
                label: dashboard.label,
                value: status.runningVersion ?? "—",
                valueColor: status.updateAvailable || status.restartPending ? .orange : .secondary,
                lineLimit: 1
            )
            Text(verbatim: line(status: status, connection: connection, checking: entry?.checking == true))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            // What its plugin can't do on its Hermes right now, as the
            // screen's lines say it.
            if case .reported = status.state, connection == .live || connection == nil {
                ForEach(status.runtime?.degraded ?? [], id: \.self) { code in
                    Label {
                        Text(verbatim: NotifierPluginStatus.degradedText(code))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
                }
            }
            if appState.otherDashboardPluginNeedsUpdate(id), !update.isInProgress, !update.isScanHeld {
                let restartOnly = status.restartPending && !status.updateAvailable
                Button { confirming = true } label: {
                    Text(verbatim: restartOnly
                         ? AppLocalization.string("Finish Update")
                         : AppLocalization.string("Update to \(status.offeredVersion)", table: .notifications))
                }
                .buttonStyle(.settings)
                .disabled(!appState.canUpdateOtherDashboardPlugin(id))
                .accessibilityIdentifier("settings.plugin.other.update")
                .confirmationDialog(
                    Text(restartOnly ? AppLocalization.string("Finish the update?", table: .notifications) : AppLocalization.string("Update the Conduit plugin?", table: .notifications)),
                    isPresented: $confirming,
                    titleVisibility: .visible
                ) {
                    Button(restartOnly ? AppLocalization.string("Restart Hermes", table: .notifications) : AppLocalization.string("Update and Restart Hermes", table: .notifications)) {
                        appState.updateOtherDashboardPlugin(id)
                    }
                    Button(AppLocalization.string("Cancel"), role: .cancel) {}
                } message: {
                    if restartOnly {
                        Text("The new plugin is already on the host. Hermes restarts its gateway and dashboard to run it, once running chats finish.")
                    } else if status.reports(NotifierPluginUpdater.selfUpdateCapability) {
                        Text("Hermes updates the plugin on the host, then restarts its gateway and dashboard once running chats finish. You can close Conduit: you'll get a notification when it's done.")
                    } else {
                        Text("Hermes updates the plugin, then restarts its gateway and dashboard once running chats finish. Chats and messaging channels reconnect by themselves.")
                    }
                }
            }
            // Why Update, or a held scan's Update Anyway, can't run now.
            if appState.otherDashboardPluginNeedsUpdate(id) || update.isScanHeld, !update.isInProgress,
               let blocker = appState.otherDashboardPluginUpdateBlocker(id), connection == .live {
                Text(verbatim: blocker).scaledFont(.footnote).foregroundStyle(.secondary)
            }
            if let row = NotifierPluginUpdateStatusView.row(for: update, plugin: status) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if let symbol = row.symbol {
                            Image(systemName: symbol).foregroundStyle(row.tint).accessibilityHidden(true)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: row.title)
                                .scaledFont(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if case .updating(let step) = update {
                                NotifierPluginUpdateProgress(step: step, startedAt: entry?.update.startedAt)
                            }
                            if let detail = row.detail, !detail.isEmpty {
                                Text(verbatim: detail)
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                    if update.isScanHeld {
                        Button(AppLocalization.string("Update Anyway")) {
                            appState.updateOtherDashboardPlugin(id, acceptScan: true)
                        }
                        .buttonStyle(.settings)
                        .disabled(!appState.canUpdateOtherDashboardPlugin(id))
                    }
                    if row.symbol != nil {
                        Button { appState.dismissOtherDashboardPluginUpdate(id) } label: {
                            Image(systemName: "xmark")
                                .scaledFont(.footnote.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text(AppLocalization.string("Dismiss")))
                    } else {
                        Button(AppLocalization.string("Cancel")) { appState.cancelOtherDashboardPluginUpdate(id) }
                            .buttonStyle(.settings)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // What its restart waits on, and Restart now, on that
                // dashboard through its kept connection, as the screen's.
                if case .updating(.restartingGateway(.draining)) = update {
                    GatewayWaitView(dashboard: id).padding(.leading, 28)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("settings.plugin.other.\(id.uuidString)")
    }

    private func line(status: NotifierPluginStatus, connection: CombinedDashboardStatus?, checking: Bool) -> String {
        if let connection, connection != .live { return connection.label }
        if connection == nil, appState.otherDashboardBridge(dashboard.id) == nil {
            return AppLocalization.string("Not connected. Open this dashboard to update it.", table: .notifications)
        }
        switch status.state {
        case .unknown:
            return checking
                ? AppLocalization.string("Checking this dashboard's notifier…", table: .notifications)
                : AppLocalization.string("Couldn't reach this dashboard's notifier.")
        case .predatesCapabilities:
            // A host that said it manages the plugin still does (its last
            // report's word, or the one remembered across launches).
            if let managedBy = status.managedBy ?? appState.pluginManagedBy(forDashboard: dashboard.id) {
                return NotifierPluginStatus.managedText(managedBy)
            }
            return AppLocalization.string("Missing or out of date on this host. Open this dashboard to install it.", table: .notifications)
        case .reported:
            // A managed host pins its own copy: nothing to install from Conduit.
            if status.predatesOneTapUpdate, let managedBy = status.managedBy { return NotifierPluginStatus.managedText(managedBy) }
            if status.predatesOneTapUpdate {
                return AppLocalization.string("Missing or out of date on this host. Open this dashboard to install it.", table: .notifications)
            }
            if status.updateAvailable { return AppLocalization.string("Version \(status.offeredVersion) is available.") }
            if status.restartPending { return AppLocalization.string("The new plugin is on the host. Hermes needs a restart to use it.") }
            if let managedBy = status.managedBy { return NotifierPluginStatus.managedText(managedBy) }
            return AppLocalization.string("Up to date", table: .notifications)
        }
    }
}

extension View {
    /// Asks before the plugin update runs: Hermes restarts its gateway and
    /// dashboard, so chats reconnect.
    func notifierPluginUpdateConfirmation(isPresented: Binding<Bool>, install: Bool) -> some View {
        modifier(NotifierPluginUpdateConfirmation(isPresented: isPresented, install: install))
    }
}

private struct NotifierPluginUpdateConfirmation: ViewModifier {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Binding var isPresented: Bool
    let install: Bool

    /// A managed host put the new plugin there itself: only the restarts
    /// run, as `updateNotifierPlugin` runs them.
    private var restartOnly: Bool { appState.notifierPlugin.updateRunsOnlyRestarts(install: install) }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            Text(restartOnly ? AppLocalization.string("Finish the update?", table: .notifications) : AppLocalization.string("Update the Conduit plugin?", table: .notifications)),
            isPresented: $isPresented,
            titleVisibility: .visible
        ) {
            Button(restartOnly ? AppLocalization.string("Restart Hermes", table: .notifications) : AppLocalization.string("Update and Restart Hermes", table: .notifications)) {
                appState.updateNotifierPlugin(install: install)
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            if restartOnly {
                Text("The new plugin is already on the host. Hermes restarts its gateway and dashboard to run it, once running chats finish.")
            } else if !install && appState.notifierPlugin.reports(NotifierPluginUpdater.selfUpdateCapability) {
                Text("Hermes updates the plugin on the host, then restarts its gateway and dashboard once running chats finish. You can close Conduit: you'll get a notification when it's done.")
            } else {
                Text("Hermes updates the plugin, then restarts its gateway and dashboard once running chats finish. Chats and messaging channels reconnect by themselves.")
            }
        }
    }
}

/// Where the plugin update stands. Shows nothing until one starts.
/// How far a running update is and how long it has run, so a long wait
/// (a restart, chats finishing) doesn't read as stuck.
struct NotifierPluginUpdateProgress: View {
    let step: NotifierPluginUpdateStep
    let startedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(step.number), total: Double(NotifierPluginUpdateStep.count))
                .tint(Color.conduitAura)
                .accessibilityHidden(true)
            // Ticks every second: the elapsed time is the sign it's alive.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(verbatim: Self.caption(step: step, elapsed: startedAt.map { context.date.timeIntervalSince($0) } ?? 0))
                    .scaledFont(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func caption(step: NotifierPluginUpdateStep, elapsed: TimeInterval) -> String {
        let time = Duration.seconds(max(0, elapsed.rounded(.down))).formatted(.time(pattern: .minuteSecond))
        // Ordinals, not counts: no plural rules apply.
        let current = String(step.number)
        let last = String(NotifierPluginUpdateStep.count)
        return AppLocalization.string("Step \(current) of \(last) · \(time)")
    }
}

struct NotifierPluginUpdateStatusView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Group {
            if let row = Self.row(for: appState.activeNotifierPluginUpdate, plugin: appState.notifierPlugin) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            if let symbol = row.symbol {
                                Image(systemName: symbol).foregroundStyle(row.tint).accessibilityHidden(true)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: row.title)
                                    .scaledFont(.subheadline.weight(.semibold))
                                    .fixedSize(horizontal: false, vertical: true)
                                if case .updating(let step) = appState.activeNotifierPluginUpdate {
                                    NotifierPluginUpdateProgress(step: step, startedAt: appState.notifierPluginUpdate.startedAt)
                                }
                                if let detail = row.detail, !detail.isEmpty {
                                    Text(verbatim: detail)
                                        .scaledFont(.footnote)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: 0)
                        if case .scanHeld = appState.activeNotifierPluginUpdate {
                            Button(AppLocalization.string("Update Anyway")) {
                                appState.updateNotifierPlugin(acceptScan: true)
                            }
                            .buttonStyle(.settings)
                            .disabled(!appState.canUpdateNotifierPlugin)
                            .accessibilityIdentifier("pluginUpdate.updateAnyway")
                        }
                        if row.symbol != nil {
                            Button { appState.dismissNotifierPluginUpdateOutcome() } label: {
                                Image(systemName: "xmark")
                                    .scaledFont(.footnote.weight(.semibold))
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text(AppLocalization.string("Dismiss")))
                        } else {
                            Button(AppLocalization.string("Cancel")) { appState.cancelNotifierPluginUpdate() }
                                .buttonStyle(.settings)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if case .updating(.restartingGateway(.draining)) = appState.activeNotifierPluginUpdate {
                        GatewayWaitView().padding(.leading, 28)
                    }
                }
                // The first step: the change from idle lands before this
                // row exists to see it.
                .onAppear {
                    guard case .updating = appState.activeNotifierPluginUpdate else { return }
                    AccessibilityNotification.Announcement(row.title).post()
                }
            }
        }
        // Held by the row, so only once it shows.
        .onChange(of: appState.activeNotifierPluginUpdate) { previous, state in
            let before = Self.row(for: previous, plugin: appState.notifierPlugin)
            guard let row = Self.row(for: state, plugin: appState.notifierPlugin),
                  row.title != before?.title || row.detail != before?.detail else { return }
            AccessibilityNotification.Announcement(row.title).post()
        }
    }

    struct Row {
        var title: String
        var detail: String?
        /// Nil while the update is still going: a spinner shows instead.
        var symbol: String?
        var tint: Color = .secondary
    }

    /// `plugin` is the dashboard's plugin as last reported: an update that
    /// fails or can't run on a plugin older than one-tap updates gets the
    /// one-time manual step, not a bare error.
    @MainActor
    static func row(for state: NotifierPluginUpdateState, plugin: NotifierPluginStatus) -> Row? {
        switch state {
        case .failed(let detail) where plugin.predatesOneTapUpdate:
            return firstManualUpdateRow(plugin: plugin, hermesDetail: detail)
        case .unsupported where plugin.predatesOneTapUpdate:
            return firstManualUpdateRow(plugin: plugin, hermesDetail: nil)
        case .idle:
            return nil
        case .updating(let step):
            return Row(title: title(for: step))
        case .updated(let version, let stashedEdits):
            return Row(
                title: version.map { AppLocalization.string("Conduit plugin \($0) is ready", table: .notifications) }
                    ?? AppLocalization.string("The Conduit plugin is up to date", table: .notifications),
                detail: stashedEdits ? NotifierPluginUpdater.stashedEditsNote : nil,
                symbol: "checkmark.circle.fill",
                tint: .green
            )
        case .needsDashboardRestart(let detail, false):
            // A host that restarted nothing (a plugin host, Hermes Desktop): both still run the
            // old plugin, and its own words say what to restart (notifier issue 1397).
            let onHost = AppLocalization.string("The new plugin is on the host. Hermes needs a restart to use it.")
            return Row(
                title: AppLocalization.string("Restart Hermes", table: .notifications),
                detail: detail.map { onHost + " " + $0 } ?? onHost,
                symbol: "clock.badge.exclamationmark",
                tint: .orange
            )
        case .needsDashboardRestart(let detail, true):
            // A host's refusal (Desktop, a plugin host) comes right after the gateway restart, so
            // "Restarting the gateway…" just showed: say that half is done and the dashboard is
            // what's left (notifier issue 774). Without one, say only what's left.
            return Row(
                title: AppLocalization.string("Restart the Hermes dashboard to finish", table: .notifications),
                detail: detail.map { AppLocalization.string("The gateway restarted and runs the new plugin. Only the dashboard still runs the old one.", table: .notifications) + " " + $0 }
                    ?? AppLocalization.string("The new plugin is on the host, and only the dashboard still runs the old one. Restart the dashboard on the host once."),
                symbol: "clock.badge.exclamationmark",
                tint: .orange
            )
        case .failed(let detail):
            return Row(
                title: AppLocalization.string("Couldn't update the Conduit plugin", table: .notifications),
                detail: detail,
                symbol: "exclamationmark.triangle.fill",
                tint: .red
            )
        case .scanHeld(let hold):
            return scanHeldRow(hold)
        case .runningOnHost:
            return Row(
                title: AppLocalization.string("Still updating on the host", table: .notifications),
                detail: AppLocalization.string("The update is still running on the host. You'll get a notification when it's done.", table: .notifications),
                symbol: "clock",
                tint: .secondary
            )
        case .unsupported:
            return Row(
                title: AppLocalization.string("This Hermes can't update plugins from Conduit", table: .notifications),
                detail: AppLocalization.string("Update Hermes, or run the commands under Do it manually.", table: .notifications),
                symbol: "exclamationmark.circle.fill",
                tint: .orange
            )
        }
    }

    /// Hermes' install scan held the update for confirmation: what it found,
    /// and that Update Anyway accepts it for this update only.
    @MainActor
    private static func scanHeldRow(_ hold: NotifierPluginScanHold) -> Row {
        let found = hold.findingCount == 0
            ? AppLocalization.string("Hermes' install scan on the host asks you to confirm this update.", table: .notifications)
            : AppLocalization.string("Hermes' install scan on the host asks you to confirm this update. Findings: \(hold.findingCount)", table: .notifications)
        let lines = hold.findingLines.map { "• \($0)" }
        let notShownCount = hold.findingCount - lines.count
        let more = notShownCount > 0 && !lines.isEmpty
            ? [AppLocalization.string("Not shown here: \(notShownCount)", table: .notifications)] : []
        let accept = AppLocalization.string("An older Hermes' scan often flags the plugin's own tests. Update Anyway accepts the scan for this update only; updating Hermes clears it for good.", table: .notifications)
        return Row(
            title: AppLocalization.string("Hermes held the update for your OK", table: .notifications),
            detail: ([found] + lines + more + [accept]).joined(separator: "\n"),
            symbol: "exclamationmark.shield.fill",
            tint: .orange
        )
    }

    @MainActor
    private static func firstManualUpdateRow(plugin: NotifierPluginStatus, hermesDetail: String?) -> Row {
        let why = plugin.version.map {
            AppLocalization.string("This dashboard's plugin (version \($0)) is older than one-tap updates. Run the steps under Do it manually on the host once. After that, Conduit updates it for you.", table: .notifications)
        } ?? AppLocalization.string("This dashboard's plugin is missing or older than one-tap updates. Run the steps under Do it manually on the host once. After that, Conduit updates it for you.", table: .notifications)
        let detail = hermesDetail.flatMap { $0.isEmpty ? nil : AppLocalization.string("Hermes said: \($0)", table: .notifications) }
        return Row(
            title: AppLocalization.string("Update the plugin on the host this once", table: .notifications),
            detail: [why, detail].compactMap { $0 }.joined(separator: "\n\n"),
            symbol: "terminal",
            tint: .orange
        )
    }

    @MainActor
    private static func title(for step: NotifierPluginUpdateStep) -> String {
        switch step {
        case .downloading: return AppLocalization.string("Downloading the plugin…", table: .notifications)
        case .installing: return AppLocalization.string("Installing the plugin…", table: .notifications)
        case .restartingGateway(let stage):
            return stage == .draining
                ? AppLocalization.string("Letting running tasks finish…")
                : AppLocalization.string("Restarting the gateway…", table: .notifications)
        case .waitingForChats(let count):
            return AppLocalization.string("Waiting for \(count) running chats to finish…", table: .notifications)
        case .restartingDashboard: return AppLocalization.string("Restarting the dashboard…", table: .notifications)
        case .reconnecting: return AppLocalization.string("Reconnecting…")
        }
    }
}

/// The update notice over the main screen: once per offered version, with
/// Update (after a confirmation) and Not now. While an update runs, it
/// shows its progress, then how it went.
struct NotifierPluginUpdateBanner: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @State private var confirming = false
    /// The notes as they were when What's New was tapped: an hourly
    /// changelog read can't empty the open sheet. The sheet is presented
    /// by this item, not a separate flag: a flag's sheet built its content
    /// before it saw the notes and opened blank.
    @State private var shownNotes: NotifierPluginReleaseNotes?

    /// The finished update's timer starts over when Conduit reconnects.
    private struct AutoDismissKey: Equatable {
        let update: NotifierPluginUpdateState
        let connected: Bool
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if appState.showsNotifierPluginUpdateNotice {
                banner
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: appState.showsNotifierPluginUpdateNotice)
        .notifierPluginUpdateConfirmation(isPresented: $confirming, install: isInstall)
        .sheet(item: $shownNotes) { notes in
            NotifierPluginChangesSheet(notes: notes)
        }
    }

    private var notes: NotifierPluginReleaseNotes? {
        NotifierPluginReleaseNotes(changelog: appState.notifierPluginChangelog, status: appState.notifierPlugin)
    }

    private var isInstall: Bool { appState.notifierPlugin.offersInstall }

    private var banner: some View {
        let update = appState.activeNotifierPluginUpdate
        let status = appState.notifierPlugin
        let row = NotifierPluginUpdateStatusView.row(for: update, plugin: status)
        let offer = appState.notifierPluginNoticeOffer
        // Updated on the host already: only the restart is left.
        let restartOnly = offer == .restart
        let offerText = switch offer {
        case .restart: AppLocalization.string("\(AppLocalization.string("Conduit plugin")) · Restart to finish updating", table: .notifications)
        // Out of date too, when the host couldn't list its plugins.
        case .install: status.hostCopy == .missing
            ? AppLocalization.string("\(AppLocalization.string("Conduit plugin")) · Not installed", table: .notifications)
            : AppLocalization.string("\(AppLocalization.string("Conduit plugin")) · Not installed or out of date", table: .notifications)
        case .update, .none: AppLocalization.string("Conduit plugin \(status.offeredVersion) is available", table: .notifications)
        }
        let text = row?.title ?? offerText
        return HStack(spacing: 10) {
            if row != nil, row?.symbol == nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: row?.symbol ?? "puzzlepiece.extension")
                    .foregroundStyle(row?.tint ?? Color.conduitAura)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: text)
                    .scaledFont(.subheadline)
                    .lineLimit(2)
                // When it came out and what's in it (#297, #300).
                if update == .idle, offer == .update, let notes {
                    let line = [notes.summary, notes.changes.isEmpty ? nil : AppLocalization.string("What's New", table: .notifications)]
                        .compactMap { $0 }.joined(separator: " · ")
                    if notes.changes.isEmpty, !line.isEmpty {
                        Text(verbatim: line)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    } else if !line.isEmpty {
                        Button {
                            shownNotes = notes
                        } label: {
                            Text(verbatim: line)
                                .scaledFont(.footnote)
                                .foregroundStyle(notes.hasSecurityFixes ? Color.orange : Color.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("pluginUpdate.whatsNew")
                    }
                }
                if case .updating(let step) = update {
                    NotifierPluginUpdateProgress(step: step, startedAt: appState.notifierPluginUpdate.startedAt)
                    if case .restartingGateway(.draining) = step {
                        GatewayWaitView()
                    }
                }
                if update == .runningOnHost, let detail = row?.detail {
                    Text(verbatim: detail)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if update != .idle, !update.isInProgress, let detail = row?.detail {
                    // Why it failed and what to do (Hermes' words, issue 1889); Settings shows it whole.
                    Text(verbatim: detail)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status.needsManualUpdate(after: update) {
                Button { appState.settingsLinkRequest = .plugin } label: {
                    Text(AppLocalization.string("Show Steps"))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .scaledFont(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("pluginUpdate.showSteps")
            }
            if case .scanHeld = update {
                Button { appState.updateNotifierPlugin(acceptScan: true) } label: {
                    Text(AppLocalization.string("Update Anyway"))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .scaledFont(.subheadline.weight(.semibold))
                    .disabled(!appState.canUpdateNotifierPlugin)
                    .accessibilityIdentifier("pluginUpdate.updateAnyway")
            }
            if update == .idle {
                Button { confirming = true } label: {
                    Text(restartOnly ? AppLocalization.string("Finish Update")
                        : offer == .install ? AppLocalization.string("Install") : AppLocalization.string("Update"))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .scaledFont(.subheadline.weight(.semibold))
                    .disabled(!appState.canUpdateNotifierPlugin)
                    .accessibilityIdentifier("pluginUpdate.update")
            }
            // While it runs, the same button stops following it.
            Button {
                if update.isInProgress {
                    appState.cancelNotifierPluginUpdate()
                } else {
                    appState.dismissNotifierPluginUpdateNotice()
                }
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(update.isInProgress ? AppLocalization.string("Cancel")
                : update == .idle ? AppLocalization.string("Not now") : AppLocalization.string("Dismiss")))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .conduitGlassSurface(cornerRadius: 18, tint: .conduitAura.opacity(0.08))
        // The notice and how it ended are announced; each step isn't.
        .task(id: update.isInProgress ? nil : text) {
            guard !update.isInProgress else { return }
            // How it ended, with why when it says (a failure's detail).
            let detail = update == .idle ? nil : row?.detail
            UIAccessibility.post(notification: .announcement,
                                 argument: [text, detail].compactMap { $0 }.joined(separator: ". "))
        }
        // A finished update leaves on its own once Conduit is connected
        // again; with VoiceOver on it stays until closed.
        .task(id: AutoDismissKey(update: update, connected: appState.isConnected)) {
            guard case .updated = update, appState.isConnected, !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled, appState.activeNotifierPluginUpdate == update { appState.dismissNotifierPluginUpdateOutcome() }
        }
    }
}

extension NotifierPluginStatus {
    /// The update ended in the one-time manual update: it failed or couldn't
    /// run on a plugin older than one-tap updates.
    func needsManualUpdate(after update: NotifierPluginUpdateState) -> Bool {
        switch update {
        case .failed, .unsupported: return predatesOneTapUpdate
        default: return false
        }
    }
}

/// What an update brings, from the plugin's changelog
/// (NotifierPluginChangelog): security fixes first, then fixes, then new
/// things, each with its version.
struct NotifierPluginChangesList: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let changes: [NotifierPluginChangelog.Change]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(NotifierPluginChangelog.Kind.allCases, id: \.self) { kind in
                let items = changes.filter { $0.kind == kind }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(Self.title(of: kind), systemImage: Self.symbol(of: kind))
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(kind == .security ? Color.orange : Color.primary)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(items) { change in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: change.version)
                                    .scaledFont(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(verbatim: change.text)
                                    .scaledFont(.footnote)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func title(of kind: NotifierPluginChangelog.Kind) -> String {
        switch kind {
        case .security: return AppLocalization.string("Security fixes", table: .notifications)
        case .fixes: return AppLocalization.string("Fixes")
        case .new: return AppLocalization.string("New and improved")
        }
    }

    private static func symbol(of kind: NotifierPluginChangelog.Kind) -> String {
        switch kind {
        case .security: return "lock.shield"
        case .fixes: return "wrench.and.screwdriver"
        case .new: return "sparkles"
        }
    }
}

/// What the update to the offered version brings, and when that version
/// came out, for the notice and Settings > Conduit plugin.
struct NotifierPluginReleaseNotes: Equatable, Identifiable {
    var version: String
    var id: String { version }
    var released: Date?
    var changes: [NotifierPluginChangelog.Change]

    var hasSecurityFixes: Bool { changes.contains { $0.kind == .security } }

    /// Nil when the changelog isn't read yet or names neither the date nor a change.
    init?(changelog: NotifierPluginChangelog?, status: NotifierPluginStatus) {
        guard let changelog else { return nil }
        version = status.offeredVersion
        released = changelog.released(version)
        // A host whose version isn't known gets what this build's floor
        // brought on, not the whole history.
        changes = changelog.updateChanges(after: status.runningVersion ?? status.version ?? NotifierPluginStatus.recommendedVersion,
                                          through: version)
        if released == nil && changes.isEmpty { return nil }
    }

    /// "Released Oct 22, 2026", plus whether security fixes are in it.
    @MainActor
    var summary: String? {
        var parts: [String] = []
        if let released {
            let day = released.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted,
                                                          locale: AppLocalization.formattingLocale,
                                                          timeZone: TimeZone(identifier: "UTC") ?? .current))
            parts.append(AppLocalization.string("Released \(day)", table: .notifications))
        }
        if hasSecurityFixes { parts.append(AppLocalization.string("Includes security fixes", table: .notifications)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The notes in full, from the notice's What's New.
struct NotifierPluginChangesSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let notes: NotifierPluginReleaseNotes

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let summary = notes.summary {
                        Text(verbatim: summary)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    NotifierPluginChangesList(changes: notes.changes)
                }
                .padding(16)
            }
            .navigationTitle(Text(verbatim: AppLocalization.string("What's new in \(notes.version)", table: .notifications)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
    }
}
