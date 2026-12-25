//
//  AppState+WorkBeside.swift
//  Conduit
//
//  A workstream's chat in its Bot Chat's Work panel (issue 3771, mockup A of
//  issue 3593; Eric 2026-12-02). Where the Work panel sits beside the Bot
//  Chat (a Duo half open as a book, an iPad or a Mac with the room), a
//  workstream tapped in it opens in the panel's place, live, with Back to
//  the list: the Bot Chat stays where it was, and stays the chat written
//  to. The workstream is followed as the pane beside a chat follows its
//  chat (AppState+BesideChat.swift): resumed here, so Hermes streams its
//  turns to this connection, kept with no reply running, and drawn by the
//  pane's own view with its plain message box. Open Chat takes it to the
//  chat's own column, as a tap did before.
//
//  While it resumes, the panel draws the workstream's saved copy (read
//  ahead, or kept from the last open), as Studio's Room draws its film
//  chat's, and the rows Hermes sends become its copy.
//

import Foundation

/// The workstream shown in the Work panel, by the ids its chat answers to.
struct WorkBesideChat: Equatable {
    var ids: Set<String>
    /// Another combined dashboard's workstream; nil for the dashboard on
    /// screen's.
    let owner: FarChatOwner?
    /// The bot whose Work panel shows it.
    let botProfile: String
    let item: BotWorkItem
    /// The Work panel's dashboard, as the row opened it.
    let farDashboardID: UUID?
    /// Its chat is still being resumed: the panel says so.
    var isOpening: Bool
    /// Each opening its own: Back and a reopen of the same workstream
    /// before the first resume answers leave that answer out.
    let openingID = UUID()
}

/// The saved copy the Work panel draws while the workstream it's for opens:
/// drawn only, it isn't followed and takes no message and no tap.
struct WorkBesideSavedCopy {
    /// `WorkBesideChat.openingID`.
    let openingID: UUID
    let chat: BackgroundChat
}

extension AppState {
    /// What the Work panel draws while its workstream's chat resumes, when
    /// the phone has a copy of it.
    var workBesideStandIn: BackgroundChat? {
        guard let workBeside, workBeside.isOpening, workBesideSaved?.openingID == workBeside.openingID else { return nil }
        return workBesideSaved?.chat
    }

    /// The followed chat the Work panel draws; nil while it opens, or with
    /// none.
    var workBesideChat: BackgroundChat? {
        guard let workBeside, !workBeside.isOpening else { return nil }
        let ownerDashboard = workBeside.owner?.dashboardID ?? dashboardIDOnScreen
        let ownerProfile = workBeside.owner?.profile ?? runtimeOnScreen.activeProfile
        return backgroundChats.first {
            $0.dashboardID == ownerDashboard && $0.profile == ownerProfile
                && !$0.sessionIDs.isDisjoint(with: workBeside.ids)
        }
    }

    /// Whether `ids` on `(dashboardID, profile)` is the Work panel's
    /// workstream.
    func isWorkBesideChat(dashboardID: UUID?, profile: String, answering ids: Set<String>) -> Bool {
        guard let workBeside, !workBeside.ids.isDisjoint(with: ids) else { return false }
        let ownerDashboard = workBeside.owner?.dashboardID ?? dashboardIDOnScreen
        let ownerProfile = workBeside.owner?.profile ?? runtimeOnScreen.activeProfile
        return dashboardID == ownerDashboard && profile == ownerProfile
    }

