//
//  AppState+Boards.swift
//  Conduit
//
//  Where the open chat's checklist cards keep their ticks: on the host,
//  through the plugin's /boards/checklists route (RichChecklistMemory);
//  and where a diff card reads the whole of a long diff (/boards/diffs)
//  and a review card its rounds (/boards/reviews): the chat's own Hermes.
//

import Foundation

extension AppState {
    /// The profile whose store keeps the open chat's checklist ticks and
    /// card taps: where its turns run, so its next turn hears them. A Bot
    /// Chat runs in its bot's profile whatever profile is in use (issue
    /// 2520); every other chat, a workstream's included, in the one in use.
    var activeChatStoreProfile: String {
        guard chatOnScreenIsInScope else { return onChatRuntimeValue(unreachable: composerOwnerProfile) { activeChatStoreProfile } }
        guard let sessionID = activeSessionId, !sessionID.isEmpty else { return activeProfile }
        return botChatStoreProfile(forSessionID: sessionID) ?? activeProfile
    }

    /// The open chat's checklists on the host, or nil where they stay on
    /// this phone: a plugin without the route, the saved copy, a chat on
    /// its way.
    /// A far chat's (another combined dashboard's open in place) are its
    /// own dashboard's, read and saved there.
    var richChecklistContext: RichChecklistContext? {
        guard chatOnScreenIsInScope else { return onChatRuntimeValue(unreachable: nil) { richChecklistContext } }
        guard notifierPlugin.reports(RichChecklistContext.capability), offlineChatPresentation == nil else { return nil }
        let sessionIDs = activeChatArtifactSessionIDs
        guard !sessionIDs.isEmpty else { return nil }
        let profile = activeChatStoreProfile
        let dashboardID = activeDashboardID
        let scope = RichChecklistContext.scope(
            profile: RichChecklistContext.keyProfile(profile, dashboard: dashboardID),
            sessionIDs: sessionIDs)
        return RichChecklistContext(
            scope: scope,
            sessionIDs: sessionIDs,
            read: { [weak self] in
                guard let bridge = try self?.richChecklistBridge(
                    for: dashboardID,
                    floatingChecklist: (profile: profile, sessionIDs: sessionIDs)
                ) else { throw DashboardTicketBridgeError.notReady }
                return RichChecklistContext.ticks(try await bridge.requestJSON(
                    path: RichChecklistContext.readPath(profile: profile, sessionIDs: sessionIDs)))
            },
            save: { [weak self] body in
                guard let bridge = try self?.richChecklistBridge(
                    for: dashboardID,
                    floatingChecklist: (profile: profile, sessionIDs: sessionIDs)
                ) else { throw DashboardTicketBridgeError.notReady }
                return RichChecklistContext.ticks(try await bridge.requestJSON(
                    path: RichChecklistContext.savePath(profile: profile), method: "POST", body: body))
            })
    }

    /// What the open chat's cards' send and tap buttons go through, or nil
    /// where they can't (the saved copy, a chat on its way). A tap posts to
    /// the plugin's /boards/taps on the chat's own dashboard, then sends the
    /// user's message about it, which hears the tap (issue 1946).
    /// The open chat as its cards know it (RichCardActionContext.chat): its
    /// dashboard, profile and durable id, which outlives the runtime id it's
    /// open by and which a runtime id moved to another chat doesn't carry,
    /// as for a waiting send (durableComposerSessionID).
    var richCardChat: String? {
        guard chatOnScreenIsInScope else { return onChatRuntimeValue(unreachable: nil) { richCardChat } }
        guard let activeSessionId, !activeSessionId.isEmpty else { return nil }
        return RichCardActionContext.chat(dashboard: "\(activeDashboardID)", profile: activeProfile,
                                          sessionID: durableComposerSessionID(for: activeSessionId))
    }

