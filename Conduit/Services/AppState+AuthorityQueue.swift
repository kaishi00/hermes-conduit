//
//  AppState+AuthorityQueue.swift
//  Conduit
//
//  The open chat's queue on the gateway's own listener (AuthorityQueue.swift):
//  what the dock above the composer does with a queued message (Cancel,
//  Edit, Send now, and Steer or Interrupt while During a response is Queue) and with a turn a gateway restart cut off (Discard,
//  Resend). `hermes dashboard` keeps no queue, so none of this shows there.
//

import Foundation

extension AppState {
    /// A snapshot's queue for the chat in scope (the chat on screen, or a
    /// kept one inside `act(on:)`): the user's own sends it lists waiting
    /// move to the dock. Rows it is about to start
    /// (`SessionRuntimeSnapshot.startsQueuedPrompts`) don't show waiting,
    /// and a send among them stays in the transcript: Hermes lists every
    /// send waiting for a moment before it starts it, and the bubble went
    /// to the dock and back, bouncing the chat after every send. Rows still
    /// waiting after `AuthorityQueueStore.startingGrace` show as before.
    func applyAuthorityQueue(_ snapshot: SessionRuntimeSnapshot, rows: [QueuedPrompt], for sessionID: String) {
        authorityQueue.apply(rows, for: sessionID, starting: snapshot.startsQueuedPrompts)
        adoptOwnQueuedSends(rows)
        if !authorityQueue.starting.isEmpty { scheduleStartingGrace(for: shownChat) }
    }

    /// `sessionID`'s queue, in the chat in scope, has rows about to start,
    /// so its snapshot's `running: false` is the moment before their turn,
    /// not a turn that ended. Rows whose grace lapsed don't count: they
    /// wait. Another chat's rows, left from before this one opened, don't
    /// either.
    func queueIsStartingATurn(in sessionID: String) -> Bool {
        // The chat under any of its ids: a `session.info` under an alias is
        // the same chat (issue 4632).
        guard let queued = authorityQueue.sessionID, !authorityQueue.starting.isEmpty else { return false }
        return queued == sessionID || knownSessionIDs(for: queued).contains(sessionID)
    }

