//
//  OwnerGuestsModel.swift
//  Conduit
//
//  The owner's guests (Settings > Multiplayer > Guests): the list, and each
//  change as one PATCH that shows at once and is put back, with the
//  error's words, when it fails.
//

import Foundation

@MainActor
final class OwnerGuestsModel: ObservableObject {
    /// Daily limit choices: nil is Off.
    static let dailyLimits: [Int?] = [nil, 10, 25, 50, 100]

    @Published private(set) var guests: [OwnerGuest] = []
    @Published private(set) var privateSessions: Set<String>?
    @Published private(set) var loaded = false
    @Published private(set) var loadError: String?
    /// The last change's failure, under the guest it was for.
    @Published private(set) var errors: [String: String] = [:]
    /// A Revoke or Remove device the guest's running reply held up: Try again.
    @Published private(set) var stillStopping: [String: String] = [:]
    @Published private(set) var working: Set<String> = []
    /// Bumped after a grant conflict reload so the editor drops a stale draft and the
    /// owner reviews the host's current bots explicitly.
    @Published private(set) var grantReloaded: [String: Int] = [:]
    /// What a "still stopping" notice's Try again repeats: the revoke, or the device removal, it came from.
    enum StoppingAgain: Equatable {
        case revoke(deletePrivateChats: Bool)
        case removeDevice(String)
    }
    private(set) var stoppingAgain: [String: StoppingAgain] = [:]

    let client: GuestsClient
    weak var privacyState: AppState?
    let checks: GuestBotReadiness

    init(client: GuestsClient) {
        self.client = client
        checks = GuestBotReadiness(client: client)
    }

    func guest(_ id: String) -> OwnerGuest? { guests.first { $0.id == id } }

    /// A load that started before a change landed doesn't put the old row back over it.
    private var versions: [String: Int] = [:]
    private var latestRead = 0
    private var latestApplied = 0

    // Conflict recovery and manual refresh read the same full list. A newer failure
    // owns the retry banner, but cannot discard an earlier successful response.
    func load() async {
        latestRead += 1
        let read = latestRead
        let seen = versions
        let privacyRead = privacyState?.beginGuestPrivateRead(on: client.dashboardID)
        defer { loaded = true }
        do {
            let list = try await client.list(requireCompleteGuests: false)
            if let privacyRead, let ids = list.privateSessions {
                privacyState?.acceptGuestPrivateSessions(ids, starters: list.starters, for: privacyRead)
            }
            guard read > latestApplied else { return }
            latestApplied = read
            if let ids = list.privateSessions { privateSessions = ids }
            let returned = Set(list.guests.map(\.id))
            var rows = list.guests.filter { !$0.revoked }.compactMap { row -> OwnerGuest? in
                guard versions[row.id] == seen[row.id] else { return guest(row.id) }
                confirmed[row.id] = row
                // An edit that hasn't been answered stays on top of this row, whether
                // the read began before or after it: a failure goes back to the row.
                var shown = row
                for change in unanswered[row.id] ?? [] { change.apply(&shown) }
                return shown
            }
            // A partial read may add usable rows, but omission is not proof of removal.
            if !list.complete {
                rows.append(contentsOf: guests.filter { !returned.contains($0.id) })
            }
            let retained = Set(rows.map(\.id))
            for id in confirmed.keys.filter({ !retained.contains($0) }) {
                confirmed[id] = nil
                errors[id] = nil
                errorSetting[id] = nil
                errorGeneration[id] = nil
                grantReloaded[id] = nil
                stillStopping[id] = nil
                stoppingAgain[id] = nil
            }
            guests = rows
            if latestRead == read {
                loadError = list.complete ? nil : GuestsError.message(for: HermesError.invalidResponse)
            }
        } catch {
            if latestRead == read { loadError = GuestsError.message(for: error) }
        }
    }

    // MARK: - Changes

    func setCommands(_ id: String, _ on: Bool) async {
        await change(id, "commands", { $0.commands = on }) { try await self.client.update(id, commands: on) }
    }

    func setName(_ id: String, _ name: String) async {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !trimmed.isEmpty, guest(id)?.name != trimmed else { return }
        await change(id, "name", { $0.name = trimmed }) {
            let after = try await self.client.update(id, name: trimmed)
            // Only once confirmed: a refused rename leaves the name the chats have, which can be newer than this screen's.
            // Not for a guest removed meanwhile: their chats have no name anymore.
            if self.guest(id) != nil { self.renameStarter(id, after.name) }
            return after
        }
        await refreshStarters()
    }

