//
//  LiveVoiceEchoCancellingAudio.swift
//  Conduit
//
//  Speaker barge-in for Gemini Live and Grok Live (opt in, per profile).
//
//  iOS only cancels echo for audio played through the same voice-processing
//  I/O unit that records. The default live audio runs the microphone
//  (AVAudioCaptureService) and the speaker (AVSpeechPlaybackService) on two
//  engines, so on the loudspeaker the microphone hears the model, the
//  server takes it for the user, and the model interrupts itself. That is
//  why the controller closes the microphone while the model talks on an
//  open speaker.
//
//  `EchoCancellingLiveVoiceAudio` runs both directions on one
//  voice-processing AVAudioEngine, so the model's own voice is cancelled
//  out of the microphone and the controller can leave it open: the user
//  can talk over the model on the speaker and in the car too.
//  `LiveVoiceAudioSelector` picks between the two for each call.
//

import AVFAudio
import Foundation
import OSLog
import os

private let echoCancellingAudioLogger = Logger(subsystem: "com.milim.relay", category: "LiveVoiceAudio")

/// Microphone and speaker of a live call on one voice-processing engine.
/// The session policy is the conversation one (`.playAndRecord` +
/// `.voiceChat`, through VoiceAudioSessionCoordinator), held for as long
/// as either direction is in use.
@MainActor
final class EchoCancellingLiveVoiceAudio: NSObject {
    private let coordinator: VoiceAudioSessionCoordinator
    /// The iPhone's microphone when a Bluetooth headset's won't start (#177).
    private let microphoneFallback: VoiceBuiltInMicrophoneFallback
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playerFormat: AVAudioFormat?
    private var lease: VoiceAudioLease?
    private let microphoneFormat = AVAudioFormat(
        standardFormatWithSampleRate: VoiceAudioSessionConfiguration.capture.outputSampleRate,
        channels: VoiceAudioSessionConfiguration.capture.outputChannelCount
    )!

    /// Microphone chunks are wanted (input started, not muted).
    private var inputWanted = false
    /// The speaker side is in use (something played since the last stop).
    /// Together with `inputWanted` it decides whether the engine and the
    /// session lease stay up.
    private var outputWanted = false
    /// Bumped whenever the tap goes away, so microphone frames from an old
    /// engine are dropped.
    private var tapGeneration: UInt64 = 0
    /// Bumped whenever the playback queue is dropped, so completions of
    /// dropped buffers don't count.
    private var playbackGeneration: UInt64 = 0
    private var pendingBuffers = 0
    /// What's scheduled and not played yet, oldest first, so a route
    /// change's restart plays it on the new engine.
    private var queuedBuffers: [AVAudioPCMBuffer] = []
    /// An odd trailing byte, carried into the next chunk as
    /// AVSpeechPlaybackService does.
    private var remainder = Data()
    /// Sample rate of the streamed PCM16 currently accumulating in `remainder`.
    private var lastStreamSampleRate: Double?
    /// Cached converter for `(source, target)` playback format pairs so streamed
    /// chunks reuse one filter state instead of allocating an `AVAudioConverter`
    /// on every chunk.
    private var cachedPlaybackConverter: (source: AVAudioFormat, target: AVAudioFormat, converter: AVAudioConverter)?
    /// When everything scheduled should have played. Completions normally
    /// drain the queue; if rendering died without a notification, the
    /// watchdog clears it once this (plus a grace) has passed, so
    /// `isPlaying` can't stay stuck.
    private var drainDeadline: Date?
    private var drainWatchdog: Task<Void, Never>?
    /// Slack past the scheduled audio before the watchdog clears the
    /// queue. Internal so ConduitTests can shorten it.
    /// Generous, as AVSpeechPlaybackService's: a late-starting output
    /// must never have its speech cut off as "stalled".
    var drainWatchdogGrace: TimeInterval = 10
    /// Identity of the current audio lifetime. Session notifications read
    /// it synchronously on their own thread, so one queued from an earlier
    /// call can't stop the next.
    private var lifetime = LiveVoiceAudioLifetime()
    private let observedLifetime = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    nonisolated private var lifetimeForObservers: UInt64 { observedLifetime.withLock { $0 } }
    /// The rate the speaker side starts at, before the first chunk says.
    private let defaultOutputSampleRate: Double

