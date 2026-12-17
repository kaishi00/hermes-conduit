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
        guard let kept = keptDashboardRuntimes[dashboardID], runtime(for: dashboardID)?.isConnected == true else { return nil }
        return kept.bridge
    }
}
