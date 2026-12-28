//
//  AppState+Dashboards.swift
//  Conduit
//
//  Saved dashboards: registering, adopting, switching, signing out of and
//  removing one, and what each dashboard keeps apart (display
//  preferences, relay gateway ids, model visibility). Moved out of
//  AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

private let dashboardsLogger = Logger(subsystem: "com.milim.relay", category: "Dashboards")

extension AppState {
    // MARK: - Dashboard-scoped presentation (#148)

    static func dashboardPreferenceBucket(_ dashboardID: UUID?) -> String {
        dashboardID?.uuidString ?? "unscoped"
    }

    /// Re-reads everything profile-presentational for the newly selected
    /// dashboard. Runs whenever the selection changes (switch intent,
    /// adoption, removal), so dashboard B never renders A's label, photos,
    /// or hidden models, even while B is still connecting. Profile order is
    /// applied by `orderedProfiles` when B's profiles are discovered. The
    /// photo scan lists one small per-dashboard folder, only on a deliberate
    /// selection change.
    func reloadDashboardScopedPresentation() {
        let dashboardID = activeDashboardID
        defaultProfileName = profileAppearanceStore.loadDefaultName(dashboardID: dashboardID)
        profileAvatarURLs = profileAppearanceStore.loadAvatarURLs(dashboardID: dashboardID)
        profileGlowPicks = profileAppearanceStore.loadGlowColors(dashboardID: dashboardID)
        profileDeviceNames = profileAppearanceStore.loadDeviceNames(dashboardID: dashboardID)
        profileBotTitles = profileAppearanceStore.loadBotTitles(dashboardID: dashboardID)
        profileHermesNames = profileAppearanceStore.loadHermesNames(dashboardID: dashboardID)
        modelVisibility = scopedModelVisibility(dashboardID: dashboardID)
        modelQuickPicks = storedModelQuickPicks()[Self.dashboardPreferenceBucket(dashboardID)] ?? ModelQuickPicks()
        restoreDisplayPreferences()
        loadDashboardLists(dashboardID: dashboardID)
    }

    private static let displayPreferencesByProfileKey = "profileDisplayPreferencesByDashboard"

    private static func displayPreferencesKey(dashboardID: UUID?, profile: String) -> String {
        "\(dashboardPreferenceBucket(dashboardID)).\(profile)"
    }

    /// The preferences last read or set for this dashboard's profile.
    func storedDisplayPreferences(dashboardID: UUID?, profile: String) -> ProfileDisplayPreferences? {
        let stored = defaults.dictionary(forKey: Self.displayPreferencesByProfileKey) as? [String: Data] ?? [:]
        guard let data = stored[Self.displayPreferencesKey(dashboardID: dashboardID, profile: profile)] else { return nil }
        return try? JSONDecoder().decode(ProfileDisplayPreferences.self, from: data)
    }

    func rememberDisplayPreferences() {
        rememberDisplayPreferences(displayPreferences, dashboardID: activeDashboardID, profile: activeProfile)
    }

