//
//  AppState+Predictive.swift
//  Conduit
//
//  Settings > Chat > Predictive (Predictive.swift): suggested replies once
//  a reply settles, guesses for a paused draft, and Hermes following up
//  while the chat sits on screen. Each question goes to the plugin's
//  `POST /predict`, which answers only this device.
//

import Foundation

extension Array where Element == ChatMessage {
    /// A background review is not a turn. Keep every other row as a boundary,
    /// including a failed send or an approval waiting for an answer.
    var predictiveTail: ChatMessage? { last { $0.review == nil } }

    var predictiveReply: ChatMessage? {
        guard let row = predictiveTail, row.isAssistantReply,
              row.content.contains(where: { !$0.isWhitespace }),
              MessageNormalizer.systemNoticeText(fromText: row.rawContent ?? row.content) == nil else { return nil }
        return row
    }
}

@MainActor
extension AppState {
    /// Whether the connected plugin answers predictions.
    var predictiveIsServed: Bool {
        predictiveSender != nil || notifierPlugin.reports(Predictive.capability)
    }

    /// Whether the connected plugin uses the user's instructions: an older
    /// one ignores the field, so nothing is sent and Settings says so.
    var predictiveInstructionsAreServed: Bool {
        predictiveSender != nil || notifierPlugin.reports(Predictive.instructionsCapability)
    }

    /// What `kind`'s questions carry of the user's instructions now.
    func predictiveInstructions(_ kind: Predictive.Kind) -> String? {
        predictiveInstructionsAreServed ? Predictive.instructions(kind) : nil
    }

    /// The user edited `kind`'s instructions: guesses made under the old
    /// ones go, and the next question asks afresh. Answers still on their
    /// way are dropped when they arrive (each ask compares what it sent).
    func predictiveInstructionsChanged(_ kind: Predictive.Kind) {
        switch kind {
        case .replies:
            predictive.dropReplies()
            shownChat.predictiveRepliesAsked = nil
        case .draft:
            predictive.dropDraftGuesses()
            shownChat.predictiveDraftAsked = nil
        case .turn:
            break
        }
        keptChatsPredictiveInstructionsChanged(kind)
    }

    /// The open chat's last reply, while guesses may show for it: the chat
    /// on screen with Conduit in front, nothing running, no call, and its
    /// last non-review row a reply (not a question or an approval Hermes waits on).
    var predictiveAnchor: PredictiveStore.Anchor? {
        guard predictiveIsServed, isSceneActive, !showSidebar, activeRoomSurface == nil,
              let sessionID = activeSessionId, !sessionID.isEmpty,
              composerChatOnScreen == .live(sessionID),
              !isBusy, !turnState.isRunning, !isVoiceInUse,
              let last = messages.predictiveReply else { return nil }
        return PredictiveStore.Anchor(sessionID: sessionID, messageID: last.id)
    }

    /// On each change of the open chat, the scene and the turn
    /// (updateChatOnScreen): the row follows what is on screen, and a new
    /// reply is asked about.
    /// `fresh`: the screen changed for the user (a new reply, the chat
    /// opened or back in front), so the idle time starts over. A turn that
    /// ended without a reply of its own returns to the reply it left.
    func updatePredictiveScreen(fresh: Bool = true) {
        // Left the chat Hermes was following up in (another chat, the
        // sidebar, a room, Conduit in the background): its reply is no
        // longer watched, so it neither holds pushes nor gets the tag.
        if let turn = shownChat.predictiveFollowUpTurn,
           turn.sessionID != activeSessionId || !isSceneActive || showSidebar || activeRoomSurface != nil {
            shownChat.predictiveFollowUpTurn = nil
            shownChat.predictiveFollowUpQueued = false
        }
        let anchor = predictiveAnchor
        let previous = predictive.screen
        predictive.setScreen(anchor)
        guard anchor != previous else { return }
        stopPredictiveFollowUpClock()
        guard let anchor else { return }
        // Back on screen: the idle time counts from now.
        if fresh || shownChat.predictiveFollowUp.anchor != anchor { shownChat.predictiveFollowUp.idleSince = Date() }
        requestPredictedReplies(for: anchor)
        startPredictiveFollowUpClock(for: anchor)
    }