    var onChunk: (@MainActor (Data) -> Void)?
    var onInterrupted: (@MainActor () -> Void)?
    var isPlaying: Bool { pendingBuffers > 0 }
    /// Plays silently while set (#487), across engine restarts.
    var isOutputMuted = false {
        didSet { player?.volume = isOutputMuted ? 0 : 1 }
    }

    /// The controller's two seams over this one engine.
    var input: GeminiLiveAudioInput { Input(audio: self) }
    var output: GeminiLiveAudioOutput { Output(audio: self) }

    /// Optional injection instead of a default `.shared` argument: default
    /// parameter values are evaluated in a nonisolated context, which
    /// cannot read the MainActor-isolated singleton.
    init(coordinator: VoiceAudioSessionCoordinator? = nil, outputSampleRate: Double) {
        self.coordinator = coordinator ?? .shared
        microphoneFallback = VoiceBuiltInMicrophoneFallback()
        defaultOutputSampleRate = outputSampleRate
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: .audioSessionInterruption,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: session
        )
        // Belt and braces next to the engine's configuration change: a
        // route change that stopped the engine restarts it too.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigurationChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: session
        )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Input

    /// Asks only while undetermined; answers at once otherwise.
    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func startInput() throws {
        inputWanted = true
        do {
            try ensureRunning()
        } catch {
            inputWanted = false
            teardownIfUnused()
            throw error
        }
    }

    /// Stops sending microphone audio. Echo cancellation needs both
    /// directions on one unit, so the engine keeps running while the
    /// speaker side still needs it; its frames are just dropped. So once
    /// the model has spoken, a muted call keeps the microphone hardware
    /// (the system input mute, mirrored by the controller, zeroes it) until
    /// the call ends; unmuting is then instant.
    func stopInput() {
        inputWanted = false
        teardownIfUnused()
    }

    // MARK: Output

    func play(_ pcm: Data, sampleRate: Double) throws {
        outputWanted = true
        do {
            try ensureRunning()
        } catch {
            outputWanted = false
            teardownIfUnused()
            throw error
        }
        guard let targetFormat = playerFormat else { return }
        guard let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            outputWanted = false
            teardownIfUnused()
            throw VoiceAudioError.unavailable(AppLocalization.string("The gateway reported an unsupported PCM format.", table: .voice))
        }
        if let lastStreamSampleRate, abs(lastStreamSampleRate - sampleRate) >= 1 {
            remainder.removeAll(keepingCapacity: true)
        }
        lastStreamSampleRate = sampleRate
        remainder.append(pcm)
        let (samples, leftover) = VoicePCMEncoding.splitPCM16(remainder)
        let frames = AVAudioFrameCount(samples.count / 2)
        guard frames > 0, let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frames),
              let channel = sourceBuffer.floatChannelData?[0] else { return }
        sourceBuffer.frameLength = frames
        samples.withUnsafeBytes { raw in
            AVSpeechPlaybackService.convertPCM16(raw, into: channel, frames: Int(frames))
        }
        remainder = leftover
        let playbackBuffer: AVAudioPCMBuffer
        if Self.formatsMatch(sourceFormat, targetFormat) {
            playbackBuffer = sourceBuffer
        } else {
            switch resamplePlayback(sourceBuffer, to: targetFormat, continuous: true) {
            case .converted(let converted):
                // Keep the running voice-processing graph intact instead of
                // mutating connections on a live VPIO engine.
                playbackBuffer = converted
            case .buffered:
                // Tiny chunk absorbed into the resampler's filter state without
                // producing output frames yet; wait for the next chunk cleanly.
                return
            case .unsupported:
                // Fallback when conversion isn't possible: cleanly tear down and
                // rebuild the engine at the new format before connecting/starting.
                try rebuildOutputGraph(for: sourceFormat)
                playbackBuffer = sourceBuffer
            }
        }
        guard let engine, engine.isRunning, let player else { return }
        schedule(playbackBuffer, on: player)
    }

    /// Plays decoded audio (a whole speech clip in the file's own format,
    /// mono or stereo) through the same echo-cancelled output as `play`.
    /// Converts clips to the running engine's fixed player format so the
    /// live voice-processing graph is never mutated mid-render; only rebuilds
    /// cleanly if conversion fails.
    func play(_ buffer: AVAudioPCMBuffer) throws {
        outputWanted = true
        do {
            try ensureRunning()
        } catch {
            outputWanted = false
            teardownIfUnused()
            throw error
        }
        guard buffer.frameLength > 0, let targetFormat = playerFormat else { return }
        let playbackBuffer: AVAudioPCMBuffer
        if Self.formatsMatch(buffer.format, targetFormat) {
            playbackBuffer = buffer
        } else {
            switch resamplePlayback(buffer, to: targetFormat, continuous: false) {
            case .converted(let converted):
                playbackBuffer = converted
            case .buffered:
                return
            case .unsupported:
                try rebuildOutputGraph(for: buffer.format)
                playbackBuffer = buffer
            }
        }
        guard let engine, engine.isRunning, let player else { return }
        schedule(playbackBuffer, on: player)
    }

    /// Tears down and rebuilds the engine with `format` connected before start,
    /// avoiding live graph mutations on a running voice-processing engine.
    private func rebuildOutputGraph(for format: AVAudioFormat) throws {
        interrupt()
        tearDownEngine()
        playerFormat = format
        do {
            try ensureRunning()
        } catch {
            outputWanted = false
            teardownIfUnused()
            throw error
        }
    }

    private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        abs(lhs.sampleRate - rhs.sampleRate) < 1
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    /// Outcome of converting a playback buffer to the running engine's fixed
    /// player format. Distinguishes a benign 0-frame buffering tick from an
    /// actual conversion failure so streaming chunks never trigger an engine
    /// teardown/rebuild while the resampler primes its filter state.
    enum ResampleResult {
        case converted(AVAudioPCMBuffer)
        case buffered
        case unsupported
    }

    /// Exposed for unit tests to verify cached streaming converter identity.
    var cachedStreamingConverterForTesting: AVAudioConverter? {
        cachedPlaybackConverter?.converter
    }

    private func playbackConverter(from sourceFormat: AVAudioFormat, to targetFormat: AVAudioFormat) -> AVAudioConverter? {
        if let cached = cachedPlaybackConverter,
           Self.formatsMatch(cached.source, sourceFormat),
           Self.formatsMatch(cached.target, targetFormat) {
            return cached.converter
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else { return nil }
        cachedPlaybackConverter = (sourceFormat, targetFormat, converter)
        return converter
    }

    /// Resamples/converts a playback buffer to `targetFormat`.
    /// Streaming chunks (`continuous: true`) reuse the cached `(source, target)`
    /// converter to preserve filter state across chunk boundaries; whole clips
    /// (`continuous: false`) use a separate non-cached converter flushed with
    /// `.endOfStream` so clip playback never resets or evicts streaming state.
    func resamplePlayback(_ buffer: AVAudioPCMBuffer, to targetFormat: AVAudioFormat, continuous: Bool) -> ResampleResult {
        guard buffer.frameLength > 0 else { return .buffered }
        if Self.formatsMatch(buffer.format, targetFormat) { return .converted(buffer) }
        let converter: AVAudioConverter?
        if continuous {
            converter = playbackConverter(from: buffer.format, to: targetFormat)
        } else {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return .unsupported }
        return Self.convert(buffer, to: targetFormat, using: converter, endOfStream: !continuous)
    }

    /// Resamples/converts a PCM buffer to `targetFormat` without touching the
    /// running `AVAudioEngine` graph. Internal for unit tests.
    static func resample(_ buffer: AVAudioPCMBuffer, to targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        if formatsMatch(buffer.format, targetFormat) { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else { return nil }
        if case .converted(let output) = convert(buffer, to: targetFormat, using: converter, endOfStream: true) {
            return output
        }
        return nil
    }

    private static func convert(
        _ buffer: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat,
        using converter: AVAudioConverter,
        endOfStream: Bool
    ) -> ResampleResult {
        guard targetFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              buffer.format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
            return .unsupported
        }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return .unsupported }
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if consumed {
                outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error || conversionError != nil {
            return .unsupported
        }
        guard output.frameLength > 0 else { return .buffered }
        return .converted(output)
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode) {
        guard engine?.isRunning == true else { return }
        pendingBuffers += 1
        queuedBuffers.append(buffer)
        extendDrainDeadline(by: Double(buffer.frameLength) / buffer.format.sampleRate)
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                // One player plays its buffers in order.
                if !self.queuedBuffers.isEmpty { self.queuedBuffers.removeFirst() }
            }
        }
        if engine?.isRunning == true, !player.isPlaying { player.play() }
    }

    /// Drops an odd trailing byte of streamed PCM16 at the end of a reply,
    /// so it isn't shifted into the next one.
    func discardRemainder() {
        remainder.removeAll(keepingCapacity: true)
        lastStreamSampleRate = nil
        cachedPlaybackConverter?.converter.reset()
    }

    /// Drops everything queued (the user started speaking) but keeps the
    /// engine running so the microphone keeps streaming.
    func interrupt() {
        playbackGeneration &+= 1
        pendingBuffers = 0
        queuedBuffers.removeAll()
        remainder.removeAll(keepingCapacity: true)
        cachedPlaybackConverter?.converter.reset()
        clearDrainWatchdog()
        player?.stop()
    }

    private func extendDrainDeadline(by seconds: TimeInterval) {
        let start = max(drainDeadline ?? Date(), Date())
        drainDeadline = start.addingTimeInterval(seconds)
        guard drainWatchdog == nil else { return }
        drainWatchdog = Task { @MainActor [weak self] in
            while let deadline = self?.drainDeadline {
                let wait = deadline.timeIntervalSinceNow + (self?.drainWatchdogGrace ?? 0)
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                    guard !Task.isCancelled else { return }
                    continue
                }
                guard let self else { return }
                if self.pendingBuffers > 0 {
                    echoCancellingAudioLogger.notice("Live speech never finished playing; clearing the queue")
                    // Stopping also unschedules the queue, so a recovered
                    // engine can't play it untracked later.
                    self.playbackGeneration &+= 1
                    self.pendingBuffers = 0
                    self.queuedBuffers.removeAll()
                    self.player?.stop()
                }
                self.drainDeadline = nil
                self.drainWatchdog = nil
                return
            }
        }
    }

    private func clearDrainWatchdog() {
        drainWatchdog?.cancel()
        drainWatchdog = nil
        drainDeadline = nil
    }

    /// The speaker side is done: drop the queue, and stop everything once
    /// the microphone is off too.
    func stopOutput() {
        interrupt()
        outputWanted = false
        teardownIfUnused()
    }

    // MARK: Engine

    private func ensureRunning() throws {
        if let engine, engine.isRunning { return }
        if lease == nil {
            lease = try coordinator.acquire(.conversationCapture)
            lifetime.begin()
            let current = lifetime.id
            observedLifetime.withLock { $0 = current }
        }
        // Every rendering lifetime starts on a new engine (see
        // VoiceAudioEngineRecovery); a stale-graph failure re-applies the
        // session policy and retries once.
        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { tearDownEngine() },
            reassert: { try coordinator.reassert() },
            start: { try startEngine() },
            switchMicrophone: { try self.microphoneFallback.engage() }
        )
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Before the graph starts: this switches both the input and the
        // output node to the voice-processing I/O unit, which is what
        // cancels the speaker's echo.
        try input.setVoiceProcessingEnabled(true)
        let player = AVAudioPlayerNode()
        player.volume = isOutputMuted ? 0 : 1
        engine.attach(player)
        // Connected up front so the speaker side is part of the graph (and
        // of the echo reference) from the start.
        guard let format = playerFormat ?? AVAudioFormat(standardFormatWithSampleRate: defaultOutputSampleRate, channels: 1) else {
            throw VoiceAudioError.unavailable(AppLocalization.string("The gateway reported an unsupported PCM format.", table: .voice))
        }
        engine.connect(player, to: engine.mainMixerNode, format: format)

        let hardwareFormat = input.inputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            // Recoverable: the input can report an empty format until the
            // session settles after a route change.
            throw VoiceAudioInputFormatUnavailable()
        }
        // As in AVAudioCaptureService: a nil-format tap whose rate disagrees
        // with the hardware raises an exception, so tap at the hardware
        // format in that case.
        let tapFormat = VoiceAudioEngineRecovery.tapFormat(
            nodeOutput: input.outputFormat(forBus: 0),
            hardware: hardwareFormat
        )
        tapGeneration &+= 1
        let frameGeneration = tapGeneration
        // Runs on the audio thread: @Sendable keeps it from inheriting the
        // main actor's isolation.
        // Converted and encoded here, on the tap's thread, with a converter
        // only this tap uses: the main actor gets the finished PCM16, not
        // ~50 conversions a second between SwiftUI's commits (issue 1959).
        let tapConverter = VoiceCaptureFrameConverter(outputFormat: microphoneFormat)
        input.installTap(onBus: 0, bufferSize: 1_024, format: tapFormat) { @Sendable [weak self] buffer, _ in
            guard case .success(let frame) = tapConverter.convert(buffer) else { return }
            let pcm = frame.pcm
            Task { @MainActor [weak self] in
                guard let self, self.tapGeneration == frameGeneration, self.inputWanted else { return }
                self.onChunk?(pcm)
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
        engine.prepare()
        do {
            try engine.start()
        } catch {
            echoCancellingAudioLogger.error("Echo-cancelling live audio failed to start: \(LogRedaction.describing(error), privacy: .public)")
            NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        self.player = player
        playerFormat = format
    }

    private func teardownIfUnused() {
        if !inputWanted && !outputWanted { tearDown() }
    }

    /// Full stop: engine, queue, and the session lease.
    private func tearDown() {
        inputWanted = false
        outputWanted = false
        lifetime.end()
        let current = lifetime.id
        observedLifetime.withLock { $0 = current }
        tearDownEngine()
        playerFormat = nil
        microphoneFallback.clear()
        if let lease {
            self.lease = nil
            coordinator.release(lease)
        }
    }

    private func tearDownEngine() {
        tapGeneration &+= 1
        playbackGeneration &+= 1
        pendingBuffers = 0
        queuedBuffers.removeAll()
        remainder.removeAll(keepingCapacity: true)
        cachedPlaybackConverter = nil
        clearDrainWatchdog()
        guard let engine else { return }
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
        player?.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        player = nil
    }

    /// A route change (speaker to AirPods and back, the call screen's
    /// Speaker button) stops the engine: rebuild the graph against the new
    /// hardware. Speech still queued plays on the new engine, from the
    /// start of the chunk that was playing: dropping it cut the model off
    /// mid-sentence. If it can't come back, the call hears about it like
    /// an interruption.
    private func restartAfterConfigurationChange() {
        guard inputWanted || outputWanted, engine?.isRunning != true else { return }
        let unplayed = queuedBuffers
        // The stream goes on, so an odd byte still waiting keeps its place:
        // dropped, every later sample would pair the wrong bytes.
        // Restored only once running: the restart tears the engine down
        // again on its way up.
        let pendingByte = remainder
        tearDownEngine()
        do {
            try coordinator.reassert()
            try ensureRunning()
            remainder = pendingByte
            if let player, let playerFormat {
                let kept = unplayed.filter { $0.format == playerFormat }
                kept.forEach { schedule($0, on: player) }
                if kept.count < unplayed.count {
                    echoCancellingAudioLogger.notice("Dropped \(unplayed.count - kept.count, privacy: .public) speech chunks in another format after a route change")
                }
            }
        } catch {
            echoCancellingAudioLogger.error("Echo-cancelling live audio restart failed: \(LogRedaction.describing(error), privacy: .public)")
            stopAfterInterruption()
        }
    }

    /// The system took the audio (a call, Siri) or reset it. Everything
    /// stops and the session lease goes back; the controller restarts the
    /// microphone once the system lets go, as it does for the default
    /// capture.
    private func stopAfterInterruption(observed: UInt64? = nil) {
        if let observed, !lifetime.accepts(observed) { return }
        guard inputWanted || outputWanted else { return }
        let wasListening = inputWanted
        tearDown()
        if wasListening { onInterrupted?() }
    }

    @objc private func handleConfigurationChange(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.restartAfterConfigurationChange() }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard AudioSessionInterruption(notification) == .began else { return }
        let observed = lifetimeForObservers
        Task { @MainActor [weak self] in self?.stopAfterInterruption(observed: observed) }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        let observed = lifetimeForObservers
        Task { @MainActor [weak self] in self?.stopAfterInterruption(observed: observed) }
    }


    // MARK: Seams

    @MainActor
    private final class Input: GeminiLiveAudioInput {
        let audio: EchoCancellingLiveVoiceAudio
        init(audio: EchoCancellingLiveVoiceAudio) { self.audio = audio }
        var onChunk: (@MainActor (Data) -> Void)? {
            get { audio.onChunk }
            set { audio.onChunk = newValue }
        }
        var onInterrupted: (@MainActor () -> Void)? {
            get { audio.onInterrupted }
            set { audio.onInterrupted = newValue }
        }
        var cancelsEcho: Bool { true }
        func requestPermission() async -> Bool { await EchoCancellingLiveVoiceAudio.requestPermission() }
        func start() throws { try audio.startInput() }
        func stop() { audio.stopInput() }
    }

    @MainActor
    private final class Output: GeminiLiveAudioOutput {
        let audio: EchoCancellingLiveVoiceAudio
        init(audio: EchoCancellingLiveVoiceAudio) { self.audio = audio }
        var isPlaying: Bool { audio.isPlaying }
        func play(_ pcm: Data, sampleRate: Double) throws { try audio.play(pcm, sampleRate: sampleRate) }
        func interrupt() { audio.interrupt() }
        func endReply() { audio.discardRemainder() }
        func stop() { audio.stopOutput() }
        func setMuted(_ muted: Bool) { audio.isOutputMuted = muted }
    }
}

