//
//  AppState+FarChatCategories.swift
//  Conduit
//
//  Chat categories across combined dashboards (issue 3899). In All, the
//  Chats list shows every combined dashboard's chats, so its headings
//  gather each category's chats from all of them, by name, as All gathers
//  every profile's. Another dashboard's chat is filed on that dashboard:
//  in its copy saved on this phone (the one it shows when it's on screen)
//  and, with Sync across devices on, in its host's `chats.categories`,
//  sent through its kept connection, so its own list and Conduit for
//  desktop show it too.
//

import Foundation

extension AppState {
    /// A dashboard's chat categories: the screen's in use, or another's as
    /// saved on this phone.
    func chatCategories(forDashboard dashboardID: UUID?) -> ChatCategories {
        guard let dashboardID, dashboardID != dashboardIDOnScreen else { return chatCategories }
        if let kept = farChatCategoryCache[dashboardID] { return kept }
        let saved = ChatCategories(defaults: defaults, scope: Self.dashboardPreferenceBucket(dashboardID))
        farChatCategoryCache[dashboardID] = saved
        return saved
    }

    /// The other combined dashboard a row is filed on; nil for the screen's own.
    func farCategoryDashboard(of session: SessionSummary) -> UUID? {
        guard let far = session.combinedDashboardID, far != dashboardIDOnScreen else { return nil }
        return far
    }

    /// The dashboards whose chats the Chats list files, the screen's
    /// first: in All, every other combined dashboard's too, as the list
    /// shows their chats.
    var chatCategoryDashboards: [UUID?] {
        let screen = dashboardIDOnScreen
        guard isAllProfilesChatsOn, isInCombinedGroup(screen) else { return [screen] }
        return [screen] + savedDashboardRegistry.dashboards
            .filter { $0.id != screen && isInCombinedGroup($0.id) }
            .map { Optional($0.id) }
    }

    /// What the Chats list's headings and Category menus read: the screen's
    /// categories with, in All, every other combined dashboard's. A heading
    /// holds a name's chats from every dashboard, in the screen's order,
    /// then the names only another dashboard orders or has, in its order. Each
    /// dashboard's filings stay under a key of their own (two dashboards
    /// can name one profile alike); rows are found by `chatCategory`.
    var listedChatCategories: ChatCategories {
        let dashboards = chatCategoryDashboards
        guard dashboards.count > 1 else { return chatCategories }
        var order: [String] = []
        var chats: [String: [String: String]] = [:]
        for dashboardID in dashboards {
            let categories = chatCategories(forDashboard: dashboardID)
            for name in categories.order.names + categories.names where !order.contains(where: { BotCategories.same($0, name) }) {
                order.append(name)
            }
            let bucket = Self.dashboardPreferenceBucket(dashboardID)
            // A name two dashboards spell differently reads as the first one's
            // spelling, as its heading does.
            for (profile, filed) in categories.chats {
                chats[bucket + "\u{1F}" + profile] = filed.mapValues { name in
                    order.first(where: { BotCategories.same($0, name) }) ?? name
                }
            }
        }
        return ChatCategories(order: BotOrder(names: order), chats: chats)
    }

    /// A row's category as the list's headings spell it: another
    /// dashboard's `work` sits under the screen's `Work`.
    func listedChatCategory(_ session: SessionSummary, in listed: ChatCategories) -> String? {
        guard let name = chatCategory(session) else { return nil }
        return listed.order.names.first(where: { BotCategories.same($0, name) }) ?? name
    }

    /// Changes the categories on every dashboard the list files: a rename,
    /// a delete or a heading's move reaches each one that has it.
    func changeListedChatCategories(_ change: (ChatCategories) -> ChatCategories) {
        for dashboardID in chatCategoryDashboards {
            if let far = dashboardID, far != dashboardIDOnScreen {
                changeFarChatCategories(far, change)
            } else {
                setChatCategories(change(chatCategories))
            }
        }
    }

