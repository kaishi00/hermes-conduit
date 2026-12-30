//
//  AppState+Steering.swift
//  Conduit
//
//  Steering a running turn, redirecting or interrupting it to send, the
//  queued sends' rows, and cancelling the current turn. Moved out of
//  AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Steering, interrupting and queued sends

    func steer(
        _ text: String,
        context: ComposerSubmissionContext? = nil,
        surfacesFailure: Bool = true
    ) async -> Bool {
        let submissionContext = context ?? composerSubmissionContext()
        guard isCurrentComposerSubmission(submissionContext) else { return false }
        guard let client, let sessionId = activeSessionId else { return false }
        cancelChatResumeRestoration()
        let outboundText = mentionAnnotatedOutboundText(text)
        // Only a failure already shown is this send's to clear; one a
        // send made while this one was on its way stays.
        let failureBefore = sendFailureMark
        let persistedTwinsBefore = persistedSteerIDs(matching: outboundText)
        do {
            if let steer = chatResumeLifecycleOperations.steer {
                try await steer(client, sessionId, outboundText)
            } else {
                try await client.steer(sessionId, text: outboundText, profile: presentationProfile(for: sessionId))
            }
            // A successful steer proves Hermes applied the session's busy
            // policy — the session was RUNNING when the steer landed. That is
            // authoritative live liveness evidence for the recovery stamp
            // guard, even though steer writes no local turn state. It is
            // evidence about the ORIGINATING conversation only: the RPC may
            // complete after the user switched conversations, and a late
            // Session-A steer must never contaminate Session B's global
            // evidence — a stale running claim here would let B's older
            // ambiguous recovery resurrect ownership over B's newer settled
            // edge. Alias rotation within the same conversation still counts;
            // a genuine handoff does not.
            // Bool test only — the re-homed context it computes internally is
            // not needed, because steer performs no further session-scoped
            // writes after this point.
            if isCurrentOrAliasedComposerSubmission(submissionContext) {
                shownChat.turnLifecycleEvidence = TurnLifecycleEvidence(
                    revision: shownChat.turnLifecycleEvidence.revision &+ 1,
                    running: true
                )
                // Confirm the steer in the transcript (issue #337): Hermes
                // persists it as a `display_kind: "steer"` user row only
                // when the agent next reaches a tool boundary, so without
                // this the text just vanished from the composer.
                appendLocalSteerMessage(outboundText, persistedTwinsBefore: persistedTwinsBefore)
                clearSendFailureAfterSend(failureBefore)
            }
            // A successful steer is accepted by Hermes even if the user
            // switched sessions while the RPC was suspended. Apart from the
            // ownership-gated evidence write above it has no local post-await
            // mutation, so preserve success for draft handling.
            return true
        } catch {
            // A spoken steer that fails is dropped by Voice; there is no
            // composer draft to recover or banner to show.
            guard surfacesFailure,
                  isCurrentOrAliasedComposerSubmission(submissionContext) else {
                if surfacesFailure, Self.isAmbiguousPromptDelivery(error) {
                    shownChat.composerSubmissionsOfUnknownDelivery.append(submissionContext)
                }
                return false
            }
            errorMessage = UserFacingError.message(for: error)
            await recoverComposerSubmission(using: submissionContext)
            return false
        }
    }

    /// The modern Hermes path. It interrupts and rebuilds the live model
    /// request while retaining completed work; gateways can also acknowledge a
    /// correction as queued during their agent-build window. Older gateways
    /// retain the established `session.interrupt` then `prompt.submit` flow.
    func redirectOrInterruptAndSend(
        _ text: String,
        retriedAfterResume: Bool = false,
        context: ComposerSubmissionContext? = nil,
        voiceTurn: Bool = false,
        turnSurface: TurnSurface? = nil
    ) async -> Bool {
        let submissionContext = context ?? composerSubmissionContext()
        guard isCurrentComposerSubmission(submissionContext) else { return false }
        guard let client, let sessionId = activeSessionId else { return false }
        cancelChatResumeRestoration()
        // Fallbacks below re-enter `sendMessage` with the RAW text, which
        // annotates on its own; only the redirect itself sends this copy.
        let outboundText = mentionAnnotatedOutboundText(text)
        // Only a failure already shown is this send's to clear; one a
        // send made while this one was on its way stays.
        let failureBefore = sendFailureMark

        do {
            let outcome: SessionRedirectOutcome
            if let redirect = chatResumeLifecycleOperations.redirect {
                outcome = try await redirect(client, sessionId, outboundText)
            } else {
                outcome = try await client.redirect(sessionId, text: outboundText, profile: presentationProfile(for: sessionId))
            }
            switch outcome {
            case .redirected, .queued:
                if isCurrentOrAliasedComposerSubmission(submissionContext) {
                    appendLocalUserMessage(outboundText)
                    clearSendFailureAfterSend(failureBefore)
                }
                return true
            case .rejected:
                // A reject commonly means the turn won the race to completion.
                // Reconcile first so we submit directly when it is already idle
                // instead of surfacing a misleading interrupt failure.
                guard isCurrentOrAliasedComposerSubmission(submissionContext) else { return false }
                guard let recoveredContext = await recoverComposerSubmission(using: submissionContext) else {
                    return false
                }
                guard isCurrentComposerSubmission(recoveredContext) else { return false }
                if turnState == .idle {
                    return await sendMessage(
                        text,
                        attachments: [],
                        context: recoveredContext,
                        voiceTurn: voiceTurn,
                        turnSurface: turnSurface
                    )
                }
                guard turnState == .running else { return false }
                return await interruptAndSendLegacy(
                    text, context: recoveredContext, voiceTurn: voiceTurn, turnSurface: turnSurface
                )
            }
        } catch let error as RpcError {
            guard isCurrentOrAliasedComposerSubmission(submissionContext) else { return false }
            if isUnsupportedRedirect(error) {
                guard let currentContext = currentComposerSubmissionContextIfOwnedAndAliased(submissionContext) else {
                    return false
                }
                if turnState == .idle {
                    // A `message.complete` arriving while `redirect` awaited
                    // marks the turn idle while its visual tail drains in
                    // `pendingStreamingCompletion`; commit it before
                    // `sendMessage` clears streaming state.
                    finalizePendingStreamingCompletion()
                    return await sendMessage(
                        text,
                        attachments: [],
                        context: currentContext,
                        voiceTurn: voiceTurn,
                        turnSurface: turnSurface
                    )
                }
                return await interruptAndSendLegacy(
                    text, context: currentContext, voiceTurn: voiceTurn, turnSurface: turnSurface
                )
            }

            // A runtime session can be rotated while the app was backgrounded.
            // Reconcile once, then retry against the recovered runtime id.
            if !retriedAfterResume, isSessionNotFound(error) {
                guard let recoveredContext = await recoverComposerSubmission(using: submissionContext) else {
                    return false
                }
                guard isCurrentComposerSubmission(recoveredContext) else { return false }
                if turnState == .running {
                    return await redirectOrInterruptAndSend(
                        text,
                        retriedAfterResume: true,
                        context: recoveredContext,
                        voiceTurn: voiceTurn,
                        turnSurface: turnSurface
                    )
                }
                if turnState == .idle {
                    return await sendMessage(
                        text,
                        attachments: [],
                        context: recoveredContext,
                        voiceTurn: voiceTurn,
                        turnSurface: turnSurface
                    )
                }
                return false
            }

            errorMessage = AppLocalization.string("Could not redirect the active response: \(UserFacingError.message(for: error))")
            await recoverComposerSubmission(using: submissionContext)
            return false
        } catch {
            guard isCurrentOrAliasedComposerSubmission(submissionContext) else {
                // Its chat was left; the redirect may only have lost its reply.
                if Self.isAmbiguousPromptDelivery(error) { shownChat.composerSubmissionsOfUnknownDelivery.append(submissionContext) }
                return false
            }
            errorMessage = AppLocalization.string("Could not redirect the active response: \(UserFacingError.message(for: error))")
            await recoverComposerSubmission(using: submissionContext)
            return false
        }
    }

    private func interruptAndSendLegacy(
        _ text: String,
        context: ComposerSubmissionContext,
        voiceTurn: Bool = false,
        turnSurface: TurnSurface? = nil
    ) async -> Bool {
        let outcome = await interruptForReplacement(context: context, fallsThroughOnUnsupported: true)
        guard outcome != .failed else { return false }
        guard let currentContext = currentComposerSubmissionContextIfOwnedAndAliased(context) else {
            return false
        }
        // A `message.complete` arriving while `interrupt` awaited marks the
        // turn idle while its visual tail drains in
        // `pendingStreamingCompletion`; commit it before `sendMessage` clears
        // streaming state.
        if turnState == .idle { finalizePendingStreamingCompletion() }
        return await sendMessage(
            text, attachments: [], context: currentContext,
            preservesRunningTurn: outcome == .unsupportedStillRunning,
            voiceTurn: voiceTurn, turnSurface: turnSurface
        )
    }

    static func isLocalSteerTwin(_ candidate: ChatMessage, of persisted: ChatMessage) -> Bool {
        candidate.isSteer
            && candidate.id.hasPrefix("local-")
            // Its bubble's words are already shown as a row shows them: read again as typed, they could lose more.
            && (rowShowsSubmittedText(persisted, submittedText: candidate.rawContent ?? candidate.content)
                || candidate.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    == persisted.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    && MessageNormalizer.carriesSameVoiceText(persisted, as: candidate.rawContent))
    }

    /// The gateway applied its busy policy and steered a prompt Conduit sent
    /// as a new turn: restyle its optimistic bubble as a steer so it reads
    /// the same as one sent with the Steer button. Attachment rows keep
    /// their ordinary bubble, since the steer row cannot show attachments.
    func markOptimisticRowAsSteer(_ id: String) {
        guard let index = messages.firstIndex(where: { $0.id == id }),
              messages[index].role == .user,
              messages[index].attachments?.isEmpty ?? true else { return }
        messages[index].displayKind = ChatMessage.steerDisplayKind
        // Match the persisted twin's visible text (image tokens moved out).
        messages[index].content = MessageNormalizer.visibleUserText(messages[index].content)
        cacheMessagePresentation()
    }

    /// Ids of durable steer rows on screen that show `text`, as a stored row does (`rowShowsSubmittedText`).
    func persistedSteerIDs(matching text: String) -> Set<String> {
        Set(messages.lazy.filter {
            $0.isSteer && !$0.id.hasPrefix("local-") && Self.rowShowsSubmittedText($0, submittedText: text)
        }.map(\.id))
    }

    func appendLocalSteerMessage(_ text: String, persistedTwinsBefore: Set<String>) {
        // A reconcile while the steer RPC was suspended may already have
        // adopted THIS steer's persisted row; don't confirm it twice. Only a
        // matching row that appeared during the RPC counts, so repeating an
        // earlier steer word for word still gets its own confirmation. (The
        // RPC returns no row identity, so an identical steer persisted from
        // another surface in that window also suppresses it.)
        if !persistedSteerIDs(matching: text).isSubset(of: persistedTwinsBefore) {
            return
        }
        // Same ordering rule as a redirect correction: the steer sits above
        // the live reasoning card's eventual commit.
        settleReasoningSegmentIntoTranscript()
        messages.append(ChatMessage(
            id: "local-steer-\(UUID().uuidString)",
            role: .user,
            // The persisted row's visible text (image tokens moved out), so
            // the local row and its persisted twin compare equal.
            content: MessageNormalizer.visibleUserText(text),
            rawContent: MessageNormalizer.rawVoiceText(text),
            timestamp: Self.localTimestamp(),
            author: nil,
            displayKind: ChatMessage.steerDisplayKind
        ))
        scrollToLatestOnScreen()
        cachePresentationOnScreen()
    }

    /// Another connection or a sign-out: no queue, and no held bubble,
    /// carries over to the next account's chats.
    func clearAuthorityQueueState() {
        authorityQueue.clear()
        sessionControl.clear()
        shownChat.queuedSendRows = [:]
        shownChat.queuedSendOrder = []
        shownChat.forwardedSendTimes = [:]
        shownChat.forwardedSendChats = [:]
        shownChat.readStartedAdmissions = []
        shownChat.otherAppStartsSeen = []
        shownChat.ownSendRowIDs = [:]
        shownChat.startedAdmissionIDs = []
        shownChat.startedAdmissionAnchors = [:]
        shownChat.startedAdmissionRowIDs = [:]
        shownChat.turnAdmissionID = nil
        shownChat.batchFollowerHeads = [:]
        shownChat.batchFollowersAwaitingHead = [:]
        shownChat.batchFollowerSequences = [:]
        shownChat.batchJoinedParts = [:]
    }

    /// Keeps a queued message's bubble for when its turn starts. One whose
    /// turn already started (its start came before this send's reply)
    /// stays in the transcript.
    func holdQueuedSendRow(_ row: ChatMessage, admissionID: String) {
        guard !shownChat.startedAdmissionIDs.contains(admissionID) else {
            if let head = shownChat.batchFollowerHeads.removeValue(forKey: admissionID),
               !messages.contains(where: { $0.id == row.id }) {
                // Hermes ran it with the turn's first message before its
                // bubble came: it goes where that turn's are.
                placeBatchFollower(row, admissionID: admissionID, head: head)
                scrollToLatestOnScreen()
                cachePresentationOnScreen()
                return
            }
            // A receipt come again for a message already joined into its
            // batch's first bubble: its words are there. Only when these very
            // words were joined for it: an admission mapped to a row by
            // position (an edited prompt's replacement) still puts its own in.
            if let joinedInto = shownChat.startedAdmissionRowIDs[admissionID], joinedInto != row.id,
               messages.contains(where: { $0.id == joinedInto }),
               shownChat.batchJoinedParts[joinedInto]?.contains(where: {
                   $0.admissionID == admissionID && $0.content == row.content
               }) == true { return }
            if !messages.contains(where: { $0.id == row.id }) {
                // Above the rows its turn has already streamed: they follow
                // the row that was last when it started.
                let turnStart: Int
                switch shownChat.startedAdmissionAnchors[admissionID] {
                case .some(.some(let anchorID)):
                    turnStart = messages.firstIndex(where: { $0.id == anchorID }).map { $0 + 1 } ?? messages.endIndex
                case .some(.none):
                    turnStart = messages.startIndex
                case .none:
                    turnStart = messages.endIndex
                }
                var row = row
                row.queuedTurnStarted = true
                messages.insert(row, at: turnStart)
                // A batch's later messages join it: those already back on
                // their own (issue 4884), and any that come after it.
                if shownChat.startedAdmissionRowIDs.count >= 64 { shownChat.startedAdmissionRowIDs.removeAll() }
                shownChat.startedAdmissionRowIDs[admissionID] = row.id
                joinFollowersAwaitingHead(admissionID)
                scrollToLatestOnScreen()
                cachePresentationOnScreen()
            }
            return
        }
        shownChat.queuedSendRows[admissionID] = row
        shownChat.queuedSendOrder.removeAll { $0 == admissionID }
        shownChat.queuedSendOrder.append(admissionID)
        while shownChat.queuedSendOrder.count > 32 {
            shownChat.queuedSendRows.removeValue(forKey: shownChat.queuedSendOrder.removeFirst())
        }
    }

    /// A send the authority admitted, with its bubble, until its turn starts
    /// or the queue lists it. At most 32 are kept beside those the queue
    /// lists now: the oldest go first, sends whose start never came.
    func noteOwnSend(admissionID: String, rowID: String) {
        // A start can beat its receipt. Do not accumulate those stale IDs,
        // or evict a different send whose queue update is still on its way.
        guard !shownChat.startedAdmissionIDs.contains(admissionID) else { return }
        if shownChat.ownSendRowIDs.count >= 32 {
            let place = Dictionary(messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { $1 })
            var kept = shownChat.ownSendRowIDs.filter { place[$0.value] != nil }
            // All still in the chat: a queued one's listing may only now be
            // on its way to the dock, so those stay whatever their age.
            let listed = Set(authorityQueue.rows.map(\.admissionID))
            let unlisted = kept.filter { !listed.contains($0.key) }
                .sorted { place[$0.value, default: 0] < place[$1.value, default: 0] }
            for stale in unlisted.dropLast(31) { kept[stale.key] = nil }
            shownChat.ownSendRowIDs = kept
        }
        shownChat.ownSendRowIDs[admissionID] = rowID
    }

    /// The user's sends the chat's queue lists as waiting (or cut off by a
    /// restart): their bubbles go to the dock until their turn starts.
    func adoptOwnQueuedSends(_ rows: [QueuedPrompt]) {
        joinBatchedQueuedSends(rows)
        var moved = false
        // A row about to start stays where it is (applyAuthorityQueue).
        for row in rows where (row.status == .queued && !row.steering && !authorityQueue.starting.contains(row.admissionID))
            || row.status == .unknown {
            guard let rowID = shownChat.ownSendRowIDs.removeValue(forKey: row.admissionID),
                  !shownChat.startedAdmissionIDs.contains(row.admissionID),
                  let index = messages.firstIndex(where: { $0.id == rowID }) else { continue }
            holdQueuedSendRow(messages.remove(at: index), admissionID: row.admissionID)
            moved = true
        }
        if moved { cachePresentationOnScreen() }
    }

    /// Hermes 1.0.7 runs one sender's waiting messages as one turn
    /// (gateway/session_queue_batch.py): their words joined by a blank
    /// line, the turn's `message.start` naming only the first, and the
    /// queue then lists the rest `started` in that turn's generation. A
    /// message of the user's among the rest comes back with the first:
    /// into its bubble, as Hermes stores the turn's one message, or below
    /// it on its own when the first isn't a bubble of the user's here or
    /// either is automated. Only the turn whose start this chat saw: one
    /// it missed brings back none, as it brings back no first message.
    /// Hermes 1.0.6 runs one message a turn, so nothing changes for it.
    private func joinBatchedQueuedSends(_ rows: [QueuedPrompt]) {
        let inTurn = { (row: QueuedPrompt) in row.status == .started && !row.steering && row.executionGeneration != nil }
        guard let turn = shownChat.turnAdmissionID,
              let head = rows.first(where: { $0.admissionID == turn && inTurn($0) }) else { return }
        var changed = false
        for row in rows where row.admissionID != head.admissionID && inTurn(row)
            && row.executionGeneration == head.executionGeneration && row.sequence > head.sequence
            && !shownChat.startedAdmissionIDs.contains(row.admissionID) {
            // Its start is the head's: a reply or a read after it never docks it.
            let keptRowID = shownChat.ownSendRowIDs.removeValue(forKey: row.admissionID)
            shownChat.startedAdmissionIDs.insert(row.admissionID)
            let batchHead = BatchFollowerHead(
                admissionID: head.admissionID, joins: !head.automated && !row.automated, sequence: row.sequence)
            if let follower = takeQueuedSendRow(admissionID: row.admissionID) {
                placeBatchFollower(follower, admissionID: row.admissionID, head: batchHead)
                changed = true
            } else if let keptRowID {
                // Still in the chat where it was sent: it stays there.
                shownChat.startedAdmissionRowIDs[row.admissionID] = keptRowID
            } else if let waiting = messages.firstIndex(where: { $0.isQueuedPrompt && !$0.queuedTurnStarted }) {
                // A stored queued row (another client's, or one read back
                // while it waited): Hermes runs the queue in order, so it's
                // the first still waiting, as for a turn's own start.
                placeBatchFollower(messages.remove(at: waiting), admissionID: row.admissionID, head: batchHead)
                changed = true
            } else {
                // Its bubble isn't here yet (an Edit's receipt still on its
                // way): it goes with this turn's when it comes (holdQueuedSendRow).
                if shownChat.batchFollowerHeads.count >= 32 { shownChat.batchFollowerHeads.removeAll() }
                shownChat.batchFollowerHeads[row.admissionID] = batchHead
            }
        }
        if changed {
            scrollToLatestOnScreen()
            cachePresentationOnScreen()
        }
    }

    /// A batched turn's later message, back with its first: into the
    /// first's bubble when it joins it and that bubble is the user's here,
    /// else on its own below the turn's last bubble of the user's.
    private func placeBatchFollower(_ follower: ChatMessage, admissionID: String, head: BatchFollowerHead) {
        if head.joins,
           let headRowID = shownChat.startedAdmissionRowIDs[head.admissionID],
           let index = messages.firstIndex(where: { $0.id == headRowID && $0.role == .user }) {
            let into = messages[index]
            // Its words go at its place in the queue Hermes ran, as Hermes
            // joined them, whatever order the receipts came in.
            var parts = shownChat.batchJoinedParts[headRowID]
                ?? [BatchJoinedPart(sequence: .min, content: into.content, rawContent: into.rawContent)]
            let place = parts.firstIndex { $0.sequence > head.sequence } ?? parts.endIndex
            parts.insert(BatchJoinedPart(sequence: head.sequence, content: follower.content, rawContent: follower.rawContent,
                                         admissionID: admissionID == head.admissionID ? nil : admissionID),
                         at: place)
            if shownChat.batchJoinedParts.count >= 32 { trimBatchBookkeeping(&shownChat.batchJoinedParts) }
            shownChat.batchJoinedParts[headRowID] = parts
            messages[index].content = parts.map(\.content).joined(separator: "\n\n")
            if parts.contains(where: { $0.rawContent != nil }) {
                messages[index].rawContent = parts.map { $0.rawContent ?? $0.content }.joined(separator: "\n\n")
            }
            if let more = follower.attachments, !more.isEmpty {
                messages[index].attachments = (messages[index].attachments ?? []) + more
            }
            // Its admission names the bubble holding its words, so its
            // receipt come again adds nothing.
            shownChat.startedAdmissionRowIDs[admissionID] = headRowID
            return
        }
        var follower = follower
        follower.timestamp = Self.localTimestamp()
        follower.queuedTurnStarted = true
        messages.insert(follower, at: batchFollowerIndex(head: head.admissionID, sequence: head.sequence))
        shownChat.startedAdmissionRowIDs[admissionID] = follower.id
        if shownChat.batchFollowerSequences.count >= 64 { trimBatchBookkeeping(&shownChat.batchFollowerSequences) }
        shownChat.batchFollowerSequences[follower.id] = head.sequence
        // One that would have joined a first bubble not here yet joins it
        // when it comes (holdQueuedSendRow).
        if head.joins, shownChat.startedAdmissionRowIDs[head.admissionID] == nil {
            if shownChat.batchFollowersAwaitingHead.count >= 32 { shownChat.batchFollowersAwaitingHead.removeAll() }
            shownChat.batchFollowersAwaitingHead[head.admissionID, default: []].insert(follower.id)
        }
    }

    /// A batched turn's first bubble came after its later messages went
    /// back on their own: they join it, in the order Hermes ran them.
    private func joinFollowersAwaitingHead(_ head: String) {
        guard let waiting = shownChat.batchFollowersAwaitingHead.removeValue(forKey: head),
              let headRowID = shownChat.startedAdmissionRowIDs[head] else { return }
        let followers = messages.filter { waiting.contains($0.id) && $0.id != headRowID }
        messages.removeAll { waiting.contains($0.id) && $0.id != headRowID }
        for follower in followers {
            // Its admission now names the head's bubble, which holds its words.
            let own = shownChat.startedAdmissionRowIDs.first { $0.value == follower.id }?.key
            for (admission, rowID) in shownChat.startedAdmissionRowIDs where rowID == follower.id {
                shownChat.startedAdmissionRowIDs[admission] = headRowID
            }
            // One whose place was trimmed goes after those joined so far.
            let sequence = shownChat.batchFollowerSequences.removeValue(forKey: follower.id) ?? .max
            placeBatchFollower(follower, admissionID: own ?? head,
                               head: BatchFollowerHead(admissionID: head, joins: true, sequence: sequence))
        }
    }

    /// Makes room in a batch's bookkeeping, by row: the newest half stays
    /// (the turn going on is the chat's latest), rows further up or no
    /// longer in the chat go, as their turns are over.
    private func trimBatchBookkeeping<Value>(_ entries: inout [String: Value]) {
        var place: [String: Int] = [:]
        for (index, message) in messages.enumerated() { place[message.id] = index }
        let newest = entries.keys.compactMap { id in place[id].map { (id, $0) } }
            .sorted { $0.1 > $1.1 }.prefix(max(entries.count / 2, 1)).map(\.0)
        entries = entries.filter { newest.contains($0.key) }
    }

    /// Where a batched turn's later message goes on its own: below the
    /// turn's last bubble of the user's, above its replies; among the
    /// turn's others on their own, at its place in the queue Hermes ran,
    /// so one that comes late doesn't land after those it ran before.
    private func batchFollowerIndex(head: String, sequence: Int) -> Int {
        let start = turnStart(of: head)
        // The head's own bubble counts, also one that stayed in the chat
        // (never held, so never marked as a queued turn's).
        let headRow = shownChat.startedAdmissionRowIDs[head]
        let end = messages[start...].lastIndex(where: { $0.role == .user && ($0.queuedTurnStarted || $0.id == headRow) })
            .map { $0 + 1 } ?? start
        let ranLater = messages[start..<end].firstIndex { row in
            shownChat.batchFollowerSequences[row.id].map { $0 > sequence } ?? false
        }
        return ranLater ?? end
    }

    /// Where `admissionID`'s turn begins in the chat: its bubble, else the
    /// row it began after, else the end.
    private func turnStart(of admissionID: String) -> Int {
        if let rowID = shownChat.startedAdmissionRowIDs[admissionID],
           let index = messages.firstIndex(where: { $0.id == rowID }) { return index }
        switch shownChat.startedAdmissionAnchors[admissionID] {
        case .some(.some(let anchorID)):
            return messages.firstIndex(where: { $0.id == anchorID }).map { $0 + 1 } ?? messages.endIndex
        case .some(.none):
            return messages.startIndex
        case .none:
            return messages.endIndex
        }
    }

    /// The chat on screen's presentation cache and scroll, never another
    /// chat's: the queue helpers also run inside `act(on:)` for a chat
    /// beside the open one, whose rows aren't the screen's.
    private func cachePresentationOnScreen() {
        if liveChatScope == nil { cacheMessagePresentation() }
    }

    private func scrollToLatestOnScreen() {
        if liveChatScope == nil { requestChatScrollToLatest() }
    }

    /// `noteQueuedTurnStarted` for a kept chat, in it (act(on:)): its
    /// waiting message joins its rows as its turn starts.
    /// A started row leaves the chat in scope's queue. Had it been about
    /// to start, the rest now wait behind its turn (`AuthorityQueueStore.started`):
    /// the user's own sends among them go to the dock now, not at the next push.
    /// A turn in a chat this device doesn't follow ends nothing here.
    private func dropStartedQueueRow(_ admissionID: String, sessionID: String) {
        guard eventBelongsToActiveSession(sessionID) || authorityQueue.row(admissionID) != nil else { return }
        dropStartedQueueRow(admissionID)
    }

    private func dropStartedQueueRow(_ admissionID: String) {
        if authorityQueue.started(admissionID) { adoptOwnQueuedSends(authorityQueue.rows) }
    }

    /// The bubble of the send that stopped a turn, as its own turn starts.
    /// Only at the first start: a repeated one would move it below its reply.
    /// Its start can beat both its receipt and its place in the queue, but
    /// another send's known bubble is never taken for it.
    private func stoppingSendRowID(starting admissionID: String) -> String? {
        guard let send = stoppingSend(starting: admissionID, in: shownChat), let rowID = send.rowID else { return nil }
        // An earlier start was taken for it, and was another's: that turn
        // has no bubble of the user's here.
        if let guess = send.guessedStart, shownChat.startedAdmissionRowIDs[guess] == rowID {
            shownChat.startedAdmissionRowIDs[guess] = nil
        }
        if send.admissionID == nil { send.guessedStart = admissionID }
        return rowID
    }

    /// One whose bubble is gone (its words went back to the composer) has
    /// nothing to move, and takes no other message's start.
    private func stoppingSend(starting admissionID: String, in chat: ChatState) -> HermesClient.PromptReceipt? {
        guard !chat.startedAdmissionIDs.contains(admissionID),
              let send = chat.authorityQueue.stoppingSend(starting: admissionID), let rowID = send.rowID,
              (chat.ownSendRowIDs[admissionID] ?? chat.queuedSendRows[admissionID]?.id ?? rowID) == rowID,
              chat.queuedSendRows[admissionID] != nil || chat.messages.contains(where: { $0.id == rowID })
        else { return nil }
        return send
    }

    /// The user's send that stopped a turn stayed in the chat while Hermes
    /// ended that turn: as its own starts, it moves below what that turn
    /// had said, as a message back from the dock does.
    private func moveStoppingSendBelowStoppedTurn(rowID: String?) {
        guard let index = messages.firstIndex(where: { $0.id == rowID }) else { return }
        settleReasoningSegmentIntoTranscript()
        var started = messages.remove(at: index)
        started.queuedTurnStarted = true
        messages.append(started)
    }

    private func releaseKeptQueuedSendRow(admissionID: String) {
        // The send that stopped a turn, by its own bubble: its start can beat its receipt.
        let stoppingRowID = stoppingSendRowID(starting: admissionID)
        let keptRowID = shownChat.ownSendRowIDs.removeValue(forKey: admissionID) ?? stoppingRowID
        shownChat.startedAdmissionIDs.insert(admissionID)
        noteTurnAdmission(admissionID, rowID: keptRowID)
        moveStoppingSendBelowStoppedTurn(rowID: stoppingRowID)
        // Listed waiting until the next push, its send never docked or not.
        dropStartedQueueRow(admissionID)
        guard var started = takeQueuedSendRow(admissionID: admissionID) else { return }
        settleReasoningSegmentIntoTranscript()
        started.timestamp = Self.localTimestamp()
        started.queuedTurnStarted = true
        messages.append(started)
        shownChat.startedAdmissionRowIDs[admissionID] = started.id
    }

    /// The turn `admissionID` began, and the user's bubble it ran from
    /// when there is one: a batch's later messages join it.
    private func noteTurnAdmission(_ admissionID: String, rowID: String?) {
        shownChat.turnAdmissionID = admissionID
        if shownChat.startedAdmissionRowIDs.count >= 64 { shownChat.startedAdmissionRowIDs.removeAll() }
        if let rowID { shownChat.startedAdmissionRowIDs[admissionID] = rowID }
    }

    func takeQueuedSendRow(admissionID: String) -> ChatMessage? {
        shownChat.queuedSendOrder.removeAll { $0 == admissionID }
        return shownChat.queuedSendRows.removeValue(forKey: admissionID)
    }

    /// A send the authority queued behind the running turn: its bubble
    /// leaves the transcript for the dock above the composer, where it can
    /// be cancelled, edited or sent now, and comes back when its turn starts.
    func moveQueuedSendToDock(rowID: String, admissionID: String) {
        guard !shownChat.startedAdmissionIDs.contains(admissionID),
              let index = messages.firstIndex(where: { $0.id == rowID }) else { return }
        holdQueuedSendRow(messages.remove(at: index), admissionID: admissionID)
        cachePresentationOnScreen()
    }

    /// A turn the authority started from the chat's queue (its
    /// `message.start` names the admission): a message of the user's that
    /// waited in the dock takes its place in the transcript, above the
    /// reply. Another client's queued message shows as other turns do.
    func noteQueuedTurnStarted(sessionID: String, admissionID: String) {
        // A chat beside the open one whose message waited in its dock: it
        // takes its place in that chat's rows.
        // Its own ids, or one Hermes bound to it while it was away.
        // Held in its dock, or a send of its own whose queue read hasn't
        // come yet: the start is that chat's, so the read can't dock it later.
        let holds: (BackgroundChat) -> Bool = {
            $0.dashboardID == self.activeDashboardID
                && ($0.state.queuedSendRows[admissionID] != nil || $0.state.ownSendRowIDs[admissionID] != nil
                    || self.stoppingSend(starting: admissionID, in: $0.state) != nil)
        }
        if !eventBelongsToActiveSession(sessionID),
           let kept = backgroundChats.first(where: { holds($0) && $0.answers(to: sessionID) })
               ?? followedChatIndex(reboundTo: sessionID).map({ backgroundChats[$0] }).flatMap({ holds($0) ? $0 : nil }) {
            act(on: kept) { releaseKeptQueuedSendRow(admissionID: admissionID) }
            besideChatLive.moved(kept)
            return
        }
        // A kept chat whose turn began with a message it doesn't hold
        // (another client's, an automated one): it still learns the turn,
        // so a later message of its own that Hermes ran in it comes back
        // with its next queue push (joinBatchedQueuedSends).
        if !eventBelongsToActiveSession(sessionID),
           let kept = backgroundChats.first(where: { $0.dashboardID == activeDashboardID && $0.answers(to: sessionID) })
               ?? followedChatIndex(reboundTo: sessionID).map({ backgroundChats[$0] })
                   .flatMap({ $0.dashboardID == activeDashboardID ? $0 : nil }) {
            act(on: kept) {
                // A read can report the start before its `message.start` comes.
                let repeatedStart = shownChat.startedAdmissionIDs.contains(admissionID)
                shownChat.startedAdmissionIDs.insert(admissionID)
                shownChat.startedAdmissionAnchors[admissionID] = .some(messages.last?.id)
                // A stored queued row starts it, as in the chat on screen:
                // the first still waiting moves below the turn it waited in.
                var rowID: String?
                if !repeatedStart, let waiting = messages.firstIndex(where: { $0.isQueuedPrompt && !$0.queuedTurnStarted }) {
                    var started = messages.remove(at: waiting)
                    started.queuedTurnStarted = true
                    messages.append(started)
                    rowID = started.id
                }
                noteTurnAdmission(admissionID, rowID: rowID)
                dropStartedQueueRow(admissionID)
            }
            besideChatLive.moved(kept)
            return
        }
        let stoppingRowID = eventBelongsToActiveSession(sessionID) ? stoppingSendRowID(starting: admissionID) : nil
        let keptRowID = shownChat.ownSendRowIDs.removeValue(forKey: admissionID) ?? stoppingRowID
        // Only the open chat's own start names its turn: another chat's
        // never takes the place of a batch it's in.
        if eventBelongsToActiveSession(sessionID) { noteTurnAdmission(admissionID, rowID: keptRowID) }
        // A read can report the start before its `message.start` comes.
        let repeatedStart = shownChat.startedAdmissionIDs.contains(admissionID)
        if !repeatedStart, shownChat.startedAdmissionIDs.count >= 64 {
            shownChat.startedAdmissionIDs.removeAll()
            shownChat.startedAdmissionAnchors.removeAll()
        }
        shownChat.startedAdmissionIDs.insert(admissionID)
        guard let row = takeQueuedSendRow(admissionID: admissionID) else {
            moveStoppingSendBelowStoppedTurn(rowID: stoppingRowID)
            // A send that started as it was admitted stayed in the chat,
            // its row listed waiting until the next push.
            dropStartedQueueRow(admissionID, sessionID: sessionID)
            if eventBelongsToActiveSession(sessionID) {
                shownChat.startedAdmissionAnchors[admissionID] = .some(messages.last?.id)
                // A stored queued row (another client's Queue send, or one
                // read back while it waited) now starts its turn. Hermes
                // runs the queue in order, so it's the first still waiting,
                // unless the user's send that stopped a turn went ahead of it.
                // It moves below the turn it waited in, as a docked one
                // does, so that turn's rows stay that turn's.
                if !repeatedStart, stoppingRowID == nil, let waiting = messages.firstIndex(where: { $0.isQueuedPrompt && !$0.queuedTurnStarted }) {
                    var started = messages.remove(at: waiting)
                    started.queuedTurnStarted = true
                    messages.append(started)
                    // A batch's later messages join it (joinBatchedQueuedSends).
                    shownChat.startedAdmissionRowIDs[admissionID] = started.id
                    cacheMessagePresentation()
                }
            }
            return
        }
        dropStartedQueueRow(admissionID, sessionID: sessionID)
        guard eventBelongsToActiveSession(sessionID) else { return }
        settleReasoningSegmentIntoTranscript()
        var started = row
        started.timestamp = Self.localTimestamp()
        // A held row read back with its stored flags starts its turn too.
        started.queuedTurnStarted = true
        messages.append(started)
        shownChat.startedAdmissionRowIDs[admissionID] = started.id
        requestChatScrollToLatest()
        cacheMessagePresentation()
    }

    /// The user's message as the composer shows it before Hermes stores it.
    func localUserRow(_ text: String) -> ChatMessage {
        ChatMessage(
            id: "local-queued-\(UUID().uuidString)",
            role: .user,
            content: text,
            rawContent: nil,
            timestamp: Self.localTimestamp(),
            author: nil
        ).showingVoiceRequest()
    }

    func appendLocalUserMessage(_ text: String) {
        // Hermes records redirect corrections itself. When the correction is
        // just a repeat of the prompt it interrupted, avoid rendering a second
        // identical outgoing bubble while the gateway catches up.
        if let interruption = messages.last,
           interruption.role == .system,
           MessageNormalizer.isUserCorrectionInterruptionNotice(interruption.rawContent ?? interruption.content),
           let previousUser = messages.dropLast().last(where: { $0.role == .user }),
           MessageNormalizer.sentText(previousUser).trimmingCharacters(in: .whitespacesAndNewlines)
                == text.trimmingCharacters(in: .whitespacesAndNewlines) {
            return
        }
        // Mid-turn ordering rule: a steer/redirect correction bubble must sit
        // above the live reasoning card's eventual commit. Reasoning that
        // resumes after the correction mounts a fresh segment below it,
        // matching the tool-boundary precedent.
        settleReasoningSegmentIntoTranscript()
        messages.append(ChatMessage(
            id: "\(Self.localCorrectionIDPrefix)\(Date().timeIntervalSince1970)",
            role: .user,
            content: text,
            rawContent: nil,
            timestamp: Self.localTimestamp(),
            author: nil
        ).showingVoiceRequest())
        cacheMessagePresentation()
    }

    /// A redirect's correction row: inside the running turn, not a new one.
    static let localCorrectionIDPrefix = ChatMessage.localCorrectionIDPrefix

    func isUnsupportedRedirect(_ error: RpcError) -> Bool {
        Self.isUnsupportedRedirect(code: error.code, message: error.message, reason: error.reason)
    }

    /// A gateway without `session.redirect` (Hermes before the active-turn
    /// redirect) answers JSON-RPC "method not found": code -32601 with
    /// "unknown method: session.redirect" on the TUI gateway. On the session
    /// authority, `unsupported_control` (a managed worker or agent without
    /// redirect) and `execution_not_ready` (the turn's startup / agent-build
    /// window before an agent exists) mean the same thing: fall back to
    /// `session.interrupt` + `prompt.submit`.
    nonisolated static func isUnsupportedRedirect(code: Int?, message: String, reason: String? = nil) -> Bool {
        let reason = reason?.lowercased()
        let message = message.lowercased()
        return code == 4010
            || code == -32601
            || reason == "unsupported_control"
            || reason == "execution_not_ready"
            || message == "unsupported_control"
            || message == "execution_not_ready"
            || message.contains("does not support active-turn redirect")
            || message.contains("method not found")
            // The TUI gateway's wording ("unknown method: session.redirect"):
            // only when it names this method.
            || (message.contains("unknown method") && message.contains("session.redirect"))
    }

    func isUnsupportedInterrupt(_ error: RpcError) -> Bool {
        Self.isUnsupportedInterrupt(code: error.code, message: error.message, reason: error.reason)
    }

    /// A gateway or worker that cannot handle `session.interrupt` for the
    /// running turn. Used only when Interrupt falls back after
    /// `session.redirect` so the replacement message still goes to
    /// `prompt.submit`; Stop still surfaces the refusal.
    nonisolated static func isUnsupportedInterrupt(code: Int?, message: String, reason: String? = nil) -> Bool {
        let reason = reason?.lowercased()
        let message = message.lowercased()
        return code == 4010
            || code == -32601
            || reason == "unsupported_control"
            || reason == "execution_not_ready"
            || message == "unsupported_control"
            || message == "execution_not_ready"
            || message.contains("method not found")
            || (message.contains("unknown method") && message.contains("session.interrupt"))
    }

    /// A gateway without `session.steer` answers JSON-RPC "method not found",
    /// as isUnsupportedRedirect reads it for `session.redirect`.
    nonisolated static func isUnsupportedSteer(code: Int?, message: String) -> Bool {
        let message = message.lowercased()
        return code == -32601
            || message.contains("method not found")
            || (message.contains("unknown method") && message.contains("session.steer"))
    }

    private func isSessionNotFound(_ error: RpcError) -> Bool {
        error.message.lowercased().contains("session not found")
    }

    private enum ReplacementInterruptOutcome {
        case interrupted
        case unsupportedStillRunning
        case failed
    }

    private func interruptForReplacement(
        context: ComposerSubmissionContext? = nil,
        fallsThroughOnUnsupported: Bool = false
    ) async -> ReplacementInterruptOutcome {
        let submissionContext = context ?? composerSubmissionContext()
        guard let currentContext = currentComposerSubmissionContextIfOwnedAndAliased(submissionContext) else {
            return .failed
        }
        guard let client, let sessionId = currentContext.sessionID else { return .failed }
        let noteBeforeCancel = voiceCancelNote(in: sessionId)
        let wasRunning = isBusy
        noteRunningTurnBeforeCancel(in: sessionId)
        let noteWrite = voiceCancelNoteWrites[sessionId]
        cancelChatResumeRestoration()
        turnState = .synchronizing
        do {
            if let interrupt = chatResumeLifecycleOperations.interrupt {
                try await interrupt(client, sessionId)
            } else {
                let stopped = try await client.cancel(sessionId, profile: presentationProfile(for: sessionId))
                noteVoiceStoppedTurn(sessionId: sessionId, generation: stopped, wasRunning: wasRunning, ifStill: noteWrite)
            }
            guard isCurrentOrAliasedComposerSubmission(currentContext) else { return .failed }
            return .interrupted
        } catch {
            // The turn wasn't stopped, so Voice may still hear it.
            restoreVoiceCancelNote(in: sessionId, to: noteBeforeCancel, ifStill: noteWrite)
            guard isCurrentOrAliasedComposerSubmission(currentContext) else { return .failed }
            if fallsThroughOnUnsupported, let rpcError = error as? RpcError, isUnsupportedInterrupt(rpcError) {
                if turnState == .synchronizing { turnState = wasRunning ? .running : .idle }
                return turnState.isRunning ? .unsupportedStillRunning : .interrupted
            }
            errorMessage = AppLocalization.string("Could not interrupt the active response: \(UserFacingError.message(for: error))")
            await recoverComposerSubmission(using: currentContext)
            return .failed
        }
    }

    /// Cancels the authoritative Hermes turn, reporting whether the
    /// cancellation succeeded. "Success" also covers nothing being left to
    /// cancel (the turn already settled server-side).
    /// `stopsWorkstream`: the composer's Stop, which stops an open
    /// workstream through the plugin when this chat has no turn of its own
    /// (voice's interrupts and cleanups don't).
    @discardableResult
    func cancelCurrent(stopsWorkstream: Bool = false) async -> Bool {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if let done = await onChatRuntime(unreachable: false, { await self.cancelCurrent(stopsWorkstream: stopsWorkstream) }) { return done }
        guard isBusy else {
            if stopsWorkstream, let open = workstreamStoppedByComposer {
                return await actOnWorkstream(open.item, profile: open.profile, action: .stop)
            }
            return true
        }
        let submissionContext = composerSubmissionContext()
        guard await interruptForReplacement(context: submissionContext) == .interrupted else { return false }
        guard let currentContext = currentComposerSubmissionContextIfOwnedAndAliased(submissionContext) else { return true }
        await recoverComposerSubmission(using: currentContext)
        return true
    }
}