    /// Opens a workstream in the Work panel beside its Bot Chat. Where it
    /// can't be followed there (its bot isn't the profile its dashboard is
    /// on here, a far dashboard not connected), it opens as a tap opened it
    /// before, in the chat's own column.
    func openWorkstreamBeside(_ item: BotWorkItem, profile: String, in dashboardID: UUID? = nil) {
        guard !item.sessionID.isEmpty else { return }
        if workBeside?.item.sessionID == item.sessionID, workBeside?.botProfile == profile,
           workBeside?.farDashboardID == dashboardID { return }
        let target = dashboardID ?? (activeDashboardID != dashboardIDOnScreen ? activeDashboardID : nil)
        let runtime: DashboardRuntime
        let owner: FarChatOwner?
        if let target, target != dashboardIDOnScreen {
            guard let kept = keptRuntime(target, on: profile) else {
                openWorkstream(item, profile: profile, in: dashboardID)
                return
            }
            runtime = kept
            owner = FarChatOwner(dashboardID: target, profile: profile)
        } else {
            guard isConnected, runtimeOnScreen.activeProfile == profile else {
                openWorkstream(item, profile: profile, in: dashboardID)
                return
            }
            runtime = runtimeOnScreen
            owner = nil
        }
        closeWorkBeside()
        let ownerDashboard = owner?.dashboardID ?? dashboardIDOnScreen
        // Already followed (a reply of its own still running when it was
        // left): the copy is shown as it is.
        if let followed = backgroundChats.first(where: {
            $0.dashboardID == ownerDashboard && $0.profile == profile && $0.answers(to: item.sessionID)
        }) {
            workBeside = WorkBesideChat(ids: followed.sessionIDs, owner: owner, botProfile: profile,
                                        item: item, farDashboardID: dashboardID, isOpening: false)
            besideChatLive.moved(keeping: backgroundChats)
            return
        }
        let opening = WorkBesideChat(ids: [item.sessionID], owner: owner, botProfile: profile,
                                     item: item, farDashboardID: dashboardID, isOpening: true)
        workBeside = opening
        if let ownerDashboard { showSavedWorkBesideCopy(opening, dashboardID: ownerDashboard, profile: profile) }
        Task { @MainActor [weak self] in
            await self?.followWorkBeside(opening, on: runtime)
        }
    }

    /// Reads the workstream's saved copy for `opening`, which the panel
    /// draws until Hermes sends the chat.
    private func showSavedWorkBesideCopy(_ opening: WorkBesideChat, dashboardID: UUID, profile: String) {
        let wipes = savedChatWipeCount(of: dashboardID)
        offlineChatCache.readTranscript(opening.item.sessionID, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            guard let self, self.workBeside == opening,
                  self.savedChatWipeCount(of: dashboardID) == wipes,
                  let saved, !saved.messages.isEmpty else { return }
            let state = ChatState()
            state.messages = saved.messages.map(\.chatMessage)
            self.workBesideSaved = WorkBesideSavedCopy(openingID: opening.openingID, chat: BackgroundChat(
                sessionIDs: [opening.item.sessionID],
                durableSessionID: saved.sessionID,
                title: opening.item.shownTitle,
                dashboardID: dashboardID,
                profile: profile,
                isBotChat: false,
                state: state
            ))
        }
    }

    /// Delete Saved Chats, or a dashboard's saved chats wiped
    /// (`dashboardID`, every one's when nil): the copy the panel draws while
    /// its workstream opens goes with them.
    func forgetWorkBesideSavedCopy(dashboardID: UUID?) {
        guard let saved = workBesideSaved, dashboardID == nil || saved.chat.dashboardID == dashboardID else { return }
        workBesideSaved = nil
    }

    /// Resumes the workstream's chat on its runtime and follows it as the
    /// Work panel's, as a chat window reopens its chat
    /// (`reopenChatWindow`). A failure goes back to the list and says so.
    private func followWorkBeside(_ opening: WorkBesideChat, on runtime: DashboardRuntime) async {
        guard let chatDashboard = opening.owner?.dashboardID ?? dashboardIDOnScreen else {
            if workBeside == opening { workBeside = nil }
            return
        }
        let wipes = savedChatWipeCount(of: chatDashboard)
        do {
            try await resumeAndFollow(
                opening.item.sessionID,
                title: opening.item.shownTitle,
                dashboardID: chatDashboard,
                profile: opening.owner?.profile ?? runtimeOnScreen.activeProfile,
                botProfile: opening.botProfile,
                on: runtime,
                // Back, another workstream, or a switch while it resumed.
                stillWanted: { [weak self] in self?.workBeside == opening }
            ) { [weak self] ids in
                var shown = opening
                shown.ids = ids
                shown.isOpening = false
                self?.workBeside = shown
            }
            // Its rows become its saved copy, which the next open draws at
            // once. A reply still running saves as it ends, as any followed
            // chat's does, and a wipe while it resumed is not undone.
            if workBeside?.openingID == opening.openingID, let chat = workBesideChat, !chat.isRunning,
               savedChatWipeCount(of: chatDashboard) == wipes {
                saveWorkBesideCopy(chat, listedAs: opening.item.sessionID)
            }
        } catch {
            guard workBeside == opening else { return }
            workBeside = nil
            showChatOpenFailure(AppLocalization.string("Couldn't open that chat. Try again."))
        }
    }

