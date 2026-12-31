//
//  AppState+VoiceMessage.swift
//  Conduit
//
//  Sending a recorded voice message (VoiceMessageRecorder) in the open
//  chat: the audio goes as a file attachment, like any file the composer
//  attaches, and the prompt carries what was said. Its last words and the
//  send keep going for a while once Conduit leaves the screen, and a
//  message Conduit stopped before sending comes back to its chat, ready
//  to send (issue 4223).
//

import Foundation
import UniformTypeIdentifiers

extension AppState {
    /// Why a voice message can't go right now, or nil when it can. A reply
    /// running doesn't stop it (`submitVoiceMessage`, issue 5246).
    var voiceMessageUnavailableReason: String? {
        switch composerAction(hasText: true, hasAttachments: true) {
        case .send, .steer, .interrupt, .queue, .stop:
            return nil
        case .unavailable:
            // Another chat on its way hasn't replaced the one on screen
            // (issue 4354): the hidden chat takes nothing, connected or not.
            if chatScreenAwaitsAnotherChat {
                return AppLocalization.string("Voice messages send once the chat you opened is on screen.", table: .voice)
            }
            return AppLocalization.string("Voice messages send once Conduit is connected to the chat.", table: .voice)
        }
    }

    /// Starts a voice message in the open chat.
    func startVoiceMessage(recorder: VoiceMessageRecorder = .shared) async {
        guard !recorder.isActive else { return }
        await recorder.start(
            sessionID: activeSessionId,
            keptAs: durableComposerDraftKeyOnScreen,
            hermesGateway: { [weak self] in
                let gateway = self?.makeOpenChatMicGateway()
                gateway?.writesVoiceMessagesOnArrival = self?.onChatRuntimeValue(unreachable: false) {
                    self?.notifierPlugin.reports(VoiceMessageArrival.capability) == true
                } == true
                return gateway
            }
        )
    }

    /// Offers the chat on screen's kept voice message again, one Conduit
    /// stopped before it was sent, when nothing else is recording. Never
    /// sent on its own: the person sends it or throws it away.
    func restoreKeptVoiceMessage(
        recorder: VoiceMessageRecorder = .shared,
        store: KeptVoiceMessageStore? = nil
    ) {
        guard !recorder.isActive else { return }
        let store = store ?? recorder.keptMessageStore
        let key = durableComposerDraftKeyOnScreen
        let kept = store.messages().first { message in
            // One on its way to its chat already isn't offered again.
            guard !recorder.isHandedOff(message.fileName) else { return false }
            let keptKey = ComposerDraftKey(dashboard: message.dashboard, profile: message.profile, sessionID: message.sessionID)
            return keptKey.dashboard == key.dashboard && keptKey.profile == key.profile
                && composerDraftKeysAreSameChat(keptKey, key)
        }
        guard let kept else { return }
        recorder.restore(kept, sessionID: activeSessionId)
    }

    /// A dashboard's kept voice messages at its sign-out or move to another
    /// server, the one on the recorder too (nil: a server not yet saved,
    /// at its sign-out or a move away from it). The other dashboards'
    /// stay, as their drafts do.
    func forgetKeptVoiceMessages(
        ofDashboard dashboard: UUID?,
        recorder: VoiceMessageRecorder = .shared,
        store: KeptVoiceMessageStore = .shared
    ) {
        recorder.forgetKept(ofDashboard: dashboard)
        store.removeMessages(ofDashboard: dashboard)
    }

