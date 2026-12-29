//
//  AppState+VoiceConversation.swift
//  Conduit
//
//  Voice conversations and Read Aloud: what can start one, voice
//  preferences, switching voice modes, opening and closing a call, CarPlay,
//  waiting for the transport, and the voice tests in Settings. Moved out
//  of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Voice conversations and Read Aloud

    /// Hermes' surface for a spoken turn: its note asks for plain, short,
    /// speakable prose in the model input only. The same send also marks
    /// `voice_turn`, so Hermes answers on its voice model when one is set.
    static let spokenPromptSurface = "voice-live"

    /// Voice uses the same submission and active-turn interruption policy as
    /// the composer. Keeping this seam here prevents audio UI from inferring
    /// request state from transcript timing.
    func submitVoiceTranscript(_ transcript: String) async -> Bool {
        // Said while the connection is coming back from a drop (a car
        // losing signal): the turn, and a yes or no in it, wait for the
        // connection rather than fail (#1060).
        await waitForTransportIfDropped()
        guard !Task.isCancelled else { return false }
        // Classic joined a turn paused on an approval or question (a call
        // from Hermes, issue 2791): the words answer it as in Classic's own
        // answer window, a steer, and the turn's reply is the one this voice
        // turn waits for. Sent as a new turn they would queue behind the
        // paused one, or stop it.
        if openChatWaitsOnUserAnswer {
            switch await steerForVoice(transcript) {
            case .steered: return true
            case .failed: return false
            // The turn ended meanwhile: the words go as a new turn, the
            // card already tried.
            case .noRunningTurn: break
            }
        } else {
            // A yes or no to the one card waiting answers it first (Hermes
            // can't approve for the user); Hermes then hears the words and
            // how it went.
            await answerWaitingBySpeech(transcript)
        }
        guard !Task.isCancelled else { return false }
        // A scheduled run's call talks in a new chat: its first turn carries
        // the run's latest messages (issue 4376), put back if it didn't go.
        let runContext = classicCallRunContext
        let runFrom = classicCallRun
        classicCallRunContext = nil
        let text = transcript + (runContext ?? "")
        // Passed directly on this submission rather than via shared mutable
        // state, so an interleaved typed send with identical text is never
        // marked as a spoken voice turn.
        let sent = await submitComposerForCall(text: text, voiceTurn: true)
        // Back for a retry in the same call only: a hang-up meanwhile cleared
        // the run, and its turns never go with a later call.
        if !sent, let runContext, classicCallRunContext == nil, showVoiceSheet, runFrom != nil, classicCallRun == runFrom {
            classicCallRunContext = runContext
        }
        return sent
    }

    /// Words `submitVoiceTranscript` sends now wait for a turn of their own
    /// behind the running one. Not when they answer a card that turn waits
    /// on, nor on a gateway without Queue, known once it refused them.
    var voiceWordsQueueBehindRunningTurn: Bool {
        turnState.isRunning && chatBusyInputMode == .queue && !openChatWaitsOnUserAnswer
            && client?.refusesQueuedPrompts != true
    }

    /// Speech while Hermes thinks: the words steer the running turn, as
    /// the composer's Steer does, whatever the composer's busy mode is.
    /// With no running turn the controller sends them as a new turn; a
    /// failed steer is never resubmitted, so it can't duplicate the words.
    func steerForVoice(_ text: String) async -> VoiceSteerOutcome {
        // A yes or no to the approval the running turn waits on (or another
        // card waiting) answers it, and the turn goes on from there.
        // Mid-reconnect, wait for the chat to be back first (#1060).
        await waitForTransportIfDropped()
        guard !Task.isCancelled else { return .failed }
        if await answerWaitingBySpeech(text) { return .steered }
        guard !Task.isCancelled else { return .failed }
        switch turnState {
        case .running:
            return await steer(text, surfacesFailure: false) ? .steered : .failed
        case .idle, .unsupportedGateway:
            return .noRunningTurn
        case .synchronizing, .reconnecting:
            // The turn may still be running server-side: don't start a
            // second one with the user's words.
            return .failed
        }
    }

    /// Stops the authoritative Hermes turn when a spoken stop command,
    /// barge-in, or Voice orphan cancellation wins the race with model
    /// generation. Reports whether the cancellation succeeded.
    func interruptForVoice() async -> Bool {
        await cancelCurrent()
    }

    /// Any cancel of the open chat's turn (Voice's, the composer's Stop,
    /// /stop, a send that replaces the turn) notes it first, so a Voice
    /// conversation never hears it again (`takeVoiceEventAfterCancel`).
    /// Only a turn the chat shows running is cancelled, so only that one is
    /// noted. The socket may know the chat by any of its ids: those its
    /// listing gives (chats or cron chats) and those a resume admitted, as
    /// `eventBelongsToActiveSession` takes them.
    func noteRunningTurnBeforeCancel(in sessionId: String) {
        guard isBusy else { return }
        let client = self.client
        let lookup: (String) -> Int? = runningTurnGenerationLookup ?? { client?.runningTurnGeneration(for: $0) }
        func names(_ session: SessionSummary) -> Bool {
            session.id == sessionId || session.alternateIds.contains(sessionId)
        }
        let summary = sessions.first(where: names) ?? cronSessions.first(where: names)
        var ids = [sessionId] + (summary.map { [$0.id] + $0.alternateIds } ?? [])
        if let reconciliation, reconciliation.acceptedSessionIDs.contains(sessionId) {
            ids += reconciliation.acceptedSessionIDs.sorted()
        }
        guard let generation = ids.compactMap(lookup).max() else { return }
        noteVoiceCancelledTurn(sessionId: sessionId, generation: generation)
    }

    /// Holds that turn's later events back from Voice (`takeVoiceEventAfterCancel`).
    func noteVoiceCancelledTurn(sessionId: String, generation: Int) {
        voiceCancelledTurns[sessionId] = generation
        lastVoiceCancelNoteWrite += 1
        voiceCancelNoteWrites[sessionId] = lastVoiceCancelNoteWrite
    }

    /// A chat's note and the write that made it, as a cancel found them.
    struct VoiceCancelNote: Equatable {
        let generation: Int?
        let write: Int?
    }

    func voiceCancelNote(in sessionId: String) -> VoiceCancelNote {
        VoiceCancelNote(generation: voiceCancelledTurns[sessionId], write: voiceCancelNoteWrites[sessionId])
    }

    /// A cancel that failed puts back the note it found, since that turn
    /// still runs, but only while the note is still the one it left
    /// (`write`, the write that stood after it noted): another cancel of
    /// the chat that noted meanwhile keeps its note, even one naming the
    /// same turn.
    func restoreVoiceCancelNote(in sessionId: String, to note: VoiceCancelNote, ifStill write: Int?) {
        guard voiceCancelNoteWrites[sessionId] == write else { return }
        voiceCancelledTurns[sessionId] = note.generation
        voiceCancelNoteWrites[sessionId] = note.write
    }

    /// The turn a cancel actually stopped. A stale generation makes the
    /// cancel read the chat again and stop the turn Hermes names there:
    /// newer than the one noted before it, lower when this socket's number
    /// was too high (a stale refusal corrects it), or the only one known
    /// when this socket never saw it start. The note becomes that turn, so
    /// its words stay held and the next turn's are not.
    /// `wasRunning`: whether the chat showed a turn running before the
    /// cancel; a chat that wasn't notes nothing. `write`: the chat's note as
    /// this cancel left it; one another cancel wrote meanwhile is theirs.
    func noteVoiceStoppedTurn(sessionId: String, generation: Int?, wasRunning: Bool, ifStill write: Int?) {
        guard wasRunning, let generation, voiceCancelNoteWrites[sessionId] == write,
              generation != voiceCancelledTurns[sessionId] else { return }
        noteVoiceCancelledTurn(sessionId: sessionId, generation: generation)
    }

    /// What Voice hears of the stream event being handled, given the turn
    /// a cancel noted: nil for that turn's words (or an earlier turn's), by
    /// the execution generation the event names; an event of a later turn
    /// ends the watch, clearing the chat's notes (hence "take": call it once
    /// per event, as `notifyVoiceAssistant` does). Such a turn can stream a few words after its cancel,
    /// and once the next question owns the chat they'd be taken as its
    /// reply (#1696). Events a resume held keep their number for the
    /// replay. An event that reaches Voice belongs to the open chat (its
    /// aliases included), so the watch holds while that chat is open, under
    /// whichever id it now goes by; each chat keeps its own note, so a
    /// cancel elsewhere doesn't end it. Only the session authority numbers
    /// turns, so on `hermes dashboard` nothing is noted or held.
    ///
    /// The words are held (`.started`, `.delta`, `.interim`), and the
    /// turn's end (its completion, failure or interruption) reaches Voice
    /// as an end with no words: a conversation still waiting on it (stopped from the chat, not by
    /// Voice) finishes what it already said and listens again, as after any
    /// reply, without speaking or writing the rest the user stopped; one
    /// already waiting on the next question ignores it until that
    /// question's reply starts, so the stopped turn never fails or ends
    /// that wait.
    private func takeVoiceEventAfterCancel(_ event: VoiceAssistantEvent) -> VoiceAssistantEvent? {
        guard let generation = handledStreamEventGeneration else { return event }
        // The open chat can hold a note under each of its ids (Voice's
        // cancel names the open chat, the composer's its runtime id): the
        // newest one counts, and a later turn ends them all.
        let notes = voiceCancelledTurns.filter { $0.key == activeSessionId || eventBelongsToActiveSession($0.key) }
        guard let cancelled = notes.values.max() else { return event }
        guard generation <= cancelled else {
            notes.keys.forEach {
                voiceCancelledTurns[$0] = nil
                voiceCancelNoteWrites[$0] = nil
            }
            return event
        }
        switch event {
        case .completed, .failed, .interrupted: return .completed(sessionID: event.sessionID, content: nil)
        default: return nil
        }
    }

    /// Who speaks Classic voice replies for the active profile.
    var voiceSpeechOutput: VoiceSpeechOutput {
        .resolved(chosen: voiceSpeechOutputChoice, snapshot: voiceCapabilitySnapshot)
    }

    /// `fallsBackToOnDeviceSpeech`: a Hermes reply that fails before any
    /// audio is spoken on this iPhone instead. Settings' speech test turns it
    /// off, because it checks the Hermes provider itself.
    /// `profile`: another profile on this host to speak as (a group room's
    /// bot); nil is the active one. Whether read aloud is offered, and
    /// whether Hermes or this iPhone speaks, still follow the active
    /// profile's Voice settings.
    /// `speakingAs`: the profile whose Hermes voice speaks replies when it
    /// isn't `profile` (a Classic call in a Bot Chat speaks as its bot,
    /// issue 2768); transcription stays on `profile`.
    func makeVoiceGateway(fallsBackToOnDeviceSpeech: Bool = true, profile: String? = nil, speakingAs: String? = nil) -> HermesVoiceGateway? {
        guard let dashboardTicketBridge, let connection else { return nil }
        return HermesVoiceGateway(
            bridge: dashboardTicketBridge,
            baseURL: connection.baseUrl,
            profile: profile ?? activeProfile,
            speechProfile: speakingAs,
            profileParameter: notifierPlugin.dashboardProfileParameter,
            speechOutput: { [weak self] in self?.voiceSpeechOutput ?? .onDevice },
            makeOnDeviceSpeech: { onStart, onPCM16 in OnDeviceSpeechStream(onStart: onStart, onPCM16: onPCM16) },
            fallsBackToOnDeviceSpeech: fallsBackToOnDeviceSpeech
        )
    }

    /// The profile whose mic the chat on screen has: the bot's in its Bot
    /// Chat or workstream, whichever profile is in use, else the one its
    /// session was opened for (a voice job's), else the profile in use's
    /// (issue 5623). Another combined dashboard's chat names its own.
    var openChatMicProfile: String {
        let unreachable = farChatDashboardID.flatMap { farBotChatProfile(in: $0) }
        return onChatRuntimeValue(unreachable: unreachable) {
            openChatReadAloudSpeaker ?? activeSessionId.flatMap { client?.sessionProfile(for: $0) }
        } ?? composerOwnerProfile
    }

    /// Chat voice button as saved for `openChatMicProfile`, on its own
    /// dashboard (by its address, connected or not); nil follows the app's
    /// choice. `chatVoiceButtonOverride` is the profile in use's, which
    /// Settings edits.
    var openChatVoiceButtonOverride: String? {
        let gateway = farChatDashboardID.flatMap { id in
            chatOnScreenRuntime?.connection?.baseUrl ?? savedDashboardRegistry.dashboard(with: id)?.normalizedURL
        }
        return loadVoiceProfilePreferences(profile: openChatMicProfile, gateway: gateway).chatVoiceButton
    }

    /// Transcribes what the chat on screen's mic hears, dictation or a
    /// voice message: its own Hermes, as `openChatMicProfile`. Never the
    /// profile in use's, or another dashboard's, in their place.
    func makeOpenChatMicGateway() -> HermesVoiceGateway? {
        let profile = openChatMicProfile
        return onChatRuntimeValue(unreachable: nil) { makeVoiceGateway(profile: profile) }
    }

    /// The same for the open group room's dictation: a room has many bots,
    /// so it's its dashboard's profile in use that listens, and none while
    /// a far room's dashboard isn't connected.
    func makeOpenRoomMicGateway() -> HermesVoiceGateway? {
        if let id = activeRoomSurface?.dashboardID, id != dashboardIDOnScreen, farRoomRuntime == nil { return nil }
        return readingRoomRuntime { makeVoiceGateway() }
    }

    /// What stops the classic Voice conversation from starting, as a cause
    /// the phone and CarPlay can each name with where to fix it.
    var voiceSetupIssue: VoiceSetupIssue? {
        if !isConnected { return .notConnected }
        if !isVoiceEnabled { return .voiceOff }
        if voiceTranscriptionMode == .appleOnDevice, !appleSpeechAvailability.canAttemptRecognition {
            switch appleSpeechAvailability {
            case .permissionDenied:
                return .speechRecognitionDenied
            case .unsupported(let localeIdentifier):
                return .speechRecognitionUnsupported(locale: localeIdentifier)
            case .ready, .permissionRequired:
                break
            }
        }
        if voiceTranscriptionMode == .hermes, !voiceCapabilitySnapshot.supportsTranscription {
            return .noSpeechToText(detail: voiceCapabilitySnapshot.unavailableReason)
        }
        if voiceSpeechOutput == .hermes, !voiceCapabilitySnapshot.supportsSpeech {
            return .noTextToSpeech
        }
        return nil
    }

    var voiceUnavailableReason: String? { voiceSetupIssue?.message }

    var canStartVoiceConversation: Bool { voiceUnavailableReason == nil }

    /// The phone's voice entry points (composer mic, Siri/intents that open
    /// the sheet): Gemini Live brings its own speech in and out, so it only
    /// needs a connection (the host's plugin is checked, and any refusal
    /// reported, when the sheet opens). CarPlay routes to Gemini Live on its
    /// own; classic-only surfaces (suspension restore, provider tests) keep
    /// `voiceUnavailableReason`.
    var phoneVoiceUnavailableReason: String? {
        if isQwenLiveEnabled || isGeminiLiveEnabled || isGPTLiveEnabled || isGrokLiveEnabled || isLocalLiveEnabled {
            return isConnected ? nil : VoiceSetupIssue.notConnected.message
        }
        return voiceUnavailableReason
    }

    var canStartPhoneVoiceConversation: Bool { phoneVoiceUnavailableReason == nil }

    /// Whether the composer offers its voice button (in the trailing slot it
    /// shares with send). Voice the user turned off for this profile is not
    /// offered, so an empty composer shows the action button instead
    /// (#194); a switch never touched reads as on. While enabled, the button stays and shows its
    /// disabled state for transient or provider problems. This reads the
    /// persisted per-profile preference rather than `isVoiceEnabled`, which
    /// is reset while a connection re-establishes (the button must not blink
    /// out then) and lags a profile switch until capabilities reload. The
    /// key is scoped to the current connection, so this only bridges
    /// reconnects to the same gateway (with no connection the key falls back
    /// to a "disconnected" bucket, but no composer is shown then). Re-renders
    /// ride `activeProfile` and the `isVoiceEnabled` publish in
    /// `setVoiceEnabled` and the first setup in `refreshVoiceCapabilities`,
    /// the only writers of the persisted key.
    var showsComposerVoiceButton: Bool {
        persistedVoiceEnabled(profile: activeProfile) || isQwenLiveEnabled || isGeminiLiveEnabled || isGPTLiveEnabled || isGrokLiveEnabled || isLocalLiveEnabled
    }

    /// The active profile's saved Voice switch, which Settings > Voice
    /// shows: `isVoiceEnabled` is false while Conduit isn't connected,
    /// and a switch shown off then reads as turned off. With no connection
    /// there is no server to read it for (the "disconnected" key is never
    /// written), so it falls back to `isVoiceEnabled`.
    var activeProfileVoiceSwitch: Bool {
        connection == nil ? isVoiceEnabled : persistedVoiceEnabled(profile: activeProfile)
    }

    /// The profile's saved Voice switch. Voice is on out of the box, so a
    /// switch never touched reads as on; only the user turns it off.
    private func persistedVoiceEnabled(profile: String) -> Bool {
        let key = voiceEnabledPreferenceKey(profile: profile)
        return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }

    /// TTS-only availability for read aloud: a connected gateway with voice
    /// enabled and a ready speech provider. Deliberately does not require
    /// transcription, mic permission, or Apple Speech — a profile with TTS
    /// but no STT must still be able to read responses aloud.
    var readAloudUnavailableReason: String? {
        readAloudCapabilityUnavailableReason ?? readAloudAudioBusyReason
    }

    /// Read Aloud never plays over a call or the microphone (issue 1770):
    /// the call's microphone would hear it as the user talking (its echo
    /// cancelling knows only its own voice), and two voices would talk at
    /// once. A tap is refused rather than ending the call; the live modes
    /// and Classic stop Read Aloud as they open, and dictation or a voice
    /// message taking the microphone ends it (onTakenOverByCapture).
    var readAloudAudioBusyReason: String? {
        if isCallHoldingAudio || VoiceAudioSessionCoordinator.shared.hasGuestCall {
            return AppLocalization.string("Read aloud can't play during a call.")
        }
        if VoiceAudioSessionCoordinator.shared.hasCaptureOwner {
            return AppLocalization.string("Read aloud can't play while the microphone is in use.")
        }
        return nil
    }

    /// A call holds the audio: Classic or a live mode (open or minimised),
    /// or a call from Hermes. The speech test isn't a call: Read Aloud
    /// takes over from it.
    var isCallHoldingAudio: Bool {
        showVoiceSheet || isLiveVoiceCallActive || voiceConversationController.hasConversationSession
            || minimisedLiveVoice != nil || isNativeHermesCallActive
            || VoiceAudioSessionCoordinator.shared.isInNativeCall
    }

    /// Whether this profile's Hermes can read aloud at all; the gateway is
    /// kept only while it can.
    private var readAloudCapabilityUnavailableReason: String? {
        // Opening a stream needs the dashboard bridge; while it is absent
        // (mid sign-out, before the connection lands) disable the button
        // instead of failing at tap time. Mirrors makeVoiceGateway().
        guard dashboardTicketBridge != nil, connection != nil else {
            return AppLocalization.string("Read aloud needs a connection to Hermes. Wait for Conduit to reconnect, then try again.")
        }
        return MessageReadAloudController.unavailableReason(
            isConnected: isConnected,
            isVoiceEnabled: isVoiceEnabled,
            snapshot: voiceCapabilitySnapshot,
            speechOutput: voiceSpeechOutput
        )
    }

    /// Chat bubble entry point for manual read aloud. Toggling the active
    /// message stops it without touching the gateway; starting a different
    /// message takes over from whatever is playing. A Bot Chat's message is
    /// read in its bot's voice, whichever profile is active (issue 2768).
    func toggleReadAloud(message: ChatMessage) {
        // The saved copy is read-only and has no gateway to speak through.
        guard offlineChatPresentation == nil else { return }
        toggleReadAloud(messageID: message.id, content: message.content, speakingAs: openChatReadAloudSpeaker)
    }

    /// The profile whose voice reads the open chat: the bot that owns a Bot
    /// Chat or a workstream, as its title and composer name it, else nil
    /// for the active profile's own chats (issue 2768).
    var openChatReadAloudSpeaker: String? {
        activeBotChatProfile ?? activeWorkstream?.profile
    }

    /// A group room message read aloud. Its id is the room's and the
    /// event's, so it can never be taken for a chat message. With Hermes
    /// speaking, a bot's message is read with its own profile's voice
    /// (`memberProfile`); a profile Hermes can't speak for falls back to
    /// this iPhone's voice, as any failed Hermes read does.
    func toggleRoomReadAloud(eventID: String, text: String, memberProfile: String? = nil) {
        guard let roomID = activeRoomSurface?.room.roomID else { return }
        toggleReadAloud(
            messageID: Self.roomReadAloudID(roomID: roomID, eventID: eventID),
            content: text,
            speakingAs: memberProfile
        )
    }

    static func roomReadAloudID(roomID: String, eventID: String) -> String {
        "room:\(roomID):\(eventID)"
    }

    /// The profile a read aloud speaks as besides the active one: a room
    /// bot's or a Bot Chat's own, or nil when none was given or it is the
    /// active profile.
    static func readAloudSpeaker(_ requested: String?, activeProfile: String) -> String? {
        guard let profile = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty,
              profile.caseInsensitiveCompare(activeProfile) != .orderedSame else { return nil }
        return profile
    }

    /// The profile a kept read aloud gateway speaks as: the bot it last
    /// spoke as while the profile active then still is, else the active one.
    static func readAloudKeptProfile(
        speaker: (profile: String, activeProfile: String)?,
        activeProfile: String
    ) -> String {
        guard let speaker, speaker.activeProfile == activeProfile else { return activeProfile }
        return speaker.profile
    }

    /// Read replies aloud (notifier issue 674): the open chat's turn is
    /// read as it streams, as a voice turn's is spoken, in a Bot Chat's
    /// bot's voice (issue 2768).
    private func followReplyAloud(_ event: VoiceAssistantEvent) {
        messageReadAloudController.followReply(event) { [weak self] in
            guard let self else { return false }
            return self.readyAutomaticReadAloud(roomID: nil, speakingAs: self.openChatReadAloudSpeaker)
        }
    }

    /// Read replies aloud in the open group room: each bot message that
    /// arrived since `old`, read one after another in its bot's voice. Not
    /// the messages the room's first read brings, which were there before.
    func readNewRoomMessagesAloud(after old: GroupRoomReplay) {
        let replay = activeRoomReplay
        guard ReadRepliesAloud.isOn(defaults), !replay.roomID.isEmpty, replay.roomID == old.roomID,
              let surface = activeRoomSurface, surface.room.roomID == replay.roomID else { return }
        // The room's first read isn't read aloud. A room hosted elsewhere
        // (a copy) never marks its log read; its opening tail does instead,
        // so the first message an empty copy gets is read.
        let firstReadDone = surface.copy == nil ? activeRoomLogRead == replay.roomID : activeRoomCopyTailRead
        guard firstReadDone else { return }
        let roomID = replay.roomID
        for event in replay.memberMessages(since: old) {
            let profile = GroupRoomTurns.speaker(of: event, members: surface.room.members)?.profile
            let messageID = Self.roomReadAloudID(roomID: roomID, eventID: event.id)
            let content = GroupMessageParts(event.messageText ?? "").text
            if let queued = roomReadAloudQueueOverride {
                queued(messageID, content)
                continue
            }
            messageReadAloudController.enqueue(messageID: messageID, content: content) { [weak self] in
                self?.readyAutomaticReadAloud(roomID: roomID, speakingAs: profile) ?? false
            }
        }
    }

    /// Whether Read replies aloud may start reading now, in the open chat
    /// (`roomID` nil) or that room, with the gateway ready for the speaker.
    /// Silent when it can't: the speaker button says why.
    private func readyAutomaticReadAloud(roomID: String?, speakingAs: String?) -> Bool {
        guard ReadRepliesAloud.isOn(defaults), readAloudUnavailableReason == nil else { return false }
        if let roomID {
            guard activeRoomSurface?.room.roomID == roomID else { return false }
        } else {
            // A room over the chat, or the chat's saved copy, isn't the chat.
            guard activeRoomSurface == nil, offlineChatPresentation == nil else { return false }
        }
        let speaker = Self.readAloudSpeaker(speakingAs, activeProfile: activeProfile)
        if !readAloudGateway(isCurrentFor: speaker ?? activeProfile) {
            assignReadAloudGateway(speakingAs: speaker)
        }
        // As a tap does: a speech test still speaking gives way.
        voiceConversationController.stop()
        return true
    }

    /// A scheduled job's report in the open chat, from its card's button:
    /// the job's name, then the report, in the voice the chat's replies are
    /// read in.
    func toggleReadAloud(cronReport report: CronBotChatReport, messageID: String) {
        guard offlineChatPresentation == nil else { return }
        toggleReadAloud(messageID: messageID, content: report.spoken, speakingAs: openChatReadAloudSpeaker, isReport: true)
    }

    /// An Inbox report, from its page: its title, then its text, never its
    /// list of links. Its sender is a script, not a bot, so it's read in the
    /// active profile's voice, whichever store or dashboard keeps it.
    func toggleReadAloud(feedReport row: FeedReportRow) {
        toggleReadAloud(messageID: Self.feedReadAloudID(row), content: row.report.spoken, isReport: true)
    }

    private static let feedReadAloudPrefix = "feed:"

    static func feedReadAloudID(_ row: FeedReportRow) -> String {
        feedReadAloudPrefix + row.id
    }

    /// A reading that failed says why on the chat's error line; an Inbox
    /// report's on its own page (FeedReportReadAloudError), since a notice
    /// would be behind the report's sheet, or in a notice once it's left.
    func readAloudFailed(_ message: String) {
        if case .failed(let messageID, _) = messageReadAloudController.state, messageID.hasPrefix(Self.feedReadAloudPrefix) {
            if messageID != shownFeedReadAloudID {
                showNotice(message, systemImage: "exclamationmark.triangle.fill")
            }
        } else {
            errorMessage = message
        }
    }

    func toggleReadAloud(messageID: String, content: String, speakingAs: String? = nil, isReport: Bool = false) {
        if messageReadAloudController.isActiveMessage(messageID) {
            messageReadAloudController.stop()
            return
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let reason = readAloudUnavailableReason {
            errorMessage = reason
            return
        }
        // The capability refresh keeps the gateway current; this covers the
        // gap before the next refresh has run — including right after a
        // profile switch or re-login, when a stale gateway may still be set.
        // A bot's message speaks as its profile; anything else as the
        // active one, which also takes back a gateway a bot left behind.
        let speaker = Self.readAloudSpeaker(speakingAs, activeProfile: activeProfile)
        if !readAloudGateway(isCurrentFor: speaker ?? activeProfile) {
            assignReadAloudGateway(speakingAs: speaker)
        }
        // Mutual exclusion (reverse of runVoiceTTSTest): the voice
        // controller and read aloud each own their own playback instance,
        // so a speech test still speaking must stop before the manual
        // stream opens — otherwise both engines play at once. A call is
        // never ended here: readAloudUnavailableReason refuses the tap.
        voiceConversationController.stop()
        messageReadAloudController.toggle(messageID: messageID, content: content, isReport: isReport)
    }

    func refreshVoiceCapabilities() async {
        let profile = activeProfile
        guard isConnected, let bridge = dashboardTicketBridge else {
            // A drop says nothing about the host's voice: the last answer
            // stands until the reconnect's, so a reply played before that one
            // is in isn't read in this iPhone's voice instead (issue 5291).
            if !keepsVoiceThroughDrop { voiceCapabilitySnapshot = .unavailable }
            isVoiceEnabled = false
            voiceConversationController.setGateway(nil)
            refreshReadAloudGateway()
            return
        }
        installVoiceAssistantObserverIfNeeded()
        let enabledKey = voiceEnabledPreferenceKey(profile: profile)
        // Voice is on out of the box: a profile whose switch was never
        // touched starts with it on, and with defaults that need nothing
        // installed (below). A switch the user turned off stays off.
        let isFirstVoiceSetup = defaults.object(forKey: enabledKey) == nil
        // Only what changed is written: a refresh is mostly a no-op, and
        // each write is a full SwiftUI pass.
        let enabled = persistedVoiceEnabled(profile: profile)
        if isVoiceEnabled != enabled { isVoiceEnabled = enabled }
        let availability = AppleOnDeviceSpeechTranscriber.currentAvailability()
        if appleSpeechAvailability != availability { appleSpeechAvailability = availability }
        let service = HermesVoiceConfigurationService(
            requester: voiceCapabilityRequesterForTesting ?? bridge,
            profile: profile,
            profileParameter: { [weak self] in self?.notifierPlugin.dashboardProfileParameter ?? "profile" }
        )
        await service.reload(hermesConnected: isConnected)
        guard profile == activeProfile, bridge === dashboardTicketBridge else { return }
        if isFirstVoiceSetup, defaults.object(forKey: enabledKey) == nil {
            defaults.set(true, forKey: enabledKey)
            await applyFirstVoiceSetupDefaults(profile: profile, service: service)
            guard profile == activeProfile, bridge === dashboardTicketBridge else { return }
            // The defaults it saved publish nothing of their own, and the
            // writes below skip equal values: Voice settings reads them now.
            objectWillChange.send()
        }
        let capability = service.snapshot.capability
        // Dropped again while it was read: no answer, so the last one stands.
        if capability.isGatewayConnected || isConnected || !keepsVoiceThroughDrop {
            if voiceCapabilitySnapshot != capability { voiceCapabilitySnapshot = capability }
            voiceCapabilityProfile = profile
        }
        var preferences = loadVoiceProfilePreferences(profile: profile)
        // PR #159 authority, enforced centrally: while the controller owns a
        // live Voice session for THIS profile, its live mute is
        // authoritative over the persisted blob. Ownership is keyed on the
        // profile the session was opened for, so a refresh for another
        // profile never carries a live mute across ownership.
        if voiceConversationController.hasLiveVoiceSession,
           voiceControllerSessionProfile == profile {
            preferences.outputMuted = voiceConversationController.isOutputMuted
        }
        if voiceTranscriptionMode != preferences.resolvedTranscriptionMode {
            voiceTranscriptionMode = preferences.resolvedTranscriptionMode
        }
        if voiceSpeechOutputChoice != preferences.speechOutput { voiceSpeechOutputChoice = preferences.speechOutput }
        if continuousConversationEnabled != preferences.continuousConversation {
            continuousConversationEnabled = preferences.continuousConversation
        }
        if keepVoiceListeningWhenLocked != (preferences.keepListeningWhenLocked ?? false) {
            keepVoiceListeningWhenLocked = preferences.keepListeningWhenLocked ?? false
        }
        if voicePushToTalkEnabled != (preferences.pushToTalk ?? false) {
            voicePushToTalkEnabled = preferences.pushToTalk ?? false
        }
        if voiceTurnPause != (preferences.turnPause ?? .standard) { voiceTurnPause = preferences.turnPause ?? .standard }
        if chatVoiceButtonOverride != preferences.chatVoiceButton { chatVoiceButtonOverride = preferences.chatVoiceButton }
        voiceConversationController.setProfilePreferences(preferences)
        // Voice settings shows this profile's unsaved calls, not the last one's.
        publishVoiceCallSaveStatus()
        refreshVoiceControllerGateway()
        refreshReadAloudGateway()
    }

    /// Voice settings' one-switch defaults (VoiceSetupDefaults), applied
    /// once to a profile whose Voice was never set up, so classic Voice
    /// (and CarPlay) work without a visit to Settings: speech to text on
    /// this iPhone unless a choice was saved. Replies are spoken on this
    /// iPhone unless the profile has its own Hermes voice
    /// (`voiceSpeechOutput`), so Hermes' speech config is never changed.
    /// Everything is written for `profile`, the one `service` reads, even
    /// if the active profile changes while Hermes answers.
    private func applyFirstVoiceSetupDefaults(profile: String, service: HermesVoiceConfigurationService) async {
        guard configuredLiveVoiceEngine(profile: profile) == nil else { return }
        var preferences = loadVoiceProfilePreferences(profile: profile)
        let plan = VoiceSetupDefaults.plan(
            transcriptionModeChosen: preferences.transcriptionMode != nil,
            appleSpeechAvailability: appleSpeechAvailability,
            snapshot: service.snapshot
        )
        if plan.usesOnDeviceTranscription {
            // Speech Recognition is asked for on the first utterance. The
            // caller loads these preferences into the controller next.
            preferences.transcriptionMode = .appleOnDevice
            saveVoiceProfilePreferences(preferences, profile: profile)
        }
    }

    @discardableResult
    func setVoiceEnabled(_ enabled: Bool) async -> Bool {
        guard isConnected else { return false }
        defaults.set(enabled, forKey: voiceEnabledPreferenceKey(profile: activeProfile))
        isVoiceEnabled = enabled
        refreshVoiceControllerGateway()
        refreshReadAloudGateway()
        if !enabled {
            voiceConversationController.stop()
            suspendedVoiceConversation = nil
            voiceSheetShouldAutoListen = false
            voiceControllerSessionProfile = nil
            showVoiceSheet = false
            clearClassicVoiceCards()
        }
        return true
    }

    @discardableResult
    func setVoiceTranscriptionMode(_ mode: VoiceTranscriptionMode) async -> Bool {
        appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
        if mode == .appleOnDevice, !appleSpeechAvailability.canAttemptRecognition {
            switch appleSpeechAvailability {
            case .permissionDenied:
                errorMessage = SystemSettings.worded(
                    iPhone: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    iPad: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    mac: AppLocalization.string("Speech Recognition permission was denied. Please enable it in System Settings → Privacy & Security → Speech Recognition.")
                )
            case .unsupported(let localeIdentifier):
                let localeName = Locale.current.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier
                errorMessage = AppLocalization.string("On-device speech recognition is not available for \(localeName).")
            default:
                errorMessage = AppLocalization.string("On-device speech recognition is unavailable.")
            }
            return false
        }
        if mode == .appleOnDevice {
            let permissionResult = await voiceConversationController.requestOnDeviceTranscriptionPermissions()
            appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
            guard permissionResult.passed else {
                errorMessage = permissionResult.message
                return false
            }
        }
        updateActiveProfileVoicePreferences { $0.transcriptionMode = mode }
        voiceTranscriptionMode = mode
        refreshVoiceControllerGateway()
        refreshReadAloudGateway()
        return true
    }

    /// Who speaks Classic voice replies for the active profile. The
    /// gateways read it per reply, so the next reply uses the new choice.
    @discardableResult
    func setVoiceSpeechOutput(_ output: VoiceSpeechOutput) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.speechOutput = output }
        voiceSpeechOutputChoice = output
        refreshVoiceControllerGateway()
        // A fresh gateway: the kept one may have given up on Hermes speech,
        // which must not outlast the person choosing it again.
        refreshReadAloudGateway(rebuild: true)
        return true
    }

    @discardableResult
    func setContinuousConversation(_ enabled: Bool) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.continuousConversation = enabled }
        continuousConversationEnabled = enabled
        return true
    }

    /// "Keep listening when locked". Applies the next time Conduit leaves
    /// the foreground; a conversation already suspended stays suspended.
    @discardableResult
    func setKeepVoiceListeningWhenLocked(_ enabled: Bool) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.keepListeningWhenLocked = enabled ? true : nil }
        keepVoiceListeningWhenLocked = enabled
        return true
    }

    /// Push to talk in Classic voice (#886): hold to speak, release to
    /// send. Applies from the next press, also in an open conversation.
    @discardableResult
    func setVoicePushToTalk(_ enabled: Bool) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.pushToTalk = enabled ? true : nil }
        voicePushToTalkEnabled = enabled
        return true
    }

    /// How long a pause ends a turn in Classic voice (issue 5268). Applies
    /// at once, also in an open conversation.
    @discardableResult
    func setVoiceTurnPause(_ pause: VoiceTurnPause) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.turnPause = pause == .standard ? nil : pause }
        voiceTurnPause = pause
        return true
    }

    /// The mic in a chat's composer on this profile: nil
    /// follows the app's choice (Settings > Appearance).
    @discardableResult
    func setChatVoiceButtonOverride(_ action: ChatVoiceButtonAction?) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences { $0.chatVoiceButton = action?.rawValue }
        chatVoiceButtonOverride = action?.rawValue
        return true
    }

    /// Saves an edited spoken Stop phrase list for the active profile and
    /// reapplies it to the live controller. Goes through the shared Voice
    /// preference mutation path so live mute is preserved exactly per
    /// `hasLiveVoiceSession` authority (PR #159 semantics). Entries are
    /// canonicalized (trimmed, de-duplicated, blanks dropped) at this
    /// boundary — the single write authority for phrase lists.
    /// Returns false when nothing was saved (disconnected).
    @discardableResult
    func setSpokenStopPhrases(_ phrases: [String]) -> Bool {
        // Same connected-state policy as `setContinuousConversation`: the
        // preference key is gateway-qualified, and a write while
        // disconnected would land in the orphaned "disconnected" namespace.
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences {
            $0.spokenStopPhrases = VoiceSpokenCommands.storedPhrases(phrases, builtIns: VoiceSpokenCommandDefaults.stopPhrases)
        }
        return true
    }

    /// Saves an edited spoken End Conversation phrase list. Same contract as
    /// `setSpokenStopPhrases`; an intentionally emptied list persists as
    /// empty and disables that spoken-command category.
    @discardableResult
    func setSpokenEndConversationPhrases(_ phrases: [String]) -> Bool {
        guard isConnected else { return false }
        updateActiveProfileVoicePreferences {
            $0.spokenEndConversationPhrases = VoiceSpokenCommands.storedPhrases(phrases, builtIns: VoiceSpokenCommandDefaults.endConversationPhrases)
        }
        return true
    }

    /// Loads the active profile's preference blob, applies `mutate`, and
    /// reapplies it to the live controller.
    ///
    /// Live `isOutputMuted` is authoritative only while a Voice session is
    /// actually armed (`hasLiveVoiceSession`). Otherwise the controller may
    /// still hold the previous profile's mute until
    /// `refreshVoiceCapabilities()` resyncs, so the loaded profile's
    /// persisted `outputMuted` is left unchanged.
    private func updateActiveProfileVoicePreferences(
        _ mutate: (inout VoiceProfilePreferences) -> Void
    ) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        mutate(&preferences)
        if voiceConversationController.hasLiveVoiceSession {
            preferences.outputMuted = voiceConversationController.isOutputMuted
        }
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        voiceConversationController.setProfilePreferences(preferences)
    }

    /// The profile's live voice mode, in the order a voice launch tries
    /// them; nil when the profile uses classic voice. `gateway` reads it for
    /// a server Conduit isn't connected to yet.
    func configuredLiveVoiceEngine(profile: String, gateway: String? = nil) -> VoiceCallEngine? {
        let preferences = loadVoiceProfilePreferences(profile: profile, gateway: gateway)
        if preferences.geminiLiveEnabled { return .geminiLive }
        if preferences.qwenLiveEnabled { return .qwenLive }
        if preferences.gptLiveEnabled { return .gptLive }
        if preferences.grokLiveEnabled { return .grokLive }
        if preferences.localLiveEnabled { return .localLive }
        return nil
    }

    /// The mode a voice screen's call is in, for its mode menu: the engine
    /// it runs on (nil for classic voice).
    func voiceModeSwitch(for engine: VoiceCallEngine?) -> VoiceModeSwitch {
        // Read only for Local Live: the call screens ask on every redraw.
        let localAgent = engine == .localLive ? callRunsLocalLiveAgent : true
        let current = VoiceModeChoice(engine: engine, localAgent: localAgent)
        return VoiceModeSwitch(current: current, movesOnCurrent: current.engine != engine) { [weak self] choice in
            Task { @MainActor in await self?.switchVoiceMode(to: choice) }
        }
    }

    /// How long a voice screen takes to slide away, so the next mode's
    /// screen isn't presented while the last one is still on its way out.
    static let voiceModeSwitchSheetHandoff: Duration = .milliseconds(450)

    /// The longest a switch waits for a live screen's dismissal to land.
    static let voiceModeSwitchDismissalTimeout: Duration = .milliseconds(1500)

    /// The chat a mode switch starts the new mode in: Classic's open chat,
    /// else the live call's attached chat, else the chat a Local Live call
    /// made for itself (from Home, or after its chat was deleted, issue 1797).
    static func voiceModeSwitchThread(
        classicChat: VoiceThreadTarget?, classicWasOpen: Bool,
        liveThread: VoiceThreadTarget?, localLiveOwnChat: VoiceThreadTarget?,
        isDeleted: (VoiceThreadTarget) -> Bool = { _ in false }
    ) -> VoiceThreadTarget? {
        // An own chat deleted since is gone: the new mode starts with none.
        classicWasOpen ? classicChat : (liveThread ?? localLiveOwnChat.flatMap { isDeleted($0) ? nil : $0 })
    }

    private enum VoiceModeHandoff {
        /// Open the new mode, in this chat.
        case proceed(VoiceThreadTarget?)
        case stop
    }

    /// The live call screen currently presented on the phone, if any.
    private var shownLiveVoiceScreen: VoiceCallEngine? {
        showQwenLiveSheet ? .qwenLive
            : showGeminiLiveSheet ? .geminiLive
            : showGPTLiveSheet ? .gptLive
            : showGrokLiveSheet ? .grokLive
            : showLocalLiveSheet ? .localLive
            : nil
    }

    /// The fallback to record when switching from the call currently on screen
    /// to a third-party live mode that may stop on provider consent (#5185).
    /// Switching from one unconsented consent panel to another keeps the
    /// original prior mode instead of bouncing back to an unconsented provider.
    private func consentFallbackForSwitch(
        to choice: VoiceModeChoice,
        handsFreeLocalLive: Bool
    ) -> VoiceModeConsentFallback? {
        guard !handsFreeLocalLive, let targetConsent = choice.liveConsentMode else { return nil }
        if showVoiceSheet || voiceConversationController.hasLiveVoiceSession {
            return VoiceModeConsentFallback(
                choice: .classic,
                handsFreeLocalLive: false,
                awaitingMode: targetConsent,
                profile: activeProfile,
                dashboardID: activeDashboardID
            )
        }
        guard let shownLiveScreen = shownLiveVoiceScreen else { return nil }
        if shownLiveScreen == .localLive {
            let localAgent = callRunsLocalLiveAgent
            return VoiceModeConsentFallback(
                choice: localAgent ? .local : .classic,
                handsFreeLocalLive: !localAgent,
                awaitingMode: targetConsent,
                profile: activeProfile,
                dashboardID: activeDashboardID,
                microphoneMuted: isLiveVoiceMicrophoneMuted(.localLive)
            )
        }
        if awaitingConsent(for: shownLiveScreen) != nil {
            guard let existing = voiceModeConsentFallback,
                  existing.awaitingMode == shownLiveScreen.liveVoiceModeName,
                  existing.profile == activeProfile,
                  existing.dashboardID == activeDashboardID else { return nil }
            return VoiceModeConsentFallback(
                choice: existing.choice,
                handsFreeLocalLive: existing.handsFreeLocalLive,
                awaitingMode: targetConsent,
                profile: existing.profile,
                dashboardID: existing.dashboardID,
                microphoneMuted: existing.microphoneMuted
            )
        }
        return VoiceModeConsentFallback(
            choice: VoiceModeChoice(engine: shownLiveScreen),
            handsFreeLocalLive: false,
            awaitingMode: targetConsent,
            profile: activeProfile,
            dashboardID: activeDashboardID,
            microphoneMuted: isLiveVoiceMicrophoneMuted(shownLiveScreen)
        )
    }

    /// The first half of a mode switch: the call hangs up, the mode is
    /// saved, and its screen slides away. A second pick meanwhile is
    /// dropped: two switches interleaving could save one mode and open
    /// another. A pick on the new mode's screen is a switch of its own.
    private func handOffVoiceMode(to choice: VoiceModeChoice, handsFreeLocalLive: Bool = false) async -> VoiceModeHandoff {
        guard !isSwitchingVoiceMode else { return .stop }
        isSwitchingVoiceMode = true
        defer {
            isSwitchingVoiceMode = false
            voiceModeSwitchDismissing = nil
        }
        // Classic voice works in the open chat; a live call in its attached
        // one, or the chat a Local Live call made for itself (from Home, or
        // after its chat was deleted, issue 1797).
        let classicWasOpen = showVoiceSheet
        let thread = Self.voiceModeSwitchThread(
            classicChat: classicWasOpen ? liveVoiceThreadForOpenChat() : nil, classicWasOpen: classicWasOpen,
            liveThread: voiceBackgroundJobSupervisor.liveThread, localLiveOwnChat: localLiveOwnChat,
            isDeleted: { [voiceBackgroundJobSupervisor] in voiceBackgroundJobSupervisor.isDeletedChat($0) }
        )
        let shownLiveScreen = shownLiveVoiceScreen
        voiceModeSwitchDismissing = shownLiveScreen
        if classicWasOpen || voiceConversationController.hasLiveVoiceSession { closeVoiceConversation() }
        endLiveVoiceCall()
        if handsFreeLocalLive {
            setLocalLiveAgent(false)
            setLocalLiveEnabled(true)
        } else {
            applyVoiceMode(choice)
        }
        guard isConnected else {
            errorMessage = AppLocalization.string("Reconnect to Hermes to start voice.")
            return .stop
        }
        // Cancelled (a boundary tore the app's state down): nothing starts.
        do {
            if shownLiveScreen != nil {
                // Until the live screen's dismissal lands, with a ceiling.
                let deadline = ContinuousClock.now + Self.voiceModeSwitchDismissalTimeout
                while voiceModeSwitchDismissing != nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
            } else if classicWasOpen {
                try await Task.sleep(for: Self.voiceModeSwitchSheetHandoff)
            }
        } catch {
            return .stop
        }
        // Something else started voice meanwhile (Siri, a call from Hermes).
        guard isConnected, !isVoiceInUse, minimisedLiveVoice == nil else { return .stop }
        // Deleted during the wait: the new mode starts without it.
        return .proceed(thread.flatMap { voiceBackgroundJobSupervisor.isDeletedChat($0) ? nil : $0 })
    }

    /// Picks another voice mode from a call screen. It is saved as the
    /// profile's mode, as Settings > Voice > Voice mode saves it, and the
    /// call hangs up and starts again in the new mode, in the chat it was
    /// working in.
    func switchVoiceMode(
        to choice: VoiceModeChoice,
        handsFreeLocalLive: Bool = false,
        startsMuted: Bool = false
    ) async {
        // A long chat's call keeps that chat as its home in the new mode
        // (notifier issue 1247): its requests go on in the side chat they
        // ran in, the chat still the call's home (Eric, 2026-12-13).
        // A scheduled run's call stays out of the run in the new mode too
        // (issue 4376): a Classic one whose first words haven't gone yet
        // takes the run as its home again, and the run's latest messages,
        // still unsent, go with the new mode's first request.
        let nextConsentFallback = consentFallbackForSwitch(to: choice, handsFreeLocalLive: handsFreeLocalLive)
        let supervisor = voiceBackgroundJobSupervisor
        let unsentClassicRunContext = classicCallRunContext
        let unsentClassicRun = unsentClassicRunContext == nil ? nil : classicCallRun
        let unsentClassicRunLines = unsentClassicRunContext == nil ? nil : classicCallRunLines
        let unsentLiveRunContext = supervisor.sideChatHomeTakesNoTurns ? supervisor.sideChatContext : nil
        var home = unsentClassicRun ?? supervisor.sideChatHome
        var homeTakesNoTurns = unsentClassicRun != nil || supervisor.sideChatHomeTakesNoTurns
        guard case .proceed(let handedThread) = await handOffVoiceMode(to: choice, handsFreeLocalLive: handsFreeLocalLive) else {
            if !isSwitchingVoiceMode {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
            return
        }
        // Its first request already made the call's own chat: the new mode
        // goes on there, the run no longer its home.
        if homeTakesNoTurns, unsentClassicRun == nil, let handedThread, handedThread != home {
            home = nil
            homeTakesNoTurns = false
        }
        let homeLeft: VoiceThreadTarget? = home.flatMap { voiceBackgroundJobSupervisor.isDeletedChat($0) ? nil : $0 }
        let thread = home == nil ? handedThread : homeLeft
        let targetEngine: VoiceCallEngine? = handsFreeLocalLive ? .localLive : choice.engine
        if let thread, home != nil, targetEngine != nil {
            voiceBackgroundJobSupervisor.pendingSideChat = thread
            voiceBackgroundJobSupervisor.pendingSideChatTakesNoTurns = homeTakesNoTurns
            // The side chat the call already runs in goes on in the new mode
            // (Eric, 2026-12-13): before, each mode made a side chat of its own.
            // Not one paused on an approval or a question: once the old mode
            // lets go, the new one couldn't answer it, and every request
            // would be refused.
            if !homeTakesNoTurns, let handedThread, handedThread != thread,
               !voiceBackgroundJobSupervisor.chatWaitsOnInput(handedThread) {
                voiceBackgroundJobSupervisor.pendingSideChatContinuing = handedThread
            }
            // The run isn't the open chat, so the new mode can't read its
            // turns there: the unsent ones go with its first request.
            if homeTakesNoTurns {
                voiceBackgroundJobSupervisor.pendingSideChatContext = unsentClassicRunLines ?? unsentLiveRunContext
            }
        }
        defer { voiceBackgroundJobSupervisor.pendingSideChat = nil }
        voiceModeConsentFallback = nextConsentFallback
        consentFallbackStartsMutedEngine = startsMuted ? targetEngine : nil
        switch targetEngine {
        case .geminiLive:
            if !openGeminiLiveConversation(attachingTo: home == nil ? thread : nil) {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
        case .qwenLive:
            if !openQwenLiveConversation(attachingTo: home == nil ? thread : nil) {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
        case .gptLive:
            if !openGPTLiveConversation(attachingTo: home == nil ? thread : nil) {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
        case .grokLive:
            if !openGrokLiveConversation(attachingTo: home == nil ? thread : nil) {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
        case .localLive:
            if !openLocalLiveConversation(attachingTo: home == nil ? thread : nil) {
                voiceModeConsentFallback = nil
                consentFallbackStartsMutedEngine = nil
            }
        case nil:
            // Classic voice talks in the open chat: the call's chat opens
            // first. A call with no chat, or one in a Bot Chat off screen,
            // starts a new conversation, as a new call does, and so does a
            // scheduled run's call: the run takes no messages (issue 4376).
            var inChat = !homeTakesNoTurns && (thread.map { isOpenChat($0) } ?? false)
            if let thread, !inChat, !homeTakesNoTurns, thread.profile == nil {
                switch await openSessionOutcome(thread.storedSessionID ?? thread.runtimeSessionID) {
                case .opened: inChat = true
                case .superseded: return
                case .failed, .restoreFailed:
                    showChatOpenFailure(AppLocalization.string("Couldn't open that chat for voice."))
                    return
                }
            }
            let started = await openVoiceConversation(PendingVoiceIntent(
                profile: activeProfile,
                startsFreshConversation: !inChat,
                source: inChat ? .composer : .newCall
            ))
            // A scheduled run's call: the run's latest messages go with the
            // first words, in the new conversation.
            if started, showVoiceSheet, homeTakesNoTurns, let home {
                let carried = unsentClassicRunContext ?? unsentLiveRunContext.map {
                    VoiceBackgroundJobSupervisor.sideChatContextBlock($0, title: home.title, scheduledRun: true)
                }
                if let carried, !carried.isEmpty {
                    classicCallRunContext = carried
                    classicCallRunLines = unsentClassicRunLines ?? unsentLiveRunContext
                    classicCallRun = home
                }
            }
            // Hermes dropped while the chat opened: say so, not nothing.
            // Connected, it was the user opening another chat meanwhile,
            // which needs no word (`staysInOpenChat`).
            if !started, !isVoiceInUse, errorMessage == nil, !isConnected {
                errorMessage = AppLocalization.string("Reconnect to Hermes to start voice.")
            }
        }
    }

    /// Saves `choice` as the profile's voice mode. Turning one live mode on
    /// turns the others off; Classic is every live mode off.
    func applyVoiceMode(_ choice: VoiceModeChoice) {
        switch choice {
        case .classic:
            setQwenLiveEnabled(false)
            setGeminiLiveEnabled(false)
            setGPTLiveEnabled(false)
            setGrokLiveEnabled(false)
            setLocalLiveEnabled(false)
        case .gemini: setGeminiLiveEnabled(true)
        case .qwen: setQwenLiveEnabled(true)
        case .gpt: setGPTLiveEnabled(true)
        case .grok: setGrokLiveEnabled(true)
        case .local:
            setLocalLiveAgent(true)
            setLocalLiveEnabled(true)
        }
    }

    @discardableResult
    func openVoiceConversation(
        _ intent: PendingVoiceIntent,
        widgetLease: WidgetLaunchLease? = nil,
        initialCaptureAuthorization: WidgetInitialCaptureAuthorization? = nil
    ) async -> Bool {
        // An answered call's tone stops before any voice takes the audio:
        // a live call's microphone would carry it to the model.
        HermesCallConnectingTone.shared.voiceOpening()
        guard isConnected else { return false }
        // Siri or the Action button naming no profile: the hands-free one.
        let intent = applyingHandsFreeProfile(to: intent)
        guard widgetLease?.isCurrent != false else { return false }
        if widgetLease != nil, isVoiceCallInProgress {
            errorMessage = AppLocalization.string("End the call before starting another voice conversation.")
            return true
        }
        if let generation = intent.callGeneration {
            hermesCallOpenGeneration = generation
        } else if intent.source != .hermesCall {
            keepVoiceFromHermesCallCleanup()
        }
        handBackEndedCallJobsNow()
        voiceLaunchesInFlight += 1
        defer {
            voiceLaunchesInFlight -= 1
            scheduleWakeRefresh()
        }
        // The mode is the requested profile's (Siri may name another one).
        let requestedProfile = intent.profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetProfile = requestedProfile.isEmpty ? activeProfile : requestedProfile
        // Live Voice started from a chat's mic, for a screenshot chat, or by
        // a wake phrase set to continue, works in that chat.
        let thread = intent.liveCallStartsInOpenChat(targetProfile: targetProfile, activeProfile: activeProfile) ? liveVoiceThreadForOpenChat() : nil
        var liveEngine = configuredLiveVoiceEngine(profile: targetProfile)
        // Voice from a saved call's row picks that call up: the same row,
        // not another one beside it.
        if liveEngine != nil,
           let callID = Self.savedCallToResume(resumesOpenCall: intent.resumesOpenChatCall(targetProfile: targetProfile, activeProfile: activeProfile), openCallID: activeVoiceCallSessionID, canResume: canResumeVoiceCall) {
            return await resumeVoiceCall(sessionID: callID)
        }
        // A call from Hermes opens with its news, which Local Live has no
        // model of its own to say outside agent mode: classic voice takes
        // it. In agent mode its fast model says it (#1376). The call made
        // that choice when it was answered: a live opening waits in
        // pendingHermesCall, and a classic one was queued for classic voice.
        if intent.source == .hermesCall, liveEngine == .localLive, pendingHermesCall == nil {
            liveEngine = nil
        }
        if intent.source == .screenQuestion {
            // The device-test gate: an engine not cleared for screen
            // questions takes them in classic voice.
            liveEngine = ScreenQuestionVoiceRouting.liveEngine(for: liveEngine)
        }
        if let liveEngine {
            // A live call on another profile than the one asked for (it
            // goes on across a profile switch, all-live stage 2) isn't the
            // call asked for: the new start replaces it, as it did while
            // the switch still ended it.
            endLiveCallOnAnotherProfile(than: targetProfile)
            if targetProfile != activeProfile {
                if let widgetLease {
                    _ = await switchProfile(to: targetProfile, reusing: nil, widgetLease: widgetLease)
                } else {
                    await switchProfile(to: targetProfile)
                }
                guard widgetLease?.isCurrent != false else { return false }
                guard targetProfile == activeProfile else {
                    errorMessage = AppLocalization.string("Conduit could not open the requested voice profile.")
                    return true
                }
                guard isConnected else { return false }
            }
            // A long chat's call runs its requests in a side chat, the chat
            // staying its home (notifier issue 1247).
            let attached = await liveCallAttachment(from: thread, source: intent.source)
            // The open attaches it at once, or never: a running call that
            // was only surfaced mustn't hand it to a later call.
            defer { voiceBackgroundJobSupervisor.pendingSideChat = nil }
            guard widgetLease?.isCurrent != false else { return false }
            switch liveEngine {
            case .geminiLive: return openGeminiLiveConversation(attachingTo: attached, initialCaptureAuthorization: initialCaptureAuthorization)
            case .qwenLive: return openQwenLiveConversation(attachingTo: attached, initialCaptureAuthorization: initialCaptureAuthorization)
            case .gptLive: return openGPTLiveConversation(attachingTo: attached, initialCaptureAuthorization: initialCaptureAuthorization)
            case .grokLive: return openGrokLiveConversation(attachingTo: attached, initialCaptureAuthorization: initialCaptureAuthorization)
            case .localLive: return openLocalLiveConversation(attachingTo: attached, initialCaptureAuthorization: initialCaptureAuthorization)
            }
        }
        // Mutual exclusion: the voice conversation owns playback while its
        // sheet is open, so a read aloud started before must not continue.
        messageReadAloudController.stop()
        if showVoiceSheet { closeVoiceConversation() }
        let outcome = await prepareVoiceConversation(
            profile: intent.profile,
            startsFreshConversation: intent.startsFreshConversation,
            widgetLease: widgetLease,
            yieldsToACall: intent.source == .screenQuestion,
            joinsTurnWaitingOnUser: intent.source == .hermesCall,
            staysInOpenChat: intent.source == .composer && !intent.startsFreshConversation
        )
        guard widgetLease?.isCurrent != false else { return false }
        switch outcome {
        case .deferred:
            return false
        case .failed(let message):
            // A rejected attach never presents the Voice sheet: surface the
            // failure through the app-level error path instead.
            errorMessage = message
            return true
        case .handled:
            break
        }
        // Phone presentation: the prepared conversation is shown in the
        // Voice sheet. CarPlay attaches through prepareVoiceConversation /
        // attachToLiveVoiceConversation instead and never mutates
        // these presentation flags.
        showSidebar = false
        voiceConversationController.installInitialWidgetCaptureAuthorization(initialCaptureAuthorization)
        // A connected car shows its voice screen before the sheet's
        // auto-listen opens the microphone.
        CarPlayVoiceCoordinator.shared.conversationStartingOnPhone(in: self)
        // A call muted in CallKit before its voice opened keeps the mic off:
        // one from Hermes, or one the user started with Siri (issue 3421).
        voiceSheetShouldAutoListen = !((intent.source == .hermesCall || isNativeHermesCallActive) && isNativeHermesCallMuted)
        showVoiceSheet = true
        // The sheet is now the presenting Voice surface: re-assert the gate
        // before the sheet's auto-listen runs (with CarPlay absent the gate
        // was false while the sheet was closed).
        reassertVoiceSurfaceGate()
        return true
    }

    /// Outcome of the logical Voice conversation preparation. `.deferred`
    /// means "not connected yet": the phone router keeps the request pending,
    /// and CarPlay settles into its error state. `.handled` means the logical
    /// Voice preparation SUCCEEDED — an existing live conversation was
    /// attached, or a new/continued conversation was armed. `.failed(String)`
    /// means the preparation was REJECTED without arming a usable Voice
    /// conversation (capability unavailable, no session, no gateway, session
    /// creation failed, turn conflict): the message must be surfaced and NO
    /// Voice presentation attached.
    /// Whether the chat a voice start was asked in is still the one on
    /// screen: by its draft keys, or by the stored identity the list gave
    /// it before and after when both are listed (a new runtime id is the
    /// same chat).
    /// Owners are compared only within one dashboard and profile: another
    /// profile's list can carry the same stored id for another chat, and
    /// the draft keys keep their own rules there (a Bot Chat's included).
    nonisolated static func isSameChatStillOnScreen(
        before: ComposerDraftKey, ownerBefore: String?,
        now: ComposerDraftKey, ownerNow: String?,
        sameKeys: Bool
    ) -> Bool {
        // Either says it's the same chat: the list's owner (a new runtime
        // id, the old one dropped) or the draft keys (a row that gained its
        // stored id meanwhile, whose owner moved from its runtime id).
        if sameKeys { return true }
        guard before.dashboard == now.dashboard, before.profile == now.profile,
              let ownerBefore, let ownerNow else { return false }
        return ownerBefore == ownerNow
    }

    enum VoiceConversationPrepareOutcome: Equatable {
        case deferred
        case handled
        case failed(String)
    }

    /// Prepare/acquire the LOGICAL Voice conversation — capability refresh,
    /// profile selection, session continuation/creation, Voice gateway
    /// installation — with no phone presentation attached. Split out of
    /// `openVoiceConversation` so the CarPlay surface can open Voice through
    /// the exact same checks; the phone flow additionally presents the sheet.
    ///
    /// If a Voice conversation is already live, this re-arms it in place
    /// (fresh gateway on the same session) without clearing the transcript.
    ///
    /// `yieldsToACall`: a call answered meanwhile (the Watch, CarPlay, a call
    /// from Hermes) keeps going and the preparation stops as `.deferred`
    /// (a screenshot's voice, issue 2390).
    ///
    /// `joinsTurnWaitingOnUser`: a call from Hermes opens in the chat whose
    /// turn is paused on the approval or question the call is about. That
    /// turn writes nothing until the user answers, so Classic joins it
    /// rather than refusing it as a reply still running (issue 2791).
    ///
    /// `staysInOpenChat`: voice from the chat's own call button is for the
    /// chat it was tapped in. When the user, or a notification's route,
    /// opens another chat while the capabilities refresh, it starts nothing
    /// (`.deferred`) rather than talking in the chat now on screen (#4799);
    /// the same chat under a new runtime id still starts (#4800,
    /// `isSameChatStillOnScreen`).
    func prepareVoiceConversation(
        profile: String?,
        startsFreshConversation: Bool,
        widgetLease: WidgetLaunchLease? = nil,
        yieldsToACall: Bool = false,
        joinsTurnWaitingOnUser: Bool = false,
        staysInOpenChat: Bool = false
    ) async -> VoiceConversationPrepareOutcome {
        // The classic conversation (e.g. CarPlay) takes over from Gemini
        // Live: the two voice modes never run at once.
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
        // A live call just ended off its profile hands its jobs back now,
        // before this conversation starts any of its own.
        handBackEndedCallJobsNow()
        if let rawProfile = profile {
            let requestedProfile = rawProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requestedProfile.isEmpty, requestedProfile != activeProfile {
                if let widgetLease {
                    _ = await switchProfile(to: requestedProfile, reusing: nil, widgetLease: widgetLease)
                } else {
                    await switchProfile(to: requestedProfile)
                }
                guard widgetLease?.isCurrent != false else { return .deferred }
            }
            guard requestedProfile.isEmpty || requestedProfile == activeProfile else {
                errorMessage = AppLocalization.string("Conduit could not open the requested voice profile.")
                return .failed(AppLocalization.string("Conduit could not open the requested voice profile."))
            }
        }
        guard isConnected else { return .deferred }
        if voiceConversationController.hasLiveVoiceSession, !startsFreshConversation {
            // Another Voice presentation is attaching to the existing logical
            // conversation (the sheet presentation is the caller's job): no
            // beginVoiceTurn, no transcript reset, no session churn, no
            // in-flight-turn cancellation. This intentionally precedes the
            // generic turn-running rejection — a running turn owned by the
            // shared Voice session is the attachment, not a conflict.
            guard attachToLiveVoiceConversation() else {
                return .failed(voiceUnavailableReason
                    ?? AppLocalization.string("Hermes could not reattach the live voice conversation."))
            }
            return .handled
        }
        let joinsWaitingTurn = joinsTurnWaitingOnUser && !startsFreshConversation && openChatWaitsOnUserAnswer
        let joinedChat = activeSessionId
        let navigation = chatNavigationGeneration
        let chatOnScreen = durableComposerDraftKeyOnScreen
        // The chat's stored identity now: a listing during the refresh may
        // name it under a new runtime id and drop the old one.
        let chatOwnerOnScreen = composerDraftOwner(for: chatOnScreen)
        if turnState.isRunning, !joinsWaitingTurn {
            guard startsFreshConversation else {
                errorMessage = AppLocalization.string("Stop the current response before starting voice in this conversation.")
                return .failed(AppLocalization.string("Stop the current response before starting voice in this conversation."))
            }
            _ = await interruptForVoice()
            guard widgetLease?.isCurrent != false else { return .deferred }
        }
        await refreshVoiceCapabilities()
        voiceStartRefreshEndedForTesting?()
        guard widgetLease?.isCurrent != false else { return .deferred }
        // The user (or a notification's route, which moves no navigation)
        // opened another chat meanwhile: the tap was for the one it was
        // made in. The same chat under a new id is still that chat.
        if staysInOpenChat, (chatNavigationGeneration != navigation
            || !Self.isSameChatStillOnScreen(
                before: chatOnScreen, ownerBefore: chatOwnerOnScreen,
                now: durableComposerDraftKeyOnScreen, ownerNow: composerDraftOwner(for: durableComposerDraftKeyOnScreen),
                sameKeys: composerDraftKeysAreSameChat(chatOnScreen, durableComposerDraftKeyOnScreen)
            )) { return .deferred }
        // The card answered elsewhere (or another chat opened) during the
        // refresh: the turn writes again, and a running reply refuses
        // Classic as above.
        if joinsWaitingTurn, turnState.isRunning, !openChatWaitsOnUserAnswer || activeSessionId != joinedChat {
            errorMessage = AppLocalization.string("Stop the current response before starting voice in this conversation.")
            return .failed(AppLocalization.string("Stop the current response before starting voice in this conversation."))
        }
        if yieldsToACall, isVoiceCallInProgress { return .deferred }
        guard canStartVoiceConversation else {
            errorMessage = voiceUnavailableReason
            return .failed(voiceUnavailableReason ?? AppLocalization.string("Voice is unavailable."))
        }
        let previousSessionID = activeSessionId
        classicVoiceChatToArchive = nil
        if startsFreshConversation || activeSessionId == nil {
            let created = await createNewSession(widgetLease: widgetLease)
            guard widgetLease?.isCurrent != false else { return .deferred }
            // Only the chat this creation opened, while it is still open,
            // is the call's own: a chat another creation opened meanwhile
            // is neither filed under Voice nor archived with the call.
            let ownChat = created.flatMap { activeSessionId == $0 ? $0 : nil }
            if startsFreshConversation, ownChat == nil {
                errorMessage = AppLocalization.string("Hermes could not create the requested voice conversation.")
                return .failed(AppLocalization.string("Hermes could not create the requested voice conversation."))
            }
            // A chat voice started is filed under Voice; one the user spoke
            // into partway stays a chat.
            if let created = ownChat, created != previousSessionID {
                tagVoiceSessions(Array(knownSessionIDs(for: created)), kind: .classic)
                // Archived when this call ends, like a live call's own row (#1124).
                classicVoiceChatToArchive = (created, activeProfile, activeDashboardID)
            }
        }
        guard let sessionID = activeSessionId, let gateway = makeClassicVoiceGateway() else {
            errorMessage = AppLocalization.string("Hermes could not prepare a voice conversation.")
            return .failed(AppLocalization.string("Hermes could not prepare a voice conversation."))
        }
        // A fresh user-initiated open supersedes any stale suspension (e.g.
        // a descriptor retained across sign-out, or one whose reconciliation
        // task is still in flight): it must never fail-close this new
        // session on a later scene cycle.
        suspendedVoiceConversation = nil
        voiceConversationController.setGateway(gateway)
        voiceConversationController.beginVoiceTurn(sessionID: sessionID)
        voiceControllerSessionProfile = activeProfile
        return .handled
    }

    /// Attach the CALLING presentation (phone Voice sheet, CarPlay surface)
    /// to an ALREADY-LIVE logical Voice conversation. Never restarts a turn,
    /// never clears the transcript, never creates a session, never cancels an
    /// in-flight turn: it re-asserts the presentation-surface gate (the phone
    /// may be locked with a gate left false by an earlier CarPlay-only
    /// disconnect) and re-arms the gateway reference when needed. The
    /// restoration descriptor is retired only AFTER the attach is known to
    /// succeed, so a failed re-arm leaves the phone-restoration path intact.
    @discardableResult
    func attachToLiveVoiceConversation() -> Bool {
        guard voiceConversationController.hasLiveVoiceSession else { return false }
        // Both gates, not just the capture gate: attaching a presentation
        // means the app is on screen too, and an in-flight runtime operation
        // (the next Listen, a provider test) must not be discarded as
        // backgrounded work.
        reassertVoiceSurfaceGate()
        if !voiceConversationController.isGatewayAttached {
            refreshVoiceControllerGateway()
        }
        guard voiceConversationController.isGatewayAttached else { return false }
        suspendedVoiceConversation = nil
        return true
    }

    /// CarPlay surface presented. Re-asserts the Voice gate: the phone scene
    /// may be inactive with a gate left false by an earlier CarPlay-only
    /// disconnect (no scene-phase event fires while the phone is locked, so
    /// nothing else heals it), and the driver's next Listen must be able to
    /// re-arm capture. No-op while the phone scene is active.
    func handleCarPlayVoiceSurfaceActivated() {
        reassertVoiceSurfaceGate()
        recoverTransportForCarPlayIfNeeded(immediately: true)
    }

    /// CarPlay connected while no phone screen is in the foreground. When the
    /// car launched Conduit there is no phone scene at all, so no scene-phase
    /// event ever said the phone isn't on screen, and `isSceneActive` kept
    /// its launch value: CarPlay never re-armed a connection that failed or
    /// dropped, and kept trying to connect until the phone app was opened
    /// (#378). The phone's own `.active` takes over again when it opens.
    func handleCarPlayConnectedWithoutPhoneScreen() {
        guard isSceneActive else { return }
        isSceneActive = false
        publishVoiceRuntimeGates()
        recoverTransportForCarPlayIfNeeded(immediately: true)
    }

    /// CarPlay can connect while the phone is locked with a transport that
    /// died during an earlier background suspension. No scene-phase event
    /// will re-establish it until the phone is unlocked, so the CarPlay
    /// surface starts the reconnect itself. A restore or connect already in
    /// flight owns the flow and is left alone.
    /// While the phone scene is active its own foreground recovery owns the
    /// transport, so CarPlay never arms a competing cycle then.
    ///
    /// Only the CarPlay connect itself retries immediately. Every other
    /// re-arm (scene dips, a deferred Voice prepare, a failed restore) goes
    /// through the normal backoff, so a drive with frequent phone-scene
    /// transitions cannot keep a dead gateway on a fixed 0.1s retry.
    func recoverTransportForCarPlayIfNeeded(immediately: Bool = false) {
        // A conversation kept running while locked relies on the transport
        // the same way, and so do a call the Apple Watch started and a call
        // from Hermes answered in CallKit, and a shortcut send running.
        guard isCarPlayVoiceSurfaceActive || isLockedVoiceSurfaceActive || isWatchVoiceCallActive || isNativeHermesCallActive
                || isShortcutSendRunning,
              !isSceneActive,
              connection != nil,
              !isConnected,
              !isConnecting else { return }
        scheduleReconnect(immediately: immediately, purpose: chatResumePurposeForDisconnect())
    }

    /// Conduit's screen in the car came back to the front: the driver
    /// returned from Maps or a podcast app. With another app on the car's
    /// screen and nothing playing, iOS may have suspended Conduit, and the
    /// chat connection can have died without Conduit noticing (#1060). A
    /// dead connection reconnects now rather than at the end of its
    /// backoff, and one that still looks open is pinged at once.
    func handleCarPlaySceneWillEnterForeground() {
        guard isCarPlayVoiceSurfaceActive, !isSceneActive else { return }
        if isConnected {
            // The same check a network change runs: ping, close if
            // unanswered. A socket that turns out dead reconnects through
            // the ordinary backoff (at most 8 s while CarPlay is up).
            client?.networkPathChanged()
        } else {
            reconnectNowForWaitingVoice("CarPlay on screen")
        }
    }

    /// Reconnects at once, skipping the backoff, because someone is waiting
    /// on Hermes right now: the driver back on Conduit's car screen, or a
    /// call's request to Hermes (#1060). The backoff paces a gateway that is
    /// down; a phone that lost signal on the road has usually got it back
    /// by the time someone asks. A cycle already under way is left alone.
    func reconnectNowForWaitingVoice(_ reason: String) {
        guard connection != nil, !isConnected, !isConnecting,
              !signInRequiredForReconnect, canRunTransportRecovery else { return }
        // Without a usable network path no attempt can work: the parked
        // cycle reconnects the moment the path comes back.
        guard deviceConditions().pathSatisfied else { return }
        let purpose = recoverySequence.takeQueuedReconnectPurpose() ?? chatResumePurposeForDisconnect()
        reconnectTask?()
        reconnectTask = nil
        // The backoff count stays: one spoken request after another against
        // a gateway that is down must not keep resetting it. A connect
        // resets it.
        noteConnectionStep(reason)
        scheduleReconnect(immediately: true, purpose: purpose)
    }

    /// The client for a call's request to Hermes (start a job, send to a
    /// chat, steer a reply). While the chat connection is coming back from a
    /// drop, as it often is in a car, the request reconnects at once and
    /// waits, up to `voiceRequestConnectionWait`, for the reconnect to have
    /// resumed the chat as well: until then Hermes may no longer hold the
    /// chat's runtime and refuses what is sent to it. That replaces failing
    /// on the spot and leaving the call to say it didn't go through (#1060).
    /// A wait that runs out throws `notConnected`, unless what it still
    /// waits on is a non-stale sync of the chat on screen (an ordinary open),
    /// which the request goes on through. A connect already under
    /// way (a cold launch's too) is waited for the same way. Without one
    /// nothing waits, and the result is what it was before: the current
    /// client, or `notConnected` without one.
    ///
    /// Only a request about the chat on screen waits for that chat's resume.
    /// One about another chat (an off-screen chat's turn, a job's, a new
    /// chat) goes as soon as the socket is back: the reconnect resumes only
    /// the chat on screen, and the call resumes its own chat itself. Before,
    /// every request waited on the chat on screen, up to 20 s, and could
    /// then fail with Hermes ready (issue 2855).
    func clientForVoiceRequest(about chat: VoiceRequestChat = .shown) async throws -> HermesClient {
        // A call off its dashboard goes on through that dashboard's own
        // connection, never the screen's (no-switch stage 2).
        if let client = try clientOfCallOffScreen() { return client }
        // Read as the wait goes, not once: the chat on screen can change
        // meanwhile, and only whether the request's chat is on screen now
        // decides whether it waits for the resume.
        let aboutShownChat: @MainActor () -> Bool = { self.voiceRequestIsAboutShownChat(chat) }
        if await waitForTransportIfDropped(resumingShownChat: aboutShownChat),
           !isConnected || (aboutShownChat() && isResumingAfterDrop) {
            throw HermesError.notConnected
        }
        guard let client else { throw HermesError.notConnected }
        return client
    }

    /// Whether a call's request is about the chat on screen, so waits for
    /// its resume after a drop.
    func voiceRequestIsAboutShownChat(_ chat: VoiceRequestChat) -> Bool {
        switch chat {
        case .shown: return true
        case .thread(let thread):
            // Not by an id the identity index rebound to another chat
            // (isOpenChat leaves those out), as a session below.
            return isOpenChat(thread)
        case .session(let sessionID):
            guard callDashboardOffScreen == nil else { return false }
            if eventBelongsToActiveSession(sessionID) { return true }
            // A rebound id the identity index gave another chat is that
            // chat's, though a catalog row may still list it here (as
            // eventBelongsToActiveSession turns it away).
            if reconciliation?.movedOnSessionIDs.contains(sessionID) == true { return false }
            // The chat's stored and durable ids too, as its approval cards
            // are matched (spokenApprovalsWaiting).
            guard let shown = activeSessionId, !shown.isEmpty, !sessionID.isEmpty else { return false }
            return chatOwnSessionIDs(for: shown).contains(sessionID)
        case .noChat: return false
        }
    }

    /// `clientForVoiceRequest`'s wait on its own, for Classic voice's turns
    /// and steers, which go through the composer. True when it waited.
    /// While `resumingShownChat` is false it waits for the socket alone.
    @discardableResult
    func waitForTransportIfDropped(resumingShownChat: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        await checkQuietTransportOffScreen()
        guard voiceRequestWaitsForTransport(resumingShownChat: resumingShownChat()) else { return false }
        reconnectNowForWaitingVoice("Voice request waiting")
        await awaitTransportForVoiceRequest(timeout: voiceRequestConnectionWait, resumingShownChat: resumingShownChat)
        return true
    }

    /// How long a socket may have been quiet before a request made off
    /// screen checks it first.
    static let quietTransportCheckAfter: TimeInterval = PollCadence.keepaliveForeground

    /// A request to Hermes made while Conduit is off screen: in the car, on
    /// a locked phone, in a Watch call or a call from Hermes. iOS may have
    /// held Conduit suspended before CarPlay or the call woke it, and a
    /// socket that died meanwhile still looks open: a GPT-Live call started
    /// in the car ran (it starts over plain HTTP), but every request it
    /// handed Hermes waited on the dead socket until it timed out, and the
    /// call said Hermes wasn't available, while one started on the phone
    /// worked (#1362). The phone coming on screen pings first and
    /// reconnects a socket that doesn't answer; so does this, for a socket
    /// that has been quiet, and the request then waits for the reconnect as
    /// after any drop. Requests at the same time share one check. A
    /// shortcut send off screen checks the same way before it sends (#2164).
    func checkQuietTransportOffScreen() async {
        if let running = quietTransportCheckTask {
            await running.value
            return
        }
        guard !isSceneActive, isConnected, let client else { return }
        let check = Task { @MainActor [weak self] in
            guard let self, await self.quietTransportLiveness(client) == false else { return }
            self.noteConnectionStep("Connection check before a voice request")
            // The close reaches handleDisconnect a moment later.
            await self.awaitConnectionDropped(timeout: .seconds(2))
        }
        quietTransportCheckTask = check
        await check.value
        quietTransportCheckTask = nil
    }

    func awaitConnectionDropped(timeout: Duration) async {
        guard isConnected else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for await connected in self.isConnectedValues.values where !connected { return }
            }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// A drop is under way that a reconnect from here can repair: the socket
    /// is down and coming back, or it is back and the reconnect is still
    /// resuming the chat.
    /// `resumingShownChat` false: only the socket's part counts.
    private func voiceRequestWaitsForTransport(resumingShownChat: Bool) -> Bool {
        guard connection != nil, canRunTransportRecovery, !signInRequiredForReconnect else { return false }
        if !isConnected { return isConnecting || turnState == .reconnecting }
        return resumingShownChat && isResumingAfterDrop
    }

    /// The socket is back and the reconnect is still resuming the chat. An
    /// ordinary chat open also syncs, but its turn state isn't stale: a
    /// request then goes on as before rather than wait on it.
    private var isResumingAfterDrop: Bool {
        turnState == .reconnecting || (turnState == .synchronizing && turnStateIsStale)
    }

    private func awaitTransportForVoiceRequest(timeout: Duration, resumingShownChat: @escaping @MainActor () -> Bool) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                // The chat on screen changing wakes it too: the request may
                // no longer be about the chat on screen.
                let states = self.isConnectedValues
                    .combineLatest(self.isConnectingValues, self.shownChat.turnStateValues, self.$activeSessionId).values
                // Each change only wakes it: the state is read as it stands
                // now, since changes made together reach the loop as the
                // first of them, and a later one may not come at all.
                for await _ in states {
                    let connected = self.isConnected
                    let connecting = self.isConnecting
                    let turn = self.turnState
                    if connected, !resumingShownChat() || (turn != .reconnecting && turn != .synchronizing) { return }
                    // Signed out, or sign-in needed: no reconnect is coming.
                    if self.connection == nil || self.signInRequiredForReconnect { return }
                    // A cycle that ended without arming the next one hands
                    // off to the backoff. scheduleReconnect keeps its own
                    // gate on who may reconnect.
                    if !connected, !connecting, self.reconnectTask == nil {
                        self.scheduleReconnect(purpose: self.chatResumePurposeForDisconnect())
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Called by the CarPlay coordinator when the CarPlay Voice surface goes
    /// away. While the phone scene is active, the phone still presents Voice
    /// and nothing is touched. With no active Voice surface left, this is
    /// exactly the PR #161 background boundary: the sheet's presentation
    /// intent (if any) survives through the suspended descriptor, and a
    /// CarPlay-only conversation is released — never treated as spoken
    /// Goodbye, which is Close.
    func handleCarPlayVoiceSurfaceRemoved() {
        guard !hasActiveVoiceSurface else { return }
        // State the app-foreground fact at the boundary that owns the
        // decision instead of relying on the caller having called
        // `setCarPlayVoiceSurfaceActive(false)` first: `fence()` in the CarPlay
        // coordinator reaches here directly. Re-stating an unchanged value is
        // free, and suspension itself only writes the capture gate.
        voiceConversationController.setApplicationForegroundActive(hasForegroundApplicationSurface)
        suspendVoiceConversationForBackground()
    }

    /// Drops the Classic voice card sheet and anything waiting to join it,
    /// so nothing from the old call, account or profile shows afterwards.
    func clearClassicVoiceCards() {
        classicVoiceCard = nil
        classicVoiceCardParts = []
    }

    func closeVoiceConversation() {
        // Explicit Close (button, swipe, spoken End Conversation) beats any
        // lifecycle suspension: the conversation is not restorable.
        suspendedVoiceConversation = nil
        voiceSheetShouldAutoListen = false
        clearClassicVoiceCards()
        // Live-mute persistence obeys the PR #159 authority rule: the
        // controller's mute wins only for the profile that owns the session.
        // A same-profile close that arrives after the controller was
        // already torn down (e.g. audio interruption) still persists; a
        // close arriving after a profile flip (the sheet's deferred
        // onDismiss) persists nothing.
        if voiceConversationController.hasLiveVoiceSession
            || voiceControllerSessionProfile == activeProfile {
            var preferences = loadVoiceProfilePreferences(profile: activeProfile)
            preferences.outputMuted = voiceConversationController.isOutputMuted
            saveVoiceProfilePreferences(preferences, profile: activeProfile)
        }
        voiceConversationController.endVoiceSession()
        voiceControllerSessionProfile = nil
        archiveClassicVoiceChatIfStarted()
        // A Hermes call's opening never carries over to a later conversation.
        voiceBackgroundJobSupervisor.clearCallOpening()
        classicCallRunContext = nil
        classicCallRunLines = nil
        classicCallRun = nil
        showVoiceSheet = false
        // Close removes the surface the capture gate was open for, so restate
        // the gates from bookkeeping rather than leaving the capture gate
        // stale-true until the next lifecycle event (a CarPlay-presented
        // conversation keeps it open by the same rule).
        reassertVoiceSurfaceGate()
    }

    private func archiveClassicVoiceChatIfStarted() {
        guard let chat = classicVoiceChatToArchive else { return }
        classicVoiceChatToArchive = nil
        guard chat.dashboardID == activeDashboardID else { return }
        // The tag was written under every id the chat had; the host's row
        // answers to its stored one, so the rest are refused and ignored.
        let ids = Array(knownSessionIDs(for: chat.chatID))
        Task { [weak self] in
            await self?.voiceTagChain?.value
            for id in ids {
                guard let self, self.activeDashboardID == chat.dashboardID else { return }
                do {
                    if try await self.voiceHistoryClient.archiveClassicChat(sessionID: id, profile: chat.profile) { return }
                } catch {
                    // An older plugin has no route, and a chat nobody spoke in has no row.
                    Self.voiceHistoryLog.debug("Archiving a Classic voice chat failed: \(LogRedaction.describing(error), privacy: .public)")
                }
            }
        }
    }

    func runVoiceASRTest() async -> VoiceProviderTestResult {
        guard !isCallHoldingAudio else { return .failure(AppLocalization.string("End the call to run this test.")) }
        // Ownership first: a playing read aloud must release its standalone
        // lease before anything else in this flow — the capability refresh
        // and the capture test itself — can claim conversation-capture
        // ownership or await the network.
        messageReadAloudController.stop()
        await refreshVoiceCapabilities()
        guard isVoiceEnabled else {
            return .failure(AppLocalization.string("Enable voice for this profile before running a speech-to-text test."))
        }
        guard selectedTranscriptionIsAvailable else {
            return .failure(voiceUnavailableReason ?? AppLocalization.string("The selected speech-to-text option is unavailable."))
        }
        guard let gateway = makeVoiceGateway() else {
            return .failure(AppLocalization.string("Conduit could not connect this test to the selected profile."))
        }
        voiceConversationController.setGateway(gateway)
        let result = await voiceConversationController.runTranscriptionTest()
        appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
        refreshVoiceControllerGateway()
        return result
    }

    func runVoiceTTSTest() async -> VoiceProviderTestResult {
        // The call's microphone would hear the test as the user (issue 1770).
        guard !isCallHoldingAudio else { return .failure(AppLocalization.string("End the call to run this test.")) }
        await refreshVoiceCapabilities()
        guard isVoiceEnabled else {
            return .failure(AppLocalization.string("Enable voice for this profile before running a speech playback test."))
        }
        guard voiceSpeechOutput != .hermes || voiceCapabilitySnapshot.supportsSpeech else {
            return .failure(voiceUnavailableReason ?? AppLocalization.string("The selected assistant speech provider is unavailable."))
        }
        guard let gateway = makeVoiceGateway(fallsBackToOnDeviceSpeech: false) else {
            return .failure(AppLocalization.string("Conduit could not connect this test to the selected profile."))
        }
        // The speech test speaks through the voice controller's own playback
        // instance (the same AVSpeech infrastructure read aloud uses, but a
        // separate instance), so the test and a still-playing message would
        // otherwise both produce audio. AppState enforces mutual exclusion in
        // both directions; toggleReadAloud stops this controller in turn.
        messageReadAloudController.stop()
        voiceConversationController.setGateway(gateway)
        return await voiceConversationController.runSpeechTest(
            text: AppLocalization.string("Conduit voice is ready for this profile.")
        )
    }

    private func voiceEnabledPreferenceKey(profile: String) -> String {
        let gateway = connection?.baseUrl.lowercased() ?? "disconnected"
        return "conduit.voice.enabled.v1.\(gateway).\(profile)"
    }

    /// `gateway` is the server to read for when it isn't the connection's.
    func voicePreferencesKey(profile: String, gateway: String? = nil) -> String {
        let server = (gateway ?? connection?.baseUrl)?.lowercased() ?? "disconnected"
        return "conduit.voice.preferences.v1.\(server).\(profile)"
    }

    private var selectedTranscriptionIsAvailable: Bool {
        switch voiceTranscriptionMode {
        case .hermes: return voiceCapabilitySnapshot.supportsTranscription
        case .appleOnDevice: return appleSpeechAvailability.canAttemptRecognition
        // Whether the server answers is learnt per utterance and in Settings' test.
        case .speechServer: return true
        }
    }

    func refreshVoiceControllerGateway() {
        voiceConversationController.setGateway(
            isVoiceEnabled && selectedTranscriptionIsAvailable ? makeClassicVoiceGateway() : nil
        )
    }

    /// Classic voice's gateway. Classic talks in the open chat, so in a Bot
    /// Chat its replies are spoken in the bot's Hermes voice, as Read Aloud
    /// reads them there; it listens through the active profile, whose
    /// speech-to-text the capability checks read (issue 2768).
    func makeClassicVoiceGateway() -> HermesVoiceGateway? {
        makeVoiceGateway(speakingAs: Self.readAloudSpeaker(openChatReadAloudSpeaker, activeProfile: activeProfile))
    }

    /// Keeps the read aloud gateway in step with capability refreshes without
    /// churning a live instance: swapping the gateway mid-playback would stop
    /// the message. A kept gateway must still match the active profile AND
    /// the live dashboard bridge — a gateway built against an invalidated or
    /// rotated bridge (re-login, profile switch) is rebuilt instead.
    private var readAloudGatewayIsCurrent: Bool {
        readAloudGateway(isCurrentFor: Self.readAloudKeptProfile(speaker: readAloudSpeaker, activeProfile: activeProfile))
    }

    private func readAloudGateway(isCurrentFor profile: String) -> Bool {
        guard let gateway = messageReadAloudController.gateway,
              let bridge = dashboardTicketBridge else { return false }
        // A gateway built before the plugin listed dashboard-profiles names the wrong parameter.
        let parameter = (gateway as? HermesVoiceGateway)?.profileParameter ?? notifierPlugin.dashboardProfileParameter
        return gateway.profile == profile && readAloudGatewayBridge === bridge
            && parameter == notifierPlugin.dashboardProfileParameter
    }

    /// `speakingAs`: a room bot's or a Bot Chat's profile, so Hermes reads
    /// its message with that profile's own voice. Nil is the active profile.
    private func assignReadAloudGateway(speakingAs profile: String? = nil) {
        readAloudGatewayKeptThroughDrop = false
        readAloudSpeaker = profile.map { ($0, activeProfile) }
        if let factory = readAloudGatewayFactoryForTesting {
            messageReadAloudController.setGateway(factory(profile ?? activeProfile))
        } else {
            messageReadAloudController.setGateway(makeVoiceGateway(profile: profile))
        }
        readAloudGatewayBridge = dashboardTicketBridge
    }

    /// Only the connection is gone: the same dashboard and profile as the
    /// voice answer in hand, which comes back with it.
    private var keepsVoiceThroughDrop: Bool {
        !isConnected && connection != nil && dashboardTicketBridge != nil && voiceCapabilityProfile == activeProfile
    }

    func refreshReadAloudGateway(rebuild: Bool = false) {
        if readAloudCapabilityUnavailableReason != nil {
            // The speech Hermes already sent plays on through a drop, and one
            // still arriving comes over its own request, not the chat's
            // socket. A new tap waits for the connection (issue 5291).
            if keepsVoiceThroughDrop, readAloudGatewayIsCurrent {
                readAloudGatewayKeptThroughDrop = true
                return
            }
            messageReadAloudController.setGateway(nil)
            readAloudGatewayBridge = nil
            readAloudSpeaker = nil
            return
        }
        let reconnected = readAloudGatewayKeptThroughDrop
        readAloudGatewayKeptThroughDrop = false
        guard rebuild || !readAloudGatewayIsCurrent else {
            // Hermes gets another try after a reconnect, as a new gateway
            // gives it: what failed may have been the connection.
            if reconnected { (messageReadAloudController.gateway as? HermesVoiceGateway)?.letHermesSpeakAgain() }
            return
        }
        assignReadAloudGateway()
    }

    func loadVoiceProfilePreferences(profile: String, gateway: String? = nil) -> VoiceProfilePreferences {
        let key = voicePreferencesKey(profile: profile, gateway: gateway)
        guard let data = defaults.data(forKey: key) else { return VoiceProfilePreferences() }
        // The stored bytes decode to the same preferences every time, and
        // they are read on every chat open and each time the voice button
        // draws: the decode cost a transition 17 to 29 ms on the main
        // thread. The bytes are still read, so a write from anywhere (a
        // setter here, another device's, a test's) is seen.
        if let decoded = decodedVoicePreferences[key], decoded.data == data { return decoded.preferences }
        guard let preferences = try? JSONDecoder().decode(VoiceProfilePreferences.self, from: data) else {
            return VoiceProfilePreferences()
        }
        decodedVoicePreferences[key] = (data, preferences)
        return preferences
    }

    /// The active profile's persisted Voice preferences, for display surfaces
    /// (settings editors seed from this). Mutations go through the dedicated
    /// setters, never by writing this value back.
    var activeProfileVoicePreferences: VoiceProfilePreferences {
        loadVoiceProfilePreferences(profile: activeProfile)
    }

    func saveVoiceProfilePreferences(_ preferences: VoiceProfilePreferences, profile: String) {
        persistVoiceProfilePreferences(preferences, profile: profile, gateway: nil)
    }

    func persistVoiceProfilePreferences(_ preferences: VoiceProfilePreferences, profile: String, gateway: String?) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        let key = voicePreferencesKey(profile: profile, gateway: gateway)
        let disabled = watchMemoryStart.record(loadVoiceProfilePreferences(profile: profile, gateway: gateway), preferences, key: key)
        defaults.set(data, forKey: key)
        for owner in disabled { watchMemoryOutbox.disable(key: owner) }
    }

    /// The active profile's Voice preferences as stored, for the
    /// preferences shared with other devices (#1089); nil when never set.
    var storedActiveVoicePreferencesData: Data? {
        defaults.data(forKey: voicePreferencesKey(profile: activeProfile))
    }

    /// Takes Voice preferences another device saved for this profile. Never
    /// during a call (the sync holds them back until it ends). The rest of
    /// Voice catches up as on a profile switch.
    func adoptSyncedVoicePreferences(_ preferences: VoiceProfilePreferences) {
        var preferences = preferences
        // Blobs merged across devices can carry several live engines on;
        // keep the one configuredLiveVoiceEngine reads, in its order.
        if preferences.geminiLiveEnabled { preferences.qwenLiveEnabled = false }
        if preferences.geminiLiveEnabled || preferences.qwenLiveEnabled { preferences.gptLiveEnabled = false }
        if preferences.geminiLiveEnabled || preferences.qwenLiveEnabled || preferences.gptLiveEnabled { preferences.grokLiveEnabled = false }
        if preferences.geminiLiveEnabled || preferences.qwenLiveEnabled || preferences.gptLiveEnabled || preferences.grokLiveEnabled { preferences.localLiveEnabled = false }
        objectWillChange.send()
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        voiceConversationController.setProfilePreferences(preferences)
        CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
        Task { await refreshVoiceCapabilities() }
    }

    /// A call or Voice conversation is open: synced preferences wait.
    var holdsSyncedVoicePreferences: Bool {
        showVoiceSheet || showQwenLiveSheet || showGeminiLiveSheet || showGPTLiveSheet || showGrokLiveSheet || showLocalLiveSheet
            || hasActiveVoiceSurface || voiceConversationController.hasLiveVoiceSession
    }

    private func installVoiceAssistantObserverIfNeeded() {
        guard voiceAssistantObserverID == nil else { return }
        voiceAssistantObserverID = addVoiceAssistantObserver { [weak self] event in
            self?.voiceConversationController.receiveAssistantEvent(event)
        }
    }

    /// Subscribes to the same authenticated socket events that establish turn
    /// state. Voice playback therefore never infers completion from visible
    /// transcript content or rendering cadence.
    @discardableResult
    func addVoiceAssistantObserver(_ observer: @escaping @MainActor (VoiceAssistantEvent) -> Void) -> UUID {
        let id = UUID()
        voiceAssistantObservers[id] = observer
        return id
    }

    func removeVoiceAssistantObserver(_ id: UUID) {
        voiceAssistantObservers.removeValue(forKey: id)
    }

    func notifyVoiceAssistant(_ event: VoiceAssistantEvent) {
        guard let heard = takeVoiceEventAfterCancel(event) else { return }
        voiceAssistantObservers.values.forEach { $0(heard) }
        followReplyAloud(heard)
    }
}

extension AppState {
    func consumeVoiceSheetAutoListen() -> Bool {
        guard voiceSheetShouldAutoListen else { return false }
        voiceSheetShouldAutoListen = false
        return true
    }

    /// The sheet's auto-listen. A sheet that appears while no Voice surface
    /// is presenting — Conduit opened in the background by an answered
    /// Hermes call (#558) — leaves the intent armed instead of spending it on
    /// a listen the capture gate would refuse; the `.active` scene edge
    /// starts it (`startDeferredVoiceSheetAutoListen`).
    func consumeVoiceSheetAutoListenIfPresenting() -> Bool {
        guard hasActiveVoiceSurface else { return false }
        return consumeVoiceSheetAutoListen()
    }

    /// Starts the auto-listen a sheet left armed because it appeared before
    /// Conduit was on screen. Every boundary that must not hot-start the
    /// microphone (Close, background suspension, a CallKit mute) disarms the
    /// intent first, and it is consumed on the main actor right before the
    /// listen, so a Close in between wins.
    func startDeferredVoiceSheetAutoListen() {
        // Early out only: the consume inside the task is the decision.
        guard showVoiceSheet, voiceSheetShouldAutoListen else { return }
        Task { [weak self] in
            guard let self, self.showVoiceSheet, self.consumeVoiceSheetAutoListenIfPresenting() else { return }
            await self.voiceConversationController.startListening()
        }
    }
}
