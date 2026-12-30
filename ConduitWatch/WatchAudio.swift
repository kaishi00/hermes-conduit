//
//  WatchAudio.swift
//  Conduit Watch
//
//  The Watch's microphone and speaker for a call: one AVAudioEngine with
//  the microphone converted to 16 kHz PCM16 (what Gemini and Grok take on
//  the iPhone) and a player node for the model's speech. The session is
//  play-and-record with the default route policy, which is what lets the
//  built-in speaker play (long-form audio would want Bluetooth and can't
//  record), and allows a Bluetooth headset connected to the Watch, so
//  AirPods carry the call as they do a phone call (issue 1204).
//

import AVFAudio
import Foundation

@MainActor
final class WatchAudio {
    struct Options: Hashable {
        /// The engine's echo cancellation and noise suppression.
        var voiceProcessing = false
        /// The voice chat session mode instead of the default one.
        var voiceChatMode = false
        /// Sets the session up and activates it here, synchronously. The
        /// direct call's option E activates it itself first, asynchronously:
        /// Apple DTS saw that difference decide whether watchOS allowed the
        /// network.
        var activatesSession = true
    }

    static let captureRate = Double(WatchAudioBridgeWire.watchInputRate)
    /// Speech waits this long (or for this much audio) before it starts,
    /// so a late packet doesn't leave a gap mid-sentence.
    static let playbackPreRoll: TimeInterval = 0.15
    static let playbackPreRollAudio: TimeInterval = 0.2

    /// Microphone audio at 16 kHz, with when its last sample was captured
    /// (system uptime).
    var onCapture: (([Int16], TimeInterval) -> Void)?
    /// What's known of when the buffer `onCapture` hands over was recorded: the time `onCapture` gives is
    /// when it came, which can be later.
    private(set) var recorded = WatchGuestMicrophone.Recorded(start: nil, handedOver: 0, tapSince: 0)
    /// Speech started playing; the time is when it should reach the ear.
    var onPlaybackStarted: ((TimeInterval) -> Void)?
    /// Everything scheduled has played out.
    var onDrained: (() -> Void)?
    /// The system took the audio (true) or gave it back (false).
    var onInterruption: ((Bool) -> Void)?

    private(set) var isRunning = false
    private(set) var options = Options()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playerFormat: AVAudioFormat?
    private var captureGeneration = 0
    private var outstandingBuffers = 0
    /// The last refused playback rate, logged once rather than per packet.
    private var refusedRate: Double?
    private var playbackGeneration = 0
    /// What a failed start got as far as. Tearing down a graph that never
    /// rendered must not reach CoreAudio, which can abort the process
    /// ("RPC timeout. Apparently deadlocked."), the way the phone's
    /// capture service guards it.
    private var hasInputTap = false
    private var hasRenderResources = false
    /// The start step running, for the log when one fails.
    private var startStep = "session"
    private var startPending = false
    private var queuedDuration: TimeInterval = 0
    /// When playback last moved: the player started or a buffer played out.
    private var playbackMovedAt: TimeInterval = 0
    private var stallNudged = false
    /// Speech is queued for a player that couldn't start: the engine isn't
    /// running.
    private var waitsForEngine = false
    private var nudgedAt: TimeInterval = 0
    /// The longest buffer queued since playback last stopped: one buffer
    /// playing out takes that long without a completion.
    private var longestBuffer: TimeInterval = 0
    /// Playback that stopped moving and was dropped, for the call summary.
    private(set) var playbackStalls = 0
    private var observers: [NSObjectProtocol] = []

