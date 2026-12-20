//
//  AppState+CombinedBotActions.swift
//  Conduit
//
//  A bot of another combined dashboard in Bots Home: its long-press menu
//  offers the same items as this dashboard's bots (BotRosterMenu), and every
//  action goes to the bot's own dashboard. What fits over its kept
//  connection goes through it (ui_meta pin/hide, duplicate, delete, Share
//  with a guest); Edit Bot and New Group Chat need that dashboard's own
//  screen and switch there, as opening its bot does when it isn't kept.
//  Its menu's items follow its own dashboard's kept connection, never the
//  one on screen's.
//

import Foundation

extension AppState {
    // MARK: - Its own dashboard's connection

    /// Whether another combined dashboard keeps guests (`guests`, notifier#1771), as last read through its kept
    /// connection: its bot's menu offers Share with a guest only where its own host serves it.
    func servesGuests(onFarDashboard dashboardID: UUID) -> Bool {
        guard dashboardID != dashboardIDOnScreen, let kept = keptDashboardRuntimes[dashboardID],
              let report = combinedDashboardPluginCapabilities[dashboardID],
              report.bridge == ObjectIdentifier(kept.bridge) else { return false }
        return report.capabilities.contains(GuestsClient.capability)
    }

    // MARK: - Its plugin's report (Share with a guest)

    /// Asks each other combined dashboard's plugin report that hasn't answered yet, for a far bot's menu (Share
    /// with a guest where its own host keeps guests): returns true while one can still answer — a read that
    /// failed (its socket dropped, a timeout) is asked again a little later while Bots Home shows, as the
    /// desktop's menu does. A host that answered isn't asked again: a plugin that reported sets its
    /// capabilities, and one that isn't there (or an older Hermes with no capabilities route, 404 or 405) has
    /// said what it serves — nothing, so no guests.
    func ensureFarPluginReports() async -> Bool {
        var waiting = false
        for id in otherCombinedDashboardsBots.map(\.dashboardID) {
            guard let kept = keptDashboardRuntimes[id], kept.runtime.notifierPlugin.state == .unknown else { continue }
            do {
                let response = try await readKeptDashboardJSON(kept.bridge, path: NotifierPluginStatus.path)
                guard keptDashboardRuntimes[id]?.bridge === kept.bridge else { continue }
                keepPluginReport(response, of: kept, for: id)
            } catch {
                guard keptDashboardRuntimes[id]?.bridge === kept.bridge else { continue }
                let state = NotifierPluginStatus.state(from: error)
                if state == .unknown {
                    waiting = true
                } else if kept.runtime.notifierPlugin.state != state {
                    kept.runtime.notifierPlugin.state = state
                    objectWillChange.send()
                }
            }
        }
        return waiting
    }

    // MARK: - What its menu offers (its own dashboard, not the one on screen)

    /// Whether another combined dashboard's bot's manage items (Pin, Hide, Categories, Edit Bot, Duplicate,
    /// Delete) can be offered now: its own kept connection is connected and its bots were read this run (a
    /// kept copy from an earlier visit is never written). Whatever the dashboard on screen is doing — its own
    /// connection dropped, an older Hermes without bot mode — doesn't decide (`canManageBots` is its own).
    func canManageCombinedBot(_ bot: BotProfile, in dashboardID: UUID) -> Bool {
        guard dashboardID != activeDashboardID, let kept = keptDashboardRuntimes[dashboardID] else { return false }
        return Self.canManageFarBot(isKeptCopy: bot.isKeptCopy, hostConnected: kept.client.isConnected)
    }

    /// The rule behind `canManageCombinedBot`, for tests.
    static func canManageFarBot(isKeptCopy: Bool, hostConnected: Bool) -> Bool {
        !isKeptCopy && hostConnected
    }

