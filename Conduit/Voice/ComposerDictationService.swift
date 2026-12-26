//
//  ComposerDictationService.swift
//  Conduit
//
//  The composer's dictate button (issues #290, #335). A speech recognizer
//  turns what is said into text in the draft; nothing is sent. The engine
//  is the person's choice (Apple, Apple's new model, or Hermes), and each
//  is told the person's custom words, and its words come back with their
//  corrections made (DictationVocabulary). The microphone is taken through the
//  shared audio coordinator, so wake listening steps aside while it runs.
//

import AVFAudio
import Foundation
import os
import Speech
import UIKit

/// Single app-wide owner of `UIApplication.shared.isIdleTimerDisabled`
/// (#3900). Holds auto-lock off while either the main window's voice
/// conversation setting+sheet asks for it or any `ComposerDictationService`
/// (in the main window, a beside pane, a group room, the full editor, or a
/// standalone chat window) has its microphone open. Closing one window
/// never clears another window's hold.
@MainActor
final class ScreenAwakeCoordinator {
    static let shared = ScreenAwakeCoordinator()

    private let applyIdleTimerDisabled: (Bool) -> Void
    private var voiceSettingsEnabled = false
    private var voiceSheetShown = false
    private var liveSheetShown = false
    private var dictatingHolders: Set<UUID> = []

    /// Whether any composer dictation currently has its microphone open.
    var isDictating: Bool { !dictatingHolders.isEmpty }
    /// Whether auto-lock is currently held off for any reason.
    private(set) var holdsScreenAwake = false

    init(applyIdleTimerDisabled: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.applyIdleTimerDisabled = applyIdleTimerDisabled
    }

    func setVoiceConversation(enabled: Bool, voiceSheetShown: Bool, liveSheetShown: Bool) {
        self.voiceSettingsEnabled = enabled
        self.voiceSheetShown = voiceSheetShown
        self.liveSheetShown = liveSheetShown
        recompute()
    }

    func setDictating(_ capturing: Bool, for holder: UUID) {
        if capturing {
            dictatingHolders.insert(holder)
        } else {
            dictatingHolders.remove(holder)
        }
        recompute()
    }

    private func recompute() {
        let holds = VoiceScreenAwake.holdsScreenAwake(
            enabled: voiceSettingsEnabled,
            voiceSheetShown: voiceSheetShown,
            liveSheetShown: liveSheetShown,
            dictating: !dictatingHolders.isEmpty
        )
        guard holds != holdsScreenAwake else { return }
        holdsScreenAwake = holds
        applyIdleTimerDisabled(holds)
    }
}

@MainActor
final class ComposerDictationService: ObservableObject {
    @Published private(set) var isDictating = false
    /// Permission or the microphone is still coming up.
    @Published private(set) var isStarting = false
    /// The microphone is open. A dictation still settling its last words
    /// after the release is dictating but no longer capturing. The screen
    /// stays on while it is (#3900).
    @Published private(set) var isCapturing = false {
        didSet {
            guard isCapturing != oldValue else { return }
            screenAwake.setDictating(isCapturing, for: screenAwakeKey)
        }
    }
    /// Stopped, and the words are still on their way (a Hermes upload).
    /// A new dictation waits for them rather than dropping them.
    @Published private(set) var isTranscribing = false
    /// Stopped, and its usual settle has passed: Send's Stop may end it
    /// now, keeping the draft's words, rather than wait out a slow host.
    @Published private(set) var settleCanEnd = false

    /// How long a settle runs before Send's Stop may cut it short: longer
    /// than either Apple engine's whole settle (1.5 and 3 seconds), so only
    /// a slower one (Hermes) ever offers Done (#1315 review).
    nonisolated static let settleGrace: Duration = .milliseconds(3_500)

    /// The whole transcript of this dictation so far, each time it changes.
    /// Cleared when the dictation ends: the view that set it is captured.
    var onTranscript: ((String) -> Void)?
    /// Called once the dictation is over, with whether it produced text,
    /// then cleared.
    var onFinish: ((Bool) -> Void)?
    /// Called when the recognizer gave up mid-dictation, with a message
    /// for the person, just before `onFinish`.
    var onFailure: ((String) -> Void)?

