//
//  AppState+ChatResume.swift
//  Conduit
//
//  Resuming a chat: the surface it returns to, the viewport it restores,
//  and the transport continuation after a reconnect. Moved out of
//  AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Resuming a chat: return surface, viewport and transport

    func cancelScheduledReconnect() {
        reconnectTask?()
        reconnectTask = nil
        // A cycle already past its timer (awaiting the readiness probe)
        // sees this and stops.
        reconnectCycleGeneration &+= 1
        recoverySequence.clearQueuedReconnect()
    }

    func setChatResumeBehavior(_ behavior: ChatResumeBehavior) {
        chatResumeCoordinator.setBehavior(behavior)
        cancelOwnedAutomaticSyncOperation()
        activeAutomaticChatResumeWork = nil
        recoverySequence.preserveTransportAfterAutomaticIntentCancellation()
        chatResumeBehavior = chatResumeCoordinator.behavior
        chatResumeRestorationRequest = nil
    }

    /// True when any presented sheet owns the surface other than the sessions
    /// drawer itself. Explicit navigation and existing modals take precedence
    /// over the preferred return surface.
    var isModalSheetPresented: Bool {
        showModelPicker || showContextSheet || showWorkspaceSheet || showGatewaySheet
            || showAgentsSheet || showVoiceSheet || showQwenLiveSheet || showGeminiLiveSheet || showGPTLiveSheet || showGrokLiveSheet || showLocalLiveSheet || isSettingsSheetPresented
            || sessionUsageTarget != nil
    }

    /// True when an explicit destination exists but has not been routed yet
    /// (a notification tap or voice intent recorded before the app was
    /// connected). Routing services own this fact; only the read lives here,
    /// mirroring how syncSession already defers to a pending notification
    /// target. Explicit navigation outranks the preferred return surface from
    /// the moment the destination exists, not just once routing starts.
    var hasPendingExplicitNavigation: Bool {
        PushNotificationService.shared.pendingTarget != nil
            || PendingVoiceIntentStore.shared.hasPendingIntent
            || widgetLaunchCoordinator.hasPendingRequest
    }

    /// Persisted separately from the resume store: this only changes which
    /// surface is presented first on a qualifying return, and deliberately
    /// issues no presentation request — the next qualifying return picks it up.
    func setChatReturnSurface(_ surface: ChatReturnSurface) {
        guard surface != chatReturnSurface else { return }
        chatReturnSurface = surface
        defaults.set(surface.rawValue, forKey: Self.chatReturnSurfaceKey)
    }

    /// "Open to" is the drawer shell's choice. V2 hides it (its tabs keep
    /// the chat that was showing), so a Sessions picked under the drawer
    /// shell no longer closes the chat on every return (#1559).
    var chatReturnSurfaceApplies: Bool {
        !(defaults.object(forKey: V2ShellPreference.key) as? Bool ?? V2ShellPreference.defaultValue)
    }

    /// Issues a one-shot preferred-return-surface request. Suppressed while
    /// an explicit destination is pending or being opened, or when a modal
    /// sheet already owns the surface; MainView re-checks at presentation
    /// time as a backstop.
    func requestPreferredReturnSurface() {
        guard chatReturnSurfaceApplies, chatReturnSurface == .sessions else { return }
        guard !hasPendingExplicitNavigation else { return }
        guard !isOpeningNotificationSession else { return }
        guard !isModalSheetPresented else { return }
        preferredReturnSurfaceRequest &+= 1
    }

    /// MainView's first authenticated appearance in this process is the
    /// cold-launch return. Mid-process re-entries (disconnect → sign back
    /// in) are not cold launches; they rely on the scene-phase path.
    func requestPreferredReturnSurfaceForColdLaunch() {
        guard !hasRequestedColdLaunchReturnSurface else { return }
        hasRequestedColdLaunchReturnSurface = true
        requestPreferredReturnSurface()
    }

    /// Auth teardown (sign-out) is not a qualifying return. Retire any
    /// outstanding preferred-return request at the boundary — claimed,
    /// unclaimed, or deferred — so a MainView recreated on the next sign-in
    /// can never present a stale request. The monotonic counter is left
    /// untouched; only the consumed watermark advances.
    func retireOutstandingPreferredReturnSurfaceRequests() {
        consumedReturnSurfaceRequest = max(consumedReturnSurfaceRequest, preferredReturnSurfaceRequest)
        deferredReturnSurfaceRequest = nil
    }

    /// Claims the pending preferred-return-surface request for presentation.
    /// Returns true exactly once per issued request — the watermark lives in
    /// AppState, so a MainView recreated after sign-out/sign-in can never
    /// re-present an already-claimed request.
    ///
    /// Consumption semantics: while explicit navigation is pending the claim
    /// defers without consuming; the next unblocked claim of the same request
    /// then drops it, because the explicit route fully won that qualifying
    /// return. In-flight notification opens, modals, and preference changes
    /// consume-and-drop immediately (established precedence losers).
    func claimPreferredReturnSurfacePresentation() -> Bool {
        let current = preferredReturnSurfaceRequest
        guard current > consumedReturnSurfaceRequest else { return false }
        if hasPendingExplicitNavigation {
            deferredReturnSurfaceRequest = current
            return false
        }
        defer { deferredReturnSurfaceRequest = nil }
        if deferredReturnSurfaceRequest == current {
            consumedReturnSurfaceRequest = current
            return false
        }
        consumedReturnSurfaceRequest = current
        guard chatReturnSurfaceApplies, chatReturnSurface == .sessions,
              !isOpeningNotificationSession,
              !isModalSheetPresented else { return false }
        return true
    }

    func recordChatViewport(
        _ snapshot: ChatScrollSnapshot,
        for key: ChatScrollSessionKey,
        holdWhile: (@MainActor @Sendable () -> Bool)? = nil
    ) {
        chatResumeCoordinator.recordViewport(snapshot, for: key, holdWhile: holdWhile)
    }

    func installChatViewportSnapshotProvider(
        id: UUID,
        capture: @escaping @MainActor () -> ChatRenderedViewportSnapshot?
    ) {
        chatViewportSnapshotProvider = (id, capture)
    }

    func removeChatViewportSnapshotProvider(id: UUID) {
        guard chatViewportSnapshotProvider?.id == id else { return }
        chatViewportSnapshotProvider = nil
    }

    /// `navigates`: false for a transition Conduit begins by itself (a
    /// refresh, a resumed chat replaced), which no tap's route stands down
    /// for (`chatNavigationGeneration`).
    @discardableResult
    func beginExplicitChatViewportTransition(ownedBy widgetLease: WidgetLaunchLease? = nil, navigates: Bool = true) -> UInt64 {
        if widgetLease == nil { widgetLaunchCoordinator.supersede() }
        else if widgetLease?.isCurrent != true { return chatViewportTransitionGeneration }
        // A tap's route opening its own chat (`NotificationRouteScope`) is
        // no move of the user's.
        if navigates, !NotificationRouteScope.running { chatNavigationGeneration &+= 1 }
        if let transition = chatViewportTransition {
            finishChatViewportTransition(generation: transition.generation)
        }
        // A newer navigation: the Bot Chat on its way stands down, and so
        // does a list tap's mark, joined or not yet open: what shows next
        // isn't covered by it. (A tap's own open sets its cover next.)
        botChatOnItsWay = nil
        botChatLatestMark = nil
        botChatMarkedComing = nil
        let renderedViewport = chatViewportSnapshotProvider?.capture()
        chatResumeCoordinator.captureViewportAndFreeze(
            renderedViewport?.snapshot,
            for: renderedViewport?.sessionKey
        )
        chatViewportTransitionGeneration &+= 1
        chatViewportTransition = ChatViewportTransition(
            generation: chatViewportTransitionGeneration
        )
        // Its route names the chat it opens, if it knows (issue 4354).
        if chatScreenOpening != nil { chatScreenOpening = nil }
        cancelChatResumeRestoration()
        // A newer navigation (a notification, a widget, a switch) takes over
        // from a chat still waiting in the saved list to open.
        if chatPickedFromSavedList != nil {
            chatPickedFromSavedList = nil
            if offlineChatPresentation?.isPickedChat == true { dismissOfflineChatPresentation() }
        }
        return chatViewportTransitionGeneration
    }

    /// Whether the navigation that began transition `generation` still owns
    /// the chat: no newer one has begun a transition. A transition that
    /// finished in place (the chat laid out its new transcript, or its
    /// restoration was given up) still does. On screen the chat lays out
    /// while an open still awaits its context refresh: that open finished,
    /// nothing superseded it (#449).
    func chatViewportTransitionIsCurrent(generation: UInt64) -> Bool {
        chatViewportTransitionGeneration == generation
    }

    func chatViewportTransitionIsCurrent(_ generation: UInt64?) -> Bool {
        generation.map { chatViewportTransitionIsCurrent(generation: $0) } ?? true
    }

    /// The chat's screen was popped (Back, the edge swipe, Close beside the
    /// list: V2Shell) while a Bot Chat was on its way: its open no longer
    /// owns the screen, so it stands down as a newer tap's would make it,
    /// and the chat open before keeps its viewport. A tab switch that only
    /// hides the screen leaves the open to land.
    func standDownBotChatOnItsWay() {
        // A link's open still waiting for the connection or the roster has
        // no open on its way yet: a newer request stands it down, as a newer
        // tap would, leaving every viewport generation as it is (issue 2792).
        if botChatOnItsWay == nil, let waiting = linkedBotChatWaitingRequest, waiting == botChatOpenRequests {
            botChatOpenRequests &+= 1
            linkedBotChatWaitingRequest = nil
            return
        }
        guard let coming = botChatOnItsWay,
              chatViewportTransitionIsCurrent(generation: coming.transition) else { return }
        finishChatViewportTransition(generation: coming.transition)
        chatViewportTransitionGeneration &+= 1
        botChatOnItsWay = nil
    }

    /// `opensNotedChat`: the replacement is the open of the chat the
    /// navigation noted (`performSessionOpenNotingRefusal`), which lets go
    /// of a note a profile switch held too.
    func markChatViewportReplacement(opensNotedChat: Bool = false) {
        guard var transition = chatViewportTransition else { return }
        transition.hasReplacement = true
        // The chat it opens (or its copy) replaces the one left from here.
        // A profile switch on the way to it (and the switch's sync of the
        // profile's last chat) replaces it with another chat: the note
        // stays for that one's open.
        if let opening = chatScreenOpening, opening.generation == transition.generation,
           opensNotedChat || !opening.heldThroughSwitch {
            chatScreenOpening = nil
            // What the switch's chat laid out isn't what this open waits
            // for: its own landing notes that, and an open that fails before
            // it lets the transition finish at the route's end rather than
            // wait for a layout that never comes.
            if opening.heldThroughSwitch {
                transition.expectedSessionKey = nil
                transition.expectedTranscriptRevision = nil
            }
        }
        chatViewportTransition = transition
    }

    /// A profile switch that the navigation which began transition
    /// `generation` lent it replaces the chat on screen: the navigation's
    /// note stays through it (`ChatScreenOpening.heldThroughSwitch`).
    func holdChatScreenOpeningThroughSwitch(generation: UInt64) {
        guard var opening = chatScreenOpening, opening.generation == generation else { return }
        opening.heldThroughSwitch = true
        chatScreenOpening = opening
    }

    /// The navigation that began transition `generation` ended: a note a
    /// profile switch held goes with it, whether or not its chat opened.
    /// One still held there means the route's chat never replaced the
    /// switch's: the transition, kept from finishing on the switch's chat
    /// laying out (`chatViewportLayoutDidSettle`), finishes now, so the
    /// chat the switch put up isn't left frozen.
    func releaseChatScreenOpeningHeldThroughSwitch(generation: UInt64) {
        guard let opening = chatScreenOpening, opening.generation == generation,
              opening.heldThroughSwitch else { return }
        chatScreenOpening = nil
        finishChatViewportTransition(generation: generation)
    }

    /// The navigation that began transition `generation` opens `target`:
    /// until it replaces the chat on screen, the chat view shows that it's
    /// opening rather than the chat it leaves (issue 4354).
    func noteChatScreenOpening(_ target: ChatScreenOpening.Target, generation: UInt64, dashboardID: UUID? = nil) {
        guard let transition = chatViewportTransition, transition.generation == generation,
              !transition.hasReplacement else { return }
        chatScreenOpening = ChatScreenOpening(
            generation: generation,
            target: target,
            dashboardID: dashboardID ?? activeDashboardID
        )
    }

    /// A navigation on its way opens a chat other than the one on screen,
    /// which it hasn't replaced yet: the chat view hides the chat it leaves
    /// and says it's opening, so another chat's rows never show under the
    /// coming chat's spinner (issue 4354). The chat it opens, already on
    /// screen (a link to it, its bot's Bot Chat tapped again), stays.
    var chatScreenAwaitsAnotherChat: Bool {
        guard let opening = chatScreenOpening, let transition = chatViewportTransition,
              transition.generation == opening.generation,
              !transition.hasReplacement || opening.heldThroughSwitch else { return false }
        // Another combined dashboard's chat is another chat, whatever its
        // id or its bot's name. One named while the screen's dashboard is
        // unknown (an unsaved server's chat) counts as another chat too.
        if let dashboardID = opening.dashboardID, dashboardID != chatOnScreenDashboardID { return true }
        switch opening.target {
        case .chat(let ids):
            guard let open = activeSessionId else { return true }
            var onScreen: Set<String> = [open]
            // A far chat open in place is listed by its own dashboard, so a
            // link naming it by another of its ids still finds it. A profile
            // hand-off empties that list until the next read; a link in that
            // window hides the chat until the open re-seeds it.
            for row in sessions + cronSessions where row.nestingIDs.contains(open) {
                onScreen.formUnion(row.nestingIDs)
            }
            var twins: Set<String> = []
            if let far = farChat, far.dashboardID != dashboardIDOnScreen {
                let found = Self.farChatIDsOnScreen(open, rows: runtime(for: far.dashboardID)?.sessions ?? [])
                onScreen.formUnion(found.ids)
                twins = found.twins
            }
            // An opening that names one twin's own id (a push and Needs you
            // name the shared runtime id and the stored id together) is
            // another chat, whatever else it names (issue 4534).
            return onScreen.isDisjoint(with: ids) || !twins.isDisjoint(with: ids)
        case .botChat(let bot):
            guard activeRoomSurface == nil, let open = chatBotChatProfile else { return true }
            return !profilesMatch(open, bot)
        }
    }

    /// The chat on its way is already drawn, from the saved copy put up
    /// for it (a tapped notification's, shown as the tap came in): the rows
    /// on screen aren't the chat being left's, so they needn't hide.
    var chatOnItsWayShowsItsCopy: Bool {
        guard showsOfflineChatCopy, let picked = offlineChatPresentation?.picked,
              let opening = chatScreenOpening, case .chat(let ids) = opening.target else { return false }
        return !picked.sessionIDs.isDisjoint(with: ids)
    }

    /// A message now would go to the chat hidden under another on its way
    /// (issue 4354). Not while that chat's own saved copy is drawn: the
    /// composer writes to the copy's chat then, and a send waits for it.
    var chatScreenHoldsSends: Bool {
        chatScreenAwaitsAnotherChat && !chatOnItsWayShowsItsCopy
    }

    /// The ids a far chat open in place goes by, from its own dashboard's
    /// rows. Two far chats can share a runtime id (AppState+AppLinks.swift),
    /// and the screen holds only that id, so where rows of more than one
    /// chat (durableKey) carry it only the ids every one of those chats
    /// carries count (`ids`), and the ids only some of them carry are
    /// `twins`: an opening naming one of those, by its stored id alone or
    /// with the shared runtime id, isn't known to be the chat already on
    /// screen, so the chat being left hides under the opening status until
    /// it lands (issue 4534). One chat listed twice keeps all its ids and
    /// has no twins.
    static func farChatIDsOnScreen(_ open: String, rows: [SessionSummary]) -> (ids: Set<String>, twins: Set<String>) {
        var byChat: [String: Set<String>] = [:]
        for row in rows where row.nestingIDs.contains(open) {
            byChat[row.durableKey, default: []].formUnion(row.nestingIDs)
        }
        guard var carried = byChat.values.first else { return ([], []) }
        var all = carried
        for ids in byChat.values.dropFirst() {
            carried.formIntersection(ids)
            all.formUnion(ids)
        }
        return (carried, all.subtracting(carried))
    }

    /// The chat's screen was popped (Back, the edge swipe: V2Shell) while a
    /// navigation that names its chat was still on its way, the chat it
    /// leaves not yet replaced: it stands down, as a newer tap would make
    /// it, so it can't land later and push the chat's screen back over the
    /// list with the chat that was left on it (issue 4354). An open that
    /// already replaced the chat lands under the list as before; one whose
    /// profile switch put that profile's last chat up still stands down.
    func standDownChatOpenOnItsWay() {
        guard let opening = chatScreenOpening,
              chatViewportTransitionIsCurrent(generation: opening.generation),
              chatViewportTransition?.hasReplacement != true || opening.heldThroughSwitch else { return }
        finishChatViewportTransition(generation: opening.generation)
        chatViewportTransitionGeneration &+= 1
        chatScreenOpening = nil
    }

    func noteChatViewportTranscriptReplacement() {
        guard var transition = chatViewportTransition,
              transition.hasReplacement else { return }
        transition.expectedSessionKey = currentChatScrollSessionKey
        transition.expectedTranscriptRevision = chatTranscriptRevision
        chatViewportTransition = transition
    }

    func advanceChatViewportExpectedTranscriptRevisionIfNeeded() {
        guard var transition = chatViewportTransition,
              transition.hasReplacement,
              transition.expectedTranscriptRevision != nil,
              transition.expectedSessionKey.map({ expected in
                  currentChatScrollSessionKey.map {
                      activeChatScrollSessionIdentity.areEquivalent(expected, $0)
                  } == true
              }) == true else { return }
        transition.expectedTranscriptRevision = chatTranscriptRevision
        chatViewportTransition = transition
    }

    func cancelChatViewportTransitionIfNoReplacement(generation: UInt64) {
        guard let transition = chatViewportTransition,
              generation == transition.generation,
              !transition.hasReplacement else { return }
        finishChatViewportTransition(generation: generation)
    }

    func finishChatViewportTransition(generation: UInt64) {
        guard chatViewportTransition?.generation == generation else { return }
        chatViewportTransition = nil
        if chatScreenOpening?.generation == generation { chatScreenOpening = nil }
        chatResumeCoordinator.unfreezeViewport()
    }

    func finishChatViewportTransitionIfNoTranscriptReplacement(
        generation: UInt64
    ) {
        guard let transition = chatViewportTransition,
              transition.generation == generation,
              transition.expectedTranscriptRevision == nil else { return }
        finishChatViewportTransition(generation: generation)
    }

    func chatViewportLayoutDidSettle(
        sessionKey: ChatScrollSessionKey,
        transitionGeneration: UInt64,
        transcriptRevision: UInt64,
        renderRevision: UInt64,
        receivedScopedPreference: Bool
    ) {
        guard let transition = chatViewportTransition,
              transitionGeneration == transition.generation,
              transition.hasReplacement,
              // The chat a route's profile switch put up laid out (its
              // sync resumed it): the route's own chat is still on its
              // way, and the transition is the route's until that lands.
              !(chatScreenOpening.map { $0.generation == transitionGeneration && $0.heldThroughSwitch } ?? false),
              transition.expectedTranscriptRevision == transcriptRevision,
              receivedScopedPreference,
              transition.expectedSessionKey.map({ expected in
                  activeChatScrollSessionIdentity.areEquivalent(expected, sessionKey)
              }) == true,
              activeChatScrollSessionIdentity.areEquivalent(
                sessionKey,
                currentChatScrollSessionKey
              ) else { return }
        finishChatViewportTransition(generation: transitionGeneration)
    }

    private var currentChatScrollSessionKey: ChatScrollSessionKey? {
        if let canonical = activeChatScrollSessionIdentity.canonicalSessionKey {
            return canonical
        }
        guard let activeSessionId else { return nil }
        let fallback = ChatScrollSessionKey(profile: activeProfile, sessionID: activeSessionId)
        return fallback.isValid ? fallback : nil
    }

    func flushChatResumeViewport() {
        chatResumeCoordinator.flush()
    }

    func completeChatResumeRestoration(generation: UInt64) {
        chatResumeCoordinator.completeRestoration(generation: generation)
        if chatResumeRestorationRequest?.generation == generation,
           !chatResumeCoordinator.isCurrent(generation: generation) {
            chatResumeRestorationRequest = nil
        }
    }

    func abandonChatResumeRestoration(generation: UInt64) {
        let abandonedSessionKey = chatResumeRestorationRequest?.generation == generation
            ? chatResumeRestorationRequest?.sessionKey
            : nil
        chatResumeCoordinator.abandonRestoration(generation: generation)
        if chatResumeRestorationRequest?.generation == generation,
           !chatResumeCoordinator.isCurrent(generation: generation) {
            chatResumeRestorationRequest = nil
        }
        if let transition = chatViewportTransition,
           let abandonedSessionKey,
           transition.expectedSessionKey.map({ expected in
               activeChatScrollSessionIdentity.areEquivalent(expected, abandonedSessionKey)
           }) == true {
            finishChatViewportTransition(generation: transition.generation)
        }
    }

    func beginAutomaticChatResumeWork() -> ChatResumeAutomaticWorkToken {
        shownChat.composerEditClaimedAutomaticWork = false
        if let activeAutomaticChatResumeWork,
           chatResumeCoordinator.isCurrent(activeAutomaticChatResumeWork) {
            return activeAutomaticChatResumeWork
        }
        let token = chatResumeCoordinator.beginAutomaticWork()
        activeAutomaticChatResumeWork = token
        return token
    }

    func automaticChatResumeWorkIsCurrent(
        _ token: ChatResumeAutomaticWorkToken?,
        syncOperationID: UUID? = nil,
        reconnectOperationID: UUID? = nil
    ) -> Bool {
        guard !Task.isCancelled,
              token.map(chatResumeCoordinator.isCurrent) ?? true else { return false }
        if let syncOperationID,
           activeAutomaticSyncOperation?.id != syncOperationID {
            return false
        }
        if let reconnectOperationID,
           activeAutomaticReconnectOperation?.id != reconnectOperationID {
            return false
        }
        return true
    }

    func transportContinuation(
        purpose: ChatResumeSyncPurpose,
        automaticWorkToken: ChatResumeAutomaticWorkToken?,
        automaticReconnectOperationID: UUID?
    ) -> ChatResumeTransportContinuation? {
        // Checked after every suspension in connect(with:),
        // reconnectForRetry, and the post-connect sync flow — the gate is
        // transport-wide, not reconnect-only: any chat-resume work that goes
        // inactive/backgrounded mid-flight must not keep publishing state
        // (watchdog: 0x8BADF00D). handleScenePhase(.active) re-establishes
        // the transport and syncs the session catalog on return. A connected
        // CarPlay Voice surface keeps the process foreground and admits the
        // work as well, as do the other surfaces canRunTransportRecovery
        // lists, a running shortcut send included.
        guard !Task.isCancelled, canRunTransportRecovery else { return nil }
        if let automaticReconnectOperationID,
           activeAutomaticReconnectOperation?.id != automaticReconnectOperationID {
            return nil
        }
        guard let automaticWorkToken else {
            return (purpose, nil, false)
        }
        if chatResumeCoordinator.isCurrent(automaticWorkToken) {
            return (purpose, automaticWorkToken, false)
        }
        guard purpose == .automaticReturn else { return nil }
        return (.preserveCurrent, nil, true)
    }

    func synchronizeTransportContinuation(
        purpose: ChatResumeSyncPurpose,
        automaticWorkToken: ChatResumeAutomaticWorkToken?,
        automaticReconnectOperationID: UUID?,
        client: HermesClient,
        profile: String,
        botEvidence: ConnectionBotsRead? = nil
    ) async -> ChatResumeTransportContinuation? {
        guard transportContinuation(
                purpose: purpose,
                automaticWorkToken: automaticWorkToken,
                automaticReconnectOperationID: automaticReconnectOperationID
              ) != nil,
              let activeClient = self.client,
              activeClient === client,
              activeProfile == profile else { return nil }
        let viewportTransitionGeneration = chatViewportTransitionGeneration
        var publishedCatalog = false
        let outcome = await performSyncSession(
            purpose: purpose,
            using: nil,
            automaticWorkToken: automaticWorkToken,
            botEvidence: botEvidence,
            onCatalogPublished: { publishedCatalog = true }
        )
        // Before the checkpoint below: a sync that published the catalog has
        // done the bootstrap's work even if the scene deactivates right after.
        settleOwedPostConnectBootstrap(
            for: client,
            publishedCatalog: publishedCatalog,
            automaticWorkToken: automaticWorkToken
        )
        guard let continuation = transportContinuation(
                purpose: purpose,
                automaticWorkToken: automaticWorkToken,
                automaticReconnectOperationID: automaticReconnectOperationID
              ),
              let activeClient = self.client,
              activeClient === client,
              activeProfile == profile else { return nil }
        guard outcome == .automaticIntentInvalidated,
              continuation.handedOffAutomaticIntent,
              purpose == .automaticReturn,
              chatViewportTransition == nil,
              chatViewportTransitionGeneration == viewportTransitionGeneration else {
            return continuation
        }

        var preservedPublishedCatalog = false
        await botEvidence?.value()
        _ = await performSyncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil,
            onCatalogPublished: { preservedPublishedCatalog = true }
        )
        settleOwedPostConnectBootstrap(
            for: client,
            publishedCatalog: preservedPublishedCatalog,
            automaticWorkToken: nil
        )
        guard let preservedContinuation = transportContinuation(
                purpose: .preserveCurrent,
                automaticWorkToken: nil,
                automaticReconnectOperationID: automaticReconnectOperationID
              ),
              let activeClient = self.client,
              activeClient === client,
              activeProfile == profile else { return nil }
        return (
            preservedContinuation.purpose,
            preservedContinuation.automaticWorkToken,
            true
        )
    }

    /// Tracks a continuation handoff (`.automaticReturn` → `.preserveCurrent`)
    /// on the owed bootstrap of the same client; never upgrades.
    func followOwedPostConnectBootstrapPurpose(
        _ purpose: ChatResumeSyncPurpose,
        for client: HermesClient
    ) {
        guard purpose == .preserveCurrent,
              owedPostConnectBootstrap?.client === client else { return }
        owedPostConnectBootstrap?.purpose = .preserveCurrent
    }

    /// Settles the owed bootstrap of `client` after a sync attempt made on
    /// its behalf. The bootstrap is done once a sync has published the
    /// catalog — whatever outcome it then reported, and even if a later
    /// continuation checkpoint fails — so the next `.active` never repeats
    /// the catalog load and `session.resume`. Until then it stays owed, but
    /// once the automatic intent it carried is gone (the user took
    /// ownership, a notification destination won) it is owed as
    /// `.preserveCurrent`, never as a replayed `.automaticReturn`.
    func settleOwedPostConnectBootstrap(
        for client: HermesClient,
        publishedCatalog: Bool,
        automaticWorkToken: ChatResumeAutomaticWorkToken?
    ) {
        guard owedPostConnectBootstrap?.client === client else { return }
        if publishedCatalog {
            owedPostConnectBootstrap = nil
        } else if owedPostConnectBootstrap?.purpose == .automaticReturn,
                  let automaticWorkToken,
                  !chatResumeCoordinator.isCurrent(automaticWorkToken) {
            owedPostConnectBootstrap?.purpose = .preserveCurrent
        }
    }

    func cancelChatResumeRestoration() {
        // Cancelling the automatic intent an interrupted connect was carrying
        // is the same handoff that connect's own continuation would have
        // observed: the owed bootstrap then preserves the visible
        // conversation instead of replaying the automatic return.
        if let owed = owedPostConnectBootstrap,
           owed.purpose == .automaticReturn,
           let token = owed.automaticWorkToken,
           chatResumeCoordinator.isCurrent(token) {
            owedPostConnectBootstrap?.purpose = .preserveCurrent
        }
        chatResumeCoordinator.cancelViewportRestoration(
            keepViewportFrozen: chatViewportTransition != nil
        )
        cancelOwnedAutomaticSyncOperation()
        activeAutomaticChatResumeWork = nil
        recoverySequence.preserveTransportAfterAutomaticIntentCancellation()
        // Every chat drag lands here; republishing an already-nil request
        // would re-evaluate the whole chat view for nothing.
        if chatResumeRestorationRequest != nil {
            chatResumeRestorationRequest = nil
        }
    }
}

