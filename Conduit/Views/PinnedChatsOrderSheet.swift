//
//  PinnedChatsOrderSheet.swift
//  Conduit
//
//  Reorder pinned chats (issue 1354): a profile's pinned chats with drag
//  handles, from a pinned chat's touch-and-hold menu or the Pinned header.
//  It moves nothing else, so it can't catch a swipe or the menu, and it is
//  the way to reorder with VoiceOver and in the classic drawer.
//

import SwiftUI

/// Which pinned chats the sheet orders: one profile's, a far combined
/// dashboard's profile's, or All's combined Pinned section across hosts.
struct PinnedChatsOrderTarget: Identifiable, Equatable {
    enum Scope: Equatable {
        case profile(String)
        case combined
        case farProfile(dashboardID: UUID, profile: String)
    }

    let scope: Scope

    init(profile: String) {
        self.scope = .profile(profile)
    }

    init(scope: Scope) {
        self.scope = scope
    }

    var id: String {
        switch scope {
        case .profile(let profile): return "profile:\(profile)"
        case .combined: return "combined"
        case .farProfile(let dashboardID, let profile): return "far:\(dashboardID.uuidString):\(profile)"
        }
    }
}

struct PinnedChatsOrderSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .active
    let target: PinnedChatsOrderTarget

    init(target: PinnedChatsOrderTarget) {
        self.target = target
    }

    init(profile: String) {
        self.target = PinnedChatsOrderTarget(profile: profile)
    }

    var body: some View {
        let chats = appState.pinnedChatsForOrdering(target: target)
        NavigationStack {
            ConduitList {
                Section {
                    ForEach(Array(chats.enumerated()), id: \.element.combinedOrderRowID) { index, session in
                        HStack(spacing: 8) {
                            if let far = appState.combinedChatDashboard(session) {
                                CombinedDashboardBadge(dashboardID: far, size: 18)
                            }
                            Label(session.title, systemImage: appState.sessionCategory(for: session).iconName)
                                .lineLimit(2)
                        }
                        .accessibilityActions {
                            if index > 0 {
                                Button(AppLocalization.string("Move up")) {
                                    appState.movePinnedChats(chats, fromOffsets: [index], toOffset: index - 1)
                                }
                            }
                            if index < chats.count - 1 {
                                Button(AppLocalization.string("Move down")) {
                                    appState.movePinnedChats(chats, fromOffsets: [index], toOffset: index + 2)
                                }
                            }
                        }
                    }
                    .onMove { source, destination in
                        appState.movePinnedChats(chats, fromOffsets: source, toOffset: destination)
                    }
                } footer: {
                    Text(AppLocalization.string("Drag chats into the order you want. A chat you pin next goes on top.", table: .chat))
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(AppLocalization.string("Reorder pinned chats", table: .chat))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private extension SessionSummary {
    var combinedOrderRowID: String {
        "\(combinedDashboardID?.uuidString ?? "-")|\((profile ?? "").lowercased())|\(id)"
    }
}

extension View {
    /// A Pinned header's touch-and-hold menu and VoiceOver action, which
    /// open Reorder pinned chats while there are pins to put in order.
    @ViewBuilder
    func reorderPinnedChatsMenu(isOn: Bool, open: @escaping () -> Void) -> some View {
        if isOn {
            contextMenu {
                Button {
                    Haptics.selection()
                    // Next turn, as Rename: the sheet waits for the menu to close.
                    DispatchQueue.main.async { open() }
                } label: {
                    Label(AppLocalization.string("Reorder pinned chats", table: .chat), systemImage: "arrow.up.arrow.down")
                }
            }
            .accessibilityAction(named: Text(AppLocalization.string("Reorder pinned chats", table: .chat)), open)
        } else {
            self
        }
    }
}