    private let audioCoordinator: VoiceAudioSessionCoordinator
    /// Holds off auto-lock while the microphone is open (#3900).
    private let screenAwake: ScreenAwakeCoordinator
    private let screenAwakeKey = UUID()
    /// Where a Hermes dictation keeps its recording until its words land.
    private let clipInbox: DictationClipInbox
    private let audioSink = DictationAudioSink()
    private var engine: AVAudioEngine?
    private var lease: VoiceAudioLease?
    /// Interruption, media-reset and engine-configuration observers while
    /// the microphone is open.
    private var audioObservers: [NSObjectProtocol] = []
    private var recognizer: (any DictationRecognizer)?
    private var finishTask: Task<Void, Never>?
    /// Stops a dictation left running at `maximumDuration`.
    private var limitTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var producedText = false
    /// Bumped by `cancel()` so a reserved start that hasn't run, or is
    /// still awaiting permission, gives up.
    private var startToken: UInt64 = 0

    /// The longest dictation, as for a voice message: past this it stops
    /// by itself, as if tapped, and keeps its words (#1004). The Hermes
    /// engine keeps the whole recording for its upload, about 29 MB here,
    /// so one left running can't grow until iOS ends the app.
    static let maximumDuration: Duration = .seconds(VoiceMessageRecorder.maximumDuration)

    private let maximumDuration: Duration

    init(
        audioCoordinator: VoiceAudioSessionCoordinator? = nil,
        clipInbox: DictationClipInbox? = nil,
        screenAwake: ScreenAwakeCoordinator? = nil,
        maximumDuration: Duration = ComposerDictationService.maximumDuration
    ) {
        self.audioCoordinator = audioCoordinator ?? .shared
        self.clipInbox = clipInbox ?? .shared
        self.screenAwake = screenAwake ?? .shared
        self.maximumDuration = maximumDuration
    }

    deinit {
        // A composer torn down mid-dictation lets the screen sleep again.
        let screenAwake = screenAwake
        let key = screenAwakeKey
        Task { @MainActor in screenAwake.setDictating(false, for: key) }
    }

    /// Reserves a start, synchronously: a `cancel()` that lands before
    /// `start(token:)` runs still stops it. A dictation still settling its
    /// last words ends here, so its results never reach the new one; one
    /// still transcribing words the draft hasn't had (a Hermes upload)
    /// is waited for instead.
    /// Returns nil while one is starting, capturing or transcribing.
    func reserveStart() -> UInt64? {
        guard !isStarting, !isCapturing, !isTranscribing else { return nil }
        if isDictating { finish() }
        startToken &+= 1
        isStarting = true
        return startToken
    }

    /// Starts listening for the start `reserveStart()` returned, with the
    /// picked engine. `hermesGateway` makes the connected Hermes' gateway
    /// for the Hermes engine. Throws a message for the user when it can't.
    func start(
        token: UInt64,
        engine choice: DictationEngine = .current(),
        words: [String] = DictationVocabulary.hints(),
        hermesGateway: () -> HermesVoiceGateway? = { nil }
    ) async throws {
        guard startToken == token, !isDictating else { return }
        defer { if startToken == token { isStarting = false } }
        let recognizer: any DictationRecognizer
        do {
            recognizer = try await Self.makeRecognizer(choice, words: words, hermesGateway: hermesGateway, clips: clipInbox)
        } catch {
            // Cancelled (the composer went away) meanwhile: cancel()
            // already cleared the callbacks.
            guard startToken == token else { return }
            clearCallbacks()
            throw error
        }
        guard startToken == token else {
            recognizer.cancel()
            return
        }
        // A voice conversation already has the microphone (one the
        // composer hasn't re-rendered for yet).
        guard !audioCoordinator.hasCaptureOwner else {
            recognizer.cancel()
            clearCallbacks()
            throw DictationError.message(AppLocalization.string("The microphone is not available right now.", table: .voice))
        }
        generation &+= 1
        let generation = generation
        producedText = false
        let format: AVAudioFormat
        do {
            // Voice or a live call taking the microphone ends dictation.
            lease = try audioCoordinator.acquire(.conversationCapture) { [weak self] in
                self?.audioWasLost(generation: generation)
            }
            format = try startAudio()
            observeAudioLoss(generation: generation)
        } catch {
            recognizer.cancel()
            releaseAudio()
            clearCallbacks()
            throw DictationError.message(AppLocalization.string("The microphone is not available right now.", table: .voice))
        }
        do {
            try beginCaptureSession(recognizer: recognizer, format: format, generation: generation)
        } catch {
            recognizer.cancel()
            stopAudio()
            releaseAudio()
            clearCallbacks()
            throw error
        }
    }

    /// Starts a capture against an injected recognizer and audio format
    /// without opening hardware audio or requesting permissions. Internal
    /// for unit tests exercising the service's capture lifecycle.
    func startCapturingForTesting(recognizer: any DictationRecognizer, format: AVAudioFormat) throws {
        generation &+= 1
        producedText = false
        try beginCaptureSession(recognizer: recognizer, format: format, generation: generation)
    }

