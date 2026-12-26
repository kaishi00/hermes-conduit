//
//  VoiceMessageRecorder.swift
//  Conduit
//
//  Voice messages from a chat's composer: record, preview or throw away,
//  then send the audio with what was said. The recording is an AAC file
//  the chat keeps and plays; the words come from the voice message engine
//  the person picked (dictation's unless they chose another: Apple on the
//  phone by default, or Hermes), recognized while they speak, so the agent reads the message rather than guessing
//  at a file it can't hear. A recognizer that gives up (permission, a
//  dropped connection, a time limit) never stops the recording: the
//  message goes with the words so far, or none.
//
//  A recording held on the composer's mic can be locked (slide up), so
//  it goes on hands-free once the finger lifts, and a locked one can be
//  paused: capture stops (the microphone with it) and resumes into the
//  same file, so the message's length and words are only what was said.
//
//  The audio is written into KeptVoiceMessageStore's folder, and a stopped
//  recording is described there until it is sent or thrown away, so
//  Conduit being stopped before it went doesn't lose it: its chat offers
//  it again, ready to send (issue 4223).
//

import AVFAudio
import Foundation
import os

@MainActor
final class VoiceMessageRecorder: ObservableObject {
    /// One recorder for the app: the composer's mic starts it and the
    /// composer shows it.
    static let shared: VoiceMessageRecorder = {
        #if DEBUG
        // The voice message UI-test fixture records a generated tone, so no
        // voice is ever captured (VoiceMessageUITestFixture).
        if VoiceMessageUITestFixture.isEnabled { return VoiceMessageUITestFixture.makeRecorder() }
        #endif
        return VoiceMessageRecorder()
    }()

    enum Phase: Equatable {
        case idle
        /// Permission or the microphone is still coming up.
        case starting
        case recording
        /// Capture stopped for now (a locked recording's Pause); resumes
        /// into the same message.
        case paused
        /// Stopped; the last words are on their way.
        case finishing
        /// Ready to preview and send.
        case recorded
    }

    struct Recording: Equatable {
        let url: URL
        let duration: TimeInterval
        let transcript: String
        /// False when the recognizer stopped before the recording did, or
        /// never settled its last words (Conduit closing on them, too):
        /// `transcript` is only the words so far.
        var transcriptIsComplete = true
    }

    /// The longest message: past this the recording stops by itself.
    static let maximumDuration: TimeInterval = 15 * 60
    /// Shorter than this is a slip of the finger, not a message.
    static let minimumDuration: TimeInterval = 0.5
    /// Level bars kept for the recording bar's waveform.
    static let levelCount = 32

    /// What changes many times a second while recording, published apart
    /// so only the recording bar redraws for it, not the whole composer.
    @MainActor
    final class Meter: ObservableObject {
        /// The time recorded so far, pauses left out.
        @Published fileprivate(set) var elapsed: TimeInterval = 0
        /// Recent loudness, 0...1, oldest first.
        @Published fileprivate(set) var levels: [Float] = []
        /// The words so far.
        @Published fileprivate(set) var transcript = ""
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var recording: Recording?
    let meter = Meter()
    /// A send is on its way: Send waits for it.
    @Published var isSending = false
    /// Recording while the composer's mic is held: letting go sends.
    @Published var isHeld = false
    /// A held recording slid up to lock: it goes on hands-free, letting go
    /// sends nothing, and the bar offers Send, Pause/Resume and Cancel.
    @Published private(set) var isLocked = false
    /// The take whose send was asked for (a held release, or a locked
    /// Send) while it stops and its last words settle: a second ask for it
    /// is turned away, so a message goes once.
    @Published private(set) var sendRequestedTake: UInt64?
    /// Why the last start failed, for the composer to say.
    @Published var errorMessage: String?
    /// The chat the message is for. Unsent, it is dropped if another
    /// opens; once Send is tapped it still goes there.
    private(set) var sessionID: String?

