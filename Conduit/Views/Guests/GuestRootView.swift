//
//  GuestRootView.swift
//  Conduit
//
//  The guest app: what a device with guest access and no dashboard shows
//  (RootView, GuestRootRoute), and what Settings > Multiplayer > Shared
//  with you opens in the full app. Home, chats and settings for every
//  owner sharing bots with this device; no Hermes connection.
//

import SwiftUI

struct GuestRootView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var app: GuestApp
    /// The full app's Shared with you: Done closes it, and there's no "connect your own Hermes".
    var insideFullApp = false
    @Environment(\.dismiss) private var dismiss
    @State private var showsSettings = false
    @State private var joining = false

    @MainActor init(app: GuestApp? = nil, insideFullApp: Bool = false) {
        self.app = app ?? .shared
        self.insideFullApp = insideFullApp
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                if app.joined.isEmpty {
                    waiting
                } else {
                    GuestHomeView(app: app)
                }
            }
            .toolbar {
                if insideFullApp {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Done")) { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showsSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel(Text(AppLocalization.string("Settings")))
                    .accessibilityIdentifier("guest.settings")
                }
            }
        }
        .sheet(isPresented: $showsSettings) {
            GuestSettingsView(app: app, insideFullApp: insideFullApp)
                .environmentObject(appState)
        }
        .sheet(isPresented: $joining) {
            GuestJoinView(app: app)
        }
        .alert(item: $app.revokedNotice) { notice in
            Alert(title: Text(verbatim: notice.title), dismissButton: .default(Text(AppLocalization.string("OK"))))
        }
        .onAppear { app.refresh() }
    }

    /// A join that hasn't been welcomed yet (cut off, finishing in the background).
    private var waiting: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(AppLocalization.string("Finishing your join…", table: .rooms))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
            Button(AppLocalization.string("Join another invite", table: .rooms)) { joining = true }
                .scaledFont(.footnote)
        }
        .padding(24)
    }
}
