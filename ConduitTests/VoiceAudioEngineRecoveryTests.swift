import AudioToolbox
import AVFAudio
import XCTest
@testable import Conduit

/// Regressions for the voice "-10868" failure: audio engines kept across
/// session reconfigurations started against stale hardware formats. Every
/// rendering lifetime now starts on a fresh engine and retries once after a
/// recoverable graph failure. Driven through pure seams and a start-failing
/// engine subclass, so no test renders audio or starts a real engine.
///
/// Hosted as an extension of an existing voice-audio test class rather than a
/// new XCTestCase: the CI planner's per-job batch policy was at capacity, and
/// one more planned class would have failed plan validation.
extension VoiceAudioSessionCoordinatorTests {
    private var formatNotSupported: NSError {
        NSError(
            domain: "com.apple.coreaudio.avfaudio",
            code: VoiceAudioEngineRecovery.formatNotSupported
        )
    }

    // MARK: - Error classification

    func testFormatNotSupportedIsRecoverable() {
        XCTAssertEqual(VoiceAudioEngineRecovery.formatNotSupported, -10868)
        XCTAssertTrue(VoiceAudioEngineRecovery.isRecoverable(formatNotSupported))
        XCTAssertTrue(VoiceAudioEngineRecovery.isRecoverable(
            NSError(domain: NSOSStatusErrorDomain, code: VoiceAudioEngineRecovery.failedInitialization)
        ))
    }

    func testAppLevelAndUnrelatedErrorsAreNotRetried() {
        XCTAssertFalse(VoiceAudioEngineRecovery.isRecoverable(VoiceAudioError.microphonePermissionDenied))
        XCTAssertFalse(VoiceAudioEngineRecovery.isRecoverable(
            VoiceAudioError.unavailable("The selected microphone is unavailable.")
        ))
        XCTAssertFalse(VoiceAudioEngineRecovery.isRecoverable(URLError(.timedOut)))
    }

    // MARK: - Tap format guard

