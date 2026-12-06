//
//  AppState+KeptChatPredictive.swift
//  Conduit
//
//  Predictive guesses in a kept chat's composer (the beside pane, a
//  workstream in the Work panel's place, a chat window): suggested replies
//  once its reply settles and guesses for a paused draft, asked of its own
//  dashboard's plugin under its own profile and kept in its own
//  `ChatState.predictive` (Eric 2026-12-05, the pane's full composer,
//  stage 4c). Hermes following up stays with the chat on screen, as on the
//  desktop's chat windows.
//

import Foundation

@MainActor
extension AppState {
    /// The id the kept chat's guesses are asked and kept under: the one its
    /// sends go to, as its composer's `activeSessionId`.
    func keptChatPredictiveSessionID(_ chat: BackgroundChat) -> String? {
        guard let id = keptChatSendTarget(chat) ?? chat.durableSessionID, !id.isEmpty else { return nil }
        return id
    }

    /// Whether the kept chat's dashboard's plugin answers predictions.
    func keptChatPredictiveIsServed(_ chat: BackgroundChat) -> Bool {
        readingKeptChatRuntime(chat) { predictiveIsServed }
    }

    /// The kept chat's last reply, while its guesses may show: kept here and
    /// taking messages, Conduit in front, its turn idle, no call, and its
    /// last row a reply (not a question or an approval Hermes waits on).
    func keptChatPredictiveAnchor(_ chat: BackgroundChat) -> PredictiveStore.Anchor? {
        let state = chat.state
        guard isSceneActive, !isVoiceInUse, isKeptChat(chat), keptChatTakesMessages(chat),
              keptChatPredictiveIsServed(chat),
              let sessionID = keptChatPredictiveSessionID(chat),
              !state.turnState.isRunning,
              let last = state.messages.last, last.role == .assistant,
              last.content.contains(where: { !$0.isWhitespace }),
              MessageNormalizer.systemNoticeText(fromText: last.rawContent ?? last.content) == nil else { return nil }
        return PredictiveStore.Anchor(sessionID: sessionID, messageID: last.id)
    }

    /// On each change of the kept chat's rows, its turn and the scene: the
    /// row follows what the pane shows, and a new reply is asked about.
    func updateKeptChatPredictive(_ chat: BackgroundChat) {
        let store = chat.state.predictive
        let anchor = keptChatPredictiveAnchor(chat)
        let previous = store.screen
        store.setScreen(anchor)
        guard anchor != previous, let anchor else { return }
        requestKeptChatPredictedReplies(chat, for: anchor)
    }

    /// The pane, window or workstream went: its row shows nothing and a
    /// paused draft's question isn't asked.
    func keptChatPredictiveLeft(_ chat: BackgroundChat) {
        chat.state.predictivePauseTask?.cancel()
        chat.state.predictivePauseTask = nil
        chat.state.predictive.setScreen(nil)
    }

    /// Suggested replies for the kept chat's `anchor`, asked once per reply.
    /// Returns the ask (nil: nothing asked).
    @discardableResult
    func requestKeptChatPredictedReplies(_ chat: BackgroundChat, for anchor: PredictiveStore.Anchor,
                                         again: Bool = false) -> Task<Void, Never>? {
        let state = chat.state
        guard Predictive.repliesEnabled(), !state.predictive.hiddenSessions.contains(anchor.sessionID),
              again || state.predictiveRepliesAsked != anchor else { return nil }
        state.predictiveRepliesAsked = anchor
        let count = Predictive.replyCount()
        let instructions = readingKeptChatRuntime(chat) { predictiveInstructions(.replies) }
        let body = Predictive.body(
            kind: .replies, sessionID: anchor.sessionID, count: count,
            language: ChatStepSummaries.languageName, model: Predictive.model(), wait: Predictive.repliesWait,
            instructions: instructions
        )
        let generation = state.predictiveGeneration
        return Task { [weak self] in
            guard let answer = try? await self?.askPredictive(body, profile: chat.profile, wait: Predictive.repliesWait, keptChat: chat),
                  let self, state.predictiveGeneration == generation, Predictive.repliesEnabled(),
                  self.keptChatPredictiveAnchor(chat) == anchor,
                  self.readingKeptChatRuntime(chat, { self.predictiveInstructions(.replies) }) == instructions else { return }
            let guesses = Array(Predictive.guesses(answer["replies"]).prefix(count))
            guard !guesses.isEmpty else { return }
            state.predictive.showReplies(guesses, for: anchor)
        }
    }