    /// Saves the panel's workstream as its copy, unless the one on the phone
    /// is longer than what Hermes sent (a long chat's newest page): that one
    /// stays, as Studio's Room keeps its own. Asked of the store, since the
    /// panel's own read of it can come in after Hermes answers.
    private func saveWorkBesideCopy(_ chat: BackgroundChat, listedAs sessionID: String) {
        let removals = offlineChatCache.removals
        offlineChatCache.readTranscript(sessionID, dashboardID: chat.dashboardID, profile: chat.profile) { [weak self] saved in
            guard let self, self.offlineChatCache.removals == removals, !chat.isRunning,
                  OfflineChatCacheStore.keptRows(of: chat.rows).count >= saved?.messages.count ?? 0 else { return }
            self.saveBackgroundChatCopy(chat)
        }
    }

    /// Resumes `target` on `runtime` and follows it as a panel's copy (the
    /// Work panel's workstream, the film chat in Studio's Room): `adopt`
    /// names the panel's ids before the copy joins the followed chats, so
    /// it's kept as one on show. Nothing is followed once `stillWanted`
    /// says the panel moved on while it resumed. Throws the resume's
    /// failure.
    func resumeAndFollow(
        _ target: String,
        title: String,
        dashboardID chatDashboard: UUID,
        profile chatProfile: String,
        botProfile profile: String,
        on runtime: DashboardRuntime,
        stillWanted: () -> Bool,
        adopt: (Set<String>) -> Void
    ) async throws {
        let resumed: SessionResumeResult = try await actAcrossAwaits(onRuntime: runtime) { () async throws -> SessionResumeResult in
            guard let client else { throw CancellationError() }
            return try await resumeFollowedChat(target, using: client, profile: profile)
        }
        guard stillWanted() else { return }
        let stored = resumed.storedSessionId ?? target
        runtime.conversationIdentityIndex.recordAuthoritative(
            runtimeID: resumed.sessionId,
            durableID: stored,
            profile: profile,
            source: .resume
        )
        let ids: Set<String> = [target, resumed.sessionId, stored]
        let state = followedChatState(from: resumed)
        let chat = BackgroundChat(
            sessionIDs: ids,
            durableSessionID: stored,
            title: title,
            dashboardID: chatDashboard,
            profile: chatProfile,
            runsIn: profile,
            isBotChat: false,
            state: state
        )
        adopt(ids)
        backgroundChats = BackgroundChat.adding(chat, to: currentBackgroundChats(), keeping: keptChatIDs)
        besideChatLive.moved(keeping: backgroundChats)
        await rereadFollowedTurn(resumed, seeded: state, on: runtime, profile: profile)
    }

    /// Back to the Work list: its chat is let go unless a reply still runs
    /// in it, as any chat left mid-reply.
    func closeWorkBeside() {
        guard let shown = workBeside else { return }
        workBeside = nil
        letGoOfIdleFollowedChat(
            answering: shown.ids,
            dashboardID: shown.owner?.dashboardID ?? dashboardIDOnScreen,
            profile: shown.owner?.profile ?? runtimeOnScreen.activeProfile
        )
    }

    /// Open Chat: the workstream in the chat's own column, with its cards,
    /// approvals and the full composer, as a tap opened it before.
    func openWorkBesideInMainColumn() {
        guard let shown = workBeside else { return }
        closeWorkBeside()
        openWorkstream(shown.item, profile: shown.botProfile, in: shown.farDashboardID)
    }

    /// The Work panel's workstream as its bot's work list has it now; the
    /// one it opened as when the list no longer has it.
    func workBesideItem(in work: BotWorkStore) -> BotWorkItem? {
        guard let shown = workBeside else { return nil }
        return workBesideListed(in: work) ?? shown.item
    }

    /// The Work panel's workstream in its bot's work list now, if it's there.
    private func workBesideListed(in work: BotWorkStore) -> BotWorkItem? {
        guard let shown = workBeside else { return nil }
        return work.snapshot(shown.botProfile)?.items.first { $0.sessionID == shown.item.sessionID }
    }

    /// Whether the Work panel's workstream waits on the user, as its bot's
    /// work list has it now: one the list no longer has (resolved, answered
    /// elsewhere) waits on nothing.
    func workBesideWaitsOnUser(in work: BotWorkStore) -> Bool {
        workBesideListed(in: work)?.needsYou ?? false
    }