    private func beginCaptureSession(
        recognizer: any DictationRecognizer,
        format: AVAudioFormat,
        generation: UInt64
    ) throws {
        let input = try recognizer.begin(format: format) { [weak self] update in
            self?.receive(update, generation: generation)
        }
        self.recognizer = recognizer
        audioSink.replace(with: input)
        isCapturing = true
        isDictating = true
        limitTask = Task { @MainActor [weak self, maximumDuration] in
            try? await Task.sleep(for: maximumDuration)
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.stop()
        }
    }

    /// Permission, language and the model, before the microphone opens.
    /// Voice messages transcribe through here too, with their own engine
    /// choice (VoiceMessageEngine); they send their own recording, so only dictation passes `clips` to keep Hermes' one.
    static func makeRecognizer(
        _ choice: DictationEngine,
        words: [String],
        hermesGateway: () -> HermesVoiceGateway?,
        clips: DictationClipInbox? = nil
    ) async throws -> any DictationRecognizer {
        // Every engine's words come back with the person's corrections made (issue 4858).
        CorrectedDictationRecognizer(try await makeEngineRecognizer(choice, words: words, hermesGateway: hermesGateway, clips: clips))
    }

    private static func makeEngineRecognizer(
        _ choice: DictationEngine,
        words: [String],
        hermesGateway: () -> HermesVoiceGateway?,
        clips: DictationClipInbox?
    ) async throws -> any DictationRecognizer {
        switch choice {
        case .hermes:
            if AVAudioApplication.shared.recordPermission == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            guard AVAudioApplication.shared.recordPermission == .granted else {
                throw DictationError.message(AppLocalization.string("Dictation needs microphone access. You can allow it in Settings.", table: .voice))
            }
            guard let gateway = hermesGateway() else {
                throw DictationError.message(AppLocalization.string("Dictation with Hermes needs a connection to Hermes."))
            }
            return HermesDictationRecognizer(gateway: gateway, clips: clips)
        case .apple, .appleSpeechAnalyzer:
            guard await AppleSpeechWakeWordService.requestPermissions() else {
                throw DictationError.message(AppLocalization.string("Dictation needs microphone and speech recognition access. You can allow them in Settings.", table: .voice))
            }
            if choice == .appleSpeechAnalyzer, #available(iOS 26.0, *), SpeechTranscriber.isAvailable {
                return try await SpeechAnalyzerDictationRecognizer.make(words: words)
            }
            return try AppleSpeechDictationRecognizer(words: words)
        }
    }

    /// Tapped again: stop listening and let the recognizer settle its
    /// last words, briefly. The microphone is let go at once.
    func stop() {
        guard isCapturing else { return }
        limitTask?.cancel()
        limitTask = nil
        isCapturing = false
        stopAudio()
        releaseAudio()
        audioSink.replace(with: nil)
        recognizer?.endAudio()
        // Only while none of its words have reached the draft: live words
        // already there are kept like any engine's.
        isTranscribing = (recognizer?.holdsWordsWhileSettling ?? false) && !producedText
        let generation = generation
        let timeout = recognizer?.settleTimeout ?? .milliseconds(1_500)
        settleCanEnd = false
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            if timeout > Self.settleGrace {
                try? await Task.sleep(for: Self.settleGrace)
                guard !Task.isCancelled, self?.generation == generation else { return }
                self?.settleCanEnd = true
                try? await Task.sleep(for: timeout - Self.settleGrace)
            } else {
                try? await Task.sleep(for: timeout)
            }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            // Its words never came: say so rather than end in silence.
            if self.isTranscribing {
                self.onFailure?(AppLocalization.string("Hermes didn't answer in time. Check that your Hermes server is running, then try again."))
            }
            self.finish()
        }
    }

    /// The person typed or replaced the draft: a dictation ends there,
    /// keeping its words, unless it is still transcribing words that never
    /// reached the draft. Those keep coming and land at the draft's end.
    func yieldToTyping() {
        guard !isTranscribing else { return }
        if isDictating || isStarting { cancel() }
    }

    /// Ends it now (the composer went away or was disabled), including a
    /// start still waiting on permission.
    func cancel() {
        startToken &+= 1
        isStarting = false
        if isDictating {
            finish()
        } else {
            clearCallbacks()
        }
    }

    /// The microphone went away underneath dictation: a call, Siri, a route
    /// change, a media-services reset, or a voice conversation taking it.
    /// Ends it with the words so far.
    private func audioWasLost(generation: UInt64) {
        guard isDictating, generation == self.generation else { return }
        finish()
    }

    private func observeAudioLoss(generation: UInt64) {
        let center = NotificationCenter.default
        let lost: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in self?.audioWasLost(generation: generation) }
        }
        audioObservers = [
            center.addObserver(forName: .audioSessionInterruption, object: nil, queue: nil) { note in
                if AudioSessionInterruption(note) == .began { lost(note) }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil, using: lost),
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: lost),
        ]
    }

    private func receive(_ update: DictationUpdate, generation: UInt64) {
        guard isDictating, generation == self.generation else { return }
        switch update {
        case .text(let text, let isFinal):
            if !text.isEmpty {
                producedText = true
                onTranscript?(text)
                // Its words are in the draft now: from here it settles like
                // any engine's, and typing or Done can end it (#1315).
                isTranscribing = false
            }
            // A final result after the stop ends it; one while still
            // listening (a recognizer error) does too.
            if isFinal { finish() }
        case .failed(let message):
            onFailure?(message)
            finish()
        case .cutShort:
            finish()
        }
    }

    private func finish() {
        generation &+= 1
        finishTask?.cancel()
        finishTask = nil
        limitTask?.cancel()
        limitTask = nil
        recognizer?.cancel()
        recognizer = nil
        audioSink.replace(with: nil)
        stopAudio()
        releaseAudio()
        isCapturing = false
        isTranscribing = false
        settleCanEnd = false
        isDictating = false
        let onFinish = onFinish
        clearCallbacks()
        onFinish?(producedText)
    }

    /// What Send's Stop shows now (#1309).
    var slotFace: ComposerDictation.SlotFace {
        ComposerDictation.slotFace(
            isCapturing: isCapturing,
            isStarting: isStarting,
            isTranscribing: isTranscribing,
            settleCanEnd: settleCanEnd
        )
    }

    /// A tap on Send's Stop, or Return in its place.
    func tapSlot() {
        switch ComposerDictation.slotTap(slotFace) {
        case .stop: stop()
        case .cancelStart: cancel()
        case .start, .nothing: break
        }
    }

    private func clearCallbacks() {
        onTranscript = nil
        onFinish = nil
        onFailure = nil
    }

    /// Opens the microphone and returns the format its buffers come in.
    private func startAudio() throws -> AVAudioFormat {
        var format: AVAudioFormat?
        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { stopAudio() },
            reassert: { try audioCoordinator.reassert() },
            start: { format = try startAudioAttempt() }
        )
        guard let format else { throw VoiceAudioInputFormatUnavailable() }
        return format
    }

    private func startAudioAttempt() throws -> AVAudioFormat {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardwareFormat = input.inputFormat(forBus: 0)
        let nodeOutputFormat = input.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0,
              nodeOutputFormat.sampleRate > 0, nodeOutputFormat.channelCount > 0 else {
            throw VoiceAudioInputFormatUnavailable()
        }
        let tapFormat = VoiceAudioEngineRecovery.tapFormat(
            nodeOutput: nodeOutputFormat,
            hardware: hardwareFormat
        )
        let sink = audioSink
        input.installTap(onBus: 0, bufferSize: 1_024, format: tapFormat) { buffer, _ in
            sink.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        return tapFormat ?? nodeOutputFormat
    }

    private func stopAudio() {
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        audioObservers = []
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private func releaseAudio() {
        if let lease {
            self.lease = nil
            audioCoordinator.release(lease)
        }
    }

    enum DictationError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }
}