extension AppState {
    /// Whether any automatic-return work is outstanding that could still
    /// replace the active session. `activeAutomaticChatResumeWork` alone is
    /// not evidence: a completed foreground refresh leaves its token behind,
    /// and nothing ever re-reads it once the scene attempt and its operations
    /// have finished.
    var automaticChatResumeWorkMayStillSelectSession: Bool {
        scenePhaseAttemptID != nil
            || reconnectTask != nil
            || activeAutomaticSyncOperation != nil
            || activeAutomaticReconnectOperation != nil
            || recoverySequence.currentPurpose == .automaticReturn
            || recoverySequence.queuedReconnectPurpose == .automaticReturn
            || chatResumeRestorationRequest != nil
    }

    /// Connected, but not settled: a reconnect (which keeps `isConnected`
    /// while it runs), the foreground refresh, an automatic sync or the
    /// connect's chat sync may still replace the chat on screen, and the
    /// chat's turn state isn't known until they finish. Ask Hermes About
    /// Screen waits this out: a screenshot placed earlier lands on a chat
    /// that is then replaced, and its voice start finds a turn in sync and
    /// falls back to the keyboard. Some of this isn't published, so a
    /// waiter re-checks it on a timer.
    ///
    /// Every part here is in-flight work that ends by itself: the scene
    /// attempt (its health check times out), a reconnect timer (at most
    /// 5 s), the automatic operations (finished with their sync or
    /// reconnect) and the transitional turn states. A latch must never be
    /// added, or a screenshot waits forever: that is why the recovery
    /// sequence's purposes (kept until `complete()` or `cancel()`) and
    /// `chatResumeRestorationRequest` (kept until the chat restores its
    /// scroll), both in `automaticChatResumeWorkMayStillSelectSession`,
    /// are left out.
    var isSettlingConnection: Bool {
        guard isConnected else { return false }
        return isConnecting
            || isProfileSwitching
            || turnState == .synchronizing
            || turnState == .reconnecting
            || scenePhaseAttemptID != nil
            || reconnectTask != nil
            || activeAutomaticSyncOperation != nil
            || activeAutomaticReconnectOperation != nil
    }