    /// A followed copy's resume (the Work panel's workstream, a chat window
    /// reopened at launch): its rows come in the answer, since the copy runs
    /// none of the open chat's REST hydration (the simulator, 2026-12-02).
    /// Past `sessions.max_resume_messages` Hermes refuses that (4130), yet
    /// resumes the chat compact, as the open chat's resume does (issue
    /// 2025): the copy then shows the newest page of its history, or none
    /// where there's no history source, and its new turns stream in either
    /// way. A history read that failed for now keeps the refusal: the Work
    /// panel says it couldn't open, and a window stays kept for next launch
    /// (`isPassingReopenFailure`), rather than either showing the chat as
    /// empty.
    func resumeFollowedChat(_ target: String, using client: HermesClient, profile: String) async throws -> SessionResumeResult {
        let scope = Self.followedChatScope(profile, on: client)
        do {
            return try await openChatResumeSession(target, using: client, compact: false, profile: scope)
        } catch let refusal as RpcError where HermesClient.isResumeTooLongError(refusal) {
            let compact = try await openChatResumeSession(target, using: client, compact: true, profile: scope)
            let history = await persistedTranscriptOutcome(sessionId: target, profile: profile, using: dashboardTicketBridge)
            if case .unavailable = history { return compact }
            // The page may answer by the stored id, which the catalog may
            // not list for a workstream it hides.
            guard case .hydrated(let persisted) = history,
                  transcriptMatchesSession(persisted, requestedSessionId: target, resumedSessionId: compact.sessionId)
                    || compact.storedSessionId.map({
                        transcriptMatchesSession(persisted, requestedSessionId: target, resumedSessionId: $0)
                    }) == true
            else { throw refusal }
            return SessionResumeResult(
                sessionId: compact.sessionId,
                storedSessionId: compact.storedSessionId,
                messages: persisted.messages,
                snapshot: compact.snapshot
            )
        }
    }

    /// The profile a followed chat's own requests name. "default" goes
    /// unnamed only on a client that is on it: any other would send the
    /// request to its own profile instead.
    static func followedChatScope(_ profile: String, on client: HermesClient) -> String? {
        profile == "default" && (client.profile ?? "default") == "default" ? nil : profile
    }

    /// A copy seeded running from its resume reads its turn again once it's
    /// followed: an end (`messageComplete`, `sessionBusy(false)`) that came
    /// while it resumed, or while the compact fallback read its history,
    /// found no followed chat and was dropped, which left it Working until
    /// it was opened again (issue 3811). A Hermes that can't say keeps the
    /// seeded state, as before.
    func rereadFollowedTurn(
        _ resumed: SessionResumeResult,
        seeded state: ChatState,
        on runtime: DashboardRuntime,
        profile: String
    ) async {
        guard state.turnState.isRunning else { return }
        let running: Bool? = try? await actAcrossAwaits(onRuntime: runtime) { () async throws -> Bool? in
            guard let client else { return nil }
            let scope = Self.followedChatScope(profile, on: client)
            return try await client.sessionRunning(resumed.sessionId, profile: scope)
        }
        guard running == false, state.turnState.isRunning else { return }
        let ended = StreamEvent.sessionInfo(
            sessionId: resumed.sessionId,
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )
        act(onRuntime: runtime) { _ = applyBackgroundChatEvent(ended) }
    }

    /// A followed copy's own state from its resume: its rows, its turn, and
    /// the words of a reply still being written, so its next deltas carry
    /// on from them as the open chat's do (reconcile's live projection).
    func followedChatState(from resumed: SessionResumeResult) -> ChatState {
        let state = ChatState()
        state.messages = resumed.messages
        // An omitted running state with a live projection is a reply still
        // being written, as the open chat reads it; an explicit false is idle.
        let live = resumed.snapshot.hasLiveProjection
        state.turnState = resumed.snapshot.running == true || (resumed.snapshot.running == nil && live) ? .running : .idle
        if live {
            state.streamingBuffer = Self.unpersistedInflightAssistantText(
                resumed.snapshot.inflightAssistantText, after: resumed.messages)
        }
        // Its own context and model, for its composer's ring.
        state.followedRuntime = followedRuntime(RuntimeState(), applying: resumed.snapshot)
        // Its queue from the same resume, for the pane's dock.
        if let queued = resumed.snapshot.queuedPrompts {
            state.authorityQueue.apply(queued, for: resumed.sessionId)
        }
        return state
    }
}