    func richCardActionContext(canSend: Bool, keepsCardState: Bool = true) -> RichCardActionContext? {
        // A far chat's cards tap through its own dashboard's plugin.
        guard chatOnScreenIsInScope else {
            return onChatRuntimeValue(unreachable: nil) { richCardActionContext(canSend: canSend, keepsCardState: keepsCardState) }
        }
        guard offlineChatPresentation == nil else { return nil }
        let sessionIDs = activeChatArtifactSessionIDs
        guard !sessionIDs.isEmpty,
              let chat = richCardChat else { return nil }
        let profile = activeChatStoreProfile
        let dashboardID = activeDashboardID
        let tap: (@MainActor ([String: Any], String) async throws -> Void)?
        if notifierPlugin.reports(RichCardActionContext.capability) {
            let drops = notifierPlugin.reports(RichCardActionContext.dropCapability)
            tap = { [weak self] body, message in
                guard let self else { throw DashboardTicketBridgeError.notReady }
                let bridge = try self.richChecklistBridge(for: dashboardID)
                var body = body
                body["sessions"] = Array(sessionIDs.prefix(4))
                let answer: [String: Any] = try await bridge.requestJSON(
                    path: RichCardActionContext.tapPath(profile: profile), method: "POST", body: body)
                // The message goes only to the chat the card was tapped in, into
                // an empty composer: otherwise the host forgets the tap, so no
                // later message that starts with its label hears it.
                guard RichCardActionContext.mayFollowUp(
                    tappedIn: chat,
                    openChat: self.richCardChat,
                    composerIsEnabled: self.composerIsEnabled, draft: self.predictive.draft,
                    stagedAttachments: self.predictive.hasStagedAttachments,
                    sameChat: self.richCardChatsAreSame) else {
                    if let id = answer["id"] as? String, drops {
                        let _: [String: Any]? = try? await bridge.requestJSON(
                            path: RichCardActionContext.dropPath(profile: profile, id: id), method: "DELETE")
                    }
                    throw DashboardTicketBridgeError.notReady
                }
                self.requestBoardFollowUp(.send, text: message)
            }
        } else {
            tap = nil
        }
        var context = RichCardActionContext(sessionIDs: sessionIDs, chat: chat, canSend: canSend, composer: predictive,
                                            send: { [weak self] text in self?.requestBoardFollowUp(.send, text: text) },
                                            tap: tap)
        context.sameChat = { [weak self] old, new in self?.richCardChatsAreSame(old, new) ?? (old == new) }
        context.storeProfile = profile
        if keepsCardState, notifierPlugin.reports(ReplyCardAccess.capability) {
            context.replyCards = .through(profile: profile) { [weak self] in try? self?.richChecklistBridge(for: dashboardID) }
        }
        if keepsCardState, notifierPlugin.reports(PagesClient.cardsCapability) {
            context.keeping = CardKeeping(client: .through(profile: profile, exports: notifierPlugin.reports(CardExportAccess.capability)) { [weak self] in
                try? self?.richChecklistBridge(for: dashboardID)
            }, sessionIDs: sessionIDs)
        }
        if keepsCardState, notifierPlugin.reports(CardExportAccess.capability) {
            context.exports = .through(PagesClient.through(profile: profile) { [weak self] in
                try? self?.richChecklistBridge(for: dashboardID)
            })
        }
        if keepsCardState, notifierPlugin.reports(RichCardStateAccess.capability) {
            let readPath = RichCardStateAccess.readPath(profile: profile, sessionIDs: sessionIDs)
            let savePath = RichCardStateAccess.savePath(profile: profile)
            context.cardState = RichCardStateAccess(
                read: { [weak self] in
                    // The chat's own dashboard's, as for a tap; the card starts
                    // from its own values when it can't be read.
                    guard let bridge = try? self?.richChecklistBridge(for: dashboardID) else { return nil }
                    let answer: [String: Any]? = try? await bridge.requestJSON(path: readPath, timeoutMilliseconds: 5000)
                    return answer?["states"] as? [String: Any]
                },
                save: { [weak self] body in
                    guard let bridge = try? self?.richChecklistBridge(for: dashboardID) else { return false }
                    var body = body
                    body["sessions"] = Array(sessionIDs.prefix(4))
                    let answer: [String: Any]? = try? await bridge.requestJSON(path: savePath, method: "POST", body: body)
                    return answer != nil
                })
        }
        return context
    }