    var isPlaying: Bool { outstandingBuffers > 0 || startPending }
    var isEngineRunning: Bool { engine?.isRunning ?? false }
    /// Audio route changes since launch, counted for the direct call.
    private(set) var routeChanges = 0

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Recording was allowed before: starting won't put up the prompt.
    static var hasPermission: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    /// Starts the microphone and the player. Must run while the app is in
    /// front: watchOS only starts recording then. A tap starts it, or
    /// opening Conduit with "Call on open" on and recording already
    /// allowed (logged as callStartedOnOpen; a device check for #462).
    func start(options: Options, playbackRate: Double) throws {
        // A session the caller activated stays active.
        stop(deactivating: options.activatesSession)
        self.options = options
        let session = AVAudioSession.sharedInstance()
        startStep = "session"
        if options.activatesSession {
            do {
                try session.setWatchCallCategory(mode: options.voiceChatMode ? .voiceChat : .default)
                try session.setActive(true)
            } catch {
                logStartFailure(error)
                throw error
            }
        }
        do {
            try startEngine(session: session, options: options, playbackRate: playbackRate)
        } catch {
            logStartFailure(error)
            // Nothing half started stays behind: the tap, the engine, the
            // active session.
            captureGeneration += 1
            if hasInputTap { engine?.inputNode.removeTap(onBus: 0) }
            if hasRenderResources { engine?.stop() }
            hasInputTap = false
            hasRenderResources = false
            engine = nil
            player = nil
            // A session the caller activated is the caller's to end.
            if options.activatesSession {
                try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
            throw error
        }
    }

    private func startEngine(session: AVAudioSession, options: Options, playbackRate: Double) throws {
        let engine = AVAudioEngine()
        // Kept from the start, so a failure below can undo it.
        self.engine = engine
        hasInputTap = false
        hasRenderResources = false
        if options.voiceProcessing {
            startStep = "voiceProcessing"
            try engine.inputNode.setVoiceProcessingEnabled(true)
        }
        startStep = "microphone"
        let input = engine.inputNode
        guard let inputFormat = Self.tapFormat(of: input) else {
            throw WatchAudioError.noMicrophoneFormat
        }
        // Before what can take the app down: a log that ends here says where
        // it closed.
        WatchCallLog.shared.note("audioStarting", [
            "nodeRate": input.outputFormat(forBus: 0).sampleRate,
            "hardwareRate": input.inputFormat(forBus: 0).sampleRate,
            "tapRate": inputFormat.sampleRate,
        ])
        installTap(on: input, format: inputFormat)

        let player = AVAudioPlayerNode()
        engine.attach(player)
        let playerFormat = AVAudioFormat(standardFormatWithSampleRate: playbackRate, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: playerFormat)
        engine.prepare()
        hasRenderResources = true
        startStep = "engine"
        try engine.start()

        self.engine = engine
        self.player = player
        self.playerFormat = playerFormat
        isRunning = true
        observe(engine)
        WatchCallLog.shared.note("audioStarted", [
            "voiceProcessing": options.voiceProcessing,
            "voiceChatMode": options.voiceChatMode,
            "inputRate": inputFormat.sampleRate,
            "inputChannels": Int(inputFormat.channelCount),
            "outputs": session.currentRoute.outputs.map { $0.portType.rawValue },
            "inputs": session.currentRoute.inputs.map { $0.portType.rawValue },
            "outputLatencyMs": Int(session.outputLatency * 1000),
            "inputLatencyMs": Int(session.inputLatency * 1000),
        ])
    }

    /// The format to tap the microphone with, nil while it has none: the
    /// hardware's where the engine still holds an earlier route's rate, as
    /// just after the session comes up or a headset joins.
    private static func tapFormat(of input: AVAudioInputNode) -> AVAudioFormat? {
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return nil }
        let nodeOutput = input.outputFormat(forBus: 0)
        guard nodeOutput.sampleRate > 0, nodeOutput.channelCount > 0 else { return nil }
        return AudioTapFormat.correction(nodeOutput: nodeOutput, hardware: hardware) ?? nodeOutput
    }

    private func installTap(on input: AVAudioInputNode, format inputFormat: AVAudioFormat) {
        captureGeneration += 1
        let generation = captureGeneration
        let since = tapWouldBeSince
        // Converted on the tap's own thread, by a converter only it uses, as
        // on the iPhone (issue 1959): some 47 buffers a second copied and
        // converted on the main thread were taken from the screen.
        let converter = WatchTapConverter(outputRate: Self.captureRate) { fields in
            WatchVoiceMain.async { WatchCallLog.shared.note("microphoneConversionFailed", fields) }
        }
        input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { @Sendable [weak self] buffer, when in
            let capturedAt = ProcessInfo.processInfo.systemUptime
            let recorded = WatchGuestMicrophone.Recorded(
                start: when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil, handedOver: capturedAt, tapSince: since)
            guard let samples = converter.convert(buffer) else { return }
            WatchVoiceMain.async { [weak self] in
                guard let self, self.captureGeneration == generation else { return }
                self.recorded = recorded
                self.onCapture?(samples, capturedAt)
            }
        }
        hasInputTap = true
    }

    /// The oldest sound a tap made now could hand over: what the microphone still has on its way in.
    var tapWouldBeSince: TimeInterval {
        let session = AVAudioSession.sharedInstance()
        return ProcessInfo.processInfo.systemUptime - session.inputLatency - session.ioBufferDuration
    }

    /// A new tap in the running one's place. Nothing the old one still has to hand over comes any more
    /// (`captureGeneration`), nor what its converter kept. Taps can be changed while the engine runs.
    func renewTap() {
        guard isRunning, hasInputTap, let input = engine?.inputNode else { return }
        guard let format = Self.tapFormat(of: input) else { return }
        input.removeTap(onBus: 0)
        installTap(on: input, format: format)
    }