    /// A turn settled. `isReply`: it ended in a reply of its own, not a
    /// system notice merged into the last row.
    func predictiveTurnSettled(sessionId: String, isReply: Bool = true) {
        if let turn = shownChat.predictiveFollowUpTurn, turn.sessionID == sessionId,
           shownChat.predictiveFollowUpQueued || shownChat.predictiveFollowUpSending {
            // The turn the follow-up waited behind: the next one is Hermes'.
            shownChat.predictiveFollowUpQueued = false
            if shownChat.predictiveFollowUpSending { shownChat.predictiveFollowUpAheadEnded = true }
            shownChat.predictiveFollowUpTurn = (sessionId, turn.why, messages.predictiveTail?.id)
        } else if let turn = shownChat.predictiveFollowUpTurn, turn.sessionID == sessionId,
                  let queuedAt = shownChat.predictiveFollowUpQueuedAt,
                  Self.messagesSentAhead(after: turn.after, before: queuedAt, noted: shownChat.predictiveFollowUpUnreadMessages,
                                         in: messages) > shownChat.predictiveFollowUpTurnsAhead {
            // A message someone sent before the hidden prompt was queued
            // (another client's, ahead of it) wrote this reply, not Hermes on
            // its own: the follow-up's turn is still to come, up to a few
            // turns on. One sent later runs after the follow-up. `after`
            // stays put: each such message's reply is counted off once, in
            // whatever order its row and the replies arrived.
            // A turn that ends in a notice counts too: it answered their
            // message, not the hidden prompt.
            shownChat.predictiveFollowUpTurnsAhead += 1
            if shownChat.predictiveFollowUpTurnsAhead > Self.predictiveFollowUpMaximumTurnsAhead {
                shownChat.predictiveFollowUpTurn = nil
            }
        } else if let turn = shownChat.predictiveFollowUpTurn, turn.sessionID == sessionId,
                  shownChat.predictiveFollowUpUnreadMessages.contains(where: { row in !messages.contains { $0.rowId == row } })
                    || turn.after.map({ id in !messages.contains { $0.id == id } }) == true {
            // Someone sent a message elsewhere that the chat hasn't read yet,
            // or the row the follow-up was sent after is gone (a reload):
            // whose reply this is can't be told, so nothing is tagged.
            shownChat.predictiveFollowUpTurn = nil
        } else if let turn = shownChat.predictiveFollowUpTurn, turn.sessionID == sessionId {
            shownChat.predictiveFollowUpTurn = nil
            // Only a reply the turn wrote: a [SILENT] one leaves no row, and
            // a system notice isn't Hermes following up.
            if isReply, let reply = messages.predictiveReply, reply.id != turn.after {
                predictive.noteFollowUp(messageID: reply.id, why: turn.why)
                objectWillChange.send()
            }
        }
        // The reply on screen ended now only when this turn wrote it.
        if isReply, let anchor = predictiveAnchor, anchor.sessionID == sessionId {
            shownChat.predictiveReplyEnded = (anchor, Date())
        }
        updatePredictiveScreen(fresh: isReply)
    }

    /// Turns someone else's message can run ahead of a queued follow-up
    /// before Conduit stops waiting for its reply.
    static let predictiveFollowUpMaximumTurnsAhead = 3

    /// Messages people sent before `queuedAt` that sit after `after`, or
    /// that another client sent while the follow-up waited (`noted` row
    /// ids, read in before the turn it waited behind ended): each runs
    /// ahead of the hidden prompt, which leaves no row. A row `after` no
    /// longer names (the chat reloaded) proves nothing.
    static func messagesSentAhead(after id: String?, before queuedAt: Date, noted: Set<Int> = [],
                                  in messages: [ChatMessage]) -> Int {
        var start = 0
        if let id {
            start = messages.lastIndex(where: { $0.id == id }).map { $0 + 1 } ?? messages.count
        }
        return messages.indices.filter { index in
            let message = messages[index]
            guard index >= start || message.rowId.map(noted.contains) == true,
                  message.role == .user,
                  let sent = MessageTimestampFormatter.date(from: message.timestamp) else { return false }
            return sent <= queuedAt
        }.count
    }