    /// Sends the recorder's finished message in the chat it was made for.
    /// Returns false when it couldn't: the recording stays, with a reason,
    /// so it can be sent again or thrown away. Another chat opened since
    /// Send was tapped doesn't get it, and doesn't stop it: it goes on to
    /// its own chat (`sendVoiceMessageToItsChat`). `files`: what was
    /// attached in its chat's composer, which goes with it as it does with
    /// typed words (issue 5631); the composer takes them back on false.
    @discardableResult
    func sendRecordedVoiceMessage(files: [Attachment] = [], recorder: VoiceMessageRecorder = .shared) async -> Bool {
        // The composer's own limit (Settings), as for any attached file.
        let limitMegabytes = AttachmentSizeLimit.clampedMegabytes(
            UserDefaults.standard.object(forKey: AttachmentSizeLimit.preferenceKey) as? Int
                ?? AttachmentSizeLimit.defaultMegabytes
        )
        guard let recording = recorder.recording, !recorder.isSending else { return false }
        recorder.isSending = true
        // Only this take's: one handed off to its chat frees the recorder,
        // and a newer take's send is its own.
        let sendTake = recorder.take
        defer { if recorder.take == sendTake { recorder.isSending = false } }
        // Locked or left right after Send: the send goes on in iOS's
        // background time (issue 4223).
        let endBackgroundTime = BackgroundTaskHold.begin("conduit.voiceMessage.send")
        defer { endBackgroundTime() }
        // Recorded while the chat was still being read back (issue 4224):
        // it goes once the chat is ready, as a typed message waits.
        if composerWaitsForResync, voiceMessageIsForChatOnScreen(recorder) {
            await waitForChatOnScreenToSettle()
        }
        guard voiceMessageIsForChatOnScreen(recorder) else {
            return await sendVoiceMessageToItsChat(files: files, recorder: recorder, limitMegabytes: limitMegabytes)
        }
        if let reason = voiceMessageUnavailableReason {
            recorder.errorMessage = reason
            return false
        }
        let context = composerSubmissionContext()
        // It couldn't be copied for the send: the reason shows with it, or,
        // its chat left meanwhile, it is kept for that chat (the recorder
        // free for the one on screen) and the composer gives the reason.
        // Thrown away or replaced meanwhile, there's nothing to say.
        func notStaged(_ reason: String) -> Bool {
            guard recorder.recording == recording else { return false }
            guard !voiceMessageIsForChatOnScreen(recorder) else {
                // An earlier send of it started (a submit that failed, or a
                // copy restored after an answer that never came): it may be
                // in the chat already, and that warning stays over this reason.
                recorder.errorMessage = recorder.keptMessageStore.message(for: recording.url)?.sendStarted == true
                    ? VoiceMessageRecorder.mayAlreadyBeInTheChatNote
                    : reason
                return false
            }
            let kept = recorder.keptFor
            if let handedOff = recorder.handOff() {
                keepVoiceMessageForItsChat(handedOff, kept: kept, recorder: recorder, reason: reason)
            }
            return false
        }
        let attachment: Attachment
        switch await Self.stageVoiceMessage(recording, limitMegabytes: limitMegabytes) {
        case .staged(let staged):
            attachment = staged
        case .tooLarge:
            return notStaged(AttachmentSizeLimit.voiceTooLargeMessage(megabytes: limitMegabytes))
        case .failed:
            return notStaged(AppLocalization.string("Couldn't prepare the voice message.", table: .voice))
        }
        // Nobody threw it away while it was copied.
        guard recorder.recording == recording else {
            if let staged = URL(string: attachment.uri) { try? FileManager.default.removeItem(at: staged) }
            return false
        }
        // Another chat opened while it was copied: it goes to its own.
        guard activeSessionId == context.sessionID else {
            return await sendVoiceMessageToItsChat(files: files, recorder: recorder, limitMegabytes: limitMegabytes, staged: attachment)
        }
        Haptics.medium()
        // From here the message may reach the chat even when the send
        // reports a failure (its answer lost on the way), so the mark stays
        // until the message is sent or thrown away.
        recorder.noteSendStarted()
        // The chat's own Hermes, on another combined dashboard too.
        if onChatRuntimeValue(unreachable: false, { hermesWritesVoiceMessage(recording) }) {
            return await submitVoiceMessageForWriting(
                recording, attachment: attachment, files: files, context: context, recorder: recorder
            )
        }
        let sent = await submitVoiceMessage(recording, attachment: attachment, files: files, context: context)
        guard sent else {
            // Another chat opened while it was on its way: it may have
            // reached Hermes all the same, so it isn't sent again on its
            // own. It waits in its chat, saying it may already be there.
            if recorder.recording == recording, !voiceMessageIsForChatOnScreen(recorder) {
                let kept = recorder.keptFor
                if let handedOff = recorder.handOff() {
                    keepVoiceMessageForItsChat(handedOff, kept: kept, recorder: recorder)
                }
                return false
            }
            if recorder.recording == recording {
                // Its send started: the request may have reached Hermes with
                // only its answer lost, as the kept copy already says (issue
                // 4318). An offline or busy chat was refused above, before it
                // started, so this rarely warns about one that never went.
                recorder.errorMessage = VoiceMessageRecorder.mayAlreadyBeInTheChatNote
            }
            Haptics.error()
            return false
        }
        if recorder.recording == recording { recorder.finishSending() }
        return true
    }