// MARK: - Per-call choice

/// The live controller's audio seams, choosing for each call between the
/// default audio (separate microphone and speaker, half duplex on an open
/// speaker) and the echo-cancelling one (speaker barge-in). The choice is
/// made when the call first uses audio and kept until the speaker side
/// stops with the microphone off (the controller does that only when a
/// call ends or fails), so a setting changed mid-call, mutes included,
/// applies from the next call. Each kind is built on first use only.
@MainActor
final class LiveVoiceAudioSelector {
    typealias Pair = (input: GeminiLiveAudioInput, output: GeminiLiveAudioOutput)

    private let wantsEchoCancellation: @MainActor () -> Bool
    private let makeStandard: @MainActor () -> Pair
    private let makeEchoCancelling: @MainActor () -> Pair
    private var standard: Pair?
    private var echoCancelling: Pair?
    private var current: Pair?
    private var inputRunning = false
    /// The speaker mute, given to whichever audio the call chooses.
    private var outputMuted = false

    var onChunk: (@MainActor (Data) -> Void)? {
        didSet { current?.input.onChunk = onChunk }
    }
    var onInterrupted: (@MainActor () -> Void)?

    init(
        wantsEchoCancellation: @escaping @MainActor () -> Bool,
        makeStandard: @escaping @MainActor () -> Pair,
        makeEchoCancelling: @escaping @MainActor () -> Pair
    ) {
        self.wantsEchoCancellation = wantsEchoCancellation
        self.makeStandard = makeStandard
        self.makeEchoCancelling = makeEchoCancelling
    }

