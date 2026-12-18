//
//  AppState+KeptContextUploads.swift
//  Conduit
//
//  What this iPhone shares with Hermes (Phone: calendar, reminders, Focus
//  and status; Apple Health; Location) goes to the dashboard it was turned
//  on for, also while another combined dashboard is on screen: through
//  that one's kept connection, with no switch.
//

import Foundation

extension AppState {
    /// The bridge shared phone data goes through to `dashboardID`: the one
    /// on screen's, or a combined dashboard's kept connected beside it. Nil
    /// when neither is up (the pass then waits, or pauses until it's back).
    func contextUploadBridge(for dashboardID: UUID) -> DashboardTicketBridge? {
        if dashboardID == dashboardIDOnScreen { return runtimeOnScreen.dashboardTicketBridge }
        guard let kept = keptDashboardRuntimes[dashboardID], kept.runtime.isConnected else { return nil }
        return kept.bridge
    }

    /// A dashboard kept connected (signed in quietly, or back after a
    /// drop): a phone or health pass that paused because it wasn't up yet
    /// runs again, so sharing doesn't wait for the next unrelated pass.
    func resumeContextUploadsPaused(on dashboardID: UUID) {
        if phoneSync.state.pause == .otherDashboard, phoneSync.preferences.destination?.dashboardID == dashboardID {
            Task { [weak self] in _ = await self?.runPhoneSync(reason: .connected) }
        }
        if healthSync.state.pause == .otherDashboard, healthSyncPreferences.destination?.dashboardID == dashboardID {
            Task { [weak self] in _ = await self?.runHealthSync(reason: .connected) }
        }
    }
}