    /// The recording as the open chat's next turn, its audio with it. With a
    /// reply running it follows the chat's During a response, as typed words
    /// do (issue 5246): Steer and Interrupt take text alone, so the words go
    /// without the audio; with Queue, without all of its words, or with
    /// other files along, the recording waits its turn as any file does.
    private func submitVoiceMessage(
        _ recording: VoiceMessageRecorder.Recording,
        attachment: Attachment,
        files: [Attachment],
        context: ComposerSubmissionContext
    ) async -> Bool {
        let prompt = VoiceMessage.promptText(
            duration: recording.duration,
            transcript: recording.transcript,
            complete: recording.transcriptIsComplete
        )
        let words = recording.transcriptIsComplete
            ? recording.transcript.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let mode = chatBusyInputMode
        guard mode != .queue, !words.isEmpty, files.isEmpty else {
            return await submitComposer(text: prompt, attachments: [attachment] + files, context: context)
        }
        // Whether a reply runs is the send's to say: it asks Hermes first
        // when this phone's own idea may be old.
        var replyIsRunning = false
        let sent = await submitComposer(
            text: prompt, attachments: [attachment], context: context, onBusy: { replyIsRunning = true }
        )
        guard !sent, replyIsRunning else { return sent }
        // The words go alone; a retry stages the audio again.
        if let staged = URL(string: attachment.uri) { try? FileManager.default.removeItem(at: staged) }
        return await submitComposer(text: words, context: context, busyMode: mode, runsSlashCommands: false)
    }

    /// Whether Hermes writes this one's words when it arrives (issue 5291):
    /// the voice message engine is Hermes' own, its live words didn't cover
    /// the recording, and the plugin can. A plugin not read yet (a kept
    /// message sent right after launch) may have been left its words, so it
    /// goes the same way, and is written out from here when it can't.
    private func hermesWritesVoiceMessage(_ recording: VoiceMessageRecorder.Recording) -> Bool {
        !recording.transcriptIsComplete && VoiceMessageEngine.current() == .hermes
            && (notifierPlugin.state == .unknown || notifierPlugin.reports(VoiceMessageArrival.capability))
    }

    /// Sends the recording for Hermes to write out: one upload, and its
    /// bubble is in the chat with the recorder free for the next message
    /// while Hermes writes the words. The recording stays kept until Hermes
    /// says it went; one that may not have comes back, saying so.
    private func submitVoiceMessageForWriting(
        _ recording: VoiceMessageRecorder.Recording,
        attachment: Attachment,
        files: [Attachment],
        context: ComposerSubmissionContext,
        recorder: VoiceMessageRecorder
    ) async -> Bool {
        let kept = recorder.keptFor
        guard let handedOff = recorder.handOff() else { return false }
        var attachment = attachment
        attachment.voiceSeconds = recording.duration
        attachment.voiceHeard = recording.transcript
        let sent = await submitComposer(
            text: VoiceMessage.unwrittenText(duration: recording.duration), attachments: [attachment] + files, context: context
        )
        guard sent else {
            keepVoiceMessageForItsChat(handedOff, kept: kept, recorder: recorder, mayHaveGone: true)
            Haptics.error()
            return false
        }
        recorder.endHandOff(handedOff, sent: true)
        return true
    }

