//
//  GuestSettingsView.swift
//  Conduit
//
//  Guest settings (Settings mockup, stage 2 rows): Appearance, who's
//  sharing with this device, Leave, Join another invite, and connecting a
//  Hermes of one's own. Notifications and Voice come with stages 3 and 4.
//

import SwiftUI

struct GuestSettingsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var app: GuestApp
    var insideFullApp = false
    @State private var leaving: GuestAccess?
    @State private var joining = false

    var body: some View {
        NavigationStack {
            Form {
                if !insideFullApp {
                    Section(AppLocalization.string("Appearance")) {
                        Picker(AppLocalization.string("Theme"), selection: $appState.themePreference) {
                            Text("Dark").tag(ThemePreference.dark)
                            Text("Light").tag(ThemePreference.light)
                            Text("System").tag(ThemePreference.system)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section(AppLocalization.string("Shared with you", table: .rooms)) {
                    ForEach(app.store.all) { access in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: access.ownerName)
                            Text(verbatim: Self.botsLine(access))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(app.store.all) { access in
                    Section {
                        Button(role: .destructive) { leaving = access } label: {
                            Text(verbatim: Self.leaveTitle(access.ownerName))
                        }
                        .accessibilityIdentifier("guest.leave")
                    } footer: {
                        Text(verbatim: String(format: AppLocalization.string(
                            "Leaving signs you out of %1$@'s bots on this device; your chats stay with %2$@.", table: .rooms),
                                              access.ownerName, access.ownerName))
                    }
                }
                Section {
                    Button(AppLocalization.string("Join another invite", table: .rooms)) { joining = true }
                    if !insideFullApp {
                        Button(AppLocalization.string("Have your own Hermes? You can connect it too.", table: .rooms)) {
                            app.wantsOwnLogin = true
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(Text(AppLocalization.string("Settings")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
            .confirmationDialog(
                Text(verbatim: String(format: AppLocalization.string("Leave %@'s bots?", table: .rooms), leaving?.ownerName ?? "")),
                isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Leave", table: .rooms), role: .destructive) {
                    guard let access = leaving else { return }
                    leaving = nil
                    Task {
                        await app.leave(ownerInbox: access.ownerInbox)
                        if !app.hasAccess { dismiss() }
                    }
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) { leaving = nil }
            }
        }
        .sheet(isPresented: $joining) { GuestJoinView(app: app) }
    }

    /// "Furina, Zhongli": the bots this owner shares.
    static func botsLine(_ access: GuestAccess) -> String {
        access.bots.map(\.name).joined(separator: ", ")
    }

    static func leaveTitle(_ owner: String) -> String {
        String(format: AppLocalization.string("Leave %@'s bots", table: .rooms), owner)
    }
}