    func cancelChatResumeTransportRecovery() {
        cancelExplicitSessionOpen()
        cancelScheduledReconnect()
        chatResumeCoordinator.cancelViewportRestoration(
            keepViewportFrozen: chatViewportTransition != nil
        )
        cancelOwnedAutomaticOperations()
        activeAutomaticChatResumeWork = nil
        recoverySequence.cancel()
        chatResumeRestorationRequest = nil
    }

    func beginAutomaticSyncOperation(
        for token: ChatResumeAutomaticWorkToken?
    ) -> UUID? {
        guard token != nil else { return nil }
        let operation = AutomaticSyncOperation(
            id: UUID(),
            previousTurnState: activeAutomaticSyncOperation?.previousTurnState
                ?? turnState
        )
        activeAutomaticSyncOperation = operation
        return operation.id
    }

    func finishAutomaticSyncOperation(id: UUID?, restoringBaseline: Bool = false) {
        guard let id, activeAutomaticSyncOperation?.id == id else { return }
        if restoringBaseline,
           let operation = activeAutomaticSyncOperation,
           turnState == .synchronizing {
            turnState = operation.previousTurnState
        }
        activeAutomaticSyncOperation = nil
    }

    func beginAutomaticReconnectOperation(
        for token: ChatResumeAutomaticWorkToken?
    ) -> UUID? {
        guard token != nil else { return nil }
        let operation = AutomaticReconnectOperation(
            id: UUID(),
            previousIsConnecting: activeAutomaticReconnectOperation?.previousIsConnecting
                ?? isConnecting,
            previousTurnState: activeAutomaticReconnectOperation?.previousTurnState
                ?? turnState
        )
        activeAutomaticReconnectOperation = operation
        return operation.id
    }