    /// Hands a voice message whose file is in its chat already to Hermes,
    /// which writes its words and sends it. Nil when Hermes didn't send it,
    /// for the caller to (`VoiceMessageArrival.send`). `busy`: what a reply
    /// running by then does with it.
    func sendVoiceMessageOnArrival(
        seconds: TimeInterval,
        reference: String?,
        sessionID: String,
        client: HermesClient,
        busy: BusyInputMode
    ) async throws -> VoiceMessageArrival.Sent? {
        // Only over the connection its file went up on: another dashboard on
        // screen since is never told of this one's chat.
        guard self.client === client, notifierPlugin.reports(VoiceMessageArrival.capability), let reference,
              let file = client.voiceMessageFiles.removeValue(forKey: reference), !file.isEmpty else { return nil }
        let profile = client.sessionProfile(for: sessionID) ?? activeProfile
        let parameter = notifierPlugin.dashboardProfileParameter
        let dashboard = activeDashboardID
        let message = VoiceMessageArrival.Message(
            id: "voice-\(UUID().uuidString.lowercased())", sessionID: sessionID, file: file, reference: reference,
            seconds: seconds, busy: busy, surface: messageTurnSurface(spoken: false).withoutWords
        )
        return try await VoiceMessageArrival.send(
            message,
            reachable: { [weak self] in self?.activeDashboardID == dashboard },
            route: { DashboardPath.withProfile($0, profile: profile, parameter: parameter) }
        ) { [weak self] path, method, body in
            if let requester = self?.voiceMessageRequester { return try await requester(path, method, body) }
            guard let bridge = self?.dashboardTicketBridge, !bridge.isInvalidated else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await VoiceMessageArrival.ask(bridge, path: path, method: method, body: body)
        }
    }

    func transcribeVoiceMessage(atAttachment attachment: Attachment, sessionID: String) async -> String {
        guard let url = URL(string: attachment.uri) else { return "" }
        return await transcribeVoiceMessage(at: url, sessionID: sessionID)
    }

    /// The profile that writes out a voice message for the chat
    /// `sessionID`, on screen or left: its bot's, as the chat's mic
    /// (`openChatMicProfile`, issue 5623), else the profile in use.
    func voiceMessageProfile(forSession sessionID: String) -> String {
        botScopeProfile(forSessionIDs: [sessionID], workspaceProfile: activeProfile)
            ?? chatOnScreenWorkstream(forSession: [sessionID])?.profile
            ?? farChatDashboardIDInScope.flatMap { farBot(named: [sessionID], in: $0)?.name }
            ?? client?.sessionProfile(for: sessionID)
            ?? activeProfile
    }

    /// A voice message's words from Hermes' transcription, for one Hermes
    /// was to write out and didn't. Empty when it can't: the audio still goes.
    func transcribeVoiceMessage(at url: URL, sessionID: String) async -> String {
        // This Hermes', though another is on screen once the file is read.
        guard let gateway = makeVoiceGateway(profile: voiceMessageProfile(forSession: sessionID)), let audio = await VoiceMessageArrival.audio(at: url),
              let heard = try? await gateway.transcribe(audio) else { return "" }
        return DictationCorrections.apply(heard)
    }

    /// Whether the recorder's message is for the chat on screen: by its
    /// durable id too, since the read-back may have bound it a new runtime
    /// id since the recording started.
    func voiceMessageIsForChatOnScreen(_ recorder: VoiceMessageRecorder) -> Bool {
        voiceMessageIsForChat(recorder.sessionID, onScreen: activeSessionId)
    }

