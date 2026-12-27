//
//  AppState+StreamingText.swift
//  Conduit
//
//  Publishing a turn's streamed text and reasoning to the transcript:
//  coalesced publishes, completion, partials and interim commentary.
//  Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Publishing streamed text and reasoning

    /// A reasoning delta belongs exactly where Hermes emitted it. Gateways can
    /// send either deltas or repeated cumulative snapshots, so merge both into
    /// one live card rather than creating duplicate thinking boxes. The first
    /// delta of a segment mounts the live projection immediately so the
    /// thinking box appears promptly; every later delta coalesces through
    /// `reasoningBuffer` and republishes the PROJECTION at display cadence.
    /// The settled transcript is touched only once per segment, at the
    /// boundary commit.
    ///
    /// A provider's stray newline between two steps says nothing: whitespace
    /// alone opens no card, nor does it count as the turn's reasoning, so a
    /// completion that carries the real trace still shows it (issue 5455).
    /// It waits in the buffer: words that follow keep it as their spacing.
    func appendReasoning(_ text: String) {
        guard !text.isEmpty else { return }
        shownChat.reasoningBuffer = mergedReasoning(
            existing: shownChat.reasoningBuffer,
            incoming: text
        )
        guard shownChat.activeReasoningMessageId != nil else {
            guard MessageNormalizer.hasWords(shownChat.reasoningBuffer) else { return }
            shownChat.receivedReasoningForCurrentTurn = true
            let id = "reasoning-\(Date().timeIntervalSince1970)"
            shownChat.activeReasoningMessageId = id
            TranscriptPerf.note(.reasoningProjectionPublish)
            liveReasoningSegment = LiveReasoningSegment(
                id: id,
                timestamp: Self.localTimestamp(),
                content: shownChat.reasoningBuffer
            )
            return
        }
        scheduleReasoningPublish()
    }

    private func scheduleReasoningPublish() {
        guard !liveRowsHidden, !shownChat.hasScheduledReasoningPublish else { return }
        shownChat.hasScheduledReasoningPublish = true
        let cardID = shownChat.activeReasoningMessageId

        shownChat.reasoningPublishTask = Task { @MainActor [weak self] in
            do {
                // Reasoning updates republish the live projection at this
                // cadence; an expanded ThinkingCard restyles its attributed
                // text and remeasures a growing height on every commit, so
                // ~20 fps keeps the stream readable while leaving the main
                // actor free between layout passes.
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }

            guard !Task.isCancelled, let self else { return }
            self.shownChat.hasScheduledReasoningPublish = false
            self.shownChat.reasoningPublishTask = nil
            self.publishReasoningBuffer(liveCardID: cardID)
        }
    }

    /// Stale publish tasks are structurally inert: once a boundary or session
    /// switch has ended the live card, the captured id no longer matches, so
    /// nothing can mutate a finalized or replaced transcript.
    private func publishReasoningBuffer(liveCardID: String?) {
        guard let liveCardID, liveCardID == shownChat.activeReasoningMessageId,
              var segment = liveReasoningSegment, segment.id == liveCardID,
              segment.content != shownChat.reasoningBuffer else { return }
        TranscriptPerf.note(.reasoningProjectionPublish)
        segment.content = shownChat.reasoningBuffer
        liveReasoningSegment = segment
    }

    /// Publish any coalesced reasoning into the live projection immediately.
    /// Non-boundary callers (the sidebar closing) keep the segment streaming;
    /// boundary callers need `settleReasoningSegmentIntoTranscript()`.
    ///
    /// Internal (not private) as the deterministic test seam: performance
    /// fixtures flush each fed delta through this SAME production path, so
    /// a measured window contains exactly the publications the deltas imply
    /// instead of racing the ~50 ms coalescing task's scheduler timing.
    func flushReasoningPublish() {
        shownChat.reasoningPublishTask?.cancel()
        shownChat.reasoningPublishTask = nil
        shownChat.hasScheduledReasoningPublish = false
        publishReasoningBuffer(liveCardID: shownChat.activeReasoningMessageId)
    }

    /// Commit the live reasoning segment into the settled transcript EXACTLY
    /// ONCE at a semantic boundary: tool card, completion, error,
    /// interruption, or a new turn. `explicitContent` supersedes the buffered
    /// text (the completion-carried trace replaces what streamed, exactly as
    /// it replaced the in-transcript card content before the projection
    /// existed). Paired with the boundary's `resetReasoning*` call, this
    /// preserves the pre-projection transcript shape: the card is in
    /// `messages`, complete, and no stale publish can touch it afterwards.
    func settleReasoningSegmentIntoTranscript(explicitContent: String? = nil) {
        shownChat.reasoningPublishTask?.cancel()
        shownChat.reasoningPublishTask = nil
        shownChat.hasScheduledReasoningPublish = false

        func commit(id: String, timestamp: String, content: String) {
            // Nor does a completion's trace of only whitespace leave a card.
            guard MessageNormalizer.hasWords(content) else { return }
            // Commit and the projection clear below must stay in ONE
            // transaction: ChatView relies on the committed row's id equaling
            // the live segment's id for a seamless live→settled transition —
            // splitting them would transiently duplicate ids in the
            // LazyVStack. The card keeps its mount timestamp; `author`
            // reflects the profile at settle time (indistinguishable unless
            // the profile switches mid-stream).
            TranscriptPerf.note(.reasoningTranscriptMutation)
            var settled = ChatMessage(
                id: id,
                role: .reasoning,
                content: content,
                timestamp: timestamp,
                author: actingProfile
            )
            settled.stepDuration = ChatStepTiming.elapsed(from: timestamp, to: Date())
            messages.append(settled)
            shownChat.reasoningBuffer = ""
            shownChat.activeReasoningMessageId = nil
            liveReasoningSegment = nil
        }

        if let segment = liveReasoningSegment, shownChat.activeReasoningMessageId == segment.id {
            commit(id: segment.id, timestamp: segment.timestamp, content: explicitContent ?? shownChat.reasoningBuffer)
        } else if let text = explicitContent {
            commit(
                id: "reasoning-\(Date().timeIntervalSince1970)",
                timestamp: Self.localTimestamp(),
                content: text
            )
        } else if liveReasoningSegment == nil {
            // Whitespace that no words followed isn't the next thought's.
            shownChat.reasoningBuffer = ""
        }
    }

    /// End the active reasoning SEGMENT without publishing. Used at tool
    /// boundaries: the tool card ends the current thinking card, but the
    /// assistant TURN continues — reasoning may resume in a fresh segment, and
    /// reasoning already streamed this turn still counts at completion.
    func resetReasoningSegment() {
        shownChat.reasoningPublishTask?.cancel()
        shownChat.reasoningPublishTask = nil
        shownChat.hasScheduledReasoningPublish = false
        shownChat.reasoningBuffer = ""
        shownChat.activeReasoningMessageId = nil
        liveReasoningSegment = nil
    }

    /// Restore the ENTIRE per-turn reasoning state machine to its initial
    /// condition. Used when the turn or transcript itself is being replaced
    /// (message boundaries, completion, disconnect, session switch): the old
    /// card must not receive further updates — including from an in-flight
    /// publish — and the next turn's completion-carried reasoning must not
    /// look already-streamed.
    func resetReasoningTurn() {
        resetReasoningSegment()
        shownChat.receivedReasoningForCurrentTurn = false
    }

    private func mergedReasoning(existing: String, incoming: String) -> String {
        guard !existing.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return existing }
        if incoming.hasPrefix(existing) { return incoming }
        if existing.hasSuffix(incoming) { return existing }
        return existing + incoming
    }

    /// Completion sometimes carries the full reasoning trace as well as the
    /// deltas. Prefer that complete value without duplicating an already
    /// streamed card; gateways that only provide completion still get a card
    /// immediately before their final answer. Completion is a boundary: the
    /// trace commits straight into the settled transcript rather than the
    /// live projection. Reachable only when nothing streamed this turn (the
    /// caller gates on `receivedReasoningForCurrentTurn`), so there is never
    /// a live segment to supersede here — `explicitContent` always mounts a
    /// fresh settled card.
    private func finalizeReasoning(_ text: String) {
        guard !text.isEmpty else { return }
        settleReasoningSegmentIntoTranscript(explicitContent: text)
    }

    func scheduleStreamingPublish() {
        guard !liveRowsHidden, !shownChat.hasScheduledStreamingPublish else { return }
        shownChat.hasScheduledStreamingPublish = true

        shownChat.streamingPublishTask = Task { [weak self] in
            do {
                // Coalesce raw deltas just enough to avoid invalidating the
                // transcript for every WebSocket frame. Character pacing is
                // owned by StreamingText after this projection is published.
                try await Task.sleep(for: .milliseconds(33))
            } catch {
                return
            }

            guard !Task.isCancelled, let self else { return }
            let projectedText = self.shownChat.streamingBuffer
            self.shownChat.lastStreamingPublishBurst = max(
                projectedText.count - self.streamingText.count,
                0
            )
            self.shownChat.lastStreamingPublishDate = Date()
            self.streamingText = projectedText
            self.shownChat.hasScheduledStreamingPublish = false
            self.shownChat.streamingPublishTask = nil
        }
    }

    func scheduleStreamingCompletion(
        sessionId: String,
        messageId: String?,
        content: String?,
        reasoning: String?,
        alreadyShown: Bool = false,
        turnFailure: TurnFailure? = nil
    ) {
        // messageComplete is a semantic boundary: the thinking card must show
        // its full buffered reasoning immediately, not one cadence later.
        settleReasoningSegmentIntoTranscript()
        shownChat.streamingCompletionTask?.cancel()
        shownChat.streamingPublishTask?.cancel()
        shownChat.streamingPublishTask = nil
        shownChat.hasScheduledStreamingPublish = false

        let finalProjection: String
        let finalContent: String
        let hasPartials = messages.contains { $0.role == .partial }
        // A kept send settled the ended turn's reply into rows and emptied
        // the buffer. Its completion with no words of its own finalizes that
        // reply, not a blank or the new turn's streaming words (#4122 review).
        let hasWords = !(content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let settledReply = hasWords ? nil : shownChat.settledReplyAwaitingCompletion
        // Consumed either way: a later completion must not reuse it.
        shownChat.settledReplyAwaitingCompletion = nil
        let settlesSettledReply = settledReply != nil
        finalContent = settlesSettledReply ? settledReply! : content ?? shownChat.streamingBuffer
        let shownRowID = alreadyShown
            ? shownChat.interimRowID.flatMap { id in messages.contains { $0.id == id } ? id : nil }
            : nil
        // Text already on screen as an interim row is not drawn again as the
        // tail, nor a reply this turn already shows as a row (issue 4430).
        let showsTwin = turnFailure == nil && !hasPartials && shownRowID == nil
            && sameTurnReplyIndex(role: .assistant, content: finalContent) != nil
        finalProjection = settlesSettledReply || showsTwin
            ? ""
            : hasPartials || shownRowID != nil ? shownChat.streamingBuffer : finalContent
        let newlyPublishedCharacters = max(finalProjection.count - streamingText.count, 0)
        let recentPublishBurst: Int
        if let lastStreamingPublishDate = shownChat.lastStreamingPublishDate,
           Date().timeIntervalSince(lastStreamingPublishDate) < 0.25 {
            recentPublishBurst = shownChat.lastStreamingPublishBurst
        } else {
            recentPublishBurst = 0
        }
        let charactersToDrain = max(newlyPublishedCharacters, recentPublishBurst)
        if !finalProjection.isEmpty {
            streamingText = finalProjection
        } else if showsTwin {
            streamingText = ""
        }
        shownChat.pendingStreamingCompletion = PendingStreamingCompletion(
            sessionId: sessionId,
            messageId: messageId,
            finalContent: finalContent,
            reasoning: reasoning,
            shownRowID: shownRowID,
            keepsTurnState: settlesSettledReply,
            turnFailure: turnFailure
        )
        // The gateway turn is complete immediately; only its final visual tail
        // remains buffered. This keeps Send/Stop/Steer state truthful. A
        // settled reply's late completion leaves the current turn alone.
        if !settlesSettledReply { setRunning(false) }
        // A chat left mid-reply shows no tail to drain: its reply settles
        // now, in its own state.
        guard actingOnChatOnScreen else {
            // A new turn's words already streaming aren't the settled reply's.
            let newTurnBuffer = settlesSettledReply ? shownChat.streamingBuffer : ""
            finalizePendingStreamingCompletion(cancelResponseHapticConclusion: false)
            if !newTurnBuffer.isEmpty {
                shownChat.streamingBuffer = newTurnBuffer
                streamingText = newTurnBuffer
            }
            return
        }

        // Completed streams use StreamingText's fast reveal batch. Keep enough
        // time for its per-character fade while capping the visual tail.
        let drainMilliseconds = min(
            1_200,
            max(180, Int((Double(charactersToDrain) / 540.0) * 1_000) + 180)
        )
        scheduleResponseHapticConclusion(after: drainMilliseconds)

        shownChat.streamingCompletionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(drainMilliseconds))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.activeSessionId == sessionId else { return }
            self.finalizePendingStreamingCompletion(cancelResponseHapticConclusion: false)
        }
    }

    /// A row of the current turn (after the user message that started it;
    /// a steer inside the turn doesn't) that already shows `content` in
    /// `role`, or nil. Never across turns: the same answer to two questions
    /// is two replies. Nil in a chat with no turn started by the user (a Bot
    /// Chat of job reports), where a repeated report is new.
    func sameTurnReplyIndex(role: MessageRole, content: String) -> Int? {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // A turn another device started whose message isn't drawn here
        // (the read pending, or given up on a host with no bounded tail):
        // the last user row is the turn before's, so nothing here is this
        // turn's (AppState+OneChatTwoDevices.swift).
        guard !text.isEmpty else { return nil }
        if actingOnChatOnScreen {
            guard turnElsewhereMessageReadID == nil, turnElsewhereMessageMissingIn != activeSessionId else { return nil }
        } else {
            // A kept chat's own (AppState+BesideChat.swift).
            guard !shownChat.keptTurnElsewhereMessageMissing else { return nil }
        }
        guard let userIndex = messages.lastIndex(where: \.startsATurn) else { return nil }
        let turn = messages.index(after: userIndex)
        guard turn < messages.endIndex else { return nil }
        return messages[turn...].lastIndex {
            $0.role == role && $0.historyCommentary == nil && $0.content.trimmingCharacters(in: .whitespacesAndNewlines) == text
        }
    }

    func finalizePendingStreamingCompletion(
        cancelResponseHapticConclusion: Bool = true
    ) {
        guard let pendingStreamingCompletion = shownChat.pendingStreamingCompletion else { return }
        if cancelResponseHapticConclusion, actingOnChatOnScreen {
            cancelPendingResponseHapticConclusion()
        }
        shownChat.streamingCompletionTask?.cancel()
        shownChat.streamingCompletionTask = nil
        shownChat.pendingStreamingCompletion = nil
        finalizeStreamingCompletion(
            sessionId: pendingStreamingCompletion.sessionId,
            messageId: pendingStreamingCompletion.messageId,
            finalContent: pendingStreamingCompletion.finalContent,
            reasoning: pendingStreamingCompletion.reasoning,
            shownRowID: pendingStreamingCompletion.shownRowID,
            keepsTurnState: pendingStreamingCompletion.keepsTurnState,
            turnFailure: pendingStreamingCompletion.turnFailure
        )
    }

    private func finalizeStreamingCompletion(
        sessionId: String,
        messageId: String?,
        finalContent: String,
        reasoning: String?,
        shownRowID: String? = nil,
        keepsTurnState: Bool = false,
        turnFailure: TurnFailure? = nil
    ) {
        // Reasoning that raced the drain window must not be discarded when
        // the pending completion finalizes.
        settleReasoningSegmentIntoTranscript()
        removeAllPartials()
        // Some gateways repeat the full trace in completion after already
        // emitting reasoning events. Use it only when streaming supplied no
        // reasoning so an existing card is not duplicated, nor one a read of
        // the chat brought in before this.
        if !shownChat.receivedReasoningForCurrentTurn, let reasoning, !reasoning.isEmpty,
           sameTurnReplyIndex(role: .reasoning, content: reasoning) == nil {
            finalizeReasoning(reasoning)
        }

        let firstTurnUserMessage = messages.first(where: { $0.role == .user })?.content
        let isFirstUserTurn = messages.filter { $0.role == .user }.count == 1
        let trimmedMessageID = messageId
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let resolvedMessageID = trimmedMessageID
            ?? "assistant-\(Date().timeIntervalSince1970)"
        let systemNotice = MessageNormalizer.systemNoticeText(fromText: finalContent)
        let displayContent = systemNotice ?? finalContent
        let displayRole: MessageRole = systemNotice == nil ? .assistant : .system
        // In-place finalization only for GATEWAY-SUPPLIED ids: a cross-surface
        // persisted advancement can merge the persisted row before the live
        // completion arrives, and the completion must finalize that row in
        // place instead of appending a twin. The timestamp fallback id is
        // minted locally per completion — matching on it could overwrite an
        // unrelated same-second completion — so it keeps the historical
        // append semantics.
        var settledRowIndex: Int?
        let isDistinctFailedCompletion = turnFailure != nil
            && trimmedMessageID != nil
            && messages.last?.id != trimmedMessageID
        if let trimmedMessageID,
           let existingIndex = messages.lastIndex(where: { $0.id == trimmedMessageID }) {
            if !displayContent.isEmpty {
                messages[existingIndex].content = displayContent
                messages[existingIndex].rawContent = systemNotice == nil ? nil : finalContent
            }
            settledRowIndex = existingIndex
        } else if let shownRowID,
                  let shownIndex = messages.lastIndex(where: { $0.id == shownRowID }) {
            // Hermes says this answer is the one its interim already showed.
            let shownText = displayContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !shownText.isEmpty, systemNotice == nil {
                messages[shownIndex].content = shownText
            }
            settledRowIndex = shownIndex
        } else if !displayContent.isEmpty, !isDistinctFailedCompletion,
                  let twinIndex = sameTurnReplyIndex(role: displayRole, content: displayContent) {
            // The same reply is already a row of this turn, above the tool
            // steps that ran after it (a persisted copy merged first, or an
            // interim Hermes didn't name): settle onto it, never a second
            // copy below the steps (issue 4430).
            settledRowIndex = twinIndex
        } else if !displayContent.isEmpty,
                  (isDistinctFailedCompletion || messages.last?.historyCommentary != nil
                    || messages.last?.role != displayRole || messages.last?.content != displayContent) {
            messages.append(ChatMessage(
                id: resolvedMessageID,
                role: displayRole,
                content: displayContent,
                rawContent: systemNotice == nil ? nil : finalContent,
                timestamp: Self.localTimestamp(),
                author: actingProfile
            ))
            settledRowIndex = messages.count - 1
        } else if let failure = turnFailure, displayContent.isEmpty {
            // A failed turn whose completion carried no text (e.g. HTTP 503
            // before any token streamed) still needs a reply row so the card
            // and its Details render instead of disappearing silently.
            messages.append(ChatMessage(
                id: resolvedMessageID,
                role: .assistant,
                content: failure.detail,
                timestamp: Self.localTimestamp(),
                author: actingProfile
            ))
            settledRowIndex = messages.count - 1
        } else if trimmedMessageID == nil, displayRole == .assistant {
            // An ID-less duplicate completion whose text matched the last
            // assistant row settles onto that row without overwriting an
            // unrelated completion that carried a different ID.
            settledRowIndex = messages.lastIndex(where: { $0.isAssistantReply })
        }

        // The interim row the answer settled onto is the reply now.
        if let rowIndex = settledRowIndex, messages[rowIndex].aside != nil {
            messages[rowIndex].aside = nil
            // Its time is the interim's: tools may have run since, so the
            // turn's length is counted to now.
            if messages[rowIndex].turnDuration == nil,
               let start = messages[...rowIndex].last(where: \.startsATurn)?.timestamp {
                messages[rowIndex].turnDuration = ChatStepTiming.elapsed(from: start, to: Date())
            }
        }

        // A turn that ended on an error: its reply row draws the error card
        // (Turn errors), attached only to the row matched or created above.
        if let failure = turnFailure,
           let rowIndex = settledRowIndex,
           messages[rowIndex].isAssistantReply {
            messages[rowIndex].turnFailure = failure
        }

        // A reply read aloud as it streamed: the button under its row shows
        // Stop. Only on screen: a left chat's reply isn't read aloud.
        if actingOnChatOnScreen,
           let rowID = (trimmedMessageID.flatMap { id in messages.last(where: { $0.id == id })?.id })
            ?? shownRowID.flatMap({ id in messages.contains { $0.id == id } ? id : nil })
            ?? settledRowIndex.flatMap({ index in messages.indices.contains(index) ? messages[index].id : nil })
            ?? messages.last(where: { $0.isAssistantReply })?.id {
            messageReadAloudController.adoptLiveReply(sessionID: sessionId, messageID: rowID)
        }
        // With no words and no row of its own, the turn drew no reply to say.
        if let settledRowIndex, messages.indices.contains(settledRowIndex),
           turnFailure != nil || shownRowID != nil || !displayContent.isEmpty {
            noteFinishedReply(sessionID: sessionId, messageID: messages[settledRowIndex].id)
        }
        clearStreamingText()
        shownChat.activeAssistantMessageId = nil
        resetReasoningTurn()
        // A settled reply's late completion leaves the replacement turn's
        // state as it is: no idle transition for a notice to act on.
        if !keepsTurnState { setRunning(false) }
        // What follows a settled reply on screen: the step summary,
        // suggested replies, the saved presentation and the title. A left
        // chat's copy is saved as its reply ends (saveBackgroundChatCopy).
        guard actingOnChatOnScreen else { return }
        // The turn's saved speed, read before its row landed, goes to that
        // row now (ReplySpeedReader lends it when the read lands after).
        if var speeds = openChatReplySpeeds, composerSessionIDsAreEquivalent(speeds.chatID, sessionId) {
            speeds.lendNewestToStreamedReply(rowsOnScreen: chatRowsOnScreen)
            if speeds != openChatReplySpeeds { openChatReplySpeeds = speeds }
        }
        // The turn has settled, its reply in place.
        requestStepSummaryIfWanted(sessionId: sessionId)
        // Suggested replies and the follow-up clock for the new reply; a
        // system notice merged into the last row isn't one.
        predictiveTurnSettled(sessionId: sessionId, isReply: systemNotice == nil)
        // Cancel any pending coalesced flush and write immediately — the
        // turn is complete so all messages are in their final state. One
        // write covering the stream's session id too; this used to write the
        // whole cache twice back to back.
        flushPendingPresentationCache(for: [sessionId])

        if displayRole == .assistant,
           isFirstUserTurn,
           let firstTurnUserMessage,
           !finalContent.isEmpty {
            scheduleSecondaryProfileTitleRecovery(
                sessionId: sessionId,
                userMessage: firstTurnUserMessage,
                assistantMessage: finalContent
            )
        }
    }

    /// Flush any accumulated streaming text as a .partial message so tool cards
    /// interleave correctly with assistant text during a turn.
    func flushStreamingPartial() {
        let buffer = shownChat.streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !buffer.isEmpty else { return }
        messages.append(ChatMessage(
            id: "partial-\(Date().timeIntervalSince1970)",
            role: .partial,
            content: buffer,
            timestamp: Self.localTimestamp()
        ))
        shownChat.streamingBuffer = ""
        streamingText = ""
    }

    /// Remove all .partial messages and reset streaming state. Called when
    /// the final assistant message arrives to replace partials with one clean entry.
    private func removeAllPartials() {
        messages.removeAll { $0.role == .partial }
    }

    /// Seals `message.interim` commentary as its own assistant row, so it
    /// outlives the partials the completion removes. Streamed commentary is
    /// already in the buffer (or the partial a boundary flushed it into):
    /// that copy becomes the row instead of being repeated.
    func sealInterimCommentary(_ text: String, alreadyStreamed: Bool) {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if alreadyStreamed {
            if !shownChat.streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                shownChat.streamingBuffer = ""
                streamingText = ""
            } else if messages.last?.role == .partial, messages.last?.content == content {
                messages.removeLast()
            }
        } else {
            flushStreamingPartial()
        }
        let id = "interim-\(Date().timeIntervalSince1970)"
        var note = ChatMessage(
            id: id,
            role: .assistant,
            content: content,
            timestamp: Self.localTimestamp(),
            author: actingProfile
        )
        note.aside = .live
        messages.append(note)
        shownChat.interimRowID = id
        shownChat.runningTurnNoteIDs.insert(id)
    }

    func clearStreamingText() {
        shownChat.interimRowID = nil
        shownChat.streamingCompletionTask?.cancel()
        shownChat.streamingCompletionTask = nil
        shownChat.pendingStreamingCompletion = nil
        shownChat.streamingPublishTask?.cancel()
        shownChat.streamingPublishTask = nil
        shownChat.hasScheduledStreamingPublish = false
        shownChat.lastStreamingPublishBurst = 0
        shownChat.lastStreamingPublishDate = nil
        shownChat.streamingBuffer = ""
        streamingText = ""
    }
}