    /// Stops watching for the follow-up's reply: nothing is tagged or held.
    func stopWaitingForPredictiveFollowUp() {
        shownChat.predictiveFollowUpTurn = nil
        shownChat.predictiveFollowUpQueued = false
        shownChat.predictiveFollowUpSending = false
        shownChat.predictiveFollowUpAheadEnded = false
        shownChat.predictiveFollowUpTurnsAhead = 0
        shownChat.predictiveFollowUpQueuedAt = nil
        shownChat.predictiveFollowUpUnreadMessages = []
        shownChat.predictiveFollowUpSend &+= 1
    }

    /// Another client sent a message in the chat Hermes is following up
    /// in: until its row is read, a reply ending may be its.
    func notePredictiveFollowUpMessageElsewhere(sessionId: String, rowId: Int?) {
        guard shownChat.predictiveFollowUpTurn?.sessionID == sessionId else { return }
        // No row id: never found, so the follow-up's tag stops for good.
        shownChat.predictiveFollowUpUnreadMessages.insert(rowId ?? -1)
    }

    /// A turn failed or was interrupted: a follow-up it carried is over,
    /// with nothing to tag.
    func predictiveTurnEnded(sessionId: String) {
        if shownChat.predictiveFollowUpTurn?.sessionID == sessionId {
            // The turn ahead of a queued follow-up ending leaves the follow-up to run.
            if shownChat.predictiveFollowUpQueued || shownChat.predictiveFollowUpSending {
                shownChat.predictiveFollowUpQueued = false
                if shownChat.predictiveFollowUpSending { shownChat.predictiveFollowUpAheadEnded = true }
                shownChat.predictiveFollowUpTurn?.after = messages.predictiveTail?.id
            } else if let turn = shownChat.predictiveFollowUpTurn, let queuedAt = shownChat.predictiveFollowUpQueuedAt,
                      Self.messagesSentAhead(after: turn.after, before: queuedAt, noted: shownChat.predictiveFollowUpUnreadMessages,
                                             in: messages) > shownChat.predictiveFollowUpTurnsAhead {
                // A message queued ahead of it failed: the follow-up still runs.
                shownChat.predictiveFollowUpTurnsAhead += 1
                if shownChat.predictiveFollowUpTurnsAhead > Self.predictiveFollowUpMaximumTurnsAhead {
                    shownChat.predictiveFollowUpTurn = nil
                }
            } else {
                shownChat.predictiveFollowUpTurn = nil
            }
        }
        updatePredictiveScreen(fresh: false)
    }

    // MARK: - Asking

    /// Asks the plugin. It throws when it can't answer (no connection, an
    /// error, too slow): guesses then show nothing, and a follow-up check
    /// reads the error (checkPredictiveFollowUp).
    /// Where a question goes: the dashboard on screen's bridge and path, or
    /// a kept chat's own dashboard's (stage 4c), read before any await.
    func predictiveTarget(profile: String, keptChat: BackgroundChat? = nil) -> (bridge: DashboardTicketBridge?, path: String) {
        let read = { (bridge: self.dashboardTicketBridge,
                      path: DashboardPath.withProfile(Predictive.path, profile: profile, parameter: self.notifierPlugin.dashboardProfileParameter)) }
        return keptChat.map { readingKeptChatRuntime($0, read) } ?? read()
    }

    /// `keptChat`: asked of that kept chat's own dashboard (stage 4c).
    func askPredictive(_ body: [String: Any], profile: String, wait: TimeInterval,
                       keptChat: BackgroundChat? = nil) async throws -> [String: Any] {
        if let predictiveSender { return try await predictiveSender(body) }
        let target = predictiveTarget(profile: profile, keptChat: keptChat)
        guard let bridge = target.bridge else { throw DashboardTicketBridgeError.notReady }
        let path = target.path
        return try await bridge.requestJSON(
            path: path, method: "POST", body: body,
            timeoutMilliseconds: Int((wait + 2) * 1_000)
        )
    }