    /// Files another combined dashboard's chat on that dashboard, under its
    /// own profile there.
    func fileFarChat(_ session: SessionSummary, in far: UUID, under name: String?) {
        let owner = farChatMarksRow(session, in: far)
        changeFarChatCategories(far) { categories in
            categories.filing(
                SessionPinSync.pinIDs(for: owner.row),
                pinID: SessionPinSync.pinID(for: owner.row),
                profile: Self.chatCategoryProfile(owner.profile, in: categories),
                under: name
            )
        }
    }

    /// Changes another combined dashboard's categories: saved on this phone
    /// under that dashboard, and sent to its host.
    func changeFarChatCategories(_ far: UUID, _ change: (ChatCategories) -> ChatCategories) {
        let before = chatCategories(forDashboard: far)
        let changed = change(before)
        guard changed != before else { return }
        objectWillChange.send()
        farChatCategoryCache[far] = changed
        changed.save(to: defaults, scope: Self.dashboardPreferenceBucket(far))
        farChatCategoriesRevisions[far, default: 0] &+= 1
        sendFarChatCategories(far)
    }

    /// The copy a dashboard's host keeps in `profile` (by default the one the
    /// dashboard is on) that this phone last agreed with, kept across
    /// launches: a change made here is what differs from it. Each profile's
    /// copy is agreed apart, since the host keeps one per profile and another
    /// device may write another profile's (issue 4367).
    func chatCategoriesBase(_ dashboardID: UUID?, profile: String? = nil) -> ChatCategories {
        ChatCategories(value: agreedChatCategories(dashboardID, profile: profile) as? [String: Any])
    }

    func hasChatCategoriesBase(_ dashboardID: UUID?, profile: String? = nil) -> Bool {
        agreedChatCategories(dashboardID, profile: profile) != nil
    }