    var input: GeminiLiveAudioInput { Input(selector: self) }
    var output: GeminiLiveAudioOutput { Output(selector: self) }

    /// Whether the running call cancels echo (false between calls).
    var cancelsEcho: Bool { current?.input.cancelsEcho ?? false }

    private func pair(echoCancelling wanted: Bool) -> Pair {
        if wanted {
            if let echoCancelling { return echoCancelling }
            let made = makeEchoCancelling()
            echoCancelling = made
            return made
        }
        if let standard { return standard }
        let made = makeStandard()
        standard = made
        return made
    }

    private func selected() -> Pair {
        if let current { return current }
        let chosen = pair(echoCancelling: wantsEchoCancellation())
        chosen.input.onChunk = onChunk
        chosen.input.onInterrupted = { [weak self] in self?.inputInterrupted() }
        chosen.output.setMuted(outputMuted)
        current = chosen
        return chosen
    }

    /// The call's audio is over: the next use chooses again.
    private func release() {
        guard !inputRunning, let released = current else { return }
        released.input.onChunk = nil
        released.input.onInterrupted = nil
        current = nil
    }

    /// Asked before a call has any audio, so it builds nothing.
    fileprivate func requestPermission() async -> Bool {
        await EchoCancellingLiveVoiceAudio.requestPermission()
    }