/// Where dictated text goes in the draft: after what was there when
/// dictation began, replacing only what this dictation wrote.
enum ComposerDictation {
    /// What a tap on the composer's dictate button does (#335).
    enum Tap: Equatable {
        case start
        /// Listening: stop, keeping the words.
        case stop
        /// Still coming up (permission, microphone): call it off. Send's
        /// Stop also uses it to end a settle, keeping the draft's words.
        case cancelStart
        case nothing
    }

    static func tap(isCapturing: Bool, isStarting: Bool, canDictate: Bool, isTranscribing: Bool = false) -> Tap {
        if isCapturing { return .stop }
        if isStarting { return .cancelStart }
        // Its words are on their way; a new dictation waits for them.
        if isTranscribing { return .nothing }
        return canDictate ? .start : .nothing
    }

    /// While a dictation runs, from the tap that starts it until its last
    /// words are in, Send's slot holds a Stop instead (#1309): the words
    /// are looked over before anything goes.
    static func holdsSendSlot(isDictating: Bool, isStarting: Bool) -> Bool {
        isDictating || isStarting
    }

    /// What that Stop shows.
    enum SlotFace: Equatable {
        /// Listening: stop, keeping the words.
        case stop
        /// Still coming up: call it off.
        case cancelStart
        /// Stopped, with words in the draft, past the usual settle and the
        /// last ones still coming: done ends it there, so a slow host never
        /// holds Send back.
        case finishing
        /// Stopped, and its last words are on their way: within the usual
        /// settle, or none of its words have reached the draft yet (a
        /// Hermes upload). Wait, or they're lost.
        case transcribing
    }

