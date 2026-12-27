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
    /// Opened by a tapped notification, over whatever was on screen (GuestTapHost).
    var isTapScreen = false
    @Environment(\.dismiss) private var dismiss
    @State private var showsSettings = false
    @State private var joining = false

    @MainActor init(app: GuestApp? = nil, insideFullApp: Bool = false, isTapScreen: Bool = false) {
        self.app = app ?? .shared
        self.insideFullApp = insideFullApp
        self.isTapScreen = isTapScreen
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                if app.joined.isEmpty {
                    waiting
                } else {
                    GuestHomeView(app: app, isTapScreen: isTapScreen)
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
        .task {
            guard !insideFullApp else { return }
            WatchVoiceLink.shared.shareGuestOnly(accent: UserDefaults.standard.string(forKey: ConduitAccent.storageKey) ?? ConduitAccent.defaultValue.rawValue)
        }
        // A notification for the home: a new stack, so an open chat closes.
        .id(app.homeGeneration)
        .sheet(isPresented: $showsSettings) {
            GuestSettingsView(app: app, insideFullApp: insideFullApp)
                .environmentObject(appState)
        }
        .sheet(isPresented: $joining) {
            GuestJoinView(app: app)
        }
        // A tapped notification's chat opens under Settings or Join another invite: they go, so the chat is seen.
        .onChange(of: app.taps) { _, _ in
            showsSettings = false
            joining = false
        }
        .onAppear {
            if !isTapScreen { app.homesOnScreen += 1 }
            app.refresh()
        }
        .onDisappear {
            if !isTapScreen { app.homesOnScreen = max(0, app.homesOnScreen - 1) }
        }
    }

    static func joinFailure(_ access: GuestAccess) -> String {
        String(format: AppLocalization.string("Could not join: %@", table: .rooms), access.ownerName)
    }

    /// A pending join can still be retried from an invite or cancelled in Settings.
    private var waiting: some View {
        VStack(spacing: 14) {
            if app.store.all.contains(where: { !app.joinStopped($0) }) {
                ProgressView()
                Text(AppLocalization.string("Finishing your join…", table: .rooms))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(app.store.all.filter { app.joinStopped($0) }) { access in
                Text(verbatim: Self.joinFailure(access))
                    .scaledFont(.subheadline)
                    .accessibilityIdentifier("guest.join.stopped")
            }
            Button(AppLocalization.string("Join another invite", table: .rooms)) { joining = true }
                .scaledFont(.footnote)
        }
        .padding(24)
    }
}