    func finishAutomaticReconnectOperation(id: UUID?, restoringBaseline: Bool = false) {
        guard let id, activeAutomaticReconnectOperation?.id == id else { return }
        if restoringBaseline, let operation = activeAutomaticReconnectOperation {
            if isConnecting {
                isConnecting = operation.previousIsConnecting
            }
            if turnState == .reconnecting {
                turnState = operation.previousTurnState
            }
        }
        activeAutomaticReconnectOperation = nil
    }

    func cancelOwnedAutomaticOperations() {
        cancelOwnedAutomaticSyncOperation()
        cancelOwnedAutomaticReconnectOperation()
    }

    func cancelOwnedAutomaticSyncOperation() {
        if let operation = activeAutomaticSyncOperation {
            if turnState == .synchronizing {
                turnState = operation.previousTurnState
            }
            activeAutomaticSyncOperation = nil
        }
    }

    private func cancelOwnedAutomaticReconnectOperation() {
        if let operation = activeAutomaticReconnectOperation {
            if isConnecting {
                isConnecting = operation.previousIsConnecting
            }
            if turnState == .reconnecting {
                turnState = operation.previousTurnState
            }
            activeAutomaticReconnectOperation = nil
        }
    }

    @discardableResult
    func acceptChatResumeConversationReplacement(
        _ replacement: ChatResumeConversationReplacement
    ) -> UInt64 {
        beginExplicitChatViewportTransition(navigates: false)
    }

