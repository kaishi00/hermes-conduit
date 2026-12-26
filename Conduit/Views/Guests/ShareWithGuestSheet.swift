//
//  ShareWithGuestSheet.swift
//  Conduit
//
//  Share with a guest (Share mockup): the owner names the guest, picks
//  Shared or Private and the bots, and shows the invite's QR code for the
//  guest's phone to scan. With `guestID` it invites another device of a
//  guest who's already here.
//

import SwiftUI
import UIKit

@MainActor
final class ShareWithGuestModel: ObservableObject {
    enum Phase: Equatable {
        case asking
        case making
        case code(GuestInviteMade)
    }

    let allBots: [GuestBot]
    /// Another device for this guest; nil invites a new guest.
    let guestID: String?
    @Published var name: String
    @Published var mode: GuestMode
    @Published var bots: [GuestBot]
    /// The existing guest's authoritative missing bots; empty for a new guest.
    @Published private(set) var staleBots: Set<String> = []
    /// The guest row's grant revision, sent with a device invite.
    private(set) var grantRevision: String?
    @Published private(set) var phase: Phase = .asking
    @Published private(set) var error: String?

    private let client: GuestsClient
    let checks: GuestBotReadiness
    private let owner: String?
    /// No Multiplayer name yet: the sheet asks for one, so the guest doesn't see "Your host".
    let asksOwnerName: Bool
    @Published var ownerName = ""
    private let defaults: UserDefaults

