//
//  AppState+StreamEvents.swift
//  Conduit
//
//  Applying a turn's stream events: status updates, server compaction
//  claims, buffering while reconciling, and each event's effect on the
//  open chat. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Stream event handling

    /// `turnGeneration`: the execution generation the event names, when
    /// the server numbers turns.
    /// `turnFailure`: error-card facts riding on a failed `message.complete`.
    /// `admissionID`: the session authority's admission the event's turn
    /// ran from, when it names one.
    func handleStreamEvent(
        _ event: StreamEvent,
        turnGeneration: Int? = nil,
        turnFailure: TurnFailure? = nil,
        admissionID: String? = nil
    ) {
        // A step summary's answer is never a /btw reply, in any chat.
        if takeStepSummaryAnswer(event) { return }
        // A /btw or /background answer for a chat that left the screen is saved for it.
        if keepLeftChatSideAgentAnswer(event) { return }
        // Voice background jobs are not the active conversation, so they
        // observe every event before the active-session filter below.
        voiceBackgroundJobSupervisor.observe(event, turnFailure: turnFailure, admissionID: admissionID)
        // A Local Live call's reply streams back to the speech server.
        if isLocalLiveActive { localLiveTurns.observe(event) }
        // Nothing in the chat ended, and its queue comes with `session.info`.
        if case .queuedMessageWithdrawn = event { return }
        if case .jobPromptClosed = event { return }
        if case .jobDenialPending = event { return }
        notePresentedCardEvent(event)
        if case .sessionTitle(let runtimeSessionId, let storedSessionId, let title) = event {
            let taskKey = Self.secondaryTitleRecoveryTaskKey(
                profile: activeProfile,
                sessionID: runtimeSessionId
            )
            sessionTitleRecoveryTracker.cancel(taskKey)
            applyRecoveredSessionTitle(
                title,
                sessionIDs: [runtimeSessionId, storedSessionId]
            )
            return
        }
        // Compaction lifecycle edges are session-scoped bookkeeping, not
        // transcript projection: they must run for background conversations
        // too (clearing state, driving the active conversation's refresh)
        // and are never buffered into a reconcile.
        if case .statusUpdate(let sessionId, let kind, let text) = event {
            applyStatusUpdate(sessionId: sessionId, kind: kind, text: text)
            return
        }
        // Signals that another client or process changed a chat: they ask
        // for reads (ChatSync.swift), and never touch the transcript.
        switch event {
        case .sessionsChanged:
            noteCatalogChanged()
            return
        case .userMessage(let sessionId, let rowId, let text, _):
            noteUserMessageInBesideChat(sessionId: sessionId, rowId: rowId, text: text)
            noteUserMessageElsewhere(sessionId: sessionId, rowId: rowId, text: text)
            return
        case .sessionControl(let sessionId, let snapshot):
            applySessionControl(snapshot, for: sessionId)
            return
        case .notice(let sessionId, let notice):
            applyHermesNotice(notice, sessionId: sessionId)
            return
        case .noticeClear(let sessionId, let key, let everyChat):
            clearHermesNotice(key: key, sessionId: sessionId, everyChat: everyChat)
            return
        default:
            break
        }
        releaseServerCompactionClaimOnAgentOutput(event)
        // A rebound id Hermes has since bound to another chat leaves the
        // open first, so the chat it went to can't take it with it.
        dropReboundIDIfMovedOn(sessionID(for: event))
        // Carry one immutable failure value on `.messageComplete` before
        // either projection runs so a followed chat reopened on screen
        // supplies the same failure to both the followed copy and the screen
        // (or reconciliation buffer).
        let resolvedTurnFailure: TurnFailure?
        if case .messageComplete = event {
            resolvedTurnFailure = turnFailure
        } else {
            resolvedTurnFailure = nil
        }
        // Route matching conduit_show updates to a floated live card before
        // background-chat consumption or reconciliation buffering so chats
        // left mid-reply, idle chats, and far chats keep updating live (#4702).
        observeFloatingLiveCardStreamEvent(event)
        // A chat left mid-reply follows the rest of it (stage 2).
        if applyBackgroundChatEvent(event, turnFailure: resolvedTurnFailure) { return }
        if bufferIfReconciling(event, turnGeneration: turnGeneration, turnFailure: resolvedTurnFailure) { return }
        applyNumberedStreamEvent(event, turnGeneration: turnGeneration, turnFailure: resolvedTurnFailure)
    }

    /// Applies an event with the turn it named, live or replayed after a
    /// resume, so Voice tells the turns apart the same way (`takeVoiceEventAfterCancel`).
    func applyNumberedStreamEvent(
        _ event: StreamEvent,
        turnGeneration: Int?,
        turnFailure: TurnFailure? = nil,
        authoritativeYolo: Bool? = nil,
        authoritativeApprovalsMode: String? = nil
    ) {
        handledStreamEventGeneration = turnGeneration
        defer { handledStreamEventGeneration = nil }
        applyStreamEvent(
            event,
            turnFailure: turnFailure,
            authoritativeYolo: authoritativeYolo,
            authoritativeApprovalsMode: authoritativeApprovalsMode
        )
    }

    /// Gateway compression lifecycle edges (`status.update`):
    /// - `compacting` — server-side compaction active for that conversation.
    /// - `compacted` — terminal edge: the persisted history was rewritten.
    /// Unrelated kinds are ignored; they never masquerade as compaction.
    private func applyStatusUpdate(sessionId: String, kind: StatusUpdateKind, text: String?) {
        // `text` is display-only upstream; Conduit's compression affordance
        // is driven by the kind, not by gateway copy.
        switch kind {
        case .compacting:
            // Upstream re-tags every `lifecycle` line mentioning compression
            // as `compacting`, including one-shot diagnostics (compression
            // feasibility notices, "Session compressed N times") replayed at
            // the start of a turn. Those are warnings, not a running
            // compaction, and no `compacted` edge ever follows them.
            if Self.isCompressionDiagnosticStatus(text) { return }
            establishServerCompactionClaim(
                sessionId: sessionId,
                generation: terminalServerCompactionGeneration(for: sessionId)
            )
        case .compacted:
            // Equivalence-aware: a terminal edge addressed to any runtime
            // alias of the conversation clears its server-side claim.
            clearServerCompactionClaim(sessionId: sessionId)
            applyCompactionCompleted(sessionId: sessionId)
            // The ring shows the window the compaction left.
            if composerSessionIDsAreEquivalent(sessionId, activeSessionId) {
                Task { await refreshContextUsage() }
            }
        case .other(let raw):
            // Hermes moved the running turn to its fallback route: the
            // chip shows the model now serving the reply, not the one the
            // turn began on (issue 4432). Hermes' own copy stays unread.
            if raw == Self.fallbackStatusKind { refreshRouteAfterFallback(sessionId: sessionId) }
        }
    }

    /// `status.update`'s kind as Hermes switches a turn to a fallback model.
    static let fallbackStatusKind = "fallback"

    /// Reads the chat's runtime once Hermes reports a fallback, and the chat
    /// on screen takes its model and provider: only while it is still the
    /// same chat, on the same connection and dashboard, so a late answer
    /// never repaints another chat. The next turn's own `session.info`
    /// shows the main route again once Hermes restores it.
    func refreshRouteAfterFallback(sessionId: String) {
        guard composerSessionIDsAreEquivalent(sessionId, activeSessionId) else {
            if let chat = keptChat(answering: sessionId) { refreshKeptChatRouteAfterFallback(chat, sessionId: sessionId) }
            return
        }
        guard let client, isConnected else { return }
        let profile = conversationIdentityProfile
        let dashboard = activeDashboardID
        // A route that changed while the read was out (a model pick, a
        // newer session.info) is newer than this answer: it stands.
        let routeAsked = (runtime.model, runtime.provider)
        let read = chatRouteRead ?? { client, id, profile in try await client.sessionRuntimeSnapshot(id, profile: profile) }
        Task { @MainActor [weak self] in
            guard let snapshot = try? await read(client, sessionId, profile),
                  let self, client === self.client, self.isConnected, self.activeDashboardID == dashboard,
                  self.composerSessionIDsAreEquivalent(sessionId, self.activeSessionId),
                  self.runtime.model == routeAsked.0, self.runtime.provider == routeAsked.1 else { return }
            var next = self.runtime
            if let model = snapshot.model { next.model = model }
            if let provider = snapshot.provider { next.provider = provider }
            self.setRuntime(next)
        }
    }

    /// The same for a kept chat (the pane, a chat window, the Work panel's): its chip reads
    /// the chat's followed runtime, which takes the route read through its
    /// own dashboard, while that route is still the one the read was asked
    /// over.
    func refreshKeptChatRouteAfterFallback(_ chat: BackgroundChat, sessionId: String) {
        guard let runtime = keptChatRuntime(for: chat) else { return }
        let routeAsked = (chat.state.followedRuntime.model, chat.state.followedRuntime.provider)
        let read = chatRouteRead ?? { client, id, profile in try await client.sessionRuntimeSnapshot(id, profile: profile) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.actAcrossAwaits(onRuntime: runtime) {
                guard self.isConnected, let client = self.client,
                      let snapshot = try? await read(client, sessionId, chat.profile),
                      self.client === client, self.isKeptChat(chat),
                      chat.state.followedRuntime.model == routeAsked.0,
                      chat.state.followedRuntime.provider == routeAsked.1 else { return }
                self.act(on: chat) { self.applyFollowedRuntime(snapshot) }
                self.besideChatLive.moved(chat)
            }
        }
    }

    /// Upstream one-shot compression diagnostics are warnings (`⚠`, possibly
    /// after the agent's log prefix, e.g. "Session compressed N times") or
    /// info notices (`ℹ`, the Codex auto-raise notice). Real compaction
    /// progress lines lead with `🗜️`, `📦` or `💤` and never carry either.
    static func isCompressionDiagnosticStatus(_ text: String?) -> Bool {
        guard let body = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        // Compare scalars, not Characters: "⚠️" (with VS16) is a different
        // grapheme from a bare "⚠", so String.contains would miss it.
        return body.unicodeScalars.contains("\u{26A0}") || body.unicodeScalars.first == "\u{2139}"
    }

    /// Compaction runs synchronously inside the agent loop, and a manual
    /// compression still running on the host holds the session's
    /// compression lock, so the agent producing output for a conversation
    /// proves its compaction (if any) is over. A `compacting` edge that never
    /// gets its `compacted` partner (a misclassified status line, a skipped
    /// idle pass) must not keep "Compressing…" up while the reply streams.
    private func releaseServerCompactionClaimOnAgentOutput(_ event: StreamEvent) {
        let sessionId: String
        switch event {
        case .messageStart(let id):
            sessionId = id
        case .messageDelta(let id, _), .reasoningDelta(let id, _), .messageInterim(let id, _, _):
            sessionId = id
        case .messageComplete(let id, _, _, _, _):
            sessionId = id
        case .toolStart(let id, _, _, _, _):
            sessionId = id
        default:
            return
        }
        guard !sessionId.isEmpty,
              serverCompactingSessionIDs.contains(where: { composerSessionIDsAreEquivalent($0, sessionId) })
        else { return }
        // Not terminal: the generation stays, so this is no compaction
        // completion signal for any pending-continuation bookkeeping.
        dropServerCompactionClaims(equivalentTo: sessionId)
    }

    /// Removes the live claim, its expiry tasks and its spinner entry for
    /// every runtime alias of `sessionId`.
    private func dropServerCompactionClaims(equivalentTo sessionId: String) {
        for (taskKey, task) in serverCompactionClaimExpiryTasks
        where composerSessionIDsAreEquivalent(taskKey, sessionId) {
            task.cancel()
            serverCompactionClaimExpiryTasks.removeValue(forKey: taskKey)
        }
        let cleared = serverCompactingSessionIDs.filter {
            composerSessionIDsAreEquivalent($0, sessionId)
        }
        if !cleared.isEmpty { serverCompactingSessionIDs.subtract(cleared) }
        serverCompactionClaims = serverCompactionClaims.filter {
            !composerSessionIDsAreEquivalent($0.key, sessionId)
        }
    }

    /// The storage key for a conversation's compaction generation: the
    /// positively confirmed durable identity when the index knows one, else
    /// the canonical catalog id. Keying by durable identity makes
    /// alias-addressed terminal edges and pending continuations share one
    /// counter across runtime rebinds.
    func serverCompactionGenerationKey(for sessionId: String) -> String {
        // A bot chat's runtime->durable mapping is indexed under the BOT
        // profile; ordinary sessions keep the dashboard lookup. Try the
        // conversation's own scope first, then the dashboard scope as a
        // fallback so a pre-existing mapping is never orphaned.
        let scopeProfile = persistedTailProfile(for: sessionId)
        if let durable = conversationIdentityIndex.durableID(
            forRuntime: sessionId,
            profile: scopeProfile
        ) {
            return durable
        }
        if let durable = conversationIdentityIndex.durableID(
            forRuntime: sessionId,
            profile: activeProfile
        ) {
            return durable
        }
        return canonicalSessionID(for: sessionId) ?? sessionId
    }

    /// The conversation's terminal-compaction generation: the value stored
    /// under its durable-generation key.
    func terminalServerCompactionGeneration(for sessionId: String) -> Int {
        serverCompactionTerminalGenerations[serverCompactionGenerationKey(for: sessionId)] ?? 0
    }

    /// A terminal compaction signal (the gateway's `compacted` edge, or an
    /// authoritative terminal `session.compress` result) ends any server-side
    /// claim for the conversation and bumps its terminal generation so a
    /// stale `pending` continuation cannot resurrect the claim.
    func clearServerCompactionClaim(sessionId: String) {
        let key = serverCompactionGenerationKey(for: sessionId)
        serverCompactionTerminalGenerations[key, default: 0] += 1
        // Every equivalent alias, not just the addressed id — a re-homed
        // runtime's expiry task is inert after this.
        dropServerCompactionClaims(equivalentTo: sessionId)
    }

    /// Establishes (or refreshes) the server-side claim for `sessionId`.
    /// Callers decide freshness: a `pending` continuation only reaches here
    /// when no terminal edge landed during its RPC await. `lifetime` bounds
    /// the claim (see `expireServerCompactionClaim`); production always uses
    /// the compression budget, tests shrink it to observe the expiry.
    func establishServerCompactionClaim(
        sessionId: String,
        generation: Int,
        lifetime: TimeInterval = HermesClient.sessionCompressTimeout
    ) {
        if !serverCompactingSessionIDs.contains(where: {
            composerSessionIDsAreEquivalent($0, sessionId)
        }) {
            serverCompactingSessionIDs.insert(sessionId)
        }
        serverCompactionClaims[sessionId] = ServerCompactionClaim(
            generation: generation,
            expiresAt: Date().addingTimeInterval(lifetime)
        )
        // Replace any prior expiry task for this conversation so repeated
        // compactions never accumulate sleeping tasks.
        serverCompactionClaimExpiryTasks[sessionId]?.cancel()
        let expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard let self, !Task.isCancelled else { return }
            self.expireServerCompactionClaim(sessionId: sessionId, generation: generation)
        }
        serverCompactionClaimExpiryTasks[sessionId] = expiryTask
    }

    /// Bounded expiry for a lost terminal edge: a claim that reaches the end
    /// of one full compression budget without a `compacted` edge (or a newer
    /// terminal result) is dropped — the gateway either lost the edge or the
    /// session, and neither may keep "Compressing…" alive for the whole
    /// connection. Session-scoped: only the claim whose generation still
    /// matches is removed, so unrelated conversations are never touched, and
    /// genuinely active local RPC claims (`compressingSessionIDs`) are never
    /// affected — they are bounded by their own request timeout.
    private func expireServerCompactionClaim(sessionId: String, generation: Int) {
        guard let claim = serverCompactionClaims[sessionId],
              claim.generation == generation,
              claim.expiresAt <= Date() else { return }
        serverCompactionClaims.removeValue(forKey: sessionId)
        serverCompactionClaimExpiryTasks.removeValue(forKey: sessionId)
        // Keep the spinner only while a newer equivalent claim (established
        // under another runtime alias) is still live.
        let equivalentStillClaimed = serverCompactionClaims.contains {
            composerSessionIDsAreEquivalent($0.key, sessionId)
        }
        if !equivalentStillClaimed {
            let stale = serverCompactingSessionIDs.filter {
                composerSessionIDsAreEquivalent($0, sessionId)
            }
            serverCompactingSessionIDs.subtract(stale)
        }
    }

    /// The `compacted` edge means the gateway just rewrote that
    /// conversation's persisted history — the same server-side rewrite PR
    /// #168's adoption path guards against, minus the local RPC. Upstream
    /// Desktop drives a transcript refresh here because a manual `/compress`
    /// may have returned `pending`: with no normal turn-end event, nothing
    /// else would surface the summarized transcript.
    private func applyCompactionCompleted(sessionId: String) {
        // Only the affected conversation's invariants die with the rewrite.
        // A background conversation's next open/resume hydrates
        // authoritatively.
        guard composerSessionIDsAreEquivalent(sessionId, activeSessionId) else { return }
        invalidatePersistedHistoryInvariants()
        // A live turn owns the transcript: never replace it underneath the
        // turn. Freshness-stale routes the post-turn authoritative path here.
        if turnState == .running || shownChat.locallyOwnedInFlightTurn != nil {
            transcriptFreshnessIsStale = true
            // Fence: a reconcile that fetched pre-compaction rows must not
            // commit them underneath the live turn after this rewrite.
            invalidateReconciliation()
            return
        }
        // Idle: drive the authoritative transcript reconciliation now — the
        // user sees the compressed transcript without leaving the session.
        Task { [weak self] in
            await self?.syncSession()
        }
    }

    /// A resume that fails drops what it buffered, and streamed text comes
    /// back with the next resume. A decision prompt does not: Hermes
    /// announces an approval, clarify or input request once and then waits,
    /// so dropping it leaves the chat without the card Hermes is waiting
    /// on. Replay those (and their withdrawals, in order) while the
    /// reconciliation's accepted ids still route them to this chat.
    func replayBufferedDecisionPrompts(for token: UUID) {
        guard let reconciliation, reconciliation.token == token else { return }
        for event in reconciliation.bufferedEvents {
            // One routed by an id the reconcile no longer takes (a rebound
            // id Hermes gave another chat, say) stays out; a connection
            // event names no chat.
            let id = sessionID(for: event)
            guard id.isEmpty || reconciliation.accepts(id) else { continue }
            switch event {
            case .approval, .approvalWithdrawn, .clarify, .clarifyExpire,
                    .inputPrompt, .inputPromptExpire, .connection:
                applyStreamEvent(event)
            default:
                continue
            }
        }
    }

    private func bufferIfReconciling(
        _ event: StreamEvent,
        turnGeneration: Int?,
        turnFailure: TurnFailure? = nil
    ) -> Bool {
        // The open's reconcile is the chat on screen's: another dashboard's
        // events never join it (a far chat's open is its own dashboard's).
        guard chatOnScreenIsInScope, var reconciliation else { return false }
        guard reconciliation.accepts(sessionID(for: event)) else { return false }
        if case .sideAgentComplete = event {
            shownChat.heldSideAgentCompletions.append(event)
            return true
        }
        if reconciliation.bufferedGenerations.count != reconciliation.bufferedEvents.count {
            reconciliation.bufferedGenerations = Array(repeating: nil, count: reconciliation.bufferedEvents.count)
        }
        if reconciliation.bufferedTurnFailures.count != reconciliation.bufferedEvents.count {
            reconciliation.bufferedTurnFailures = Array(repeating: nil, count: reconciliation.bufferedEvents.count)
        }
        reconciliation.bufferedEvents.append(event)
        reconciliation.bufferedGenerations.append(turnGeneration)
        reconciliation.bufferedTurnFailures.append(turnFailure)
        self.reconciliation = reconciliation
        return true
    }

    func sessionID(for event: StreamEvent) -> String {
        switch event {
        case .messageStart(let sessionId), .messageDelta(let sessionId, _),
                .reasoningDelta(let sessionId, _),
                .messageComplete(let sessionId, _, _, _, _), .messageInterim(let sessionId, _, _),
                .messageError(let sessionId, _), .queuedMessageWithdrawn(let sessionId, _),
                .messageReaction(let sessionId, _, _, _),
                .userMessage(let sessionId, _, _, _),
                .messageInterrupted(let sessionId), .sessionBusy(let sessionId, _),
                .sessionInfo(let sessionId, _), .sessionTitle(let sessionId, _, _),
                .toolStart(let sessionId, _, _, _, _), .toolProgress(let sessionId, _, _),
                .toolComplete(let sessionId, _, _, _), .reviewSummary(let sessionId, _), .clarify(let sessionId, _), .clarifyExpire(let sessionId, _, _),
                .approval(let sessionId, _), .approvalWithdrawn(let sessionId, _, _),
                .jobPromptClosed(let sessionId, _, _, _), .jobDenialPending(let sessionId, _, _),
                .inputPrompt(let sessionId, _), .inputPromptExpire(let sessionId, _, _),
                .connection(let sessionId, _),
                .contextUpdate(let sessionId, _, _, _), .usageTick(let sessionId, _, _), .cwdUpdate(let sessionId, _),
                .modelUpdate(let sessionId, _, _), .agentCount(let sessionId, _),
                .delegateAgent(let sessionId, _), .statusUpdate(let sessionId, _, _),
                .sideAgentComplete(let sessionId, _, _, _, _),
                .sessionControl(let sessionId, _),
                .notice(let sessionId, _), .noticeClear(let sessionId, _, _):
            // `.sessionTitle` and `.statusUpdate` never reach
            // bufferIfReconciling (handleStreamEvent returns early for them).
            return sessionId
        case .sessionsChanged, .unparsed:
            return ""
        }
    }

    func eventBelongsToActiveSession(_ sessionId: String) -> Bool {
        // Only the chat's own dashboard's events: one id can name chats on
        // two Hermes, and a chat opened on another combined dashboard's
        // runtime hears from that one alone (no-switch stage 2).
        guard chatOnScreenIsInScope, let activeSessionId, !sessionId.isEmpty else { return false }
        if sessionId == activeSessionId { return true }
        // A rebound id the identity index gave another chat is that chat's,
        // though the catalog may still list it here (#2613's review).
        if reconciliation?.movedOnSessionIDs.contains(sessionId) == true { return false }

        // Every delta of a chat running in the background lands here: search
        // the two lists in place rather than copying them into one.
        func isActive(_ session: SessionSummary) -> Bool {
            session.id == activeSessionId || session.alternateIds.contains(activeSessionId)
        }
        if let activeSession = sessions.first(where: isActive) ?? cronSessions.first(where: isActive) {
            let activeIDs = Set([activeSession.id] + activeSession.alternateIds)
            if activeIDs.contains(sessionId) {
                // An alias the identity index has since given another chat
                // is that chat's, once the open has settled too, though a
                // stale catalog row still lists it here (issue 2619).
                let index = conversationIdentityIndex
                if let durable = index.durableID(forRuntime: sessionId, profile: activeProfile), durable != sessionId,
                   !activeIDs.contains(durable), activeSession.storedSessionId != durable,
                   index.durableID(forRuntime: activeSessionId, profile: activeProfile) != durable {
                    return false
                }
                // With no binding in the index, the catalog decides: an alias
                // that is another row's own or stored id is that chat's
                // (issue 2655).
                if sessionId != activeSession.id, sessionId != activeSession.storedSessionId,
                   index.durableID(forRuntime: sessionId, profile: activeProfile) == nil,
                   Self.anotherRow(than: activeSession, owns: sessionId, in: sessions)
                    || Self.anotherRow(than: activeSession, owns: sessionId, in: cronSessions) {
                    return false
                }
                return true
            }
        }

        // During resume, the gateway may switch between the requested and
        // runtime IDs before the catalog has caught up. Only accept those
        // aliases when the active ID is part of the same reconciliation set;
        // this prevents a prior session's buffered events from leaking into a
        // newly selected transcript.
        guard let reconciliation,
              reconciliation.acceptedSessionIDs.contains(activeSessionId) else {
            return false
        }
        return reconciliation.acceptedSessionIDs.contains(sessionId)
    }

    /// Whether a catalog row of another chat than `row`'s is `sessionId`'s
    /// own: its id or its stored id, not an alias it lists. A second row of
    /// the same chat (its runtime listed apart) doesn't count: that one
    /// names this chat's own or stored id as its own or stored id. One that
    /// lists this chat's id only among its aliases is another chat's
    /// (issue 2764).
    static func anotherRow(than row: SessionSummary, owns sessionId: String, in rows: [SessionSummary]) -> Bool {
        // Not its aliases: the stale row lists the other chat's ids there.
        let chatIDs = Set([row.id] + [row.storedSessionId].compactMap { $0 }.filter { !$0.isEmpty })
        return rows.contains { other in
            guard other.id != row.id, other.id == sessionId || other.storedSessionId == sessionId else { return false }
            let otherIDs = [other.id, other.storedSessionId].compactMap { $0 }.filter { !$0.isEmpty }
            // The same chat: its row names this chat's own or stored id.
            return !otherIDs.contains { $0 != sessionId && chatIDs.contains($0) }
        }
    }

    /// Whether the words still streaming are the ones the transcript
    /// already holds just before the tool at `toolIndex`: Hermes saves a
    /// step's words with its tool calls, so a resync that read them can
    /// replay their deltas after it (held while it ran), and the start of
    /// a tool already shown leaves them unflushed. Words held from part
    /// way through are the row's tail.
    nonisolated static func streamedWordsAreSaved(
        _ buffer: String,
        beforeToolAt toolIndex: Int,
        in messages: [ChatMessage]
    ) -> Bool {
        let words = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, messages.indices.contains(toolIndex) else { return false }
        // The step's other tools and its thinking sit between.
        guard let row = messages[..<toolIndex].last(where: { $0.role != .tool && $0.role != .reasoning }),
              row.isAssistantReply || row.role == .partial else { return false }
        return row.content.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(words)
    }

    /// Drops the words still streaming when the rows already hold them
    /// before the tool at `toolIndex`, with the pace kept for them.
    private func dropStreamedWordsSaved(beforeToolAt toolIndex: Int) {
        guard Self.streamedWordsAreSaved(shownChat.streamingBuffer, beforeToolAt: toolIndex, in: messages) else { return }
        shownChat.streamingBuffer = ""
        streamingText = ""
        shownChat.lastStreamingPublishBurst = 0
        shownChat.lastStreamingPublishDate = nil
    }

    /// A tool's start: its running card, after the reasoning and words
    /// before it. On a chat left mid-reply too (all-live stage 2), without
    /// what the start asks of the screen.
    func applyToolStart(
        name: String, input: String?, eventToolID: String?, streamSessionId: String, limit: ToolStepLimit? = nil
    ) {
        if actingOnChatOnScreen, name.lowercased() == "conduit_present" {
            // The tool may wait for the answer: show it once stored, from
            // the chat's own profile (a Bot Chat's bot).
            let profile = presentedConfirmChatProfile
            Task {
                try? await Task.sleep(for: .seconds(1))
                await syncPresentedScreens(profile: profile)
            }
        }
        if name.lowercased() == "clarify" { return }
        let toolID = eventToolID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableToolID = toolID?.isEmpty == false ? toolID : nil
        // Tool lifecycle events can be replayed after a resume. A stable
        // gateway id makes a repeated start idempotent without splitting
        // the current reasoning or text projection. For legacy events
        // without a tool ID, avoid duplicating an active running card for
        // the same tool and input.
        if let stableToolID {
            // Only this turn's cards: a provider that numbers its calls per
            // turn (`functions.web_search:0`) gives a later turn's call an
            // earlier one's id, and that call is new, not a replay. A steer,
            // a redirect's correction or a queued prompt still waiting sits
            // inside the running turn, so it doesn't start one; a queued
            // prompt whose turn started does (ChatMessage.startsATurn).
            let turnStart = ChatMessage.lastTurnStart(in: messages)
            if let known = messages[turnStart...].firstIndex(where: { $0.tool?.id == stableToolID }) {
                // The rows that brought this tool brought the words before
                // it: the same words replayed after a resync aren't a live
                // reply (issue 3216).
                dropStreamedWordsSaved(beforeToolAt: known)
                // A running card kept by an older version has no limit. Nor
                // has one its turn stopped on (`endStepBars`), and a replay
                // after that leaves it so, a second one too, though the
                // first said the chat runs (issue 5668).
                if let limit, turnState.isRunning, let tool = messages[known].tool,
                   tool.status == .running, tool.limit == nil, tool.turnEnded != true {
                    messages[known].tool?.limit = limit
                }
                return
            }
        } else if let running = messages.lastIndex(where: { $0.role == .tool && $0.tool?.status == .running }),
                  let lastRunningTool = messages[running].tool,
                  lastRunningTool.name == name,
                  lastRunningTool.input == input {
            // A start with no id, replayed: its words came with it too.
            dropStreamedWordsSaved(beforeToolAt: running)
            return
        }
        // The tool card must land after a complete reasoning card; commit
        // the coalesced segment before the boundary reorders the
        // transcript. A tool ends the reasoning SEGMENT only — the turn
        // flag survives so completion-carried reasoning cannot duplicate
        // this segment.
        settleReasoningSegmentIntoTranscript()
        resetReasoningSegment()
        flushStreamingPartial()
        let message = ChatMessage(
            id: "tool-start-\(Date().timeIntervalSince1970)",
            role: .tool,
            content: "",
            timestamp: Self.localTimestamp(),
            tool: ToolActivity(id: stableToolID, name: name, input: input, output: nil, status: .running, limit: limit)
        )
        messages.append(message)
        // A left chat's card is saved with its copy as its reply ends.
        guard actingOnChatOnScreen else { return }
        sessionPresentationCache.recordPendingToolStart(
            message,
            profile: presentationProfile(for: streamSessionId),
            sessionIDs: presentationCacheSessionIDs(for: streamSessionId)
        )
    }

    /// How far a running call says it is. One that lands after its call
    /// ended, or names no card here, has nothing left to say.
    func applyToolProgress(toolID: String, progress: ToolStepProgress) {
        guard let index = messages.lastIndex(where: { $0.role == .tool && $0.tool?.id == toolID }),
              let tool = messages[index].tool, tool.status == .running else { return }
        let merged = progress.merged(over: tool.progress)
        // Written only when it changes: every write redraws the transcript.
        guard merged != tool.progress else { return }
        messages[index].tool?.progress = merged
    }

    /// A tool's result: its card completes in place. On a chat left
    /// mid-reply too, without what the result asks of the screen.
    func applyToolComplete(name: String, output: String?, eventToolID: String?, streamSessionId: String) {
        if name.lowercased() == "clarify" { return }
        // What a result asks of the screen, only for the chat on screen, as
        // before a left chat followed its tools.
        if actingOnChatOnScreen {
            // Hermes may have changed files an open Folder tab shows.
            noteWorkspaceToolCompleted(name)
            // Hermes just read or asked to change Conduit's settings.
            if name.lowercased() == "conduit_settings" { Task { await syncAgentSettings() } }
            // A confirmation Hermes just asked for shows without waiting on the push.
            // The chat's own profile: a Bot Chat's bot, else the workspace's.
            if name.lowercased() == "conduit_present" {
                let profile = presentedConfirmChatProfile
                Task { await syncPresentedScreens(profile: profile) }
            }
            // Hermes asked to open Apple Maps from the chat on screen.
            // Only a result seen for the first time: a replay after a
            // reconnect finds its card already complete. The newest card
            // under the id: an earlier turn's call numbered the same is done.
            if name.lowercased() == "conduit_maps", let promptID = Self.mapsNavigatePromptID(output),
               let callID = eventToolID?.trimmingCharacters(in: .whitespacesAndNewlines), !callID.isEmpty,
               messages.last(where: { $0.role == .tool && $0.tool?.id == callID })?.tool?.status != .complete {
                noteMapsNavigateExpected(promptID)
            }
        }
        settleReasoningSegmentIntoTranscript()
        resetReasoningSegment()
        let toolID = eventToolID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableToolID = toolID?.isEmpty == false ? toolID : nil
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Update the matching running tool card in place instead of
        // appending a duplicate. This keeps input + output together in
        // one chronological entry, matching how the HTTP API returns
        // stored messages on reload.
        let matchingIndex: Int?
        var resolvedCacheToolID = stableToolID
        var adoptedMessageID: String? = nil
        if let stableToolID {
            if let exactIndex = messages.lastIndex(where: {
                $0.role == .tool && $0.tool?.id == stableToolID
            }) {
                matchingIndex = exactIndex
                adoptedMessageID = messages[exactIndex].id
            } else {
                // No exact tool-ID match. Check if there is an unambiguous
                // running card for the same tool name — regardless of whether
                // the card already carries a different stable tool ID or none.
                // If exactly one exists, adopt it; if multiple, do not guess.
                let candidates = messages.indices.filter { idx in
                    guard messages[idx].role == .tool,
                          let tool = messages[idx].tool,
                          tool.status == .running,
                          tool.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedName else {
                        return false
                    }
                    return true
                }
                if candidates.count == 1 {
                    matchingIndex = candidates[0]
                    adoptedMessageID = messages[candidates[0]].id
                    // Preserve the card's existing tool ID when the
                    // completion's stableToolID didn't match any card.
                    resolvedCacheToolID = messages[candidates[0]].tool?.id
                } else {
                    matchingIndex = nil
                }
            }
        } else {
            // ID-less completion: gather ALL running same-name transcript
            // candidates regardless of whether they carry a stable tool ID.
            // If exactly one exists, adopt it (preserving its existing tool
            // ID). If multiple exist (or none), do not guess.
            let candidates = messages.indices.filter { idx in
                guard messages[idx].role == .tool,
                      let tool = messages[idx].tool,
                      tool.status == .running,
                      tool.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedName else {
                    return false
                }
                return true
            }
            if candidates.count == 1 {
                matchingIndex = candidates[0]
                adoptedMessageID = messages[candidates[0]].id
            } else {
                matchingIndex = nil
            }
        }
        let completedTool: ToolActivity?
        if let index = matchingIndex {
            let existing = messages[index].tool
            // A completion that names no tool, or only Tool Search's
            // wrapper, keeps the tool its start named.
            let keepsName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || (ToolSearchBridge.isWrapper(name) && ToolSearchBridge.isConcrete(existing?.name))
            let updatedTool = ToolActivity(
                id: stableToolID ?? existing?.id,
                name: keepsName ? (existing?.name ?? "") : name,
                input: existing?.input,
                output: output,
                status: .complete,
                // The card was stamped when the call started.
                duration: existing?.duration
                    ?? ChatStepTiming.elapsed(from: messages[index].timestamp, to: Date())
            )
            messages[index].tool = updatedTool
            completedTool = updatedTool
        } else {
            let newTool = ToolActivity(id: stableToolID, name: name, input: nil, output: output, status: .complete)
            messages.append(ChatMessage(
                id: "tool-complete-\(Date().timeIntervalSince1970)",
                role: .tool,
                content: "",
                timestamp: Self.localTimestamp(),
                tool: newTool
            ))
            completedTool = newTool
        }
        let scopeProfile = liveChatScope?.profile ?? presentationProfile(for: streamSessionId)
        let scopeSessionIDs = liveChatScope.map { Array($0.sessionIDs) } ?? presentationCacheSessionIDs(for: streamSessionId)
        // Off screen too: the record keys on the message and tool, and a
        // chat left mid-tool would otherwise restore it as still running.
        // A left chat's own ids and profile, never the chat on screen's: a
        // same-named tool running there stays running.
        sessionPresentationCache.resolvePendingTool(
            named: name,
            toolID: resolvedCacheToolID,
            messageID: adoptedMessageID,
            profile: scopeProfile,
            sessionIDs: scopeSessionIDs
        )
    }

    /// Routes a `conduit_show` `.toolComplete` event to the active floating
    /// live card regardless of whether its chat is currently on screen,
    /// followed in the background, or idle. Resolves candidate IDs strictly
    /// from the event's own `sessionId` (never from the currently open chat's
    /// scroll identity) so another chat's same-named live card cannot overwrite
    /// the floated card.
    func observeFloatingLiveCardStreamEvent(_ event: StreamEvent) {
        guard isFloatingLiveCardActive,
              case .toolComplete(sessionId: _, toolName: let name, toolOutput: let output, toolID: let toolCallId) = event,
              name.lowercased() == RichCard.toolName else { return }
        let streamSessionId = sessionID(for: event)
        guard !streamSessionId.isEmpty else { return }
        let syntheticTool = ToolActivity(id: toolCallId, name: name, input: nil, output: output, status: .complete)
        let cards = RichCard.cards(for: syntheticTool)
        guard cards.contains(where: { $0.live != nil }) else { return }
        let dashboard = activeDashboardID
        let scopeProfile: String = {
            if let botProfile = botChatStoreProfile(forSessionID: streamSessionId) {
                return botProfile
            }
            // If the user switched workspace profiles while an ordinary chat's
            // live card is floated, keep routing events for that chat under
            // the floated card's own store profile instead of freezing on
            // `activeProfile`, but only when the float has a durable session ID
            // and the active profile does not claim `streamSessionId` for a
            // different chat. Unbound floats (no durable ID yet) stay scoped to
            // `activeProfile` so a rebound runtime alias cannot hijack the float
            // across profiles.
            if let floated = floatingLiveCard.active,
               floated.dashboardID == dashboard,
               !Self.profilesMatch(floated.profile, activeProfile),
               let floatedDurable = floatingLiveCard.durableID(of: floated) {
                let activeOwner = conversationIdentityIndex.durableID(forRuntime: streamSessionId, profile: activeProfile)
                let activeCatalogClaimsOtherChat = sessions.contains(where: { row in
                    guard (row.profile.map { Self.profilesMatch($0, activeProfile) } ?? true),
                          (row.id == streamSessionId || row.storedSessionId == streamSessionId || row.alternateIds.contains(streamSessionId)) else {
                        return false
                    }
                    // A nil-profile runtime-only row (`id == streamSessionId`, `storedSessionId == nil`)
                    // for a runtime ID already belonging to the bound float is not evidence of another chat.
                    if row.profile == nil, row.storedSessionId == nil, row.id == streamSessionId,
                       floated.sessionIDs.contains(streamSessionId) {
                        return false
                    }
                    return (row.storedSessionId ?? row.id) != floatedDurable
                })
                let activeConflicts =
                    (activeOwner != nil && activeOwner != floatedDurable)
                    || activeCatalogClaimsOtherChat
                if !activeConflicts {
                    if let durable = conversationIdentityIndex.durableID(forRuntime: streamSessionId, profile: floated.profile),
                       !durable.isEmpty,
                       (floatedDurable == durable || floated.sessionIDs.contains(durable)) {
                        return floated.profile
                    }
                    if floatedDurable == streamSessionId || floated.sessionIDs.contains(streamSessionId) {
                        return floated.profile
                    }
                }
            }
            return activeProfile
        }()
        var candidateIDs = [streamSessionId]
        if let durable = conversationIdentityIndex.durableID(forRuntime: streamSessionId, profile: scopeProfile),
           !durable.isEmpty, !candidateIDs.contains(durable) {
            candidateIDs.append(durable)
        }
        floatingLiveCard.updateIfMatching(
            cards: cards,
            dashboardID: dashboard,
            profile: scopeProfile,
            sessionIDs: candidateIDs,
            sameChat: { [weak self] known, incoming in
                guard let self else { return known == incoming }
                return self.composerDraftKeysAreSameChat(
                    ComposerDraftKey(dashboard: dashboard, profile: scopeProfile, sessionID: known),
                    ComposerDraftKey(dashboard: dashboard, profile: scopeProfile, sessionID: incoming)
                )
            }
        )
    }

    func applyStreamEvent(
        _ event: StreamEvent,
        turnFailure: TurnFailure? = nil,
        authoritativeYolo: Bool? = nil,
        authoritativeApprovalsMode: String? = nil
    ) {
        let streamSessionId = sessionID(for: event)
        guard eventBelongsToActiveSession(streamSessionId) else { return }
        defer { schedulePresentationCacheFlush(for: streamSessionId) }
        noteOpenChatStreamEvent()
        LiveTurnActivities.shared?.observe(event, sessionID: streamSessionId)
        if let signal = ResponseHapticPolicy.signal(for: event) {
            applyResponseHapticSignal(signal)
        }

        switch event {
        case .messageStart:
            finalizePendingStreamingCompletion()
            // A new turn's reply begins: any settled reply still waiting for
            // its completion is no longer the one this chat streams.
            shownChat.settledReplyAwaitingCompletion = nil
            // A turn this device didn't send: its message is read in (issue 3553),
            // anchored after the last reply, now finalized.
            if turnState == .idle, let activeSessionId { noteTurnStartedElsewhere(sessionID: activeSessionId) }
            // A new turn ends any live reasoning card; settle first so the
            // previous segment keeps its exact buffered text in the
            // transcript.
            settleReasoningSegmentIntoTranscript()
            resetReasoningTurn()
            setRunning(true)
            notifyVoiceAssistant(.started(sessionID: streamSessionId))

        case .messageDelta(_, let text):
            finalizePendingStreamingCompletion()
            shownChat.streamingBuffer += text
            scheduleStreamingPublish()
            setRunning(true)
            notifyVoiceAssistant(.delta(sessionID: streamSessionId, text: text))

        case .messageInterim(_, let text, let alreadyStreamed):
            finalizePendingStreamingCompletion()
            // Commentary ends the reasoning segment, as a tool start does.
            settleReasoningSegmentIntoTranscript()
            resetReasoningSegment()
            sealInterimCommentary(text, alreadyStreamed: alreadyStreamed)
            setRunning(true)
            notifyVoiceAssistant(.interim(sessionID: streamSessionId, text: text, alreadyStreamed: alreadyStreamed))

        case .reasoningDelta(_, let text):
            finalizePendingStreamingCompletion()
            appendReasoning(text)
            setRunning(true)

        case .messageComplete(_, let messageId, let content, let reasoning, let alreadyShown):
            scheduleStreamingCompletion(
                sessionId: streamSessionId,
                messageId: messageId,
                content: content,
                reasoning: reasoning,
                alreadyShown: alreadyShown,
                turnFailure: turnFailure
            )
            notifyVoiceAssistant(.completed(sessionID: streamSessionId, content: content, alreadyShown: alreadyShown))

        case .messageReaction(_, let rowId, let reactions, let role):
            applyAgentReaction(rowId: rowId, reactions: reactions, role: role)

        case .messageError(_, let message):
            settleReasoningSegmentIntoTranscript()
            resetReasoningTurn()
            clearStreamingText()
            errorMessage = message
            // The chat's own: opening another chat takes it down (issue 2801).
            shownChat.chatErrorShown = ChatErrorShown(message: message, isRestoreFailure: false)
            setRunning(false)
            // A follow-up that failed wrote nothing to tag.
            predictiveTurnEnded(sessionId: streamSessionId)
            noteFailedReply(sessionID: streamSessionId)
            notifyVoiceAssistant(.failed(sessionID: streamSessionId, message: message))

        case .messageInterrupted:
            settleReasoningSegmentIntoTranscript()
            resetReasoningTurn()
            clearStreamingText()
            setRunning(false)
            predictiveTurnEnded(sessionId: streamSessionId)
            notifyVoiceAssistant(.interrupted(sessionID: streamSessionId))

        case .sessionBusy(_, let busy):
            setRunning(busy)
            if ResponseHapticPolicy.shouldScheduleIdleConclusion(
                isBusy: busy,
                hasPendingConclusion: responseHaptics.pendingConclusion != nil,
                awaitsUserInput: responseAwaitsUserInput
            ) {
                scheduleResponseHapticConclusion(after: 180)
            }

        case .sessionInfo(let sessionID, let snapshot):
            applyRuntime(
                snapshot,
                for: sessionID,
                authoritativeYolo: authoritativeYolo,
                authoritativeApprovalsMode: authoritativeApprovalsMode
            )
            // Some gateway generations also carry `pending_clarify` on the
            // session.info snapshot; wherever it appears it is the same
            // authoritative state as the resume copy.
            if let pendingClarify = snapshot.pendingClarify {
                applyClarifyActivity(pendingClarify, source: .authoritativeSnapshot)
                noteGPTLiveClarifyActivity(pendingClarify, sessionID: sessionID)
            }
            // Empty from current Hermes (open requests ride session.resume
            // only); applied for parity should a gateway include them.
            for prompt in snapshot.pendingInputPrompts {
                applyInputPromptActivity(prompt, authoritative: true)
            }
            if let payload = snapshot.pendingApprovalPayload,
               let pendingApproval = MessageNormalizer.approvalActivity(
                   from: payload,
                   sessionId: sessionID
               ) {
                applyApprovalActivity(pendingApproval, authoritative: true)
            }
            // The session authority's open approvals, as a resume lists them.
            for payload in snapshot.promptApprovalPayloads {
                if let approval = MessageNormalizer.approvalActivity(from: payload, sessionId: sessionID) {
                    applyApprovalActivity(approval, authoritative: true)
                }
            }
            // Not running with a queue about to start is the moment between
            // a send's admission and its turn's start: no turn ended.
            if let running = snapshot.running, running || !queueIsStartingATurn(in: sessionID) {
                setRunning(running)
            }
            // A new chat's agent is built right after its create and says so
            // here: from then its breakdown counts the system prompt and
            // tools against the model's window, so the ring shows that
            // baseline before the first message, not 0% until a reply. The
            // plugin's baseline stands in only until Hermes counts it.
            if runtime.contextMax == 0 || runtime.contextIsBaseline {
                Task { await refreshContextUsage() }
            }

        case .sessionTitle:
            // Title pushes are catalog events and are handled before the
            // active-session stream gate in handleStreamEvent(_:).
            break

        case .toolStart(_, let name, let input, let eventToolID, let limit):
            finalizePendingStreamingCompletion()
            applyToolStart(name: name, input: input, eventToolID: eventToolID, streamSessionId: streamSessionId, limit: limit)
            setRunning(true)

        case .toolProgress(_, let toolID, let progress):
            applyToolProgress(toolID: toolID, progress: progress)

        case .toolComplete(_, let name, let output, let eventToolID):
            applyToolComplete(name: name, output: output, eventToolID: eventToolID, streamSessionId: streamSessionId)

        case .reviewSummary(let sessionId, let activity):
            let id = "review-summary-\(sessionId)-\(UUID().uuidString)"
            // Each review is its own event even when the text repeats (the
            // default mode always reads "Memory updated"); only an immediate
            // repeat with nothing in between is treated as a duplicate
            // delivery. Known limit: two genuine reviews with identical
            // text and nothing between them collapse into one row. The event
            // carries no server sequence to dedupe on,
            // and the reconnect replay's answer (`session.events.since`
            // ahead of a resume) is dropped whole, so its events never
            // arrive as live frames: a non-adjacent replay is not a path
            // this has to absorb.
            if let last = messages.last, last.review == activity { return }
            // A mid-turn row must not land below the live reasoning card's
            // eventual commit — settle first so chronology matches the
            // pre-projection transcript.
            settleReasoningSegmentIntoTranscript()
            // To the millisecond: a review placed among Hermes' rows on a
            // reload must not land before a row from the same second.
            let reviewTimestamp = Self.reviewTimestampFormatter.string(from: Date())
            messages.append(ChatMessage(
                id: id,
                role: .system,
                content: activity.summary,
                timestamp: reviewTimestamp,
                review: activity
            ))
            persistReview(ReviewSummaryRecord(
                id: id,
                profile: activeProfile,
                sessionId: reviewRecordSessionID(eventSessionId: sessionId),
                timestamp: reviewTimestamp,
                activity: activity
            ))

        case .clarify(_, let activity):
            applyClarifyActivity(activity, source: .streamEvent)
            setRunning(true)
            noteGPTLiveClarifyActivity(activity, sessionID: streamSessionId)
            noteHermesCallChatWaiting(sessionID: streamSessionId)
            noteClarifyForClassicVoice(activity, sessionID: streamSessionId)

        case .clarifyExpire(_, let requestId, let reason):
            expireClarifyRequest(requestId: requestId, reason: reason)

        case .approval(_, let activity):
            applyApprovalActivity(activity, authoritative: false, commitsStreamedText: true)
            setRunning(true)
            noteApprovalForClassicVoice(activity, sessionID: streamSessionId)
            noteHermesCallChatWaiting(sessionID: streamSessionId)

        case .inputPrompt(_, let activity):
            applyInputPromptActivity(activity, authoritative: false, commitsStreamedText: true)
            setRunning(true)

        case .inputPromptExpire(_, let requestId, let reason):
            expireInputPrompt(requestId: requestId, reason: reason)

        case .connection(_, let activity):
            // An older frame moves nothing, so it marks no turn running.
            if applyConnectionActivity(activity, commitsStreamedText: true), activity.isOpen { setRunning(true) }

        case .approvalWithdrawn(_, let requestId, let reason):
            withdrawApproval(requestId: requestId, reason: reason)

        // These arrive with most gateway frames of a turn, mostly unchanged:
        // each is written once, and only when it changes, since every write
        // publishes AppState and redraws what observes it (issue 1722).
        case .contextUpdate(_, let percent, let used, let max):
            var updated = runtime
            updated.contextPercent = normalizedContextPercent(percent, used: used, max: max)
            updated.contextUsed = used
            updated.contextMax = max
            updated.contextIsBaseline = false
            setRuntime(updated)

        case .usageTick(_, let context, let promptCache):
            var updated = runtime
            if let context {
                updated.contextPercent = normalizedContextPercent(context.percent, used: context.used, max: context.max)
                updated.contextUsed = context.used
                updated.contextMax = context.max
                updated.contextIsBaseline = false
            }
            updated.promptCacheWarmUntil = promptCache.applied(to: updated.promptCacheWarmUntil)
            setRuntime(updated)

        case .cwdUpdate(_, let cwd):
            var updated = runtime
            updated.cwd = cwd
            setRuntime(updated)

        case .modelUpdate(_, let model, let provider):
            var updated = runtime
            updated.model = model
            updated.provider = provider
            setRuntime(updated)

        case .agentCount(_, let count):
            setActiveAgents(count)

        case .delegateAgent(let sessionId, var activity):
            activity.sessionId = sessionId
            shownChat.delegateAgentSeenAt[activity.id] = activity.updatedAt
            var updated = delegateAgents
            if let index = updated.firstIndex(where: { $0.id == activity.id }) {
                let card = updated[index].merged(with: activity)
                // Every event stamps a fresh time: an event that changes
                // nothing the card shows leaves the cards unpublished.
                var unstamped = card
                unstamped.updatedAt = updated[index].updatedAt
                guard unstamped != updated[index] else { break }
                updated[index] = card
            } else {
                updated.append(activity)
            }
            delegateAgents = updated
            setActiveAgents(updated.filter { $0.status.isActive }.count)

        case .statusUpdate:
            // Lifecycle bookkeeping — handled in handleStreamEvent before
            // the active-session gate; never a transcript projection.
            break

        case .sideAgentComplete(_, let kind, let taskId, let text, let question):
            // Beside the main turn: a note in the chat, as Desktop and the
            // TUI show it, leaving the stream and running state alone.
            appendSlashOutput(Self.sideAgentNote(kind: kind, taskId: taskId, text: text, question: question))

        case .userMessage, .sessionsChanged, .sessionControl, .notice, .noticeClear, .queuedMessageWithdrawn, .jobPromptClosed, .jobDenialPending:
            // Handled in handleStreamEvent.
            break

        case .unparsed:
            break
        }
    }
}
