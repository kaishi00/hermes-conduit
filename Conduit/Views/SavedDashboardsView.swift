//
//  SavedDashboardsView.swift
//  Conduit
//
//  Settings > Connection > Saved Dashboards (#148): the multi-dashboard
//  management surface. Rows show each saved dashboard with its live state;
//  per-row actions are Switch (reusable auth exists), Sign In (none), and —
//  via the context menu — Sign Out of This Dashboard and Remove Dashboard.
//  Add Dashboard opens the Add a dashboard sheet (Views/Login).
//  All connection work is delegated to AppState.switchDashboard /
//  signOutDashboard / removeDashboard; this view owns no auth logic.
//

import SwiftUI

struct SavedDashboardsSettingsDetail: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let close: () -> Void

    @State private var rows: [SavedDashboardRowModel] = []
    @State private var isSwitchingTo: UUID?
    @State private var pendingRemoval: SavedDashboardRowModel?
    /// The dashboard Rename is open for, and the name being typed.
    @State private var renaming: SavedDashboardRowModel?
    @State private var newName = ""
    @State private var showsAddDashboard = false
    /// A switch picked during a call, waiting on the user's answer (issue 2390).
    @State private var pendingCallEndingSwitch: CallEndingSwitch?
    /// Ask Which Dashboard at Launch (#1908): AppState reads it as Conduit
    /// opens.
    @AppStorage(AppState.asksWhichDashboardAtLaunchKey) private var asksWhichDashboardAtLaunch = false

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(
                title: AppLocalization.string("Saved Dashboards"),
                symbol: "server.rack",
                tint: .conduitAura
            ) {
                Text(AppLocalization.string("Switch between your saved Hermes dashboards. Each dashboard keeps its own sign-in and cookies on this device. Touch and hold one to rename it.", table: .connection))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if appState.savedDashboardsUnsaved {
                    // The store refused the write (issue 4710): what's here may not be what opens next time.
                    Label(AppLocalization.string("Conduit couldn't save this list on this iPhone just now. It tries again with your next change and when you come back to Conduit.", table: .connection),
                          systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("settings.dashboards-unsaved")
                }
                ForEach(rows) { row in
                    rowView(row)
                }
                Button {
                    Haptics.selection()
                    addDashboard()
                } label: {
                    Label(AppLocalization.string("Add Dashboard", table: .connection), systemImage: "plus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 44)
                }
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.12))
                .accessibilityIdentifier("settings.add-dashboard")
                // An added address reaches the other devices; its sign-in doesn't.
                SettingsScopeLine(.synced)
                // Only with a choice to make.
                if rows.count > 1 {
                    Toggle(isOn: $asksWhichDashboardAtLaunch) {
                        Label("Ask Which Dashboard at Launch", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("settings.ask-dashboard-at-launch")
                    Text("When Conduit opens, your dashboards stay listed until you tap one, instead of signing in to the last one you used. A notification, a link, Siri, CarPlay, the Apple Watch or a call from Hermes still signs in on its own.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    combineDashboards
                }
            }
        }
        .navigationTitle("Saved Dashboards")
        .task { rebuildRows() }
        .onChange(of: appState.savedDashboardRegistry) { _, _ in rebuildRows() }
        .onChange(of: appState.isConnected) { _, _ in rebuildRows() }
        .onChange(of: appState.isConnecting) { _, _ in rebuildRows() }
        .confirmationDialog(
            AppLocalization.string("Remove Dashboard?", table: .connection),
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: Visibility.visible
        ) {
            Button(AppLocalization.string("Remove Dashboard", table: .connection), role: .destructive) {
                if let row = pendingRemoval {
                    removeDashboard(row)
                }
                pendingRemoval = nil
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {
                pendingRemoval = nil
            }
        } message: {
            Text("This dashboard's saved sign-in and cookies will be deleted from this device, and location, health and phone sharing with it stops. Its notifications stop coming to this device. Other dashboards are not affected.")
        }
        .alert(
            AppLocalization.string("Rename Dashboard", table: .connection),
            isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )
        ) {
            TextField(AppLocalization.string("Name"), text: $newName)
                .accessibilityIdentifier("settings.dashboard.name")
                // As long as Rename keeps, so what's typed is what's saved.
                .onChange(of: newName) { _, name in
                    if name.count > SavedDashboardLabel.maxLength { newName = String(name.prefix(SavedDashboardLabel.maxLength)) }
                }
            Button(AppLocalization.string("Save")) {
                if let row = renaming { appState.renameDashboard(row.dashboard.id, to: newName) }
                renaming = nil
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {
                renaming = nil
            }
        } message: {
            Text(AppLocalization.string("Its badge shows the name's first letter. Leave it empty to go back to the automatic name.", table: .connection))
        }
        .callEndingSwitchConfirmation($pendingCallEndingSwitch)
        // Adding a dashboard is a sheet over this page: Cancel leaves the
        // current dashboard and chat as they were.
        .sheet(isPresented: $showsAddDashboard) {
            AddDashboardSheet(onSignedIn: { close() })
                .environmentObject(appState)
        }
    }

    // MARK: - Combine Dashboards

    /// The combined group (multi-instance stage 3): a switch per saved
    /// dashboard. Two or more switched on stay connected while another is
    /// in use.
    private var combineDashboards: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Combine Dashboards", systemImage: "square.stack.3d.up")
                .scaledFont(.subheadline.weight(.semibold))
                .padding(.top, 6)
            ForEach(rows) { row in
                Toggle(isOn: Binding(
                    get: { row.dashboard.isCombined },
                    set: { appState.setDashboardCombined(row.dashboard.id, $0) }
                )) {
                    Text(verbatim: row.dashboard.label)
                }
                .accessibilityIdentifier("settings.combine-dashboard")
            }
            Text("Combined dashboards connect when Conduit opens, up to four at a time, and stay connected while you use another one, so switching between them is quick. One that needs you to sign in waits until you open it. Switch on two or more.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Rows

    private func rowView(_ row: SavedDashboardRowModel) -> some View {
        Button {
            Haptics.selection()
            if !row.isActive {
                switchTo(row)
            }
        } label: {
            SavedDashboardRowLabel(row: row, isSwitching: isSwitchingTo == row.dashboard.id)
                .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(row.isActive || isSwitchingTo != nil)
        .accessibilityIdentifier("settings.dashboard.row")
        .contextMenu {
            Button {
                Haptics.selection()
                newName = row.dashboard.isNamed ? row.dashboard.label : ""
                renaming = row
            } label: {
                Label(AppLocalization.string("Rename"), systemImage: "pencil")
            }
            Button {
                Haptics.selection()
                signOut(row)
            } label: {
                Label(AppLocalization.string("Sign Out of This Dashboard"), systemImage: "rectangle.portrait.and.arrow.right")
            }
            Button(role: .destructive) {
                pendingRemoval = row
            } label: {
                Label(AppLocalization.string("Remove Dashboard", table: .connection), systemImage: "trash")
            }
        }
    }

    // MARK: - Actions

    /// Rebuilds the row models. Keychain reads stay off the render path —
    /// this runs on task and registry/connection changes, mirroring the
    /// SettingsHome seeding pattern.
    private func rebuildRows() {
        rows = SavedDashboardRowModel.rows(appState)
    }

    private func switchTo(_ row: SavedDashboardRowModel) {
        appState.switchEndingCall(to: row.dashboard.label, dashboard: row.dashboard.id, pending: &pendingCallEndingSwitch) {
            startSwitch(to: row)
        }
    }

    private func startSwitch(to row: SavedDashboardRowModel) {
        let id = row.dashboard.id
        isSwitchingTo = id
        Task {
            await appState.switchDashboard(to: id)
            isSwitchingTo = nil
            // A switch that ends in the sign-in surface hands control to the
            // login card behind this sheet; dismiss so it is visible.
            if appState.showLogin { close() }
        }
    }

    private func addDashboard() {
        showsAddDashboard = true
    }

    private func signOut(_ row: SavedDashboardRowModel) {
        let wasActive = row.isActive
        appState.signOutDashboard(row.dashboard.id)
        rebuildRows()
        if wasActive { close() }
    }

    private func removeDashboard(_ row: SavedDashboardRowModel) {
        let wasActive = row.isActive
        let removed = appState.removeDashboard(row.dashboard.id)
        rebuildRows()
        // A removal the store refused keeps it, and the page says so.
        if removed, wasActive { close() }
    }
}

/// One saved dashboard as the switch lists show it (Settings > Saved
/// Dashboards and the Profiles sheet, #288 in the notifier repo).
struct SavedDashboardRowModel: Identifiable {
    let dashboard: SavedDashboard
    let isActive: Bool
    let hasReusableAuth: Bool
    var id: UUID { dashboard.id }

    /// Reads the Keychain: build these on task and on registry/connection
    /// changes, not while rendering.
    @MainActor
    static func rows(_ appState: AppState) -> [SavedDashboardRowModel] {
        appState.savedDashboardRegistry.dashboards.map { dashboard in
            let id = dashboard.id
            // As switching reads it: a password saved for another address
            // isn't this one's (issue 4710).
            let hasAuth = id == appState.activeDashboardID || appState.hasSavedSignIn(dashboardID: id)
            return SavedDashboardRowModel(
                dashboard: dashboard,
                isActive: id == appState.activeDashboardID,
                hasReusableAuth: hasAuth
            )
        }
    }
}

/// A saved dashboard row's contents: status dot, name, address, status
/// line, then a checkmark (active), a spinner (switching there) or the
/// action it takes (Switch / Sign In).
struct SavedDashboardRowLabel: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var notifications = PushNotificationService.shared
    let row: SavedDashboardRowModel
    let isSwitching: Bool

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    // Its badge, in a combined group, so a rename shows what it marks.
                    CombinedDashboardBadge(dashboardID: row.dashboard.id, size: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: row.dashboard.label)
                        .scaledFont(.subheadline.weight(.semibold))
                    if let quantumSafe = notificationsEncryption {
                        Image(systemName: quantumSafe ? "lock.shield.fill" : "lock.fill")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(quantumSafe
                                ? AppLocalization.string("Notifications end-to-end encrypted and quantum-safe", table: .connection)
                                : AppLocalization.string("Notifications end-to-end encrypted", table: .connection))
                    }
                }
                Text(verbatim: row.dashboard.normalizedURL)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(statusText)
                    .scaledFont(.caption2.weight(.medium))
                    .foregroundStyle(statusColor)
            }
            Spacer(minLength: 8)
            if row.isActive {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.conduitAccent)
                    .accessibilityLabel(AppLocalization.string("Active dashboard", table: .connection))
            } else if isSwitching {
                ProgressView()
            } else {
                Text(actionText)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.conduitAccent)
            }
        }
    }

    /// The active row says Connecting… until the socket is up, not until
    /// the switch ends: the switch still reads the chat list after that.
    static func showsConnecting(isConnecting: Bool, isSwitching: Bool, isConnected: Bool) -> Bool {
        isConnecting || (isSwitching && !isConnected)
    }

    private var statusText: String {
        if row.isActive {
            // Connected once the socket is up: the switch itself still
            // reads the chat list after that.
            if Self.showsConnecting(isConnecting: appState.isConnecting && appState.networkPathUsable, isSwitching: isSwitching, isConnected: appState.isConnected) {
                return AppLocalization.string("Connecting…")
            }
            return appState.isConnected
                ? AppLocalization.string("Connected")
                : AppLocalization.string("Disconnected")
        }
        // A combined dashboard beside the one on screen (stage 3c).
        if let status = appState.combinedDashboardStatus(row.dashboard.id) { return status.label }
        return row.hasReusableAuth
            ? AppLocalization.string("Saved")
            : AppLocalization.string("Sign In required", table: .connection)
    }

    /// Nil unless this dashboard's notifications are end-to-end encrypted;
    /// true when also quantum-safe (AppState.notificationsEncryption).
    /// Observing `notifications` redraws it when a key changes.
    private var notificationsEncryption: Bool? {
        appState.notificationsEncryption(of: row.dashboard.id)
    }

    private var actionText: String {
        row.hasReusableAuth
            ? AppLocalization.string("Switch")
            : AppLocalization.string("Sign In")
    }

    private var statusColor: Color {
        if row.isActive {
            if Self.showsConnecting(isConnecting: appState.isConnecting && appState.networkPathUsable, isSwitching: isSwitching, isConnected: appState.isConnected) {
                return .orange
            }
            return appState.isConnected ? .green : .red
        }
        switch appState.combinedDashboardStatus(row.dashboard.id) {
        case .live: return .green
        case .connecting, .signInNeeded: return .orange
        case .down: return .red
        case nil: break
        }
        return row.hasReusableAuth ? .secondary : .orange
    }
}