    /// Chats' "Mei started this" follows a new name or a removal at once. A read that began before either can't undo it.
    /// The name changes before that read (`renameStarter`), so it's right also when the read fails.
    private func refreshStarters() async {
        guard let privacyState, privacyState.activeDashboardID == client.dashboardID else { return }
        _ = await privacyState.readGuestExclusions(using: client)
    }

    /// The guest's name on the chats they started, nil once they were removed.
    private func renameStarter(_ id: String, _ name: String?) {
        guard let privacyState, let dashboard = client.dashboardID, privacyState.activeDashboardID == dashboard else { return }
        privacyState.renameGuestStarter(id, to: name, on: dashboard)
    }

    func setMode(_ id: String, _ mode: GuestMode) async {
        await change(id, "mode", { $0.mode = mode }) { try await self.client.update(id, mode: mode) }
    }

    /// `expectedGrantRevision` is the guest's revision when the owner started the bot
    /// draft. If the confirmed grant moved since then, refuse instead of rebasing the
    /// stale draft onto the newer grant.
    func setBots(_ id: String, _ bots: [String], expectedGrantRevision: String?) async {
        guard !bots.isEmpty else { return }
        // The editor already shows the draft. Don't show it as granted on other
        // surfaces (such as Invite another device) before the check and PATCH land.
        await change(id, "bots", { _ in }) {
            try await self.sendBots(id, bots, expectedGrantRevision: expectedGrantRevision)
        }
    }

    func setDailyLimit(_ id: String, _ limit: Int?) async {
        await change(id, "daily_limit", { $0.capPerDay = limit }) { try await self.client.update(id, capPerDay: .some(limit)) }
    }

    func clearAllowed(_ id: String, _ allowed: OwnerGuest.Allowed) async {
        await change(id, "allowed:\(allowed.bot):\(allowed.pattern)", { $0.allowed.removeAll { $0 == allowed } }) {
            try await self.client.clearAllowed(id, bot: allowed.bot, pattern: allowed.pattern)
        }
    }

    /// False while the guest's reply is still stopping (Try again) or when it failed.
    @discardableResult
    func revoke(_ id: String, deletePrivateChats: Bool) async -> Bool {
        let name = guest(id)?.name
        working.insert(id)
        defer { working.remove(id) }
        do {
            try await client.revoke(id, deletePrivateChats: deletePrivateChats)
            versions[id, default: 0] += 1
            guests.removeAll { $0.id == id }
            confirmed[id] = nil
            stillStopping[id] = nil
            stoppingAgain[id] = nil
            errors[id] = nil
            errorSetting[id] = nil
            renameStarter(id, nil)
            await refreshStarters()
            return true
        } catch {
            take(error, for: id, guestName: name, again: .revoke(deletePrivateChats: deletePrivateChats))
            return false
        }
    }

    @discardableResult
    func removeDevice(_ id: String, device: String) async -> Bool {
        let name = guest(id)?.name
        working.insert(id)
        defer { working.remove(id) }
        do {
            try await client.removeDevice(guest: id, device: device)
            versions[id, default: 0] += 1
            if let index = guests.firstIndex(where: { $0.id == id }) { guests[index].devices.removeAll { $0.id == device } }
            if var row = confirmed[id] {
                row.devices.removeAll { $0.id == device }
                confirmed[id] = row
            }
            stillStopping[id] = nil
            stoppingAgain[id] = nil
            errors[id] = nil
            errorSetting[id] = nil
            return true
        } catch {
            take(error, for: id, guestName: name, again: .removeDevice(device))
            return false
        }
    }