    private let audioCoordinator: VoiceAudioSessionCoordinator
    private let makeSource: @MainActor (VoiceAudioSessionCoordinator) -> any VoiceMessageAudioSource
    private let authorize: @MainActor () async -> Bool
    private let makeRecognizer: @MainActor (DictationEngine, [String], () -> HermesVoiceGateway?) async throws -> any DictationRecognizer
    private let now: () -> Date
    private let sink = VoiceMessageAudioSink()
    private var source: (any VoiceMessageAudioSource)?
    private var lease: VoiceAudioLease?
    private var audioObservers: [NSObjectProtocol] = []
    private var recognizer: (any DictationRecognizer)?
    private var writer: VoiceMessageFileWriter?
    /// The stopped file while its last words settle, before `recording`.
    private var pendingURL: URL?
    /// Recorded time before the current stretch (the pauses left out).
    private var recordedBefore: TimeInterval = 0
    /// When the current stretch of recording began; nil while paused.
    private var stretchStartedAt: Date?
    private var ticker: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    /// The recognizer settled its words after the recording stopped, so
    /// they cover all of it.
    private var heardItAll = false
    private var generation: UInt64 = 0
    private let keptStore: KeptVoiceMessageStore
    /// The chat the recording is kept for, by its durable id.
    private var keptKey: ComposerDraftKey?
    /// Files of messages handed off to their chat (`handOff`), whose
    /// sends are still under way: never offered again meanwhile.
    private var handedOff: Set<String> = []

    /// `source` makes each recording's audio source (the microphone
    /// unless a test gives its own); `authorize` asks for the microphone,
    /// for a source that uses it; `makeRecognizer` makes the words'
    /// recognizer for the chosen engine.
    init(
        audioCoordinator: VoiceAudioSessionCoordinator? = nil,
        source: (@MainActor (VoiceAudioSessionCoordinator) -> any VoiceMessageAudioSource)? = nil,
        authorize: (@MainActor () async -> Bool)? = nil,
        makeRecognizer: (@MainActor (DictationEngine, [String], () -> HermesVoiceGateway?) async throws -> any DictationRecognizer)? = nil,
        now: @escaping () -> Date = Date.init,
        keptStore: KeptVoiceMessageStore = .shared
    ) {
        self.keptStore = keptStore
        self.audioCoordinator = audioCoordinator ?? .shared
        self.makeSource = source ?? { coordinator in
            MicrophoneVoiceMessageSource(reassert: { try coordinator.reassert() })
        }
        self.authorize = authorize ?? {
            if AVAudioApplication.shared.recordPermission == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            return AVAudioApplication.shared.recordPermission == .granted
        }
        self.makeRecognizer = makeRecognizer ?? { choice, words, hermesGateway in
            try await ComposerDictationService.makeRecognizer(choice, words: words, hermesGateway: hermesGateway)
        }
        self.now = now
    }

    var isActive: Bool { phase != .idle }

    /// Which recording this is: every start and every cancel make a new
    /// one, so work begun for one never acts on another.
    var take: UInt64 { generation }

    /// A send was asked for this recording and is still under way.
    var isSendRequested: Bool { sendRequestedTake == generation && phase != .idle }

