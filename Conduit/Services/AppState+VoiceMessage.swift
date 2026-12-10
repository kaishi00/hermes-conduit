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
    /// Why a voice message can't go right now, or nil when it can.
    var voiceMessageUnavailableReason: String? {
        switch composerAction(hasText: true, hasAttachments: true) {
        case .send:
            return nil
        case .steer, .interrupt, .queue, .stop:
            return AppLocalization.string("Voice messages send once the reply has finished.", table: .voice)
        case .unavailable:
            return AppLocalization.string("Voice messages send once Conduit is connected to the chat.", table: .voice)
        }
    }

    /// Starts a voice message in the open chat.
    func startVoiceMessage(recorder: VoiceMessageRecorder = .shared) async {
        guard !recorder.isActive else { return }
        await recorder.start(
            sessionID: activeSessionId,
            keptAs: durableComposerDraftKeyOnScreen,
            hermesGateway: { [weak self] in self?.makeVoiceGateway() }
        )
    }

    /// Offers the chat on screen's kept voice message again, one Conduit
    /// stopped before it was sent, when nothing else is recording. Never
    /// sent on its own: the person sends it or throws it away.
    func restoreKeptVoiceMessage(
        recorder: VoiceMessageRecorder = .shared,
        store: KeptVoiceMessageStore = .shared
    ) {
        guard !recorder.isActive else { return }
        let key = durableComposerDraftKeyOnScreen
        let kept = store.messages().first { message in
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
    /// so it can be sent again or thrown away.
    @discardableResult
    func sendRecordedVoiceMessage(recorder: VoiceMessageRecorder = .shared) async -> Bool {
        // The composer's own limit (Settings), as for any attached file.
        let limitMegabytes = AttachmentSizeLimit.clampedMegabytes(
            UserDefaults.standard.object(forKey: AttachmentSizeLimit.preferenceKey) as? Int
                ?? AttachmentSizeLimit.defaultMegabytes
        )
        guard let recording = recorder.recording, !recorder.isSending else { return false }
        recorder.isSending = true
        defer { recorder.isSending = false }
        // Locked or left right after Send: the send goes on in iOS's
        // background time (issue 4223).
        let endBackgroundTime = BackgroundTaskHold.begin("conduit.voiceMessage.send")
        defer { endBackgroundTime() }
        // Recorded while the chat was still being read back (issue 4224):
        // it goes once the chat is ready, as a typed message waits.
        if composerWaitsForResync {
            await waitForChatOnScreenToSettle()
        }
        // By the chat's durable id: the read-back may have bound it a new
        // runtime id since the recording started.
        guard recorder.sessionID == activeSessionId
                || recorder.sessionID.map(durableComposerSessionID) == activeSessionId.map(durableComposerSessionID) else {
            // Another chat opened meanwhile: not this one's message.
            recorder.cancel()
            return false
        }
        if let reason = voiceMessageUnavailableReason {
            recorder.errorMessage = reason
            return false
        }
        let context = composerSubmissionContext()
        let name = recording.url.lastPathComponent
        let source = recording.url
        let outcome = await Task.detached(priority: .userInitiated) {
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
        let attachment: Attachment
        switch outcome {
        case .staged(let staged):
            attachment = staged
        case .tooLarge:
            recorder.errorMessage = AttachmentSizeLimit.voiceTooLargeMessage(megabytes: limitMegabytes)
            return false
        case .failed:
            recorder.errorMessage = AppLocalization.string("Couldn't prepare the voice message.", table: .voice)
            return false
        }
        // Still this chat's, and nobody threw it away while it was copied.
        guard recorder.recording == recording, activeSessionId == context.sessionID else {
            if let staged = URL(string: attachment.uri) { try? FileManager.default.removeItem(at: staged) }
            return false
        }
        let text = VoiceMessage.promptText(
            duration: recording.duration,
            transcript: recording.transcript,
            complete: recording.transcriptIsComplete
        )
        Haptics.medium()
        // From here the message may reach the chat even when the send
        // reports a failure (its answer lost on the way), so the mark stays
        // until the message is sent or thrown away.
        recorder.noteSendStarted()
        let sent = await submitComposer(text: text, attachments: [attachment], context: context)
        guard sent else {
            if recorder.recording == recording {
                recorder.errorMessage = AppLocalization.string("Couldn't send the voice message. Try again.", table: .voice)
            }
            Haptics.error()
            return false
        }
        if recorder.recording == recording { recorder.finishSending() }
        return true
    }

    /// Sends the recording `take` (a held one let go, or a locked one's
    /// Send, recording or paused): it stops, its last words settle, and it
    /// goes once, in the chat it was made for. Nothing goes when it was
    /// cancelled or replaced meanwhile, or another send of it is under way,
    /// so a release, a Send tap and a late start never send twice or send
    /// a newer recording. A start still coming up is waited on for at most
    /// `startWait`; past that the recording stays, with its controls.
    @discardableResult
    func sendVoiceMessageWhenStopped(
        take: UInt64,
        recorder: VoiceMessageRecorder = .shared,
        startWait: Duration = .seconds(5)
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
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard recorder.take == take else { return false }
        if recorder.phase == .recording || recorder.phase == .paused {
            await recorder.stop()
        }
        // Already stopping on its own (the length cap, or the microphone
        // went away): still sent once it's ready.
        while recorder.take == take, recorder.phase == .finishing {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard recorder.take == take, recorder.phase == .recorded else { return false }
        return await sendRecordedVoiceMessage(recorder: recorder)
    }
}
