//
//  AppState+KeptChatSend.swift
//  Conduit
//
//  Writing in a chat kept beside the open one, or in a chat window (all-live
//  stage 2). A plain message, sent to the chat's own session by id as a
//  voice job's request is; its reply follows into the chat's own state
//  through the events Hermes sends for it (AppState+BackgroundChats.swift).
//  Into a running turn it goes by the profile's busy mode, as the
//  composer's does, and Stop ends the turn (Eric 2026-12-05, stage 1 of the
//  pane's full composer). Anything richer, attachments, a slash command,
//  an answer to a card, stays with the chat's own column for now: Swap or
//  Open in Main Window.
//

import SwiftUI
import UIKit

extension AppState {
    /// The runtime owning `chat`: the screen runtime for the dashboard on
    /// screen's active profile, or a connected kept dashboard's runtime.
    func keptChatRuntime(for chat: BackgroundChat) -> DashboardRuntime? {
        if chat.dashboardID == dashboardIDOnScreen {
            return chat.profile == runtimeOnScreen.activeProfile ? runtimeOnScreen : nil
        }
        guard let kept = keptDashboardRuntimes[chat.dashboardID], kept.client.isConnected else { return nil }
        return kept.runtime
    }

    /// Reads `body` on `chat`'s own owning runtime when `chat` belongs to a
    /// live kept dashboard, else directly.
    func readingKeptChatRuntime<T>(_ chat: BackgroundChat, _ body: () -> T) -> T {
        guard chat.dashboardID != dashboardIDOnScreen,
              let runtime = keptDashboardRuntimes[chat.dashboardID]?.runtime,
              runtime !== shownRuntime else { return body() }
        return act(onRuntime: runtime, body)
    }

    /// Whether `chat` takes a message here now: connected, on its owning
    /// dashboard and profile. Mid-turn too: the message goes by the busy
    /// mode (`keptChatBusyInputMode`).
    func canSendInKeptChat(_ chat: BackgroundChat) -> Bool {
        keptChatTakesMessages(chat)
    }

    /// The profile `chat` talks to: its bot's in a Bot Chat, else its own.
    /// That bot is the listener, never one of its @ mentions.
    func keptChatConversationProfile(_ chat: BackgroundChat) -> String {
        readingKeptChatRuntime(chat) {
            chat.sessionIDs.lazy.compactMap { self.botChatSessionProfiles[$0] }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? chat.profile
        }
    }

    /// What `chat`'s composer's @ list offers: its own dashboard's bots,
    /// less the one it talks to (Eric 2026-12-05, the pane's full composer,
    /// stage 4a).
    func keptChatMentionCandidates(_ chat: BackgroundChat) -> [MentionAutocomplete.Candidate] {
        let listener = keptChatConversationProfile(chat)
        return readingKeptChatRuntime(chat) {
            MentionAutocomplete.botCandidates(shownBotRoster, activeProfileName: listener)
        }
    }

    /// Words for `chat` as Hermes gets them: a bot they name gets its note,
    /// as the composer's sends do (`mentionAnnotatedOutboundText`). Its row
    /// shows the words alone.
    func keptChatMentionAnnotated(_ chat: BackgroundChat, _ words: String) -> String {
        let listener = keptChatConversationProfile(chat)
        return readingKeptChatRuntime(chat) {
            BotMentions.middlewareAnnotation(text: words, roster: shownBotRoster, activeProfileName: listener) ?? words
        }
    }

    /// The busy mode a message to `chat` goes with while its turn runs:
    /// the dashboard on screen's for its own profile, else what its
    /// dashboard's profile last had here (`keptFarChatSettings`).
    func keptChatBusyInputMode(_ chat: BackgroundChat) -> BusyInputMode {
        if chat.dashboardID == dashboardIDOnScreen, chat.profile == runtimeOnScreen.activeProfile {
            return busyInputMode
        }
        return keptFarChatSettings(for: FarChatOwner(dashboardID: chat.dashboardID, profile: chat.profile)).busyMode
    }

    /// Whether `chat`'s Hermes lets a message with files stop its reply.
    func keptChatFilesInterrupt(_ chat: BackgroundChat) -> Bool {
        let sender = chat.dashboardID == dashboardIDOnScreen
            ? runtimeOnScreen.client : keptDashboardRuntimes[chat.dashboardID]?.client
        return sender?.speaksSessionAuthority == true
    }