    /// Starts recording for the chat `sessionID`, kept for `keptAs` (its
    /// durable draft key) once it stops. `hermesGateway` makes the
    /// connected Hermes' gateway, for the Hermes engine.
    func start(
        sessionID: String?,
        keptAs: ComposerDraftKey? = nil,
        engine choice: DictationEngine = VoiceMessageEngine.current(),
        words: [String] = DictationVocabulary.hints(),
        hermesGateway: () -> HermesVoiceGateway? = { nil }
    ) async {
        guard phase == .idle else { return }
        generation &+= 1
        let generation = generation
        phase = .starting
        errorMessage = nil
        self.sessionID = sessionID
        keptKey = keptAs
        meter.transcript = ""
        meter.levels = []
        meter.elapsed = 0
        recording = nil

        let source = makeSource(audioCoordinator)
        if source.usesMicrophone {
            let granted = await authorize()
            guard self.generation == generation else { return }
            guard granted else {
                fail(AppLocalization.string("Voice messages need microphone access. You can allow it in Settings.", table: .voice))
                return
            }
        }
        // Words are a bonus: without a recognizer the audio still goes.
        let recognizer = try? await makeRecognizer(choice, words, hermesGateway)
        guard self.generation == generation else {
            recognizer?.cancel()
            return
        }
        guard !audioCoordinator.hasCaptureOwner else {
            recognizer?.cancel()
            fail(AppLocalization.string("The microphone is not available right now.", table: .voice))
            return
        }
        let url: URL
        let format: AVAudioFormat
        let writer: VoiceMessageFileWriter
        do {
            if source.usesMicrophone {
                lease = try audioCoordinator.acquire(.conversationCapture) { [weak self] in
                    self?.audioWasLost(generation: generation)
                }
            }
            self.source = source
            let sink = sink
            format = try source.start { buffer in sink.append(buffer) }
            url = Self.newFileURL(in: keptStore.prepareDirectory())
            writer = try VoiceMessageFileWriter(url: url, format: format)
            observeAudioLoss(generation: generation)
        } catch {
            recognizer?.cancel()
            stopAudio()
            releaseAudio()
            fail(AppLocalization.string("The microphone is not available right now.", table: .voice))
            return
        }
        var recognizerInput: (any DictationAudioInput)?
        if let recognizer {
            recognizerInput = try? recognizer.begin(format: format) { [weak self] update in
                self?.receive(update, generation: generation)
            }
            if recognizerInput != nil { self.recognizer = recognizer } else { recognizer.cancel() }
        }
        self.writer = writer
        sink.start(writer: writer, recognizer: recognizerInput)
        recordedBefore = 0
        stretchStartedAt = now()
        phase = .recording
        tick(generation: generation)
    }

    /// The time recorded so far, pauses left out.
    private func recordedDuration() -> TimeInterval {
        recordedBefore + (stretchStartedAt.map { max(0, now().timeIntervalSince($0)) } ?? 0)
    }

    /// The held recording goes on hands-free: letting go of the button no
    /// longer sends it. Returns whether it locked.
    @discardableResult
    func lock() -> Bool {
        guard isHeld, phase == .starting || phase == .recording else { return false }
        isHeld = false
        isLocked = true
        return true
    }

    /// Stops capturing (the microphone goes off) until `resume`. The time
    /// and the words stop where they are.
    func pause() {
        guard phase == .recording, !isSendRequested else { return }
        recordedBefore = recordedDuration()
        stretchStartedAt = nil
        meter.elapsed = recordedBefore
        ticker?.cancel()
        ticker = nil
        // A buffer already on its way from the audio thread is dropped too.
        sink.setPaused(true)
        source?.pause()
        phase = .paused
    }

    /// Captures again into the same message. When the microphone can't
    /// come back, what was recorded is kept, ready to send, as when it goes
    /// away mid-recording.
    func resume() {
        guard phase == .paused, !isSendRequested else { return }
        do {
            try source?.resume()
        } catch {
            stopSoon(take: generation)
            return
        }
        sink.setPaused(false)
        stretchStartedAt = now()
        phase = .recording
        tick(generation: generation)
    }

