//
//  SavedDashboardsSwitchSection.swift
//  Conduit
//
//  The saved dashboards at the top of the Chats bar's sheets: Profiles,
//  which the selected profile's chip opens, and Show in All, which the
//  selected All chip opens (issue 3903: from All there was no way to
//  another Hermes without picking one profile first). One tap moves to
//  another Hermes (#288 in the notifier repo), where it was a trip
//  through Settings > Saved Dashboards.
//

import SwiftUI

struct SavedDashboardsSwitchSection: View {
    @EnvironmentObject private var appState: AppState
    /// The saved dashboards, read by the sheet (Keychain reads stay off the
    /// render path).
    let rows: [SavedDashboardRowModel]
    /// Shown from All (its sheet): a switch carries All to the next
    /// dashboard. Profiles keeps the next dashboard's own choice.
    var carriesAllProfilesChats = false
    /// The dashboard a switch from this section is going to, shared with
    /// the sheet so its other rows wait it out.
    @Binding var switchingTo: UUID?
    /// Closes the sheet: it belongs to the outgoing dashboard's bar.
    let close: () -> Void
    /// The sheet closed for a switch once its dashboard connected; the
    /// switch's end doesn't close it again.
    @State private var closedForConnectedSwitch = false
    /// A pick made during a call, waiting on the user's answer (issue 2390).
    @State private var pendingCallEndingSwitch: CallEndingSwitch?

    /// Shown with two or more saved: with one there's nowhere to go.
    static func shows(_ rows: [SavedDashboardRowModel]) -> Bool {
        rows.count > 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved Dashboards")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    Button {
                        switchDashboard(to: row)
                    } label: {
                        SavedDashboardRowLabel(row: row, isSwitching: switchingTo == row.id)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(row.isActive || switchingTo != nil)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(row.isActive ? .isSelected : [])
                    .accessibilityIdentifier("profiles.dashboard.row")
                }
            }
            .conduitGlassSurface(cornerRadius: 20, tint: .clear)
        }
        // A switch closes the sheet once the dashboard is connected: its
        // chat list, and the chat it was in, keep coming in behind it
        // (a 600-chat list takes seconds), which the sheet held up.
        .onChange(of: appState.isConnected) { _, connected in closeOnSwitchedDashboardConnected(connected) }
        .callEndingSwitchConfirmation($pendingCallEndingSwitch)
    }

    private func switchDashboard(to row: SavedDashboardRowModel) {
        guard !row.isActive, switchingTo == nil else { return }
        Haptics.medium()
        appState.switchEndingCall(to: row.dashboard.label, dashboard: row.dashboard.id, pending: &pendingCallEndingSwitch) {
            startDashboardSwitch(to: row)
        }
    }

    private func startDashboardSwitch(to row: SavedDashboardRowModel) {
        guard !row.isActive, switchingTo == nil else { return }
        switchingTo = row.id
        // Picked from All, the next dashboard opens on its All too.
        if carriesAllProfilesChats { appState.carryAllProfilesChats(to: row.id) }
        Task {
            await appState.switchDashboard(to: row.id)
            switchingTo = nil
            // A switch that ends at sign-in shows the login behind it.
            if !closedForConnectedSwitch { close() }
        }
    }

    private func closeOnSwitchedDashboardConnected(_ connected: Bool) {
        guard Self.closesForConnectedSwitch(
            connected: connected,
            alreadyClosed: closedForConnectedSwitch,
            switchingTo: switchingTo,
            active: appState.activeDashboardID
        ) else { return }
        closedForConnectedSwitch = true
        close()
    }

    /// Closes once, when the dashboard a switch from this section is going
    /// to is the selected one and its socket is up; a switch that never
    /// connects (it failed, or another took over) leaves it to the switch's
    /// end.
    static func closesForConnectedSwitch(connected: Bool, alreadyClosed: Bool, switchingTo target: UUID?, active: UUID?) -> Bool {
        guard connected, !alreadyClosed, let target else { return false }
        return active == target
    }
}