    /// What AppState's publishes change of whether the box takes a message;
    /// the box reads the turn (Send or Stop) from its chat's own notice,
    /// which moves as the turn starts and ends without publishing AppState.
    func keptChatTakesMessages(_ chat: BackgroundChat) -> Bool {
        guard isKeptChat(chat) else { return false }
        if chat.dashboardID == dashboardIDOnScreen {
            return isConnected && client != nil && chat.profile == runtimeOnScreen.activeProfile
        }
        return keptDashboardRuntimes[chat.dashboardID]?.client.isConnected == true
    }

    /// The id the chat's turns run under on this connection: the id its
    /// events came under last (a runtime id Hermes bound it to, here or on
    /// another device), else the runtime id it was left with, else the id
    /// it was left as. An id Hermes has since bound to another chat is
    /// never a target: nil sends nothing.
    func keptChatSendTarget(_ chat: BackgroundChat) -> String? {
        readingKeptChatRuntime(chat) {
            let index = conversationIdentityIndex
            func isThisChat(_ durable: String) -> Bool {
                chat.sessionIDs.contains(durable) || chat.durableSessionID == durable
            }
            if let latest = keptChatEventIDs[Self.keptChatKey(chat)],
               index.durableID(forRuntime: latest, profile: chat.profile).map(isThisChat)
                   ?? chat.sessionIDs.contains(latest) {
                return latest
            }
            var runtime: String?
            var free: [String] = []
            for id in chat.sessionIDs.sorted() {
                guard let durable = index.durableID(forRuntime: id, profile: chat.profile) else {
                    free.append(id)
                    continue
                }
                guard isThisChat(durable) else { continue }
                if durable != id, runtime == nil { runtime = id } else { free.append(id) }
            }
            return runtime
                ?? free.first { $0 != chat.durableSessionID }
                ?? free.first
        }
    }

    /// Notes the id a kept chat's event came under, the one its next
    /// message goes to (`keptChatSendTarget`).
    func noteKeptChatEvent(_ chat: BackgroundChat, sessionID: String) {
        if keptChatEventIDs.count > 16 { keptChatEventIDs.removeAll() }
        keptChatEventIDs[Self.keptChatKey(chat)] = sessionID
    }

    nonisolated static func keptChatKey(_ chat: BackgroundChat) -> String {
        let base = chat.durableSessionID ?? chat.sessionIDs.sorted().first ?? ""
        return "\(chat.dashboardID.uuidString)/\(chat.profile)/\(base)"
    }