    /// Whether two of richCardChat's values are one chat: the same dashboard
    /// and profile, and the chat under another of its ids (a new chat's
    /// runtime id giving way to its durable one), as for a draft.
    func richCardChatsAreSame(_ old: String, _ new: String) -> Bool {
        if old == new { return true }
        guard let lhs = RichCardActionContext.parts(old), let rhs = RichCardActionContext.parts(new),
              lhs.dashboard == rhs.dashboard, lhs.profile == rhs.profile else { return false }
        // Read on the chat's own dashboard: a far chat's ids are its rows'.
        // (richCardChat names it as `activeDashboardID` reads in its scope.)
        let farID = farChatDashboardID
        let dashboard = farID != nil && String(describing: farID) == lhs.dashboard ? farID : activeDashboardID
        return composerDraftKeysAreSameChat(ComposerDraftKey(dashboard: dashboard, profile: lhs.profile, sessionID: lhs.sessionID),
                                            ComposerDraftKey(dashboard: dashboard, profile: rhs.profile, sessionID: rhs.sessionID))
    }

    /// The bridge a chat's checklists go through, taken when each read or
    /// save starts: only the chat's own dashboard's. After a switch the
    /// other Hermes would accept the chat's ids and answer as saved, so the
    /// tick stays unsent here and goes when the chat is drawn on its own
    /// dashboard again (#1745). A request already on its way when the
    /// switch lands is refused by the old bridge (answeredAfterSwitch).
    func richChecklistBridge(
        for dashboardID: UUID?,
        floatingChecklist: (profile: String, sessionIDs: [String])? = nil
    ) throws -> DashboardTicketBridge {
        if activeDashboardID == dashboardID, let bridge = dashboardTicketBridge { return bridge }
        // A far chat open in place (another combined dashboard's): its own
        // dashboard's kept connection, while the chat is still on screen.
        // For the active floating live card's own checklist (not generic board
        // taps or other chats on that dashboard), also serve its kept bridge.
        let allowedForFloat: Bool = {
            guard let floatingChecklist,
                  isFloatingLiveCardActive,
                  let active = floatingLiveCard.active,
                  active.dashboardID == dashboardID,
                  Self.profilesMatch(active.profile, floatingChecklist.profile) else { return false }
            if let durable = active.durableSessionID, !durable.isEmpty,
               floatingChecklist.sessionIDs.contains(durable) {
                return true
            }
            let runtimeForDash = dashboardID.flatMap { runtime(for: $0) }
            return floatingChecklist.sessionIDs.contains { id in
                guard active.sessionIDs.contains(id) else { return false }
                if let durable = active.durableSessionID, !durable.isEmpty,
                   let runtimeForDash,
                   let owner = runtimeForDash.conversationIdentityIndex.durableID(forRuntime: id, profile: active.profile),
                   !owner.isEmpty, owner != durable {
                    return false
                }
                return true
            }
        }()
        if let dashboardID,
           (dashboardID == farChatDashboardID || allowedForFloat),
           let runtime = runtime(for: dashboardID),
           let bridge = act(onRuntime: runtime, { dashboardTicketBridge }) {
            return bridge
        }
        throw DashboardTicketBridgeError.notReady
    }

    /// The dashboard whose Hermes kept the open chat's cards
    /// (richCardHostDashboard in the environment): a far chat's own
    /// (another combined dashboard's open in place), the one on screen's
    /// id otherwise. A far chat whose runtime is gone names its dashboard
    /// still, so its cards' reads find no connection rather than asking the
    /// screen's Hermes.
    var richCardHostDashboard: UUID? {
        guard chatOnScreenIsInScope else { return onChatRuntimeValue(unreachable: farChatDashboardID) { richCardHostDashboard } }
        return activeDashboardID
    }

    /// Whether a card may read on `dashboard`, another combined dashboard
    /// than the one on screen: the far chat's or group room's open in
    /// place, the Pulse page's while it shows that dashboard's chip, or a
    /// live call's that goes on there (its cards and saved transcript).
    func richCardMayReadOffScreen(_ dashboard: UUID) -> Bool {
        dashboard == farChatDashboardID || dashboard == callDashboardOffScreen
            || dashboard == activeRoomSurface?.dashboardID || (pulseRuntime != nil && dashboard == pulseShownDashboardID)
            || keptChatDashboards.contains(dashboard)
    }

    /// The dashboards of the chats kept beside, in the Work panel, in
    /// Studio's Room or in a window of their own: their cards read there
    /// (#5261).
    var keptChatDashboards: Set<UUID> {
        var ids = Set(windowChatOwners.values.map(\.dashboardID))
        if besideChatIDs != nil, let owner = besideChatOwner { ids.insert(owner.dashboardID) }
        if let work = workBeside, let id = work.owner?.dashboardID ?? work.farDashboardID { ids.insert(id) }
        if let room = studioRoom { ids.insert(room.dashboardID) }
        return ids
    }