    /// Stops recording and waits briefly for the last words, then the
    /// message is ready to preview and send. Returns it, or nil when it was
    /// too short (and is thrown away).
    @discardableResult
    func stop() async -> Recording? {
        guard phase == .recording || phase == .paused else { return recording }
        let generation = generation
        let duration = recordedDuration()
        recordedBefore = duration
        stretchStartedAt = nil
        heardItAll = false
        phase = .finishing
        meter.elapsed = duration
        ticker?.cancel()
        ticker = nil
        let writeFailed = sink.stop()
        stopAudio()
        releaseAudio()
        writer?.close()
        guard let url = writer?.url else {
            reset()
            return nil
        }
        writer = nil
        guard !writeFailed else {
            // A gap in the file: not something to send.
            recognizer?.cancel()
            recognizer = nil
            try? FileManager.default.removeItem(at: url)
            fail(AppLocalization.string("Couldn't save the voice message.", table: .voice))
            return nil
        }
        // Until the preview takes it, so a cancel while the last words
        // settle still removes the file.
        pendingURL = url
        guard duration >= Self.minimumDuration else {
            recognizer?.cancel()
            recognizer = nil
            try? FileManager.default.removeItem(at: url)
            reset()
            return nil
        }
        // On disk with what was said so far before the last words are
        // waited on: Conduit stopping now still leaves it to send.
        keep(url, duration: duration, transcript: meter.transcript, settled: false)
        if let recognizer {
            recognizer.endAudio()
            let timeout = recognizer.settleTimeout
            // Its final words, or what it had when time ran out.
            settling = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, !Task.isCancelled, self.generation == generation else { return }
                self.recognizerDone()
            }
            await settling?.value
            settling = nil
        }
        guard self.generation == generation else { return nil }
        let recording = Recording(
            url: url,
            duration: duration,
            transcript: meter.transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            transcriptIsComplete: heardItAll
        )
        self.recording = recording
        pendingURL = nil
        keep(url, duration: duration, transcript: recording.transcript, settled: heardItAll)
        phase = .recorded
        // Stopped with no send on its way (the length cap, the microphone
        // gone): the preview takes over from the locked controls.
        if sendRequestedTake != generation { isLocked = false }
        return recording
    }

    /// Asks to send the recording `take`: false when it is no longer the
    /// recording, is already being sent, or has nothing to send.
    func requestSend(take: UInt64) -> Bool {
        guard take == generation, phase != .idle, sendRequestedTake != take, !isSending else { return false }
        sendRequestedTake = take
        return true
    }

    /// The send asked for `take` is over: sent (and gone), or not, when a
    /// recording left behind shows its preview and why.
    func endSendRequest(take: UInt64) {
        guard sendRequestedTake == take else { return }
        sendRequestedTake = nil
        if take == generation, phase == .recorded { isLocked = false }
    }

    /// The chat the recording is kept for, by its dashboard, profile and
    /// durable id (nil: kept for no chat).
    var keptFor: ComposerDraftKey? { keptKey }

    /// Where this recorder keeps its messages until they are sent.
    var keptMessageStore: KeptVoiceMessageStore { keptStore }

    /// Throws the message away, recorded or not.
    func cancel() {
        let url = recording?.url ?? writer?.url ?? pendingURL
        endTake()
        if let url { keptStore.remove(audioAt: url) }
    }

    /// Its chat was left with the message unsent: thrown away, unless a
    /// send of it had started (it may be in the chat), when it stays kept
    /// and comes back in its chat, saying so.
    func leaveChat() {
        if let recording, keptStore.message(for: recording.url)?.sendStarted == true {
            endTake()
        } else {
            cancel()
        }
    }

    /// The recorded message goes on to its chat without the recorder: Send
    /// was tapped, and another chat opened before it went. The recorder is
    /// free for the next message; the file stays kept for its chat until
    /// `endHandOff`, and isn't offered again meanwhile. Nil when nothing
    /// recorded is on the recorder.
    func handOff() -> Recording? {
        guard phase == .recorded, let recording else { return nil }
        handedOff.insert(recording.url.lastPathComponent)
        endTake()
        return recording
    }

    /// A handed-off message's send ended: sent, its file goes; not sent,
    /// it stays kept, to come back in its chat.
    func endHandOff(_ recording: Recording, sent: Bool) {
        handedOff.remove(recording.url.lastPathComponent)
        if sent { keptStore.remove(audioAt: recording.url) }
    }

    /// Whether the kept file `fileName` is a handed-off message on its way.
    func isHandedOff(_ fileName: String) -> Bool { handedOff.contains(fileName) }