    /// Suggested replies for `anchor`, asked once per reply. Returns the ask,
    /// which ends once its answer is shown or dropped (nil: nothing asked).
    @discardableResult
    func requestPredictedReplies(for anchor: PredictiveStore.Anchor, again: Bool = false) -> Task<Void, Never>? {
        guard Predictive.repliesEnabled(), !predictive.hiddenSessions.contains(anchor.sessionID),
              again || shownChat.predictiveRepliesAsked != anchor else { return nil }
        shownChat.predictiveRepliesAsked = anchor
        let count = Predictive.replyCount()
        let instructions = predictiveInstructions(.replies)
        let body = Predictive.body(
            kind: .replies, sessionID: anchor.sessionID, count: count,
            language: ChatStepSummaries.languageName, model: Predictive.model(), wait: Predictive.repliesWait,
            instructions: instructions
        )
        let profile = activeProfile
        let generation = shownChat.predictiveGeneration
        return Task { [weak self] in
            guard let answer = try? await self?.askPredictive(body, profile: profile, wait: Predictive.repliesWait),
                  let self, self.shownChat.predictiveGeneration == generation, Predictive.repliesEnabled(),
                  self.predictiveAnchor == anchor, self.predictiveInstructions(.replies) == instructions else { return }
            let guesses = Array(Predictive.guesses(answer["replies"]).prefix(count))
            guard !guesses.isEmpty else { return }
            self.predictive.showReplies(guesses, for: anchor)
        }
    }