    /// The bridge a card's read goes through: `dashboard`'s, the one that
    /// kept the cards (the screen's for its id or nil), while its plugin
    /// reports `capability`. Another dashboard's goes through its kept
    /// connection while its chat, room, Pulse chip or call is still up
    /// (richCardMayReadOffScreen), as richChecklistBridge does; nil
    /// otherwise.
    func richCardReadBridge(capability: String, on dashboard: UUID?) -> DashboardTicketBridge? {
        if dashboard == nil || dashboard == activeDashboardID {
            guard notifierPlugin.reports(capability) else { return nil }
            return dashboardTicketBridge
        }
        guard let dashboard, richCardMayReadOffScreen(dashboard), let runtime = runtime(for: dashboard) else { return nil }
        return act(onRuntime: runtime) { notifierPlugin.reports(capability) ? dashboardTicketBridge : nil }
    }

    /// Another dashboard's plugin (a far chat's, room's, Pulse chip's or
    /// call's) may not have said what it keeps yet (opening the chat
    /// doesn't ask): asked once before its cards' reads are gated.
    func readFarCardHostStatus(_ dashboard: UUID?) async {
        guard let dashboard, dashboard != activeDashboardID, richCardMayReadOffScreen(dashboard) else { return }
        await readKeptPluginStatusIfUnknown(dashboard)
    }

    /// The bridge a card's read goes through, once a far plugin not yet
    /// heard from has been asked what it keeps (the readers' path).
    func richCardReadBridgeAfterStatus(capability: String, on dashboard: UUID?) async -> DashboardTicketBridge? {
        await readFarCardHostStatus(dashboard)
        return richCardReadBridge(capability: capability, on: dashboard)
    }

    /// A diff card reads the whole of a long diff from its chat's Hermes,
    /// the one whose plugin kept it; an id from another Hermes is answered
    /// as gone there.
    func installRichDiffReader() {
        RichDiffLoader.shared.read = { [weak self] path, dashboard in
            guard let bridge = await self?.richCardReadBridgeAfterStatus(capability: RichDiffLoader.capability, on: dashboard) else {
                throw RichDiffLoader.LoadError.notConnected
            }
            return try await bridge.requestJSON(path: path)
        }
    }

    /// A review card reads its rounds' pages from its chat's Hermes, the
    /// one whose plugin kept them; an id from another Hermes is answered as
    /// gone there.
    func installRichReviewReader() {
        RichReviewLoader.shared.read = { [weak self] path, dashboard in
            guard let bridge = await self?.richCardReadBridgeAfterStatus(capability: RichReviewLoader.capability, on: dashboard) else {
                throw RichReviewLoader.LoadError.notConnected
            }
            return try await bridge.requestJSON(path: path)
        }
    }

    // MARK: - Floating live cards (#4702)

