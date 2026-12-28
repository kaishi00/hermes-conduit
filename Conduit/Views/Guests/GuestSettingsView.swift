//
//  GuestSettingsView.swift
//  Conduit
//
//  Guest settings (Settings mockup, stage 2 rows): Appearance, who's
//  sharing with this device, Leave, Join another invite, and connecting a
//  Hermes of one's own. Stage 3 adds Notifications, per owner whose plugin
//  takes them; Voice comes with stage 4, What bots can see with stage 6.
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
    /// Owners whose Notifications switch is being turned on or off now.
    @State private var turning: Set<String> = []
    @State private var notificationError: [String: String] = [:]
    @ObservedObject private var watch = WatchVoiceLink.shared
    /// Owners whose Apple Watch switch is being turned off now.
    @State private var turningWatch: Set<String> = []
    @State private var watchError: [String: String] = [:]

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
                Section {
                    ForEach(app.store.all) { access in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: access.ownerName)
                            Text(verbatim: Self.botsLine(access))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(AppLocalization.string("Shared with you", table: .rooms))
                } footer: {
                    // By the name Siri was given.
                    if let bot = SharedBotCatalog.current().first {
                        Text(verbatim: Self.elsewhereCaption(bot.name))
                    }
                }
                ForEach(app.joined.filter(\.takesPush)) { access in
                    Section {
                        Toggle(AppLocalization.string("Notifications"), isOn: Binding(
                            get: { GuestNotifications.isOn(access, push: PushNotificationService.shared) },
                            set: { on in setNotifications(on, for: access.ownerInbox) }
                        ))
                        .disabled(turning.contains(access.ownerInbox) || app.session(ownerInbox: access.ownerInbox) == nil)
                        .accessibilityIdentifier("guest.notifications")
                    } header: {
                        if app.joined.filter(\.takesPush).count > 1 { Text(verbatim: access.ownerName) }
                    } footer: {
                        Text(verbatim: notificationError[access.ownerInbox] ?? Self.notificationsCaption(access))
                    }
                }
                // Still there with the Watch unpaired, to end its access.
                ForEach(app.joined.filter { $0.takesWatch && (watch.isWatchAppInstalled || $0.watchEpoch != nil) }) { access in
                    Section {
                        Toggle(isOn: Binding(
                            get: { access.watchEpoch != nil },
                            set: { on in setWatch(on, for: access) }
                        )) { Text(verbatim: "Apple Watch") }
                        .disabled(turningWatch.contains(access.ownerInbox) || app.session(ownerInbox: access.ownerInbox) == nil)
                        .accessibilityLabel(Text(verbatim: GuestWatchText.label(access, of: app.joined.filter(\.takesWatch).count)))
                        .accessibilityIdentifier("guest.watch")
                    } header: {
                        if app.joined.filter(\.takesWatch).count > 1 { Text(verbatim: access.ownerName) }
                    } footer: {
                        Text(verbatim: watchError[access.ownerInbox] ?? GuestWatchText.caption(access))
                    }
                }
                if app.joined.contains(where: \.takesPhone) {
                    Section {
                        NavigationLink(AppLocalization.string("What bots can see", table: .rooms)) {
                            GuestPhoneSettingsView(app: app, desk: app.phone)
                        }
                        .accessibilityIdentifier("guest.phone")
                    } footer: {
                        Text(AppLocalization.string("Your calendar, reminders and location, if you allow it.", table: .rooms))
                    }
                }
                ForEach(app.store.all) { access in
                    Section {
                        Button(role: .destructive) { leaving = access } label: {
                            Text(verbatim: access.isJoined ? Self.leaveTitle(access.ownerName) : Self.cancelJoinTitle(access.ownerName))
                        }
                        .accessibilityIdentifier("guest.leave")
                    } footer: {
                        if access.isJoined {
                            Text(verbatim: String(format: AppLocalization.string(
                                "Leaving signs you out of %1$@'s bots on this device; your chats stay with %2$@.", table: .rooms),
                                                  access.ownerName, access.ownerName))
                        } else if app.joinStopped(access) {
                            Text(verbatim: GuestRootView.joinFailure(access))
                        } else {
                            Text(verbatim: String(format: AppLocalization.string(
                                "Stops this device from finishing its join to %@.", table: .rooms), access.ownerName))
                        }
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
                Text(verbatim: leaving.map { $0.isJoined
                    ? String(format: AppLocalization.string("Leave %@'s bots?", table: .rooms), $0.ownerName)
                    : Self.cancelJoinQuestion($0.ownerName) } ?? ""),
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

    private func setNotifications(_ on: Bool, for owner: String) {
        guard let session = app.session(ownerInbox: owner), !turning.contains(owner) else { return }
        turning.insert(owner)
        notificationError[owner] = nil
        Task {
            if on {
                notificationError[owner] = await GuestNotifications.turnOn(session, push: PushNotificationService.shared)
            } else {
                await GuestNotifications.turnOff(session, push: PushNotificationService.shared)
            }
            turning.remove(owner)
        }
    }

    private func setWatch(_ on: Bool, for access: GuestAccess) {
        let owner = access.ownerInbox
        guard let session = app.session(ownerInbox: owner), !turningWatch.contains(owner) else { return }
        watchError[owner] = nil
        guard !on else {
            // With their access just ended, nothing was tried: "Couldn't save" would be wrong.
            if !session.turnWatchOn(), session.isLive { watchError[owner] = AppLocalization.string("Couldn't save") }
            return
        }
        turningWatch.insert(owner)
        Task {
            do { try await session.turnWatchOff() } catch {
                watchError[owner] = GuestWatchText.offFailed(access, code: (error as? GuestRequestError)?.code)
            }
            turningWatch.remove(owner)
        }
    }

    /// "Get a notification for replies and questions from Furina and Zhongli."
    static func notificationsCaption(_ access: GuestAccess) -> String {
        let names = ListFormatter.localizedString(byJoining: access.bots.map(\.name))
        return String(format: AppLocalization.string("Get a notification for replies and questions from %@.", table: .rooms), names)
    }

    /// How to reach a shared bot from outside Conduit.
    static func elsewhereCaption(_ bot: String) -> String {
        String(format: AppLocalization.string("Say “Ask %@ in Conduit” to Siri, or share a photo, link or text to a bot from another app.", table: .rooms), bot)
    }

    /// "Furina, Zhongli": the bots this owner shares.
    static func botsLine(_ access: GuestAccess) -> String {
        access.bots.isEmpty ? AppLocalization.string("No bots shared", table: .rooms)
            : access.bots.map(\.name).joined(separator: ", ")
    }

    static func leaveTitle(_ owner: String) -> String {
        String(format: AppLocalization.string("Leave %@'s bots", table: .rooms), owner)
    }

    /// A join that never finished isn't bots the guest is leaving.
    static func cancelJoinTitle(_ owner: String) -> String {
        String(format: AppLocalization.string("Cancel joining %@'s bots", table: .rooms), owner)
    }

    static func cancelJoinQuestion(_ owner: String) -> String {
        String(format: AppLocalization.string("Cancel joining %@'s bots?", table: .rooms), owner)
    }
}
