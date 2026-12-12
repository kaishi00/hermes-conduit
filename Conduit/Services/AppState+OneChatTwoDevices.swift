//
//  AppState+OneChatTwoDevices.swift
//  Conduit
//
//  Moved out of AppState.swift (issue 828): One chat on two devices.
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - One chat on two devices

    /// The Chats list's poll loop, while the list shows. Each tick says how
    /// long to wait before the next; a return to the app, a send or a
    /// search cuts the wait short (`noteChatListInteraction`).
    func runChatListPolling() async {
        chatListPollPacer.reset()
        chatListPollSleep.clearPendingWake()
        while !Task.isCancelled {
            let delay = await chatListPollTick()
            guard !Task.isCancelled else { return }
            await chatListPollSleep.sleep(seconds: delay)
        }
    }

    /// Something happened that the list should catch up with soon: the
    /// next poll comes at once, then at the shortest interval.
    func noteChatListInteraction() {
        chatListPollPacer.reset()
        chatListPollSleep.wake()
    }

    /// The Chats list's poll: the live registry, then what it says about
    /// the list and the open chat behind it. A chat the registry has and
    /// the list doesn't, one started on another device, reads the catalog
    /// again; so does a list left on screen for 30 s, for renames and
    /// deletions made elsewhere (5 minutes on a gateway that pushes
    /// `sessions.changed`, which reads them as they come, and 30 s again
    /// while a change waits on a turn running here). Reads go through
    /// the coalesced read Back uses. Returns the wait before the next tick:
    /// 4 s while a turn runs or something on the list changed, then 8, 15,
    /// 30 and 60 s while nothing moves, and 120 s with change events
    /// (PollCadence), stretched in Low Power and Low Data Mode.
    @discardableResult
    func chatListPollTick() async -> TimeInterval {
        let followsChanges = client?.sendsChangeEvents == true
        // Off screen (voice or CarPlay keep the app running) nothing reads.
        guard sceneIsInView, isConnected else {
            return PollCadence.stretched(chatListPollPacer.interval(followingChanges: followsChanges), by: deviceConditions())
        }
        let registryRead = await refreshLiveSessionStatuses()
        // Left the screen, or the poll stopped, while the registry read was
        // on its way: nothing more reads.
        guard sceneIsInView, !Task.isCancelled else {
            return PollCadence.stretched(chatListPollPacer.interval(followingChanges: followsChanges), by: deviceConditions())
        }
        var registry: Set<String>?
        let listed = chatListListedIDs()
        // Only the chats the list shows pace it: not a Bot Chat, a
        // workstream or another profile's chat the catalog has but the list
        // hides.
        let displayed = chatListDisplayedIDs()
        // The open chat's turn paces the list only when it is one of the
        // list's chats: a Bot Chat's turn behind it isn't (see below).
        var turnRunning = turnState.isRunning && activeSessionId.map(displayed.contains) == true
        if let snapshot = freshActiveListSnapshot(maxAge: 2) {
            // A chat started elsewhere is about to be listed: the poll
            // stays quick to follow it.
            if noteActiveListForChatList(snapshot.rows, listed: listed) { chatListPollPacer.reset() }
            // The open chat shows beside the list in the persistent iPad
            // sidebar, and is covered by it otherwise.
            observeOpenChat(in: snapshot, chatVisible: !showSidebar)
            // Only the list's own chats pace it: a bot's or a cron job's
            // runtime working all day mustn't keep it at 4 s. A chat the
            // list doesn't have yet is read above, and the read that lists
            // it changes the list.
            let listedRows = snapshot.rows.filter { displayed.contains($0.storedSessionId) }
            registry = ChatListPollPacer.registryKeys(listedRows)
            turnRunning = turnRunning || listedRows.contains(where: ChatListPollPacer.isTurnRunning)
        } else if registryRead {
            // A gateway without the registry answers nothing to compare:
            // an empty one, so the list backs off.
            registry = []
        }
        // All's rows from other profiles pace it too, by their own
        // profiles' registries, so one's Running ends as soon as its own does.
        if let registry0 = registry, isAllProfilesChatsOn {
            let others = otherProfilesListedLiveRows(Self.chatListIDs(of: allProfilesCatalog.sessions))
            registry = registry0.union(others.keys)
            turnRunning = turnRunning || others.running
        }
        // A gateway that pushes `sessions.changed` has each change read as
        // it comes: the timed read is only its backstop (issue 851). One
        // held back by a turn here or a failed read keeps the 30 s read, so
        // a chat deleted elsewhere during a long reply leaves as it did
        // before. One only spaced out (the quiet-read wait, up to 60 s) is
        // read when its wait ends, so it keeps the slow backstop.
        let changeHeldByTurnOrFailure = catalogChangeSignal.isHeld(turnRunningHere: turnState.isRunning)
        let fallback = followsChanges && !changeHeldByTurnOrFailure
            ? ChatListCatalogFreshness.fallbackIntervalFollowingChanges
            : ChatListCatalogFreshness.fallbackInterval
        if chatListCatalogFreshness.shouldRead(olderThan: fallback, now: chatSyncNow()) {
            refreshCatalogAfterLeavingChat(reportingFailure: false)
        }
        readPendingCatalogChange()
        return chatListPollPacer.next(
            after: .init(
                registry: registry,
                turnRunning: turnRunning,
                catalogGeneration: chatListCatalogGeneration,
                followsChanges: followsChanges,
                inactiveFor: isSceneActive ? nil : lastLeftForegroundAt.map { max(0, Date().timeIntervalSince($0)) }
            ),
            conditions: deviceConditions(),
            random: pollJitter()
        )
    }

    /// Back in the app with the list on screen: a read older than 10 s is
    /// read again. (A return from the background also syncs the chat, which
    /// reads the catalog too; an overlay dip doesn't.)
    func chatListBecameActive() {
        if chatListCatalogFreshness.shouldRead(olderThan: ChatListCatalogFreshness.sceneActiveInterval, now: chatSyncNow()) {
            refreshCatalogAfterLeavingChat(reportingFailure: false)
        }
    }

    /// Every id the catalog's chats go by, shown or hidden: a live chat
    /// with none of these reads the catalog again.
    private func chatListListedIDs() -> Set<String> {
        // A new chat made here is listed only until Hermes lists it: the
        // registry still reads the catalog in for it, its title included.
        Self.chatListIDs(of: sessions + cronSessions + archivedSessions)
            .subtracting(openNewChatAwaitingListing?.ids ?? [])
    }

    /// Every id the chats the list shows go by: the profile's own, without
    /// the Bot Chats and workstreams it hides.
    private func chatListDisplayedIDs() -> Set<String> {
        Self.chatListIDs(of: activeProfileSessions + activeProfileCronSessions + archivedSessions)
    }

    static func chatListIDs(of rows: [SessionSummary]) -> Set<String> {
        var listed = Set<String>()
        for session in rows {
            listed.insert(session.id)
            if let stored = session.storedSessionId { listed.insert(stored) }
            if let root = session.lineageRootId { listed.insert(root) }
            listed.formUnion(session.alternateIds)
        }
        return listed
    }

    /// Returns whether it asked for a catalog read.
    @discardableResult
    private func noteActiveListForChatList(_ rows: [LiveSessionStatus], listed: Set<String>) -> Bool {
        let unlisted = rows.filter { !$0.storedSessionId.isEmpty && !listed.contains($0.storedSessionId) }
        // Keyed by the row's state too: a chat created on another device is
        // live before its first message makes it listable, and that message
        // (working, then a new count) asks again.
        let keys = Set(unlisted.map { "\($0.storedSessionId)|\($0.status)|\($0.messageCount ?? -1)" })
        guard chatListCatalogFreshness.shouldRead(forUnlisted: keys, now: chatSyncNow()) else { return false }
        sessionCatalogLog.notice(
            "Chat list: \(unlisted.count, privacy: .public) live chat(s) not listed yet; reading the catalog again"
        )
        refreshCatalogAfterLeavingChat(reportingFailure: false)
        return true
    }

    /// The open chat shows (again), or the app came back: its idle check
    /// starts over at the shortest interval.
    func openChatSyncBecameVisible() {
        openChatSync.resetIdlePace()
    }

    /// The open chat's check while it is on screen (ChatView, every few
    /// seconds and on each turn edge). A turn running here that streamed
    /// nothing for 20 s, or an idle chat, is checked against the registry;
    /// a snapshot the list read in the last 5 s is reused.
    func openChatSyncTick() async {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place is checked against its own Hermes' registry,
        // never the dashboard on screen's (AppState+FarChat.swift).
        if await onChatRuntime(unreachable: (), { await self.openChatSyncTick() }) != nil {
            if case .unreachable = chatRuntimeRoute { setActiveChatRepliesElsewhere(false) }
            return
        }
        // Bot Chats use their authenticated stored tail, never the workspace
        // registry: a change held back, or a tail read still owed, is read now.
        if activeBotChatProfile != nil {
            readPendingCatalogChange()
            readOpenBotChatTail()
            setActiveChatRepliesElsewhere(false)
            return
        }
        guard isSceneActive, isConnected, let client,
              client !== activeListUnsupportedClient,
              let local = openChatLocalTurn() else {
            setActiveChatRepliesElsewhere(false)
            return
        }
        // A `sessions.changed` held back by a turn here is read once it ends.
        readPendingCatalogChange()
        let due = openChatSync.checkDue(local, now: chatSyncNow(), conditions: deviceConditions())
        // Another chat starts over without the label.
        setActiveChatRepliesElsewhere(openChatSync.repliesElsewhere)
        guard due else { return }
        if freshActiveListSnapshot(maxAge: 5) == nil {
            await refreshLiveSessionStatuses()
        }
        guard let snapshot = freshActiveListSnapshot(maxAge: 5) else { return }
        observeOpenChat(in: snapshot, chatVisible: true)
    }

    private func freshActiveListSnapshot(maxAge: TimeInterval) -> (rows: [LiveSessionStatus], at: Date)? {
        guard let latestActiveList, latestActiveList.profile == activeProfile,
              let client, latestActiveList.client == ObjectIdentifier(client),
              chatSyncNow().timeIntervalSince(latestActiveList.at) < maxAge else { return nil }
        return (latestActiveList.rows, latestActiveList.at)
    }

    /// The open chat as this device holds it, or nil when there is none the
    /// registry can speak for: a Bot Chat lives in another profile's
    /// registry, a room isn't one session, and a chat still syncing or
    /// reconnecting has no settled local state to compare.
    private func openChatLocalTurn() -> OpenChatLocalTurn? {
        guard let sessionId = activeSessionId, !sessionId.isEmpty,
              activeRoomSurface == nil,
              botConversationProfile(for: sessionId) == nil,
              turnState == .idle || turnState == .running else { return nil }
        var ownTexts: [String] = []
        var hasRunningTool = false
        // The running turn's own rows: back to its user message.
        for message in messages.reversed() {
            if message.role == .tool, message.tool?.status == .running { hasRunningTool = true }
            if message.role == .assistant { ownTexts.append(message.content) }
            if message.role == .user {
                ownTexts.append(message.content)
                if !message.isSteer { break }
            }
        }
        ownTexts.append(shownChat.streamingBuffer)
        return OpenChatLocalTurn(
            sessionID: sessionId,
            isRunning: turnState.isRunning,
            hasRunningTool: turnState.isRunning && hasRunningTool,
            ownTexts: ownTexts
        )
    }

    private func observeOpenChat(in snapshot: (rows: [LiveSessionStatus], at: Date), chatVisible: Bool) {
        // Another combined dashboard's chat on screen is checked by its own
        // runtime's tick: this snapshot is another Hermes' registry.
        guard chatOnScreenIsInScope else { return }
        // A read or a reconciliation already under way owns the transcript.
        guard let local = openChatLocalTurn() else {
            setActiveChatRepliesElsewhere(false)
            return
        }
        guard openChatSyncRead == nil, reconciliation == nil, !isChatRefreshing else { return }
        let rows = openChatRegistryRows(snapshot.rows, sessionID: local.sessionID)
        let action = openChatSync.observe(
            Self.openChatRegistryRow(rows),
            snapshotAt: snapshot.at,
            local: local,
            now: chatSyncNow(),
            chatVisible: chatVisible
        )
        setActiveChatRepliesElsewhere(openChatSync.repliesElsewhere)
        switch action {
        case .none:
            break
        case .settleTurn:
            lifecycleLog.notice(
                "Open chat: turn silent here and not running on the server → re-read session=\(local.sessionID, privacy: .private(mask: .hash))"
            )
            startOpenChatSyncRead(sessionID: local.sessionID, expectsRunning: true) { appState in
                // Nothing runs, so this resume takes no stream from another
                // device; it brings the reply and settles the turn. Asked
                // once more right before, since a new turn may have begun.
                guard await appState.openChatIsIdleOnServer(local.sessionID) else { return }
                await appState.syncSession(purpose: .preserveCurrent, using: nil, automaticWorkToken: nil)
            }
        case .readNewRows:
            guard !rows.isEmpty else { return }
            readOpenChatRowsFromElsewhere(sessionID: local.sessionID, rows: rows)
        }
    }

    /// Reads the rows of a turn another device (or the TUI) ran in the open
    /// chat, which sits idle here. `rows` are the chat's registry rows.
    private func readOpenChatRowsFromElsewhere(sessionID: String, rows: [LiveSessionStatus]) {
        guard let row = rows.first(where: { !$0.isRunning }) ?? rows.first else {
            // No live runtime of the chat on this gateway: the turn ran in
            // another process (the TUI), and may still be running there,
            // where this registry can't see it. Only the read-only tail read:
            // a resume could take the chat from that process mid-turn.
            lifecycleLog.notice(
                "Open chat: stored rows moved elsewhere, no live runtime here → read its rows session=\(sessionID, privacy: .private(mask: .hash))"
            )
            let probe = LiveSessionStatus(runtimeSessionId: sessionID, storedSessionId: sessionID, status: "idle")
            startOpenChatSyncRead(sessionID: sessionID, expectsRunning: false) { appState in
                let token = appState.beginReconciliation()
                let read = await appState.reconcileForegroundCrossSurfaceActivity(
                    livenessIsRunning: false,
                    requestedSessionID: sessionID,
                    probeRow: probe,
                    reconciliationToken: token,
                    automaticWorkToken: nil,
                    resumeFallbackAllowed: { false }
                )
                if !read { appState.openChatSync.readCalledOff() }
            }
            return
        }
        lifecycleLog.notice(
            "Open chat: a turn ran elsewhere → read its rows session=\(sessionID, privacy: .private(mask: .hash))"
        )
        startOpenChatSyncRead(sessionID: sessionID, expectsRunning: false) { appState in
            // The bounded, read-only tail read a return from the
            // background uses: new rows merge in, and only an
            // inconclusive read falls back to resuming the idle chat.
            let token = appState.beginReconciliation()
            let resumed = await appState.reconcileForegroundCrossSurfaceActivity(
                livenessIsRunning: false,
                requestedSessionID: sessionID,
                probeRow: row,
                reconciliationToken: token,
                automaticWorkToken: nil,
                // A read that would end in a resume asks the registry
                // first: a turn begun since would lose its stream.
                resumeFallbackAllowed: { await appState.openChatIsIdleOnServer(sessionID) }
            )
            if !resumed { appState.openChatSync.readCalledOff() }
        }
    }

    /// The open chat's turn in the gateway ended while the chat sat idle
    /// here (the live work dock's read, often the first read on a return):
    /// its rows come in by the bounded, read-only tail read a return from
    /// the background uses, merged under what's drawn, with no spinner and
    /// no resume of the whole chat. Only an inconclusive read resumes the
    /// idle chat, once the registry says nothing runs there. It used to
    /// refresh the chat: a spinner in place of ⋯, a resume that read the
    /// whole conversation again and redrew it, then the chat list (issue
    /// 4126). A reconnect under way, or a read already under way, reads the
    /// chat itself.
    func readOpenChatRowsAfterItsTurnEnded(sessionID: String) {
        // Another combined dashboard's chat opened in place: the refresh runs
        // on that chat's own runtime (AppState+FarChat.swift).
        guard chatOnScreenIsInScope else {
            Task { await refreshActiveSession() }
            return
        }
        // A read of the chat already under way may have read it before the
        // reply was stored: this one goes once it's over, and once a
        // reconciliation under way settles.
        if let earlier = openChatSyncRead {
            Task { @MainActor [weak self] in
                await earlier.value
                guard let self, self.activeSessionId == sessionID, self.openChatSyncRead == nil else { return }
                self.readOpenChatRowsAfterItsTurnEnded(sessionID: sessionID)
            }
            return
        }
        if reconciliation != nil || isChatRefreshing {
            holdTurnEndRead(sessionID)
            return
        }
        if client?.isConnected != true, isRecoveringConnection {
            noteConnectionStep("Chat read left to the reconnect")
            return
        }
        let probe = LiveSessionStatus(runtimeSessionId: sessionID, storedSessionId: sessionID, status: "idle")
        startOpenChatSyncRead(sessionID: sessionID, expectsRunning: false, callsOffCheck: false) { appState in
            let token = appState.beginReconciliation()
            await appState.reconcileForegroundCrossSurfaceActivity(
                livenessIsRunning: false,
                requestedSessionID: sessionID,
                probeRow: probe,
                reconciliationToken: token,
                automaticWorkToken: nil,
                // A turn begun since would lose its stream to a resume.
                resumeFallbackAllowed: { await appState.openChatIsIdleOnServer(sessionID) }
            )
            // A read that failed leaves the turn's reply unread: the chat
            // is refreshed as before, unless a turn began there since, whose
            // stream a resume would cut.
            if appState.transcriptFreshnessIsStale, appState.activeSessionId == sessionID,
               await appState.openChatIsIdleOnServer(sessionID) {
                await appState.refreshActiveSession()
            }
        }
    }

    /// Holds the turn-end read until neither a reconciliation nor a refresh
    /// runs, with the chat's own ids as they stand now (its row's and the
    /// durable id Hermes confirmed for it), so a resume that moves it to a
    /// new runtime id still finds it.
    private func holdTurnEndRead(_ sessionID: String) {
        heldTurnEndRead = sessionID
        heldTurnEndReadChatIDs = idsOfChat(sessionID)
    }

    /// A chat's ids: its row's (alternates included) and the durable id
    /// Hermes confirmed for a runtime id the list may not show yet.
    private func idsOfChat(_ sessionID: String) -> Set<String> {
        chatOwnSessionIDs(for: sessionID, includingCronRuns: false)
            .union(knownSessionIDs(for: sessionID))
    }

    /// The held turn-end read goes once neither runs, on the chat it was
    /// for, under the id that chat is open by now.
    func runHeldTurnEndRead() {
        guard heldTurnEndRead != nil, reconciliation == nil, !isChatRefreshing else { return }
        let chatIDs = heldTurnEndReadChatIDs
        heldTurnEndRead = nil
        heldTurnEndReadChatIDs = []
        guard let active = activeSessionId,
              !idsOfChat(active).isDisjoint(with: chatIDs) else { return }
        readOpenChatRowsAfterItsTurnEnded(sessionID: active)
    }

    /// Hermes said a stored session row moved (`sessions.changed`): the
    /// catalog is read again, which also tells the open chat whether its
    /// own count moved (#1026).
    func noteCatalogChanged() {
        catalogChangeSignal.noteChanged()
        readPendingCatalogChange()
        scheduleHermesInboxRefresh()
    }

    /// Reads the catalog for a pending `sessions.changed` when it may: not
    /// while a turn runs here, and after the change signal's wait (5 s, up
    /// to 60 s). One held back by the wait is read when the wait is over;
    /// one held back by a turn, at the open chat's or the list's next check.
    func readPendingCatalogChange() {
        guard isSceneActive, isConnected else { return }
        let now = chatSyncNow()
        if catalogChangeSignal.takeRead(now: now, turnRunningHere: turnState.isRunning) {
            let signaled = catalogChangeSignal.takeSignal()
            refreshCatalogAfterLeavingChat(reportingFailure: false, readingChange: true)
            // The open Bot Chat, even covered by the list, is owed one read of
            // its stored tail per signal, kept until it lands (BotChatTailRead);
            // the catalog's retry of a failed read owes it none.
            if signaled, chatOnScreenIsInScope, activeBotChatProfile != nil,
               let sessionID = activeSessionId, !sessionID.isEmpty {
                botChatTailRead.noteChanged(sessionID: sessionID)
                readOpenBotChatTail()
            }
            return
        }
        guard !turnState.isRunning, catalogChangeReadTask == nil,
              let delay = catalogChangeSignal.delayUntilDue(now: now), delay > 0 else { return }
        catalogChangeReadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            // A cancelled wait was replaced (a failed read times its retry
            // from the failure): the newer one is in the slot.
            guard !Task.isCancelled, let self else { return }
            self.catalogChangeReadTask = nil
            self.readPendingCatalogChange()
        }
    }

    /// Bot Chats are outside the workspace's live registry. Read only the
    /// already-open conversation's authenticated, bounded persisted page,
    /// once a `sessions.changed` owes it one. Anything that holds the read
    /// back (a read or turn under way, an older page loading) leaves it owed
    /// for the next check.
    private func readOpenBotChatTail() {
        guard isSceneActive, isConnected,
              chatOnScreenIsInScope, let sessionID = chatShownOnScreen, let profile = activeBotChatProfile,
              botChatTailRead.isDue(sessionID: sessionID, now: chatSyncNow()),
              let client, let bridge = dashboardTicketBridge,
              let window = persistedTranscriptWindow, window.profile == profile,
              window.trustedSessionIDs.contains(sessionID), !window.isLoadingEarlier,
              openChatSyncRead == nil, reconciliation == nil, !isChatRefreshing,
              turnState == .idle else { return }
        let dashboardID = activeDashboardID
        let storedID = window.resolvedSessionID ?? window.requestedSessionID
        let generation = botChatTailRead.generation
        // Its retry is BotChatTailRead's, never the ordinary chat's check.
        startOpenChatSyncRead(sessionID: sessionID, expectsRunning: false, callsOffCheck: false) { appState in
            @MainActor func isCurrent() -> Bool {
                appState.chatOnScreenIsInScope && appState.activeDashboardID == dashboardID && appState.client === client
                    && appState.dashboardTicketBridge === bridge && appState.chatShownOnScreen == sessionID
                    && appState.activeBotChatProfile == profile && appState.persistedTranscriptWindow == window
                    && appState.turnState == .idle && appState.reconciliation == nil && !appState.isChatRefreshing
                    && !Task.isCancelled
            }
            guard isCurrent() else { return }
            let frontier = appState.shownChat.durablePersistedRowIDs
            let messageIDs = Set(appState.messages.map(\.id))
            let last = appState.messages.last?.id
            // The newest shown row the store vouches for. An idle Bot Chat's
            // rows after it are the shown rows' own tool cards and reasoning
            // (derived ids) or local display rows (notes, call cards), which
            // the page never holds, so they can't anchor it. A user row that
            // isn't stored (a send left unconfirmed) has a stored twin the
            // page would add again, so the tail stays unanchored past it.
            let durableIndex = appState.messages.lastIndex { frontier.contains($0.id) }
            let unstoredUserRow = appState.messages[(durableIndex.map { $0 + 1 } ?? 0)...]
                .contains { $0.role == .user }
            let anchor = unstoredUserRow ? last : durableIndex.map { appState.messages[$0].id }
            let wasEmpty = appState.shownChat.persistedOrderingFrontier.isPositivelyEmpty
            let outcome = await appState.foregroundPersistedTailOutcome(sessionId: storedID, profile: profile, using: bridge)
            switch outcome {
            case .failed:
                // Transient (timeout, 429/5xx): the next check tries again.
                appState.botChatTailRead.noteFailed(generation: generation, at: appState.chatSyncNow())
                return
            case .unavailable, .unsupportedTailContract:
                // No bounded tail on this host: Back and a pull to refresh
                // still read the chat.
                appState.botChatTailRead.noteRead(generation: generation)
                return
            case .hydrated:
                break
            }
            // The chat moved meanwhile (a row streamed in, another page
            // loaded): still owed, read again at the next check.
            guard isCurrent(), appState.messages.last?.id == last,
                  appState.shownChat.durablePersistedRowIDs == frontier,
                  case let .hydrated(transcript) = outcome else { return }
            // A page echoing a session id must echo this chat's; one echoing
            // none answers the request's own identity, as opens and backfill take it.
            if let resolvedID = transcript.resolvedSessionId, !window.trustedSessionIDs.contains(resolvedID) {
                appState.botChatTailRead.noteRead(generation: generation)
                return
            }
            let rows: [ChatMessage]
            switch appState.foregroundFreshnessVerdict(
                outcome, localFrontier: frontier, localMessageIDs: messageIDs, lastLocalMessageID: anchor,
                requestedSessionID: storedID, runtimeSessionID: sessionID, livenessIsRunning: false, locallyOwnedTurn: nil
            ) {
            case let .advanced(_, newRows):
                rows = newRows
            case .unchanged:
                // A call card shown unanswered whose result came on a read that
                // adds no row still takes it (#3444); otherwise nothing to do.
                var shown = appState.messages
                guard AppState.answerShownCalls(&shown, from: transcript) else {
                    appState.botChatTailRead.noteRead(generation: generation)
                    return
                }
                rows = []
            case .inconclusive where anchor == nil && (wasEmpty || !frontier.isEmpty) && !transcript.messages.isEmpty:
                // A chat proven empty (local display rows aside) has nothing to
                // anchor on and every row of the newest page is new: all of
                // them merge, tool cards and reasoning rows (derived ids)
                // included. A full page leaves Load earlier for the rest (the
                // window takes the page's canLoadEarlier). So does a chat whose
                // shown rows all came from stored rows by derived ids (a page
                // of tool steps only): the rows it already shows are held back.
                // A page of hidden rows only is asked again like any unproven one.
                rows = appState.persistedRowsAfter(nil, in: transcript, heldIDs: messageIDs)
            case .inconclusive where unstoredUserRow && AppState.unconfirmedSendTailSettles(on: transcript):
                // Nothing stored yet, an unconfirmed send shown: no row for a
                // retry to add beside it, and the store's next change asks
                // again (#3425). A page of hidden rows only proves nothing
                // and is asked again like any unproven one.
                appState.botChatTailRead.noteRead(generation: generation)
                return
            default:
                // No ordering proof yet (the tail not anchored, or the
                // anchor past the newest page): asked again like a failed
                // read, and given up with it.
                appState.botChatTailRead.noteFailed(generation: generation, at: appState.chatSyncNow())
                return
            }
            appState.botChatTailRead.noteRead(generation: generation)
            var answers = appState.messages
            guard !rows.isEmpty || AppState.answerShownCalls(&answers, from: transcript) else { return }
            appState.applyPersistedForegroundAdvancement(
                requestedSessionID: storedID, transcript: transcript, newRows: rows,
                runtimeSessionID: sessionID, profile: profile
            )
        }
    }

    /// Whether a Bot Chat tail read behind an unconfirmed send settles on
    /// `transcript`: only a page that proves the chat empty does. A page of
    /// hidden rows only proves nothing, so it's asked again after the retry
    /// wait like any unproven one (#3443).
    static func unconfirmedSendTailSettles(on transcript: PersistedSessionTranscript) -> Bool {
        orderingFrontier(from: transcript).isPositivelyEmpty
    }

    /// Hermes announced a user message in a chat (`user.message`). Every
    /// client of the chat hears it, this one's own sends included: one
    /// already shown here by its row id, or matching the latest user
    /// message here while that one has no row id yet, is this device's
    /// (so is the same text resent elsewhere then; its stored count still
    /// reads it).
    func noteUserMessageElsewhere(sessionId: String, rowId: Int?, text: String) {
        let latestHere = messages.last(where: { $0.role == .user })
        let elsewhere = eventBelongsToActiveSession(sessionId)
            && (rowId.map({ id in !messages.contains(where: { $0.rowId == id }) }) ?? true)
            && (rowId != nil && latestHere?.rowId != nil
                // Whole words, as the kept chat reads it: both sides are
                // whole messages, not the registry's cut preview (issue 3621).
                || OpenChatSync.wordsOnly(latestHere?.content ?? "") != OpenChatSync.wordsOnly(text))
        // A follow-up waiting in this chat: whatever turn is running here.
        if elsewhere, let activeSessionId {
            notePredictiveFollowUpMessageElsewhere(sessionId: activeSessionId, rowId: rowId)
        }
        if elsewhere, !turnState.isRunning, openChatSync.sessionID == activeSessionId {
            openChatSync.noteUserMessageElsewhere()
        }
        noteCatalogChanged()
    }

    /// The waits before each read of a turn's message another device
    /// started, the first from the start and each next from the read before
    /// (reads at about 0.7, 2.2 and 5.2 s), while it isn't stored yet. Hermes
    /// stores the message before the turn's first model call, a moment after
    /// it announces the turn.
    nonisolated static let turnElsewhereMessageReadDelays: [TimeInterval] = [0.7, 1.5, 3]

    /// A turn began in the open chat that this device didn't send: another
    /// device's message, or the terminal's. Hermes streams the turn's reply
    /// to every client of the chat, but announces the message that began
    /// it to none (its gateway sends no `user.message`), so the chat showed
    /// Hermes working, and then the reply, under no message until it read
    /// its rows again after the turn (issue 3553). The message is read from
    /// the chat's newest stored rows and drawn where the turn began.
    func noteTurnStartedElsewhere(sessionID: String) {
        turnElsewhereMessageRead?.cancel()
        let anchor = messages.last?.id
        let read = UUID()
        turnElsewhereMessageReadID = read
        turnElsewhereReadTurnEnded = false
        turnElsewhereMessageRead = Task { @MainActor [weak self] in
            defer {
                if self?.turnElsewhereMessageReadID == read {
                    self?.turnElsewhereMessageReadID = nil
                    self?.turnElsewhereReadTurnEnded = false
                }
            }
            for delay in Self.turnElsewhereMessageReadDelays {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                guard await self.readMessageOfTurnElsewhere(sessionID: sessionID, after: anchor) else { continue }
                return
            }
            // Never drawn while the turn ran: its rows are read once it ends.
            guard !Task.isCancelled, let self, self.activeSessionId == sessionID else { return }
            self.readTurnElsewhereRowsAtItsEnd(sessionID: sessionID)
        }
    }

    /// A message read too late (the turn ended first) or never stored in
    /// time: the open chat reads the turn's rows once it's idle here and on
    /// the server, as for a turn it saw run elsewhere, so the message still
    /// comes in rather than waiting for the chat to be opened again.
    func readTurnElsewhereRowsAtItsEnd(sessionID: String) {
        guard openChatSync.sessionID == sessionID else { return }
        openChatSync.noteUserMessageElsewhere()
    }

    /// One read of the open chat's newest stored rows for the message of a
    /// turn another device started. True once there is nothing more to do:
    /// the message drawn, or the chat or its turn moved on. False to read
    /// again (the message not stored yet, a failed read).
    private func readMessageOfTurnElsewhere(sessionID: String, after anchor: String?) async -> Bool {
        // Another combined dashboard's chat opened in place reads its own Hermes.
        if let routed = await onChatRuntime(unreachable: true, {
            await self.readMessageOfTurnElsewhere(sessionID: sessionID, after: anchor)
        }) {
            return routed
        }
        guard activeSessionId == sessionID else { return true }
        guard turnState.isRunning else {
            readTurnElsewhereRowsAtItsEnd(sessionID: sessionID)
            return true
        }
        guard isConnected, let client,
              let window = persistedTranscriptWindow, window.trustedSessionIDs.contains(sessionID) else { return true }
        let storedID = window.resolvedSessionID ?? window.requestedSessionID
        let outcome = await foregroundPersistedTailOutcome(
            sessionId: storedID, profile: window.profile, using: dashboardTicketBridge
        )
        guard !Task.isCancelled, activeSessionId == sessionID,
              self.client === client, persistedTranscriptWindow == window else { return true }
        guard turnState.isRunning else {
            readTurnElsewhereRowsAtItsEnd(sessionID: sessionID)
            return true
        }
        switch outcome {
        case .failed:
            return false
        case .unavailable, .unsupportedTailContract:
            // No bounded tail on this host: the turn's rows are read after it.
            return true
        case .hydrated(let transcript):
            if let resolved = transcript.resolvedSessionId, !window.trustedSessionIDs.contains(resolved) { return true }
            guard let row = Self.storedMessageStartingTurn(transcript.messages) else { return false }
            switch Self.placeMessageOfTurnElsewhere(row, in: messages, after: anchor) {
            case .shown:
                return true
            case .notYet:
                return false
            case .adopt(let index):
                messages[index].rowId = row.rowId
                return true
            case .insert(let index):
                messages.insert(row, at: index)
                return true
            }
        }
    }

    /// The message that began the turn running now, from the chat's newest
    /// stored rows: the newest stored row with words, when it is a user row
    /// Hermes numbered. A reply after it means the newest stored message is
    /// an earlier turn's (this one's isn't stored yet) or the turn is past
    /// its start; either way its rows are read once it ends.
    nonisolated static func storedMessageStartingTurn(_ stored: [ChatMessage]) -> ChatMessage? {
        let newest = stored.last { row in
            (row.role == .user && !row.isQueuedPrompt || row.role == .assistant)
                && row.content.contains(where: { !$0.isWhitespace })
        }
        guard let newest, newest.role == .user, newest.rowId != nil, !newest.isSteer else { return nil }
        return newest
    }

    /// What a send this device made does to the read waiting for the
    /// message of a turn begun elsewhere (issue 4014).
    enum TurnElsewhereStandDown: Equatable {
        /// The read is another device's turn's, begun after this send went:
        /// it keeps reading.
        case keep
        /// The read stops: the turn it would read is this send's own, or
        /// one still running that this send joined.
        case cancel
        /// The read stops, and the turn it waited on, which has ended, has
        /// its rows read at the chat's next idle moment instead (issue 4011).
        case cancelAndReadAtEnd
    }

    /// `current`: the read waiting now. `pendingAtSend`: the one waiting
    /// when the send went. `newTurnAccepted`: Hermes answered that this
    /// send began a new turn, so a turn start seen while it was on its way
    /// was its own (Hermes runs one turn at a time; another device's would
    /// have queued this one). A recovery that only proves the send was
    /// taken, after another device may have begun a turn, stands down only
    /// the read pending at send. `turnEnded`: the turn the current read
    /// waits on has ended since it began.
    nonisolated static func turnElsewhereStandDown(
        current: UUID?, pendingAtSend: UUID?, newTurnAccepted: Bool, turnEnded: Bool
    ) -> TurnElsewhereStandDown {
        guard let current else { return .keep }
        let wasPendingAtSend = current == pendingAtSend
        guard wasPendingAtSend || newTurnAccepted else { return .keep }
        return wasPendingAtSend && turnEnded ? .cancelAndReadAtEnd : .cancel
    }

    enum TurnElsewhereMessagePlace: Equatable {
        /// Already drawn, by Hermes' row id.
        case shown
        /// The stored message is one the chat drew before this turn began.
        case notYet
        /// The chat's latest message, drawn without Hermes' id, is this one
        /// (sent here a moment before, by a call or a Shortcut).
        case adopt(Int)
        /// Drawn at this index, where the turn began.
        case insert(Int)
    }

    /// Where the stored message of a turn another device started goes among
    /// `shown`, whose last row was `anchor` as the turn began.
    nonisolated static func placeMessageOfTurnElsewhere(
        _ row: ChatMessage, in shown: [ChatMessage], after anchor: String?
    ) -> TurnElsewhereMessagePlace {
        guard let rowId = row.rowId else { return .notYet }
        if shown.contains(where: { $0.rowId == rowId || $0.id == row.id }) { return .shown }
        // No anchor: the chat was empty as the turn began, so it goes first.
        let start = anchor.map { id in shown.lastIndex { $0.id == id }.map { $0 + 1 } ?? shown.count } ?? 0
        // A row of the chat's own numbered after this one: it isn't new.
        if shown.contains(where: { ($0.rowId ?? Int.min) > rowId }) { return .notYet }
        if let latest = shown.lastIndex(where: { $0.role == .user }), shown[latest].rowId == nil,
           !shown[(latest + 1)...].contains(where: { $0.role == .assistant }),
           // Whole words: two messages that agree for 160 characters aren't
           // the same one (issue 3621; `squashed` is for the registry's preview).
           OpenChatSync.wordsOnly(shown[latest].content) == OpenChatSync.wordsOnly(row.content) {
            return .adopt(latest)
        }
        return .insert(min(start, shown.count))
    }

    /// A catalog read landed: the open chat's stored count, against the
    /// last one, says whether a turn the registry never saw ran in it.
    func observeOpenChatCatalog() {
        // Another combined dashboard's chat on screen isn't in this
        // dashboard's catalog: one id can name chats on two Hermes.
        guard chatOnScreenIsInScope else { return }
        guard let local = openChatLocalTurn(),
              openChatSyncRead == nil, reconciliation == nil, !isChatRefreshing else { return }
        let accepted = acceptedIdentitySessionIDs(forRequested: local.sessionID)
        let listed = (sessions + cronSessions).first { session in
            accepted.contains(session.id)
                || session.storedSessionId.map { accepted.contains($0) } == true
                || !accepted.isDisjoint(with: session.alternateIds)
        }
        let action = openChatSync.observeCatalog(
            messageCount: listed?.messageCount,
            local: local,
            now: chatSyncNow(),
            chatVisible: isSceneActive && !showSidebar
        )
        guard action == .readNewRows else { return }
        let sessionID = local.sessionID
        // A newer check replaces this one: it would only read the rows again.
        openChatCatalogCheck?.cancel()
        openChatCatalogCheck = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.freshActiveListSnapshot(maxAge: 5) == nil {
                await self.refreshLiveSessionStatuses()
            }
            guard !Task.isCancelled else { return }
            let rows = self.freshActiveListSnapshot(maxAge: 5)
                .map { self.openChatRegistryRows($0.rows, sessionID: sessionID) } ?? []
            // Still this dashboard's chat: another combined dashboard's
            // under the same id isn't read from this registry.
            guard self.activeSessionId == sessionID, self.chatOnScreenIsInScope, self.openChatSyncRead == nil,
                  self.reconciliation == nil, !self.isChatRefreshing else {
                self.openChatSync.readCalledOff()
                return
            }
            self.readOpenChatRowsFromElsewhere(sessionID: sessionID, rows: rows)
        }
    }

    private func startOpenChatSyncRead(
        sessionID: String,
        expectsRunning: Bool,
        callsOffCheck: Bool = true,
        _ read: @escaping @MainActor (AppState) async -> Void
    ) {
        let readID = UUID()
        openChatSyncReadID = readID
        openChatSyncRead = Task { @MainActor [weak self] in
            guard let self else { return }
            // Clears its own fence only.
            defer {
                if self.openChatSyncReadID == readID {
                    self.openChatSyncRead = nil
                    self.openChatSyncReadID = nil
                }
            }
            // The chat or its turn changed since the snapshot: nothing to do.
            // Another combined dashboard's chat under the same id is that
            // dashboard's to read.
            guard self.activeSessionId == sessionID, self.chatOnScreenIsInScope, self.reconciliation == nil,
                  self.turnState == (expectsRunning ? .running : .idle) else {
                // New rows still unread: the next check asks again.
                if callsOffCheck, !expectsRunning, self.activeSessionId == sessionID { self.openChatSync.readCalledOff() }
                return
            }
            await read(self)
        }
    }

    /// Every registry row of the open chat: a voice runtime and the chat's
    /// own can share its ids.
    private func openChatRegistryRows(_ rows: [LiveSessionStatus], sessionID: String) -> [LiveSessionStatus] {
        let acceptedIDs = acceptedIdentitySessionIDs(forRequested: sessionID)
        return rows.filter {
            acceptedIDs.contains($0.runtimeSessionId) || acceptedIDs.contains($0.storedSessionId)
        }
    }

    /// One view of the chat's rows: running if any runs, starting if any
    /// starts, the running row's preview, and the highest count.
    nonisolated static func openChatRegistryRow(_ rows: [LiveSessionStatus]) -> OpenChatRegistryRow? {
        guard !rows.isEmpty else { return nil }
        let running = rows.first(where: \.isRunning)
        return OpenChatRegistryRow(
            isRunning: running != nil,
            isStarting: running == nil && rows.contains { $0.status == "starting" },
            messageCount: rows.compactMap(\.messageCount).max(),
            preview: (running ?? rows[0]).preview
        )
    }

    /// A fresh registry read: nothing of the open chat runs or starts.
    private func openChatIsIdleOnServer(_ sessionID: String) async -> Bool {
        guard let client else { return false }
        // A send here during the read changes the local turn; the idle
        // answer is then stale, and a resume would take the new turn's stream.
        let turnStateBefore = turnState
        let streamEventBefore = openChatSync.lastStreamEventAt
        let rows: [LiveSessionStatus]
        do {
            if let probeActiveSessions = chatResumeLifecycleOperations.probeActiveSessions {
                rows = try await probeActiveSessions(client)
            } else {
                rows = try await client.activeSessions()
            }
        } catch {
            return false
        }
        guard self.client === client, activeSessionId == sessionID,
              turnState == turnStateBefore,
              openChatSync.lastStreamEventAt == streamEventBefore else { return false }
        return !openChatRegistryRows(rows, sessionID: sessionID).contains {
            $0.isRunning || $0.status == "starting"
        }
    }

    /// This device sent something in the open chat (a turn, a steer, a
    /// command): the registry's count moving next is its own doing.
    func noteOpenChatSentHere() {
        openChatSync.noteSentHere()
        // The persistent iPad sidebar shows the list beside the chat.
        noteChatListInteraction()
    }

    func noteOpenChatStreamEvent() {
        openChatSync.noteStreamEvent(at: chatSyncNow())
        setActiveChatRepliesElsewhere(false)
    }

    private func setActiveChatRepliesElsewhere(_ value: Bool) {
        // Assigned only on a change: every publish redraws the chat.
        if activeChatRepliesElsewhere != value { activeChatRepliesElsewhere = value }
    }

    /// Desktop treats archived conversations as a separate, server-backed
    /// history surface. Keep it separate from the live drawer catalog so an
    /// archive operation cannot briefly reinsert a row into recents.
    func loadArchivedSessions() async {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return }
        do {
            let loaded = try await dashboardArchivedSessions(profile: profile, using: owner.bridge)
            guard profile == activeProfile, ownsDashboardRuntime(owner) else { return }
            archivedSessions = uniqueSessions(loaded.filter { sessionBelongsToProfile($0, profile: profile) })
        } catch {
            guard profile == activeProfile, ownsDashboardRuntime(owner) else { return }
            // A read cancelled by leaving the list didn't fail.
            guard !UserFacingError.isCancellation(error) else { return }
            errorMessage = AppLocalization.string("Could not load archived conversations: \(UserFacingError.message(for: error))")
        }
    }

    func archiveSession(_ session: SessionSummary) async -> Bool {
        await setSessionArchived(session, archived: true)
    }

    struct BotChatArchiveTarget: Equatable {
        let dashboardID: UUID?
        let profile: String
        let sessionID: String
        let storedID: String
    }

    /// Canonical chats are hidden from Chats. Resolve their stored identity
    /// under the bot's own profile, even when opened from another workspace.
    var botChatOnScreenArchiveTarget: BotChatArchiveTarget? {
        onChatRuntimeValue(unreachable: nil) {
            guard activeRoomSurface == nil, activeWorkstream == nil,
                  offlineChatPresentation == nil, !showsPendingNewChat,
                  !turnState.isResyncing,
                  let profile = activeBotChatProfile,
                  let sessionID = ChatScrollIdentityNormalization.sessionID(activeSessionId) else { return nil }
            return BotChatArchiveTarget(
                dashboardID: activeDashboardID, profile: profile, sessionID: sessionID,
                storedID: conversationIdentityIndex.durableID(forRuntime: sessionID, profile: profile) ?? sessionID
            )
        }
    }

    func archiveBotChatOnScreen(_ target: BotChatArchiveTarget) async -> Bool {
        if let done = await onChatRuntime(unreachable: false, { await archiveBotChatOnScreen(target) }) { return done }
        guard botChatOnScreenArchiveTarget == target else { return false }
        let owner = currentDashboardRuntimeOwner()
        let request: (String, String, [String: Any]?) async throws -> [String: Any]
        if let widgetSessionMutationRequestOverride {
            request = widgetSessionMutationRequestOverride
        } else if let owner {
            request = { path, method, body in
                try await owner.bridge.requestJSON(path: path, method: method, body: body)
            }
        } else {
            _ = sessionMutationCanStart(hasTransport: false)
            return false
        }
        guard sessionMutationCanStart(hasTransport: true), canArchiveIdleBotChat() else { return false }

        let workspace = activeProfile
        let archiveRuntime = shownRuntime
        let rosterEpoch = botRosterEpoch
        let navigation = chatViewportTransitionGeneration
        let transcript = chatTranscriptRevision
        let token = beginSessionMutation(target.storedID)
        defer { endSessionMutation(target.storedID, token: token) }
        do {
            // Older hosts can set the archive flag without giving up the
            // canonical title or making history available in Archived.
            let health = try await request("/api/health", "GET", nil)
            guard sessionMutationResultIsCurrent(profile: workspace, owner: owner),
                  chatViewportTransitionIsCurrent(generation: navigation),
                  botChatOnScreenArchiveTarget == target, canArchiveIdleBotChat(),
                  chatTranscriptRevision == transcript else { return false }
            guard Self.hermesVersionAtLeast(health["version"] as? String, minimum: "0.23.1") else {
                showSessionMutationNotice(AppLocalization.string("Your Hermes server doesn't support this yet. Update Hermes, then try again.", table: .connection))
                return false
            }
            let knownIDs = botChatArchiveIDs(target)
            do {
                try await sendSessionMutation(target.storedID, body: ["archived": true], profile: target.profile,
                                              host: owner?.bridge.baseURL, explicitProfile: true, using: request)
            } catch DashboardTicketBridgeError.answeredAfterSwitch {
                // The captured dashboard accepted the write.
            }
            let owningRuntime: DashboardRuntime?
            if let owner, let connectedRuntime = runtime(for: target.dashboardID),
               connectedRuntime.dashboardTicketBridge === owner.bridge {
                owningRuntime = connectedRuntime
            } else if shownRuntime === archiveRuntime, botRosterEpoch == rosterEpoch,
                      activeDashboardID == target.dashboardID {
                owningRuntime = archiveRuntime
            } else {
                owningRuntime = nil
            }
            let retiredIDs = owningRuntime.map { runtime in
                act(onRuntime: runtime) {
                    let ids = retireArchivedBotChat(target, knownIDs: knownIDs, workspace: workspace)
                    if actingOnRuntimeOnScreen,
                       let saved = chatResumeCoordinator.lastSession(for: workspace), saved.kind == .bot,
                       saved.scopeProfile == target.profile, ids.contains(saved.sessionID) {
                        chatResumeCoordinator.rememberSession(nil, for: workspace)
                    }
                    return ids
                }
            } ?? knownIDs
            keepWrittenChange(KeptBotRoster.self, KeptRoute.botRoster, profile: KeptRoute.everyProfile, on: owner) { roster in
                for index in roster.bots.indices {
                    roster.bots[index].retireCanonicalSession(profile: target.profile, matching: retiredIDs)
                }
            }
            // The archive succeeded, but a new turn can have started (and
            // even finished) while the write was in flight. Keep its rows.
            if sessionMutationResultIsCurrent(profile: workspace, owner: owner),
               chatViewportTransitionIsCurrent(generation: navigation),
               chatOnScreenIsInScope, activeSessionId == target.sessionID,
               !turnState.mayBeRunning, chatTranscriptRevision == transcript {
                clearActiveConversation(replacement: .archive)
                showSidebar = true
            }
            return true
        } catch {
            guard sessionMutationResultIsCurrent(profile: workspace, owner: owner) else { return false }
            showSessionMutationNotice(AppLocalization.string("Could not archive this conversation: \(UserFacingError.message(for: error))"))
            return false
        }
    }

    private func botChatArchiveIDs(_ target: BotChatArchiveTarget) -> Set<String> {
        var ids: Set<String> = [target.sessionID, target.storedID]
        for (id, profile) in botChatSessionProfiles where profile == target.profile {
            if conversationIdentityIndex.durableID(forRuntime: id, profile: profile) == target.storedID {
                ids.insert(id)
            }
        }
        if let canonical = botRoster.first(where: { $0.name == target.profile })?.canonicalSession {
            let rosterIDs = [canonical.id, canonical.resolvedID].compactMap(ChatScrollIdentityNormalization.sessionID)
            if !ids.isDisjoint(with: rosterIDs) { ids.formUnion(rosterIDs) }
        }
        return ids
    }

    /// Ownership belongs to the dashboard. A profile switch can move the
    /// viewport during the PATCH while leaving this evidence in use.
    private func retireArchivedBotChat(
        _ target: BotChatArchiveTarget, knownIDs: Set<String>, workspace: String
    ) -> Set<String> {
        let ids = knownIDs.union(botChatArchiveIDs(target))
        // YOLO is saved under the workspace at the time of the
        // toggle, which can differ from the bot's own profile.
        for profile in Set([target.profile, workspace]) {
            let ownsChat = profilesMatch(profile, target.profile)
            let exclusive = idsNoOtherChatHereLists(
                ids, profile: profile, sessionID: ownsChat ? target.sessionID : nil,
                durableKey: ownsChat ? target.storedID : nil
            )
            sessionYoloStore.clearOverride(
                for: profile, sessionIDs: Array(idsKeptOnlyForTheDeletedChat(exclusive, profile: profile))
            )
        }

        for id in ids where botChatSessionProfiles[id] == target.profile {
            botChatSessionProfiles[id] = nil
            botChatSessionLabels[id] = nil
        }
        var roster = botRoster
        for index in roster.indices {
            roster[index].retireCanonicalSession(profile: target.profile, matching: ids)
        }
        if roster != botRoster { botRoster = roster }
        invalidateBotOwnershipCache()

        // A roster read sent before the write may still return the old
        // pointer. The next refresh can read the updated registry.
        if botRosterRefreshToken != nil {
            botRosterRefreshToken = nil
            botRosterRefreshFlight = nil
            isRefreshingBotRoster = false
        }
        return ids
    }

    private func canArchiveIdleBotChat() -> Bool {
        guard !isBusy else {
            showSessionMutationNotice(AppLocalization.string("Stop the active response before archiving this conversation."))
            return false
        }
        return true
    }

    func restoreArchivedSession(_ session: SessionSummary) async -> Bool {
        await setSessionArchived(session, archived: false)
    }

    private func setSessionArchived(_ session: SessionSummary, archived: Bool) async -> Bool {
        // Another combined dashboard's row is archived on its own runtime,
        // as Rename and Delete run there.
        if let done = await onCombinedDashboard(of: session, { await setSessionArchived($0, archived: archived) }) { return done }
        if archived, isOtherProfileRow(session) {
            return await archiveOtherProfileSession(session)
        }
        guard sessionBelongsToProfile(session, profile: activeProfile),
              sessionMutationCanStart(hasTransport: dashboardTicketBridge != nil || widgetSessionMutationRequestOverride != nil)
        else { return false }
        if archived, isBusy, sessionMatchesActiveSession(session) {
            showSessionMutationNotice(AppLocalization.string("Stop the active response before archiving this conversation."))
            return false
        }

        let profile = activeProfile
        let owner = currentDashboardRuntimeOwner()
        let mutationToken = beginSessionMutation(session.id)
        defer { endSessionMutation(session.id, token: mutationToken) }
        do {
            let body: [String: Any] = ["archived": archived]
            if let widgetSessionMutationRequestOverride {
                try await sendSessionMutation(session.id, body: body, profile: profile, using: widgetSessionMutationRequestOverride)
            } else if let owner {
                try await sendSessionMutation(session.id, body: body, profile: profile, bridge: owner.bridge)
            } else {
                showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to change this conversation."))
                return false
            }
            guard sessionMutationResultIsCurrent(profile: profile, owner: owner) else { return false }

            do {
                widgetSnapshotPublicationSuppressionDepth += 1
                defer { widgetSnapshotPublicationSuppressionDepth -= 1 }
                var updated = session
                updated.isArchived = archived
                if archived {
                    sessionYoloStore.clearOverride(
                        for: profile,
                        sessionIDs: Array(idsKeptOnlyForTheDeletedChat(idsNoOtherChatHereLists(updated), profile: profile))
                    )
                    removeSessionFromLiveCatalog(updated)
                    // The Archived list and the pins are the dashboard on
                    // screen's: another dashboard's chat, archived through
                    // its kept connection, joins its own Archived list at
                    // that list's next read there.
                    if actingOnRuntimeOnScreen {
                        archivedSessions = [updated] + archivedSessions.filter { !isRemovedWith($0, updated) }
                        removePinnedState(for: updated, unpinOnHost: true)
                    }
                    clearActiveSessionIfNeeded(updated, replacement: .archive)
                } else {
                    archivedSessions.removeAll { isRemovedWith($0, updated) }
                    // A restored cron run goes back to the Cron list, not the chats.
                    if updated.source == .cron {
                        cronSessions = [updated] + cronSessions.filter { !isRemovedWith($0, updated) }
                        // A list read reusing the cached cron rows keeps it too (issue 2763).
                        sessionCatalogCache.keepCronRow(updated, forKey: "\(profile):cron") { isRemovedWith($0, updated) }
                    } else {
                        sessions = [updated] + sessions.filter { !isRemovedWith($0, updated) }
                    }
                }
            }
            publishWidgetSnapshot()
            return true
        } catch {
            guard sessionMutationResultIsCurrent(profile: profile, owner: owner) else { return false }
            let reason = UserFacingError.message(for: error)
            showSessionMutationNotice(archived
                ? AppLocalization.string("Could not archive this conversation: \(reason)")
                : AppLocalization.string("Could not restore this conversation: \(reason)"))
            return false
        }
    }

    @discardableResult
    func renameSession(_ session: SessionSummary, to title: String) async -> Bool {
        if let done = await onCombinedDashboard(of: session, { await renameSession($0, to: title) }) { return done }
        if isOtherProfileRow(session) {
            return await renameOtherProfileSession(session, to: title)
        }
        guard let trimmedTitle = SessionRenameOperation.normalizedTitle(
            title,
            currentTitle: session.title
        ),
              sessionBelongsToProfile(session, profile: activeProfile),
              sessionMutationCanStart(hasTransport: sessionRenameOperationsOverride != nil || dashboardTicketBridge != nil)
        else { return false }

        let profile = activeProfile
        let knownIDs = [session.id] + session.alternateIds
        let titleRecoveryTaskKeys = Set(
            knownIDs.filter { !$0.isEmpty }.map {
                Self.secondaryTitleRecoveryTaskKey(profile: profile, sessionID: $0)
            }
        )
        sessionTitleRecoveryTracker.suppress(titleRecoveryTaskKeys)
        let mutationToken = beginSessionMutation(session.id)
        defer {
            endSessionMutation(session.id, token: mutationToken)
            sessionTitleRecoveryTracker.unsuppress(titleRecoveryTaskKeys)
        }

        await sessionTitleRecoveryTracker.cancel(titleRecoveryTaskKeys)
        guard profile == activeProfile else { return false }

        let operations: SessionRenameOperation.Operations
        if let sessionRenameOperationsOverride {
            operations = sessionRenameOperationsOverride
        } else {
            guard let dashboardTicketBridge else {
                // The connection dropped while title recovery was cancelled.
                showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to change this conversation."))
                return false
            }
            let activeClient = client
            // The open chat only when it's this dashboard's: another
            // dashboard's chat on screen can share an id with this row.
            let runtimeRenameExpected = activeClient != nil && chatOnScreenIsInScope
                && activeSessionId.map { knownIDs.contains($0) } == true
            operations = SessionRenameOperation.Operations(
                renameRuntime: activeClient.map { client in
                    { [weak self, weak client] sessionID, title in
                        guard let self, let client else {
                            throw SessionRenameOperation.ContextChanged()
                        }
                        try await client.setSessionTitle(sessionID, title: title)
                        guard profile == self.activeProfile, self.client === client else {
                            throw SessionRenameOperation.ContextChanged()
                        }
                    }
                },
                renameStored: { [weak self, weak dashboardTicketBridge] sessionID, title in
                    guard let self, let dashboardTicketBridge,
                          profile == self.activeProfile,
                          !runtimeRenameExpected || self.client === activeClient else {
                        throw SessionRenameOperation.ContextChanged()
                    }
                    try await self.sendSessionMutation(
                        sessionID,
                        body: ["title": title],
                        profile: profile,
                        bridge: dashboardTicketBridge
                    )
                }
            )
        }

        do {
            guard let result = try await SessionRenameOperation.perform(
                session: session,
                activeSessionID: chatOnScreenIsInScope ? activeSessionId : nil,
                title: trimmedTitle,
                operations: operations
            ), profile == activeProfile else { return false }
            applyRecoveredSessionTitle(result.title, sessionIDs: result.sessionIDs)
            return true
        } catch is SessionRenameOperation.ContextChanged {
            return false
        } catch {
            guard profile == activeProfile else { return false }
            showSessionMutationNotice(SessionRenameOperation.failureMessage(error))
            return false
        }
    }

    func deleteSession(_ session: SessionSummary) async -> Bool {
        if let done = await onCombinedDashboard(of: session, { await deleteSession($0) }) { return done }
        if isOtherProfileRow(session) {
            return await deleteOtherProfileSession(session)
        }
        guard sessionBelongsToProfile(session, profile: activeProfile),
              sessionMutationCanStart(hasTransport: dashboardTicketBridge != nil || widgetSessionMutationRequestOverride != nil)
        else { return false }
        if isBusy, sessionMatchesActiveSession(session) {
            showSessionMutationNotice(AppLocalization.string("Stop the active response before deleting this conversation."))
            return false
        }

        let profile = activeProfile
        let dashboardID = activeDashboardID
        let owner = currentDashboardRuntimeOwner()
        let mutationToken = beginSessionMutation(session.id)
        defer { endSessionMutation(session.id, token: mutationToken) }
        // One set for the success path and a delete answered after a switch.
        let deletedSessionIDs = Set(session.nestingIDs)
        // What is kept under its ids alone, and what a call hears of it,
        // read while its dashboard's rows are on hand.
        let stateSessionIDs = idsNoOtherChatHereLists(session)
        let callChatIDs = idsOnlyTheDeletedChatAnswersTo(session, dashboard: Self.dashboardPreferenceBucket(dashboardID), profile: profile)
        do {
            if let widgetSessionMutationRequestOverride {
                try await sendSessionMutation(session.id, body: nil, profile: profile, using: widgetSessionMutationRequestOverride)
            } else if let owner {
                try await sendSessionMutation(session.id, body: nil, profile: profile, bridge: owner.bridge)
            } else {
                showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to change this conversation."))
                return false
            }
            // Hermes deleted it: its saved copy leaves the phone even if the
            // screen has since moved to another dashboard or profile, or a
            // later visit there would open to it (#1040).
            if let dashboardID {
                removeSavedCopies(ofDeleted: deletedSessionIDs, dashboardID: dashboardID, profile: profile)
            }
            // Its pinned replies go too, under the profile it was deleted in.
            dropPinnedReplies(forDeleted: session, profile: profile, dashboard: Self.dashboardPreferenceBucket(dashboardID))
            // Its star, from its own dashboard's stars (issue 3252).
            dropDeletedChatStar(session, profile: profile, in: dashboardID)
            // A call in it goes on in a new chat (issue 1797).
            noteCallChatDeleted(callChatIDs, dashboardID: dashboardID)
            guard sessionMutationResultIsCurrent(profile: profile, owner: owner) else { return false }
            sessionYoloStore.clearOverride(
                for: profile,
                sessionIDs: Array(idsKeptOnlyForTheDeletedChat(stateSessionIDs, profile: profile))
            )
            revokeDeletedConversationIdentity(
                sessionIDs: stateSessionIDs,
                profile: profile
            )
            removeSessionFromLiveCatalog(session)
            // The Archived list, the pins, the stars and the read ledger are
            // the dashboard on screen's: another combined dashboard's chat,
            // deleted on its own runtime, leaves this one's chat under the
            // same id as it was (issue 3147).
            if actingOnRuntimeOnScreen {
                archivedSessions.removeAll { isRemovedWith($0, session) }
                removePinnedState(for: session)
                // dropDeletedChatStar above cleared it when the delete knew
                // its dashboard; this covers one with no dashboard id (a
                // registry without one), and is a no-op otherwise.
                setSessionStarred(session, starred: false, profile: profile)
                updateChatReadState { $0.forget(session, profile: profile) }
            }
            clearActiveSessionIfNeeded(session, replacement: .delete)
            publishWidgetSnapshot()
            return true
        } catch DashboardTicketBridgeError.answeredAfterSwitch {
            // Hermes deleted it after the screen moved to another dashboard:
            // only the old dashboard's saved copy and pins follow (#1040).
            if let dashboardID {
                removeSavedCopies(ofDeleted: deletedSessionIDs, dashboardID: dashboardID, profile: profile)
            }
            dropPinnedReplies(forDeleted: session, profile: profile, dashboard: Self.dashboardPreferenceBucket(dashboardID))
            // Its star, from its own dashboard's stars (issue 3252).
            dropDeletedChatStar(session, profile: profile, in: dashboardID)
            // And a call in it goes on in a new chat, as above (issue 1797).
            noteCallChatDeleted(callChatIDs, dashboardID: dashboardID)
            return false
        } catch {
            guard sessionMutationResultIsCurrent(profile: profile, owner: owner) else { return false }
            showSessionMutationNotice(AppLocalization.string("Could not delete this conversation: \(UserFacingError.message(for: error))"))
            return false
        }
    }

    /// Whether a chat change or export is under way, on any chat: one runs
    /// at a time (sessionMutationCanStart), so every chat's Rename, Archive,
    /// Delete, Export and Move to Project wait for it, not only its own.
    var isSessionMutationInFlight: Bool {
        sessionMutationID != nil
    }

    /// Whether an archive or delete's result (or failure) is still this
    /// screen's: same profile, and the dashboard it went to is still the
    /// one showing. Sent without a bridge (a widget's), the profile decides.
    private func sessionMutationResultIsCurrent(profile: String, owner: DashboardRuntimeOwner?) -> Bool {
        guard profile == activeProfile else { return false }
        return owner.map(ownsDashboardRuntime) ?? true
    }

    /// Whether an archive, delete or rename may start now; says why not
    /// when it can't, instead of the tap doing nothing.
    func beginSessionMutation(_ sessionID: String) -> UUID {
        let token = UUID()
        sessionMutationID = sessionID
        sessionMutationToken = token
        return token
    }

    func endSessionMutation(_ sessionID: String, token: UUID) {
        if sessionMutationToken == token, sessionMutationID == sessionID {
            sessionMutationID = nil
            sessionMutationToken = nil
        }
    }

    func sessionMutationCanStart(hasTransport: Bool) -> Bool {
        guard sessionMutationID == nil else {
            showSessionMutationNotice(AppLocalization.string("Wait for the current conversation change to finish, then try again."))
            return false
        }
        guard hasTransport else {
            showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to change this conversation."))
            return false
        }
        return true
    }

    /// A chat change that didn't happen says so over the Chats list and the
    /// open chat. `errorMessage` shows under the composer, which isn't on
    /// screen from the Chats list where these changes start, so a refused
    /// archive, delete or move used to look like the tap did nothing. The
    /// drawer shell doesn't draw this notice yet (all chat changes alike).
    func showSessionMutationNotice(_ message: String) {
        showNotice(message, systemImage: "exclamationmark.triangle.fill")
    }

    /// Explicit deletion revokes the conversation's identity: index
    /// mappings, scroll/resume state, and cached presentation (with any
    /// pending cards) must not survive under any of its aliases.
    func revokeDeletedConversationIdentity(sessionIDs: Set<String>, profile: String) {
        // The index is its own dashboard's.
        conversationIdentityIndex.removeSessionIDs(sessionIDs, profile: profile)
        // The rest is kept by profile and chat id alone.
        let kept = idsKeptOnlyForTheDeletedChat(sessionIDs, profile: profile)
        guard !kept.isEmpty else { return }
        chatResumeCoordinator.removeSessions(
            profile: profile,
            sessionIDs: Array(kept)
        )
        sessionPresentationCache.removeSessions(
            profile: profile,
            sessionIDs: Array(kept)
        )
        // A saved copy of it on screen goes too; deleteSession removes the
        // copy's files.
        if let copy = offlineChatPresentation, copy.profile == profile,
           !copy.chatSessionIDs.isDisjoint(with: kept) {
            dismissOfflineChatPresentation()
        }
    }

    /// Of a deleted chat's ids, those whose state kept by profile and chat
    /// id alone (where the list was left, the cached presentation, the YOLO
    /// override) is its own. That state follows the chat on screen, so for
    /// a chat deleted on the dashboard on screen it is all of them, but
    /// those another combined dashboard's chat, open in place under the
    /// same profile, answers to: what is kept under them now is that
    /// chat's. Another combined dashboard's chat, deleted on its own
    /// runtime, can share an id with a chat this dashboard lists, whose
    /// state it would take (issue 3147): those ids stay. One Hermes saved
    /// twice lists the same chat on both, so its ids all go.
    func idsKeptOnlyForTheDeletedChat(_ sessionIDs: Set<String>, profile: String? = nil) -> Set<String> {
        guard !actingOnRuntimeOnScreen else {
            guard let far = farChat, let open = activeSessionId,
                  far.profile.caseInsensitiveCompare(profile ?? activeProfile) == .orderedSame,
                  far.dashboardID != dashboardIDOnScreen
            else { return sessionIDs }
            // A twin of the dashboard on screen lists the same chats: every id
            // goes only when the chat open in place is the one deleted, not
            // another chat of that Hermes (issue 3256).
            // The far chat's rows, where its dashboard lists it.
            let rows = runtime(for: far.dashboardID)?.sessions.filter { $0.nestingIDs.contains(open) } ?? []
            // The open chat's own ids, its stored one included, so a chat
            // open under a runtime id the deleted row doesn't list is still
            // found; an alias it shares with another chat doesn't count.
            let openOwn = Set(rows.flatMap { [$0.id, $0.storedSessionId].compactMap { $0 } }.filter { !$0.isEmpty }).union([open])
            if combinedHermesTwins(of: far.dashboardID).contains(where: { $0 == dashboardIDOnScreen }), !sessionIDs.isDisjoint(with: openOwn) {
                return sessionIDs
            }
            return sessionIDs.subtracting(Set(rows.flatMap(\.nestingIDs)).union([open]))
        }
        if let onScreen = dashboardIDOnScreen, combinedHermesTwins(of: activeDashboardID).contains(onScreen) {
            return sessionIDs
        }
        let screen = runtimeOnScreen
        var listed: Set<String> = []
        for row in [screen.sessions, cronSessions, archivedSessions, screen.allProfilesCatalog.sessions].joined() {
            listed.formUnion(row.nestingIDs)
        }
        // The chat open here, listed yet or not.
        if farChat == nil, let open = activeSessionId { listed.insert(open) }
        return sessionIDs.subtracting(listed)
    }

    /// A deleted or archived chat's ids but the alternate ones another row
    /// of its profile on hand lists too (the same chat listed twice is no
    /// other row): the runtime-id mapping and the state kept under
    /// such an id are that other chat's as well, and stay with it (issue
    /// 3147). The rows are the runtime in scope's, so another combined
    /// dashboard's chat, deleted on its own runtime, is checked against
    /// its own dashboard's rows; the Cron rows and the Archived list are
    /// the dashboard on screen's. With no rows on hand they all go.
    func idsNoOtherChatHereLists(_ session: SessionSummary) -> Set<String> {
        idsNoOtherChatHereLists(
            Set(session.nestingIDs), profile: rowProfile(session), sessionID: session.id, durableKey: session.durableKey
        )
    }

    // A default Bot Chat has no Chats row. In another workspace even its
    // direct IDs can belong to a listed chat there, so protect all of them.
    private func idsNoOtherChatHereLists(
        _ ids: Set<String>, profile: String, sessionID: String?, durableKey: String?
    ) -> Set<String> {
        var rows = sessions + allProfilesCatalog.sessions
        if actingOnRuntimeOnScreen { rows += cronSessions + archivedSessions }
        // The state is kept per profile: another profile's row that lists
        // the id keeps its own under other keys.
        let others = rows.filter {
            $0.id != sessionID && $0.durableKey != durableKey
                && rowProfile($0).caseInsensitiveCompare(profile) == .orderedSame
        }
        let shared = ids.filter { id in
            id != sessionID && id != durableKey && others.contains { $0.nestingIDs.contains(id) }
        }
        return ids.subtracting(shared)
    }

    /// The ids a deleted chat alone answers to: its own and its stored id,
    /// and an alternate id only while no other chat's row lists it, since another
    /// chat may share one (a pin made before the chat was listed, or a
    /// call attached then, may still name that runtime id). The rows on
    /// hand say so only for the dashboard and profile in scope, once their
    /// catalog has loaded: before that (right after a switch back), on
    /// another dashboard's runtime, or for another profile's row, the
    /// alternates stay (issue 3147).
    func idsOnlyTheDeletedChatAnswersTo(_ session: SessionSummary, dashboard: String, profile: String) -> Set<String> {
        let own = Set(([session.id] + [session.storedSessionId].compactMap { $0 }).filter { !$0.isEmpty })
        guard actingOnRuntimeOnScreen, dashboard == Self.dashboardPreferenceBucket(activeDashboardID),
              profile.caseInsensitiveCompare(activeProfile) == .orderedSame,
              sessionCatalogPhase == .loaded else { return own }
        // The same rows `idsKeptOnlyForTheDeletedChat` reads: an archived
        // row, or another profile's in All, can list the id too.
        let others = [sessions, cronSessions, archivedSessions, allProfilesCatalog.sessions].joined()
            .filter { $0.id != session.id && $0.durableKey != session.durableKey }
        return own.union(session.alternateIds.filter { id in
            !id.isEmpty && !others.contains { $0.id == id || $0.storedSessionId == id || $0.alternateIds.contains(id) }
        })
    }

    func encodedSessionID(_ sessionID: String) -> String {
        sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
    }

    /// A session PATCH (with `body`) or DELETE (`body` nil) carrying Hermes'
    /// mutation identity when the host has one (SessionMutationIdentity).
    /// A write that lost a race with another change gets one retry.
    @discardableResult
    func sendSessionMutation(
        _ sessionID: String,
        body: [String: Any]?,
        profile: String,
        host: String? = nil,
        explicitProfile: Bool = false,
        using request: @escaping (String, String, [String: Any]?) async throws -> [String: Any]
    ) async throws -> [String: Any] {
        // A Bot Chat always supplies its actual profile, including `default`.
        // The dashboard may have been launched for a named profile.
        let basePath = "/api/sessions/\(encodedSessionID(sessionID))"
        let scopedPath: (String) -> String = { path in
            explicitProfile ? DashboardPath.withExplicitProfile(path, profile: profile) : self.dashboardPath(path, profile: profile)
        }
        let path = scopedPath(basePath)
        let snapshotPath = scopedPath("\(basePath)/mutation-snapshot")
        let routeKey = "\(host ?? dashboardTicketBridge?.baseURL ?? "")|\(profile)"
        let attempt: () async throws -> [String: Any] = {
            var snapshot: [String: Any] = [:]
            if !self.hostsWithoutMutationSnapshot.contains(routeKey) {
                do {
                    snapshot = try await request(snapshotPath, "GET", nil)
                } catch DashboardTicketBridgeError.http(status: 404, detail: let detail)
                            where SessionMutationIdentity.isMissingRoute(detail) {
                    self.hostsWithoutMutationSnapshot.insert(routeKey)
                } catch {
                    // A failed read sends the bare write; a refusal retries.
                }
            }
            let identity = SessionMutationIdentity.fields(snapshot: snapshot)
            if var body {
                if let identity { body.merge(identity) { _, new in new } }
                if explicitProfile { body["profile"] = profile }
                return try await request(path, "PATCH", DashboardPath.bodyWithProfile(body, profile: profile))
            }
            let deletePath = identity.map { SessionMutationIdentity.path(path, adding: $0) } ?? path
            return try await request(deletePath, "DELETE", nil)
        }
        do {
            return try await attempt()
        } catch let error where SessionMutationIdentity.warrantsRetry(error) {
            hostsWithoutMutationSnapshot.remove(routeKey)
            return try await attempt()
        }
    }

    /// `sendSessionMutation` over the dashboard bridge.
    @discardableResult
    func sendSessionMutation(
        _ sessionID: String,
        body: [String: Any]?,
        profile: String,
        bridge: DashboardTicketBridge
    ) async throws -> [String: Any] {
        try await sendSessionMutation(sessionID, body: body, profile: profile, host: bridge.baseURL) { path, method, body in
            try await bridge.requestJSON(path: path, method: method, body: body)
        }
    }

    /// Clears a chat's explicit filing in a project after a folder move, so
    /// its project follows the folder again. Hermes 0.24 can file a chat in a
    /// project by id (`project_id`, set by Hermes Desktop), which wins over
    /// the folder: without this, Move to Project re-homed the folder and the
    /// chat stayed where it was. Only a chat the snapshot names as filed (`project_id` a
    /// string, `""` for one taken out of every project) is written, so an
    /// older Hermes, whose snapshot has no `project_id` or no snapshot route,
    /// gets no write. Any other failed read, and a refused write, throws: the
    /// move can't say it landed while the chat may still be filed elsewhere.
    func releaseProjectFiling(
        _ sessionID: String,
        profile: String,
        host: String? = nil,
        using request: @escaping (String, String, [String: Any]?) async throws -> [String: Any]
    ) async throws {
        let snapshotPath = dashboardPath("/api/sessions/\(encodedSessionID(sessionID))/mutation-snapshot", profile: profile)
        let snapshot: [String: Any]
        do {
            snapshot = try await request(snapshotPath, "GET", nil)
        } catch DashboardTicketBridgeError.http(status: 404, detail: let detail) where SessionMutationIdentity.isMissingRoute(detail) {
            return
        }
        guard snapshot["project_id"] is String else { return }
        try await sendSessionMutation(
            sessionID, body: ["project_membership": ["state": "auto"]], profile: profile, host: host, using: request
        )
    }

    /// `releaseProjectFiling` over the dashboard bridge.
    func releaseProjectFiling(_ sessionID: String, profile: String, bridge: DashboardTicketBridge) async throws {
        try await releaseProjectFiling(sessionID, profile: profile, host: bridge.baseURL) { path, method, body in
            try await bridge.requestJSON(path: path, method: method, body: body)
        }
    }

    /// Whether a delete or archive of `removed` takes `row` off the lists:
    /// any id the two share, unless they are different chats (their durable
    /// keys differ) that share only aliases each carries, which leaves
    /// `row`, as `owningSessionRow` leaves such an alias neither's (issue
    /// 3256). The same chat listed under two runtime ids goes whole.
    func isRemovedWith(_ row: SessionSummary, _ removed: SessionSummary) -> Bool {
        guard row.durableKey != removed.durableKey else { return true }
        let own = { (session: SessionSummary) in Set([session.id, session.storedSessionId].compactMap { $0 }.filter { !$0.isEmpty }) }
        let rowOwn = own(row), removedOwn = own(removed)
        return !rowOwn.isDisjoint(with: removedOwn.union(removed.alternateIds))
            || !removedOwn.isDisjoint(with: rowOwn.union(row.alternateIds))
    }

    /// The catalog row that is `sessionID`'s own chat: one whose id or
    /// stored id it is wins over one that only carries it among its
    /// aliases, and an alias two rows carry is neither's (issue 2602, as the
    /// saved list's restore does).
    func owningSessionRow(for sessionID: String) -> SessionSummary? {
        let rows = Array([sessions, cronSessions].joined())
        if let own = rows.first(where: { $0.id == sessionID || $0.storedSessionId == sessionID }) { return own }
        let borrowers = rows.filter { $0.alternateIds.contains(sessionID) }
        return borrowers.count == 1 ? borrowers.first : nil
    }

    /// The ids a followed copy of `sessionID`'s chat answers to and saves
    /// over: its own row's, less any alias another row owns or carries too
    /// (Hermes hands runtime ids from one chat to another), so a borrowed or
    /// shared id never redirects its events or its save (issue 2602).
    func followedSessionIDs(for sessionID: String) -> Set<String> {
        guard let row = owningSessionRow(for: sessionID) else { return [sessionID] }
        let others = sessionIDsOfOtherRows(than: row)
        return Set(row.nestingIDs.filter { !others.contains($0) }).union([sessionID])
    }

    /// The ids listed rows other than `row` answer to, its own id and
    /// stored id left out: none of them is `row`'s chat's (issue 2602).
    func sessionIDsOfOtherRows(than row: SessionSummary) -> Set<String> {
        Set([sessions, cronSessions].joined().filter { $0.id != row.id }
            .flatMap { [$0.id, $0.storedSessionId].compactMap { $0 } + $0.alternateIds })
            .subtracting([row.id, row.storedSessionId].compactMap { $0 })
    }

    /// An alias at least two listed rows carry, none as its own id or
    /// stored id: it is neither's chat (issue 2602).
    func isSharedAlias(_ sessionID: String) -> Bool {
        let rows = Array([sessions, cronSessions].joined())
        guard !rows.contains(where: { $0.id == sessionID || $0.storedSessionId == sessionID }) else { return false }
        return rows.filter { $0.alternateIds.contains(sessionID) }.count > 1
    }

    func knownSessionIDs(for sessionID: String) -> Set<String> {
        guard let session = [sessions, cronSessions].joined().first(where: {
            $0.id == sessionID || $0.alternateIds.contains(sessionID)
        }) else {
            return [sessionID]
        }
        return Set([session.id] + session.alternateIds)
    }

    /// Captures the complete selected conversation identity from the CURRENT
    /// catalog and scroll identity. Recovery callers MUST invoke this before
    /// replacing the catalog: the accepted alias set is positively
    /// established evidence, and the refreshed catalog that recovery is about
    /// to publish is allowed to have temporarily forgotten the runtime alias.
    /// Reconstructing the set from the already-replaced catalog would drop
    /// the alias for exactly the reconcile window that needs it.
    func captureConversationIdentity(
        for selectedID: String?,
        scopeProfile: String? = nil
    ) -> ConversationIdentity? {
        guard let selectedID, !selectedID.isEmpty else { return nil }
        var accepted = Set([selectedID])
        var durableSessionID: String?
        if let row = (sessions + cronSessions).first(where: { row in
            guard row.id == selectedID || row.alternateIds.contains(selectedID) else { return false }
            // A typed Bot open addresses the bot's own profile. The raw
            // dashboard catalog can contain the same runtime id, but its
            // durable identity is not evidence about this Bot Chat.
            guard let scopeProfile else { return true }
            guard let owner = row.profile else { return false }
            return profilesMatch(owner, scopeProfile)
        }) {
            accepted.formUnion([row.id] + row.alternateIds)
            // The row's stored id is the positively labeled durable identity;
            // a row without one is represented by its primary id.
            durableSessionID = row.storedSessionId ?? row.id
        } else if activeChatScrollSessionIdentity.contains(selectedID),
                  (scopeProfile == nil || activeChatScrollSessionIdentity.profile.map {
                      profilesMatch($0, scopeProfile ?? activeProfile)
                  } == true) {
            // Not in the catalog anymore, but the scroll identity still holds
            // positively confirmed aliases for it (mid-refresh windows).
            accepted.formUnion(activeChatScrollSessionIdentity.equivalentSessionIDs)
            // A canonical that DIFFERS from the selected id is positive
            // durable evidence (the row resolved the alias). A canonical that
            // EQUALS the selected id is self-referential (runtime-only
            // conversation) — treating it as durable would turn the first
            // labeled resume into a false contradiction, so leave durable
            // unset and let the response establish it.
            if let canonical = activeChatScrollSessionIdentity.canonicalSessionID,
               canonical != selectedID {
                durableSessionID = canonical
            }
        }
        // A reopened chat's runtime id is often in neither place, but the
        // resume that produced it recorded the stored id it belongs to.
        // Without it, recovery would resume the runtime id, which Hermes
        // stops recognizing once that runtime is reaped.
        // Index mappings are profile-owned. A Bot Chat must not inherit a
        // same-id dashboard mapping when its own profile has none yet.
        if durableSessionID == nil,
           let durable = conversationIdentityIndex.durableID(
               forRuntime: selectedID,
               profile: scopeProfile ?? activeProfile
           ),
           durable != selectedID {
            durableSessionID = durable
            accepted.insert(durable)
        }
        return ConversationIdentity(
            // Capture metadata for the conversation's owning workspace: a
            // canonical Bot Chat belongs to the bot's profile, not the
            // dashboard's. The admission gate never compares this field.
            profile: scopeProfile ?? activeProfile,
            durableSessionID: durableSessionID,
            runtimeSessionID: durableSessionID == selectedID ? nil : selectedID,
            acceptedSessionIDs: accepted
        )
    }

    func sessionMatchesActiveSession(_ session: SessionSummary) -> Bool {
        // Only a row of the dashboard whose chat is on screen: another
        // dashboard's chat can share its id.
        guard let activeSessionId, chatOnScreenIsInScope else { return false }
        return Set([session.id] + session.alternateIds).contains(activeSessionId)
    }

    func removeSessionFromLiveCatalog(_ session: SessionSummary) {
        sessions.removeAll { isRemovedWith($0, session) }
        // The Cron rows and the saved list are the dashboard on screen's:
        // another combined dashboard's chat, deleted or archived on its
        // own runtime, never takes a row of this one's under the same id.
        if actingOnRuntimeOnScreen { cronSessions.removeAll { isRemovedWith($0, session) } }
        // A row deleted or archived while the saved list still shows goes
        // from it too, not only once the live list lands without it.
        if actingOnRuntimeOnScreen, var saved = savedChatList {
            saved.list.sessions.removeAll { isRemovedWith($0, session) }
            saved.list.cronSessions.removeAll { isRemovedWith($0, session) }
            saved.keptPinnedRows?.removeAll { isRemovedWith($0, session) }
            if saved != savedChatList { savedChatList = saved }
        }
        // Every non-forced catalog load merges the profile cache back into
        // the published arrays and re-saves the union. A row left in the
        // cache therefore resurrects a deleted or archived conversation on
        // the next foreground or send, until a pull-to-refresh purges it.
        // By the lists' own rule: a cached chat sharing only an alias stays,
        // and one under the deleted chat's stored id goes.
        sessionCatalogCache.removeSessions { isRemovedWith($0, session) }
        // A call archive kept for the catalog that lists it is dropped: a
        // call archived on Hermes already, deleted or archived here, leaves
        // no trace in the live total that would make it read again. Kept
        // archives that don't list it (other profiles') stay.
        if actingOnRuntimeOnScreen {
            archivedCallsReads = archivedCallsReads.filter { _, read in
                !read.calls.contains { isRemovedWith($0, session) }
            }
        }
        publishWidgetSnapshot()
    }

    func clearActiveSessionIfNeeded(
        _ session: SessionSummary,
        replacement: ChatResumeConversationReplacement
    ) {
        guard sessionMatchesActiveSession(session) else { return }
        clearActiveConversation(replacement: replacement)
    }

    func clearActiveConversation(replacement: ChatResumeConversationReplacement) {
        let transitionGeneration = acceptChatResumeConversationReplacement(replacement)
        markChatViewportReplacement()
        setActiveSessionState(id: nil, title: AppLocalization.string("New conversation"))
        keepDelegateAgents(of: [])
        messages = []
        persistedTranscriptWindow = nil
        resetTranscriptLifecycleEvidence()
        clearStreamingText()
        shownChat.activeAssistantMessageId = nil
        resetReasoningTurn()
        turnState = .idle
        finishChatViewportTransition(generation: transitionGeneration)
    }

    /// The V2 Scheduled tab's read: the jobs it draws and their
    /// notifications. The cron-session history `refreshCronContent` also
    /// fills is the legacy drawer's Cron tab, which shows those rows; the
    /// V2 tab shows none, so it does not pay for a catalogue read on every
    /// switch to it.
    func refreshScheduledContent() async {
        async let jobsRefresh: Void = loadCronJobs()
        async let notificationsRefresh: Void = refreshCronNotifications()
        _ = await (jobsRefresh, notificationsRefresh)
    }

    /// The Cron tab presents two independent server-backed surfaces: the job
    /// definitions and the cron-session history. Refresh them together so a
    /// newly completed run is visible without visiting the Sessions tab first.
    ///
    /// Showing the tab reads only the newest page and the cron rows over the
    /// cached catalog; the older pages wait for the full history's own
    /// interval. Pull to refresh (`repairingCatalog`) still replaces the
    /// whole catalog, as Chats' pull does (issue 1962).
    func refreshCronContent(repairingCatalog: Bool = false) async {
        async let sessionRefresh: Void = repairingCatalog
            ? refreshSessionCatalog()
            : refreshNewestSessionCatalogPage()
        async let jobsRefresh: Void = loadCronJobs()
        async let notificationsRefresh: Void = refreshCronNotifications()
        _ = await (sessionRefresh, jobsRefresh, notificationsRefresh)
    }
}