    /// Pops a `live` card out of the open chat into the floating overlay (or
    /// closes it if the same live card is already floating). Runs on the open
    /// chat's own runtime so far combined-dashboard chats keep their own
    /// dashboard, profile, session IDs, media resolver and checklist context.
    func toggleFloatLiveCard(_ card: RichCard) {
        guard chatOnScreenIsInScope else {
            onChatRuntimeNow { toggleFloatLiveCard(card) }
            return
        }
        guard offlineChatPresentation == nil, card.live != nil else { return }
        let sessionIDs = activeChatArtifactSessionIDs
        let primaryID = activeSessionId ?? sessionIDs.first ?? ""
        guard !primaryID.isEmpty else { return }
        let profile = activeChatStoreProfile
        let workspace = activeProfile
        let dashboard = activeDashboardID
        let matchingRow = sessions.first(where: {
            sessionIDs.contains($0.id) || ($0.storedSessionId.map { sessionIDs.contains($0) } ?? false)
        })
        let durableID = conversationIdentityIndex.durableID(forRuntime: primaryID, profile: profile)
            ?? sessionIDs.compactMap { conversationIdentityIndex.durableID(forRuntime: $0, profile: profile) }.first
            ?? matchingRow?.storedSessionId
            ?? matchingRow?.id
        let title = matchingRow?.title
        floatingLiveCard.toggleFloat(
            card,
            dashboardID: dashboard,
            profile: profile,
            workspaceProfile: workspace,
            sessionID: primaryID,
            sessionIDs: sessionIDs,
            durableSessionID: durableID,
            chatTitle: title,
            gatewayResolver: gatewayMediaResolver(for: profile),
            checklistContext: richChecklistContext,
            sameChat: { [weak self] known, incoming in
                guard let self else { return known == incoming }
                return self.composerDraftKeysAreSameChat(
                    ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: known),
                    ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: incoming)
                )
            }
        )
    }

    /// Switches back to the dashboard and workspace profile that own `state`
    /// (aborting if either switch fails) and returns the best retained session
    /// ID to open, preferring its durable one and rejecting any retained
    /// runtime alias that has since been rebound to a different chat; nil
    /// when only such an alias is left (issue 5239).
    func resolveFloatingLiveCardJumpTarget(_ state: FloatingLiveCardState) async -> String? {
        let durableBeforeSwitch = floatingLiveCard.durableID(of: state)
        guard durableBeforeSwitch != nil || !state.primarySessionID.isEmpty
                || state.sessionIDs.contains(where: { !$0.isEmpty }) else { return nil }
        if let targetDashboard = state.dashboardID,
           targetDashboard != dashboardIDOnScreen,
           savedDashboardRegistry.dashboard(with: targetDashboard) != nil {
            await switchDashboard(to: targetDashboard)
            guard dashboardIDOnScreen == targetDashboard else { return nil }
        }
        if !state.workspaceProfile.isEmpty, state.workspaceProfile != activeProfile {
            let switched = await switchProfile(to: state.workspaceProfile, reusing: nil)
            guard switched, activeProfile == state.workspaceProfile else { return nil }
        }
        // The switch may have just brought the durable ID of a card floated
        // without one.
        let floatedDurable = floatingLiveCard.durableID(of: state) ?? durableBeforeSwitch
        var orderedCandidates: [String] = []
        if let durable = floatedDurable {
            orderedCandidates.append(durable)
        }
        if !state.primarySessionID.isEmpty, !orderedCandidates.contains(state.primarySessionID) {
            orderedCandidates.append(state.primarySessionID)
        }
        for id in state.sessionIDs.sorted() where !id.isEmpty && !orderedCandidates.contains(id) {
            orderedCandidates.append(id)
        }
        // Reject any runtime alias that Hermes has since rebound to a different durable chat.
        let validCandidates = orderedCandidates.filter { candidate in
            let indexed = conversationIdentityIndex.durableID(forRuntime: candidate, profile: state.profile)
            guard let floatedDurable else {
                // Its chat never had a durable ID here: an owner it wasn't
                // floated with is another chat's.
                let owner = indexed ?? floatingLiveCard.catalogDurableOwner?(candidate, state.dashboardID, state.profile)
                return owner.map { $0.isEmpty || state.sessionIDs.contains($0) } ?? true
            }
            guard let indexed, !indexed.isEmpty else { return true }
            return indexed == floatedDurable
        }
        if let durable = floatedDurable,
           sessions.contains(where: { $0.id == durable || $0.storedSessionId == durable }) {
            return durable
        }
        if let listed = validCandidates.first(where: { candidate in
            sessions.contains(where: { $0.id == candidate || $0.storedSessionId == candidate })
        }) {
            return listed
        }
        return floatedDurable ?? validCandidates.first
    }

    /// Jumps back to the chat that owns `state` when the user taps the
    /// floating card or restores from system Picture in Picture, restoring
    /// its dashboard and workspace profile first when the user has switched away.
    func openFloatingLiveCardChat(_ state: FloatingLiveCardState) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let unavailable = AppLocalization.string("That chat is no longer available.")
            guard let targetID = await self.resolveFloatingLiveCardJumpTarget(state) else {
                // A switch that didn't take says why itself; back where the
                // card came from, its chat is what's missing.
                if state.dashboardID == nil || state.dashboardID == self.dashboardIDOnScreen,
                   state.workspaceProfile.isEmpty || state.workspaceProfile == self.activeProfile {
                    self.errorMessage = unavailable
                }
                return
            }
            self.openLinkedSession(targetID, unavailable: unavailable)
        }
    }
}