    /// Which step failed, with the raw error: a device log had only
    /// "avfaudio error -308" with voice processing on.
    private func logStartFailure(_ error: Error) {
        let error = error as NSError
        WatchCallLog.shared.note("audioStartFailed", [
            "step": startStep,
            "domain": error.domain,
            "code": error.code,
            "voiceProcessing": options.voiceProcessing,
            "voiceChatMode": options.voiceChatMode,
        ])
    }

    func stop(deactivating: Bool = true) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        captureGeneration += 1
        stopPlayback()
        if hasInputTap { engine?.inputNode.removeTap(onBus: 0) }
        if hasRenderResources { engine?.stop() }
        hasInputTap = false
        hasRenderResources = false
        engine = nil
        player = nil
        guard isRunning else { return }
        isRunning = false
        guard deactivating else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Queues speech. It starts after a short pre-roll when nothing is
    /// playing, and right after what's queued otherwise.
    func enqueue(_ samples: [Int16], sampleRate: Double) {
        guard isRunning, let player, let playerFormat, !samples.isEmpty else { return }
        guard abs(playerFormat.sampleRate - sampleRate) < 0.5 else {
            if refusedRate != sampleRate {
                refusedRate = sampleRate
                WatchCallLog.shared.note("playbackRateMismatch", ["expected": playerFormat.sampleRate, "got": sampleRate])
            }
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playerFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            channel[index] = Float(sample) / 32_768
        }
        outstandingBuffers += 1
        queuedDuration += Double(samples.count) / sampleRate
        longestBuffer = max(longestBuffer, Double(samples.count) / sampleRate)
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            WatchVoiceMain.async { [weak self] in self?.bufferPlayed(generation: generation) }
        }
        guard !player.isPlaying else { return }
        if queuedDuration >= Self.playbackPreRollAudio {
            startPlayer()
        } else if !startPending {
            startPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.playbackPreRoll) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.playbackGeneration == generation, self.startPending else { return }
                    self.startPlayer()
                }
            }
        }
    }

    /// Playback that stopped moving with speech still queued: no buffer
    /// played out for `stallAfter` once the player started (the engine or
    /// player stopped underneath, so no completion comes). Left alone, the
    /// call reads as speaking forever and holds the microphone. The player
    /// gets one nudge; still stuck, the queue is dropped as if it drained.
    /// Called from the call's 1 s tick.
    func checkPlayback() {
        guard outstandingBuffers > 0, !startPending, let player else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - playbackMovedAt >= Self.stallAfter + longestBuffer else { return }
        let fields: [String: Any] = [
            "outstanding": outstandingBuffers,
            "playerPlaying": player.isPlaying,
            "engine": engine?.isRunning ?? false,
            "stillMs": Int((now - playbackMovedAt) * 1000),
        ]
        if !stallNudged {
            stallNudged = true
            nudgedAt = now
            WatchCallLog.shared.note("playbackStalled", fields)
            if let engine, !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    let failure = error as NSError
                    WatchCallLog.shared.note("playbackNudgeFailed", ["domain": failure.domain, "code": failure.code])
                }
            }
            // Speech that never started starts now, and says so.
            if waitsForEngine { startPlayer() } else { playIfEngineRuns(player) }
            return
        }
        // A nudge gets one more stall window, a buffer long, to show
        // movement.
        guard now - nudgedAt >= Self.stallAfter + longestBuffer else { return }
        playbackStalls += 1
        var dropFields = fields
        dropFields["sinceNudgeMs"] = Int((now - nudgedAt) * 1000)
        WatchCallLog.shared.note("playbackDropped", dropFields)
        stopPlayback()
        onDrained?()
    }

    static let stallAfter: TimeInterval = 1.5

    /// Drops everything queued, at once.
    func stopPlayback() {
        playbackGeneration += 1
        outstandingBuffers = 0
        queuedDuration = 0
        longestBuffer = 0
        startPending = false
        waitsForEngine = false
        player?.stop()
    }

    private func startPlayer() {
        guard let player, isRunning else { return }
        startPending = false
        guard playIfEngineRuns(player) else {
            // The engine stopped underneath (a new route, Siri): what's
            // queued waits for `checkPlayback`, which starts it again or
            // drops it. Timed from the first try: each packet tries again.
            if !waitsForEngine {
                waitsForEngine = true
                playbackMovedAt = ProcessInfo.processInfo.systemUptime
                stallNudged = false
            }
            return
        }
        waitsForEngine = false
        playbackMovedAt = ProcessInfo.processInfo.systemUptime
        stallNudged = false
        let latency = AVAudioSession.sharedInstance().outputLatency
        onPlaybackStarted?(ProcessInfo.processInfo.systemUptime + latency)
    }

    /// A player started on a stopped engine raises an exception that closes
    /// the app.
    @discardableResult
    private func playIfEngineRuns(_ player: AVAudioPlayerNode) -> Bool {
        guard engine?.isRunning == true else { return false }
        player.play()
        return true
    }

    private func bufferPlayed(generation: Int) {
        guard generation == playbackGeneration, outstandingBuffers > 0 else { return }
        outstandingBuffers -= 1
        playbackMovedAt = ProcessInfo.processInfo.systemUptime
        stallNudged = false
        guard outstandingBuffers == 0 else { return }
        queuedDuration = 0
        longestBuffer = 0
        // Stopped, so the next speech gets its pre-roll again.
        player?.stop()
        startPending = false
        onDrained?()
    }

    private func observe(_ engine: AVAudioEngine) {
        observers = [
            NotificationCenter.default.addObserver(forName: .audioSessionInterruption, object: nil, queue: .main) { [weak self] note in
                let interruption = AudioSessionInterruption(note)
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch interruption {
                    case .began?:
                        WatchCallLog.shared.note("audioInterruptionBegan")
                        self.onInterruption?(true)
                    case .ended?:
                        WatchCallLog.shared.note("audioInterruptionEnded")
                        self.onInterruption?(false)
                    case nil:
                        break
                    }
                }
            },
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    WatchCallLog.shared.note("audioEngineConfigurationChange", ["running": self?.engine?.isRunning ?? false])
                    // The engine stopped underneath: treat it as taken.
                    if self?.engine?.isRunning == false { self?.onInterruption?(true) }
                }
            },
            NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                let route = AVAudioSession.sharedInstance().currentRoute
                MainActor.assumeIsolated {
                    self?.routeChanges += 1
                    WatchCallLog.shared.note("audioRouteChange", [
                        "outputs": route.outputs.map { $0.portType.rawValue },
                        "inputs": route.inputs.map { $0.portType.rawValue },
                    ])
                }
            },
        ]
    }
}

