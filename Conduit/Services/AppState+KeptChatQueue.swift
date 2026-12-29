import Foundation

/// A kept chat's queue on the gateway's own listener (the beside pane, the
/// Work panel's workstream, a chat window): its messages waiting their
/// turn and a turn a restart cut off, in the dock above its own composer,
/// acted on in that chat, never the one on screen (Eric 2026-12-05, the
/// pane's full composer, stage 3c). The chat on screen's are in
/// AppState+AuthorityQueue.swift; this follows them.
extension AppState {
    /// Reads `chat`'s queue after a send Hermes queued: its own message
    /// moves from its rows to the dock once the queue lists it.
    func readKeptChatQueue(_ chat: BackgroundChat, client sender: HermesClient, target: String) async {
        guard sender.speaksSessionAuthority,
              let rows = try? await sender.queuedPrompts(target, profile: keptChatRunsIn(chat)) else { return }
        applyKeptChatQueue(chat, rows: rows, target: target)
    }

    /// `rows` as `chat`'s queue, as a resume gives the chat on screen its own.
    func applyKeptChatQueue(_ chat: BackgroundChat, rows: [QueuedPrompt], target: String) {
        act(on: chat) {
            // Applied first: a starting push's exemption ends with this read.
            authorityQueue.apply(rows, for: target)
            adoptOwnQueuedSends(rows)
            if !authorityQueue.starting.isEmpty { scheduleStartingGrace(for: shownChat) }
        }
        besideChatLive.moved(chat)
    }