    static func slotFace(isCapturing: Bool, isStarting: Bool, isTranscribing: Bool, settleCanEnd: Bool) -> SlotFace {
        if isCapturing { return .stop }
        if isStarting { return .cancelStart }
        return isTranscribing || !settleCanEnd ? .transcribing : .finishing
    }

    /// What a tap on that Stop, or Return in its place, does: it never
    /// starts a dictation. Calling off (cancel) ends it at once, keeping
    /// whatever words the draft has.
    static func slotTap(_ face: SlotFace) -> Tap {
        switch face {
        case .stop: return .stop
        case .cancelStart, .finishing: return .cancelStart
        case .transcribing: return .nothing
        }
    }

    /// Whether a change the full editor reported counts as typing: any
    /// change but the draft dictation itself last wrote, programmatic
    /// replacements included (dictation would write over those too).
    static func isTyping(_ text: String, dictationWrote dictated: String?) -> Bool {
        text != dictated
    }

    /// Whether the draft is still what dictation last wrote, or what it
    /// began from before its first words. Anything else changed since, and
    /// a new result must not write over it.
    static func draftIsAsDictationLeftIt(_ text: String, prefix: String, lastWrite: String?) -> Bool {
        text == (lastWrite ?? prefix)
    }

    static func draft(before prefix: String, dictated: String) -> String {
        let dictated = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dictated.isEmpty else { return prefix }
        guard let last = prefix.last else { return dictated }
        return last.isWhitespace ? prefix + dictated : prefix + " " + dictated
    }
}

/// The whole of one dictation. After a pause the recognizer can start its
/// next utterance from empty, so each result is either the current
/// utterance growing or a new one; the finished ones are kept (#333).
struct DictationTranscript: Equatable {
    /// Utterances the recognizer has moved past.
    private(set) var committed = ""
    /// The utterance still being recognized.
    private(set) var current = ""
    /// The last result closed its utterance.
    private var atBoundary = false

    var text: String { Self.join(committed, current) }

    mutating func receive(_ result: String, endsUtterance: Bool) {
        defer { atBoundary = endsUtterance }
        // A result that repeats the kept utterances, rather than growing the
        // current one, is the whole text again (some final results are).
        let words = Self.words(result)
        if !committed.isEmpty, !words.starts(with: Self.words(current)),
           words.starts(with: Self.words(committed)) {
            committed = ""
            current = result
            return
        }
        if Self.startsOver(from: current, to: result, afterBoundary: atBoundary) {
            committed = Self.join(committed, current)
        }
        current = result
    }

    /// Whether `next` begins a new utterance rather than revising `previous`.
    /// A continuation repeats more than half of what came before. After the
    /// recognizer marked a boundary, a result that doesn't, or is shorter, is new
    /// (continuing past a boundary only grows). Without that mark
    /// only a much shorter result that also changes the first word is: a
    /// revision can rewrite words, but rarely discards most of them.
    static func startsOver(from previous: String, to next: String, afterBoundary: Bool) -> Bool {
        let before = words(previous)
        guard !before.isEmpty else { return false }
        let after = words(next)
        let shared = zip(before, after).prefix(while: { $0.0 == $0.1 }).count
        if shared == before.count { return false }
        if afterBoundary { return after.count < before.count || shared * 2 <= before.count }
        guard before.count >= 3, after.count * 2 <= before.count else { return false }
        return shared == 0
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
    }

    static func join(_ first: String, _ second: String) -> String {
        let first = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let second = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if first.isEmpty { return second }
        if second.isEmpty { return first }
        return first + " " + second
    }
}

/// Hands microphone buffers from the render thread to the current
/// recognizer's input.
private final class DictationAudioSink: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(any DictationAudioInput)?>(uncheckedState: nil)

    func replace(with newInput: (any DictationAudioInput)?) {
        state.withLockUnchecked { input in
            input?.end()
            input = newInput
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        state.withLockUnchecked { input in
            input?.append(buffer)
        }
    }
}