    private func voiceMessageIsForChat(_ sessionID: String?, onScreen: String?) -> Bool {
        sessionID == onScreen || sessionID.map(durableComposerSessionID) == onScreen.map(durableComposerSessionID)
    }

    /// Sends the recorder's message to the chat it was recorded in after
    /// another chat opened (Send tapped, then the chat left before it
    /// went): to that chat's session by id, as a message written in a chat
    /// kept beside the open one goes (AppState+KeptChatSend.swift), so it
    /// never lands in the chat on screen. The recorder is free at once for
    /// the next message. When it can't go (its chat has no session yet,
    /// another server or profile is on screen, its id now names another
    /// chat, or the send failed), it
    /// stays kept for its chat and comes back there, ready to send
    /// (issue 4223's KeptVoiceMessageStore), and the composer says so.
    /// `files` go with it; `staged`: its attachment, already copied for
    /// the send.
    private func sendVoiceMessageToItsChat(
        files: [Attachment],
        recorder: VoiceMessageRecorder,
        limitMegabytes: Int,
        staged: Attachment? = nil
    ) async -> Bool {
        let target = recorder.sessionID
        let kept = recorder.keptFor
        guard let recording = recorder.handOff() else { return false }
        var attachment = staged
        // Set as its prompt goes: it may have landed even if the kept copy
        // couldn't be marked (`noteSendStarted`'s write can fail quietly),
        // so this, not only the kept copy's `sendStarted`, says so.
        var promptTried = false
        // Left staged, the pictures would ride on that chat's next message.
        var stagedImagePaths: [String] = []
        let sender = self.client
        func notSent(_ reason: String? = nil) -> Bool {
            if let copy = attachment.flatMap({ URL(string: $0.uri) }) { try? FileManager.default.removeItem(at: copy) }
            if !stagedImagePaths.isEmpty, let target, let sender {
                let paths = stagedImagePaths
                Task { for path in paths { try? await sender.detachImage(target, path: path) } }
            }
            keepVoiceMessageForItsChat(recording, kept: kept, recorder: recorder, reason: reason, mayHaveGone: promptTried)
            return false
        }
        guard let target, let kept, let client = sender else { return notSent() }
        // The server, profile and connection it was recorded on, still: a
        // switch while its audio went up would send it from another. And
        // its runtime id still its chat's: a read-back may hand that id to
        // another chat meanwhile, and its audio and words would land there.
        func stillWhereItWasRecorded() -> Bool {
            self.client === client && durableComposerDraftKeyOnScreen.dashboard == kept.dashboard
                && profilesMatch(kept.profile, activeProfile)
                && durableComposerSessionID(for: target) == kept.sessionID
        }
        guard stillWhereItWasRecorded() else { return notSent() }
        if attachment == nil {
            switch await Self.stageVoiceMessage(recording, limitMegabytes: limitMegabytes) {
            case .staged(let copy):
                attachment = copy
            case .tooLarge:
                return notSent(AttachmentSizeLimit.voiceTooLargeMessage(megabytes: limitMegabytes))
            case .failed:
                return notSent(AppLocalization.string("Couldn't prepare the voice message.", table: .voice))
            }
        }
        guard let file = attachment, stillWhereItWasRecorded() else { return notSent() }
        var transcript = recording.transcript
        var isComplete = recording.transcriptIsComplete
        // The plugin sends one file: with others along, the words are
        // written out for here and it all goes in one prompt. Before they go
        // up, so none rides on another message of this chat meanwhile.
        if !files.isEmpty, hermesWritesVoiceMessage(recording) {
            let heard = await transcribeVoiceMessage(at: recording.url, sessionID: target)
            if !heard.isEmpty { (transcript, isComplete) = (heard, true) }
            guard stillWhereItWasRecorded() else { return notSent() }
        }
        let media = HermesClient.PromptMedia(client, session: target)
        let fileReferences: [String]
        do {
            // The check just above covers before its audio goes up;
            // `isCurrent` covers after (an upload under way isn't stopped).
            let up = try await stageAttachments(
                [file] + files, client: client, sessionId: target, media: media, isCurrent: stillWhereItWasRecorded
            )
            fileReferences = up.fileReferences
            stagedImagePaths = up.stagedImagePaths
        } catch {
            lifecycleLog.notice("voice message for a left chat: attachment failed \(String(describing: type(of: error)), privacy: .public)")
            return notSent()
        }
        if files.isEmpty, hermesWritesVoiceMessage(recording) {
            recorder.noteSendStarted(of: recording)
            promptTried = true
            do {
                if try await sendVoiceMessageOnArrival(
                    seconds: recording.duration, reference: fileReferences.first, sessionID: target, client: client,
                    // Never steering the reply of a chat that was left, as below.
                    busy: .queue
                ) != nil {
                    recorder.endHandOff(recording, sent: true)
                    return true
                }
            } catch {
                return notSent()
            }
            guard stillWhereItWasRecorded() else { return notSent() }
            let heard = await transcribeVoiceMessage(at: recording.url, sessionID: target)
            if !heard.isEmpty { (transcript, isComplete) = (heard, true) }
            guard stillWhereItWasRecorded() else { return notSent() }
        }
        let prompt = Self.promptText(
            VoiceMessage.promptText(duration: recording.duration, transcript: transcript, complete: isComplete),
            fileReferences: fileReferences
        )
        let reportedOn = activeDashboardID
        await reportTurnSurface(messageTurnSurface(spoken: false), runtimeSessionID: target, text: prompt)?.value
        guard stillWhereItWasRecorded() else {
            discardTurnSurface(runtimeSessionID: target, text: prompt, after: CancellationError(), reportedOn: reportedOn)
            return notSent()
        }
        // Its chat's reply still running (left mid-reply and followed): it
        // waits its turn as files do (#1146), never steering the reply.
        // Back on screen meanwhile, its own turn state says so.
        let queued = backgroundChats.contains { $0.sessionIDs.contains(target) && $0.isRunning }
            || (voiceMessageIsForChat(target, onScreen: activeSessionId) && turnState.isRunning)
        // From here it may reach its chat even when the send reports a
        // failure, so a kept copy says it may already be there.
        recorder.noteSendStarted(of: recording)
        promptTried = true
        do {
            if queued, let sendQueuedPrompt = chatResumeLifecycleOperations.sendQueuedPrompt {
                _ = try await sendQueuedPrompt(client, target, prompt)
            } else if queued {
                _ = try await client.sendPrompt(target, text: prompt, queued: true, media: media)
            } else if let sendPrompt = chatResumeLifecycleOperations.sendPrompt {
                _ = try await sendPrompt(client, target, prompt)
            } else {
                _ = try await client.sendPrompt(target, text: prompt, media: media)
            }
        } catch {
            discardTurnSurface(runtimeSessionID: target, text: prompt, after: error, reportedOn: reportedOn)
            return notSent()
        }
        recorder.endHandOff(recording, sent: true)
        return true
    }