    func testStaleNodeOutputRateTapsAtTheHardwareFormat() throws {
        let hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let stale = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let live = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))

        XCTAssertEqual(
            VoiceAudioEngineRecovery.tapFormat(nodeOutput: stale, hardware: hardware),
            hardware,
            "a node output rate left over from a previous route must not reach installTap"
        )
        XCTAssertNil(
            VoiceAudioEngineRecovery.tapFormat(nodeOutput: live, hardware: hardware),
            "a matching node keeps the unchanged nil-format tap"
        )
        let unpopulated = AVAudioFormat()
        XCTAssertNil(
            VoiceAudioEngineRecovery.tapFormat(nodeOutput: unpopulated, hardware: hardware),
            "an unpopulated node output is not treated as a stale-rate mismatch"
        )
        XCTAssertNil(
            VoiceAudioEngineRecovery.tapFormat(nodeOutput: stale, hardware: unpopulated),
            "hardware with no rate of its own must not reach installTap"
        )
    }

    func testEmptyInputFormatIsRecoverable() {
        XCTAssertTrue(VoiceAudioEngineRecovery.isRecoverable(VoiceAudioInputFormatUnavailable()))
    }

    func testVoiceAudioErrorIsNotRetried() {
        XCTAssertFalse(VoiceAudioEngineRecovery.isRecoverable(VoiceAudioError.noAudioCaptured))
    }

    // MARK: - Fresh-start sequencing

    func testStartBuildsAFreshEngineBeforeTheFirstAttempt() throws {
        var steps: [String] = []

        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { steps.append("rebuild") },
            reassert: { steps.append("reassert") },
            start: { steps.append("start") }
        )

        XCTAssertEqual(steps, ["rebuild", "start"])
    }

    func testRecoverableFailureReassertsRebuildsAndRetriesOnce() throws {
        var steps: [String] = []
        var failuresRemaining = 1

        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { steps.append("rebuild") },
            reassert: { steps.append("reassert") },
            start: {
                steps.append("start")
                if failuresRemaining > 0 {
                    failuresRemaining -= 1
                    throw self.formatNotSupported
                }
            }
        )

        XCTAssertEqual(steps, ["rebuild", "start", "reassert", "rebuild", "start"])
    }

    func testSecondRecoverableFailureIsRethrownWithoutAThirdAttempt() {
        var starts = 0

        XCTAssertThrowsError(
            try VoiceAudioEngineRecovery.startFresh(
                rebuild: {},
                reassert: {},
                start: {
                    starts += 1
                    throw self.formatNotSupported
                }
            )
        ) { error in
            XCTAssertEqual((error as NSError).code, VoiceAudioEngineRecovery.formatNotSupported)
        }
        XCTAssertEqual(starts, 2)
    }

    func testNonRecoverableFailureIsRethrownImmediately() {
        var steps: [String] = []

        XCTAssertThrowsError(
            try VoiceAudioEngineRecovery.startFresh(
                rebuild: { steps.append("rebuild") },
                reassert: { steps.append("reassert") },
                start: {
                    steps.append("start")
                    throw VoiceAudioError.unavailable("The selected microphone is unavailable.")
                }
            )
        )
        XCTAssertEqual(steps, ["rebuild", "start"])
    }

    func testReassertFailureAbandonsTheRetry() {
        var starts = 0

        XCTAssertThrowsError(
            try VoiceAudioEngineRecovery.startFresh(
                rebuild: {},
                reassert: { throw VoiceAudioError.unavailable("session") },
                start: {
                    starts += 1
                    throw self.formatNotSupported
                }
            )
        )
        XCTAssertEqual(starts, 1)
    }

    // MARK: - Built-in microphone fallback (#177)

    func testAHeadsetMicrophoneThatStillFailsStartsOnTheBuiltInOne() throws {
        var steps: [String] = []
        var failuresRemaining = 2

        try VoiceAudioEngineRecovery.startFresh(
            rebuild: { steps.append("rebuild") },
            reassert: { steps.append("reassert") },
            start: {
                steps.append("start")
                if failuresRemaining > 0 {
                    failuresRemaining -= 1
                    throw self.formatNotSupported
                }
            },
            switchMicrophone: {
                steps.append("switch")
                return true
            }
        )

        XCTAssertEqual(steps, ["rebuild", "start", "reassert", "rebuild", "start", "switch", "rebuild", "start"])
    }

    func testNoOtherMicrophoneRethrowsTheSecondFailure() {
        var starts = 0

        XCTAssertThrowsError(
            try VoiceAudioEngineRecovery.startFresh(
                rebuild: {},
                reassert: {},
                start: {
                    starts += 1
                    throw self.formatNotSupported
                },
                switchMicrophone: { false }
            )
        ) { error in
            XCTAssertEqual((error as NSError).code, VoiceAudioEngineRecovery.formatNotSupported)
        }
        XCTAssertEqual(starts, 2)
    }

    func testTheFallbackOnlyMovesOffABluetoothMicrophoneAndClearsOnce() throws {
        var bluetooth = false
        var preferred = 0
        var cleared = 0
        let fallback = VoiceBuiltInMicrophoneFallback(
            routeRecordsFromBluetooth: { bluetooth },
            preferBuiltInMicrophone: {
                preferred += 1
                return true
            },
            clearPreferredInput: { cleared += 1 }
        )

        XCTAssertFalse(try fallback.engage(), "the built-in microphone failing is no headset's fault")
        XCTAssertEqual(preferred, 0)
        fallback.clear()
        XCTAssertEqual(cleared, 0, "nothing to clear")

        bluetooth = true
        XCTAssertTrue(try fallback.engage())
        XCTAssertFalse(try fallback.engage(), "moved once per capture")
        XCTAssertEqual(preferred, 1)
        fallback.clear()
        fallback.clear()
        XCTAssertEqual(cleared, 1)
    }

    func testAHeldInputGivesTheEarlierOneBackOnlyWhileItsOwnIsPreferred() {
        var hold = VoicePreferredInputHold<String>()
        hold.take(previous: "airpods", settingUID: "built-in")
        hold.take(previous: "built-in", settingUID: "built-in")
        XCTAssertTrue(hold.isHeld)
        guard case .restore(let previous) = hold.release(currentUID: "built-in") else {
            return XCTFail("its own input is still preferred, so the earlier one comes back")
        }
        XCTAssertEqual(previous, "airpods", "a second move keeps the first one's earlier input")
        XCTAssertFalse(hold.isHeld)

        hold.take(previous: nil, settingUID: "built-in")
        guard case .restore(let automatic) = hold.release(currentUID: "built-in") else {
            return XCTFail("nothing was picked before: the route chooses again")
        }
        XCTAssertNil(automatic)

        hold.take(previous: "airpods", settingUID: "built-in")
        guard case .keep = hold.release(currentUID: "usb-mic") else {
            return XCTFail("a microphone picked since is newer and stays")
        }
        guard case .keep = hold.release(currentUID: "built-in") else {
            return XCTFail("a released hold restores nothing")
        }

        hold.take(previous: "airpods", settingUID: "built-in")
        hold.forget()
        guard case .keep = hold.release(currentUID: "built-in") else {
            return XCTFail("the user picked the built-in microphone themselves: it stays")
        }
    }

    func testCaptureOnAFailingHeadsetMicrophoneRecordsFromTheBuiltInOne() throws {
        let factory = FakeCaptureEngineFactory()
        factory.startFailures = [formatNotSupported, formatNotSupported]
        var cleared = 0
        let fallback = VoiceBuiltInMicrophoneFallback(
            routeRecordsFromBluetooth: { true },
            preferBuiltInMicrophone: { true },
            clearPreferredInput: { cleared += 1 }
        )
        let service = AVAudioCaptureService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { factory.make() },
            microphoneFallback: fallback
        )

        try service.startListening()
        XCTAssertTrue(factory.engines.last?.isRunning == true, "started on the built-in microphone")
        XCTAssertTrue(fallback.isEngaged)

        service.stop()
        XCTAssertFalse(fallback.isEngaged, "the next capture tries the headset again")
        XCTAssertEqual(cleared, 1)
    }

    func testCoreAudioCodeInAnotherDomainIsNotRetried() {
        XCTAssertFalse(VoiceAudioEngineRecovery.isRecoverable(
            NSError(domain: "com.example.unrelated", code: VoiceAudioEngineRecovery.formatNotSupported)
        ))
    }

    func testWrappedCoreAudioFailureIsRecoverable() {
        let wrapped = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: formatNotSupported]
        )
        XCTAssertTrue(VoiceAudioEngineRecovery.isRecoverable(wrapped))
    }

    // MARK: - Playback start recovery

    /// Service-level: engine.start is replaced by a -10868 failure, so this
    /// exercises the real rebuild/retry/settle path without rendering audio.
    func testPlaybackStartRetriesOnAFreshEngineThenSettlesCleanly() {
        let factory = CountingEngineFactory()
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { factory.make() }
        )
        XCTAssertEqual(factory.built, 1)

        XCTAssertThrowsError(try service.start(sampleRate: 24_000)) { error in
            XCTAssertEqual((error as NSError).code, VoiceAudioEngineRecovery.formatNotSupported)
        }
        XCTAssertEqual(factory.built, 3, "each attempt runs on its own freshly built engine")
        XCTAssertEqual(factory.startAttempts, 2, "a recoverable failure is retried exactly once")
        XCTAssertFalse(service.isPlaying)

        // The failed start left no format behind: the next chunk starts a new
        // stream instead of scheduling onto the dead player.
        XCTAssertThrowsError(try service.enqueuePCM16(Data([0, 0]), sampleRate: 24_000))
        XCTAssertEqual(factory.startAttempts, 4)
    }

    /// Talk-over's echo-cancelling engine loops under CallKit's session
    /// (each start sets a session property whose route change stops it), so
    /// a call from Hermes takes the default audio; the user's own calls
    /// keep the setting.
    func testCallsFromHermesNeverUseTheEchoCancellingEngine() {
        XCTAssertTrue(AppState.usesEchoCancellingVoiceAudio(talkOver: true, inHermesCall: false))
        XCTAssertFalse(AppState.usesEchoCancellingVoiceAudio(talkOver: true, inHermesCall: true),
                       "a call from Hermes stays on the default audio with talk-over on")
        XCTAssertFalse(AppState.usesEchoCancellingVoiceAudio(talkOver: false, inHermesCall: false))
        XCTAssertFalse(AppState.usesEchoCancellingVoiceAudio(talkOver: false, inHermesCall: true))
    }

    /// A configuration change settles the stream only when it comes from the
    /// live engine and that engine stopped rendering under a lease: one from
    /// a replaced engine (delivered after the rebuild) leaves the new stream
    /// alone.
    func testOnlyTheLiveEnginesConfigurationChangeSettlesPlayback() {
        typealias Service = AVSpeechPlaybackService
        XCTAssertTrue(Service.settlesOnConfigurationChange(from: 2, liveEngine: 2, holdsLease: true, engineRunning: false))
        XCTAssertFalse(Service.settlesOnConfigurationChange(from: 1, liveEngine: 2, holdsLease: true, engineRunning: false),
                       "a replaced engine's change must not stop the live stream")
        XCTAssertFalse(Service.settlesOnConfigurationChange(from: 2, liveEngine: 2, holdsLease: false, engineRunning: false),
                       "nothing is playing")
        XCTAssertFalse(Service.settlesOnConfigurationChange(from: 2, liveEngine: 2, holdsLease: true, engineRunning: true),
                       "the engine kept rendering through the change")
    }

    // MARK: - Capture engine recovery (fake capture graph)

    private func makeCaptureService(_ factory: FakeCaptureEngineFactory) -> AVAudioCaptureService {
        AVAudioCaptureService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { factory.make() }
        )
    }

    func testCaptureBuildsAFreshEngineForEveryStart() throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)
        XCTAssertEqual(factory.engines.count, 1, "init builds the placeholder engine")

        try service.startListening()
        XCTAssertEqual(factory.engines.count, 2)
        XCTAssertTrue(factory.engines[1].isRunning)

        service.pause()
        try service.resume()
        XCTAssertEqual(factory.engines.count, 3, "resume starts a new rendering lifetime on a new engine")
        XCTAssertFalse(factory.engines[1].isRunning, "the previous engine was stopped")
        XCTAssertTrue(factory.engines[2].isRunning)
        service.stop()
    }

    /// A locked phone can't start a new capture engine, so a playback hold
    /// must keep the running one and drop its frames instead.
    func testPlaybackHoldKeepsTheRunningEngineAndDropsFrames() throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)
        try service.startListening()
        let generation = service.captureGeneration

        service.holdForPlayback()

        XCTAssertTrue(factory.engines[1].isRunning, "the microphone stays up")
        XCTAssertEqual(service.captureGeneration, generation)
        XCTAssertFalse(service.acceptsFrame(generation: generation), "the reply never reaches capture")

        try service.startListening()

        XCTAssertEqual(factory.engines.count, 2, "listening reuses the held engine")
        XCTAssertTrue(service.acceptsFrame(generation: generation))
        service.stop()
    }

    /// A frame tapped during the hold but still queued for the MainActor
    /// when listening reopens is reply audio, and must not be recorded.
    func testFrameTappedDuringAHoldIsDroppedAfterTheHoldLifts() async throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)
        try service.startListening()
        let tap = try XCTUnwrap(factory.engines.last?.tapBlock)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<4_800 { samples[index] = 0.25 }

        service.holdForPlayback()
        tap(buffer, AVAudioTime(hostTime: 0))
        try service.startListening()
        await drainPendingMainActorWork()

        XCTAssertTrue(service.capturedPCM.isEmpty, "reply audio from the hold never reaches the new window")

        tap(buffer, AVAudioTime(hostTime: 0))
        await drainPendingMainActorWork()

        XCTAssertFalse(service.capturedPCM.isEmpty, "frames tapped after the hold are recorded")
        service.stop()
    }

    func testPlaybackHoldWithoutARunningEngineIsARealPause() {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)

        service.holdForPlayback()

        XCTAssertTrue(service.paused)
        XCTAssertFalse(service.heldForPlayback)
    }

    func testCaptureTapsAtTheHardwareFormatWhenTheNodeRateIsStale() throws {
        let factory = FakeCaptureEngineFactory()
        factory.hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        factory.nodeOutput = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let service = makeCaptureService(factory)

        try service.startListening()

        let engine = try XCTUnwrap(factory.engines.last)
        XCTAssertEqual(engine.installedTapFormats.count, 1)
        XCTAssertEqual(engine.installedTapFormats.first ?? nil, factory.hardware)
        service.stop()
    }

    func testCaptureKeepsTheNilFormatTapWhenRatesMatch() throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)

        try service.startListening()

        let engine = try XCTUnwrap(factory.engines.last)
        XCTAssertEqual(engine.installedTapFormats.count, 1)
        XCTAssertNil(engine.installedTapFormats.first ?? nil)
        service.stop()
    }

    func testCaptureRetriesAGraphFailureOnceOnAFreshEngine() throws {
        let factory = FakeCaptureEngineFactory()
        factory.startFailures = [formatNotSupported]
        let service = makeCaptureService(factory)

        try service.startListening()

        XCTAssertEqual(factory.engines.count, 3, "init, the failed attempt, and the retry")
        XCTAssertFalse(factory.engines[1].isRunning)
        XCTAssertTrue(factory.engines[2].isRunning)
        XCTAssertTrue(service.shouldKeepEngineRunning)
        service.stop()
    }

    func testCaptureFailsCleanlyWhenTheRetryAlsoFails() {
        let factory = FakeCaptureEngineFactory()
        factory.startFailures = [formatNotSupported, formatNotSupported]
        let service = makeCaptureService(factory)

        XCTAssertThrowsError(try service.startListening()) { error in
            XCTAssertEqual((error as NSError).code, VoiceAudioEngineRecovery.formatNotSupported)
        }
        XCTAssertEqual(factory.engines.count, 3, "exactly one retry")
        XCTAssertFalse(service.shouldKeepEngineRunning)
        XCTAssertTrue(factory.engines.allSatisfy { !$0.isRunning && !$0.hasTap })
    }

    func testCaptureRetriesAnEmptyHardwareFormatThenReportsUnavailable() {
        let factory = FakeCaptureEngineFactory()
        factory.hardware = AVAudioFormat()
        let service = makeCaptureService(factory)

        XCTAssertThrowsError(try service.startListening()) { error in
            XCTAssertTrue(error is VoiceAudioInputFormatUnavailable)
        }
        XCTAssertEqual(factory.engines.count, 3, "an empty format gets one retry on a fresh engine")
        XCTAssertTrue(factory.engines.allSatisfy { $0.installedTapFormats.isEmpty }, "no tap is installed without a hardware format")
    }

    func testCaptureDoesNotRetryANonGraphFailure() {
        let factory = FakeCaptureEngineFactory()
        factory.startFailures = [URLError(.unknown)]
        let service = makeCaptureService(factory)

        XCTAssertThrowsError(try service.startListening())
        XCTAssertEqual(factory.engines.count, 2)
    }

    // MARK: - Capture after a hardware change

    func testOnlyTheLiveEnginesStopRestartsCapture() {
        typealias Service = AVAudioCaptureService
        XCTAssertTrue(Service.restartsOnConfigurationChange(from: 3, liveEngine: 3, keepsRunning: true, engineRunning: false))
        XCTAssertFalse(Service.restartsOnConfigurationChange(from: 2, liveEngine: 3, keepsRunning: true, engineRunning: false),
                       "a replaced engine's change leaves the new one alone")
        XCTAssertFalse(Service.restartsOnConfigurationChange(from: 3, liveEngine: 3, keepsRunning: false, engineRunning: false),
                       "capture is paused or stopped")
        XCTAssertFalse(Service.restartsOnConfigurationChange(from: 3, liveEngine: 3, keepsRunning: true, engineRunning: true),
                       "the route change already restarted it, or it never stopped")
    }

    /// CarPlay moving a running conversation onto the car's microphone stops
    /// the capture engine. The engine's own change notice brings capture
    /// back on a fresh engine, even when the route change was handled while
    /// the engine still read as running.
    func testCaptureRestartsWhenTheHardwareStopsItsEngine() async throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)
        try service.startListening()
        let stopped = try XCTUnwrap(factory.engines.last)

        // What the system does to an engine whose hardware changed.
        stopped.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: stopped)
        let restarted = await waitForCondition { factory.engines.count == 3 }

        XCTAssertTrue(restarted, "capture moved to a fresh engine")
        let fresh = try XCTUnwrap(factory.engines.last)
        XCTAssertTrue(fresh.isRunning)
        XCTAssertTrue(fresh.hasTap)
        XCTAssertTrue(service.acceptsFrame(generation: service.captureGeneration), "the new engine's frames are recorded")

        // A late notice from the replaced engine restarts nothing.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: stopped)
        await drainPendingMainActorWork()
        XCTAssertEqual(factory.engines.count, 3)
        service.stop()
    }

    func testAStoppedCaptureIgnoresAHardwareChange() async throws {
        let factory = FakeCaptureEngineFactory()
        let service = makeCaptureService(factory)
        try service.startListening()
        let engine = try XCTUnwrap(factory.engines.last)
        service.stop()

        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        await drainPendingMainActorWork()

        XCTAssertEqual(factory.engines.count, 2, "nothing restarts a capture that ended")
        XCTAssertFalse(engine.isRunning)
    }

    /// Waits on `condition`, never on a count of turns; the cap only stops a
    /// stuck test.
    private func waitForCondition(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            await drainPendingMainActorWork(rounds: 1)
        }
        return true
    }

    // MARK: - Speech on the loudspeaker

    /// A conversation's `.voiceChat` speech is faint on the speaker
    /// without voice processing (a tester on build 291), so only there it
    /// is raised.
    func testOnlyAConversationsSpeechOnTheSpeakerIsRaised() {
        XCTAssertEqual(
            AVSpeechPlaybackService.speakerBoostDecibels(intent: .conversationPlayback, onBuiltInSpeaker: true),
            AVSpeechPlaybackService.speakerBoostGain
        )
        XCTAssertNil(
            AVSpeechPlaybackService.speakerBoostDecibels(intent: .conversationPlayback, onBuiltInSpeaker: false),
            "the earpiece, headphones, Bluetooth and the car keep their own level"
        )
        XCTAssertNil(
            AVSpeechPlaybackService.speakerBoostDecibels(intent: .standalonePlayback, onBuiltInSpeaker: true),
            "Read Aloud plays on .playback, at full level already"
        )
        XCTAssertNil(AVSpeechPlaybackService.speakerBoostDecibels(intent: .mediaPlayback, onBuiltInSpeaker: true))
    }

    func testTheCallTraceNeverCallsAFailedBoostRaised() {
        XCTAssertEqual(AVSpeechPlaybackService.speakerBoostNote(decibels: 8, applied: true), "Speech raised 8 dB on the speaker")
        XCTAssertEqual(AVSpeechPlaybackService.speakerBoostNote(decibels: nil, applied: true), "Speech at its own level")
        XCTAssertEqual(AVSpeechPlaybackService.speakerBoostNote(decibels: 8, applied: false), "Speech boost unavailable")
    }

    /// Off the speaker a conversation's limiter steps aside, so its ceiling
    /// never touches speech the boost doesn't raise; on it, it limits the
    /// raised speech. Both at a fresh graph and after a route change that
    /// keeps the engine running (#4042, from #4039).
    func testAConversationsLimiterIsBypassedOnlyOffTheSpeaker() throws {
        let session = SpeakerRouteSession()
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: session),
            makeEngine: { OfflineRenderingEngine.make() }
        )
        service.ownershipIntent = .conversationPlayback
        defer { service.stop() }
        let chunk = Data(count: 480)

        // A fresh graph off the speaker (the earpiece, a headset).
        func preGain(of limiter: AVAudioUnitEffect) -> Float {
            var value: AudioUnitParameterValue = .nan
            let status = AudioUnitGetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, &value)
            XCTAssertEqual(status, noErr)
            return value
        }

        session.isOutputOnBuiltInSpeaker = false
        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)
        let limiter = try XCTUnwrap(service.speakerLimiter)
        XCTAssertTrue(limiter.bypass, "off the speaker the limiter steps aside")
        XCTAssertEqual(preGain(of: limiter), 0, accuracy: 0.01)

        // The Speaker button: the route changes, the engine runs on (what
        // the service's route observer runs).
        session.isOutputOnBuiltInSpeaker = true
        service.applySpeakerBoost()
        XCTAssertTrue(service.speakerLimiter === limiter, "the same graph")
        XCTAssertFalse(limiter.bypass, "on the speaker the limiter holds the raised speech")
        XCTAssertEqual(preGain(of: limiter), AVSpeechPlaybackService.speakerBoostGain, accuracy: 0.01)

        // And back off it.
        session.isOutputOnBuiltInSpeaker = false
        service.applySpeakerBoost()
        XCTAssertTrue(limiter.bypass, "off the speaker again, the limiter steps aside")
        XCTAssertEqual(preGain(of: limiter), 0, accuracy: 0.01)

        // A fresh graph already on the speaker.
        service.stop()
        session.isOutputOnBuiltInSpeaker = true
        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)
        let freshLimiter = try XCTUnwrap(service.speakerLimiter)
        XCTAssertFalse(freshLimiter.bypass, "a stream started on the speaker is limited")
        XCTAssertEqual(preGain(of: freshLimiter), AVSpeechPlaybackService.speakerBoostGain, accuracy: 0.01)
    }

    /// Read Aloud's stream has no limiter at all.
    func testReadAloudHasNoSpeakerLimiter() throws {
        let session = SpeakerRouteSession()
        session.isOutputOnBuiltInSpeaker = true
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: session),
            makeEngine: { OfflineRenderingEngine.make() }
        )
        defer { service.stop() }
        _ = try service.enqueuePCM16(Data(count: 480), sampleRate: 24_000)
        XCTAssertNil(service.speakerLimiter)
    }

    // MARK: - Read Aloud speed

    func testPlaybackRateNeverSlowsBelowNormalSpeed() {
        XCTAssertEqual(AVSpeechPlaybackService.clampedRate(1.5), 1.5)
        XCTAssertEqual(AVSpeechPlaybackService.clampedRate(0.5), 1, "slowed audio would outlast the drain watchdog")
        XCTAssertEqual(AVSpeechPlaybackService.clampedRate(10), 4)
        XCTAssertEqual(AVSpeechPlaybackService.clampedRate(.nan), 1)
    }

    func testStretchedStreamConvertsUnalignedPCM16ToFloat() throws {
        // One leading byte puts the samples at an odd offset, as a Data
        // slice can.
        let bytes: [UInt8] = [0xFF, 0x00, 0x00, 0x00, 0x40, 0x00, 0x80, 0xFF, 0x7F]
        var samples = [Float](repeating: .nan, count: 4)
        try bytes.withUnsafeBytes { raw in
            try samples.withUnsafeMutableBufferPointer { destination in
                AVSpeechPlaybackService.convertPCM16(
                    UnsafeRawBufferPointer(rebasing: raw[1...]),
                    into: try XCTUnwrap(destination.baseAddress),
                    frames: 4
                )
            }
        }
        XCTAssertEqual(samples, [0, 0.5, -1, Float(32_767) / 32_768])
    }

    // MARK: - Teardown of a graph that never rendered

    // Every Voice teardown (server switch, disconnect, Close) stops capture
    // and playback whether or not they ever ran. On a hosted simulator a
    // stalled audio server turns any CoreAudio call there into a process
    // abort ("AURemoteIO: RPC timeout. Apparently deadlocked."), which took
    // down AppStateMultiDashboardTests mid-run.

    func testStoppingCaptureThatNeverStartedNeverReachesCoreAudio() {
        let probe = AudioEngineProbe()
        let service = AVAudioCaptureService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { SystemVoiceCaptureEngine(engine: probe) }
        )

        service.stop()
        service.stop()

        probe.assertUntouched()
    }

    func testStoppingPlaybackThatNeverStartedNeverReachesCoreAudio() {
        let probe = AudioEngineProbe()
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { probe }
        )

        service.stop()
        service.stop()

        probe.assertUntouched()
    }

    // MARK: - Playback drain watchdog

    func testDrainSettlesWhenRenderingDiesWithoutANotification() async {
        let service = AVSpeechPlaybackService(coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()))
        // A buffer is outstanding but its completion will never fire: the
        // engine stopped without posting anything the service observes.
        service.pendingBuffers = 1
        service.drainWatchdogGrace = 0.05

        await service.drain()

        XCTAssertEqual(service.pendingBuffers, 0, "the watchdog settled the stream through stop()")
        XCTAssertFalse(service.isPlaying)
    }

    // MARK: - Playback drain fence

    func testStaleBufferCompletionCannotDrainTheNextStream() {
        let service = AVSpeechPlaybackService(coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()))
        let previousGeneration = service.playbackGeneration

        // stop() retires the previous stream; its player then reports its
        // unplayed buffers as completed.
        service.stop()
        XCTAssertNotEqual(service.playbackGeneration, previousGeneration)
        service.pendingBuffers = 2

        service.bufferDidDrain(generation: previousGeneration)
        XCTAssertEqual(service.pendingBuffers, 2, "a retired stream's completion must not count against the live one")

        service.bufferDidDrain(generation: service.playbackGeneration)
        XCTAssertEqual(service.pendingBuffers, 1)
    }

    /// Gemini Live keeps one stream open across turns. After the first
    /// reply drains, the next reply's chunks must report playing again, or
    /// a hands-free end closes the call over the goodbye still queued.
    func testChunkAfterADrainReportsPlayingAgain() throws {
        // An offline engine: a real output I/O unit talks to the simulator's
        // audio server, which on hosted CI stalls until CoreAudio aborts the
        // test process ("RPC timeout. Apparently deadlocked").
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { OfflineRenderingEngine.make() }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        // An offline engine needs no audio output, so a start failure is a
        // real failure, not a missing device.
        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)
        XCTAssertTrue(service.isPlaying)

        // The first reply finished rendering; the stream stays open.
        service.bufferDidDrain(generation: service.playbackGeneration)
        XCTAssertFalse(service.isPlaying)

        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)
        XCTAssertTrue(service.isPlaying, "the next reply's audio is playing")
    }

    /// Issue 1791: a live call's stream stays open across replies, so a
    /// reply that ended on an odd byte must not pair it with the next
    /// reply's first byte.
    func testDiscardedOddByteIsNotShiftedIntoTheNextReply() throws {
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: { OfflineRenderingEngine.make() }
        )
        defer { service.stop() }
        // Starts the stream; the reply ends one byte past a sample.
        XCTAssertEqual(try service.enqueuePCM16(Data(count: 480), sampleRate: 24_000), 480)
        XCTAssertEqual(try service.enqueuePCM16(Data([7]), sampleRate: 24_000), 0, "an odd byte waits for the next chunk")
        let generation = service.playbackGeneration
        let queued = service.pendingBuffers
        service.discardRemainder()
        XCTAssertEqual(service.pendingBuffers, queued, "the reply's queued speech plays on")
        XCTAssertEqual(service.playbackGeneration, generation, "the same stream, not a restart")
        XCTAssertTrue(service.isPlaying)
        XCTAssertEqual(
            try service.enqueuePCM16(Data([1]), sampleRate: 24_000), 0,
            "the next reply's first byte isn't paired with the last reply's odd one"
        )
        XCTAssertEqual(try service.enqueuePCM16(Data([2]), sampleRate: 24_000), 2, "the next reply's samples line up")
    }

    // MARK: - Playback across route changes

    /// The call screen's Speaker button (or AirPods) stops the engine: a
    /// conversation's reply plays on from a fresh engine instead of being
    /// cut off.
    func testConversationReplyCarriesOnAfterARouteChangeStopsTheEngine() async throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        service.ownershipIntent = .conversationPlayback
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<3 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        let built = engines.count
        let generation = service.playbackGeneration
        let stopped = try XCTUnwrap(engines.last)

        stopped.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: stopped)
        let moved = await waitForCondition { engines.count == built + 1 }

        XCTAssertTrue(moved, "the reply moved to a new engine")
        XCTAssertTrue(try XCTUnwrap(engines.last).isRunning)
        XCTAssertEqual(service.pendingBuffers, 3, "nothing queued was dropped")
        XCTAssertTrue(service.isPlaying)
        XCTAssertEqual(service.playbackGeneration, generation, "the same stream, so its drain waiters still wait")
    }

    /// The next chunk can arrive before the change is seen: it joins the
    /// reply on the new engine rather than starting a new one.
    func testChunkOnAStoppedEngineKeepsTheConversationReply() throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        service.ownershipIntent = .conversationPlayback
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        let generation = service.playbackGeneration

        try XCTUnwrap(engines.last).stop()
        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)

        XCTAssertEqual(service.pendingBuffers, 3)
        XCTAssertEqual(service.playbackGeneration, generation)
        XCTAssertTrue(try XCTUnwrap(engines.last).isRunning)
    }

    /// Read Aloud kept a route change's unplayed audio too: settling it
    /// let the next chunk start a new stream, so the queued middle of the
    /// reply was skipped and its end was read (#1641).
    func testReadAloudCarriesOnAfterARouteChangeStopsTheEngine() throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        let generation = service.playbackGeneration

        try XCTUnwrap(engines.last).stop()
        _ = try service.enqueuePCM16(chunk, sampleRate: 24_000)

        XCTAssertEqual(service.pendingBuffers, 3, "nothing queued was dropped")
        XCTAssertEqual(service.playbackGeneration, generation, "the same stream, so Read Aloud's drain still waits")
        XCTAssertTrue(try XCTUnwrap(engines.last).isRunning)
    }

    /// A route change while Read Aloud is paused moves the reply to the new
    /// engine still paused, with nothing dropped.
    func testPausedReadAloudStaysPausedAcrossARouteChange() async throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        XCTAssertTrue(service.pause())
        let built = engines.count
        let stopped = try XCTUnwrap(engines.last)

        stopped.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: stopped)
        let moved = await waitForCondition { engines.count == built + 1 }

        XCTAssertTrue(moved)
        XCTAssertEqual(service.pendingBuffers, 2)
        XCTAssertTrue(service.isPaused, "the reply waits for Resume on the new route")
    }

    /// Headphones out can reach Read Aloud after the route change already
    /// stopped the engine: the pause still holds, and the fresh engine
    /// starts paused rather than on the speaker.
    func testPauseAfterTheEngineStoppedHoldsOnTheFreshEngine() async throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        let built = engines.count
        let stopped = try XCTUnwrap(engines.last)

        stopped.stop()
        XCTAssertTrue(service.pause(), "a stream on a stopped engine can still be paused")
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: stopped)
        let moved = await waitForCondition { engines.count == built + 1 }

        XCTAssertTrue(moved)
        XCTAssertTrue(service.isPaused)
        XCTAssertEqual(service.pendingBuffers, 2)
        service.resume()
        XCTAssertFalse(service.isPaused)
        XCTAssertTrue(try XCTUnwrap(engines.last).isRunning)
    }

    /// A pause whose engine stopped and never came back: Resume rebuilds the
    /// graph instead of playing the dead player.
    func testResumeAfterTheEngineStoppedUnderThePauseRebuildsIt() throws {
        var engines: [AVAudioEngine] = []
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        XCTAssertTrue(service.pause())
        let built = engines.count
        try XCTUnwrap(engines.last).stop()

        service.resume()

        XCTAssertFalse(service.isPaused)
        XCTAssertEqual(engines.count, built + 1)
        XCTAssertEqual(service.pendingBuffers, 2)
        XCTAssertTrue(try XCTUnwrap(engines.last).isRunning)
    }

    /// When the fresh engine won't start, Read Aloud ends: its next chunk
    /// must not start a new stream past the audio that was dropped (#1641).
    func testReadAloudEndsWhenTheRouteChangeEngineWontStart() throws {
        var engines: [AVAudioEngine] = []
        var rejecting = false
        let service = AVSpeechPlaybackService(
            coordinator: VoiceAudioSessionCoordinator(session: InertVoiceAudioSession()),
            makeEngine: {
                let engine = rejecting ? FormatRejectingEngine(onStart: {}) : OfflineRenderingEngine.make()
                engines.append(engine)
                return engine
            }
        )
        defer { service.stop() }
        let chunk = Data(count: 480)
        service.ownershipIntent = .standalonePlayback
        for _ in 0..<2 { _ = try service.enqueuePCM16(chunk, sampleRate: 24_000) }
        rejecting = true

        try XCTUnwrap(engines.last).stop()
        XCTAssertThrowsError(try service.enqueuePCM16(chunk, sampleRate: 24_000)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertThrowsError(try service.enqueuePCM16(chunk, sampleRate: 24_000), "later chunks are refused too")
        XCTAssertEqual(service.pendingBuffers, 0)
        XCTAssertFalse(service.isPlaying)
        XCTAssertThrowsError(try service.finish(), "the reply didn't play out, so it can't finish as played") { error in
            XCTAssertTrue(error is CancellationError)
        }
    }
}