    /// Whether another combined dashboard's bot's Groups submenu offers New Group Chat with… now: its bot is
    /// manageable here (its own kept connection, above), its Hermes hosts groups (its kept room read answered
    /// `groups.list`), and it has two of its own visible bots for the room — the people you've linked and the
    /// bots of your other Hermes are this Hermes's Links, so they count for this dashboard's rooms, not another's.
    func canStartGroupWithCombinedBot(_ bot: BotProfile, in dashboardID: UUID) -> Bool {
        let visible = (combinedDashboardBots[dashboardID]?.bots ?? []).filter { !$0.isHiddenByMeta }.count
        return Self.canStartFarGroup(
            isKeptCopy: bot.isKeptCopy,
            hostConnected: keptDashboardRuntimes[dashboardID]?.client.isConnected == true,
            isFar: dashboardID != activeDashboardID,
            groupsAvailable: combinedDashboardGroupsAvailable[dashboardID] == true,
            botHidden: bot.isHiddenByMeta,
            visibleBots: visible
        )
    }

    /// The rule behind `canStartGroupWithCombinedBot`, for tests.
    static func canStartFarGroup(isKeptCopy: Bool, hostConnected: Bool, isFar: Bool, groupsAvailable: Bool,
                                 botHidden: Bool, visibleBots: Int) -> Bool {
        guard isFar, !botHidden, groupsAvailable,
              canManageFarBot(isKeptCopy: isKeptCopy, hostConnected: hostConnected) else { return false }
        return GroupCreateLimits.offersNewGroup(visibleBots: visibleBots, invitesPeople: false)
    }

    /// Whether another combined dashboard's bot's menu offers Start a Room with… now: the room is being started
    /// on the dashboard on screen (`canStartGroups`), the bot isn't hidden, and a Link to its Hermes can bring it
    /// (`bringsFar`). Its own dashboard's groups and bots don't decide this — nothing is asked of its Hermes.
    static func canStartFarRoom(onScreenCanStartGroups: Bool, botHidden: Bool, linkBrings: Bool) -> Bool {
        onScreenCanStartGroups && !botHidden && linkBrings
    }