    fileprivate func startInput() throws {
        let choosing = current == nil
        do {
            try selected().input.start()
            inputRunning = true
        } catch {
            // A call whose audio never started holds no choice.
            if choosing { release() }
            throw error
        }
    }

    /// A mute or the end of the call: the call keeps its audio until the
    /// speaker side stops too.
    fileprivate func stopInput() {
        current?.input.stop()
        inputRunning = false
    }

    /// An interruption stopped the microphone underneath the call.
    private func inputInterrupted() {
        inputRunning = false
        onInterrupted?()
    }

    fileprivate var isPlaying: Bool { current?.output.isPlaying ?? false }

    fileprivate func play(_ pcm: Data, sampleRate: Double) throws {
        let choosing = current == nil
        do {
            try selected().output.play(pcm, sampleRate: sampleRate)
        } catch {
            if choosing { release() }
            throw error
        }
    }

    fileprivate func interrupt() { current?.output.interrupt() }

    fileprivate func endReply() { current?.output.endReply() }

    fileprivate func setOutputMuted(_ muted: Bool) {
        outputMuted = muted
        current?.output.setMuted(muted)
    }

    fileprivate func stopOutput() {
        current?.output.stop()
        release()
    }

    @MainActor
    private final class Input: GeminiLiveAudioInput {
        let selector: LiveVoiceAudioSelector
        init(selector: LiveVoiceAudioSelector) { self.selector = selector }
        var onChunk: (@MainActor (Data) -> Void)? {
            get { selector.onChunk }
            set { selector.onChunk = newValue }
        }
        var onInterrupted: (@MainActor () -> Void)? {
            get { selector.onInterrupted }
            set { selector.onInterrupted = newValue }
        }
        var cancelsEcho: Bool { selector.cancelsEcho }
        func requestPermission() async -> Bool { await selector.requestPermission() }
        func start() throws { try selector.startInput() }
        func stop() { selector.stopInput() }
    }

    @MainActor
    private final class Output: GeminiLiveAudioOutput {
        let selector: LiveVoiceAudioSelector
        init(selector: LiveVoiceAudioSelector) { self.selector = selector }
        var isPlaying: Bool { selector.isPlaying }
        func play(_ pcm: Data, sampleRate: Double) throws { try selector.play(pcm, sampleRate: sampleRate) }
        func interrupt() { selector.interrupt() }
        func endReply() { selector.endReply() }
        func stop() { selector.stopOutput() }
        func setMuted(_ muted: Bool) { selector.setOutputMuted(muted) }
    }
}

/// One audio lifetime's identity: a new one when it begins and when it
/// ends, so a notification seen while idle never matches the next call.
struct LiveVoiceAudioLifetime {
    private(set) var id: UInt64 = 0

    mutating func begin() { id &+= 1 }

    mutating func end() { id &+= 1 }

    func accepts(_ observed: UInt64) -> Bool { observed == id }
}