@MainActor
private final class InertVoiceAudioSession: VoiceAudioSessionControlling {
    var isOtherAudioPlaying = true
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}
}

/// An inert session whose loudspeaker route a test sets.
@MainActor
private final class SpeakerRouteSession: VoiceAudioSessionControlling {
    var isOtherAudioPlaying = false
    var isOutputOnBuiltInSpeaker = false
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}
}

/// An engine in offline manual rendering mode, switched before anything
/// reads its output node, so no output I/O unit is ever built. It starts and
/// plays like a device engine but renders only when pulled, which these
/// tests never do: drains are driven by hand. A failed switch traps rather
/// than quietly handing back a device engine, which would bring back the
/// CoreAudio abort this exists to avoid.
private enum OfflineRenderingEngine {
    static func make() -> AVAudioEngine {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try! engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        precondition(engine.isInManualRenderingMode, "the test engine must render offline")
        return engine
    }
}

private final class CountingEngineFactory {
    private(set) var built = 0
    private(set) var startAttempts = 0

    func make() -> AVAudioEngine {
        built += 1
        return FormatRejectingEngine { [weak self] in self?.startAttempts += 1 }
    }
}

/// An engine whose start fails the way a stale graph does (-10868).
private final class FormatRejectingEngine: AVAudioEngine {
    private let onStart: () -> Void