    /// A guests client on another combined dashboard, through its kept connection (nil when it isn't kept
    /// connected): Share with a guest from its bot's menu writes there, as this dashboard's writes here.
    func guestsClient(onFarDashboard dashboardID: UUID) -> GuestsClient? {
        guard dashboardID != dashboardIDOnScreen,
              let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected else { return nil }
        let bridge = kept.bridge
        let parameter = kept.runtime.notifierPlugin.roomDashboardProfileParameter
        return GuestsClient(dashboardID: dashboardID, setupParameter: parameter, setupAvailable: { [weak self] in
            guard let current = self?.keptDashboardRuntimes[dashboardID], current.bridge === bridge,
                  current.client.isConnected else { return false }
            let plugin = current.runtime.notifierPlugin
            return plugin.reports(RoomSetupClient.capability) && plugin.reports(GuestsClient.capability)
                && plugin.roomDashboardProfileParameter == parameter
        }) { [weak self] path, method, body, timeout in
            guard let self, let current = self.keptDashboardRuntimes[dashboardID], current.bridge === bridge,
                  current.client.isConnected else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: timeout ?? GuestsClient.mailboxTimeoutMilliseconds)
        }
    }

    // MARK: - Switching there (Edit Bot, New Group Chat)

    /// Switches to another combined dashboard for an action on its bot (Edit Bot, New Group Chat with it) and
    /// waits for its sync, as opening its bot does. Refused during a call the switch would end, saying so.
    /// `stillWanted` is asked before the switch, while waiting for its sync and after it: a newer navigation
    /// there stops the switch taking the screen. True when that dashboard is the one on screen afterward and
    /// `stillWanted` held; false when it didn't, the switch was refused, or its sync wasn't for this dashboard.
    @discardableResult
    func switchToCombinedDashboardForBot(in dashboardID: UUID,
                                         stillWanted: @escaping () -> Bool = { true }) async -> Bool {
        guard dashboardID != activeDashboardID else { return true }
        guard stillWanted(), !refusesCombinedSwitchDuringCall(to: dashboardID) else { return false }
        await switchToCombinedDashboardUntilSettled(dashboardID, stillWanted: stillWanted)
        return !Task.isCancelled && stillWanted() && activeDashboardID == dashboardID
    }

    /// Switches to the bot's own dashboard and hands it back as that dashboard's roster names it, for its editor
    /// or its New Group Chat sheet. Nil when the switch didn't land or its roster no longer lists the bot.
    func switchToCombinedDashboardAndFindBot(_ bot: BotProfile, in dashboardID: UUID) async -> BotProfile? {
        guard await switchToCombinedDashboardForBot(in: dashboardID) else { return nil }
        return shownBotRoster.first { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame }
    }

    // MARK: - New Chat

    /// New Chat for another combined dashboard's bot: made on its own Hermes and opened there in place, with no
    /// switch (`startFarNewChat`); a dashboard whose kept connection can't take it now is switched to, and the chat
    /// started there as New Chat does on its screen.
    func startNewChatForCombinedBot(_ bot: BotProfile, in dashboardID: UUID) {
        if dashboardID == activeDashboardID {
            dismissSidebarDrawer(opening: true)
            startNewChat(inProfile: bot.name)
            return
        }
        let navigation = chatNavigationGeneration
        let stillWanted: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.chatNavigationGeneration == navigation && self.activeDashboardID != dashboardID
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch await self.startFarNewChat(profile: bot.name, in: dashboardID, stillWanted: stillWanted) {
            case .started:
                return
            case .failed(let said):
                if let said, self.chatNavigationGeneration == navigation { self.showChatOpenFailure(said) }
            case .notInPlace:
                // A chat the person opened meanwhile is the newer choice: no switch, nor a chat, for this then.
                guard stillWanted(),
                      await self.switchToCombinedDashboardForBot(in: dashboardID, stillWanted: { [weak self] in
                          self?.chatNavigationGeneration == navigation
                      }),
                      self.chatNavigationGeneration == navigation else { return }
                self.startNewChat(inProfile: bot.name)
            }
        }
    }

    // MARK: - Its look: Pin and Hide

    /// Pins or unpins another combined dashboard's bot on its own Hermes (ui_meta `pinned`), as `setBotPinned`
    /// does on screen: a fresh read merges the patch, once more on a conflict. Nil when saved, else what to say.
    func setCombinedBotPinned(_ bot: BotProfile, in dashboardID: UUID, pinned: Bool) async -> String? {
        guard dashboardID != activeDashboardID, let kept = keptDashboardRuntimes[dashboardID],
              kept.client.isConnected, !bot.isKeptCopy else {
            return AppLocalization.string("Connect to Hermes to manage bots.")
        }
        let saved = await writeCombinedBotMeta(bot, in: dashboardID, patch: ["pinned": pinned])
        return saved ? nil : AppLocalization.string("Could not update \(bot.displayLabel).")
    }

    /// Hides or shows another combined dashboard's bot on its own Hermes (ui_meta `hidden`), as `setBotHidden` does.
    func setCombinedBotHidden(_ bot: BotProfile, in dashboardID: UUID, hidden: Bool) async -> String? {
        guard dashboardID != activeDashboardID, let kept = keptDashboardRuntimes[dashboardID],
              kept.client.isConnected, !bot.isKeptCopy else {
            return AppLocalization.string("Connect to Hermes to manage bots.")
        }
        let saved = await writeCombinedBotMeta(bot, in: dashboardID, patch: ["hidden": hidden])
        return saved ? nil : AppLocalization.string("Could not update \(bot.displayLabel).")
    }

    /// A bot's ui_meta patch on its own dashboard through the kept connection: read fresh, merged and written
    /// with its revision, once more on a conflict; Bots Home's read of that dashboard is refreshed after.
    private func writeCombinedBotMeta(_ bot: BotProfile, in dashboardID: UUID, patch: [String: Any?]) async -> Bool {
        guard let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected else { return false }
        let client = kept.client
        for _ in 0..<2 {
            guard let roster = try? await client.botRoster(),
                  let fresh = roster.bots.first(where: { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame }),
                  let result = try? await client.configureBotProfile(
                      name: fresh.name,
                      botMeta: BotMetaPatch.merged(existing: fresh.botMeta, patch: patch),
                      expectedMetaRevision: fresh.botMetaRevision
                  ) else { return false }
            switch BotMetaWriteOutcome(configureResult: result) {
            case .persisted, .unsupported:
                await readOtherCombinedDashboardsBots(force: true)
                return true
            case .conflict:
                continue
            case .failed:
                return false
            }
        }
        return false
    }

    // MARK: - Duplicate

    /// Duplicate for another combined dashboard's bot, on its own Hermes as `duplicateBot` does here: a copy
    /// `<name>-N` (a name its own roster lacks, read fresh there), its picture and look copied over. Answers the
    /// notice to show: what was made, or why not.
    func duplicateCombinedBot(_ bot: BotProfile, in dashboardID: UUID) async -> String {
        guard dashboardID != activeDashboardID, let kept = keptDashboardRuntimes[dashboardID],
              kept.client.isConnected, !bot.isKeptCopy else {
            return AppLocalization.string("Connect to Hermes to manage bots.")
        }
        let client = kept.client
        let roster: BotRosterSnapshot
        do {
            roster = try await client.botRoster()
        } catch {
            return AppLocalization.string("Could not duplicate the bot: \(UserFacingError.message(for: error))")
        }
        let source = roster.bots.first { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame } ?? bot
        guard let name = BotDuplicate.name(for: source.name, taken: roster.bots.map(\.name)) else {
            return AppLocalization.string("No free name for the copy of \(bot.displayLabel).")
        }
        do {
            _ = try await client.createBotProfile(params: BotDuplicate.createParams(name: name, source: source))
        } catch {
            return AppLocalization.string("Could not duplicate the bot: \(UserFacingError.message(for: error))")
        }
        // A clone copies the config, not the asset store: the photo is copied first, so the look only claims one
        // the copy holds. The phone's copy of that dashboard's pictures takes the copy's too, so Bots Home draws
        // its face there at once.
        var photoCopied = !source.hasAvatar
        if source.hasAvatar, let png = try? await client.botAvatar(name: source.name) {
            do {
                try await client.setBotAvatar(name: name, png: png)
                photoCopied = true
                _ = try? profileAppearanceStore.saveMirroredAvatar(png, for: name, dashboardID: dashboardID)
            } catch {
                photoCopied = false
            }
        }
        var metaSaved = false
        var lookSaved = false
        if let result = try? await client.configureBotProfile(
            name: name,
            botMeta: BotDuplicate.meta(from: source, photoCopied: photoCopied)
        ) {
            metaSaved = BotMetaWriteOutcome(configureResult: result) != .failed
            lookSaved = photoCopied && metaSaved
        }
        await readOtherCombinedDashboardsBots(force: true)
        if lookSaved {
            return AppLocalization.string("Made \(name), a full copy of \(bot.displayLabel).")
        }
        return metaSaved
            ? AppLocalization.string("Made \(name), a full copy of \(bot.displayLabel), but its picture was not copied.")
            : AppLocalization.string("Made \(name), a full copy of \(bot.displayLabel), but its look was not copied.")
    }

    // MARK: - Delete

    /// A bot's chat ids its pinned replies are kept under on another combined dashboard: the sessions that
    /// dashboard's own runtime saw opened as the bot's (its in-place Bot Chats), and its canonical chat.
    func farBotChatPinSessionIDs(of bot: BotProfile, on dashboardID: UUID) -> Set<String> {
        var ids = Set((keptDashboardRuntimes[dashboardID]?.runtime.botChatSessionProfiles ?? [:]).compactMap { id, owner in
            owner.caseInsensitiveCompare(bot.name) == .orderedSame ? id : nil
        })
        for id in [bot.canonicalSession?.id, bot.canonicalSession?.resolvedID] {
            if let id = ChatScrollIdentityNormalization.sessionID(id) { ids.insert(id) }
        }
        return ids
    }

    /// Whether another combined dashboard's bot can be deleted: not its primary profile, and not the profile that
    /// dashboard is working in as this phone remembers it (`canDeleteBot`).
    func canDeleteCombinedBot(_ bot: BotProfile, in dashboardID: UUID) -> Bool {
        guard !bot.isKeptCopy, bot.isDeletable else { return false }
        let inUse = rememberedActiveProfile(for: dashboardID) ?? "default"
        return bot.name.caseInsensitiveCompare(inUse) != .orderedSame
    }

    /// Permanently deletes another combined dashboard's bot on its own Hermes (`DELETE /api/profiles/<name>`,
    /// as `deleteBot` does here), through its kept connection, and forgets what this phone kept for it on that
    /// dashboard. Nil when gone, else what to say.
    func deleteCombinedBot(_ bot: BotProfile, in dashboardID: UUID) async -> String? {
        if dashboardID == activeDashboardID { return await deleteBot(bot) }
        guard canDeleteCombinedBot(bot, in: dashboardID) else {
            return AppLocalization.string("This profile can't be deleted from here.")
        }
        guard let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected else {
            return AppLocalization.string("Connect to Hermes to manage bots.")
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        let encodedName = bot.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? bot.name
        // Its chats' ids, from the dashboard it lives on and before the await: the screen may move meanwhile.
        let botChatIDs = farBotChatPinSessionIDs(of: bot, on: dashboardID)
        do {
            // The gateway waits up to 10 s for a running profile gateway to stop before removing the directory.
            _ = try await kept.bridge.requestJSON(path: "/api/profiles/\(encodedName)", method: "DELETE",
                                                  timeoutMilliseconds: 30_000)
        } catch DashboardTicketBridgeError.answeredAfterSwitch {
            // Hermes deleted it, but that kept connection was let go meanwhile: what this phone kept for it on
            // its dashboard still goes below, as this dashboard's delete does (#2599).
        } catch {
            return AppLocalization.string("Could not delete \(bot.displayLabel): \(UserFacingError.message(for: error))")
        }
        // What this phone kept for it on that dashboard goes too, as its own delete does here.
        let pinsBucket = Self.dashboardPreferenceBucket(dashboardID)
        forgetPinnedReplies(profile: bot.name, dashboard: pinsBucket)
        forgetBotChatPinnedReplies(of: bot, dashboard: pinsBucket, sessionIDs: botChatIDs)
        offlineChatCache.removeHeldRows(dashboardID: dashboardID, profile: bot.name)
        offlineChatCache.removeKeptAnswers(dashboardID: dashboardID, profile: bot.name)
        forgetBotChatCopy(dashboardID: dashboardID, bot: bot.name)
        profileAppearanceStore.removeAvatar(for: bot.name, dashboardID: dashboardID)
        if let owner = ConduitBackgroundOwner(dashboard: dashboardID, profile: bot.name) {
            ConduitBackgroundStore.shared.forget(owner)
        }
        changeChatCategories(on: dashboardID) { $0.forgetting(profile: bot.name) }
        // Out of what this phone kept of that dashboard's bots at once, so Bots Home draws no more of it there,
        // and a roster read asked before the delete can't put it back.
        let owner = DashboardRuntimeOwner(dashboardID: dashboardID, bridge: kept.bridge,
                                          switchGeneration: dashboardSwitchGeneration)
        keepWrittenChange(KeptBotRoster.self, KeptRoute.botRoster, profile: KeptRoute.everyProfile, on: owner) { copy in
            copy.bots.removeAll { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame }
        }
        if let stored = combinedDashboardBots[dashboardID] {
            let gone: (BotProfile) -> Bool = { $0.name.caseInsensitiveCompare(bot.name) == .orderedSame }
            combinedDashboardBots[dashboardID] = CombinedDashboardBots(
                client: stored.client, bots: stored.bots.filter { !gone($0) }, avatars: stored.avatars,
                // Now, not its last read's time: a roster read asked before the delete that lands after it
                // compares with this and is dropped (`readOtherCombinedDashboardsBots`).
                at: Date(), glows: stored.glows.filter { $0.key.caseInsensitiveCompare(bot.name) != .orderedSame },
                hiddenBots: stored.hiddenBots.filter { !gone($0) }
            )
        }
        if var work = combinedDashboardBotWork[dashboardID] {
            work[bot.name.lowercased()] = nil
            combinedDashboardBotWork[dashboardID] = work
        }
        // Its Bot Chats leave the widgets' last chats too.
        publishCombinedWidgetWorkspaces()
        await readOtherCombinedDashboardsBots(force: true)
        return nil
    }
}