    /// Keeps `preferences` as `dashboardID`'s profile's (a far chat's read
    /// keeps its own dashboard's this way).
    func rememberDisplayPreferences(_ preferences: ProfileDisplayPreferences, dashboardID: UUID?, profile: String) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        var stored = defaults.dictionary(forKey: Self.displayPreferencesByProfileKey) as? [String: Data] ?? [:]
        stored[Self.displayPreferencesKey(dashboardID: dashboardID, profile: profile)] = data
        defaults.set(stored, forKey: Self.displayPreferencesByProfileKey)
    }

    /// Another dashboard or profile: its last known preferences until its
    /// config is read, Hermes' defaults for one never read here.
    func restoreDisplayPreferences() {
        displayPreferences = storedDisplayPreferences(dashboardID: activeDashboardID, profile: activeProfile)
            ?? ProfileDisplayPreferences()
    }

    /// One-time move of the pre-scoping global profile order and model
    /// visibility into the registry's first dashboard (the one they were set
    /// on). A later dashboard starts from its own defaults.
    func adoptLegacyProfilePreferences(into primary: UUID?) {
        guard let primary else { return }
        let bucket = Self.dashboardPreferenceBucket(primary)
        if let legacyOrder = defaults.stringArray(forKey: profileOrderKey) {
            var orders = defaults.dictionary(forKey: profileOrderByDashboardKey) as? [String: [String]] ?? [:]
            if orders[bucket] == nil {
                orders[bucket] = legacyOrder
                defaults.set(orders, forKey: profileOrderByDashboardKey)
            }
            defaults.removeObject(forKey: profileOrderKey)
        }
        if let data = defaults.data(forKey: modelVisibilityKey) {
            if let legacy = try? JSONDecoder().decode(ModelVisibility.self, from: data) {
                var visibilities = storedModelVisibilities()
                if visibilities[bucket] == nil {
                    visibilities[bucket] = legacy
                    persistModelVisibilities(visibilities)
                }
            }
            defaults.removeObject(forKey: modelVisibilityKey)
        }
    }

    func storedModelVisibilities() -> [String: ModelVisibility] {
        guard let data = defaults.data(forKey: modelVisibilityByDashboardKey),
              let stored = try? JSONDecoder().decode([String: ModelVisibility].self, from: data) else { return [:] }
        return stored
    }

    private func persistModelVisibilities(_ visibilities: [String: ModelVisibility]) {
        if let data = try? JSONEncoder().encode(visibilities) {
            defaults.set(data, forKey: modelVisibilityByDashboardKey)
        }
    }

    func scopedModelVisibility(dashboardID: UUID?) -> ModelVisibility {
        storedModelVisibilities()[Self.dashboardPreferenceBucket(dashboardID)] ?? ModelVisibility()
    }

    func storedModelQuickPicks() -> [String: ModelQuickPicks] {
        guard let data = defaults.data(forKey: modelQuickPicksByDashboardKey),
              let stored = try? JSONDecoder().decode([String: ModelQuickPicks].self, from: data) else { return [:] }
        return stored
    }

    private func persistModelQuickPicks(_ picks: [String: ModelQuickPicks]) {
        if let data = try? JSONEncoder().encode(picks) {
            defaults.set(data, forKey: modelQuickPicksByDashboardKey)
        }
    }

    /// Changes the active dashboard's Quick picks and keeps them.
    func updateModelQuickPicks(_ change: (inout ModelQuickPicks) -> Void) {
        var picks = modelQuickPicks
        change(&picks)
        guard picks != modelQuickPicks else { return }
        modelQuickPicks = picks
        var stored = storedModelQuickPicks()
        stored[Self.dashboardPreferenceBucket(activeDashboardID)] = picks
        persistModelQuickPicks(stored)
    }

    /// Changes a dashboard's kept Quick picks without its runtime (a far
    /// chat's, after its runtime has gone).
    func updateModelQuickPicks(_ change: (inout ModelQuickPicks) -> Void, dashboardID: UUID) {
        var stored = storedModelQuickPicks()
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        var picks = stored[bucket] ?? ModelQuickPicks()
        change(&picks)
        guard picks != stored[bucket] else { return }
        // The Model sheet reads a far chat's from what's kept.
        objectWillChange.send()
        stored[bucket] = picks
        persistModelQuickPicks(stored)
    }

    func rememberedActiveProfile(for dashboardID: UUID) -> String? {
        let map = defaults.dictionary(forKey: activeProfileByDashboardKey) as? [String: String] ?? [:]
        guard let profile = map[dashboardID.uuidString]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !profile.isEmpty else { return nil }
        return profile
    }

    func rememberActiveProfile(_ profile: String, for dashboardID: UUID) {
        var map = defaults.dictionary(forKey: activeProfileByDashboardKey) as? [String: String] ?? [:]
        map[dashboardID.uuidString] = profile
        defaults.set(map, forKey: activeProfileByDashboardKey)
    }

    func forgetActiveProfile(for dashboardID: UUID) {
        var map = defaults.dictionary(forKey: activeProfileByDashboardKey) as? [String: String] ?? [:]
        guard map.removeValue(forKey: dashboardID.uuidString) != nil else { return }
        defaults.set(map, forKey: activeProfileByDashboardKey)
    }

    /// Records the active profile both as the cold-launch value and as the
    /// active dashboard's own choice, so switching back to a dashboard lands
    /// on its profile instead of whichever one the outgoing dashboard used.
    func persistActiveProfile(_ profile: String) {
        // Per-dashboard entry first, global key last: cold launch opens the
        // global key and mirrors it into the active dashboard's entry, so
        // an interrupted write can only lose the change, never split them.
        if let dashboardID = activeDashboardID {
            rememberActiveProfile(profile, for: dashboardID)
        }
        defaults.set(profile, forKey: activeProfileKey)
    }

    /// Sends the pending server sign-outs, then forgets the retired client
    /// certificates (mTLS): those whose last saved dashboard was removed, once
    /// no saved dashboard (its address or a move it's making) and no sign-out
    /// still waiting to reach its server uses the origin. Only retired ones,
    /// so a certificate just chosen on the sign-in screen, with no saved
    /// dashboard yet, is never taken. At launch and after Remove Dashboard; a
    /// refused Keychain write is tried again at the next sweep.
    @discardableResult
    func forgetUnusedClientCertificatesAfterSignOuts() -> Task<Void, Never> {
        let drain = serverSignOutQueue.retryPending()
        return Task { @MainActor [weak self] in
            await drain.value
            guard let self else { return }
            let addresses = savedDashboardRegistry.dashboards.flatMap { [$0.normalizedURL] + ($0.pendingURL.map { [$0] } ?? []) }
                + serverSignOutQueue.pending.map(\.baseURL)
            clientCertificateStore.forgetRetiredCertificates(exceptFor: Set(addresses.compactMap { CustomHeaderPolicy.origin(forServerURL: $0) }))
        }
    }

    /// Drops every dashboard-scoped presentation choice of a removed
    /// dashboard.
    private func removeDashboardScopedPresentation(_ id: UUID) {
        profileAppearanceStore.removeAll(dashboardID: id)
        if dashboardsFinishingSetup.contains(id) { dashboardsFinishingSetup.remove(id) }
        // The Watch forgets its main profile name.
        shareWatchCallVoices()
        forgetActiveProfile(for: id)
        let bucket = Self.dashboardPreferenceBucket(id)
        var orders = defaults.dictionary(forKey: profileOrderByDashboardKey) as? [String: [String]] ?? [:]
        if orders.removeValue(forKey: bucket) != nil {
            defaults.set(orders, forKey: profileOrderByDashboardKey)
        }
        var visibilities = storedModelVisibilities()
        if visibilities.removeValue(forKey: bucket) != nil {
            persistModelVisibilities(visibilities)
        }
        var quickPicks = storedModelQuickPicks()
        if quickPicks.removeValue(forKey: bucket) != nil {
            persistModelQuickPicks(quickPicks)
        }
        forgetPulseHome(of: id)
        forgetPulseFoldedBriefs(of: id)
        forgetDashboardLists(dashboardID: id)
        CodeAccounts(defaults: defaults).forget(id)
        CodeCommandStore.forget(id)
        // Its bots' own window backgrounds and pictures (desktop#1265).
        ConduitBackgroundStore.shared.forgetDashboard(id)
    }

    // MARK: Relay gateways each dashboard's host reported

    /// Per dashboard, each profile's gateway: `[dashboard id: [profile: gateway id]]`.
    private static let relayGatewayIDsByDashboardKey = "conduit.relayGatewayIDsByDashboardProfile"

    /// The relay gateway ids the active dashboard's host said its profiles
    /// pair this iPhone through. A push stamped with one of them came from
    /// that host, whatever dashboard its pairing was bound to.
    var activeDashboardRelayGatewayIDs: Set<String> {
        guard let activeDashboardID else { return [] }
        return relayGatewayIDs(of: activeDashboardID)
    }

    func relayGatewayIDs(of dashboardID: UUID) -> Set<String> {
        Set(storedRelayGatewayIDs()[dashboardID.uuidString]?.values.map { $0 } ?? [])
    }

    /// The relay gateway `dashboardID`'s host last said it pairs `profile`
    /// with this iPhone through.
    func reportedRelayGatewayID(of dashboardID: UUID, profile: String) -> String? {
        storedRelayGatewayIDs()[dashboardID.uuidString]?.first { Self.profilesMatch($0.key, profile) }?.value
    }

    /// Every relay gateway a saved dashboard's host said it pairs this
    /// iPhone through.
    var knownRelayGatewayIDs: Set<String> {
        Set(storedRelayGatewayIDs().values.flatMap(\.values))
    }

    /// Nil unless every pairing of this dashboard's hosts is end-to-end
    /// encrypted with a key the host confirmed; true when every one is also
    /// quantum-safe (the details are in Settings > Notifications). Drawn on
    /// dashboard rows and shared with the Watch.
    func notificationsEncryption(of dashboardID: UUID) -> Bool? {
        let notifications = PushNotificationService.shared
        guard notifications.isEnabled else { return nil }
        let gatewayIDs = relayGatewayIDs(of: dashboardID)
        guard !gatewayIDs.isEmpty else { return nil }
        var allQuantumSafe = true
        for gatewayID in gatewayIDs {
            guard case .ensured(_, _, let quantumSafe) = notifications.encryptionAssurance(gatewayID: gatewayID) else { return nil }
            allQuantumSafe = allQuantumSafe && quantumSafe
        }
        return allQuantumSafe
    }

    /// Remembers that `dashboardID`'s host pairs `profile` with this iPhone
    /// through `gatewayID`, as that host said over its signed-in connection.
    /// The profile's last report replaces its earlier one, so a re-pairing
    /// (or another host now at that address) leaves no stale id behind.
    func recordRelayGatewayID(_ gatewayID: String, for dashboardID: UUID, profile: String) {
        let gatewayID = gatewayID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gatewayID.isEmpty, gatewayID.count <= 80 else { return }
        var stored = storedRelayGatewayIDs()
        var profiles = stored[dashboardID.uuidString] ?? [:]
        // One spelling per profile: a re-cased profile's old spelling would
        // keep its gateway, and its aging key, forever (issue 2820).
        let otherSpellings = profiles.keys.filter { $0 != profile && Self.profilesMatch($0, profile) }
        guard profiles[profile] != gatewayID || !otherSpellings.isEmpty else { return }
        for spelling in otherSpellings { profiles[spelling] = nil }
        profiles[profile] = gatewayID
        stored[dashboardID.uuidString] = profiles
        saveRelayGatewayIDs(stored)
    }

    /// Forgets the gateways `dashboardID`'s host reported for profiles it no
    /// longer lists (`listed`, its whole list): a deleted or re-cased
    /// profile's pairing is never asked about again, so its record (and its
    /// key, unrotated) would take the dashboard's padlock away once old, or
    /// claim one for a pairing gone (issue 2820).
    func forgetRelayGatewayIDs(of dashboardID: UUID, keepingProfiles listed: Set<String>) {
        guard !listed.isEmpty else { return }
        var stored = storedRelayGatewayIDs()
        guard let profiles = stored[dashboardID.uuidString] else { return }
        let kept = profiles.filter { listed.contains($0.key) }
        guard kept.count != profiles.count else { return }
        stored[dashboardID.uuidString] = kept.isEmpty ? nil : kept
        saveRelayGatewayIDs(stored)
    }

    func forgetRelayGatewayID(for dashboardID: UUID, profile: String) {
        var stored = storedRelayGatewayIDs()
        guard stored[dashboardID.uuidString]?.removeValue(forKey: profile) != nil else { return }
        saveRelayGatewayIDs(stored)
    }

    func forgetRelayGatewayIDs(of dashboardID: UUID) {
        var stored = storedRelayGatewayIDs()
        guard stored.removeValue(forKey: dashboardID.uuidString) != nil else { return }
        saveRelayGatewayIDs(stored)
    }

    private static let removedRelayGatewayIDsKey = "conduit.relayGatewayIDsOfRemovedDashboards"

    /// Pairings a removed dashboard's host reported, until the relay drops
    /// them: one from before dashboard binding is known by nothing else.
    var removedRelayGatewayIDs: Set<String> {
        Set(defaults.stringArray(forKey: Self.removedRelayGatewayIDsKey) ?? [])
    }

    private func rememberRemovedRelayGatewayIDs(_ gatewayIDs: Set<String>) {
        guard !gatewayIDs.isSubset(of: removedRelayGatewayIDs) else { return }
        defaults.set(Array(removedRelayGatewayIDs.union(gatewayIDs)).sorted(), forKey: Self.removedRelayGatewayIDsKey)
    }

    private func forgetRemovedRelayGatewayIDs(_ gatewayIDs: Set<String>) {
        let left = removedRelayGatewayIDs.subtracting(gatewayIDs)
        if left.isEmpty {
            defaults.removeObject(forKey: Self.removedRelayGatewayIDsKey)
        } else {
            defaults.set(Array(left).sorted(), forKey: Self.removedRelayGatewayIDsKey)
        }
    }

    /// Drops this iPhone's relay pairings with dashboards no longer saved
    /// (RemovedDashboardPairings), so their hosts' pushes stop: a removed
    /// dashboard's host can't be told to unpair. Runs on removal, connect,
    /// launch and return to the front, so one the relay couldn't take then
    /// (offline, a relay before 0.28) goes later, and pairings left by a
    /// removal before this existed go too. One sweep at a time; one asked
    /// meanwhile runs after it, with the newest saved list.
    func dropRelayPairingsOfRemovedDashboards(saved: Set<UUID>) {
        relayPairingSweepSaved = saved
        guard relayPairingSweep == nil else {
            relayPairingSweepAgain = true
            return
        }
        relayPairingSweep = Task { @MainActor [weak self] in
            repeat {
                guard let self else { return }
                self.relayPairingSweepAgain = false
                await self.sweepRelayPairings(saved: self.relayPairingSweepSaved)
            } while self?.relayPairingSweepAgain == true
            self?.relayPairingSweep = nil
        }
    }

    private func sweepRelayPairings(saved: Set<UUID>) async {
        let notifications = PushNotificationService.shared
        // Notifications off, or the registration not read yet (before the
        // first unlock): nothing to drop now. A new installation lists none
        // of the waiting ones, so they're forgotten then.
        guard notifications.installationID != nil else { return }
        // The last list read serves, unless a removal's pairings wait on it:
        // then it's read again, as one read before the removal can't show
        // whether they're gone.
        // A read that failed last time is tried again too.
        if notifications.relayMeta == nil || notifications.relayMetaFetchFailed || !removedRelayGatewayIDs.isEmpty {
            await notifications.refreshMeta()
        }
        guard let meta = notifications.relayMeta, !notifications.relayMetaFetchFailed else { return }
        let savedIDs = saved.union(savedDashboardRegistry.dashboards.map(\.id))
        let removed = removedRelayGatewayIDs
        // The app's live guest store, not a temporary one, so pending
        // removals/notices stay for GuestApp. The protection refreshes its
        // snapshot and keys whenever the store changes before a DELETE.
        let guestProtection = GuestPairingProtection(
            store: GuestApp.shared.store,
            readKeys: { PushNotificationService.e2eKeyStore.readRecords() }
        )
        let guestIDs = guestProtection.protected(
            meta.gateways, registering: GuestNotifications.registering, removed: removed
        )
        let toDrop = RemovedDashboardPairings.toDrop(
            gateways: meta.gateways,
            // A dashboard added while the list was read is saved too: its
            // fresh pairing may be in that list.
            savedDashboardIDs: savedIDs,
            savedGatewayIDs: knownRelayGatewayIDs.union(guestIDs),
            removedGatewayIDs: removed
        )
        // The rest of the waiting ones are gone already, or a saved
        // dashboard's after all.
        forgetRemovedRelayGatewayIDs(RemovedDashboardPairings.forgotten(
            removed: removed,
            toDrop: toDrop,
            undecoded: meta.undecodedGatewayIDs,
            listPartial: meta.gatewayListIsPartial
        ))
        // An older relay keeps them waiting for its update.
        guard meta.supportsDeviceGatewayRemoval, !toDrop.isEmpty else { return }
        let listed = Dictionary(meta.gateways.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let dropped = await notifications.dropRelayPairings(toDrop) { [weak self] gatewayID in
            // A dashboard saved again while the sweep ran keeps its pairing.
            guard let self, let gateway = listed[gatewayID] else { return false }
            let current = self.relayPairingSweepSaved.union(self.savedDashboardRegistry.dashboards.map(\.id))
            let guests = guestProtection.protected(
                [gateway], registering: GuestNotifications.registering, removed: self.removedRelayGatewayIDs
            )
            return RemovedDashboardPairings.stillDrops(
                gateway,
                savedDashboardIDs: current,
                savedGatewayIDs: self.knownRelayGatewayIDs.union(guests),
                removedGatewayIDs: self.removedRelayGatewayIDs
            )
        }
        guard !dropped.isEmpty else { return }
        forgetRemovedRelayGatewayIDs(dropped)
        await notifications.refreshMeta()
    }

    /// Settings > Notifications sorts pairings by these, so it redraws; and
    /// Pulse pushes from a host's gateways offer Quiet for today by them.
    private func saveRelayGatewayIDs(_ stored: [String: [String: String]]) {
        objectWillChange.send()
        defaults.set(stored, forKey: Self.relayGatewayIDsByDashboardKey)
        sharePulseQuiet()
    }

    private func storedRelayGatewayIDs() -> [String: [String: String]] {
        defaults.dictionary(forKey: Self.relayGatewayIDsByDashboardKey) as? [String: [String: String]] ?? [:]
    }

    /// The All pill stays fixed; the remaining session categories are local UI preference.
    func moveSessionFilters(fromOffsets: IndexSet, toOffset: Int) {
        sessionFilterOrder.move(fromOffsets: fromOffsets, toOffset: toOffset)
        defaults.set(sessionFilterOrder.map(\.rawValue), forKey: sessionFilterOrderKey)
    }

    /// The dashboard location is harmless preference data, unlike the one-time
    /// ticket stored in Keychain. Keep it after sign-out so the next login does
    /// not require re-entering a server address.
    var lastDashboardURL: String {
        defaults.string(forKey: dashboardURLKey) ?? connection?.baseUrl ?? ""
    }

    func rememberDashboardURL(_ url: String) {
        guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(url) else { return }
        defaults.set(normalized, forKey: dashboardURLKey)
    }

    func saveModelVisibility(_ visibility: ModelVisibility) {
        let normalized = Self.normalizedModelVisibility(visibility)
        modelVisibility = normalized
        keepModelVisibility(normalized, dashboardID: activeDashboardID)
    }

    /// Keeps a dashboard's hidden models without its runtime (a far
    /// chat's, after its runtime has gone).
    func saveModelVisibility(_ visibility: ModelVisibility, dashboardID: UUID) {
        let normalized = Self.normalizedModelVisibility(visibility)
        guard normalized != storedModelVisibilities()[Self.dashboardPreferenceBucket(dashboardID)] else { return }
        objectWillChange.send()
        keepModelVisibility(normalized, dashboardID: dashboardID)
    }

    private static func normalizedModelVisibility(_ visibility: ModelVisibility) -> ModelVisibility {
        ModelVisibility(
            hiddenProviders: Array(Set(visibility.hiddenProviders.filter { !$0.isEmpty })).sorted(),
            hiddenModels: Array(Set(visibility.hiddenModels.filter { !$0.isEmpty })).sorted()
        )
    }

    private func keepModelVisibility(_ visibility: ModelVisibility, dashboardID: UUID?) {
        var visibilities = storedModelVisibilities()
        visibilities[Self.dashboardPreferenceBucket(dashboardID)] = visibility
        persistModelVisibilities(visibilities)
    }

    // MARK: - Saved dashboards (#148)

    /// Resolves the saved dashboard reached at this URL. Normalized URLs are
    /// unique in the registry; `registerIfMissing` creates (but does not
    /// activate) an entry, for pre-connection writes such as the browser
    /// sign-in's Cloudflare token save.
    @discardableResult
    func resolveDashboardID(forNormalizedURL normalized: String, registerIfMissing: Bool) -> UUID? {
        if let existing = savedDashboardRegistry.dashboardID(atNormalizedURL: normalized) {
            return existing
        }
        guard registerIfMissing else { return nil }
        return registerDashboard(forNormalizedURL: normalized)
    }

    /// Registers a saved dashboard for this address (if missing) and returns
    /// its UUID — never optional, so adoption and pre-connection writes have
    /// one non-failable registration path.
    @discardableResult
    func registerDashboard(forNormalizedURL normalized: String) -> UUID {
        if let existing = savedDashboardRegistry.dashboardID(atNormalizedURL: normalized) {
            return existing
        }
        // The selected dashboard's own edited address is that dashboard,
        // moved, for every pre-connection write as for adoption. While it's
        // in use the move waits, and a dashboard added here is a new one.
        if let activeID = activeDashboardID,
           savedDashboardRegistry.dashboard(with: activeID)?.pendingURL == normalized,
           dashboardForSignIn(activeID)?.normalizedURL == normalized {
            return activeID
        }
        // A dashboard added here is its own, even at an address another
        // saved dashboard was moving to: that dashboard stays where it is.
        dropPendingDashboardMoves(toNormalizedURL: normalized)
        // A saved dashboard whose host changed scheme is that dashboard,
        // moved (issue 4176): a second one beside it would leave the first
        // unreachable and come back at every sign-in.
        if let moved = dashboardChangingScheme(to: normalized) {
            stageDashboardMove(moved.id, toNormalizedURL: normalized)
            settlePendingDashboardMove(moved.id)
            return moved.id
        }
        var registry = savedDashboardRegistry
        let id = UUID()
        let label = SavedDashboardLabel.derive(from: normalized, existingLabels: registry.dashboards.map(\.label))
        let isFirstDashboard = registry.dashboards.isEmpty
        registry.dashboards.append(SavedDashboard(id: id, label: label, normalizedURL: normalized))
        commitDashboardRegistry(registry)
        // Its first connection offers Finish setting up on Chats.
        dashboardsFinishingSetup.insert(id)
        if isFirstDashboard {
            // Pre-scoping appearance/preferences with no dashboard to own
            // them yet belong to the first one (same rule as launch).
            profileAppearanceStore.adoptLegacyAppearance(into: id)
            adoptLegacyProfilePreferences(into: id)
            adoptLegacyDashboardLists(into: id)
            adoptUnscopedPinnedReplies(into: id)
            // No reload: a registered dashboard is not selected yet, and
            // selecting it (adoptDashboard/switch) reloads through didSet.
        }
        return id
    }

    /// The saved dashboard that registering this address moves there: the
    /// one saved at it on the other scheme (http, where this is https, or
    /// the reverse). The session in use never moves under itself, so while
    /// that dashboard is connected the address is a dashboard of its own.
    func dashboardChangingScheme(to normalized: String) -> SavedDashboard? {
        guard savedDashboardRegistry.dashboard(atNormalizedURL: normalized) == nil,
              let moved = savedDashboardRegistry.dashboard(onOtherSchemeOf: normalized),
              !(moved.id == activeDashboardID && isConnected) else { return nil }
        return moved
    }

    /// Whether the selected dashboard has moved off this address to its
    /// other scheme: a connection still held for the old address is stale,
    /// and reconnecting it would move the dashboard back under a sign-in
    /// at the new one, or save a second dashboard at the old.
    func selectedDashboardMovedOffScheme(of baseURL: String) -> Bool {
        guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              savedDashboardRegistry.dashboard(atNormalizedURL: normalized) == nil,
              let activeID = activeDashboardID else { return false }
        return savedDashboardRegistry.dashboard(onOtherSchemeOf: normalized)?.id == activeID
    }

    func resolveDashboardID(forURL baseURL: String, registerIfMissing: Bool) -> UUID? {
        let normalized = (try? ConnectionURLPolicy.normalizedBaseURL(baseURL))
            ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return resolveDashboardID(forNormalizedURL: normalized, registerIfMissing: registerIfMissing)
    }

    /// Connection adoption: resolves the dashboard this connection belongs
    /// to (registering it when new) and makes it the active/selected target.
    /// Idempotent for reconnects. When the stored chat-resume identity still
    /// names this server by URL (the pre-adoption boundary ran before the
    /// dashboard existed), it is relabeled to the UUID so the next
    /// connection to this dashboard is recognized as same-server.
    @discardableResult
    func adoptDashboard(forNormalizedURL normalized: String) -> UUID {
        // The selected dashboard connecting at the address edited for it
        // in Settings is that dashboard, moved, not a second one.
        if savedDashboardRegistry.dashboardID(atNormalizedURL: normalized) == nil,
           let activeID = savedDashboardRegistry.activeDashboardID,
           savedDashboardRegistry.dashboard(with: activeID)?.pendingURL == normalized {
            settlePendingDashboardMove(activeID)
        }
        let id = registerDashboard(forNormalizedURL: normalized)
        if savedDashboardRegistry.activeDashboardID != id {
            var registry = savedDashboardRegistry
            registry.activeDashboardID = id
            commitDashboardRegistry(registry)
        }
        if let stored = defaults.string(forKey: Self.chatResumeServerIdentityKey),
           let normalizedStored = Self.normalizedChatResumeServerIdentity(stored),
           normalizedStored == normalized {
            defaults.set(id.uuidString, forKey: Self.chatResumeServerIdentityKey)
        }
        return id
    }

    /// Saves an address edited in Settings for the dashboard's next sign-in
    /// (`SavedDashboard.pendingURL`). Its current address cancels a move
    /// saved before; a password saved for the address it no longer moves to
    /// goes too, or its next sign-in would reach that address as a second
    /// dashboard.
    func stageDashboardMove(_ id: UUID, toNormalizedURL url: String) {
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }) else { return }
        // Its kept connection is to the old address, and so is a quiet
        // sign-in still out.
        letGoCombinedDashboard(id)
        // Another spelling of the same server is no other address (issue
        // 4851): a password saved for it still answers there, and for the
        // server the dashboard is on now.
        let current = savedDashboardRegistry.dashboards[index].normalizedURL
        if let previous = savedDashboardRegistry.dashboards[index].pendingURL,
           !Self.isSameAddress(previous, url), !Self.isSameAddress(previous, current),
           let credentials = KeychainHelper.loadCredentials(dashboardID: id),
           Self.isSameAddress(Self.normalizedDashboardURL(credentials.baseURL), previous) {
            clearSavedPassword(dashboardID: id)
        }
        var registry = savedDashboardRegistry
        registry.dashboards[index].pendingURL = url == registry.dashboards[index].normalizedURL ? nil : url
        guard registry != savedDashboardRegistry else { return }
        commitDashboardRegistry(registry)
    }

    /// The saved dashboard as its next sign-in reaches it: an address edited
    /// in Settings takes effect now, unless it's the dashboard in use.
    func dashboardForSignIn(_ id: UUID) -> SavedDashboard? {
        if id == activeDashboardID && (isConnected || isConnecting) {
            return savedDashboardRegistry.dashboard(with: id)
        }
        return settlePendingDashboardMove(id)
    }

    /// Moves the dashboard to the address saved for it in Settings. What the
    /// old address signed in with can't reconnect at the new one: its ticket
    /// and cookie mirror go, so does a password saved for it, and a browser
    /// grant from another origin. A same-origin Cloudflare token follows
    /// (the plan's path-move rule). Keychain first, registry last: a move
    /// cut short is retried. An address another dashboard took meanwhile
    /// keeps it, and this one stays where it is.
    @discardableResult
    func settlePendingDashboardMove(_ id: UUID) -> SavedDashboard? {
        guard let dashboard = savedDashboardRegistry.dashboard(with: id) else { return nil }
        guard let newURL = dashboard.pendingURL else { return dashboard }
        // Another dashboard's address. Its own, spelled another way, is a
        // move to that spelling.
        if let owner = savedDashboardRegistry.dashboard(atNormalizedURL: newURL), owner.id != id {
            dropPendingDashboardMoves(toNormalizedURL: newURL)
            return savedDashboardRegistry.dashboard(with: id)
        }
        let oldURL = dashboard.normalizedURL
        let sameListener = SavedDashboardAddress.isSameListener(newURL, oldURL)
        let sameOrigin = sameListener || LoginCloudflareHandoff.sameOrigin(oldURL, newURL)
        // The same host on the other scheme is the same Hermes: what its
        // chats kept stays, and a move to https takes its saved password.
        let sameHermes = sameListener || SavedDashboardAddress.differsOnlyByScheme(newURL, oldURL)
        if let credentials = KeychainHelper.loadCredentials(dashboardID: id),
           Self.normalizedDashboardURL(credentials.baseURL) != newURL {
            // A password Settings saved for the move, under another spelling
            // of the address it settles on, is the new address's: it takes
            // that spelling, and a refused write keeps the move waiting.
            if Self.isSameAddress(Self.normalizedDashboardURL(credentials.baseURL), newURL) {
                let respelled = KeychainHelper.saveCredentials(
                    DashboardCredentials(baseURL: newURL, username: credentials.username,
                                         password: credentials.password, requiresFaceID: credentials.requiresFaceID),
                    dashboardID: id
                )
                if !respelled {
                    dashboardsLogger.error("Dashboard move waits: the Keychain refused the saved password at the new address")
                    return savedDashboardRegistry.dashboard(with: id)
                }
            } else {
                let savedForOld = Self.normalizedDashboardURL(credentials.baseURL) == oldURL
                    || SavedDashboardAddress.isSameListener(Self.normalizedDashboardURL(credentials.baseURL), oldURL)
                if sameHermes, sameListener || SavedDashboardAddress.isSecure(newURL), savedForOld {
                    let carried = KeychainHelper.saveCredentials(
                        DashboardCredentials(baseURL: newURL, username: credentials.username,
                                             password: credentials.password, requiresFaceID: credentials.requiresFaceID),
                        dashboardID: id
                    )
                    // A write the Keychain refused changes nothing (issue 4852):
                    // within one server the move waits, still staged, for the
                    // next sign-in to try again, and the password stays where it
                    // was. A move to https goes on without it, below, so it
                    // isn't left to be sent over http.
                    if !carried, sameListener {
                        dashboardsLogger.error("Dashboard move waits: the Keychain refused the saved password at the new address")
                        return savedDashboardRegistry.dashboard(with: id)
                    }
                    // A password that didn't move would still be sent to the old
                    // address, over http after a move to https: it goes instead.
                    if KeychainHelper.loadCredentials(dashboardID: id).map({ Self.normalizedDashboardURL($0.baseURL) }) != newURL {
                        clearSavedPassword(dashboardID: id)
                    }
                } else {
                    clearSavedPassword(dashboardID: id)
                }
            }
        }
        // After the password, so a move that waits keeps the sign-in it has.
        cancelLegacySessionRetry(for: id)
        KeychainHelper.clearSavedSession(dashboardID: id)
        if !sameOrigin {
            KeychainHelper.clearNativeOAuthTokens(dashboardID: id)
        }
        if sameOrigin,
           let access = KeychainHelper.loadCloudflareAccess(dashboardID: id, for: oldURL), access.isConfigured {
            KeychainHelper.saveCloudflareAccess(access, origin: newURL, dashboardID: id)
        }
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }) else { return nil }
        var registry = savedDashboardRegistry
        registry.dashboards[index].normalizedURL = newURL
        registry.dashboards[index].pendingURL = nil
        // The old host's Hermes named it: the new host says for itself, and
        // a name the person didn't give follows the new address meanwhile.
        if !sameHermes {
            registry.dashboards[index].hermesName = nil
            registry.dashboards[index].hermesID = nil
        }
        // The same Hermes on the other scheme keeps the name it has.
        if !sameHermes, !registry.dashboards[index].isNamed {
            let others = registry.dashboards.filter { $0.id != id }.map(\.label)
            registry.dashboards[index].label = SavedDashboardLabel.automatic(for: registry.dashboards[index], existingLabels: others)
        }
        commitDashboardRegistry(registry)
        // A client certificate the old origin no longer has a dashboard for
        // is retired, so a later sweep can forget it.
        if let oldOrigin = CustomHeaderPolicy.origin(forServerURL: oldURL),
           !registry.dashboards.flatMap({ [$0.normalizedURL] + ($0.pendingURL.map { [$0] } ?? []) })
               .contains(where: { CustomHeaderPolicy.origin(forServerURL: $0) == oldOrigin }) {
            clientCertificateStore.retireCertificate(forServerURL: oldURL)
        }
        relabelWidgetSnapshot(dashboardID: id)
        if !sameHermes {
            // The old address's host reported them; the new one reports its own.
            forgetRelayGatewayIDs(of: id)
            notePulseDue(nil, dashboardID: id)
            // The old host's Live Pages listing too: a pin's slug may name
            // another page there, so the new host's pages get new ids.
            noteLivePagesWidgetHostMoved(dashboardID: id)
            removeLivePagesWidget(dashboardID: id)
            // Who manages the plugin, and what it served, go with the host: a
            // moved entry's new host says for itself. Signing out keeps them
            // (same host), and so does the same host on its other scheme.
            NotifierPluginStatus.Remembered.remember(nil, for: id, in: defaults)
            NotifierPluginStatus.Remembered.remember(.predatesCapabilities, for: id, in: defaults)
            NotifierPluginStatus.Remembered.remember(signInEndsOnRestart: false, for: id, in: defaults)
        }
        // The same Hermes keeps its chats to resume, its drafts and its
        // pinned replies: their ids are still its own.
        if sameHermes { return registry.dashboards[index] }
        // So do the chats it kept to resume: set aside, or still the live
        // set when it's the selected dashboard (a switch to it failed), so
        // the old host's ids never reach the new one.
        chatResumeCoordinator.forgetServer(id.uuidString)
        if defaults.string(forKey: Self.chatResumeServerIdentityKey) == id.uuidString {
            chatResumeCoordinator.clearResumeState()
        }
        // And its drafts, kept through switches by dashboard: the new host's
        // profile and chat ids may match the old one's. A room of the old
        // host still open closes, its send on its way with it.
        if activeRoomSurface?.dashboardID == id {
            closeRoomSurface(clearingRoomError: false, parkingPendingSend: false)
        }
        forgetDrafts(ofDashboard: id)
        // And its pinned replies, kept per dashboard: they name the old
        // host's chats.
        clearPinnedReplies(inDashboard: id)
        return registry.dashboards[index]
    }

    /// Cancels the moves saved for this address. The password saved for a
    /// move would send that dashboard's next sign-in here: it goes too.
    private func dropPendingDashboardMoves(toNormalizedURL url: String) {
        var registry = savedDashboardRegistry
        // Spelled another way, it's the same address (issue 4851).
        // The dashboard already at the address keeps its own respelling, and
        // its password.
        for index in registry.dashboards.indices
        where registry.dashboards[index].pendingURL.map({ Self.isSameAddress($0, url) }) == true
            && !Self.isSameAddress(registry.dashboards[index].normalizedURL, url) {
            let id = registry.dashboards[index].id
            if let credentials = KeychainHelper.loadCredentials(dashboardID: id),
               Self.isSameAddress(Self.normalizedDashboardURL(credentials.baseURL), url) {
                clearSavedPassword(dashboardID: id)
            }
            registry.dashboards[index].pendingURL = nil
        }
        guard registry != savedDashboardRegistry else { return }
        commitDashboardRegistry(registry)
    }

    /// One server however it's spelled: host case and the scheme's own
    /// port, as the conflict lookups compare (`isSameListener`).
    static func isSameAddress(_ a: String, _ b: String) -> Bool {
        a == b || SavedDashboardAddress.isSameListener(a, b)
    }

    private static func normalizedDashboardURL(_ url: String) -> String {
        (try? ConnectionURLPolicy.normalizedBaseURL(url)) ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The origin-matched Cloudflare token for the dashboard reached at this
    /// URL, read from that dashboard's scoped record only.
    func dashboardScopedCloudflareAccess(for baseURL: String?) -> CloudflareAccessCredentials? {
        guard let baseURL else { return nil }
        let normalized = (try? ConnectionURLPolicy.normalizedBaseURL(baseURL))
            ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dashboardID = resolveDashboardID(forNormalizedURL: normalized, registerIfMissing: false) else { return nil }
        return KeychainHelper.loadCloudflareAccess(dashboardID: dashboardID, for: baseURL)
    }

    /// Saved password credentials for the dashboard reached at this URL.
    func savedCredentialsForDashboard(at baseURL: String) -> DashboardCredentials? {
        guard let dashboardID = resolveDashboardID(forURL: baseURL, registerIfMissing: false) else { return nil }
        return KeychainHelper.loadCredentials(dashboardID: dashboardID)
    }

    /// The dashboard's saved password, only while it was saved for the
    /// dashboard's own address (another spelling of that listener counts):
    /// one a failed write and failed delete left behind for an old address,
    /// http before a move to https, is never sent (issue 4710). A dashboard
    /// not in the list yet keeps what it has.
    func savedSignInCredentials(dashboardID: UUID) -> DashboardCredentials? {
        guard let credentials = KeychainHelper.loadCredentials(dashboardID: dashboardID) else { return nil }
        guard let dashboard = savedDashboardRegistry.dashboard(with: dashboardID) else { return credentials }
        return Self.passwordIsForAddress(credentials, of: dashboard) ? credentials : nil
    }

    static func passwordIsForAddress(_ credentials: DashboardCredentials, of dashboard: SavedDashboard) -> Bool {
        let saved = normalizedDashboardURL(credentials.baseURL)
        return saved == dashboard.normalizedURL || SavedDashboardAddress.isSameListener(saved, dashboard.normalizedURL)
    }

    /// How a saved dashboard can sign in without typing, for the sign-in
    /// screen's list. Reads the Keychain: call it off the render path.
    func savedSignIn(for id: UUID) -> SavedSignInKind {
        if let credentials = savedSignInCredentials(dashboardID: id) {
            return credentials.requiresFaceID ? .biometric : .password
        }
        if KeychainHelper.loadConnection(dashboardID: id) != nil
            || KeychainHelper.loadNativeOAuthTokens(dashboardID: id) != nil {
            return .session
        }
        return .signInNeeded
    }

    /// Records the username that just signed in to this dashboard, so a
    /// later sign-in starts with it filled in.
    func rememberDashboardUsername(_ username: String, dashboardID: UUID) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == dashboardID }),
              savedDashboardRegistry.dashboards[index].username != trimmed else { return }
        var registry = savedDashboardRegistry
        registry.dashboards[index].username = trimmed
        commitDashboardRegistry(registry)
    }

    /// Sign Out deletes the saved password but keeps its username on the
    /// dashboard, for sign-ins saved before the registry recorded it.
    func keepUsernameForNextSignIn(dashboardID: UUID) {
        guard let credentials = KeychainHelper.loadCredentials(dashboardID: dashboardID) else { return }
        rememberDashboardUsername(credentials.username, dashboardID: dashboardID)
    }

    /// Switch to a saved dashboard. Switching is NOT disconnecting: the
    /// outgoing dashboard stays saved with its auth intact, but its runtime
    /// ownership (client, sessions, speech) is retired IMMEDIATELY through
    /// the authoritative `prepareChatResumeForConnection` boundary — a
    /// switch that then fails to authenticate must not leave the outgoing
    /// server streaming behind the new target's sign-in surface. The target
    /// becomes the selected dashboard BEFORE connecting, so a failed switch
    /// leaves it selected; no other dashboard is auto-connected.
    ///
    /// A switch runs to its end even when the task that asked for it is
    /// cancelled: by the time it signs in to the target it has already
    /// retired the outgoing connection, so stopping there leaves neither
    /// dashboard connected. A newer switch supersedes it by generation,
    /// never by cancellation. A notification's tap is the case in point:
    /// its route restarts when `isConnected` flips, which the retirement
    /// does, and that cancelled the target's sign-in halfway, leaving
    /// Conduit on the login screen "connecting" to it (issue 1888).
    /// `stillWanted`: asked again as the switch's main-actor job starts,
    /// after the hop, so a launch a newer one replaced meanwhile switches
    /// nothing (issue 3088).
    func switchDashboard(to id: UUID, widgetLease: WidgetLaunchLease? = nil,
                         stillWanted: @escaping () -> Bool = { true }) async {
        await Task { @MainActor in
            guard stillWanted() else { return }
            // A call this switch ends lets the Hermes left ring again, while
            // its connection still works (issue 5271).
            let released = await self.releaseHermesCallPresence(beforeSwitchTo: id)
            if stillWanted() { await self.runDashboardSwitch(to: id, widgetLease: widgetLease) }
            // Nothing switched after all: the call goes on and holds it again.
            if released { self.syncHermesCallPresence() }
        }.value
    }

    private func runDashboardSwitch(to id: UUID, widgetLease: WidgetLaunchLease?) async {
        // A pick from the list, or a launch's own switch (a widget, a draft).
        endLaunchDashboardChoice()
        // Chats narrowed to a far profile, and Tasks showing one, were the
        // screen's view of the group.
        if id != activeDashboardID {
            clearChatsFarProfile()
            clearTasksFarProfile()
        }
        if widgetLease == nil { widgetLaunchCoordinator.supersede() }
        guard widgetLease?.isCurrent != false else { return }
        widgetAwaitingInteractiveAuthenticationDashboardID = nil
        guard savedDashboardRegistry.dashboard(with: id) != nil else { return }
        if id == activeDashboardID && (isConnected || isConnecting) {
            // Already there: a same-dashboard reconnect is not a switch.
            return
        }
        guard let dashboard = dashboardForSignIn(id) else { return }
        // Another dashboard's waits never show on this one's chips.
        needsYou.reset(dashboardID: id)
        // Opening it is the tap a refused quiet sign-in waited for: should
        // this open fail, later passes may try it again.
        combinedSignInsRefused.remove(id)
        dashboardSwitchGeneration &+= 1
        // Usage Details is about a row of the dashboard left (issue 2740).
        if sessionUsageTarget != nil { sessionUsageTarget = nil }
        // Any in-flight session mutation belonged to the outgoing dashboard;
        // clear the lock so the new dashboard isn't blocked until it settles.
        sessionMutationID = nil
        sessionMutationToken = nil
        // Its feeds, their dot and a report open from it are the dashboard left's.
        resetFeedsForDashboardLeave()
        let generation = dashboardSwitchGeneration
        let previousDashboardID = activeDashboardID
        chatSyncSettledDashboardID = nil
        // The outgoing dashboard's chat and Chats list as they show now are
        // what the next visit there opens to; another dashboard's chat
        // open in place keeps its copy under its own dashboard.
        onChatRuntimeNow {
            recordOfflineChatCopy()
            keepBotChatCopy()
        }
        // A chat kept beside or in a window is the outgoing dashboard's: each closes,
        // and only a reply still coming there goes on being followed.
        closeKeptChats()
        // The owner taken for the chat on screen is this dashboard's.
        outgoingBotChatCopyOwner = nil
        recordSavedChatList()
        // The outgoing dashboard's bots as it showed them (its kept copy
        // too, before its roster answered), before the switch moves off it
        // and preparing clears them: a combined one kept below leaves them
        // on Bots Home.
        let outgoingRoster = shownBotRoster
        let outgoingProfiles = profiles
        // Its own chats as listed (every profile's, with All on), each
        // naming its profile: another dashboard's All lists them at once.
        // Its cron runs' ids too: identity evidence for one Hermes saved
        // twice, as it counted them on screen (issue 2761).
        let outgoingCronIDs = Set(cronSessions.filter { $0.combinedDashboardID == nil }
            .flatMap { [$0.id, $0.storedSessionId].compactMap { $0 } })
        let outgoingChats = chatListSessions.filter { $0.combinedDashboardID == nil }.map { row -> SessionSummary in
            var row = row
            if row.profile == nil { row.profile = activeProfile }
            return row
        }
        // Its bots' pills, and what its plugin serves, which the far bots'
        // pills read by (Eric, 2026-11-16).
        let outgoingWork = Dictionary(
            outgoingRoster.compactMap { bot in botWork.snapshot(bot.name).map { (bot.name.lowercased(), $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let outgoingGlows = profileGlowColors()
        var outgoingPluginReport: NotifierPluginStatus?
        if case .reported = notifierPlugin.state { outgoingPluginReport = notifierPlugin }
        // Its open chat was read until now: noted before its read state is
        // copied, or a kept dashboard would lose it (issue 5584).
        onChatRuntimeNow { noteChatLeft(activeSessionId) }
        // What it shows, for a switch back to show at once if it's kept.
        let outgoingLists = isInCombinedGroup(previousDashboardID)
            ? DashboardRuntime(keepingListsOf: runtimeOnScreen, profile: activeProfile) : nil
        // A live call on a combined dashboard goes on across a switch to
        // another one, or back to its own: its dashboard stays connected in
        // its runtime (no-switch stage 2). Read before anything changes.
        let keepsCall = callSurvivesDashboardSwitch(to: id)
        // The outgoing dashboard's open chat and rows stay the screen's until
        // the boundary below clears them: their last read bookkeeping goes to
        // its ledger, and the target's loads once they're gone.
        readStateWaitsForOutgoingRows = true
        if let previousDashboardID, previousDashboardID != id {
            // Fence outstanding widget reads while the outgoing owner is still active.
            removeLivePagesWidget(dashboardID: previousDashboardID)
        }
        selectDashboardTarget(id)
        // Pulse's badge, marks and chat are the outgoing dashboard's.
        pulseUnseen = 0
        pulseSources = [:]
        pulseHomeChatID = nil
        resetHermesInboxForDashboardSwitch(targetDashboardID: id)
        // The Pulse widget stops reading the outgoing dashboard's feed; this
        // one's pass comes once it has connected.
        if let previousDashboardID, previousDashboardID != id {
            removePulseWidget(dashboardID: previousDashboardID)
            removeUsageWidget(dashboardID: previousDashboardID)
            removeInboxWidget(dashboardID: previousDashboardID)
        }
        rememberDashboardURL(dashboard.normalizedURL)
        let crossedServer = prepareChatResumeForConnection(to: dashboard.normalizedURL, dashboardID: id, keepingLiveCall: keepsCall)
        readStateWaitsForOutgoingRows = false
        loadChatReadState(dashboardID: id)
        // A combined dashboard left while connected stays connected, so a
        // switch back is at once (multi-instance stage 3).
        keepOutgoingDashboardRuntimeIfCombined(
            previousDashboardID, switchingTo: id, roster: outgoingRoster, profiles: outgoingProfiles, chats: outgoingChats,
            cronIDs: outgoingCronIDs, work: outgoingWork, pluginReport: outgoingPluginReport, glows: outgoingGlows,
            lists: outgoingLists
        )
        // Its floated live card goes with a connection that isn't kept, as at
        // its sign-out: nothing would update it any more (issue 5240).
        if let previousDashboardID, previousDashboardID != id, isFloatingLiveCardActive,
           keptDashboardRuntimes[previousDashboardID] == nil {
            floatingLiveCard.clearForDashboard(previousDashboardID)
        }
        retireConnectionRuntimeForDashboardSwitch()
        if crossedServer || previousDashboardID != id {
            // Resume on the target's own profile, not the outgoing
            // dashboard's: profile names are not shared between servers.
            // The boundary above already retired the outgoing profile's
            // speech, transcript, and catalogs. Checked against the
            // selection too: with no stored server identity (first switch
            // after a fresh install) the boundary reports no change.
            let targetProfile = rememberedActiveProfile(for: id) ?? "default"
            setActiveProfile(targetProfile)
            persistActiveProfile(targetProfile)
            restoreActiveSessionState(for: targetProfile)
            restorePinnedSessions(for: targetProfile)
        }
        // A combined dashboard kept connected is taken up again: its socket
        // and bridge are already open, and what it showed shows at once,
        // so only the sync runs, reading it anew.
        if let kept = takeKeptDashboardRuntime(id, profile: activeProfile),
           let reusing = keptClient(kept, of: id, on: activeProfile) {
            // Its own read state, a flag write still on its way included: a
            // dashboard signed in quietly showed no lists for showKeptLists
            // to carry (issue 3767).
            adoptKeptChatReadState(kept.runtime.chatReadState, dashboardID: id)
            presentOfflineChatIfAvailable(dashboardID: id)
            showLogin = false
            isConnecting = true
            turnState = .synchronizing
            await connect(with: kept.connection, profile: activeProfile, reusing: reusing, showingKept: kept.lists)
            settleExpiredWidgetDashboardSwitch(generation: generation, widgetLease: widgetLease)
            return
        }
        // Mirrors cold launch: the target's own saved copy and Chats list,
        // kept while another dashboard was in use, show until it answers.
        // A browser sign-in's OAuth grant comes first, as it does there: it
        // mints a fresh ticket, where a saved one may already be spent, and
        // it is all a dashboard has left once a refused session was cleared.
        if KeychainHelper.loadNativeOAuthTokens(dashboardID: id) != nil {
            presentOfflineChatIfAvailable(dashboardID: id)
            showLogin = false
            isConnecting = true
            turnState = .synchronizing
            await restoreNativeOAuthConnection(
                baseURL: dashboard.normalizedURL,
                dashboardID: id,
                switchGeneration: generation,
                widgetLease: widgetLease
            )
            settleExpiredWidgetDashboardSwitch(generation: generation, widgetLease: widgetLease)
            return
        }
        if let credentials = savedSignInCredentials(dashboardID: id) {
            if !credentials.requiresFaceID {
                presentOfflineChatIfAvailable(dashboardID: id)
                if offlineChatPresentation != nil {
                    showLogin = false
                    isConnecting = true
                }
            }
            await restoreSavedCredentials(credentials, dashboardID: id, switchGeneration: generation, widgetLease: widgetLease)
            settleExpiredWidgetDashboardSwitch(generation: generation, widgetLease: widgetLease)
            return
        }
        if let saved = KeychainHelper.loadConnection(dashboardID: id) {
            presentOfflineChatIfAvailable(dashboardID: id)
            // Cookie/ticket-based resume: keep the app shell up while the
            // bridge restores the dashboard's own cookie mirror.
            connection = saved
            showLogin = false
            isConnecting = true
            turnState = .synchronizing
            await restoreSavedConnection(saved, switchGeneration: generation, widgetLease: widgetLease)
            settleExpiredWidgetDashboardSwitch(generation: generation, widgetLease: widgetLease)
            return
        }
        // No reusable auth: present the sign-in surface seeded for this
        // dashboard's address.
        turnState = .idle
        if widgetLease != nil { widgetAwaitingInteractiveAuthenticationDashboardID = id }
        showLogin = true
    }

    /// A widget launch that expired while its dashboard switch was restoring
    /// stopped before connecting. The target is already selected and the
    /// outgoing connection retired, so it gets the sign-in surface a failed
    /// restore shows, not a connecting state nothing will finish.
    private func settleExpiredWidgetDashboardSwitch(generation: UInt64, widgetLease: WidgetLaunchLease?) {
        guard widgetLease?.isCurrent == false,
              switchGenerationIsCurrent(generation),
              !isConnected, client == nil else { return }
        isConnecting = false
        turnState = .idle
        showLogin = true
    }

    /// Runtime-only teardown of the live connection when switching
    /// dashboards. `prepareChatResumeForConnection` (called just before) owns
    /// the server-replacement state retirement; this retires the transport
    /// and connection-scoped surfaces it does not touch. Deliberately NOT
    /// disconnect(): no saved auth, cookie mirror, or registry state is
    /// cleared — the outgoing dashboard stays signed in while saved.
    private func retireConnectionRuntimeForDashboardSwitch() {
        // A plugin update follows one dashboard; Hermes finishes it alone.
        stopFollowingNotifierPluginUpdate()
        cancelChatResumeTransportRecovery()
        cancelScenePhaseAttempt()
        cancelScheduledReconnect()
        owedPostConnectBootstrap = nil
        lastConnectionFailure = nil
        pendingLoginFailure = nil
        errorMessage = nil
        client?.disconnect()
        client = nil
        // Fence already-queued callbacks from the outgoing server: they are
        // epoch-gated, and no new client is created on the authless path.
        activeClientEpoch = UUID()
        connection = nil
        isConnected = false
        isConnecting = false
        connectedAt = nil
        dashboardTicketBridge?.invalidate()
        dashboardTicketBridge = nil
        notifierPlugin = freshNotifierPluginStatus
        // A status read from the outgoing visit never answers this one (#2620's review).
        notifierPluginStatusSharedRefresh = nil
        // A flush scheduled under the outgoing server must not write through
        // after the switch; the boundary already cleared the cache it would
        // resurrect content into.
        presentationCacheFlushTask?.cancel()
        presentationCacheFlushTask = nil
        messageReadAloudController.setGateway(nil)
        readAloudGatewayBridge = nil
        readAloudSpeaker = nil
        voiceConversationController.setGateway(nil)
        voiceCapabilitySnapshot = .unavailable
        voiceCapabilityProfile = nil
        isVoiceEnabled = false
        retireCapabilitySnapshot()
        retireOutstandingPreferredReturnSurfaceRequests()
        // An open call transcript is the outgoing dashboard's, and its fetch
        // still in flight must not open one over the next.
        dismissChatCallTranscript()
        retireCronJobsForDashboardSwitch()
    }

    /// The dashboard a request was sent to, through which bridge. Its
    /// result is applied only while both are still the current ones: a
    /// switch replaces the bridge, so a late answer from the dashboard
    /// switched away from changes nothing on the one now showing.
    struct DashboardRuntimeOwner {
        let dashboardID: UUID?
        let bridge: DashboardTicketBridge
        /// The visit: a combined dashboard's bridge outlives a switch away
        /// and back, so the bridge alone can't tell an answer to an earlier
        /// visit from one to this.
        var switchGeneration: UInt64 = 0
        /// Taken in another combined dashboard's scope (a far chat's
        /// rename or delete, a far Bot Chat's action): the screen never
        /// visits that dashboard, so a switch on screen isn't a visit of
        /// it ending. Its answer stands while its own connection is the
        /// one kept (issue 3166).
        var isFar = false
    }

    /// The current dashboard and its bridge; nil without a bridge.
    func currentDashboardRuntimeOwner() -> DashboardRuntimeOwner? {
        dashboardTicketBridge.map {
            DashboardRuntimeOwner(dashboardID: activeDashboardID, bridge: $0, switchGeneration: dashboardSwitchGeneration,
                                  isFar: !actingOnRuntimeOnScreen)
        }
    }

    func ownsDashboardRuntime(_ owner: DashboardRuntimeOwner) -> Bool {
        guard owner.bridge === dashboardTicketBridge, owner.dashboardID == activeDashboardID else { return false }
        // Another dashboard's, acted on through its kept connection: the
        // switch counter follows the screen, which that dashboard was never
        // on, so a switch between two others would throw away an answer
        // its own Hermes already acted on. Still kept on the same bridge,
        // in the runtime this answer applies to, is what says nothing
        // replaced it; taken up to the screen or let go meanwhile, the
        // answer is dropped as before, also when the dashboard was kept
        // again since: a visit hands the bridge on to a new runtime, and
        // this scope still holds the retired one.
        if owner.isFar {
            guard let id = owner.dashboardID, let kept = keptDashboardRuntimes[id] else { return false }
            return kept.bridge === owner.bridge && kept.runtime === shownRuntime
        }
        return owner.switchGeneration == dashboardSwitchGeneration
    }

    func switchGenerationIsCurrent(_ generation: UInt64) -> Bool {
        generation == dashboardSwitchGeneration
    }

    /// Marks a dashboard as the selected target without connecting. A failed
    /// switch leaves the target selected — retry/repair is presented for it,
    /// and no other dashboard is auto-connected.
    func selectDashboardTarget(_ id: UUID) {
        guard savedDashboardRegistry.dashboard(with: id) != nil else { return }
        guard savedDashboardRegistry.activeDashboardID != id else { return }
        var registry = savedDashboardRegistry
        registry.activeDashboardID = id
        commitDashboardRegistry(registry)
    }

    /// A dashboard's unsent drafts, its rooms' words, files and sends on
    /// their way, words on their way back to them and its kept voice
    /// messages, at its sign-out or
    /// move to another server. The other dashboards' stay.
    func forgetDrafts(ofDashboard id: UUID) {
        composerDraftStore.removeDrafts(forDashboard: id)
        // A shared draft on its way to a composer dropped here is left
        // cleanly: its own mark goes (never another draft's), so it isn't
        // set aside next run.
        for request in composerRestoreRequests where request.dashboardID == id {
            if let sharedDraftID = request.sharedDraftID { sharedDraftOpeningEnded(sharedDraftID) }
        }
        composerRestoreRequests.removeAll { $0.dashboardID == id }
        forgetRoomDrafts(dashboardID: id)
        forgetKeptVoiceMessages(ofDashboard: id)
    }

    /// Sign Out of This Dashboard: clears the dashboard's reusable
    /// auth/session/cookie material — and nothing else. SavedDashboard
    /// metadata and every other dashboard's state are untouched. For the
    /// active dashboard this is the full Disconnect teardown, scoped.
    func signOutDashboard(_ id: UUID) {
        guard let dashboard = savedDashboardRegistry.dashboard(with: id) else { return }
        // A combined dashboard kept connected signs out too, and one
        // signing in quietly keeps nothing.
        letGoCombinedDashboard(id)
        // The host signed in next reports its own gateways.
        forgetRelayGatewayIDs(of: id)
        // Drafts shared for this dashboard belong to the signed-out user.
        discardSharedDrafts(forDashboard: id)
        // Revoke any floating live card owned by this dashboard even if another
        // dashboard is currently selected on screen.
        if isFloatingLiveCardActive {
            floatingLiveCard.clearForDashboard(id)
        }
        Self.clearWatchAgentPictures()
        if id == activeDashboardID {
            // The signed-out user's waits leave the chips with them.
            needsYou.reset(dashboardID: nil)
            disconnect()
            return
        }
        // Its unsent drafts, a room's too, outlived the switch away from it
        // (issue 2702): they belong to the signed-out user.
        forgetDrafts(ofDashboard: id)
        removeWidgetSnapshot(dashboardID: id)
        HermesTurnGlows.remove(dashboardID: id.uuidString)
        liveTurnActivitiesEndDashboard(id.uuidString, false)
        endServerSignIn(dashboardID: id, baseURL: dashboard.normalizedURL)
        cancelLegacySessionRetry(for: id)
        KeychainHelper.clearConnection(dashboardID: id)
        // Location's host pass made from its sign-in goes too (issue 2482).
        forgetLocationHostPass(dashboardID: id)
        keepUsernameForNextSignIn(dashboardID: id)
        clearSavedPassword(dashboardID: id)
        wipeOfflineChatCache(dashboardID: id)
        // Its stars and saved orders, as the active dashboard's Sign Out.
        forgetDashboardLists(dashboardID: id)
        // The chats it kept to resume belong to the signed-out user, as
        // the active dashboard's do (disconnect clears those).
        chatResumeCoordinator.forgetServer(id.uuidString)
        ShortcutInboxQueue.forgetDashboard(id)
        // The dashboard is not connected, but its OWN web session may still
        // hold live cookies from an earlier session; sign-out removes the
        // identified WebKit store and the dashboard's native jar (plus
        // exact-host shared-jar residue). Sibling dashboards sharing a parent
        // domain are untouched.
        DashboardCookiePersistence.scheduleWebKitSessionClear(for: id)
        DashboardCookiePersistence.clearNativeCookies(dashboardID: id, baseURL: dashboard.normalizedURL)
    }

    /// Hands the dashboard's refresh tokens to Hermes' logout before its
    /// sign-in is deleted, so the server ends it too (#889). Call before
    /// `KeychainHelper.clearConnection`: it reads the native grant and the
    /// cookie mirror.
    func endServerSignIn(dashboardID: UUID, baseURL: String?) {
        guard let baseURL else { return }
        let cookies = DashboardCookiePersistence.mirroredCookies(dashboardID: dashboardID)
            + (DashboardCookiePersistence.nativeCookieStorage(for: dashboardID).cookies ?? [])
        serverSignOutQueue.signOut(
            dashboardID: dashboardID,
            baseURL: baseURL,
            credentials: ServerSignOut.credentials(
                native: KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
                cookies: cookies,
                baseURL: baseURL
            ),
            cloudflare: KeychainHelper.loadCloudflareAccess(dashboardID: dashboardID, for: baseURL)
        )
    }

    /// Remove Dashboard: deletes the SavedDashboard and clears ONLY its
    /// secure state. Removing the active dashboard leaves Conduit
    /// disconnected with the dashboard selection/add flow presented — no
    /// other saved dashboard is auto-connected.
    ///
    /// The list without it is written first: a write the store refuses
    /// (issue 4710) removes nothing, so nothing that can't be undone is torn
    /// down for a dashboard that would come back at the next launch. False
    /// then, and Saved Dashboards says the list couldn't be saved. So is
    /// one set aside by an earlier build: it leaves what's aside first, by id
    /// and by address, so no restore brings it back.
    @discardableResult
    func removeDashboard(_ id: UUID) -> Bool {
        guard let removed = savedDashboardRegistry.dashboard(with: id) else { return false }
        var removal = Self.registry(savedDashboardRegistry, removing: id)
        removal.retainLegacyRemovals(from: SavedDashboardRegistryStore.load())
        if removed.pendingLegacySession != nil || !KeychainHelper.legacySignInRecordsAbsent
            || !KeychainHelper.legacySessionIsAbsent(cookiesOnly: false) {
            removal.rememberLegacyRemoval(removed.normalizedURL)
        }
        guard let forgottenAside = SavedDashboardRegistryStore.forgetSetAside(id, normalizedURL: removed.normalizedURL),
              SavedDashboardRegistryStore.save(removal) else {
            savedDashboardsUnsaved = true
            return false
        }
        savedDashboardRegistry.removedLegacyAddresses = removal.removedLegacyAddresses
        // The saved list no longer has this row. Forget its pending copies
        // now, without writing the removed row back during sign-out.
        if removed.pendingLegacySession != nil,
           let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }) {
            defaults.set(true, forKey: SavedDashboardMigrator.cancelledSessionKey)
            savedDashboardRegistry.dashboards[index].pendingLegacySession = nil
            KeychainHelper.clearConnection()
        }
        // The save can set aside the main record's unreadable part, which
        // may hold a row at this address: that goes too.
        // One refused waits for the next foreground's retry, and Saved
        // Dashboards keeps saying the list isn't saved until it lands.
        let forgottenAgain = SavedDashboardRegistryStore.forgetSetAside(id, normalizedURL: removed.normalizedURL)
        if forgottenAgain == nil, !pendingSetAsideForgets.contains(where: { $0.id == id }) {
            let aside = SavedDashboardRegistryStore.setAsideIDs(matching: id, normalizedURL: removed.normalizedURL)
            pendingSetAsideForgets.append((id, removed.normalizedURL, aside))
        }
        // A row aside at its address under another id had records of its own.
        for other in forgottenAside.union(forgottenAgain ?? []) where other != id && savedDashboardRegistry.dashboard(with: other) == nil {
            KeychainHelper.clearConnection(dashboardID: other)
            KeychainHelper.clearCredentials(dashboardID: other)
            KeychainHelper.clearCloudflareAccess(dashboardID: other)
            forgetLivePagesWidgetHost(dashboardID: other)
        }
        // Read before the sign-out below, which forgets them.
        let reportedGatewayIDs = relayGatewayIDs(of: id)
        // A live call going on through it ends with it.
        endLiveCallLosingItsDashboard(id)
        dropKeptDashboardRuntime(id)
        let wasActive = id == activeDashboardID
        if wasActive {
            // Full scoped teardown of the active dashboard's auth and live
            // session (including its origin's cookies).
            disconnect()
        } else {
            signOutDashboard(id)
        }
        // Sign Out keeps the Cloudflare token; forgetting the dashboard
        // doesn't.
        KeychainHelper.clearCloudflareAccess(dashboardID: id)
        SavedDashboardMigrator.forgetLeftovers(atNormalizedURL: removed.normalizedURL, cloudflare: true)
        // Again from the list as the teardown left it.
        let registry = Self.registry(savedDashboardRegistry, removing: id)
        // Extra proxy headers are server configuration, not session auth:
        // sign-out keeps them, forgetting the server drops them — unless
        // another saved dashboard is still reached through the same origin.
        let removedOrigin = CustomHeaderPolicy.origin(forServerURL: removed.normalizedURL)
        if removedOrigin != nil,
           !registry.dashboards.contains(where: { CustomHeaderPolicy.origin(forServerURL: $0.normalizedURL) == removedOrigin }) {
            CustomHeaderStore.shared.removeHeaders(forServerURL: removed.normalizedURL)
            // Its client certificate (mTLS) goes too, but only once the
            // sign-out queued above has had its turn: the proxy asks for it
            // there as well.
            // Retired is only a candidate: the sweep keeps it while a
            // dashboard staged to move onto the origin needs it, and
            // forgets it if that move is called off.
            clientCertificateStore.retireCertificate(forServerURL: removed.normalizedURL)
        }
        commitDashboardRegistry(registry)
        forgetUnusedClientCertificatesAfterSignOuts()
        // A group that fell to one lets its other kept connection go.
        letGoKeptRuntimesOutsideTheGroup()
        removeDashboardScopedPresentation(id)
        // Its host's pairings with this iPhone are dropped at the relay
        // (endSharingWithRemovedDashboards, below): kept until the relay
        // took them, since the host can't be told and may never be reachable.
        rememberRemovedRelayGatewayIDs(reportedGatewayIDs)
        forgetRelayGatewayIDs(of: id)
        // Who manages the plugin, and what it served, go with the host: a
        // moved entry's new host says for itself. Signing out keeps them
        // (same host).
        NotifierPluginStatus.Remembered.remember(nil, for: id, in: defaults)
        NotifierPluginStatus.Remembered.remember(.predatesCapabilities, for: id, in: defaults)
        NotifierPluginStatus.Remembered.remember(signInEndsOnRestart: false, for: id, in: defaults)
        // Its Live Pages host count: the id is never used again.
        forgetLivePagesWidgetHost(dashboardID: id)
        // So do the chats it kept to resume.
        chatResumeCoordinator.forgetServer(id.uuidString)
        // Log to Hermes events waiting for it, and its inbox keys.
        ShortcutInboxQueue.forgetDashboard(id)
        // Location, health and phone sharing bound to it.
        endSharingWithRemovedDashboards(removed: id)
        if wasActive {
            showLogin = true
        }
        return true
    }

    /// `registry` without dashboard `id`. A group of two that loses one is no
    /// group: the one left is out of it, its Combine switch off, rather than
    /// rejoining whatever the person combines next (issue 4707). A switch
    /// turned on alone, as the first step of making a group, stays on.
    static func registry(_ registry: SavedDashboardRegistry, removing id: UUID) -> SavedDashboardRegistry {
        var registry = registry
        let groupBefore = registry.combinedGroupIDs
        registry.dashboards.removeAll { $0.id == id }
        if registry.activeDashboardID == id { registry.activeDashboardID = nil }
        if groupBefore.contains(id), registry.combinedGroupIDs.isEmpty {
            for index in registry.dashboards.indices where groupBefore.contains(registry.dashboards[index].id) {
                registry.dashboards[index].combined = nil
            }
        }
        return registry
    }

    /// Publishes `registry` and writes it. A write the store refused (it
    /// couldn't set aside a record this build can't read) keeps the change on
    /// screen and says so in Saved Dashboards; the next change, or the next
    /// foreground, writes the list again (issue 4710). Whether it was written.
    @discardableResult
    func commitDashboardRegistry(_ registry: SavedDashboardRegistry) -> Bool {
        savedDashboardRegistry = registry
        let saved = SavedDashboardRegistryStore.save(registry)
        forgetPendingSetAside()
        savedDashboardsUnsaved = !saved || !pendingSetAsideForgets.isEmpty
        return saved
    }

    func clearDashboardCookiesIncludingLegacy(_ id: UUID) {
        cancelLegacySessionRetry(for: id, cookiesOnly: true)
        KeychainHelper.clearDashboardCookies(dashboardID: id)
    }

    /// Cancel the retry before deleting anything: even a legacy delete the
    /// Keychain refuses must not resurrect a signed-out session (#5024).
    func cancelLegacySessionRetry(for id: UUID, cookiesOnly: Bool = false) {
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }),
              var pending = savedDashboardRegistry.dashboards[index].pendingLegacySession,
              !cookiesOnly || pending.cookies else { return }
        pending.cookies = false
        var registry = savedDashboardRegistry
        registry.dashboards[index].pendingLegacySession = cookiesOnly && pending.ticket ? pending : nil
        if !commitDashboardRegistry(registry) {
            let key = cookiesOnly ? SavedDashboardMigrator.cancelledCookiesKey : SavedDashboardMigrator.cancelledSessionKey
            defaults.set(true, forKey: key)
        }
        KeychainHelper.retireLegacySession(keepingTicket: cookiesOnly, keepingCookies: false)
    }

    /// Writes a list the store refused earlier, once more.
    func retryUnsavedDashboardRegistry() {
        guard savedDashboardsUnsaved else { return }
        commitDashboardRegistry(savedDashboardRegistry)
    }

    /// Takes a removed dashboard out of what's set aside where that was
    /// refused after its removal was saved, with the next change or the next
    /// foreground, so a restore can't bring it back and the sweep for
    /// removed dashboards ends its sharing (issue 4710).
    private func forgetPendingSetAside() {
        guard !pendingSetAsideForgets.isEmpty else { return }
        var forgotten = Set<UUID>()
        pendingSetAsideForgets.removeAll { pending in
            guard let ids = SavedDashboardRegistryStore.forgetSetAside(pending.id, normalizedURL: pending.normalizedURL) else {
                return false
            }
            forgotten.formUnion(ids)
            return true
        }
        // A row aside at its address under another id had records of its own.
        for other in forgotten where savedDashboardRegistry.dashboard(with: other) == nil {
            KeychainHelper.clearConnection(dashboardID: other)
            KeychainHelper.clearCredentials(dashboardID: other)
            KeychainHelper.clearCloudflareAccess(dashboardID: other)
            forgetLivePagesWidgetHost(dashboardID: other)
        }
        if pendingSetAsideForgets.isEmpty, !forgotten.isEmpty { endSharingWithRemovedDashboards() }
    }

    /// Location, health and phone sharing each go only to the dashboard they
    /// were turned on for. Once it's no longer saved, nothing can switch back
    /// to it, so sharing with it ends here, as turning it off without
    /// deleting would, and the next turn-on binds to the dashboard in use
    /// (issue 1800). Its notifications stop too: its relay pairings with this
    /// iPhone are dropped. Run when a dashboard is removed, and on each
    /// connect for one removed before this ran: connected, the saved
    /// dashboards were read for sure (before the first unlock they may not
    /// be, and an empty list then isn't a removal).
    ///
    /// `removed`: the dashboard Remove Dashboard just took out. While a
    /// dashboard this build can't read has no id, which are saved isn't
    /// known, so only sharing bound to it ends, and the rest waits (issue
    /// 4710).
    func endSharingWithRemovedDashboards(saved: Set<UUID>? = nil, removed: UUID? = nil) {
        // A dashboard this build can't read isn't removed: it's kept with
        // the saved ones.
        guard let unreadable = SavedDashboardRegistryStore.unreadableDashboardIDs() else {
            if let removed { endSharing(boundTo: removed) }
            return
        }
        // A removed dashboard whose copy still waits to be taken out of
        // what's set aside is removed, not kept with the unreadable ones.
        var waiting = pendingSetAsideForgets.reduce(into: Set<UUID>()) { $0.formUnion($1.aside); $0.insert($1.id) }
        if let removed { waiting.insert(removed) }
        let saved = (saved ?? Set(savedDashboardRegistry.dashboards.map(\.id)))
            .union(unreadable.subtracting(waiting))
        LocationSharingController.shared.endSharing(unlessBoundTo: saved)
        dropRelayPairingsOfRemovedDashboards(saved: saved)
        endHealthAndPhoneSharing(unlessBoundTo: saved)
    }

    /// Location, health and phone sharing bound to `removed`, and only it.
    private func endSharing(boundTo removed: UUID) {
        LocationSharingController.shared.endSharing(boundTo: removed)
        var others = Set<UUID>()
        if let destination = healthSyncPreferences.destination { others.insert(destination.dashboardID) }
        if let destination = phoneSync.preferences.destination { others.insert(destination.dashboardID) }
        others.remove(removed)
        endHealthAndPhoneSharing(unlessBoundTo: others)
    }

    private func endHealthAndPhoneSharing(unlessBoundTo saved: Set<UUID>) {
        // Each turn-off checks that sharing still goes there when it runs:
        // a turn-on for the dashboard in use may have come first.
        if let destination = healthSyncPreferences.destination, !saved.contains(destination.dashboardID) {
            Task {
                guard healthSyncPreferences.destination == destination else { return }
                await turnOffHealthSync(deleteFromHost: false)
            }
        }
        if let destination = phoneSync.preferences.destination, !saved.contains(destination.dashboardID) {
            Task {
                guard phoneSync.preferences.destination == destination else { return }
                await turnOffPhoneSync(deleteFromHost: false)
            }
        }
    }
}

