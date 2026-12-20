//
//  OwnerGuestsSection.swift
//  Conduit
//
//  Settings > Multiplayer > Guests: who the owner shares bots with, and a
//  guest's detail with every setting the plugin keeps for them, including
//  "Can run commands and schedule jobs" (off by default, Eric 2026-12-19).
//

import SwiftUI

struct OwnerGuestsSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @StateObject private var model: OwnerGuestsModel
    @State private var inviting = false
    @AppStorage(RoomLinkName.storageKey) private var roomName = ""

    init(client: GuestsClient) {
        _model = StateObject(wrappedValue: OwnerGuestsModel(client: client))
    }

    private var ownBots: [GuestBot] {
        appState.botRoster.filter { !$0.isHiddenByMeta }.map { GuestBot(id: $0.name, name: $0.displayLabel) }
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Guests", table: .rooms), symbol: "person.2.badge.key", tint: .conduitAccent) {
            Text(AppLocalization.string("People you share bots with. They chat from Conduit on their own phone, with no Hermes of their own.",
                                        table: .rooms))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = model.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill").scaledFont(.footnote).foregroundStyle(.orange)
            }
            ForEach(model.guests) { guest in
                NavigationLink {
                    OwnerGuestDetailView(model: model, guestID: guest.id, ownBots: ownBots, owner: roomName)
                } label: {
                    OwnerGuestRow(guest: guest, bots: ownBots)
                }
                .accessibilityIdentifier("multiplayer.guest")
            }
            Button {
                inviting = true
            } label: {
                Label(AppLocalization.string("Share with a guest"), systemImage: "person.badge.plus")
            }
            .accessibilityIdentifier("multiplayer.share-with-guest")
        }
        .task {
            await model.load()
            if model.loadError == nil, let dashboard = appState.activeDashboardID {
                appState.guestPrivateSessions[dashboard] = model.privateSessions
            }
        }
        .sheet(isPresented: $inviting, onDismiss: { Task { await model.load() } }) {
            ShareWithGuestSheet(model: ShareWithGuestModel(bot: nil, allBots: ownBots, client: model.client,
                                                           owner: roomName.isEmpty ? nil : roomName))
                .environmentObject(appState)
        }
    }
}

struct OwnerGuestRow: View {
    let guest: OwnerGuest
    let bots: [GuestBot]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: guest.name).scaledFont(.body.weight(.medium))
            Text(verbatim: OwnerGuestRow.summary(guest, bots: bots))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                if let seen = guest.lastSeen {
                    HStack {
                        Text(verbatim: AppLocalization.string("Last seen", table: .rooms))
                        Text(seen, style: .relative)
                    }.accessibilityElement(children: .combine)
                }
                Text(verbatim: OwnerGuestsModel.usageLine(guest))
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// "Furina, Zhongli · Shared"
    static func summary(_ guest: OwnerGuest, bots: [GuestBot]) -> String {
        let names = guest.bots.map { id in bots.first { $0.id == id }?.name ?? id }
        return names.joined(separator: ", ") + " · " + OwnerGuestsModel.modeName(guest.mode)
    }
}