    /// A handed-off message's send is being handed to its chat: its kept
    /// copy says it may be there if Conduit stops before the send ends.
    func noteSendStarted(of recording: Recording) {
        guard var kept = keptStore.message(for: recording.url), !kept.sendStarted else { return }
        kept.sendStarted = true
        keptStore.save(kept)
    }

    /// Ends the take, recorded or not, leaving its file. A send of it
    /// still under way no longer holds the recorder (its own `isSending`
    /// clear checks the take).
    private func endTake() {
        generation &+= 1
        isSending = false
        ticker?.cancel()
        ticker = nil
        settling?.cancel()
        settling = nil
        sink.stop()
        stopAudio()
        releaseAudio()
        writer?.close()
        writer = nil
        recognizer?.cancel()
        recognizer = nil
        errorMessage = nil
        reset()
    }

    /// The message went out (its file was staged as an attachment): back
    /// to idle, and the recording's own copy is removed.
    func finishSending() {
        cancel()
    }

    private func reset() {
        phase = .idle
        isHeld = false
        isLocked = false
        sendRequestedTake = nil
        meter.elapsed = 0
        meter.levels = []
        meter.transcript = ""
        recording = nil
        pendingURL = nil
        recordedBefore = 0
        stretchStartedAt = nil
        sessionID = nil
        keptKey = nil
    }

    // MARK: Kept until sent

    /// The file a recording under way is writing, which pruning leaves alone.
    var fileBeingRecorded: URL? { writer?.url ?? pendingURL }

    private func keep(_ url: URL, duration: TimeInterval, transcript: String, settled: Bool) {
        guard let key = keptKey else { return }
        keptStore.save(KeptVoiceMessage(
            fileName: url.lastPathComponent,
            dashboard: key.dashboard,
            profile: key.profile,
            sessionID: key.sessionID,
            duration: duration,
            transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            wordsSettled: settled,
            sendStarted: false,
            recordedAt: now(),
            heardItAll: settled
        ))
    }

    /// Throws away a message kept for `dashboard` (nil: a server not yet
    /// saved), at its sign-out or a move away from it: it belongs to the
    /// signed-out user. A recording kept for no chat stays.
    func forgetKept(ofDashboard dashboard: UUID?) {
        guard let keptKey, keptKey.dashboard == dashboard else { return }
        cancel()
    }

    /// The send of the recording on preview has been handed to the chat:
    /// an earlier note (a restored message's) goes, and the kept copy says
    /// the message may be in the chat if Conduit stops before it is sent
    /// or thrown away.
    func noteSendStarted() {
        errorMessage = nil
        if let recording { noteSendStarted(of: recording) }
    }

    /// Offers a kept message again, ready to preview and send, in the chat
    /// `sessionID` (its runtime id now). Only while nothing else records.
    @discardableResult
    func restore(_ kept: KeptVoiceMessage, sessionID: String?) -> Bool {
        guard phase == .idle else { return false }
        let url = keptStore.audioURL(kept.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            keptStore.remove(audioAt: url)
            return false
        }
        generation &+= 1
        self.sessionID = sessionID
        keptKey = ComposerDraftKey(dashboard: kept.dashboard, profile: kept.profile, sessionID: kept.sessionID)
        isHeld = false
        isLocked = false
        sendRequestedTake = nil
        meter.elapsed = kept.duration
        meter.levels = []
        meter.transcript = kept.transcript
        recordedBefore = kept.duration
        recording = Recording(url: url, duration: kept.duration, transcript: kept.transcript, transcriptIsComplete: kept.heardItAll == true)
        phase = .recorded
        // Kept after a relaunch or after a send that failed while Conduit
        // ran: the note fits both.
        errorMessage = kept.sendStarted
            ? Self.mayAlreadyBeInTheChatNote
            : AppLocalization.string("This voice message wasn't sent.", table: .voice)
        return true
    }