    /// Runs inside the per-guest queue, after earlier PATCHes have either landed
    /// or rolled back. Never treat an optimistic addition as an existing grant.
    private func sendBots(_ id: String, _ bots: [String], expectedGrantRevision: String?) async throws -> OwnerGuest {
        guard let previousGuest = confirmed[id] else { throw GuestsError(code: "unknown_guest") }
        guard previousGuest.grantRevision == expectedGrantRevision else {
            let conflict = await rejectChangedGrant(id)
            throw conflict
        }
        let previous = previousGuest.bots
        let additions = bots.filter { !previous.contains($0) }
        // A known missing bot can't be regranted (including a same-key replacement).
        if additions.contains(where: { previousGuest.staleBotIDs.contains($0) }) {
            throw GuestsError(code: "stale_bot")
        }
        if !additions.isEmpty {
            guard await checks.check(additions) else {
                let checked = additions.allSatisfy { checks.status[$0] == .setup || checks.status[$0] == .ready }
                let blocked = additions.contains { checks.status[$0] == .setup }
                throw GuestsError(code: checked && blocked ? "bot_not_ready" : "unavailable")
            }
        }
        guard let current = confirmed[id] else { throw GuestsError(code: "unknown_guest") }
        guard current.bots == previous, current.grantRevision == expectedGrantRevision else {
            let conflict = await rejectChangedGrant(id)
            throw conflict
        }
        do {
            return try await client.update(id, bots: bots, grantRevision: previousGuest.grantRevision)
        } catch {
            if let code = GuestsError.from(error)?.code {
                switch code {
                case "grant_changed", "stale_bot":
                    // Reload the host's row; never rebase or retry the stale draft.
                    grantReloaded[id, default: 0] += 1
                    await load()
                case "bot_not_ready" where !additions.isEmpty:
                    await checks.check(additions)
                default:
                    break
                }
            }
            throw error
        }
    }

    /// Refuses a draft whose confirmed grant moved before it was sent.
    private func rejectChangedGrant(_ id: String) async -> GuestsError {
        grantReloaded[id, default: 0] += 1
        await load()
        return GuestsError(code: "grant_changed")
    }

    // MARK: - Copy

    /// A missing bot's owner-facing label: its ID is shown explicitly, never mapped by name.
    static func missingBotName(_ id: String) -> String {
        String(format: AppLocalization.string("%@ (missing)", table: .rooms), id)
    }

    static func botDisplayName(_ id: String, bots: [GuestBot], stale: Set<String>) -> String {
        if stale.contains(id) { return missingBotName(id) }
        return bots.first { $0.id == id }?.name ?? id
    }

    /// Guidance for authoritative missing bots; nil for an older plugin or none missing.
    static func staleGuidance(_ guest: OwnerGuest) -> String? {
        guard let staleBots = guest.staleBots, !staleBots.isEmpty else { return nil }
        let stale = Set(staleBots)
        if !guest.bots.isEmpty, guest.bots.allSatisfy({ stale.contains($0) }) {
            return AppLocalization.string(
                "This guest only has missing bots. Add a bot that's ready to share, save, then remove the missing bot — or revoke this guest.",
                table: .rooms)
        }
        return AppLocalization.string(
            "Missing bots are no longer on this Hermes. Remove them or add a ready replacement first.", table: .rooms)
    }

    static var staleDeviceInviteMessage: String {
        AppLocalization.string("Remove or replace the missing bots in the guest's settings before inviting another device.", table: .rooms)
    }

    /// The ordered grant draft after a toggle. A known missing bot can be removed
    /// from the current grant, but never selected again as a replacement.
    static func draftBots(ids: [String], current: [String], stale: Set<String>) -> [String] {
        let selected = Set(ids)
        let blocked = stale.subtracting(Set(current))
        let allowed = selected.subtracting(blocked)
        return current.filter(allowed.contains) + ids.filter { allowed.contains($0) && !current.contains($0) }
    }

    static func commandsCaption(_ name: String) -> String {
        String(format: AppLocalization.string(
            "Lets %1$@'s turns use the terminal, run code, schedule jobs and control the desktop, and reach the Hermes folder. Off keeps those out; the bot tells %2$@ why.",
            table: .rooms), name, name)
    }

