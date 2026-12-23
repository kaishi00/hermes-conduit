//
//  AVSpeechPlaybackService.swift
//  Conduit
//

import AudioToolbox
import AVFAudio
import Foundation
import os

private let voicePlaybackLogger = Logger(subsystem: "com.milim.relay", category: "VoiceAudio")

@MainActor
final class AVSpeechPlaybackService: NSObject, SpeechPlaybackService {
    /// Engine and player are rebuilt for every PCM stream (see
    /// `VoiceAudioEngineRecovery`): an engine kept across session
    /// reconfigurations — capture pausing for speaker-safe playback, Read
    /// Aloud's `.playback` policy, route changes — starts against a stale
    /// output format and fails with -10868 as the assistant begins to speak.
    private var engine: AVAudioEngine
    private var player: AVAudioPlayerNode
    /// Whether the current engine's graph was connected or started. An
    /// untouched engine is never stopped: stopping reaches CoreAudio, and
    /// every Voice teardown stops this service whether or not it ever
    /// played. When the audio server stalls, CoreAudio aborts the whole
    /// process ("AURemoteIO: RPC timeout. Apparently deadlocked.").
    private var engineHasGraph = false
    private let makeEngine: () -> AVAudioEngine
    /// Identity of the current engine, bumped by every rebuild. The
    /// configuration-change observer captures it so a change from a replaced
    /// engine can never stop the live one.
    private var engineGeneration: UInt64 = 0
    private var engineObserver: NSObjectProtocol?
    private var format: AVAudioFormat?
    private var remainder = Data()
    /// Internal so ConduitTests can drive the drain fence without audio
    /// hardware; production code mutates it only through scheduling,
    /// draining, and stop().
    var pendingBuffers = 0
    /// What the current stream scheduled and hasn't played yet, oldest
    /// first: a conversation whose engine a route change stopped plays it
    /// again on a fresh one instead of losing the reply.
    private var queuedBuffers: [AVAudioPCMBuffer] = []
    /// Total audio scheduled on the current stream: an upper bound on what is
    /// still left to render when a drain begins.
    private var scheduledSeconds: TimeInterval = 0
    /// Slack past the scheduled audio before a drain concludes the engine is
    /// dead. Internal so ConduitTests can shorten it.
    var drainWatchdogGrace: TimeInterval = 10
    /// Audio a route change made play again on this stream (see
    /// `resumeOnFreshEngine`): a drain already waiting allows for it too.
    private var replayedSeconds: TimeInterval = 0
    /// Identity of the current playback lifetime. Bumped by every stop(), so
    /// completion callbacks from buffers of a stopped (or replaced) player —
    /// AVAudioPlayerNode fires them for unplayed buffers when stopped — can
    /// never drain the next stream's counters.
    private(set) var playbackGeneration: UInt64 = 0
    /// Mirror of `playbackGeneration` readable off the main actor: session
    /// notifications arrive on any thread and must capture the lifetime they
    /// observed before hopping.
    private let observedPlaybackGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    nonisolated private var generationForSessionObservers: UInt64 {
        observedPlaybackGeneration.withLock { $0 }
    }
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var encodedPlayer: AVAudioPlayer?
    /// Set once `finish()` is requested: when the last scheduled buffer (or
    /// the encoded player) then drains, playback is terminal and ownership
    /// must be released. Mid-stream buffer gaps keep ownership so the session
    /// does not flap while the gateway prepares the next chunk.
    private var isFinishing = false
    /// Audio of this stream was dropped by the drain watchdog or a lost engine.
    private(set) var cutShort = false
    /// Pause bookkeeping (#373). Time spent paused does not count against
    /// the drain watchdog, whose budget is the audio left to render.
    private(set) var isPaused = false
    /// Set when an interruption (a phone call) ended standalone speech. The
    /// stream that was playing must not restart itself under the call: its
    /// next chunk is refused as a cancellation, so Read Aloud settles quietly.
    /// A new stream (`start` / an encoded clip) clears it. Conversation
    /// playback keeps its self-healing restart.
    private var interruptedStandaloneStream = false
    private var pausedAt: ContinuousClock.Instant?
    private var totalPausedDuration: Duration = .zero
    private let coordinator: VoiceAudioSessionCoordinator
    private var lease: VoiceAudioLease?
    /// Which audio-session ownership this service claims while playing.
    /// Conversation playback joins the capture-owned session; standalone
    /// flows (Read Aloud, TTS provider test) claim output-only ownership.
    var ownershipIntent: VoiceAudioIntent = .standalonePlayback
    /// See SpeechPlaybackService: handed to the coordinator with each lease.
    var onTakenOverByCapture: (@MainActor () -> Void)?
    /// Speed for the next stream (Read Aloud's speed setting), applied when a
    /// stream or encoded clip starts. At 1.0 the graph is the plain
    /// player→mixer path voice conversations use; any other rate inserts a
    /// pitch-preserving time stretch.
    var playbackRate: Float = 1.0
    /// Read Aloud's player (#759): every stream gets the time stretch, even
    /// at 1x, so the speed can change while it plays. Only Read Aloud's own
    /// instance (MessageReadAloudController's) sets it; conversations play
    /// through instances of their own and keep the plain graph. Not reset by
    /// stop(), which every stream start runs first.
    var keepsRateAdjustable = false
    /// The time stretch of the current stream, when it has one.
    private var timePitch: AVAudioUnitTimePitch?
    /// The current conversation stream's limiter, whose gain follows the
    /// route (see `applySpeakerBoost`). Readable so ConduitTests can check
    /// its bypass (#4042).
    private(set) var speakerLimiter: AVAudioUnitEffect?
    /// The last speaker-boost step traced in this call: a step when it
    /// changes, not one per reply, and a fresh start for each call.
    private var tracedSpeakerBoost: (call: UInt64, note: String)?
    private var routeObserver: NSObjectProtocol?
    /// Plays silently while set (a live call's speaker mute, #487), across
    /// engine rebuilds. Playback and its drains run as usual.
    var isMuted = false {
        didSet { player.volume = isMuted ? 0 : 1 }
    }
    private(set) var isPlaying = false