/// One tap's microphone buffers as 16 kHz PCM16. Used on that tap's thread
/// alone.
private final class WatchTapConverter: @unchecked Sendable {
    private let output: AVAudioFormat
    private var converter: AVAudioConverter?
    /// Told of the first failure only: the rest are the same one, some 47
    /// times a second.
    private var onFailure: (([String: any Sendable]) -> Void)?

    init(outputRate: Double, onFailure: @escaping ([String: any Sendable]) -> Void) {
        output = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 1)!
        self.onFailure = onFailure
    }

    private func failed(_ buffer: AVAudioPCMBuffer, _ error: NSError? = nil) {
        guard let onFailure else { return }
        self.onFailure = nil
        var fields: [String: any Sendable] = [
            "rate": buffer.format.sampleRate, "channels": Int(buffer.format.channelCount),
        ]
        if let error {
            fields["domain"] = error.domain
            fields["code"] = error.code
        }
        onFailure(fields)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: output)
            converter?.downmix = true
        }
        guard let converter else {
            failed(buffer)
            return nil
        }
        let ratio = output.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 32)
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            guard !supplied else {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status != .error else {
            failed(buffer, error)
            return nil
        }
        guard converted.frameLength > 0,
              let channel = converted.floatChannelData?[0] else { return nil }
        return (0..<Int(converted.frameLength)).map { index in
            let value = max(-1, min(1, channel[index].isFinite ? channel[index] : 0))
            return Int16((value * 32_767).rounded())
        }
    }
}

extension AVAudioSession {
    /// Every Watch call's session (its own, direct or over the bridge, and
    /// a call from Hermes answered here): play and record with the default
    /// route policy, so the built-in speaker and microphone work, plus
    /// Bluetooth hands-free, so a headset connected to the Watch (AirPods)
    /// takes the call when it's on, as with a phone call. Without that
    /// option watchOS kept a call on the Watch's speaker with AirPods in
    /// (issue 1204). watchOS 10 has no such option, and its calls don't
    /// start anyway.
    func setWatchCallCategory(mode: AVAudioSession.Mode = .default) throws {
        try setCategory(.playAndRecord, mode: mode, policy: .default, options: Self.watchCallCategoryOptions)
    }

    static var watchCallCategoryOptions: AVAudioSession.CategoryOptions {
        if #available(watchOS 11.0, *) {
            return [.allowBluetoothHFP]
        }
        return []
    }
}

enum WatchAudioError: LocalizedError {
    case noMicrophoneFormat
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .noMicrophoneFormat: return String(localized: "The microphone isn't ready.")
        case .permissionDenied: return String(localized: "Conduit needs the microphone. Allow it in Settings on your Watch.")
        }
    }
}