    /// A handed-off message that didn't go to its chat: kept for it, to
    /// come back there ready to send (never sent on its own), and the
    /// composer says where it waits unless it's back on screen already.
    private func keepVoiceMessageForItsChat(
        _ recording: VoiceMessageRecorder.Recording,
        kept: ComposerDraftKey?,
        recorder: VoiceMessageRecorder,
        reason: String? = nil,
        mayHaveGone: Bool = false
    ) {
        recorder.endHandOff(recording, sent: false)
        // Said only when it is kept: its description written. Not kept, a
        // reason it stopped for still shows, without saying where it waits.
        guard kept != nil, let keptCopy = recorder.keptMessageStore.message(for: recording.url) else {
            if let reason { errorMessage = reason }
            return
        }
        // It may have landed once a send of it started, this one or an
        // earlier one (a send whose answer was lost): that warning wins over
        // a reason this attempt stopped for.
        let uncertain = mayHaveGone || keptCopy.sendStarted
        // Its chat may be the one on screen again by now, where it comes
        // back with its own note; otherwise the composer's error line says
        // why it didn't go, or where it waits, even while another
        // recording runs.
        restoreKeptVoiceMessage(recorder: recorder)
        if recorder.recording?.url != recording.url {
            errorMessage = uncertain
                ? AppLocalization.string(
                    "Conduit couldn't confirm your voice message went. It's waiting in the chat you recorded it in.", table: .voice
                )
                : reason ?? AppLocalization.string(
                    "Your voice message wasn't sent. It's waiting in the chat you recorded it in.", table: .voice
                )
        } else if let reason, !uncertain {
            recorder.errorMessage = reason
        }
    }