    static func usageLine(_ guest: OwnerGuest) -> String {
        [String(format: AppLocalization.string("%lld turns this month", table: .rooms), guest.turnsThisMonth), callUsageLine(guest)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Live calls and the most OpenAI bills for their voice; the bot's own work on them is in its turns.
    static func callUsageLine(_ guest: OwnerGuest) -> String? {
        guard guest.callSecondsThisMonth > 0 else { return nil }
        let minutes = max(1, Int((Double(guest.callSecondsThisMonth) / 60).rounded()))
        let count = minutes.formatted(.number.locale(AppLocalization.formattingLocale))
        guard let most = guest.callCostThisMonth else {
            return String(format: AppLocalization.string("%@ min on Live calls this month", table: .rooms), count)
        }
        let cost = most.formatted(.currency(code: "USD").precision(.fractionLength(2)).rounded(rule: .up).locale(AppLocalization.formattingLocale))
        return String(format: AppLocalization.string("%1$@ min on Live calls this month, at most %2$@", table: .rooms),
                      count, cost)
    }

    static func modeName(_ mode: GuestMode) -> String {
        switch mode {
        case .shared: AppLocalization.string("Shared", table: .rooms)
        case .privateChats: AppLocalization.string("Private")
        }
    }

    static func dailyLimitName(_ limit: Int?) -> String {
        guard let limit else { return AppLocalization.string("Off") }
        return String(format: AppLocalization.string("%lld turns", table: .rooms), limit)
    }

    // MARK: - Helpers

    /// Shows `apply` at once, then PATCHes; a failure puts the guest back and says why.
    /// One guest's changes go to Hermes one at a time, so each answer is the row with every change before it.
    private var sending: [String: Task<Void, Never>] = [:]
    private var generation: [String: Int] = [:]
    /// Each guest's changes without an answer yet, oldest first.
    private var unanswered: [String: [(generation: Int, apply: (inout OwnerGuest) -> Void)]] = [:]
    /// Each setting's own generation, so a failure stays unless a newer change to that same setting replaced it.
    private var errorGeneration: [String: [String: Int]] = [:]
    /// Which setting the row's current error belongs to.
    private var errorSetting: [String: String] = [:]
    /// Each guest's row as Hermes last confirmed it: what a failed change goes back to.
    private var confirmed: [String: OwnerGuest] = [:]

    /// Shows the change at once and sends it after the guest's earlier ones. The newest change's
    /// answer is shown; a failure goes back to Hermes' last word, unless a newer change is still to answer.
    private func change(_ id: String, _ setting: String, _ apply: @escaping (inout OwnerGuest) -> Void, _ send: @escaping () async throws -> OwnerGuest) async {
        guard let index = guests.firstIndex(where: { $0.id == id }) else { return }
        let before = guests[index]
        if confirmed[id] == nil { confirmed[id] = before }
        apply(&guests[index])
        if errorSetting[id] == nil || errorSetting[id] == setting {
            errors[id] = nil
            errorSetting[id] = nil
        }
        let mine = (generation[id] ?? 0) + 1
        generation[id] = mine
        unanswered[id, default: []].append((mine, apply))
        let errorMine = (errorGeneration[id]?[setting] ?? 0) + 1
        errorGeneration[id, default: [:]][setting] = errorMine
        let previous = sending[id]
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                let after = try await send()
                self.unanswered[id]?.removeAll { $0.generation == mine }
                guard self.guest(id) != nil else { return }
                self.versions[id, default: 0] += 1
                self.confirmed[id] = after
                if self.generation[id] == mine, let index = self.guests.firstIndex(where: { $0.id == id }) { self.guests[index] = after }
                if self.errorGeneration[id]?[setting] == errorMine, self.errorSetting[id] == setting {
                    self.errors[id] = nil
                    self.errorSetting[id] = nil
                }
            } catch {
                self.unanswered[id]?.removeAll { $0.generation == mine }
                if self.errorGeneration[id]?[setting] == errorMine {
                    self.errors[id] = GuestsError.message(for: error, guest: before.name)
                    self.errorSetting[id] = setting
                }
                guard self.generation[id] == mine else { return }
                if let index = self.guests.firstIndex(where: { $0.id == id }) {
                    self.guests[index] = self.confirmed[id] ?? before
                }
            }
        }
        sending[id] = task
        await task.value
        if generation[id] == mine { sending[id] = nil }
    }

    /// Try again on a "still stopping" notice: repeats the revoke, or the device removal, it came from.
    @discardableResult
    func stopAgain(_ id: String) async -> Bool {
        switch stoppingAgain[id] {
        case .revoke(let deletePrivateChats)?: await revoke(id, deletePrivateChats: deletePrivateChats)
        case .removeDevice(let device)?: await removeDevice(id, device: device)
        case nil: false
        }
    }

    private func take(_ error: Error, for id: String, guestName: String?, again: StoppingAgain) {
        if GuestsError.from(error)?.code == "run_still_going" {
            stoppingAgain[id] = again
            stillStopping[id] = GuestsError.message(for: error, guest: guestName)
            errors[id] = nil
            errorSetting[id] = nil
        } else {
            errors[id] = GuestsError.message(for: error, guest: guestName)
            errorSetting[id] = nil
        }
    }
}