    /// A kept message whose send started: it may have landed.
    nonisolated static var mayAlreadyBeInTheChatNote: String {
        AppLocalization.string("This voice message may already be in the chat: Conduit couldn't confirm it went. Check before you send it again.", table: .voice)
    }

    private func fail(_ message: String) {
        reset()
        errorMessage = message
    }

    private func receive(_ update: DictationUpdate, generation: UInt64) {
        guard generation == self.generation, recognizer != nil else { return }
        switch update {
        case .text(let text, let isFinal):
            if !text.isEmpty { meter.transcript = text }
            // Settled (after the stop, or a recognizer's own time limit):
            // the words so far are what the message carries.
            if isFinal {
                heardItAll = phase == .finishing
                recognizerDone()
            }
        case .failed, .cutShort:
            // Recording goes on; the words so far stay.
            recognizerDone()
        }
    }

    /// The recognizer has nothing more to say.
    private func recognizerDone() {
        recognizer?.cancel()
        recognizer = nil
        sink.dropRecognizer()
        settling?.cancel()
    }

    /// The microphone went away (a phone call, Siri, a route change),
    /// recording or paused: keep what was recorded, ready to send.
    private func audioWasLost(generation: UInt64) {
        guard generation == self.generation, phase == .recording || phase == .paused else { return }
        stopSoon(take: generation)
    }

    /// Stops the recording `take` from a task: a Cancel and a new start
    /// before it runs leave the new recording alone.
    private func stopSoon(take: UInt64) {
        Task { [weak self] in
            guard let self, self.generation == take else { return }
            await self.stop()
        }
    }

    private func tick(generation: UInt64) {
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, !Task.isCancelled, self.generation == generation,
                      self.phase == .recording else { return }
                let elapsed = self.recordedDuration()
                self.meter.elapsed = elapsed
                var levels = self.meter.levels
                levels.append(self.sink.takePeakLevel())
                if levels.count > Self.levelCount { levels.removeFirst(levels.count - Self.levelCount) }
                self.meter.levels = levels
                if elapsed >= Self.maximumDuration {
                    self.stopSoon(take: generation)
                    return
                }
            }
        }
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
        ]
        // Only its own engine's changes: with no engine, an observer for
        // any object would hear every engine in the app.
        if let engine = source?.engine {
            audioObservers.append(
                center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: lost)
            )
        }
    }

    private func stopAudio() {
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        audioObservers = []
        source?.stop()
        source = nil
    }

    private func releaseAudio() {
        if let lease {
            self.lease = nil
            audioCoordinator.release(lease)
        }
    }

    /// A new recording's file in `directory`, named for `date`; never a
    /// kept message's.
    nonisolated static func newFileURL(in directory: URL, at date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = "\(VoiceMessage.filePrefix)\(formatter.string(from: date))"
        // A kept message may already have this second's name (two in one
        // second, or the clock set back): never write over it.
        var url = directory.appendingPathComponent("\(stamp).m4a")
        var copy = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(stamp)-\(copy).m4a")
            copy += 1
        }
        return url
    }
}

/// The microphone's buffers, from the audio thread: into the file, to the
/// recognizer while it listens, and the loudest sample for the waveform.
private final class VoiceMessageAudioSink: @unchecked Sendable {
    private struct State {
        var writer: VoiceMessageFileWriter?
        var recognizer: (any DictationAudioInput)?
        var peak: Float = 0
        var writeFailed = false
        /// Paused: buffers still arriving are dropped.
        var isPaused = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    func start(writer: VoiceMessageFileWriter, recognizer: (any DictationAudioInput)?) {
        state.withLockUnchecked { state in
            state.writer = writer
            state.recognizer = recognizer
            state.peak = 0
            state.writeFailed = false
            state.isPaused = false
        }
    }