    /// Withdraws a queued message of `chat`'s. It never runs. True once Hermes took it.
    @discardableResult
    func cancelKeptChatQueuedPrompt(_ chat: BackgroundChat, _ row: QueuedPrompt) async -> Bool {
        await keptChatQueueAction(chat, row) { client, sessionID in
            _ = try await client.cancelQueuedPrompt(sessionID, admissionID: row.admissionID)
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) {
                _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
            }
        }
    }

    /// Withdraws several of `chat`'s queued messages (Keep One, Remove the
    /// Rest; Remove All), its notice cleared once so a later row's success
    /// never hides an earlier one's refusal. How many Hermes took.
    @discardableResult
    func cancelKeptChatQueuedPrompts(_ chat: BackgroundChat, _ rows: [QueuedPrompt]) async -> Int {
        chat.state.authorityQueue.notice = nil
        var removed = 0
        for row in rows {
            let took = await keptChatQueueAction(chat, row, clearsNotice: false) { client, sessionID in
                _ = try await client.cancelQueuedPrompt(sessionID, admissionID: row.admissionID)
                HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
                self.act(on: chat) {
                    _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                    self.authorityQueue.drop(row.admissionID)
                }
            }
            if took { removed += 1 }
        }
        return removed
    }

    /// New words for a queued message of `chat`'s, which Hermes queues at
    /// the back of the line in place of the old one. True once Hermes took it.
    @discardableResult
    func editKeptChatQueuedPrompt(_ chat: BackgroundChat, _ row: QueuedPrompt, text: String) async -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = AuthorityQueueAlternates.shown(row).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words != before else { return false }
        // Sent as its box sends a message: a bot the edited words name
        // gets its note, from the chat's own bots.
        let outbound = keptChatMentionAnnotated(chat, words)
        let submissionID = UUID().uuidString.lowercased()
        return await keptChatQueueAction(chat, row) { client, sessionID in
            let receipt = try await client.replaceQueuedPrompt(
                sessionID, admissionID: row.admissionID, text: outbound, submissionID: submissionID
            )
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) {
                let kept = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
                // Its message comes back to its rows when its turn starts,
                // with the new words.
                if !receipt.admissionID.isEmpty {
                    var edited = kept ?? self.localUserRow(words)
                    edited.content = words
                    edited.rawContent = nil
                    self.holdQueuedSendRow(edited, admissionID: receipt.admissionID)
                }
            }
        }
    }

    /// Sends a queued message of `chat`'s into its running turn now, as a steer.
    func sendKeptChatQueuedPromptNow(_ chat: BackgroundChat, _ row: QueuedPrompt) async {
        var persistedTwinsBefore: Set<String> = []
        act(on: chat) { persistedTwinsBefore = persistedSteerIDs(matching: row.text) }
        await keptChatQueueAction(chat, row) { client, sessionID in
            _ = try await client.sendQueuedPromptNow(sessionID, admissionID: row.admissionID)
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) {
                _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
                self.appendLocalSteerMessage(row.text, persistedTwinsBefore: persistedTwinsBefore)
            }
        }
    }

    /// Steer or Interrupt on one of `chat`'s queued messages while During a
    /// response is Queue, as `sendQueuedPrompt(_:as:)` does for the open
    /// chat. Words that don't go wait in the chat's box.
    func sendKeptChatQueuedPrompt(_ chat: BackgroundChat, _ row: QueuedPrompt, as mode: BusyInputMode) async {
        if mode == .steer, row.canSendNow {
            await sendKeptChatQueuedPromptNow(chat, row)
            return
        }
        let words = AuthorityQueueAlternates.words(row)
        guard !words.isEmpty, let sessionID = chat.state.authorityQueue.sessionID else { return }
        // Settled before the row leaves: the pane may go while it's out.
        let putWordsBack = keptChatWordsHome(chat, target: sessionID)
        // A withdrawal with no answer may have gone: its words wait in the box.
        guard await keptChatQueueAction(chat, row, onUnreachable: {
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) { _ = self.takeQueuedSendRow(admissionID: row.admissionID) }
            putWordsBack(VoicePromptText.shown(words))
        }, { client, sessionID in
            _ = try await client.cancelQueuedPrompt(sessionID, admissionID: row.admissionID)
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) {
                _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
            }
        }) else { return }
        if await sendInKeptChat(chat, text: words, busyMode: mode, returnsWordsIfItsPaneWent: false) { return }
        putWordsBack(VoicePromptText.shown(words))
    }

    /// Lets go of a turn of `chat`'s a restart cut off: Hermes never runs
    /// it again, and the messages behind it go on.
    @discardableResult
    func discardKeptChatLostPrompt(_ chat: BackgroundChat, _ row: QueuedPrompt, onUnreachable: (@MainActor () -> Void)? = nil) async -> Bool {
        guard let generation = row.executionGeneration else {
            chat.state.authorityQueue.notice = AppLocalization.string("Hermes didn't say which turn this was. Reopen the chat and try again.")
            return false
        }
        return await keptChatQueueAction(chat, row, onUnreachable: onUnreachable) { client, sessionID in
            _ = try await client.discardLostPrompt(sessionID, admissionID: row.admissionID, generation: generation)
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) {
                _ = self.takeQueuedSendRow(admissionID: row.admissionID)
                self.authorityQueue.drop(row.admissionID)
            }
        }
    }

    /// Discards a cut-off turn of `chat`'s and sends its words again as a
    /// new message, queued behind the ones that waited after it. Words that
    /// don't go wait in the chat's box.
    func resendKeptChatLostPrompt(_ chat: BackgroundChat, _ row: QueuedPrompt) async {
        guard let sessionID = chat.state.authorityQueue.sessionID else { return }
        // Settled before the discard: the pane may go while it's out.
        let putWordsBack = keptChatWordsHome(chat, target: sessionID)
        let words = BotMentions.strippingAnnotation(MessageNormalizer.resendText(row.text))
        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await discardKeptChatLostPrompt(chat, row)
            return
        }
        guard await discardKeptChatLostPrompt(chat, row, onUnreachable: {
            HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
            self.act(on: chat) { _ = self.takeQueuedSendRow(admissionID: row.admissionID) }
            putWordsBack(VoicePromptText.shown(words))
        }) else { return }
        if await sendInKeptChat(chat, text: words, busyMode: .queue, returnsWordsIfItsPaneWent: false) { return }
        putWordsBack(VoicePromptText.shown(words))
    }

    /// Runs one of the dock's actions on `chat`'s queue, on its own
    /// dashboard's client, saying why it didn't go when Hermes refuses it.
    @discardableResult
    private func keptChatQueueAction(
        _ chat: BackgroundChat,
        _ row: QueuedPrompt,
        clearsNotice: Bool = true,
        onUnreachable: (@MainActor () -> Void)? = nil,
        _ action: @escaping @MainActor (HermesClient, String) async throws -> Void
    ) async -> Bool {
        let store = chat.state.authorityQueue
        guard let sessionID = store.sessionID, !store.working.contains(row.admissionID),
              let targetRuntime = keptChatRuntime(for: chat) else { return false }
        return await actAcrossAwaits(onRuntime: targetRuntime) {
            guard let client, client.speaksSessionAuthority else {
                store.notice = AppLocalization.string("Hermes isn't connected. Try again once it is.")
                return false
            }
            // Its queue verbs name the profile it runs in.
            noteKeptChatProfile(chat, for: sessionID, on: client)
            if clearsNotice { store.notice = nil }
            store.setWorking(row.admissionID, true)
            defer { store.setWorking(row.admissionID, false) }
            do {
                try await action(client, sessionID)
                besideChatLive.moved(chat)
                return true
            } catch {
                if !(error is RpcError) || Self.refusalMeansSettled(error) { onUnreachable?() }
                if Self.refusalMeansSettled(error) {
                    HermesClient.forgetUnansweredSubmission(row.inputID, for: sessionID)
                }
                guard store.sessionID == sessionID else { return false }
                store.notice = Self.queueActionRefusal(error)
                return false
            }
        }
    }
}