    @discardableResult
    func prepareChatResumeForConnection(to baseURL: String) -> Bool {
        prepareChatResumeForConnection(to: baseURL, dashboardID: nil)
    }

    /// The authoritative server-change boundary. The dashboard UUID is the
    /// server identity when the target is a saved dashboard: URL spellings
    /// can collide across servers and a dashboard's address can move, while
    /// the UUID is stable. Same-dashboard reconnects (same UUID) are never
    /// treated as a server switch; every identity change retires the
    /// outgoing server's runtime ownership exactly once, through this one
    /// state machine.
    /// `keepingLiveCall`: a switch between combined dashboards a live call
    /// goes on across (`callSurvivesDashboardSwitch`): the call, its jobs
    /// and its audio stay; everything else of the outgoing server retires.
    @discardableResult
    func prepareChatResumeForConnection(to baseURL: String, dashboardID: UUID?, keepingLiveCall: Bool = false) -> Bool {
        let identity: String
        if let dashboardID {
            identity = dashboardID.uuidString
        } else if let normalized = Self.normalizedChatResumeServerIdentity(baseURL) {
            identity = normalized
        } else {
            // An unparseable, dashboard-less URL is the caller's mistake; the
            // stored identity must not be overwritten with garbage.
            return false
        }
        let previousIdentity = defaults.string(forKey: Self.chatResumeServerIdentityKey)
            .flatMap(Self.normalizedStoredChatResumeIdentity)
            ?? initialChatResumeServerIdentity
        defaults.set(identity, forKey: Self.chatResumeServerIdentityKey)
        // A follow-up's turn may have ended while disconnected: its reply
        // isn't watched for across a reconnect, so none is tagged wrongly.
        stopWaitingForPredictiveFollowUp()
        guard let previousIdentity, previousIdentity != identity else { return false }

        retireSpeechOperationsForServerReplacement(previousIdentity: previousIdentity, identity: identity, keepingLiveCall: keepingLiveCall)
        owedPostConnectBootstrap = nil
        // The chat you left there waits for your return to that dashboard.
        chatResumeCoordinator.switchServer(from: previousIdentity, to: identity)
        cancelOwnedAutomaticOperations()
        activeAutomaticChatResumeWork = nil
        cancelScheduledReconnect()
        recoverySequence.cancel()
        chatResumeRestorationRequest = nil
        invalidateReconciliation()
        invalidateServerCompactionState()
        sessionCatalogCache.removeAll()
        archivedCallsReads.removeAll()
        sessionCatalogLoadState.reset()
        sessions = []
        cronSessions = []
        archivedSessions = []
        projects = []
        shownBot.otherProfilesProjects = [:]
        shownBot.otherProfilesProjectsClient = nil
        // A refresh still reading the old server writes nothing back.
        shownBot.otherProfilesProjectsGeneration &+= 1
        shownBot.otherProfilesProjectsReads.forEach { $0.cancel() }
        shownBot.otherProfilesProjectsReads = []
        shownBot.otherProfilesProjectsReading = false
        shownBot.otherProfilesProjectsFailed = []
        shownBot.otherProfilesProjectsLastReadFailed = []
        supportsProjects = false
        projectsLoading = false
        projectsLoadFailed = false
        projectsLastReadFailed = false
        profiles = []
        clearPendingDecisionRestorationGuard()
        activeSessionId = nil
        activeSessionTitle = AppLocalization.string("New conversation")
        keepDelegateAgents(of: [])
        messages = []
        clearAuthorityQueueState()
        persistedTranscriptWindow = nil
        resetTranscriptLifecycleEvidence()
        clearStreamingText()
        resetReasoningTurn()
        activeSessionTitlesByProfile = [:]
        pinnedSessionIDsByProfile = [:]
        pinnedSessionIDs = []
        // A switch keeps the write ledger (its keys name their host), so a
        // stale row can't repaint a pin this phone wrote once we return.
        resetHostPins(keepingWriteLedger: true)
        // Stars and the saved orders are kept per dashboard: the selected
        // one's come back (wiping them here emptied Bots Home's order on
        // every switch, and Sync across devices then sent the empty copy
        // to the host). A server outside the saved dashboards shares one
        // bucket, so a new one of those starts empty as before.
        if dashboardID == nil {
            forgetDashboardLists(dashboardID: nil)
        } else {
            loadDashboardLists(dashboardID: activeDashboardID)
        }
        allProfilesCatalogTask?.cancel()
        allProfilesCatalogTask = nil
        allProfilesCatalog = AllProfilesCatalog()
        // Pinned replies are kept per dashboard, like the stars: the one
        // left keeps its own for the return. A server outside the saved
        // dashboards shares one bucket, so a new one starts with none.
        if dashboardID == nil { clearPinnedReplies(inDashboard: nil) }
        voiceJobSessionIDsByProfile = [:]
        defaults.removeObject(forKey: activeSessionTitlesByProfileKey)
        defaults.removeObject(forKey: pinnedSessionIDsByProfileKey)
        defaults.removeObject(forKey: voiceJobSessionIDsByProfileKey)
        defaults.removeObject(forKey: reviewSummaryCacheKey)
        defaults.removeObject(forKey: localChatNoteCacheKey)
        sideAgentProfilesBySession = [:]
        defaults.removeObject(forKey: knownProfilesKey)
        defaults.removeObject(forKey: knownProfileNamesKey)
        // The other combined dashboards' profiles as seen from this one:
        // the dashboard now on screen's own leave the list.
        persistSiriCombinedProfiles()
        // Names are kept per dashboard: the selected one's come back, and
        // the outgoing server's never show here.
        profileHermesNames = profileAppearanceStore.loadHermesNames(dashboardID: activeDashboardID)
        profileBotTitles = profileAppearanceStore.loadBotTitles(dashboardID: activeDashboardID)
        refreshSiriProfileShortcuts()
        clearSessionPresentationCache()
        // Guesses name sessions, and a new server's ids can repeat the old one's.
        forgetPredictiveState()
        // So can a Bot Chat copy's owner: the bot an open was leaving names
        // the outgoing server's chat, and a same-id chat here would be kept
        // as that bot's copy over its own (issue 2798). The outgoing chat's
        // copy was kept for it before this, by the disconnect's flush
        // (flushPendingPresentationCache).
        // A followed chat's owner needs no clear: only a saved dashboard's
        // chats are followed, and they keep to its key.
        outgoingBotChatCopyOwner = nil
        // Saved chats are kept apart per dashboard and stay for the next
        // visit there: only removing the dashboard, signing out of it or
        // Settings' Delete Saved Chats wipes them. What of them is in memory
        // belongs to the outgoing server. A failed send's words on their way
        // back to a saved dashboard's draft stay, as its drafts do.
        leaveSavedChats(dashboardID: nil, keepingWordsOnTheirWay: dashboardID != nil)
        // Identity evidence and per-session overrides are keyed only by
        // (profile, session id); without this clear they would leak between
        // Hermes servers whose strings collide. Same boundary that clears
        // the resume store, titles, pins, and review cache.
        conversationIdentityIndex.removeAll()
        liveSessionStatusIndex = SessionLiveStatusIndex()
        liveSessionStatusProfile = nil
        otherProfilesLiveStatus = OtherProfilesLiveStatus()
        liveSessionStatusAvailable = true
        resetDesktopViews(host: nil)
        sessionYoloStore.clearAllOverrides()
        // Bot Mode state is per-server: the roster, the capability phase, and
        // the in-memory bot-chat profile registry all describe the outgoing
        // gateway. The next connection re-probes them before it decides which
        // conversation this workspace was in.
        // Drafts, a room's too, are kept by dashboard, so a dashboard's wait
        // for its return, as its chat does: opening another combined
        // dashboard's bot is a switch (issue 2702). A server with no
        // dashboard has no key of its own, so its strings could collide:
        // those clear.
        invalidateBotModeState(keepingRoomDrafts: dashboardID != nil)
        if dashboardID == nil {
            composerDraftStore.removeAll()
        } else {
            // A server with no saved dashboard left drafts nothing can
            // load from here on.
            composerDraftStore.removeUnsavedServerDrafts()
        }
        // Its kept voice messages too, which another unsaved server's
        // chat ids could match (issue 4223).
        forgetKeptVoiceMessages(ofDashboard: nil)
        return true
    }
}