    init(onStart: @escaping () -> Void) {
        self.onStart = onStart
        super.init()
    }

    /// No-op: the real prepare initializes the output AURemoteIO through the
    /// audio server, and on a hosted simulator a stalled server makes
    /// CoreAudio abort the test process ("Initialize: RPC timeout").
    override func prepare() {}

    /// No-op for the same reason: the failed attempts leave connected graphs
    /// that the service then stops.
    override func stop() {}

    override func start() throws {
        onStart()
        throw NSError(
            domain: "com.apple.coreaudio.avfaudio",
            code: VoiceAudioEngineRecovery.formatNotSupported
        )
    }
}

/// Counts the engine calls teardown could make to the audio server: the I/O
/// nodes (and the main mixer, which pulls in the output node), prepare, and
/// stop. prepare and stop only count. The node getters must return a real
/// node, so a node-read regression may abort the process rather than fail
/// the assertion.
private final class AudioEngineProbe: AVAudioEngine {
    private(set) var inputNodeReads = 0
    private(set) var outputNodeReads = 0
    private(set) var mixerReads = 0
    private(set) var prepares = 0
    private(set) var stops = 0

    override var inputNode: AVAudioInputNode {
        inputNodeReads += 1
        return super.inputNode
    }

    override var outputNode: AVAudioOutputNode {
        outputNodeReads += 1
        return super.outputNode
    }