    /// While paused, nothing reaches the file, the recognizer or the
    /// waveform: a buffer the audio thread had already taken is dropped.
    func setPaused(_ paused: Bool) {
        state.withLockUnchecked { state in
            state.isPaused = paused
            state.peak = 0
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let level = Self.peak(of: buffer)
        state.withLockUnchecked { state in
            guard !state.isPaused else { return }
            if state.writer?.write(buffer) == false { state.writeFailed = true }
            state.recognizer?.append(buffer)
            state.peak = max(state.peak, level)
        }
    }

    /// The loudest level since the last call, 0...1.
    func takePeakLevel() -> Float {
        state.withLockUnchecked { state in
            defer { state.peak = 0 }
            return state.peak
        }
    }

    /// The recognizer is done; the file keeps recording.
    func dropRecognizer() {
        state.withLockUnchecked { state in
            state.recognizer?.end()
            state.recognizer = nil
        }
    }

    /// Returns whether any buffer failed to reach the file.
    @discardableResult
    func stop() -> Bool {
        state.withLockUnchecked { state in
            state.recognizer?.end()
            state.recognizer = nil
            state.writer = nil
            state.peak = 0
            state.isPaused = false
            return state.writeFailed
        }
    }

    /// A buffer's peak, scaled so speech fills most of the bar.
    private static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var peak: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            peak = max(peak, abs(channel[index]))
        }
        // Speech peaks well under full scale; a square root lifts it.
        return min(1, sqrt(peak) * 1.2)
    }
}

/// An AAC file written from the microphone's buffers.
final class VoiceMessageFileWriter: @unchecked Sendable {
    let url: URL
    private let file = OSAllocatedUnfairLock<AVAudioFile?>(uncheckedState: nil)

    init(url: URL, format: AVAudioFormat) throws {
        self.url = url
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: 48_000 * Int(format.channelCount),
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        self.file.withLockUnchecked { $0 = file }
    }

    /// False when the buffer couldn't be written.
    func write(_ buffer: AVAudioPCMBuffer) -> Bool {
        file.withLockUnchecked { file in
            guard let file else { return true }
            do {
                try file.write(from: buffer)
                return true
            } catch {
                return false
            }
        }
    }

    /// Finishes the file: AVAudioFile writes its header when released.
    func close() {
        file.withLockUnchecked { $0 = nil }
    }
}

/// How a voice message reads in its prompt, and back in the bubble. The
/// first line tells the agent what it has (in English, like Hermes' own
/// attachment notes); the transcript follows.
enum VoiceMessage {
    static let filePrefix = "voice-message-"

    /// The prompt text sent with the audio file.
    /// `complete` false: the words are only those that came back before the
    /// recognizer failed or Conduit closed (a kept message, issue 4223), and
    /// the prompt says so.
    static func promptText(duration: TimeInterval, transcript: String, complete: Bool = true) -> String {
        let length = durationLabel(duration)
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            return "[Voice message, \(length). No transcript: listen to the attached audio file if you can.]"
        }
        guard complete else {
            return "[Voice message, \(length). Partial transcript, the rest is in the attached audio file:]\n\(words)"
        }
        return "[Voice message, \(length). Transcript:]\n\(words)"
    }

    /// What a voice message's bubble says until Hermes has written its
    /// words (VoiceMessageArrival).
    static func unwrittenText(duration: TimeInterval) -> String {
        "[Voice message, \(durationLabel(duration))]"
    }

    /// A sent voice message's parts, or nil for any other message.
    static func parse(_ text: String) -> (duration: String, transcript: String)? {
        guard let match = text.firstMatch(of: #/^\[Voice message, (\d+:\d{2}(?::\d{2})?)(?:\.[^\]\n]*)?\][ \t]*(?:\r?\n|$)/#) else {
            return nil
        }
        let transcript = String(text[match.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(match.1), transcript)
    }

    /// "0:14", "12:03", "1:02:03".
    static func durationLabel(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Whether a file is a recorded voice message, by the name Conduit
    /// gives it.
    static func isVoiceMessageFile(_ name: String) -> Bool {
        // Hermes may put its own prefix on the stored name.
        (name as NSString).lastPathComponent.contains(filePrefix)
    }
}
