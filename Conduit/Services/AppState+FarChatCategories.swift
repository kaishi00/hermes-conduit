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

    /// The profile its synced preferences are read and written under: the
    /// one it's on, as its own sync uses when it's on screen.
    private func farChatCategoriesProfile(_ far: UUID) -> String {
        keptDashboardRuntimes[far]?.runtime.activeProfile ?? rememberedActiveProfile(for: far) ?? "default"
    }

    private func farChatCategoriesSyncs(_ far: UUID) -> Bool {
        syncedPreferences.isEnabled
            && keptDashboardRuntimes[far]?.runtime.notifierPlugin.reports(SyncedPreferencesEngine.capability) == true
    }

    /// Sends another dashboard's categories to its host, behind any send
    /// still on its way there; each sends the copy saved when it goes. Not
    /// connected, it stays marked and goes on its next read.
    @discardableResult
    func sendFarChatCategories(_ far: UUID) -> Task<Bool, Never>? {
        guard syncedPreferences.isEnabled else { return nil }
        markFarChatCategoriesUnsent(far, true)
        guard farChatCategoriesSyncs(far), let bridge = keptDashboardRuntimes[far]?.bridge else { return nil }
        let previous = farChatCategoriesUploadTail[far]
        let task = Task { @MainActor [weak self] () -> Bool in
            _ = await previous?.value
            guard let self, self.keptDashboardRuntimes[far]?.bridge === bridge,
                  self.isInCombinedGroup(far), far != self.dashboardIDOnScreen else { return false }
            let revision = self.farChatCategoriesRevisions[far] ?? 0
            let value: Any = self.chatCategories(forDashboard: far).value ?? NSNull()
            let body: [String: Any] = [
                "installation_id": self.agentSettings.installationID,
                "device": SyncedPreferencesController.deviceName,
                "changes": [ChatCategories.syncKey: value],
            ]
            let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: self.farChatCategoriesProfile(far))
            do {
                _ = try await bridge.requestJSON(path: path, method: "PUT", body: body)
            } catch {
                return false
            }
            // A change made while it was out has its own send.
            if (self.farChatCategoriesRevisions[far] ?? 0) == revision {
                self.markFarChatCategoriesUnsent(far, false)
            }
            return true
        }
        farChatCategoriesUploadTail[far] = task
        return task
    }

    /// Reads another combined dashboard's synced categories once per kept
    /// connection, with its chats: its host's copy wins, as it does when
    /// the dashboard comes on screen, unless a change made here hasn't
    /// reached it yet; that one is sent instead. A read sent before a
    /// change made here doesn't land.
    func readFarChatCategories(dashboardID far: UUID, bridge: DashboardTicketBridge) async {
        guard farChatCategoriesSyncs(far), keptDashboardRuntimes[far]?.bridge === bridge else { return }
        let bridgeID = ObjectIdentifier(bridge)
        guard farChatCategoriesReadBridges[far] != bridgeID else { return }
        if farChatCategoriesUnsent(far) {
            if await sendFarChatCategories(far)?.value == true, !farChatCategoriesUnsent(far) {
                farChatCategoriesReadBridges[far] = bridgeID
            }
            return
        }
        let revision = farChatCategoriesRevisions[far] ?? 0
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: farChatCategoriesProfile(far))
        let response = try? await readKeptDashboardJSON(bridge, path: path)
        guard let response,
              keptDashboardRuntimes[far]?.bridge === bridge,
              isInCombinedGroup(far), far != dashboardIDOnScreen,
              (farChatCategoriesRevisions[far] ?? 0) == revision,
              !farChatCategoriesUnsent(far),
              let values = response["values"] as? [String: Any] else { return }
        farChatCategoriesReadBridges[far] = bridgeID
        // A host that never kept the key leaves this phone's copy as it is.
        guard let entry = values[ChatCategories.syncKey] as? [String: Any] else { return }
        let synced = ChatCategories(value: entry["value"])
        guard synced != chatCategories(forDashboard: far) else { return }
        objectWillChange.send()
        farChatCategoryCache[far] = synced
        synced.save(to: defaults, scope: Self.dashboardPreferenceBucket(far))
    }

    /// Its kept connection went: the next one reads its host's copy anew.
    func forgetFarChatCategoriesRead(_ far: UUID) {
        farChatCategoriesReadBridges[far] = nil
    }
}