    override var mainMixerNode: AVAudioMixerNode {
        mixerReads += 1
        return super.mainMixerNode
    }

    override func prepare() { prepares += 1 }

    override func stop() { stops += 1 }

    func assertUntouched(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(inputNodeReads, 0, "the input node was built", file: file, line: line)
        XCTAssertEqual(outputNodeReads, 0, "the output node was built", file: file, line: line)
        XCTAssertEqual(mixerReads, 0, "the main mixer was built", file: file, line: line)
        XCTAssertEqual(prepares, 0, "the engine was prepared", file: file, line: line)
        XCTAssertEqual(stops, 0, "an engine that never rendered was stopped", file: file, line: line)
    }
}

/// Builds fake capture graphs that share one configuration, and records every
/// engine it built so tests can inspect each rendering lifetime.
private final class FakeCaptureEngineFactory {
    var hardware = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    var nodeOutput: AVAudioFormat?
    /// Errors thrown by successive start() calls across all engines.
    var startFailures: [Error] = []
    private(set) var engines: [FakeCaptureEngine] = []

    func make() -> VoiceCaptureEngine {
        let engine = FakeCaptureEngine(factory: self)
        engines.append(engine)
        return engine
    }

    fileprivate func nextStartFailure() -> Error? {
        startFailures.isEmpty ? nil : startFailures.removeFirst()
    }
}

private final class FakeCaptureEngine: VoiceCaptureEngine {
    private unowned let factory: FakeCaptureEngineFactory
    private(set) var isRunning = false
    private(set) var hasTap = false
    private(set) var installedTapFormats: [AVAudioFormat?] = []
    private(set) var tapBlock: AVAudioNodeTapBlock?

    init(factory: FakeCaptureEngineFactory) { self.factory = factory }

    var hardwareInputFormat: AVAudioFormat { factory.hardware }
    var inputNodeOutputFormat: AVAudioFormat { factory.nodeOutput ?? factory.hardware }

    func installInputTap(bufferSize: AVAudioFrameCount, format: AVAudioFormat?, block: @escaping AVAudioNodeTapBlock) {
        installedTapFormats.append(format)
        tapBlock = block
        hasTap = true
    }

    func removeInputTap() { hasTap = false }
    func prepare() {}
    /// Tests post the engine's configuration change with the fake itself.
    var configurationChangeSource: AnyObject? { self }

    func start() throws {
        if let failure = factory.nextStartFailure() { throw failure }
        isRunning = true
    }

    func stop() { isRunning = false }
}