struct OwnerGuestDetailView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: OwnerGuestsModel
    let guestID: String
    let ownBots: [GuestBot]
    let owner: String
    @State private var name = ""
    @State private var revoking = false
    @State private var deleteChats = false
    @State private var removing: OwnerGuest.Device?
    @State private var invitingDevice = false

    private func chatDescription(_ guest: OwnerGuest) -> String {
        let first = guest.bots.first ?? ""
        let bot = guest.bots.count == 1 ? ownBots.first { $0.id == first }?.name ?? first
            : AppLocalization.string("these bots", table: .rooms)
        return ShareWithGuestModel.modeText(guest.mode, guest: guest.name, bot: bot, multiple: guest.bots.count > 1)
    }

    private func deviceName(_ device: OwnerGuest.Device?) -> String {
        guard let device, !device.name.isEmpty else { return AppLocalization.string("A device", table: .rooms) }
        return device.name
    }

    var body: some View {
        Group {
            if let guest = model.guest(guestID) {
                form(guest)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .navigationTitle(Text(verbatim: model.guest(guestID)?.name ?? ""))
        .onAppear { name = model.guest(guestID)?.name ?? "" }
    }

    @ViewBuilder
    private func form(_ guest: OwnerGuest) -> some View {
        Form {
            if let error = model.errors[guestID] {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            if let stopping = model.stillStopping[guestID] {
                Section {
                    Text(verbatim: stopping)
                    Button(AppLocalization.string("Try again"), role: .destructive) { Task { await model.stopAgain(guestID) } }
                        .disabled(model.working.contains(guestID))
                        .accessibilityIdentifier("guest.stop-again")
                }
            }
            Section(AppLocalization.string("Name")) {
                TextField(AppLocalization.string("Guest's name", table: .rooms), text: $name)
                    .onSubmit { Task { await model.setName(guestID, name) } }
                    .submitLabel(.done)
                    .accessibilityIdentifier("guest.name")
            }
            GuestGrantsSection(model: model, checks: model.checks, guest: guest, ownBots: ownBots)
            Section {
                Picker(AppLocalization.string("Chats"), selection: Binding(
                    get: { guest.mode }, set: { mode in Task { await model.setMode(guestID, mode) } })) {
                    Text(AppLocalization.string("Shared", table: .rooms)).tag(GuestMode.shared)
                    Text(AppLocalization.string("Private")).tag(GuestMode.privateChats)
                }
                .accessibilityIdentifier("guest.mode")
            } footer: {
                Text(verbatim: chatDescription(guest))
                Text(verbatim: String(format: AppLocalization.string("Applies to %@'s new chats.", table: .rooms), guest.name))
            }
            Section {
                Picker(AppLocalization.string("Daily limit", table: .rooms), selection: Binding(
                    get: { guest.capPerDay }, set: { limit in Task { await model.setDailyLimit(guestID, limit) } })) {
                    ForEach(OwnerGuestsModel.dailyLimits, id: \.self) { limit in
                        Text(verbatim: OwnerGuestsModel.dailyLimitName(limit)).tag(limit)
                    }
                }
                .accessibilityIdentifier("guest.limit")
            }
            Section {
                Toggle(AppLocalization.string("Can run commands and schedule jobs", table: .rooms), isOn: Binding(
                    get: { guest.commands }, set: { on in Task { await model.setCommands(guestID, on) } }))
                    .accessibilityIdentifier("guest.commands")
            } header: {
                Text(AppLocalization.string("Permissions", table: .rooms))
            } footer: {
                Text(verbatim: OwnerGuestsModel.commandsCaption(guest.name))
            }
            if !guest.allowed.isEmpty {
                Section(AppLocalization.string("Always allowed")) {
                    ForEach(guest.allowed, id: \.self) { allowed in
                        VStack(alignment: .leading, spacing: 6) {
                            VStack(alignment: .leading) {
                                Text(verbatim: allowed.pattern).scaledFont(.footnote.monospaced())
                                Text(verbatim: ownBots.first { $0.id == allowed.bot }?.name ?? allowed.bot)
                                    .scaledFont(.caption).foregroundStyle(.secondary)
                            }
                            Button(AppLocalization.string("Clear"), role: .destructive) { Task { await model.clearAllowed(guestID, allowed) } }
                                .buttonStyle(.settingsDestructive)
                                .accessibilityValue(Text(verbatim: "\(allowed.bot): \(allowed.pattern)"))
                                .accessibilityIdentifier("guest.clear.\(allowed.bot)")
                        }
                    }
                }
            }
            Section(AppLocalization.string("Devices", table: .rooms)) {
                ForEach(guest.devices) { device in
                    let label = deviceName(device)
                    VStack(alignment: .leading, spacing: 6) {
                        VStack(alignment: .leading) {
                            Text(verbatim: label)
                            if let seen = device.lastSeen {
                                HStack(spacing: 4) {
                                    Text(verbatim: AppLocalization.string("Last seen", table: .rooms))
                                    Text(seen, style: .relative)
                                }
                                .scaledFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button(AppLocalization.string("Remove device", table: .rooms), role: .destructive) { removing = device }
                            .buttonStyle(.settingsDestructive)
                            .disabled(model.working.contains(guestID))
                            .accessibilityValue(Text(verbatim: label))
                            .accessibilityIdentifier("guest.remove.\(device.id)")
                    }
                }
                Button(AppLocalization.string("Invite another device", table: .rooms)) { invitingDevice = true }
                    .accessibilityIdentifier("guest.invite-device")
            }
            Section(AppLocalization.string("Revoke", table: .rooms)) {
                Toggle(String(format: AppLocalization.string("Also delete %@'s private chats", table: .rooms), guest.name), isOn: $deleteChats)
                    .accessibilityIdentifier("guest.delete-chats")
                Button(AppLocalization.string("Revoke", table: .rooms), role: .destructive) { revoking = true }
                    .disabled(model.working.contains(guestID))
                    .accessibilityIdentifier("guest.revoke")
            }
        }
        .alert(Text(verbatim: String(format: AppLocalization.string("Stop sharing with %@?", table: .rooms), guest.name)),
               isPresented: $revoking) {
            Button(AppLocalization.string("Revoke", table: .rooms), role: .destructive) {
                Task { if await model.revoke(guestID, deletePrivateChats: deleteChats) { dismiss() } }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalization.string("Their devices are signed out at once and any reply they're waiting on stops.", table: .rooms))
        }
        .confirmationDialog(
            Text(verbatim: String(format: AppLocalization.string("Remove %@?"), deviceName(removing))),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Remove device", table: .rooms), role: .destructive) {
                guard let device = removing else { return }
                removing = nil
                Task { await model.removeDevice(guestID, device: device.id) }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { removing = nil }
        }
        .sheet(isPresented: $invitingDevice) {
            ShareWithGuestSheet(model: ShareWithGuestModel(bot: nil, allBots: ownBots, client: model.client,
                                                           owner: owner.isEmpty ? nil : owner, guest: guest))
                .environmentObject(appState)
        }
    }
}

/// A failed check (or a 409 after it) must not discard the selection. Keep the
/// draft independent of the optimistic PATCH and of changes to other settings.
private struct GuestGrantsSection: View {
    @ObservedObject var model: OwnerGuestsModel
    @ObservedObject var checks: GuestBotReadiness
    let guest: OwnerGuest
    let ownBots: [GuestBot]
    @State private var draft: [String]?
    @State private var saving = false

    private var roster: [GuestBot] {
        let hidden = guest.bots.filter { id in !ownBots.contains { $0.id == id } }
        return ownBots + hidden.map { GuestBot(id: $0, name: $0) }
    }

    var body: some View {
        Section(AppLocalization.string("Bots")) {
            GuestBotRows(checks: checks, bots: roster, selection: Binding(
                get: { draft ?? guest.bots }, set: { ids in
                    let selected = Set(ids)
                    let ordered = guest.bots.filter(selected.contains) + ids.filter { !guest.bots.contains($0) }
                    draft = ordered == guest.bots ? nil : ordered
                }))
                .disabled(saving)
                .onChange(of: guest.bots) { _, updated in
                    if let draft, Set(updated) == Set(draft) { self.draft = nil }
                }
            if let draft {
                let additions = draft.filter { !guest.bots.contains($0) }
                Button(AppLocalization.string("Save changes")) {
                    saving = true
                    Task {
                        await model.setBots(guest.id, draft)
                        if model.guest(guest.id)?.bots == draft { self.draft = nil }
                        saving = false
                    }
                }
                .disabled(saving || draft.isEmpty || (!additions.isEmpty && !checks.ready(additions)))
                .accessibilityIdentifier("guest.bots.save")
                Button(AppLocalization.string("Cancel")) { self.draft = nil }
                    .disabled(saving)
                    .accessibilityIdentifier("guest.bots.cancel")
            }
        }
    }
}