    /// The row's ⋯ > Refresh. Returns the ask (nil: nothing asked).
    @discardableResult
    func refreshPredictions() -> Task<Void, Never>? {
        guard let anchor = predictiveAnchor else { return nil }
        if predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return requestPredictedReplies(for: anchor, again: true)
        } else {
            shownChat.predictiveDraftAsked = nil
            return askAboutDraft(predictive.draft, sessionID: anchor.sessionID)
        }
    }

    /// The row's ⋯ > Hide for this chat.
    func hidePredictionsInOpenChat() {
        guard let sessionID = activeSessionId else { return }
        predictive.hide(sessionID: sessionID)
        shownChat.predictivePauseTask?.cancel()
        shownChat.predictivePauseTask = nil
        stopPredictiveFollowUpClock()
    }

    // MARK: - While I pause

    /// The composer's text changed: typing folds the row, stops the
    /// follow-up clock and, once it pauses, asks about the draft.
    func predictiveDraftChanged(_ text: String) {
        let wasEmpty = predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        predictive.draftChanged(text)
        shownChat.predictivePauseTask?.cancel()
        shownChat.predictivePauseTask = nil
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // An emptied composer starts a new draft, asked about afresh.
        if isEmpty { shownChat.predictiveDraftAsked = nil }
        if !isEmpty || !wasEmpty {
            // Writing is the opposite of sitting idle: the clock starts over
            // once the composer is empty again.
            shownChat.predictiveFollowUp.idleSince = Date()
            stopPredictiveFollowUpClock()
            if isEmpty, let anchor = predictiveAnchor { startPredictiveFollowUpClock(for: anchor) }
        }
        guard Predictive.pauseEnabled(), predictiveIsServed, !isEmpty, !text.hasPrefix("/"),
              text.trimmingCharacters(in: .whitespacesAndNewlines).count >= Predictive.minimumDraftCharacters,
              Predictive.fitsQuestion(text),
              let sessionID = activeSessionId, !sessionID.isEmpty,
              shownChat.predictiveDraftAsked?.sessionID != sessionID || shownChat.predictiveDraftAsked?.draft != text,
              !predictive.hiddenSessions.contains(sessionID), !isBusy, !turnState.isRunning,
              !isVoiceInUse else { return }
        let delay = Predictive.pauseDelay()
        shownChat.predictivePauseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            // Still on, shown and on screen: a draft is never asked about
            // once the switch is off, the chat hidden or covered.
            guard let self, self.predictive.draft == text, self.activeSessionId == sessionID,
                  !self.isBusy, !self.turnState.isRunning, Predictive.pauseEnabled(), self.predictiveIsServed,
                  !self.predictive.hiddenSessions.contains(sessionID), self.isSceneActive, !self.showSidebar,
                  self.activeRoomSurface == nil, self.composerChatOnScreen == .live(sessionID),
                  !self.isVoiceInUse else { return }
            self.askAboutDraft(text, sessionID: sessionID)
        }
    }

    /// Asks about `draft` once. The answer counts while it comes within
    /// the wait and the draft still starts with what was asked. Returns the
    /// ask (nil: nothing asked).
    @discardableResult
    private func askAboutDraft(_ draft: String, sessionID: String) -> Task<Void, Never>? {
        // Over the plugin's limit, Refresh included (issue 1670). Asked once
        // per draft in each chat.
        guard Predictive.fitsQuestion(draft),
              shownChat.predictiveDraftAsked?.sessionID != sessionID || shownChat.predictiveDraftAsked?.draft != draft else { return nil }
        shownChat.predictiveDraftAsked = (sessionID, draft)
        let instructions = predictiveInstructions(.draft)
        let body = Predictive.body(
            kind: .draft, sessionID: sessionID, count: Predictive.replyCount(), draft: draft,
            language: ChatStepSummaries.languageName, model: Predictive.model(), wait: Predictive.draftWait,
            instructions: instructions
        )
        let profile = activeProfile
        let asked = Date()
        let generation = shownChat.predictiveGeneration
        // Not cancelled by more typing: an answer for the start of the draft
        // still offers the rest of a continuation the user is typing.
        return Task { [weak self] in
            guard let answer = try? await self?.askPredictive(body, profile: profile, wait: Predictive.draftWait),
                  let self, self.shownChat.predictiveGeneration == generation, self.activeSessionId == sessionID,
                  self.predictiveInstructions(.draft) == instructions,
                  Date().timeIntervalSince(asked) <= Predictive.draftWait + 1 else { return }
            self.predictive.showDraftGuesses(
                next: Predictive.guesses(answer["next"]),
                replies: Array(Predictive.guesses(answer["replies"]).prefix(Predictive.replyCount())),
                for: draft
            )
        }
    }

    // MARK: - Hermes follows up

    /// Starts (or resumes) the checks for `anchor`'s reply, while the
    /// switch is on and Hermes hasn't spent its follow-up on the user's
    /// last message.
    func startPredictiveFollowUpClock(for anchor: PredictiveStore.Anchor) {
        guard Predictive.followUpEnabled(), predictiveIsServed, client?.gatewayRefusesHiddenPrompts != true,
              !predictive.hiddenSessions.contains(anchor.sessionID),
              predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if shownChat.predictiveFollowUp.anchor != anchor {
            let spent = shownChat.predictiveFollowUp.spentOn
            shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor, spentOn: spent)
        }
        guard !shownChat.predictiveFollowUp.stopped, shownChat.predictiveFollowUp.checks < Predictive.maximumChecks,
              shownChat.predictiveFollowUp.spentOn != predictiveUserMessageKey(anchor.sessionID),
              // A follow-up still waiting its turn here: another can't be
              // told from it.
              shownChat.predictiveFollowUpTurn?.sessionID != anchor.sessionID else { return }
        let due = predictiveFollowUpDue
        shownChat.predictiveFollowUpTask?.cancel()
        shownChat.predictiveFollowUpTask = Task { [weak self] in
            let wait = max(0, due.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            await self?.checkPredictiveFollowUp(for: anchor)
        }
    }

    /// When the next check is due: the chosen wait from when the chat was
    /// last idle again, or the time Hermes (or a busy host) set, whichever is
    /// later, so writing or coming back meanwhile starts the wait over.
    var predictiveFollowUpDue: Date {
        let idleDue = shownChat.predictiveFollowUp.idleSince.addingTimeInterval(TimeInterval(Predictive.followUpDelay()))
        return shownChat.predictiveFollowUp.nextCheck.map { max($0, idleDue) } ?? idleDue
    }

    func stopPredictiveFollowUpClock() {
        shownChat.predictiveFollowUpTask?.cancel()
        shownChat.predictiveFollowUpTask = nil
    }

    /// The chat and its user's last message, as a follow-up is spent on it.
    private func predictiveUserMessageKey(_ sessionID: String) -> String {
        "\(sessionID)|\(messages.last(where: { $0.role == .user })?.id ?? "")"
    }

    /// One check: asks whether Hermes wants a turn, with what Conduit
    /// measured, and sends the hidden turn or waits as Hermes asked.
    func checkPredictiveFollowUp(for anchor: PredictiveStore.Anchor) async {
        guard predictiveAnchor == anchor, shownChat.predictiveFollowUp.anchor == anchor,
              Predictive.followUpEnabled(),
              predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        shownChat.predictiveFollowUp.checks += 1
        let now = Date()
        let ended = shownChat.predictiveReplyEnded.flatMap { $0.anchor == anchor ? $0.at : nil }
            ?? messages.predictiveReply.flatMap { Predictive.date(fromTimestamp: $0.timestamp) }
            ?? shownChat.predictiveFollowUp.idleSince
        let facts = Predictive.TurnFacts(
            lastReplySeconds: Int(now.timeIntervalSince(ended)),
            onScreenSeconds: Int(now.timeIntervalSince(shownChat.predictiveFollowUp.idleSince)),
            check: shownChat.predictiveFollowUp.checks,
            localTime: Predictive.localTime(now)
        )
        let instructions = predictiveInstructions(.turn)
        let body = Predictive.body(
            kind: .turn, sessionID: anchor.sessionID, count: 1, facts: facts,
            language: ChatStepSummaries.languageName, model: Predictive.model(), wait: Predictive.turnWait,
            instructions: instructions
        )
        let generation = shownChat.predictiveGeneration
        let asked: Result<[String: Any], Error>
        do {
            asked = .success(try await askPredictive(body, profile: activeProfile, wait: Predictive.turnWait))
        } catch {
            asked = .failure(error)
        }
        // Still the same reply on screen, nobody writing, nothing started,
        // the switch still on and the chat not hidden meanwhile.
        guard !Task.isCancelled, shownChat.predictiveGeneration == generation, predictiveAnchor == anchor, shownChat.predictiveFollowUp.anchor == anchor,
              Predictive.followUpEnabled(), !predictive.hiddenSessions.contains(anchor.sessionID),
              predictive.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Decided under instructions since edited: asked again with the new
        // ones after the shortest wait, within the reply's checks.
        guard predictiveInstructions(.turn) == instructions else {
            if shownChat.predictiveFollowUp.checks < Predictive.maximumChecks {
                shownChat.predictiveFollowUp.nextCheck = Date().addingTimeInterval(TimeInterval(Predictive.askAgainRange.lowerBound))
                startPredictiveFollowUpClock(for: anchor)
            } else {
                shownChat.predictiveFollowUp.stopped = true
            }
            return
        }
        let answer: [String: Any]
        switch asked {
        case .success(let value):
            answer = value
        case .failure(let error):
            // The host busy for a while (a guess for this chat still running,
            // too many at once), too slow, or the connection down: asked again
            // after the shortest wait Hermes may ask for, within the reply's
            // checks. Anything else (the chat closed on the host, a refusal)
            // won't change for this reply (#1669).
            if DictationUploadRetry.isTransient(error), shownChat.predictiveFollowUp.checks < Predictive.maximumChecks {
                shownChat.predictiveFollowUp.nextCheck = Date().addingTimeInterval(TimeInterval(Predictive.askAgainRange.lowerBound))
                startPredictiveFollowUpClock(for: anchor)
            } else {
                shownChat.predictiveFollowUp.stopped = true
            }
            return
        }
        let decision = Predictive.turnAnswer(answer)
        if decision.takeTurn, let nudge = decision.nudge {
            shownChat.predictiveFollowUp.spentOn = predictiveUserMessageKey(anchor.sessionID)
            shownChat.predictiveFollowUp.stopped = true
            // Its own task: the turn starting stops the follow-up clock,
            // and that must not cancel the send it started.
            Task { [weak self] in
                await self?.sendPredictiveFollowUp(nudge, why: decision.why, sessionID: anchor.sessionID, generation: generation)
            }
        } else if let again = decision.askAgain, shownChat.predictiveFollowUp.checks < Predictive.maximumChecks {
            shownChat.predictiveFollowUp.nextCheck = Date().addingTimeInterval(TimeInterval(again))
            startPredictiveFollowUpClock(for: anchor)
        } else {
            shownChat.predictiveFollowUp.stopped = true
        }
    }

    /// The hidden turn: Hermes sees it, the chat doesn't show it, and its
    /// reply wears "Hermes followed up".
    private func sendPredictiveFollowUp(_ nudge: String, why: String, sessionID: String, generation: Int) async {
        // One follow-up waiting in this chat at a time: a second would
        // restart the count of messages queued ahead of the first.
        guard shownChat.predictiveGeneration == generation, shownChat.predictiveFollowUpTurn?.sessionID != sessionID else { return }
        // Still watched: the chat on screen, not covered, Conduit in front.
        guard let client, activeSessionId == sessionID, !isBusy, !turnState.isRunning,
              isSceneActive, !showSidebar, activeRoomSurface == nil, composerChatOnScreen == .live(sessionID),
              !isVoiceInUse, Predictive.followUpEnabled(), !predictive.hiddenSessions.contains(sessionID) else {
            // Not sent: the user's message keeps its follow-up, checked
            // again when the chat is back on screen.
            shownChat.predictiveFollowUp.spentOn = nil
            shownChat.predictiveFollowUp.stopped = false
            return
        }
        shownChat.predictiveFollowUpTurn = (sessionID, why, messages.predictiveTail?.id)
        shownChat.predictiveFollowUpTurnsAhead = 0
        shownChat.predictiveFollowUpQueuedAt = nil
        shownChat.predictiveFollowUpUnreadMessages = []
        shownChat.predictiveFollowUpSend &+= 1
        let send = shownChat.predictiveFollowUpSend
        let sentAt = Date()
        shownChat.predictiveFollowUpSending = true
        shownChat.predictiveFollowUpAheadEnded = false
        predictive.clear()
        // A follow-up that leaves no reply of its own ([SILENT], steered)
        // brings the same reply back: its guesses are asked for again.
        shownChat.predictiveRepliesAsked = nil
        do {
            let outcome = try await client.sendPrompt(sessionID, text: nudge, hidden: true)
            // Forgotten meanwhile (sign-out), or stopped waiting (a
            // reconnect) with maybe another follow-up sent since: nothing
            // of it is kept.
            guard shownChat.predictiveGeneration == generation, shownChat.predictiveFollowUpSend == send else { return }
            shownChat.predictiveFollowUpSending = false
            // A turn running meanwhile took it in: there's no reply of its
            // own to mark. A queued one runs as its own next turn.
            if outcome == .steered || outcome == .redirected { shownChat.predictiveFollowUpTurn = nil }
            // Queued behind a turn that already ended on the way: the next
            // turn to end is Hermes'.
            let queued = outcome == .queued && shownChat.predictiveFollowUpTurn != nil
            shownChat.predictiveFollowUpQueued = queued && !shownChat.predictiveFollowUpAheadEnded
            shownChat.predictiveFollowUpQueuedAt = queued ? sentAt : nil
        } catch {
            guard shownChat.predictiveGeneration == generation, shownChat.predictiveFollowUpSend == send else { return }
            shownChat.predictiveFollowUpSending = false
            // Nothing reached Hermes (a gateway without hidden prompts stops
            // the checks for good): the user's message keeps its follow-up.
            shownChat.predictiveFollowUpTurn = nil
            shownChat.predictiveFollowUp.spentOn = nil
            // Checked again later, unless the gateway takes no hidden prompts.
            shownChat.predictiveFollowUp.stopped = client.gatewayRefusesHiddenPrompts
        }
        // Its reply lands while the user watches: no push for it.
        updateChatOnScreen()
    }
}

@MainActor
extension AppState {
    /// Settings > Chat > Predictive's host line: the fast model, if the
    /// profile names one, and today's count. Nil without the plugin route.
    func loadPredictiveHostStatus() async -> Predictive.HostStatus? {
        guard predictiveIsServed, predictiveSender == nil, let bridge = dashboardTicketBridge else { return nil }
        let path = DashboardPath.withProfile(Predictive.path, profile: activeProfile, parameter: notifierPlugin.dashboardProfileParameter)
        guard let answer = try? await bridge.requestJSON(path: path, timeoutMilliseconds: 8_000) else { return nil }
        let model = (answer["fast_model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Predictive.HostStatus(fastModel: model, today: (answer["today"] as? NSNumber)?.intValue ?? 0)
    }
}