// MARK: - Dashboard names

extension AppState {
    /// Settings > Saved Dashboards' Rename: the name every list, badge and
    /// switch shows for this dashboard. An empty one goes back to the
    /// automatic name (SavedDashboardLabel.automatic).
    func renameDashboard(_ id: UUID, to name: String) {
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }) else { return }
        var registry = savedDashboardRegistry
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SavedDashboardLabel.maxLength))
        if trimmed.isEmpty {
            registry.dashboards[index].named = nil
            let others = registry.dashboards.filter { $0.id != id }.map(\.label)
            registry.dashboards[index].label = SavedDashboardLabel.automatic(for: registry.dashboards[index], existingLabels: others)
        } else {
            registry.dashboards[index].named = true
            registry.dashboards[index].label = trimmed
        }
        guard registry != savedDashboardRegistry else { return }
        commitDashboardRegistry(registry)
        relabelWidgetSnapshot(dashboardID: id)
    }

    /// A sign-in code's name (DashboardConnectLink.name) for the dashboard
    /// its sign-in just saved: the code named it, so Hermes' own name never
    /// replaces it, and Rename still can (an empty one goes back to the
    /// automatic name). Unique among the other saved dashboards' names
    /// ("Kitchen Mac 2"). A dashboard the person named keeps its name.
    func nameDashboardFromSignInCode(_ id: UUID, _ name: String) {
        guard let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }),
              !savedDashboardRegistry.dashboards[index].isNamed,
              let cleaned = DashboardConnectLink.displayName(name) else { return }
        var registry = savedDashboardRegistry
        let others = registry.dashboards.filter { $0.id != id }.map(\.label)
        registry.dashboards[index].named = true
        registry.dashboards[index].label = SavedDashboardLabel.unique(cleaned, among: others)
        guard registry != savedDashboardRegistry else { return }
        commitDashboardRegistry(registry)
        relabelWidgetSnapshot(dashboardID: id)
    }

    /// What a dashboard's plugin calls its Hermes (the capabilities route's
    /// `name`), read on connect and through a kept connection. A dashboard
    /// the person hasn't named, at an address that names nothing (an IP
    /// address or localhost), takes it as its name, so its badge isn't the
    /// address's first digit.
    /// Also its install's id (`hermesID`), from the same answer: none from
    /// an older plugin clears one an address held before.
    func noteDashboardHermesName(_ id: UUID?, _ name: String?, hermesID: String?) {
        guard let id, let index = savedDashboardRegistry.dashboards.firstIndex(where: { $0.id == id }) else { return }
        let reported = name.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SavedDashboardLabel.maxLength)) }
        let hermesName = reported?.isEmpty == false ? reported : nil
        var registry = savedDashboardRegistry
        registry.dashboards[index].hermesName = hermesName
        registry.dashboards[index].hermesID = hermesID
        let dashboard = registry.dashboards[index]
        if !dashboard.isNamed, SavedDashboardLabel.addressNamesNothing(dashboard.normalizedURL) {
            let others = registry.dashboards.filter { $0.id != id }.map(\.label)
            registry.dashboards[index].label = SavedDashboardLabel.automatic(for: dashboard, existingLabels: others)
        }
        guard registry != savedDashboardRegistry else { return }
        let relabelled = registry.dashboards[index].label != savedDashboardRegistry.dashboards[index].label
        commitDashboardRegistry(registry)
        if relabelled { relabelWidgetSnapshot(dashboardID: id) }
    }
}