    init(bot: GuestBot?, allBots: [GuestBot], client: GuestsClient, owner: String?, guest: OwnerGuest? = nil,
         defaults: UserDefaults = .standard) {
        self.allBots = allBots
        self.client = client
        checks = GuestBotReadiness(client: client)
        self.owner = owner
        self.defaults = defaults
        asksOwnerName = (owner ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guestID = guest?.id
        name = guest?.name ?? ""
        mode = guest?.mode ?? .shared
        if let guest {
            // Keep every bot the guest already has, including ones hidden from this roster:
            // another device's invite carries the guest's bots as they are.
            bots = guest.bots.map { id in allBots.first { $0.id == id } ?? GuestBot(id: id, name: id) }
            staleBots = guest.staleBotIDs
            grantRevision = guest.grantRevision
        } else {
            bots = bot.map { [$0] } ?? Array(allBots.prefix(1))
        }
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A device invite can't be made while the guest still has authoritative missing bots.
    var blockedByStale: Bool { guestID != nil && !staleBots.isEmpty }
    /// With no name kept in Multiplayer, the owner's name is asked for: a guest otherwise sees "Your host".
    var canMake: Bool { validDraft && !blockedByStale && checks.ready(bots.map(\.id)) }

    private var validDraft: Bool {
        !trimmedName.isEmpty && !bots.isEmpty && phase == .asking && !blockedByStale
            && (!asksOwnerName || !ownerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    var addableBots: [GuestBot] { allBots.filter { !bots.contains($0) } }

    func add(_ bot: GuestBot) {
        if !bots.contains(bot) { bots.append(bot) }
    }

    func remove(_ bot: GuestBot) {
        guard bots.count > 1 else { return }
        bots.removeAll { $0 == bot }
    }

    // A device inherits all current grants, even those hidden from the roster.
    // Reconcile on refresh too, so a removed, unready bot cannot trap the sheet.
    private func reconcileGuest(force: Bool = false) async throws -> Bool {
        guard let guestID else { return false }
        let started = phase
        // Another guest's unreadable row doesn't matter here, only this one's.
        let list = try await client.list(requireCompleteGuests: false)
        try Task.checkCancellation()
        guard phase == started, client.setupAvailable() else { throw DashboardTicketBridgeError.notReady }
        let rows = list.guests.filter { $0.id == guestID }
        // Unread or named twice says nothing about the guest; only a whole list proves they're gone.
        let named = list.rowIDs.filter { $0 == guestID }.count
        guard (rows.count == 1 && named == 1) || (rows.isEmpty && list.complete) else { throw HermesError.invalidResponse }
        guard let current = rows.first, !current.revoked,
              !current.bots.isEmpty else { throw GuestsError(code: "unknown_guest") }
        let currentBots = current.bots.map { id in allBots.first { $0.id == id } ?? GuestBot(id: id, name: id) }
        let currentStale = current.staleBotIDs
        let changed = force || currentBots.map(\.id) != bots.map(\.id) || currentStale != staleBots
            || current.grantRevision != grantRevision || current.mode != mode || current.name != name
        guard changed else { return false }
        bots = currentBots
        staleBots = currentStale
        grantRevision = current.grantRevision
        mode = current.mode
        name = current.name
        if !force { error = AppLocalization.string("Access changed. Review the bots and try again.", table: .rooms) }
        return true
    }

    func refreshGuest() async -> Bool {
        guard phase == .asking else { return false }
        guard guestID != nil else { return true }
        let ids = bots.map(\.id)
        let stale = staleBots
        checks.invalidate(ids.filter { !staleBots.contains($0) })
        do {
            _ = try await reconcileGuest()
            // Changed ids start their own view task. Never check the old set for them.
            return ids == bots.map(\.id) && stale == staleBots
        } catch {
            if !Task.isCancelled, phase == .asking { self.error = GuestsError.message(for: error) }
            return false
        }
    }

    func make() async {
        guard validDraft else { return }
        error = nil
        phase = .making
        let selected = bots.map(\.id)
        do {
            if guestID != nil {
                let changed = try await reconcileGuest()
                if !staleBots.isEmpty {
                    error = OwnerGuestsModel.staleDeviceInviteMessage
                    phase = .asking
                    return
                }
                if changed {
                    await checks.check(bots.map(\.id).filter { !staleBots.contains($0) })
                    phase = .asking
                    return
                }
            }
            let checkIDs = selected.filter { !staleBots.contains($0) }
            guard await checks.check(checkIDs), selected == bots.map(\.id), staleBots.isEmpty else {
                // The observed rows and submit label reflect the current failure and clear on refresh.
                phase = .asking
                return
            }
            let typedOwner = String(ownerName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RoomLinkName.maxLength))
            let made = try await client.invite(name: String(trimmedName.prefix(64)), mode: mode, bots: selected, guestID: guestID,
                                               owner: asksOwnerName ? typedOwner : owner,
                                               grantRevision: guestID != nil ? grantRevision : nil)
            if asksOwnerName { defaults.set(typedOwner, forKey: RoomLinkName.storageKey) }
            phase = .code(made)
        } catch {
            phase = .asking
            if let code = GuestsError.from(error)?.code {
                switch code {
                case "grant_changed", "stale_bot":
                    if guestID != nil { _ = try? await reconcileGuest(force: true) }
                case "bot_not_ready":
                    await checks.check(selected.filter { !staleBots.contains($0) })
                default:
                    break
                }
            }
            self.error = GuestsError.message(for: error)
        }
    }

    // MARK: - Copy

    /// "Furina, plus any bots you add" under the title.
    var subtitle: String {
        let first = bots.first.map { OwnerGuestsModel.botDisplayName($0.id, bots: bots, stale: staleBots) } ?? ""
        if guestID != nil || bots.count > 1 {
            return bots.map { OwnerGuestsModel.botDisplayName($0.id, bots: bots, stale: staleBots) }.joined(separator: ", ")
        }
        return String(format: AppLocalization.string("%@, plus any bots you add", table: .rooms), first)
    }

    var botLabel: String {
        guard bots.count == 1, let first = bots.first else { return AppLocalization.string("these bots", table: .rooms) }
        return OwnerGuestsModel.botDisplayName(first.id, bots: bots, stale: staleBots)
    }

    var howTheyShare: String {
        String(format: AppLocalization.string("How they share %@", table: .rooms), botLabel)
    }

    /// The guest's name, or "Your guest" until it's typed.
    var guestName: String { trimmedName.isEmpty ? AppLocalization.string("Your guest", table: .rooms) : trimmedName }

    /// The guest's name where it sits inside a sentence, or "your guest" until it's typed.
    var guestNameMidSentence: String { trimmedName.isEmpty ? AppLocalization.string("your guest", table: .rooms) : trimmedName }

    static func modeText(_ mode: GuestMode, guest: String, bot: String, multiple: Bool = false) -> String {
        switch mode {
        case .shared where multiple:
            String(format: AppLocalization.string(
                "%@ can see all your chats with these bots, including past ones. You can see theirs too.", table: .rooms), guest)
        case .shared:
            String(format: AppLocalization.string(
                "One %1$@ for both of you. %2$@ sees all your chats with %3$@, including every past one, and you see theirs.", table: .rooms),
                   bot, guest, bot)
        case .privateChats:
            String(format: AppLocalization.string(
                "%1$@ starts fresh with their own chats. Your chats with %2$@ stay yours, and you don't see theirs in Conduit.", table: .rooms),
                   guest, bot)
        }
    }

    static func permissionsNote(guest: String, bot: String, multiple: Bool = false) -> String {
        if multiple {
            return String(format: AppLocalization.string(
                "%1$@ can do what these bots' permissions allow, on your Hermes and your keys.",
                table: .rooms), guest)
        }
        return String(format: AppLocalization.string(
            "%1$@ can do what %2$@'s permissions allow, on your Hermes and your keys.",
            table: .rooms), guest, bot)
    }

    /// Before the invite code: the family trust, who can read the chats, and conditional model-provider processing.
    static func riskNote(guest: String) -> String {
        String(format: AppLocalization.string(
            "Guest Access is for family members who trust each other. You can still read messages and files your Hermes processes, even in Private chats. If your Hermes uses a hosted AI model, its provider may also process what %@ sends.",
            table: .rooms), guest)
    }
}

struct ShareWithGuestSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ShareWithGuestModel
    @StateObject private var live = GuestLiveSettings()

    init(model: @autoclosure @escaping () -> ShareWithGuestModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if case .code(let made) = model.phase {
                    GuestInviteCodeSection(made: made)
                } else {
                    ask.disabled(model.phase == .making)
                }
            }
            .navigationTitle(Text(AppLocalization.string("Share with a guest")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.phase == .asking || model.phase == .making ? AppLocalization.string("Cancel") : AppLocalization.string("Done")) {
                        dismiss()
                    }
                    .disabled(model.phase == .making)
                }
            }
        }
        .interactiveDismissDisabled(model.phase == .making)
        .task(id: liveBots.map(\.id)) { await live.load(liveBots.map(\.id), client: model.checks.client) }
    }

    private var bot: String { model.botLabel }
    private var liveBots: [GuestBot] { model.bots.filter { !model.staleBots.contains($0.id) } }

    private var guestFields: some View {
        ConduitSettingsSection(title: AppLocalization.string("Guest", table: .rooms), symbol: "person.badge.plus", tint: .conduitAccent) {
            if !model.bots.isEmpty {
                Text(verbatim: model.subtitle).scaledFont(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.guestID == nil {
                TextField(AppLocalization.string("Guest's name", table: .rooms), text: $model.name)
                    .textContentType(.name)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("share-guest.name")
            } else {
                Text(verbatim: model.name).scaledFont(.body.weight(.semibold))
            }
            if model.asksOwnerName {
                TextField(AppLocalization.string("Your name", table: .rooms), text: $model.ownerName)
                    .textContentType(.name)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("share-guest.owner-name")
                Text(verbatim: AppLocalization.string("Your guest sees the invite is from this name.", table: .rooms))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var removeBot: ((GuestBot) -> Void)? {
        guard model.guestID == nil else { return nil }
        return { bot in model.remove(bot) }
    }

    private var botFields: some View {
        ConduitSettingsSection(title: AppLocalization.string("Bots"), symbol: "face.smiling", tint: .conduitAccent) {
            GuestBotRows(checks: model.checks, bots: model.bots, stale: model.staleBots, remove: removeBot,
                         refreshGuest: { await model.refreshGuest() })
            if model.blockedByStale {
                Text(verbatim: OwnerGuestsModel.staleDeviceInviteMessage)
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("share-guest.stale")
            }
            if !model.addableBots.isEmpty, model.guestID == nil {
                Menu {
                    ForEach(model.addableBots, id: \.id) { more in
                        Button(more.name) { model.add(more) }
                    }
                } label: {
                    Label(AppLocalization.string("Add another bot", table: .rooms), systemImage: "plus")
                }
                .accessibilityIdentifier("share-guest.add")
            }
        }
    }

    private var sharingFields: some View {
        ConduitSettingsSection(title: model.howTheyShare, symbol: "person.2", tint: .conduitAccent) {
            if model.guestID == nil {
                ForEach(GuestMode.allCases, id: \.self) { mode in
                    Button { model.mode = mode } label: {
                        Label(OwnerGuestsModel.modeName(mode), systemImage: model.mode == mode ? "checkmark.circle.fill" : "circle")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                    .accessibilityIdentifier("share-guest.mode.\(mode.rawValue)")
                }
            } else {
                Text(verbatim: OwnerGuestsModel.modeName(model.mode)).scaledFont(.body.weight(.medium))
            }
            Text(verbatim: ShareWithGuestModel.modeText(model.mode, guest: model.guestName, bot: bot, multiple: model.bots.count > 1))
                .scaledFont(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Label(AppLocalization.string("Permissions", table: .rooms), systemImage: "lock.shield")
                .scaledFont(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: ShareWithGuestModel.permissionsNote(guest: model.guestName, bot: bot,
                                                               multiple: model.bots.count > 1))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: ShareWithGuestModel.riskNote(guest: model.guestNameMidSentence))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ask: some View {
        Group {
            guestFields
            botFields
            if GuestLiveRows.shows(liveBots, in: live) {
                ConduitSettingsSection(title: AppLocalization.string("Live calls", table: .rooms), symbol: "phone.badge.waveform", tint: .conduitAccent) {
                    GuestLiveRows(live: live, client: model.checks.client, bots: liveBots)
                }
            }
            sharingFields
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
            }
            GuestInviteSubmit(model: model, checks: model.checks)
        }
    }
}

private struct GuestInviteSubmit: View {
    @ObservedObject var model: ShareWithGuestModel
    @ObservedObject var checks: GuestBotReadiness

    var body: some View {
        let blocked = model.bots.filter { bot in
            !model.staleBots.contains(bot.id) && (checks.status[bot.id] == .setup || checks.status[bot.id] == .unavailable)
        }
        if model.phase == .making {
            ProgressView().controlSize(.small)
        } else if !blocked.isEmpty {
            Label(AppLocalization.string("Not ready to share", table: .rooms), systemImage: "exclamationmark.triangle")
                .scaledFont(.subheadline.weight(.semibold))
                .accessibilityIdentifier("share-guest.blocked")
            Text(verbatim: blocked.map(\.name).joined(separator: ", "))
                .scaledFont(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button(AppLocalization.string("Show invite code", table: .rooms)) { Task { await model.make() } }
            .buttonStyle(.settingsPrimary)
            .disabled(!model.canMake)
            .accessibilityIdentifier("share-guest.make")
    }
}

/// The invite's QR code, Copy invite, and how long it's good for.
struct GuestInviteCodeSection: View {
    let made: GuestInviteMade
    @State private var copied = false

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Invite code", table: .rooms), symbol: "qrcode", tint: .conduitAccent) {
            Text(verbatim: String(format: AppLocalization.string("Have %@ open Conduit, tap Join as guest, and scan this code.", table: .rooms),
                                  made.name))
                .scaledFont(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            RoomLinkQRCodeView(text: made.url)
            Button {
                UIPasteboard.general.string = made.url
                copied = true
            } label: {
                Label(copied ? AppLocalization.string("Copied") : AppLocalization.string("Copy invite", table: .rooms),
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityIdentifier("share-guest.copy")
            Text(AppLocalization.string("Good for one join in the next 24 hours.", table: .rooms))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