/// A connection's bots (the profile list and the bot roster), read once.
/// The sync starts the read: at once when no chat goes out ahead of the
/// chat list, else after that chat has opened, so the chat's own requests
/// aren't answered behind the bots'. Whoever needs the bots waits on
/// `value()`, which starts the read if nothing has yet.
@MainActor
final class ConnectionBotsRead {
    private let read: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var cancelled = false
    /// Runs once, when the sync says the chat on screen has opened (or
    /// there was none to open): never from a `value()` that waits for the
    /// bots ahead of that chat.
    var onChatOpened: (@MainActor () -> Void)?
    /// The hook ran: a sync that stopped before its chat opened (a
    /// notification tap waiting, superseded work) leaves it false, so the
    /// pass after the sync is the group's first and tries one waiting on a
    /// retry at once.
    private(set) var ranChatOpenedHook = false

    init(_ read: @escaping @MainActor () async -> Void) {
        self.read = read
    }

    /// The chat on screen has opened, or there was none to open: the
    /// hook runs, and the read starts if nothing has started it yet.
    func chatOpened() {
        let hook = onChatOpened
        onChatOpened = nil
        if !cancelled, let hook {
            ranChatOpenedHook = true
            hook()
        }
        start()
    }

    func start() {
        guard task == nil else { return }
        let read = read
        let task = Task { @MainActor in await read() }
        if cancelled { task.cancel() }
        self.task = task
    }

    func value() async {
        start()
        await task?.value
    }

    func cancel() {
        cancelled = true
        task?.cancel()
    }
}