    /// A profile's agreed copy as kept. Before each profile had one (issue
    /// 4367): what the profile's sync ledger says this phone had right after
    /// it last synced on screen, which is surely that profile's, else, until
    /// the dashboard keeps any profile's, the one copy it kept then, for the
    /// profile it's on (the one that most likely agreed on it). Either way a
    /// filing taken out here since is still a change, not one the host's
    /// copy brings back. Nil when this phone never agreed on one.
    private func agreedChatCategories(_ dashboardID: UUID?, profile: String?) -> Any? {
        let bases = chatCategoriesBases(dashboardID)
        if let kept = bases[chatCategoriesBaseProfile(dashboardID, profile)] { return kept }
        let named = profile ?? chatCategoriesSyncProfile(dashboardID)
        if let dashboardID, let ledger = syncedPreferences.ledger(for: "\(dashboardID.uuidString)|\(named)") {
            // A key the ledger lacks had the default: nothing filed.
            return ledger.lastLocal[ChatCategories.syncKey]
                .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } ?? [String: Any]()
        }
        guard bases.isEmpty, named.lowercased() == chatCategoriesSyncProfile(dashboardID).lowercased() else { return nil }
        return defaults.object(forKey: ChatCategories.legacyBaseStorageKey(scope: Self.dashboardPreferenceBucket(dashboardID)))
    }

    /// Whether this phone has agreed on a copy with any of the dashboard's
    /// profiles (or, before issue 4367, with the dashboard): its own copy
    /// then holds what was synced, not only what was filed here.
    func hasAnyChatCategoriesBase(_ dashboardID: UUID?) -> Bool {
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        return !chatCategoriesBases(dashboardID).isEmpty
            || defaults.object(forKey: ChatCategories.legacyBaseStorageKey(scope: bucket)) != nil
    }

    func setChatCategoriesBase(_ categories: ChatCategories?, for dashboardID: UUID?, profile: String? = nil) {
        let key = ChatCategories.baseStorageKey(scope: Self.dashboardPreferenceBucket(dashboardID))
        var bases = chatCategoriesBases(dashboardID)
        // An agreed empty copy is kept as one, apart from no copy agreed yet.
        bases[chatCategoriesBaseProfile(dashboardID, profile)] = categories.map { $0.value ?? [String: Any]() }
        if bases.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(bases, forKey: key) }
        // The copy kept before issue 4367 was the first profile's to agree
        // since; no other profile's.
        if !bases.isEmpty {
            defaults.removeObject(forKey: ChatCategories.legacyBaseStorageKey(scope: Self.dashboardPreferenceBucket(dashboardID)))
        }
    }

    /// Every agreed copy of a dashboard goes (its lists are forgotten).
    func forgetChatCategoriesBases(for dashboardID: UUID?) {
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        defaults.removeObject(forKey: ChatCategories.baseStorageKey(scope: bucket))
        defaults.removeObject(forKey: ChatCategories.legacyBaseStorageKey(scope: bucket))
    }

    private func chatCategoriesBases(_ dashboardID: UUID?) -> [String: Any] {
        defaults.dictionary(forKey: ChatCategories.baseStorageKey(scope: Self.dashboardPreferenceBucket(dashboardID))) ?? [:]
    }

    /// The profile an agreed copy is kept under: the one named, else the one
    /// the dashboard is on, in lower case, as profiles match in any case.
    private func chatCategoriesBaseProfile(_ dashboardID: UUID?, _ profile: String?) -> String {
        (profile ?? chatCategoriesSyncProfile(dashboardID)).lowercased()
    }

    /// The profile a dashboard's synced categories are read and written
    /// under: the one it's on, as its own sync uses when it's on screen.
    func chatCategoriesSyncProfile(_ dashboardID: UUID?) -> String {
        if dashboardID == dashboardIDOnScreen { return runtimeOnScreen.activeProfile }
        guard let dashboardID else { return "default" }
        return keptDashboardRuntimes[dashboardID]?.runtime.activeProfile ?? rememberedActiveProfile(for: dashboardID) ?? "default"
    }

    /// The host's copy read through `bridge`, with this phone's changes
    /// since the copy they last agreed on laid over it, saved here; that
    /// copy is what they agree on now, so what's left to send is only
    /// what changed here. False when it couldn't be read.
    private func layFarChatCategoriesOverHostCopy(_ far: UUID, bridge: DashboardTicketBridge, profile: String) async -> Bool {
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
        guard let response = try? await readKeptDashboardJSON(bridge, path: path),
              farChatCategoriesSends(far, over: bridge),
              let values = SyncedPreferencesEngine.hostValues(response) else { return false }
        farChatCategoriesReadBridges[far] = ObjectIdentifier(bridge)
        // A key the host cleared (the plugin drops it) or never kept holds
        // nothing: what this phone filed since they agreed stays.
        let host = ChatCategories(value: values[ChatCategories.syncKey])
        let local = chatCategories(forDashboard: far)
        let laid = ChatCategories.merging(local: local, base: chatCategoriesBase(far, profile: profile), host: host)
        setChatCategoriesBase(host, for: far, profile: profile)
        if laid != local {
            objectWillChange.send()
            farChatCategoryCache[far] = laid
            laid.save(to: defaults, scope: Self.dashboardPreferenceBucket(far))
        }
        return true
    }

    // MARK: - Its host's copy

    /// Far dashboards whose categories changed here and their host hasn't
    /// taken yet, by bucket, kept across launches: their next read sends
    /// this phone's copy instead of taking the host's.
    static let farChatCategoriesUnsentKey = "conduit.chatCategories.unsent.v1"

    func farChatCategoriesUnsent(_ far: UUID) -> Bool {
        (defaults.stringArray(forKey: Self.farChatCategoriesUnsentKey) ?? []).contains(Self.dashboardPreferenceBucket(far))
    }

    func markFarChatCategoriesUnsent(_ dashboardID: UUID?, _ unsent: Bool) {
        let bucket = Self.dashboardPreferenceBucket(dashboardID)
        var marked = defaults.stringArray(forKey: Self.farChatCategoriesUnsentKey) ?? []
        guard marked.contains(bucket) != unsent else { return }
        if unsent { marked.append(bucket) } else { marked.removeAll { $0 == bucket } }
        if marked.isEmpty {
            defaults.removeObject(forKey: Self.farChatCategoriesUnsentKey)
        } else {
            defaults.set(marked, forKey: Self.farChatCategoriesUnsentKey)
        }
    }

    private func farChatCategoriesSyncs(_ far: UUID) -> Bool {
        syncedPreferences.isEnabled
            && keptDashboardRuntimes[far]?.runtime.notifierPlugin.reports(SyncedPreferencesEngine.capability) == true
    }

    /// Sends another dashboard's categories to its host, behind any send
    /// still on its way there: each reads the host's copy first and lays
    /// this phone's changes over it, so filings made elsewhere meanwhile
    /// aren't sent away. Not connected, or not taken, it stays marked and
    /// goes on its next read.
    @discardableResult
    func sendFarChatCategories(_ far: UUID) -> Task<Bool, Never>? {
        // Marked with sync off too, so turning it on lays the change over
        // the host's copy instead of taking that copy in its place.
        markFarChatCategoriesUnsent(far, true)
        guard farChatCategoriesSyncs(far), let bridge = keptDashboardRuntimes[far]?.bridge else { return nil }
        let previous = farChatCategoriesUploadTail[far]
        let task = Task { @MainActor [weak self] () -> Bool in
            _ = await previous?.value
            guard let self, self.farChatCategoriesSends(far, over: bridge) else { return false }
            // One profile for the read and the write.
            let profile = self.chatCategoriesSyncProfile(far)
            guard await self.layFarChatCategoriesOverHostCopy(far, bridge: bridge, profile: profile),
                  self.farChatCategoriesSends(far, over: bridge) else { return false }
            let revision = self.farChatCategoriesRevisions[far] ?? 0
            let sent = self.chatCategories(forDashboard: far)
            let value: Any = sent.value ?? NSNull()
            let body: [String: Any] = [
                "installation_id": self.agentSettings.installationID,
                "device": SyncedPreferencesController.deviceName,
                "changes": [ChatCategories.syncKey: value],
            ]
            let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
            do {
                _ = try await bridge.requestJSON(path: path, method: "PUT", body: body)
            } catch {
                return false
            }
            // Signed out, taken on screen (its own sync goes on from the mark)
            // or let go meanwhile: nothing here is that dashboard's to settle.
            guard self.farChatCategoriesSends(far, over: bridge) else { return false }
            // A change made while it was out has its own send.
            self.setChatCategoriesBase(sent, for: far, profile: profile)
            if (self.farChatCategoriesRevisions[far] ?? 0) == revision {
                self.markFarChatCategoriesUnsent(far, false)
            }
            return true
        }
        farChatCategoriesUploadTail[far] = task
        return task
    }

    /// Still another combined dashboard's, on the same kept connection,
    /// with Sync across devices on.
    private func farChatCategoriesSends(_ far: UUID, over bridge: DashboardTicketBridge) -> Bool {
        farChatCategoriesSyncs(far) && keptDashboardRuntimes[far]?.bridge === bridge
            && isInCombinedGroup(far) && far != dashboardIDOnScreen
    }

    /// Reads another combined dashboard's synced categories once per kept
    /// connection, with its chats: its host's copy wins, as it does when
    /// the dashboard comes on screen, unless a change made here hasn't
    /// reached it yet; that one is sent instead. A read sent before a
    /// change made here doesn't land.
    func readFarChatCategories(dashboardID far: UUID, bridge: DashboardTicketBridge) async {
        guard farChatCategoriesSyncs(far), keptDashboardRuntimes[far]?.bridge === bridge else { return }
        let bridgeID = ObjectIdentifier(bridge)
        // A change its host hasn't taken goes first, read already or not, so
        // a failed send is tried again with the next chats read.
        if farChatCategoriesUnsent(far) {
            if await sendFarChatCategories(far)?.value == true, !farChatCategoriesUnsent(far) {
                farChatCategoriesReadBridges[far] = bridgeID
            }
            return
        }
        guard farChatCategoriesReadBridges[far] != bridgeID else { return }
        let revision = farChatCategoriesRevisions[far] ?? 0
        let profile = chatCategoriesSyncProfile(far)
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
        let response = try? await readKeptDashboardJSON(bridge, path: path)
        // A change made here while it was out (its send may have landed
        // already) is newer than this copy.
        guard let response, farChatCategoriesSends(far, over: bridge), !farChatCategoriesUnsent(far),
              (farChatCategoriesRevisions[far] ?? 0) == revision,
              let values = SyncedPreferencesEngine.hostValues(response) else { return }
        farChatCategoriesReadBridges[far] = bridgeID
        // The plugin drops a key that's cleared, so a host without it holds
        // nothing once they've agreed on a copy; before that it never kept
        // one, and this phone's copy stays as it is. A profile whose copy
        // this phone hasn't agreed on while it agreed on another's (the host
        // keeps one per profile) is merged with this phone's, all of whose
        // filings count as made here, rather than taken in its place: the
        // phone's copy holds the other profile's synced filings (issue 4367).
        let agreed = hasChatCategoriesBase(far, profile: profile)
        let mergesFirst = !agreed && hasAnyChatCategoriesBase(far)
        guard agreed || mergesFirst || values[ChatCategories.syncKey] != nil else { return }
        let synced = ChatCategories(value: values[ChatCategories.syncKey])
        let local = chatCategories(forDashboard: far)
        let taken = agreed || mergesFirst
            ? ChatCategories.merging(local: local, base: chatCategoriesBase(far, profile: profile), host: synced) : synced
        setChatCategoriesBase(synced, for: far, profile: profile)
        if taken != local {
            objectWillChange.send()
            farChatCategoryCache[far] = taken
            taken.save(to: defaults, scope: Self.dashboardPreferenceBucket(far))
        }
        // Kept for a copy that differs from the agreed one with no mark (none
        // does today): it goes to its host rather than staying only here.
        if taken != synced { sendFarChatCategories(far) }
    }

    /// Its kept connection went: the next one reads its host's copy anew.
    func forgetFarChatCategoriesRead(_ far: UUID) {
        farChatCategoriesReadBridges[far] = nil
    }

    /// The dashboard on screen's categories its host hasn't taken from a
    /// change made while it was another's (issue 3899): laid over the host's
    /// copy, `host` when its sync read it already, for its own sync to send.
    /// `.useDevice` sends this phone's copy as it is. False when it has
    /// none. A host copy that can't be read fails the sync, so its whole
    /// unmerged copy never goes; it stays marked for the next one.
    func layUnsentChatCategoriesOverHost(_ host: [String: Any]?, start: SyncedPreferencesStart, changedHere: Bool = false, profile: String? = nil, read: () async throws -> [String: Any]?) async throws -> Bool {
        guard let screen = dashboardIDOnScreen, farChatCategoriesUnsent(screen) || changedHere else { return false }
        guard start != .useDevice else { return true }
        var values = host
        if values == nil { values = try await read() }
        // Not this sync's host or profile any more, or another dashboard on
        // screen meanwhile: it applies nothing.
        guard let values, dashboardIDOnScreen == screen, farChatCategoriesUnsent(screen) || changedHere else { return false }
        // A key the host cleared (the plugin drops it) or never kept holds nothing.
        let hostCopy = ChatCategories(value: values[ChatCategories.syncKey])
        setChatCategories(ChatCategories.merging(local: chatCategories, base: chatCategoriesBase(screen, profile: profile), host: hostCopy))
        setChatCategoriesBase(hostCopy, for: screen, profile: profile)
        // Owed until the host takes it: a sync that fails after this finds
        // the copy agreed on and no ledger, and would take the host's copy
        // in the merge's place (noteScreenChatCategoriesSynced clears it).
        markFarChatCategoriesUnsent(screen, true)
        return true
    }

    /// Its own sync landed: the host's answer is the copy it agrees with
    /// now, and an unsent mark it sent goes. A change made while it was
    /// out is marked, so it isn't lost to a read of the host's copy if this
    /// dashboard becomes another's before its next sync.
    func noteScreenChatCategoriesSynced(host values: [String: Any], sentUnsent: Bool, profile: String? = nil) {
        guard let screen = dashboardIDOnScreen else { return }
        let agreed = ChatCategories(value: values[ChatCategories.syncKey])
        if chatCategories != agreed {
            markFarChatCategoriesUnsent(screen, true)
        } else if sentUnsent {
            markFarChatCategoriesUnsent(screen, false)
        }
        setChatCategoriesBase(agreed, for: screen, profile: profile)
    }
}