    /// The kept chat's composer text changed: typing folds its row and, once
    /// it pauses, asks about the draft.
    func keptChatPredictiveDraftChanged(_ chat: BackgroundChat, text: String) {
        let state = chat.state
        state.predictive.draftChanged(text)
        state.predictivePauseTask?.cancel()
        state.predictivePauseTask = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An emptied composer starts a new draft, asked about afresh.
        if trimmed.isEmpty { state.predictiveDraftAsked = nil }
        guard Predictive.pauseEnabled(), !trimmed.isEmpty, !text.hasPrefix("/"),
              trimmed.count >= Predictive.minimumDraftCharacters, Predictive.fitsQuestion(text),
              keptChatPredictiveIsServed(chat), keptChatTakesMessages(chat),
              let sessionID = keptChatPredictiveSessionID(chat),
              state.predictiveDraftAsked?.sessionID != sessionID || state.predictiveDraftAsked?.draft != text,
              !state.predictive.hiddenSessions.contains(sessionID), !state.turnState.isRunning,
              !isVoiceInUse else { return }
        let delay = Predictive.pauseDelay()
        state.predictivePauseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            // Still on, kept and in front: a draft is never asked about once
            // the switch is off, the chat hidden or the pane gone.
            guard let self, state.predictive.draft == text, self.keptChatPredictiveSessionID(chat) == sessionID,
                  !state.turnState.isRunning, Predictive.pauseEnabled(), self.keptChatPredictiveIsServed(chat),
                  !state.predictive.hiddenSessions.contains(sessionID), self.isSceneActive,
                  self.isKeptChat(chat), self.keptChatTakesMessages(chat), !self.isVoiceInUse else { return }
            self.askAboutKeptChatDraft(chat, draft: text, sessionID: sessionID)
        }
    }

    /// Asks about the kept chat's `draft` once. The answer counts while it
    /// comes within the wait and the draft still starts with what was asked.
    @discardableResult
    func askAboutKeptChatDraft(_ chat: BackgroundChat, draft: String, sessionID: String) -> Task<Void, Never>? {
        let state = chat.state
        guard Predictive.fitsQuestion(draft),
              state.predictiveDraftAsked?.sessionID != sessionID || state.predictiveDraftAsked?.draft != draft else { return nil }
        state.predictiveDraftAsked = (sessionID, draft)
        let instructions = readingKeptChatRuntime(chat) { predictiveInstructions(.draft) }
        let body = Predictive.body(
            kind: .draft, sessionID: sessionID, count: Predictive.replyCount(), draft: draft,
            language: ChatStepSummaries.languageName, model: Predictive.model(), wait: Predictive.draftWait,
            instructions: instructions
        )
        let asked = Date()
        let generation = state.predictiveGeneration
        return Task { [weak self] in
            guard let answer = try? await self?.askPredictive(body, profile: chat.profile, wait: Predictive.draftWait, keptChat: chat),
                  let self, state.predictiveGeneration == generation,
                  self.keptChatPredictiveSessionID(chat) == sessionID,
                  self.readingKeptChatRuntime(chat, { self.predictiveInstructions(.draft) }) == instructions,
                  Date().timeIntervalSince(asked) <= Predictive.draftWait + 1 else { return }
            state.predictive.showDraftGuesses(
                next: Predictive.guesses(answer["next"]),
                replies: Array(Predictive.guesses(answer["replies"]).prefix(Predictive.replyCount())),
                for: draft
            )
        }
    }

    /// The kept chat's row's ⋯ > Refresh. Returns the ask (nil: nothing asked).
    @discardableResult
    func refreshKeptChatPredictions(_ chat: BackgroundChat) -> Task<Void, Never>? {
        guard let anchor = keptChatPredictiveAnchor(chat) else { return nil }
        let state = chat.state
        if state.predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return requestKeptChatPredictedReplies(chat, for: anchor, again: true)
        }
        state.predictiveDraftAsked = nil
        return askAboutKeptChatDraft(chat, draft: state.predictive.draft, sessionID: anchor.sessionID)
    }

    /// The kept chat's row's ⋯ > Hide for this chat.
    func hideKeptChatPredictions(_ chat: BackgroundChat) {
        guard let sessionID = keptChatPredictiveSessionID(chat) else { return }
        chat.state.predictive.hide(sessionID: sessionID)
        chat.state.predictivePauseTask?.cancel()
        chat.state.predictivePauseTask = nil
    }

    /// A guess tapped in the kept chat's row: sent, edited or inserted by its
    /// own composer, as the chat on screen's row does through its composer.
    func requestKeptChatPredictiveComposer(_ chat: BackgroundChat, _ action: PredictiveComposerRequest.Action, text: String) {
        let state = chat.state
        // The row's guesses are for the reply it shows, in this chat.
        guard let shown = state.predictive.screen, shown.sessionID == keptChatPredictiveSessionID(chat) else { return }
        state.predictiveComposerRequest = PredictiveComposerRequest(
            action: action, text: text, draft: state.predictive.draft, sessionID: shown.sessionID,
            draftKey: KeptComposerChat(chat, appState: self).composerDraftKeyOnScreen
        )
    }

    /// The user edited `kind`'s instructions: every kept chat's guesses made
    /// under the old ones go too.
    func keptChatsPredictiveInstructionsChanged(_ kind: Predictive.Kind) {
        for chat in backgroundChats {
            switch kind {
            case .replies:
                chat.state.predictive.dropReplies()
                chat.state.predictiveRepliesAsked = nil
            case .draft:
                chat.state.predictive.dropDraftGuesses()
                chat.state.predictiveDraftAsked = nil
            case .turn:
                break
            }
        }
    }
}