    /// After `AuthorityQueueStore.startingGrace`, `state`'s rows still
    /// starting since this push or an earlier one wait after all.
    func scheduleStartingGrace(for state: ChatState) {
        let store = state.authorityQueue
        let generation = store.applyGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: AuthorityQueueStore.startingGrace)
            // A push that starts it no longer, or a start or withdrawal that took it (started, drop), decides instead.
            guard let self, store.startingGraceLapsed(generation: generation) else { return }
            // They wait after all: as the snapshot said, nothing runs, once
            // no other row is about to start.
            self.inChat(state) {
                self.adoptOwnQueuedSends(store.rows)
                // A turn being stopped for one of them still runs.
                if self.turnState.isRunning, !store.startsBehindTurn, store.starting.isEmpty {
                    // As a turn's end does (no turn ran, so this is usually nothing).
                    self.settleReasoningSegmentIntoTranscript()
                    self.resetReasoningSegment()
                    self.setRunning(false)
                }
            }
        }
    }

    /// Runs `body` in `state`'s chat: the one on screen, or a kept one
    /// (`act(on:)`). A chat no longer kept runs nothing.
    private func inChat(_ state: ChatState, _ body: () -> Void) {
        if state === shownChat {
            body()
        } else if let kept = backgroundChats.first(where: { $0.state === state }) {
            act(on: kept, body)
            besideChatLive.moved(kept)
        }
    }

    /// The queue the dock shows, while it is the open chat's.
    func authorityQueueIsOpenChat(_ sessionID: String?) -> Bool {
        guard let sessionID, let activeSessionId else { return false }
        return sessionID == activeSessionId
            || knownSessionIDs(for: activeSessionId).contains(sessionID)
    }

    /// Withdraws a queued message. It never runs. True once Hermes took it.
    /// `onUnreachable` runs when no answer came (it may have been withdrawn)
    /// or Hermes says it no longer waits, as for a lost turn's discard.
    @discardableResult
    func cancelQueuedPrompt(_ row: QueuedPrompt, onUnreachable: (@MainActor () -> Void)? = nil) async -> Bool {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if let done = await onChatRuntime(unreachable: false, { await self.cancelQueuedPrompt(row, onUnreachable: onUnreachable) }) { return done }
        return await queueAction(row, onUnreachable: onUnreachable) { client, sessionID in
            _ = try await client.cancelQueuedPrompt(sessionID, admissionID: row.admissionID)
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            _ = self.takeQueuedSendRow(admissionID: row.admissionID)
            self.authorityQueue.drop(row.admissionID)
        }
    }

    /// Withdraws several queued messages of the open chat (Keep One, Remove
    /// the Rest; Remove All). The chat, its dashboard and its client are
    /// taken once, so opening another chat midway never withdraws its rows.
    /// How many Hermes took.
    @discardableResult
    func cancelQueuedPrompts(_ rows: [QueuedPrompt]) async -> Int {
        guard rows.count > 1 else {
            guard let row = rows.first else { return 0 }
            return await cancelQueuedPrompt(row) ? 1 : 0
        }
        if let done = await onChatRuntime(unreachable: 0, { await self.cancelQueuedPrompts(rows) }) { return done }
        guard let sessionID = authorityQueue.sessionID else { return 0 }
        guard let client, client.speaksSessionAuthority else {
            authorityQueue.notice = AppLocalization.string("Hermes isn't connected. Try again once it is.")
            return 0
        }
        // Cleared once: a later row's success never hides an earlier one's refusal.
        authorityQueue.notice = nil
        var removed = 0
        for row in rows {
            let took = await queueAction(row, pinned: (client, sessionID)) { client, sessionID in
                _ = try await client.cancelQueuedPrompt(sessionID, admissionID: row.admissionID)
                HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
                _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
            }
            if took { removed += 1 }
        }
        return removed
    }

    /// New words for a queued message. Hermes queues the edit at the back
    /// of the line in place of the old one. True once Hermes took it.
    @discardableResult
    func editQueuedPrompt(_ row: QueuedPrompt, text: String) async -> Bool {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if let done = await onChatRuntime(unreachable: false, { await self.editQueuedPrompt(row, text: text) }) { return done }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Emptied is no edit: Remove from queue is the way to withdraw it.
        let before = AuthorityQueueAlternates.shown(row).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words != before else { return false }
        // Sent as a send is: a bot the edited words name gets its note.
        let outbound = mentionAnnotatedOutboundText(words)
        // One id for the edit: a retry after a lost reply is the same edit.
        let submissionID = UUID().uuidString.lowercased()
        return await queueAction(row) { client, sessionID in
            let receipt = try await client.replaceQueuedPrompt(
                sessionID, admissionID: row.admissionID, text: outbound, submissionID: submissionID
            )
            // The old words are settled: sending them again is a new message.
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            let kept = self.takeQueuedSendRow(admissionID: row.admissionID)
            self.authorityQueue.drop(row.admissionID)
            // The user's own message still comes back to the transcript when
            // its turn starts, now with the new words. A file it carried
            // stays with it (Hermes keeps it on the edit's admission). Only
            // in its own chat: one opened meanwhile reads it from Hermes.
            if !receipt.admissionID.isEmpty, self.authorityQueueIsOpenChat(sessionID) {
                var edited = kept ?? self.localUserRow(words)
                edited.content = words
                edited.rawContent = nil
                self.holdQueuedSendRow(edited, admissionID: receipt.admissionID)
            }
        }
    }

    /// Sends a queued message into the running turn now, as a steer.
    func sendQueuedPromptNow(_ row: QueuedPrompt) async {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if await onChatRuntime(unreachable: (), { await self.sendQueuedPromptNow(row) }) != nil { return }
        await queueAction(row) { client, sessionID in
            let persistedTwinsBefore = self.persistedSteerIDs(matching: row.text)
            _ = try await client.sendQueuedPromptNow(sessionID, admissionID: row.admissionID)
            // Steered in: the same words sent later are a new message.
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            _ = self.takeQueuedSendRow(admissionID: row.admissionID)
            self.authorityQueue.drop(row.admissionID)
            if self.authorityQueueIsOpenChat(sessionID) {
                self.appendLocalSteerMessage(row.text, persistedTwinsBefore: persistedTwinsBefore)
            }
        }
    }

    /// Steer or Interrupt on a queued message while During a response is
    /// Queue: its words go now with that mode, for this message only. Steer
    /// is Hermes' own steer of the queued row where it offers one; else,
    /// and for Interrupt, the row leaves the queue and its words go as a
    /// steer or interrupt send, without the files it named (Hermes let them
    /// go with the row), as Resend's do. Words that don't go, or whose chat
    /// isn't open any more once the row has left, go back in its draft.
    func sendQueuedPrompt(_ row: QueuedPrompt, as mode: BusyInputMode) async {
        if await onChatRuntime(unreachable: (), { await self.sendQueuedPrompt(row, as: mode) }) != nil { return }
        if mode == .steer, row.canSendNow {
            await sendQueuedPromptNow(row)
            return
        }
        let words = AuthorityQueueAlternates.words(row)
        guard !words.isEmpty else { return }
        let sessionID = authorityQueue.sessionID
        let draftKey = durableComposerDraftKeyOnScreen
        let dashboardID = activeDashboardID
        let title = displayedChatTitle
        func putWordsBack() {
            if let dashboardID {
                returnFailedComposerSubmission(
                    ComposerDraft(text: VoicePromptText.shown(words), attachments: []),
                    key: draftKey,
                    dashboardID: dashboardID,
                    title: title,
                    stoppedQuietly: true
                )
            } else {
                prefillComposer(VoicePromptText.shown(words))
            }
        }
        // A withdrawal whose answer never came may have gone: the row can
        // vanish at the next queue push, so its words go back in the draft
        // rather than nowhere, and nothing is sent twice.
        guard await cancelQueuedPrompt(row, onUnreachable: {
            if let sessionID { HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID) }
            _ = self.takeQueuedSendRow(admissionID: row.admissionID)
            putWordsBack()
        }) else { return }
        // Its words were Hermes' message once: never a slash command run here.
        if authorityQueueIsOpenChat(sessionID),
           await submitComposer(text: words, busyMode: mode, runsSlashCommands: false) {
            return
        }
        putWordsBack()
    }

    /// Lets go of a turn a gateway restart cut off: Hermes marks it
    /// interrupted, never runs it again, and the messages behind it go on.
    @discardableResult
    func discardLostPrompt(_ row: QueuedPrompt, onUnreachable: (@MainActor () -> Void)? = nil) async -> Bool {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if let done = await onChatRuntime(unreachable: false, {
            await self.discardLostPrompt(row, onUnreachable: onUnreachable)
        }) { return done }
        guard let generation = row.executionGeneration else {
            authorityQueue.notice = AppLocalization.string("Hermes didn't say which turn this was. Reopen the chat and try again.")
            return false
        }
        return await queueAction(row, onUnreachable: onUnreachable) { client, sessionID in
            _ = try await client.discardLostPrompt(sessionID, admissionID: row.admissionID, generation: generation)
            // Resend's words then go as a new message, never as this one again.
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            _ = self.takeQueuedSendRow(admissionID: row.admissionID)
            self.authorityQueue.drop(row.admissionID)
        }
    }

    /// Discards a cut-off turn and sends its words again, as a new message.
    /// The messages that waited behind it run first.
    func resendLostPrompt(_ row: QueuedPrompt) async {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if await onChatRuntime(unreachable: (), { await self.resendLostPrompt(row) }) != nil { return }
        let sessionID = authorityQueue.sessionID
        // Where the words go back if the resend doesn't go: this chat's
        // draft, wherever the user is by then.
        let draftKey = durableComposerDraftKeyOnScreen
        let dashboardID = activeDashboardID
        let title = displayedChatTitle
        // The user's own words: sending them annotates @mentions afresh,
        // and the files it had (its leading `@file:` lines, its pictures)
        // aren't sent again, as the card says.
        let words = BotMentions.strippingAnnotation(MessageNormalizer.resendText(row.text))
        // Files only: there are no words to send again, so it's a discard.
        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await discardLostPrompt(row)
            return
        }
        func putWordsBack() {
            if let dashboardID {
                returnFailedComposerSubmission(
                    ComposerDraft(text: VoicePromptText.shown(words), attachments: []),
                    key: draftKey,
                    dashboardID: dashboardID,
                    title: title,
                    stoppedQuietly: true
                )
            } else {
                prefillComposer(VoicePromptText.shown(words))
            }
        }
        // Its own discard says whether it went: another row's refusal
        // meanwhile must not keep these words from going. A refused
        // discard keeps the card, and the words with it. One whose reply
        // never came may have gone, and one refused as no longer waiting
        // has: the card can vanish at the next queue push, so the words go
        // back in the draft and a later send of them is a new message.
        guard await discardLostPrompt(row, onUnreachable: {
            if let sessionID { HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID) }
            _ = self.takeQueuedSendRow(admissionID: row.admissionID)
            putWordsBack()
        }) else { return }
        // Hermes took these words as a message once: they go as one again,
        // never as a slash command run here.
        if authorityQueueIsOpenChat(sessionID),
           await submitComposer(text: words, busyMode: .queue, runsSlashCommands: false) {
            return
        }
        // The card is gone: the words go back in the chat's draft rather
        // than nowhere.
        putWordsBack()
    }

    /// Runs one of the dock's actions on the open chat's queue, saying why
    /// it didn't go when Hermes refuses it. True when the action went.
    @discardableResult
    private func queueAction(
        _ row: QueuedPrompt,
        pinned: (client: HermesClient, sessionID: String)? = nil,
        onUnreachable: (@MainActor () -> Void)? = nil,
        _ action: @escaping @MainActor (HermesClient, String) async throws -> Void
    ) async -> Bool {
        // A batch passes the chat it began in: the rows stay bound to it.
        let open = authorityQueue.sessionID
        guard let sessionID = pinned?.sessionID ?? open, !authorityQueue.working.contains(row.admissionID) else { return false }
        guard let client = pinned?.client ?? self.client, client.speaksSessionAuthority else {
            authorityQueue.notice = AppLocalization.string("Hermes isn't connected. Try again once it is.")
            return false
        }
        if pinned == nil, open == sessionID { authorityQueue.notice = nil }
        authorityQueue.setWorking(row.admissionID, true)
        defer { authorityQueue.setWorking(row.admissionID, false) }
        do {
            try await action(client, sessionID)
            return true
        } catch {
            // No answer at all: Hermes may have done it. Or the row is
            // settled already (another client, or Hermes): either way the
            // card can vanish at the next queue push.
            if !(error is RpcError) || Self.refusalMeansSettled(error) { onUnreachable?() }
            // A row no longer waiting: a later send of the same words is a
            // new message, never a lookup of this settled one's receipt.
            if Self.refusalMeansSettled(error) {
                HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            }
            // Said under its own chat's queue only, not one opened meanwhile.
            guard authorityQueue.sessionID == sessionID else { return false }
            authorityQueue.notice = Self.queueActionRefusal(error)
            return false
        }
    }

    /// Whether a refusal says the row isn't waiting any more.
    static func refusalMeansSettled(_ error: Error) -> Bool {
        guard let refusal = error as? RpcError else { return false }
        return ["not_found", "stale_generation", "admission_terminal"].contains(refusal.reason ?? refusal.message)
    }

    /// The words for a refused queue action. Hermes' reasons: the turn has
    /// no agent to take a steer yet, the message already started, or no
    /// turn runs to send it into; it stays queued in each.
    static func queueActionRefusal(_ error: Error) -> String {
        guard let refusal = error as? RpcError else {
            return AppLocalization.string("Hermes couldn't be reached. Check the queue before you try again.")
        }
        switch refusal.reason ?? refusal.message {
        case "steer_unavailable":
            return AppLocalization.string("Hermes can't take it into this reply yet. It stays queued.")
        case "admission_started":
            return AppLocalization.string("Hermes already started on it.")
        case "session_idle":
            return AppLocalization.string("No reply is running to send it into. It runs next.")
        case "not_found", "stale_generation", "admission_terminal":
            return AppLocalization.string("That message isn't waiting any more.")
        default:
            return refusal.errorDescription ?? refusal.message
        }
    }
}