    /// The recording's copy staged as the message's attachment, off the
    /// main actor.
    nonisolated private static func stageVoiceMessage(
        _ recording: VoiceMessageRecorder.Recording,
        limitMegabytes: Int
    ) async -> AttachmentStaging.StagedImport {
        let name = recording.url.lastPathComponent
        let source = recording.url
        return await Task.detached(priority: .userInitiated) {
            do {
                let staged = try AttachmentStaging.destination(for: name)
                try FileManager.default.copyItem(at: source, to: staged)
                return AttachmentStaging.finishStaging(
                    fileAt: staged,
                    name: name,
                    type: UTType(filenameExtension: "m4a"),
                    limitMegabytes: limitMegabytes
                )
            } catch {
                return AttachmentStaging.StagedImport.failed(name)
            }
        }.value
    }

    /// Sends the recording `take` (a held one let go, or a locked one's
    /// Send, recording or paused): it stops, its last words settle, and it
    /// goes once, in the chat it was made for. Nothing goes when it was
    /// cancelled or replaced meanwhile, or another send of it is under way,
    /// so a release, a Send tap and a late start never send twice or send
    /// a newer recording. A start still coming up is waited on for at most
    /// `startWait`; past that the recording stays, with its controls, in
    /// its chat, or is thrown away (nothing was recorded) once another
    /// chat is on screen, so it never records for a chat that's gone.
    @discardableResult
    func sendVoiceMessageWhenStopped(
        take: UInt64,
        files: [Attachment] = [],
        recorder: VoiceMessageRecorder = .shared,
        startWait: Duration = .seconds(5),
        finishWait: Duration = .seconds(10)
    ) async -> Bool {
        guard recorder.requestSend(take: take) else { return false }
        defer { recorder.endSendRequest(take: take) }
        // Its last words settle and it goes even once Conduit is locked or
        // left (issue 4223).
        let endBackgroundTime = BackgroundTaskHold.begin("conduit.voiceMessage.stopAndSend")
        defer { endBackgroundTime() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: startWait)
        while recorder.take == take, recorder.phase == .starting {
            guard !Task.isCancelled else { return false }
            guard clock.now < deadline else {
                if !voiceMessageIsForChatOnScreen(recorder) { recorder.cancel() }
                return false
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return false
            }
        }
        guard !Task.isCancelled, recorder.take == take else { return false }
        if recorder.phase == .recording || recorder.phase == .paused {
            await recorder.stop()
        }
        // Already stopping on its own (the length cap, or the microphone
        // went away): still sent once it's ready, bounded by `finishWait`.
        let finishDeadline = clock.now.advanced(by: finishWait)
        while recorder.take == take, recorder.phase == .finishing {
            guard !Task.isCancelled, clock.now < finishDeadline else { return false }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return false
            }
        }
        guard !Task.isCancelled, recorder.take == take, recorder.phase == .recorded else { return false }
        return await sendRecordedVoiceMessage(files: files, recorder: recorder)
    }
}