    /// Optional injection instead of a default `.shared` argument: default
    /// parameter values are evaluated in a nonisolated context, which cannot
    /// read the MainActor-isolated singleton.
    init(
        coordinator: VoiceAudioSessionCoordinator? = nil,
        makeEngine: @escaping () -> AVAudioEngine = { AVAudioEngine() }
    ) {
        self.coordinator = coordinator ?? .shared
        self.makeEngine = makeEngine
        self.engine = makeEngine()
        self.player = AVAudioPlayerNode()
        super.init()
        engine.attach(player)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: .audioSessionInterruption,
            object: nil
        )
        // A media-services reset kills every engine without a configuration
        // change; settle like an interruption so drain waiters never hang.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance()
        )
        observeEngineConfiguration()
        // The Speaker button, a headset or the car: the boost follows the
        // route even when the engine keeps running through the change.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            // On main: the block's assumeIsolated depends on it.
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySpeakerBoost() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
    }

    func start(sampleRate: Double) throws {
        let unplayed = pendingBuffers
        stop()
        trace("Playback started at \(String(format: "%.0f", sampleRate)) Hz" + (unplayed > 0 ? ", \(unplayed) chunks still unplayed dropped" : ""))
        interruptedStandaloneStream = false
        cutShort = false
        let rate = Self.clampedRate(playbackRate)
        // Every stream schedules Float32 buffers (converted in enqueuePCM16).
        // An Int16 player→mixer connection is rejected by some devices'
        // mixers (an iPhone 12 on iOS 18, #969), and AVAudioEngine raises
        // that as an Objective-C exception that aborts the app. Effect units
        // render Float32 only too.
        let stretched = rate != 1 || keepsRateAdjustable
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw VoiceAudioError.unavailable(AppLocalization.string("The gateway reported an unsupported PCM format.", table: .voice))
        }
        lease = try coordinator.acquire(ownershipIntent, onTakenOver: onTakenOverByCapture)
        do {
            self.format = format
            try startFreshGraph(format: format, stretchedTo: stretched ? rate : nil)
        } catch {
            // Full settle, not just ownership: a failed start must not leave
            // `format` set on a graph that never started, or later chunks
            // would schedule onto a dead player and drain would never fire.
            stop()
            throw error
        }
        player.play()
        isPlaying = true
    }

    /// A fresh engine playing `format`, through the time stretch when given
    /// a rate.
    private func startFreshGraph(format: AVAudioFormat, stretchedTo rate: Float?) throws {
        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { rebuildEngine() },
            reassert: { try coordinator.reassert() },
            start: {
                engineHasGraph = true
                // A conversation's stream always runs through the limiter,
                // its gain set for the route now and again on every route
                // change (applySpeakerBoost), whether or not the change
                // stops the engine: the Speaker button turns it on and off.
                let limiter = ownershipIntent == .conversationPlayback ? Self.makeLimiter() : nil
                var last: AVAudioNode = player
                if let rate {
                    let timePitch = AVAudioUnitTimePitch()
                    timePitch.rate = rate
                    engine.attach(timePitch)
                    engine.connect(last, to: timePitch, format: format)
                    last = timePitch
                    self.timePitch = timePitch
                }
                if let limiter {
                    engine.attach(limiter)
                    engine.connect(last, to: limiter, format: format)
                    last = limiter
                }
                engine.connect(last, to: engine.mainMixerNode, format: format)
                speakerLimiter = limiter
                applySpeakerBoost()
                engine.prepare()
                try engine.start()
            }
        )
    }

    /// How much a conversation's speech is raised on the loudspeaker, or
    /// nil for none. The conversation's `.voiceChat` session plays the
    /// default engine's output far below a phone call on the speaker:
    /// that mode expects voice processing to bring the far end up, and a
    /// call from Hermes can't run it under CallKit (#1659), so a reply
    /// was faint even at full volume (a tester on build 291). +8 dB through
    /// a peak limiter brings speech close to a phone call's level without
    /// clipping. Only there: the earpiece, headphones, Bluetooth and the
    /// car play at their own level, and Read Aloud plays on `.playback`.
    nonisolated static func speakerBoostDecibels(
        intent: VoiceAudioIntent,
        onBuiltInSpeaker: Bool
    ) -> Float? {
        intent == .conversationPlayback && onBuiltInSpeaker ? speakerBoostGain : nil
    }

    nonisolated static let speakerBoostGain: Float = 8

    /// Apple's peak limiter: its pre-gain lifts the speech on the speaker,
    /// and it keeps the peaks from clipping.
    private static func makeLimiter() -> AVAudioUnitEffect {
        AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        ))
    }

    /// Sets the limiter's gain for where speech plays now: raised on the
    /// built-in speaker, bypassed elsewhere. A gain that won't set is logged
    /// and traced as unavailable, never as raised. Runs on every route
    /// change; internal so ConduitTests can drive one without posting the
    /// app-wide route notification (#4042).
    func applySpeakerBoost() {
        guard let limiter = speakerLimiter else { return }
        let boost = Self.speakerBoostDecibels(
            intent: ownershipIntent,
            onBuiltInSpeaker: coordinator.conversationPlaysOnBuiltInSpeaker
        )
        // Off the speaker the limiter steps aside, so its ceiling never
        // touches speech the boost doesn't raise.
        limiter.bypass = boost == nil
        let status = AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, boost ?? 0, 0)
        if status != noErr {
            voicePlaybackLogger.error("speaker boost gain failed: \(status, privacy: .public)")
        }
        guard coordinator.isInNativeCall else { return }
        let note = Self.speakerBoostNote(decibels: boost, applied: status == noErr)
        let step = (call: coordinator.nativeCallNumber, note: note)
        guard tracedSpeakerBoost.map({ $0.call != step.call || $0.note != step.note }) ?? true else { return }
        tracedSpeakerBoost = step
        HermesCallTrace.shared.note(note)
    }

    /// The call trace's step for the limiter's gain.
    nonisolated static func speakerBoostNote(decibels: Float?, applied: Bool) -> String {
        guard applied else { return "Speech boost unavailable" }
        return decibels.map { "Speech raised \(Int($0)) dB on the speaker" } ?? "Speech at its own level"
    }

    func enqueuePCM16(_ data: Data, sampleRate: Double) throws -> Int {
        // A configuration change can stop the engine before its deferred
        // handler runs; buffers scheduled onto a stopped player never
        // complete. The stream carries on from its queued buffers on a
        // fresh engine now, as it does when the change is seen first
        // (engineConfigurationChanged), and a paused stream stays paused
        // there until resume(). A fresh engine that won't start settles.
        let holdPause = isPaused
        if interruptedStandaloneStream { throw CancellationError() }
        if format != nil, !engine.isRunning, !(isStreaming && resumeOnFreshEngine()) {
            settleLostEngine(wasStreaming: isStreaming)
            if interruptedStandaloneStream { throw CancellationError() }
        }
        if format == nil {
            try start(sampleRate: sampleRate)
            if holdPause { _ = pause() }
        }
        guard let format, abs(format.sampleRate - sampleRate) < 1 else {
            // A stream that changes sample rates can never render; settle
            // immediately so the lease does not wait on the caller's error
            // path.
            stop()
            throw VoiceAudioError.unavailable(AppLocalization.string("The gateway changed PCM sample rates during a stream.", table: .voice))
        }
        remainder.append(data)
        let (pcm, leftover) = VoicePCMEncoding.splitPCM16(remainder)
        let alignedBytes = pcm.count
        guard alignedBytes > 0 else { return 0 }
        remainder = leftover
        let frames = AVAudioFrameCount(alignedBytes / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return 0 }
        buffer.frameLength = frames
        guard let destination = buffer.floatChannelData else { return 0 }
        pcm.withUnsafeBytes { source in
            Self.convertPCM16(source, into: destination[0], frames: Int(frames))
        }
        schedule(buffer)
        return alignedBytes
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        pendingBuffers += 1
        queuedBuffers.append(buffer)
        // A stream stays started across drains (Gemini Live keeps it open
        // for the whole conversation), so every scheduled chunk marks it
        // playing again, not just the one that started it.
        isPlaying = true
        scheduledSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
        let generation = playbackGeneration
        // Completions count only on the engine they were scheduled on: the
        // player a route change replaced reports its unplayed buffers as it
        // stops, and those play again on the new one.
        let scheduledOn = engineGeneration
        player.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.engineGeneration == scheduledOn else { return }
                self.bufferDidDrain(generation: generation)
            }
        }
    }

    func playEncodedAudioData(_ data: Data) async throws {
        stop()
        let generation = playbackGeneration
        let remux: OggOpusCAFRemuxer.RemuxAttempt
        if OggOpusCAFRemuxer.isOgg(data) {
            remux = await Task.detached(priority: .userInitiated) {
                OggOpusCAFRemuxer.remux(data)
            }.value
            try Task.checkCancellation()
            guard playbackGeneration == generation else { throw CancellationError() }
        } else {
            remux = .notOgg
        }
        interruptedStandaloneStream = false
        lease = try coordinator.acquire(ownershipIntent, onTakenOver: onTakenOverByCapture)
        do {
            let player: AVAudioPlayer
            // `.failed` (Vorbis, malformed) still reaches makePlayer: it tries
            // the raw bytes natively, which reads Ogg from iOS 18.4 on.
            if remux != .notOgg,
               let prepared = OggOpusCAFRemuxer.makePlayer(data: data, fileTypeHint: nil, remux: remux) {
                player = prepared
            } else {
                player = try AVAudioPlayer(data: data)
            }
            player.delegate = self
            // AVAudioPlayer supports up to 2x.
            let rate = min(Self.clampedRate(playbackRate), 2)
            if rate != 1 || keepsRateAdjustable {
                player.enableRate = true
                player.rate = rate
            }
            player.prepareToPlay()
            guard player.play() else { throw VoiceAudioError.unavailable(AppLocalization.string("Could not play Hermes fallback speech.", table: .voice)) }
            encodedPlayer = player
            isPlaying = true
        } catch {
            releaseOwnership()
            throw error
        }
    }

    /// Retimes what is playing now (#759). A stream built without the time
    /// stretch keeps its speed until the next one starts.
    func changeRate(_ rate: Float) {
        playbackRate = rate
        let clamped = Self.clampedRate(rate)
        if let timePitch {
            timePitch.rate = clamped
        } else if let encodedPlayer, encodedPlayer.enableRate {
            encodedPlayer.rate = min(clamped, 2)
        }
    }

    /// Drops an odd trailing byte of streamed PCM16 at the end of a reply:
    /// it is invalid PCM16 and would shift every sample of the next one.
    /// A live call's stream stays open across replies, so it calls this at
    /// each reply's end instead of `finish()`.
    func discardRemainder() {
        remainder.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        // An odd tail is invalid PCM16 and is intentionally discarded rather
        // than shifted into the next response.
        discardRemainder()
        let left = queuedBuffers.reduce(0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
        trace("All speech in: \(queuedBuffers.count) chunks, \(String(format: "%.1f", left)) s left to play" + (interruptedStandaloneStream ? ", but playback was interrupted" : ""))
        // Standalone speech that a phone call or a lost route ended after
        // its last chunk didn't play out: Read Aloud settles as it would on
        // a refused chunk, and the speech test can't report a pass.
        if interruptedStandaloneStream { throw CancellationError() }
        isFinishing = true
    }

    func drain() async {
        guard pendingBuffers > 0 || encodedPlayer != nil else {
            isPlaying = false
            // Nothing was ever scheduled (or the queue drained between
            // checks): a finishing stream must still release ownership.
            if isFinishing { stop() }
            return
        }
        // Watchdog: every waiter is normally resumed by a buffer completion
        // or stop(). If rendering died without any observed notification,
        // nothing would ever resume it, so settle once all scheduled audio
        // could have played plus a grace period. Only a dead engine gets here.
        let generation = playbackGeneration
        let budget = scheduledSeconds + (encodedPlayer?.duration ?? 0) + drainWatchdogGrace
        let budgetDuration = Duration.seconds(max(0, budget))
        let startedAt = ContinuousClock.now
        let pausedAtStart = pausedDuration()
        let replayedAtStart = replayedSeconds
        let watchdog = Task { @MainActor [weak self] in
            var wait = budgetDuration
            while true {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self,
                      self.playbackGeneration == generation,
                      !self.drainWaiters.isEmpty else { return }
                // Only unpaused time counts against the budget; a pause in
                // progress is re-checked until it ends.
                if self.isPaused {
                    wait = .seconds(1)
                    continue
                }
                let played = (ContinuousClock.now - startedAt) - (self.pausedDuration() - pausedAtStart)
                let allowed = budgetDuration + .seconds(self.replayedSeconds - replayedAtStart)
                guard played < allowed else { break }
                wait = allowed - played
            }
            self?.trace("Playback stopped: its audio didn't finish playing in time")
            self?.cutShort = true
            self?.stop()
        }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
        watchdog.cancel()
    }

    func pause() -> Bool {
        guard !isPaused else { return true }
        if let encodedPlayer, encodedPlayer.isPlaying {
            encodedPlayer.pause()
        } else if isStreaming {
            // The engine keeps running; only the player holds its place, so
            // buffers still arriving from the stream queue up behind it. An
            // engine a route change just stopped (headphones out) has
            // nothing to pause yet: the fresh engine starts paused.
            if engineHasGraph, engine.isRunning { player.pause() }
        } else {
            return false
        }
        isPaused = true
        pausedAt = .now
        return true
    }

    func resume() {
        guard isPaused else { return }
        endPause()
        if let encodedPlayer {
            encodedPlayer.play()
        } else if engine.isRunning {
            player.play()
        } else if isStreaming, !resumeOnFreshEngine() {
            // The route changed under the pause and the new engine won't
            // start: playing the dead one would raise.
            settleLostEngine(wasStreaming: true)
        }
    }

    private func endPause() {
        if let pausedAt { totalPausedDuration += ContinuousClock.now - pausedAt }
        pausedAt = nil
        isPaused = false
    }

    private func pausedDuration() -> Duration {
        totalPausedDuration + (pausedAt.map { ContinuousClock.now - $0 } ?? .zero)
    }

    func stop() {
        playbackGeneration &+= 1
        let generation = playbackGeneration
        observedPlaybackGeneration.withLock { $0 = generation }
        isFinishing = false
        if isPaused { endPause() }
        // Pause time only matters to this stream's drain watchdog, which
        // the generation bump above already retired.
        totalPausedDuration = .zero
        replayedSeconds = 0
        teardownGraph()
        encodedPlayer?.stop()
        encodedPlayer = nil
        format = nil
        timePitch = nil
        speakerLimiter = nil
        remainder.removeAll(keepingCapacity: true)
        pendingBuffers = 0
        queuedBuffers.removeAll()
        scheduledSeconds = 0
        isPlaying = false
        let waiters = drainWaiters
        drainWaiters.removeAll()
        waiters.forEach { $0.resume() }
        releaseOwnership()
    }

    /// Stops the player and engine if this engine's graph was built. The
    /// player can only hold scheduled audio once `engineHasGraph` is set, so
    /// skipping an untouched engine never strands a buffer.
    private func teardownGraph() {
        guard engineHasGraph else { return }
        player.stop()
        engine.stop()
        engineHasGraph = false
    }

    /// Replaces the engine and player with fresh instances so the new graph
    /// is built against the session's current hardware format.
    private func rebuildEngine() {
        teardownGraph()
        stopObservingEngineConfiguration()
        engine = makeEngine()
        player = AVAudioPlayerNode()
        player.volume = isMuted ? 0 : 1
        engine.attach(player)
        observeEngineConfiguration()
    }

    /// Observes only the current engine. Observing every engine (object: nil)
    /// delivered other engines' changes too, including the echo-cancelling
    /// live-voice engine's while it was being torn down and freed; touching
    /// that notification's engine from the posting thread aborted the app
    /// ("Cannot form weak reference"). The handler never reads the
    /// notification's object: the captured generation says whose change it
    /// was.
    private func observeEngineConfiguration() {
        stopObservingEngineConfiguration()
        engineGeneration &+= 1
        let generation = engineGeneration
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            // The outer weak capture matters: without it the inner one
            // captures self strongly here, and the center keeps the service
            // alive through this block.
            Task { @MainActor [weak self] in self?.engineConfigurationChanged(generation: generation) }
        }
    }

    /// Runs before the engine it observes is released.
    private func stopObservingEngineConfiguration() {
        guard let engineObserver else { return }
        NotificationCenter.default.removeObserver(engineObserver)
        self.engineObserver = nil
    }

    /// Read Aloud offers 1x–2x. Slower than 1x is never played: the drain
    /// watchdog budgets source-length audio, which a slowed stream outlasts.
    /// Not-a-number plays at normal speed.
    nonisolated static func clampedRate(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1 }
        return min(max(rate, 1), 4)
    }

    /// Little-endian PCM16 to Float32 samples in [-1, 1), the format every
    /// stream plays. Reads unaligned: the bytes come from a Data slice.
    nonisolated static func convertPCM16(_ source: UnsafeRawBufferPointer, into destination: UnsafeMutablePointer<Float>, frames: Int) {
        for index in 0..<min(frames, source.count / 2) {
            let sample = source.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
            destination[index] = Float(Int16(littleEndian: sample)) / 32_768
        }
    }

    /// Ownership is released only after the engine stopped rendering, so the
    /// coordinator never deactivates the session underneath live audio. The
    /// coordinator keeps the session active when another owner (conversation
    /// capture) still needs it.
    func holdSession(onTakenOver: (@MainActor () -> Void)?) -> (@MainActor () -> Void)? {
        guard let held = try? coordinator.acquire(ownershipIntent, onTakenOver: onTakenOver) else { return nil }
        let coordinator = coordinator
        return { coordinator.release(held) }
    }

    private func releaseOwnership() {
        guard let lease else { return }
        self.lease = nil
        coordinator.release(lease)
    }

    /// The notification handlers (these selectors and the engine observer's
    /// block) hop through `Task { @MainActor }`: session and engine
    /// notifications are not guaranteed to arrive on the main thread, and
    /// every reachable entry point below (stop, coordinator release, waiter
    /// resumption) is MainActor-isolated state.
    @objc private func handleInterruption(_ notification: Notification) {
        guard AudioSessionInterruption(notification) == .began else { return }
        let generation = generationForSessionObservers
        Task { @MainActor [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            if self.ownershipIntent == .standalonePlayback, self.lease != nil {
                self.interruptedStandaloneStream = true
            }
            if self.pendingBuffers > 0 { self.cutShort = true }
            self.trace("Audio interrupted (a call, an alarm or another app)")
            // Playback can no longer continue: settle buffers and drain
            // waiters so awaiting controllers never hang, and release session
            // ownership so other media recovers. Resuming after the
            // interruption ends is deliberate follow-up work, not silent
            // breakage.
            self.stop()
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        let generation = generationForSessionObservers
        Task { @MainActor [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            self.trace("iOS reset its media services")
            if self.pendingBuffers > 0 { self.cutShort = true }
            self.stop()
        }
    }

    /// A route change can stop the rendering engine under a live lease
    /// (AirPods disconnect, dock/undock, the call screen's Speaker button).
    /// A stream's speech carries on from where it was on a fresh engine:
    /// dropping it cut a conversation's assistant off mid-sentence, and
    /// Classic voice took the empty queue for the end of its reply. Read
    /// Aloud used to settle here, but its speech stream kept sending, so the
    /// next chunk started a new stream and the queued middle of the reply
    /// was never heard (#1641). An encoded clip, or a fresh engine that
    /// won't start, settles. Changes from replaced engines are not this
    /// stream's.
    private func engineConfigurationChanged(generation: UInt64) {
        guard Self.settlesOnConfigurationChange(
            from: generation,
            liveEngine: engineGeneration,
            holdsLease: lease != nil,
            engineRunning: engine.isRunning
        ) else { return }
        if isStreaming, resumeOnFreshEngine() {
            return
        }
        settleLostEngine(wasStreaming: isStreaming)
    }

    /// Settles a stream whose engine stopped and couldn't come back. Read
    /// Aloud's speech stream would keep sending, and its next chunk would
    /// start a new stream past the audio just dropped (#1641), so it ends
    /// as after a phone call. A conversation's next chunk starts afresh.
    private func settleLostEngine(wasStreaming: Bool) {
        trace("Playback engine stopped and couldn't restart: the reading ends")
        stop()
        cutShort = true
        if wasStreaming, ownershipIntent == .standalonePlayback {
            interruptedStandaloneStream = true
        }
    }

    /// A PCM stream is playing, not an encoded clip: only a stream plays on
    /// from a fresh engine. Encoded clips play on AVAudioPlayer, which
    /// follows the route by itself.
    private var isStreaming: Bool { format != nil && encodedPlayer == nil }

    /// Rebuilds the stream's graph and schedules what hadn't played yet,
    /// keeping the lease, the drain waiters and a pause. The buffer that was
    /// playing starts over: the stopped player can't say how far it got.
    /// False when the new engine won't start.
    private func resumeOnFreshEngine() -> Bool {
        guard let format else { return false }
        let unplayed = queuedBuffers
        trace("Audio route changed: playing on with \(unplayed.count) chunks on a fresh engine")
        queuedBuffers.removeAll()
        pendingBuffers = 0
        scheduledSeconds = 0
        do {
            try startFreshGraph(format: format, stretchedTo: timePitch.map(\.rate))
        } catch {
            voicePlaybackLogger.error("Playback couldn't come back after a route change: \(LogRedaction.describing(error), privacy: .public)")
            return false
        }
        // A paused stream doesn't sound on the new route until resume().
        if !isPaused { player.play() }
        for buffer in unplayed { schedule(buffer) }
        // At most the chunk that was playing is heard twice; allowing the
        // whole queue keeps the drain watchdog from cutting a reply that a
        // slow restart delayed.
        replayedSeconds += scheduledSeconds
        if unplayed.isEmpty {
            isPlaying = false
            if isFinishing {
                stop()
            } else {
                settleDrainWaiters()
            }
        }
        if !unplayed.isEmpty {
            voicePlaybackLogger.notice("Playback (\(String(describing: self.ownershipIntent), privacy: .public)) moved to a new route with \(unplayed.count, privacy: .public) chunks still to play")
        }
        return true
    }

    /// Internal for tests: whether a configuration change ends the stream.
    nonisolated static func settlesOnConfigurationChange(
        from generation: UInt64,
        liveEngine: UInt64,
        holdsLease: Bool,
        engineRunning: Bool
    ) -> Bool {
        generation == liveEngine && holdsLease && !engineRunning
    }

    /// Internal for tests: the drain-fence regression drives this directly.
    func bufferDidDrain(generation: UInt64) {
        guard generation == playbackGeneration, pendingBuffers > 0 else { return }
        pendingBuffers -= 1
        // One player plays its buffers in order.
        if !queuedBuffers.isEmpty { queuedBuffers.removeFirst() }
        guard pendingBuffers == 0 else { return }
        if isFinishing {
            trace("Played everything scheduled")
            // Terminal: everything queued has rendered. stop() tears the
            // engine down, resumes drain waiters exactly once, and releases
            // session ownership so standalone speech un-ducks other media the
            // moment it ends.
            stop()
        } else {
            isPlaying = false
            settleDrainWaiters()
        }
    }

    /// A step on Read Aloud's trace (issue 1641). The speech test also
    /// plays standalone, but never while a reading's trace is open.
    private func trace(_ label: String) {
        guard ownershipIntent == .standalonePlayback else { return }
        LiveCallTrace.readAloud.note(label)
    }

    private func settleDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

extension AVSpeechPlaybackService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.encodedPlayer === player else { return }
            self.trace(flag ? "Played the clip to the end" : "The clip stopped early (it couldn't be decoded)")
            // Natural completion is terminal for the encoded path: stop()
            // clears the player, resumes drain waiters, and releases the
            // session lease.
            self.stop()
        }
    }
}