    /// Sends `text` to the kept chat as the chat's own composer sends a
    /// message: where it was sent from goes to the plugin first (#888), its
    /// turn gets a Live Activity (#605), and the message shows in the chat
    /// at once with its reply following there. False when it didn't go:
    /// the message comes off the chat, the turn isn't running, and the box
    /// keeps the words.
    /// `busyMode`, a choice from Send's menu, goes ahead of the chat's
    /// own mid-turn. The pane's composer puts failed words back itself, so
    /// it asks for no return to the draft (`returnsWordsIfItsPaneWent`).
    /// `returnsWordsIfItsPaneWent`: the pane's composer (KeptComposerChat)
    /// passes false and puts failed words back itself; true is the old
    /// box's path, kept for callers without a composer and its tests.
    @discardableResult
    func sendInKeptChat(
        _ chat: BackgroundChat,
        text: String,
        attachments: [Attachment] = [],
        busyMode: BusyInputMode? = nil,
        returnsWordsIfItsPaneWent: Bool = true
    ) async -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty || !attachments.isEmpty, canSendInKeptChat(chat),
              !chat.state.keptSendStagesFiles,
              let targetRuntime = keptChatRuntime(for: chat) else { return false }
        // Held until the prompt goes: Hermes hands the chat's staged images
        // to the next message sent there, which must be this one.
        if !attachments.isEmpty {
            chat.state.keptSendStagesFiles = true
            chat.state.keptSendStagesFilesMidTurn = chat.isRunning
        }
        defer {
            if !attachments.isEmpty {
                chat.state.keptSendStagesFiles = false
                chat.state.keptSendStagesFilesMidTurn = false
            }
        }
        return await actAcrossAwaits(onRuntime: targetRuntime) {
            guard let client, let target = keptChatSendTarget(chat) else { return false }
            // Its files' upload names the profile it runs in too.
            noteKeptChatProfile(chat, for: target, on: client)
            // Where its words go back if its pane goes, settled now: a sign-out
            // meanwhile clears the drafts, and the words with them.
            let wordsBack = returnsWordsIfItsPaneWent ? KeptChatWordsBack(
                draftSessionID: chat.durableSessionID
                    ?? conversationIdentityIndex.durableID(forRuntime: target, profile: chat.profile)
                    ?? target,
                draftsClearCount: composerDraftStore.clearCount(for: chat.dashboardID)
            ) : nil
            // Whether Stop stays offered while its files go up, as the chat
            // is now: its turn may have started or ended since the send.
            if !attachments.isEmpty { chat.state.keptSendStagesFilesMidTurn = chat.isRunning }
            // Into its running turn: by the busy mode, as the composer's;
            // files go as Queue (#1146), or with Interrupt stop it, as there.
            if chat.isRunning {
                // A Hermes that refuses Queue takes no files mid-turn: they
                // never go up, as on screen (files staged as files have no
                // taking back).
                if !attachments.isEmpty, (self.client ?? client).refusesQueuedPrompts {
                    chat.state.composerNotice = HermesClient.QueueUnsupportedError.attachmentsMessage
                    return false
                }
                let mode = busyMode ?? keptChatBusyInputMode(chat)
                return await sendIntoKeptChatTurn(
                    chat, words: words, attachments: attachments, target: target, client: self.client ?? client,
                    mode: attachments.isEmpty ? mode : .queue, filesInterrupt: mode == .interrupt, back: wordsBack
                )
            }
            // A reply still settling from the last turn is no word of this one.
            let replyWasSettled = chat.state.streamingBuffer.isEmpty
            let rowID = "user-kept-\(UUID().uuidString)"
            chat.state.messages.append(ChatMessage(
                id: rowID, role: .user, content: words, timestamp: Self.localTimestamp(), author: nil,
                attachments: attachments.isEmpty ? nil : attachments
            ).showingVoiceRequest())
            // A turn of its own (none running): its row is the turn's boundary.
            chat.state.keptTurnElsewhereMessageMissing = false
            act(on: chat) { setRunning(true) }
            // A lifecycle edge after this (a turn that started meanwhile)
            // wins over a lost turn's hold, as on screen.
            let preSendRevision = chat.state.turnLifecycleEvidence.revision
            besideChatLive.moved(chat)
            let ids = chat.sessionIDs.union([target])
            let reportedOn = activeDashboardID
            let profileBefore = activeProfile
            // Its files go up first, as the composer's do: Hermes gets their
            // references ahead of the words, which the row keeps alone.
            let media = HermesClient.PromptMedia(client, session: target)
            let staged: (fileReferences: [String], stagedImagePaths: [String])
            do {
                staged = try await stageAttachments(attachments, client: client, sessionId: target, media: media) { true }
            } catch {
                lifecycleLog.notice("kept chat attachment failed: \(String(describing: type(of: error)), privacy: .public)")
                chat.state.messages.removeAll { $0.id == rowID }
                act(on: chat) { setRunning(false) }
                besideChatLive.moved(chat)
                if let wordsBack { returnKeptChatWordsIfItsPaneWent(chat, target: target, words: words, back: wordsBack) }
                return false
            }
            let prompt = Self.promptText(keptChatMentionAnnotated(chat, words), fileReferences: staged.fileReferences)
            await reportTurnSurface(messageTurnSurface(spoken: false), runtimeSessionID: target, text: prompt)?.value
            let paneStillValid: Bool
            if chat.dashboardID == dashboardIDOnScreen {
                paneStillValid = dashboardIDOnScreen == reportedOn && runtimeOnScreen.activeProfile == profileBefore
                    && isKeptChat(chat)
            } else {
                paneStillValid = keptDashboardRuntimes[chat.dashboardID]?.client.isConnected == true
                    && isKeptChat(chat)
            }
            guard paneStillValid else {
                discardTurnSurface(runtimeSessionID: target, text: prompt, after: CancellationError(), reportedOn: reportedOn)
                await detachKeptChatImages(staged.stagedImagePaths, client: self.client ?? client, target: target)
                chat.state.messages.removeAll { $0.id == rowID }
                act(on: chat) { setRunning(false) }
                besideChatLive.moved(chat)
                if let wordsBack { returnKeptChatWordsIfItsPaneWent(chat, target: target, words: words, back: wordsBack) }
                return false
            }
            LiveTurnActivities.shared?.turnSubmitting(sessionIDs: ids)
            // The client as of the send: a reconnect during the report replaced it.
            let sender = self.client ?? client
            noteKeptChatProfile(chat, for: target, on: sender)
            // Still this chat on this dashboard, checked above: its files
            // are on the host, so they go with the words on the new socket.
            media.move(to: sender)
            let elsewhereReadAtSend = keptTurnElsewhereReads[ObjectIdentifier(chat.state)]
            do {
                let receipt = HermesClient.PromptReceipt()
                let outcome: PromptSubmissionOutcome
                if let sendPrompt = chatResumeLifecycleOperations.sendPrompt {
                    outcome = try await sendPrompt(sender, target, prompt)
                } else {
                    outcome = try await sender.sendPrompt(target, text: prompt, media: media, receipt: receipt)
                }
                // Steered, redirected or queued: a turn was running there
                // already, so the message joined it and its card stands.
                // Admitted: known as its own, so its bubble waits in the
                // pane's dock while Hermes' queue lists it, as on screen.
                if sender.speaksSessionAuthority, let admission = receipt.admissionID {
                    var heldByLostTurn = false
                    act(on: chat) {
                        noteKeptOwnSend(admissionID: admission, rowID: rowID)
                        // A turn a restart cut off holds the chat: the send
                        // waits behind it in the dock, and no turn starts.
                        if !authorityQueue.lost.isEmpty, !shownChat.startedAdmissionIDs.contains(admission) {
                            if messages.contains(where: { $0.id == rowID }) {
                                moveQueuedSendToDock(rowID: rowID, admissionID: admission)
                            }
                            heldByLostTurn = true
                            if shownChat.turnLifecycleEvidence.revision == preSendRevision { setRunning(false) }
                        }
                    }
                    if heldByLostTurn {
                        besideChatLive.moved(chat)
                        return true
                    }
                    if outcome == .queued { await readKeptChatQueue(chat, client: sender, target: target) }
                }
                guard outcome == .accepted else { return true }
                standDownKeptTurnElsewhereRead(chat, pendingAtSend: elsewhereReadAtSend, newTurnAccepted: true)
                startKeptChatLiveActivity(chat, target: target)
                return true
            } catch {
                // A send that failed after Hermes took it: its echo gave the row
                // Hermes' id, or its reply streams. Keep it. A row from
                // elsewhere landing after it (a job's post, another device's
                // message) is no word of this one.
                if let at = chat.state.messages.firstIndex(where: { $0.id == rowID }),
                   chat.state.messages[at].rowId != nil
                    || (replyWasSettled && !chat.state.streamingBuffer.isEmpty) {
                    return true
                }
                discardTurnSurface(runtimeSessionID: target, text: prompt, after: error, reportedOn: reportedOn)
                await detachKeptChatImages(staged.stagedImagePaths, client: sender, target: target)
                chat.state.messages.removeAll { $0.id == rowID }
                act(on: chat) { setRunning(false) }
                besideChatLive.moved(chat)
                // The pane may have gone while the send was out, too.
                if let wordsBack { returnKeptChatWordsIfItsPaneWent(chat, target: target, words: words, back: wordsBack) }
                return false
            }
        }
    }

    /// A message into `chat`'s running turn, by its busy mode as the
    /// composer's goes (`submitWhileBusy`): Steer joins the reply, Interrupt
    /// turns the reply to it (a redirect, which Hermes may queue in its
    /// agent-build window; a Hermes without redirect stops the turn and
    /// sends), Queue has Hermes keep it as the next turn (`queued`, #842).
    /// Shown at once, a steer as a steer row, and off again if it didn't
    /// go, unless Hermes' echo shows it took it. False when it didn't go:
    /// the box keeps the words, or the chat's draft if its pane went.
    /// `filesInterrupt`: files, which go as Queue, stop the turn and go
    /// next where Hermes can, as `sendMessage`'s `interrupts` does.
    private func sendIntoKeptChatTurn(
        _ chat: BackgroundChat, words: String, attachments: [Attachment] = [], target: String, client sender: HermesClient,
        mode: BusyInputMode, filesInterrupt: Bool = false, back wordsBack: KeptChatWordsBack?
    ) async -> Bool {
        noteKeptChatProfile(chat, for: target, on: sender)
        let rowID = appendKeptChatRow(chat, words, attachments: attachments, steer: mode == .steer)
        // Hermes gets a named bot's note; the row shows the words alone.
        let outbound = keptChatMentionAnnotated(chat, words)
        // Set once a send that starts a turn has said where it was sent from.
        var surfaceReportedOn: UUID??
        // What went as the prompt (the files' references ahead of the words)
        // and the images staged for it, taken back if it didn't go.
        var prompt = outbound
        let media = HermesClient.PromptMedia(sender, session: target)
        var stagedImagePaths: [String] = []
        // Set once a send goes as a new turn after the running one ended.
        var freshTurnReplyWasSettled = false
        // The read waiting when a new turn went, stood down together with
        // the turn's start if the send's answer failed after Hermes took it.
        var elsewhereReadAtSend: UUID?
        // The turn evidence when the prompt went: a lifecycle edge after it
        // says the turn ended, so a lost answer mustn't restart it.
        var turnRevisionAtSend: UInt64?
        // A send that may start a turn: where it was sent from goes first
        // (#888), and a turn Hermes starts gets its Live Activity (#605),
        // as the composer's do. A queued one joins the running turn.
        func startTurn(queued: Bool, settlesRunningReply: Bool? = nil) async throws {
            let settlesReply = settlesRunningReply ?? !queued
            if settlesReply {
                // The reply still streaming belongs to the turn that just
                // ended: settle it into its rows before this one starts, as
                // `sendMessage` does, so the streaming evidence below is
                // this send's and not the ended turn's (a Hermes without
                // redirect stops, then sends).
                act(on: chat) { settleKeptChatReplyIntoRows(announcesCompletion: true) }
            }
            var stopping: String?
            if !attachments.isEmpty {
                // Named before the upload: a turn that begins during it runs on.
                let compacts = isCompressing(chat, target: target)
                if queued, filesInterrupt, !compacts,
                   !attachments.contains(where: { $0.voiceSeconds != nil || VoiceMessage.isVoiceMessageFile($0.name) }) {
                    stopping = await sender.interruptibleAdmission(target, profile: keptChatRunsIn(chat))
                }
                let staged = try await stageAttachments(attachments, client: sender, sessionId: target, media: media) { true }
                stagedImagePaths = staged.stagedImagePaths
                prompt = Self.promptText(outbound, fileReferences: staged.fileReferences)
            }
            surfaceReportedOn = .some(activeDashboardID)
            await reportTurnSurface(messageTurnSurface(spoken: false), runtimeSessionID: target, text: prompt)?.value
            if settlesReply {
                LiveTurnActivities.shared?.turnSubmitting(sessionIDs: chat.sessionIDs.union([target]))
                // The running turn is over: a reply streaming from here on
                // is this message's, as the between-turns send reads it.
                freshTurnReplyWasSettled = chat.state.streamingBuffer.isEmpty
            }
            elsewhereReadAtSend = keptTurnElsewhereReads[ObjectIdentifier(chat.state)]
            turnRevisionAtSend = chat.state.turnLifecycleEvidence.revision
            let receipt = HermesClient.PromptReceipt()
            if stopping != nil {
                receipt.rowID = rowID
                chat.state.authorityQueue.noteStoppingSend(receipt)
            }
            let outcome: PromptSubmissionOutcome
            do {
                outcome = try await submitKeptChatPrompt(
                    sender, target: target, words: prompt, queued: queued, stopping: stopping, media: media, receipt: receipt
                )
            } catch {
                if !Self.isAmbiguousPromptDelivery(error) { receipt.noteNotSent() }
                throw error
            }
            // Waiting behind the running turn: its bubble moves to the
            // pane's dock once Hermes' queue lists it, as on screen. One
            // taken as a new turn can be listed too, behind a send whose
            // start hasn't come yet (issue 5162).
            if let admissionID = receipt.admissionID {
                act(on: chat) { noteKeptOwnSend(admissionID: admissionID, rowID: rowID) }
                if outcome == .queued { await readKeptChatQueue(chat, client: sender, target: target) }
            }
            if outcome == .accepted {
                // The turn ended while it went: this one is new, and runs.
                act(on: chat) { setRunning(true) }
                besideChatLive.moved(chat)
                standDownKeptTurnElsewhereRead(chat, pendingAtSend: elsewhereReadAtSend, newTurnAccepted: true)
                startKeptChatLiveActivity(chat, target: target)
            }
        }
        do {
            switch mode {
            case .steer:
                if let steer = chatResumeLifecycleOperations.steer {
                    try await steer(sender, target, outbound)
                } else {
                    try await sender.steer(target, text: outbound, profile: keptChatRunsIn(chat))
                }
            case .interrupt:
                func interruptRunningTurn() async throws -> Bool {
                    do {
                        if let interrupt = chatResumeLifecycleOperations.interrupt {
                            try await interrupt(sender, target)
                        } else {
                            try await sender.cancel(target, profile: keptChatRunsIn(chat))
                        }
                        return true
                    } catch let error as RpcError where isUnsupportedInterrupt(error) {
                        return false
                    }
                }
                do {
                    let outcome: SessionRedirectOutcome
                    if let redirect = chatResumeLifecycleOperations.redirect {
                        outcome = try await redirect(sender, target, outbound)
                    } else {
                        outcome = try await sender.redirect(target, text: outbound, profile: keptChatRunsIn(chat))
                    }
                    // Turned down: Hermes rejects in-place redirect both when
                    // the turn already ended and while it is still running in
                    // its startup/agent-build window or between LLM requests.
                    // Interrupt first if the kept chat is still running so
                    // `prompt.submit` replaces the running turn instead of
                    // queueing behind it (`sender.cancel` is a no-op if the
                    // turn already finished on Hermes).
                    if outcome == .rejected {
                        let settlesRunningReply = chat.isRunning ? try await interruptRunningTurn() : true
                        try await startTurn(queued: false, settlesRunningReply: settlesRunningReply)
                    }
                } catch let error as RpcError where isUnsupportedRedirect(error) {
                    // A Hermes without redirect, or a turn whose startup window
                    // / worker refused redirect: stop the turn if still running,
                    // then send.
                    let settlesRunningReply = chat.isRunning ? try await interruptRunningTurn() : true
                    try await startTurn(queued: false, settlesRunningReply: settlesRunningReply)
                }
            case .queue:
                try await startTurn(queued: true)
            }
            return true
        } catch {
            lifecycleLog.notice("kept chat busy send (\(String(describing: mode), privacy: .public)) failed: \(String(describing: type(of: error)), privacy: .public)")
            // Hermes took it if its echo gave the row Hermes' id, or the new
            // turn it went as streams its reply.
            if let at = chat.state.messages.firstIndex(where: { $0.id == rowID }),
               chat.state.messages[at].rowId != nil
                || (freshTurnReplyWasSettled && !chat.state.streamingBuffer.isEmpty) {
                // A send that went as a new turn runs, exactly as the
                // accepted path marks it: the answer was lost, the turn
                // wasn't. A lifecycle edge that ended the turn keeps it
                // ended, but one from this turn's own deltas still gets its
                // Live Activity and stands the turn-elsewhere read down.
                if freshTurnReplyWasSettled {
                    let sameTurn = turnRevisionAtSend == chat.state.turnLifecycleEvidence.revision
                    let stillRunning = chat.state.turnState.isRunning
                    if sameTurn { act(on: chat) { setRunning(true) } }
                    if sameTurn || stillRunning {
                        besideChatLive.moved(chat)
                        standDownKeptTurnElsewhereRead(chat, pendingAtSend: elsewhereReadAtSend, newTurnAccepted: false)
                        // A newer turn's activity keeps its progress and start
                        // time; the recovered send starts one only when none
                        // is showing for the chat.
                        let ids = chat.sessionIDs.union([target])
                        let activityShown = LiveTurnActivities.shared?.hasActivity(for: ids) == true
                        if LiveTurnActivities.startsRecoveredActivity(sameTurn: sameTurn, hasActivity: activityShown) {
                            startKeptChatLiveActivity(chat, target: target)
                        }
                    }
                }
                return true
            }
            if let reportedOn = surfaceReportedOn {
                discardTurnSurface(runtimeSessionID: target, text: prompt, after: error, reportedOn: reportedOn)
            }
            await detachKeptChatImages(stagedImagePaths, client: sender, target: target)
            chat.state.messages.removeAll { $0.id == rowID }
            chat.state.authorityQueue.stoppingSends.first { $0.rowID == rowID }?.noteNotSent()
            // The new turn never went: the chat isn't running it. Unless its
            // own messageStart already marked it running (a turn Hermes
            // accepted but hasn't spoken in yet).
            if freshTurnReplyWasSettled {
                let newTurnStarted = turnRevisionAtSend != chat.state.turnLifecycleEvidence.revision
                    && chat.state.turnState.isRunning
                if !newTurnStarted { act(on: chat) { setRunning(false) } }
            }
            besideChatLive.moved(chat)
            // The pane may have gone while the send was out.
            if let wordsBack { returnKeptChatWordsIfItsPaneWent(chat, target: target, words: words, back: wordsBack) }
            return false
        }
    }

    /// A send Hermes admitted, in its kept chat (act(on:)): docked at once
    /// when a queue push that came before its receipt listed it.
    private func noteKeptOwnSend(admissionID: String, rowID: String) {
        noteOwnSend(admissionID: admissionID, rowID: rowID)
        if authorityQueue.sessionID != nil { adoptOwnQueuedSends(authorityQueue.rows) }
    }

    private func submitKeptChatPrompt(
        _ sender: HermesClient, target: String, words: String, queued: Bool, stopping: String? = nil,
        media: HermesClient.PromptMedia, receipt: HermesClient.PromptReceipt
    ) async throws -> PromptSubmissionOutcome {
        if queued, let sendQueuedPrompt = chatResumeLifecycleOperations.sendQueuedPrompt {
            return try await sendQueuedPrompt(sender, target, words)
        } else if let sendPrompt = chatResumeLifecycleOperations.sendPrompt {
            return try await sendPrompt(sender, target, words)
        } else {
            return try await sender.sendPrompt(target, text: words, queued: queued, stopping: stopping, media: media, receipt: receipt)
        }
    }

    /// The kept chat's new turn is this box's own: a read waiting for the
    /// message of a turn begun elsewhere stands down (issue 4005). Hermes
    /// answered that the send began a new turn (`newTurnAccepted`): a turn
    /// start seen while it was on its way was its own, and that read stands
    /// down too, or it could draw the send's message a second time (issue
    /// 4014). A recovery stands down only the one waiting when the send
    /// went: a newer one, for a turn begun elsewhere since, keeps reading.
    private func standDownKeptTurnElsewhereRead(_ chat: BackgroundChat, pendingAtSend: UUID?, newTurnAccepted: Bool) {
        let key = ObjectIdentifier(chat.state)
        let standDown = Self.turnElsewhereStandDown(
            current: keptTurnElsewhereReads[key], pendingAtSend: pendingAtSend,
            // A kept chat's read never waits for an end-of-turn read: the
            // kept turn's own end clears it (AppState+BackgroundChats), so
            // `.cancelAndReadAtEnd` can't come back here.
            newTurnAccepted: newTurnAccepted, turnEnded: false
        )
        if standDown != .keep { keptTurnElsewhereReads[key] = nil }
    }

    /// The kept chat's new turn on the Lock Screen (#605), kept current
    /// from its events.
    private func startKeptChatLiveActivity(_ chat: BackgroundChat, target: String) {
        LiveTurnActivities.shared?.turnStarted(
            sessionIDs: chat.sessionIDs.union([target]),
            primaryID: target,
            linkID: chat.durableSessionID,
            title: chat.title,
            profile: chat.profile,
            glowHex: profileGlowColors()[chat.profile]?.hex
                ?? profileGlowTint(chat.profile).flatMap { ProfileGlowRGB(UIColor($0).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))?.hex },
            dashboardID: chat.dashboardID.uuidString
        )
    }

    /// The message as the chat shows it at once: a steer as Hermes keeps
    /// one (`display_kind: "steer"`), so its stored row compares equal.
    /// Returns the row's id.
    @discardableResult
    private func appendKeptChatRow(_ chat: BackgroundChat, _ words: String, attachments: [Attachment] = [], steer: Bool) -> String {
        let id = "\(steer ? "local-steer" : "user-kept")-\(UUID().uuidString)"
        chat.state.messages.append(ChatMessage(
            id: id,
            role: .user,
            content: MessageNormalizer.visibleUserText(words),
            rawContent: MessageNormalizer.rawVoiceText(words),
            timestamp: Self.localTimestamp(),
            author: nil,
            attachments: attachments.isEmpty ? nil : attachments,
            displayKind: steer ? ChatMessage.steerDisplayKind : nil
        ))
        besideChatLive.moved(chat)
        return id
    }

    /// Images staged for a kept chat's send that didn't go would ride on
    /// its next message: they come back off, as the composer's do.
    private func detachKeptChatImages(_ paths: [String], client: HermesClient, target: String) async {
        for path in paths {
            try? await client.detachImage(target, path: path)
        }
    }

    /// Stop on the kept chat's box: interrupts its running turn, whose end
    /// arrives as its events do. False when nothing was stopped.
    @discardableResult
    func stopKeptChatTurn(_ chat: BackgroundChat) async -> Bool {
        guard keptChatTakesMessages(chat), chat.isRunning,
              let targetRuntime = keptChatRuntime(for: chat) else { return false }
        return await actAcrossAwaits(onRuntime: targetRuntime) {
            guard let client, let target = keptChatSendTarget(chat) else { return false }
            noteKeptChatProfile(chat, for: target, on: client)
            do {
                if let interrupt = chatResumeLifecycleOperations.interrupt {
                    try await interrupt(client, target)
                } else {
                    try await client.cancel(target, profile: keptChatRunsIn(chat))
                }
                return true
            } catch {
                lifecycleLog.notice("kept chat stop failed: \(String(describing: type(of: error)), privacy: .public)")
                return false
            }
        }
    }

    /// Where words of `chat`'s that may not go belong once it's known:
    /// its box while it's kept, else its draft, settled now so a sign-out
    /// meanwhile clears them with the drafts.
    func keptChatWordsHome(_ chat: BackgroundChat, target: String) -> (String) -> Void {
        let back = KeptChatWordsBack(
            draftSessionID: chat.durableSessionID
                ?? conversationIdentityIndex.durableID(forRuntime: target, profile: chat.profile)
                ?? target,
            draftsClearCount: composerDraftStore.clearCount(for: chat.dashboardID)
        )
        return { [weak self] words in
            guard let self else { return }
            if self.isKeptChat(chat) {
                self.prefillKeptChatComposer(chat, words)
            } else {
                self.returnKeptChatWordsIfItsPaneWent(chat, target: target, words: words, back: back)
            }
        }
    }

    /// The pane or window that would keep a message's words went with the
    /// keep: closed, or its chat opened in the chat's own column (Swap,
    /// Open in Main Window), or a switch. They go to that chat's draft, on
    /// screen if it's there now, and a notice says so.
    private func returnKeptChatWordsIfItsPaneWent(_ chat: BackgroundChat, target: String, words: String, back: KeptChatWordsBack) {
        let stillKept = isKeptChat(chat)
        guard !stillKept,
              // Signed out since: the drafts were the outgoing
              // account's, and so are these words.
              composerDraftStore.clearCount(for: chat.dashboardID) == back.draftsClearCount else { return }
        returnFailedComposerSubmission(
            ComposerDraft(text: words, attachments: []),
            key: ComposerBar.composerDraftKey(for: back.draftSessionID, profile: chat.profile, dashboard: chat.dashboardID),
            dashboardID: chat.dashboardID,
            title: chat.title,
            stoppedQuietly: true
        )
    }
}

/// Where a kept chat's message's words go back, settled before its report:
/// the chat's draft id (its stored id, or a runtime id resolved in the
/// chat's own profile), and the drafts' clear count a sign-out moves on.
private struct KeptChatWordsBack {
    let draftSessionID: String
    let draftsClearCount: UInt64
}
