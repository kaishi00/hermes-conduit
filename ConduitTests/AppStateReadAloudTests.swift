//
//  AppStateReadAloudTests.swift
//  Conduit
//
//  AppState-level regression coverage for audio ownership between the two
//  playback owners: the voice conversation controller and the manual read
//  aloud controller. Each owns a separate playback instance over the same
//  AVSpeech infrastructure, so AppState enforces mutual exclusion in both
//  directions — these tests pin that contract at the integration level
//  rather than in the isolated controller unit tests.
//

import XCTest
@testable import Conduit

@MainActor
final class AppStateReadAloudTests: XCTestCase {
    func testStartingReadAloudStopsInFlightSpeechTest() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")

        // The user started the Settings TTS test and navigated away while it
        // was still speaking: the voice controller's own playback instance
        // is live.
        let speechTest = Task {
            await harness.voiceController.runSpeechTest(
                text: "Conduit voice is ready for this profile."
            )
        }
        await awaitUntil("the speech test to start speaking") {
            harness.voiceController.state == .speaking
        }
        XCTAssertTrue(harness.voicePlayback.isPlaying)

        // The user taps Read Aloud on an assistant response.
        harness.appState.toggleReadAloud(message: messageA)

        // Synchronous at the call site: the voice controller is fully stopped
        // before the manual playback task has even started.
        XCTAssertFalse(harness.voicePlayback.isPlaying)
        XCTAssertEqual(harness.voiceController.state, .idle)
        XCTAssertEqual(harness.readAloudController.state, .preparing(messageID: "msg-a"))

        await awaitUntil("read aloud to reach playing") {
            harness.readAloudController.state == .playing(messageID: "msg-a")
        }
        XCTAssertTrue(harness.readAloudPlayback.isPlaying)
        XCTAssertEqual(harness.voiceGateway.streams[0].cancelCount, 1)

        // The interrupted test settles as a failure, never a success.
        let result = await speechTest.value
        XCTAssertFalse(result.passed, "A cancelled speech test must not report success")

        harness.readAloudController.stop()
    }

    func testATypedTurnIsReportedHeardOnlyWhileAReadingCouldStart() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        XCTAssertNil(app.readAloudUnavailableReason)
        XCTAssertFalse(app.messageTurnSurface(spoken: false).heard, "the setting is off")

        app.appDefaults.set(true, forKey: ReadRepliesAloud.preferenceKey)
        XCTAssertTrue(app.messageTurnSurface(spoken: false).heard)
        XCTAssertFalse(app.messageTurnSurface(spoken: true).heard, "a spoken turn is heard anyway")

        app.isNativeHermesCallActive = true
        XCTAssertFalse(app.messageTurnSurface(spoken: false).heard, "nothing reads it during a call")
        app.isNativeHermesCallActive = false

        harness.readAloudController.setForegroundActive(false)
        XCTAssertFalse(app.messageTurnSurface(spoken: false).heard, "nothing starts off screen")
        harness.readAloudController.setForegroundActive(true)
        XCTAssertTrue(app.messageTurnSurface(spoken: false).heard)
    }

    func testReadAloudIsRefusedDuringAGuestsCall() throws {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let audio = VoiceAudioSessionCoordinator.shared, ownCall = audio.isOwnCallOn
        audio.isOwnCallOn = { false }
        defer { audio.isOwnCallOn = ownCall }
        XCTAssertNil(harness.appState.readAloudUnavailableReason)
        let call = try XCTUnwrap(audio.claimGuestCall {})
        XCTAssertEqual(harness.appState.readAloudUnavailableReason, "Read aloud can't play during a call.")
        audio.releaseGuestCall(call)
        XCTAssertNil(harness.appState.readAloudUnavailableReason)
    }

    func testReadAloudIsRefusedDuringACallFromHermes() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")
        XCTAssertNil(harness.appState.readAloudUnavailableReason)
        let voiceStops = harness.voicePlayback.stopCount

        // Issue 1770: a call's microphone would hear Read Aloud as the user.
        harness.appState.isNativeHermesCallActive = true
        harness.appState.toggleReadAloud(message: messageA)

        XCTAssertEqual(harness.appState.readAloudUnavailableReason, "Read aloud can't play during a call.")
        XCTAssertEqual(harness.appState.errorMessage, "Read aloud can't play during a call.")
        XCTAssertEqual(harness.readAloudController.state, .idle)
        XCTAssertEqual(harness.readAloudGateway.openCount, 0)
        XCTAssertEqual(harness.voicePlayback.stopCount, voiceStops, "the call's voice is left alone")
        // The gateway stays: the refusal is about the call, not Hermes.
        harness.appState.refreshReadAloudGateway()
        XCTAssertNotNil(harness.appState.messageReadAloudController.gateway)

        harness.appState.isNativeHermesCallActive = false
        XCTAssertNil(harness.appState.readAloudUnavailableReason)
    }

    func testACallFromHermesStartingEndsAReadingStillOpening() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")
        harness.appState.toggleReadAloud(message: messageA)
        XCTAssertEqual(harness.readAloudController.state, .preparing(messageID: "msg-a"))

        // Issue 1770: it holds no audio yet, so CallKit wouldn't interrupt it.
        harness.appState.setNativeHermesCallActive(true)

        XCTAssertEqual(harness.readAloudController.state, .idle)
        harness.appState.setNativeHermesCallActive(false)
    }

    func testSpeechTestsRefuseToRunDuringACall() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        harness.appState.isNativeHermesCallActive = true

        let speech = await harness.appState.runVoiceTTSTest()
        let transcription = await harness.appState.runVoiceASRTest()

        XCTAssertFalse(speech.passed)
        XCTAssertFalse(transcription.passed)
        XCTAssertEqual(speech, .failure("End the call to run this test."))
        harness.appState.isNativeHermesCallActive = false
    }

    /// Issue 5291: the gateway stays through a drop, but not its word that
    /// Hermes can't speak, which may have been the connection's doing.
    func testAReconnectLetsHermesSpeakAgain() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        let gateway = HermesVoiceGateway(
            bridge: harness.bridge,
            baseURL: "https://example.com",
            profile: app.activeProfile,
            profileParameter: app.notifierPlugin.dashboardProfileParameter
        )
        harness.readAloudController.setGateway(gateway)
        let round = gateway.hermesSpeechRound
        gateway.noteHermesSpeechFailed(in: round)
        app.refreshReadAloudGateway()
        XCTAssertTrue(gateway.hermesSpeechFailed, "Nothing dropped")

        app.isConnected = false
        await app.refreshVoiceCapabilities()
        XCTAssertTrue(harness.readAloudController.gateway === gateway)

        // The reconnect's voice check turns voice back on first.
        app.isConnected = true
        app.isVoiceEnabled = true
        app.refreshReadAloudGateway()
        XCTAssertTrue(harness.readAloudController.gateway === gateway)
        XCTAssertFalse(gateway.hermesSpeechFailed)
        // A reading begun before the drop fails only now.
        gateway.noteHermesSpeechFailed(in: round)
        XCTAssertFalse(gateway.hermesSpeechFailed)
    }

    /// Issue 5291: the chat's socket dropping says nothing about the audio
    /// already here, nor about whose voice reads the profile's replies.
    func testAConnectionDropLeavesReadAloudPlayingInHermesVoice() async {
        var snapshot = ttsOnlySnapshot
        snapshot.selectedTTSProvider = "openai"
        let harness = makeHarness(snapshot: snapshot)
        let app = harness.appState
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")
        XCTAssertEqual(app.voiceSpeechOutput, .hermes)
        app.toggleReadAloud(message: messageA)
        await awaitUntil("read aloud to reach playing") {
            harness.readAloudController.state == .playing(messageID: "msg-a")
        }

        app.isConnected = false
        await app.refreshVoiceCapabilities()

        XCTAssertEqual(harness.readAloudController.state, .playing(messageID: "msg-a"))
        XCTAssertTrue(harness.readAloudPlayback.isPlaying)
        XCTAssertNotNil(app.readAloudUnavailableReason, "a new reading waits for the connection")

        // Back, before the voice check answers: still Hermes' voice.
        app.isConnected = true
        XCTAssertEqual(app.voiceSpeechOutput, .hermes)
        XCTAssertTrue(harness.readAloudController.gateway === harness.readAloudGateway)

        // Another profile's voice isn't this answer's to give.
        app.isConnected = false
        app.setActiveProfileForTesting("work")
        await app.refreshVoiceCapabilities()
        XCTAssertEqual(harness.readAloudController.state, .idle)
        XCTAssertNil(harness.readAloudController.gateway)
        XCTAssertEqual(app.voiceSpeechOutput, .onDevice)
    }

    func testStoppingActiveReadAloudDoesNotResetVoiceController() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")

        harness.appState.toggleReadAloud(message: messageA)
        await awaitUntil("read aloud to reach playing") {
            harness.readAloudController.state == .playing(messageID: "msg-a")
        }
        // The start path already stopped the (idle) voice controller once;
        // the stop-only path must add no further reset.
        let voiceStopsAfterStart = harness.voicePlayback.stopCount
        XCTAssertGreaterThanOrEqual(voiceStopsAfterStart, 1)
        let voiceStateAfterStart = harness.voiceController.state

        harness.appState.toggleReadAloud(message: messageA)

        XCTAssertEqual(harness.readAloudController.state, .idle)
        XCTAssertFalse(harness.readAloudPlayback.isPlaying)
        XCTAssertEqual(harness.voicePlayback.stopCount, voiceStopsAfterStart)
        XCTAssertEqual(harness.voiceController.state, voiceStateAfterStart)
    }

    func testReadAloudTakeoverBetweenMessagesStillWorks() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")
        let messageB = ChatMessage(id: "msg-b", role: .assistant, content: "Response B", timestamp: "2")

        harness.appState.toggleReadAloud(message: messageA)
        await awaitUntil("read aloud to play message A") {
            harness.readAloudController.state == .playing(messageID: "msg-a")
        }
        XCTAssertEqual(harness.readAloudGateway.openCount, 1)

        harness.appState.toggleReadAloud(message: messageB)
        await awaitUntil("read aloud to play message B") {
            harness.readAloudController.state == .playing(messageID: "msg-b")
        }

        XCTAssertEqual(harness.readAloudGateway.openCount, 2)
        XCTAssertEqual(harness.readAloudGateway.streams[0].cancelCount, 1)
        XCTAssertTrue(harness.readAloudPlayback.isPlaying)

        harness.readAloudController.stop()
    }

    func testRunningASRTestStopsActiveReadAloudBeforeCapabilityRefresh() async {
        // The ASR test claims conversation-capture session ownership, so it
        // must stop a still-playing read aloud first — the mirror of
        // testStartingReadAloudStopsInFlightSpeechTest.
        let recorder = CallOrderRecorder()
        let harness = makeHarness(
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: true,
                supportsSpeech: true,
                unavailableReason: nil
            ),
            orderRecorder: recorder
        )
        harness.appState.voiceCapabilityRequesterForTesting = RecordingCapabilityRequester(recorder: recorder)
        let messageA = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")

        harness.appState.toggleReadAloud(message: messageA)
        await awaitUntil("read aloud to reach playing") {
            harness.readAloudController.state == .playing(messageID: "msg-a")
        }
        XCTAssertTrue(harness.readAloudPlayback.isPlaying)

        // The transcription outcome itself depends on the configured provider
        // and is deliberately not asserted. The ownership contract is fully
        // deterministic: during the ASR test the playing read aloud is
        // stopped (releasing its standalone lease) BEFORE the capability
        // refresh begins. The refresh's incidental teardown would otherwise
        // stop the read aloud only after the reload — so deleting the
        // production stop line flips the ordering assertion below.
        let eventBaseline = recorder.events.count
        _ = await harness.appState.runVoiceASRTest()
        let asrTestEvents = Array(recorder.events.dropFirst(eventBaseline))

        XCTAssertTrue(asrTestEvents.contains("readAloudStopped"), "a playing read aloud must be stopped by the ASR test")
        XCTAssertFalse(harness.readAloudPlayback.isPlaying)
        XCTAssertEqual(harness.readAloudController.state, .idle)
        XCTAssertLessThan(
            asrTestEvents.firstIndex(of: "readAloudStopped") ?? Int.max,
            asrTestEvents.firstIndex(of: "capabilityReloadStarted") ?? Int.max,
            "read aloud must stop before the capability refresh begins"
        )
    }

    func testChoosingASpeechOutputGivesReadAloudAFreshGateway() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        XCTAssertTrue(harness.appState.setVoiceSpeechOutput(.hermes))
        let first = harness.appState.messageReadAloudController.gateway
        XCTAssertNotNil(first)

        // A kept gateway may have given up on Hermes speech; choosing Hermes
        // again must not keep that one.
        XCTAssertTrue(harness.appState.setVoiceSpeechOutput(.hermes))
        let second = harness.appState.messageReadAloudController.gateway
        XCTAssertNotNil(second)
        XCTAssertFalse(first === second)
    }

    func testTTSOnlyAvailabilityIsIndependentOfTranscription() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)

        // TTS without any STT capability is exactly the case read aloud must
        // support.
        XCTAssertNil(harness.appState.readAloudUnavailableReason)

        let sttOnly = VoiceCapabilitySnapshot(
            isGatewayConnected: true,
            supportsTranscription: true,
            supportsSpeech: false,
            unavailableReason: "no TTS provider configured"
        )
        harness.appState.installVoiceCapabilityStateForTesting(
            bridge: harness.bridge,
            snapshot: sttOnly,
            isVoiceEnabled: true,
            speechOutput: .hermes
        )
        XCTAssertEqual(
            harness.appState.readAloudUnavailableReason,
            "This Hermes profile has no ready text-to-speech provider. Set one up in Settings > Voice."
        )

        harness.appState.installVoiceCapabilityStateForTesting(
            bridge: harness.bridge,
            snapshot: ttsOnlySnapshot,
            isVoiceEnabled: false
        )
        XCTAssertEqual(
            harness.appState.readAloudUnavailableReason,
            "Voice is off for this profile. Turn on \"Enable voice on this device\" in Settings > Voice."
        )

        harness.appState.installVoiceCapabilityStateForTesting(
            bridge: harness.bridge,
            snapshot: ttsOnlySnapshot,
            isVoiceEnabled: true
        )
        harness.appState.isConnected = false
        XCTAssertEqual(
            harness.appState.readAloudUnavailableReason,
            "Connect to Hermes before reading responses aloud."
        )
    }

    private var ttsOnlySnapshot: VoiceCapabilitySnapshot {
        VoiceCapabilitySnapshot(
            isGatewayConnected: true,
            supportsTranscription: false,
            supportsSpeech: true,
            unavailableReason: nil
        )
    }

    private func makeHarness(
        snapshot: VoiceCapabilitySnapshot,
        orderRecorder: CallOrderRecorder? = nil
    ) -> Harness {
        let defaults = makeScratchDefaults("AppStateReadAloudTests")

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true

        let voicePlayback = MockVoicePlayback()
        let voiceGateway = MockVoiceGateway(pausesAfterEmission: true)
        let voiceController = VoiceConversationController(
            capture: MockVoiceCapture(),
            playback: voicePlayback,
            deviceTranscriber: MockVoiceTranscriber(),
            gateway: voiceGateway,
            submit: { _ in false },
            interrupt: { true }
        )
        appState.voiceConversationController = voiceController

        let readAloudPlayback = MockVoicePlayback()
        readAloudPlayback.orderRecorder = orderRecorder
        let readAloudGateway = MockVoiceGateway(pausesAfterEmission: true)
        let readAloudController = MessageReadAloudController(
            playback: readAloudPlayback,
            gateway: readAloudGateway,
            reportError: { _ in }
        )
        appState.messageReadAloudController = readAloudController

        let bridge = DashboardTicketBridge(baseURL: "https://example.com")
        appState.installVoiceCapabilityStateForTesting(
            bridge: bridge,
            snapshot: snapshot,
            isVoiceEnabled: true
        )

        return Harness(
            appState: appState,
            bridge: bridge,
            voiceController: voiceController,
            voicePlayback: voicePlayback,
            voiceGateway: voiceGateway,
            readAloudController: readAloudController,
            readAloudPlayback: readAloudPlayback,
            readAloudGateway: readAloudGateway
        )
    }

    private func awaitUntil(
        _ description: String,
        timeout: TimeInterval = 2.0,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for \(description)")
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private struct Harness {
    let appState: AppState
    let bridge: DashboardTicketBridge
    let voiceController: VoiceConversationController
    let voicePlayback: MockVoicePlayback
    let voiceGateway: MockVoiceGateway
    let readAloudController: MessageReadAloudController
    let readAloudPlayback: MockVoicePlayback
    let readAloudGateway: MockVoiceGateway
}

/// Records ownership-relevant events from the injected mocks and test
/// stubs so tests can assert ordering (e.g. read aloud stops before the
/// capability refresh begins) hermetically. Tests snapshot `events.count`
/// at a phase boundary and only inspect events after it.
@MainActor
private final class CallOrderRecorder {
    private(set) var events: [String] = []

    func record(_ event: String) { events.append(event) }
}

/// Throws without touching the network, so the capability refresh in tests
/// is hermetic while still recording when it begins.
@MainActor
private final class RecordingCapabilityRequester: VoiceConfigurationRequesting {
    let recorder: CallOrderRecorder

    init(recorder: CallOrderRecorder) { self.recorder = recorder }

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        recorder.record("capabilityReloadStarted")
        throw URLError(.unsupportedURL)
    }
}

@MainActor
private final class MockVoiceCapture: AudioCaptureService {
    let events: AsyncStream<VoiceCaptureEvent>
    let captureGeneration: UInt64 = 0

    init() {
        events = AsyncStream { _ in }
    }

    func requestPermission() async -> Bool { true }
    func startListening(includePreRoll: Bool) throws {}
    func beginBargeInMonitoring() throws {}
    func pause() {}
    func holdForPlayback() {}
    var isHeldForPlayback: Bool { false }
    func resume() throws {}
    func finishUtterance() throws -> VoiceCapturedAudio {
        VoiceCapturedAudio(wavData: Data(), pcm16Data: Data(), sampleRate: 16_000, duration: 0)
    }
    func stop() {}
}

@MainActor
private final class MockVoicePlayback: SpeechPlaybackService {
    var isPlaying = false
    var ownershipIntent: VoiceAudioIntent = .standalonePlayback
    private(set) var stopCount = 0
    /// When set, records "readAloudStopped" so tests can assert ordering
    /// against other ownership events.
    var orderRecorder: CallOrderRecorder?

    func start(sampleRate: Double) throws { isPlaying = true }
    func enqueuePCM16(_ data: Data, sampleRate: Double) throws -> Int { data.count / 2 }
    func playEncodedAudioData(_ data: Data) async throws { isPlaying = true }
    func finish() throws {}
    func drain() async { isPlaying = false }
    func stop() {
        isPlaying = false
        stopCount += 1
        orderRecorder?.record("readAloudStopped")
    }
}

@MainActor
private final class MockVoiceTranscriber: DeviceSpeechTranscriptionService {
    func requestPermission() async -> Bool { true }
    func transcribe(_ audio: VoiceCapturedAudio) async throws -> String { "transcript" }
    func cancel() {}
}

@MainActor
private final class MockVoiceGateway: VoiceGatewayService {
    let profile: String
    private(set) var openCount = 0
    private(set) var streams: [MockVoiceStream] = []
    private let pausesAfterEmission: Bool

    init(pausesAfterEmission: Bool, profile: String = "default") {
        self.pausesAfterEmission = pausesAfterEmission
        self.profile = profile
    }

    func transcribe(_ audio: VoiceCapturedAudio) async throws -> String { "transcript" }

    func openSpeechStream(
        onStart: @escaping @MainActor (Double) throws -> Void,
        onPCM16: @escaping @MainActor (Data, Double) throws -> Void,
        onEncodedAudio: @escaping @MainActor (Data) async throws -> Void
    ) async throws -> VoiceSpeechStream {
        openCount += 1
        let stream = MockVoiceStream(pausesAfterEmission: pausesAfterEmission)
        streams.append(stream)
        try onStart(24_000)
        try onPCM16(Data(repeating: 1, count: 8), 24_000)
        return stream
    }
}

@MainActor
private final class MockVoiceStream: VoiceSpeechStream {
    private(set) var appended: [String] = []
    private(set) var cancelCount = 0
    private let pausesAfterEmission: Bool
    private var appendContinuation: CheckedContinuation<Void, Error>?
    private var isCancelled = false

    init(pausesAfterEmission: Bool) { self.pausesAfterEmission = pausesAfterEmission }

    func append(_ text: String) async throws {
        appended.append(text)
        guard pausesAfterEmission else { return }
        if isCancelled { throw URLError(.cancelled) }
        try await withCheckedThrowingContinuation { continuation in
            appendContinuation = continuation
            if isCancelled {
                appendContinuation = nil
                continuation.resume(throwing: URLError(.cancelled))
            }
        }
    }

    func finish() async throws -> Bool { true }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        cancelCount += 1
        let continuation = appendContinuation
        appendContinuation = nil
        continuation?.resume(throwing: URLError(.cancelled))
    }
}

// MARK: - Room bots' own voices

extension AppStateReadAloudTests {
    func testABotsMessageSpeaksAsItsOwnProfile() {
        XCTAssertEqual(AppState.readAloudSpeaker(" atlas ", activeProfile: "default"), "atlas")
        // The active profile, or no profile, keeps the active gateway.
        XCTAssertNil(AppState.readAloudSpeaker("Default", activeProfile: "default"))
        XCTAssertNil(AppState.readAloudSpeaker("  ", activeProfile: "default"))
        XCTAssertNil(AppState.readAloudSpeaker(nil, activeProfile: "default"))
    }

    func testAKeptBotGatewayLastsOnlyWhileTheSameProfileIsActive() {
        let speaker = (profile: "atlas", activeProfile: "default")
        // A capability refresh keeps the bot's gateway mid-message.
        XCTAssertEqual(AppState.readAloudKeptProfile(speaker: speaker, activeProfile: "default"), "atlas")
        // After a profile switch it is rebuilt for the new active profile.
        XCTAssertEqual(AppState.readAloudKeptProfile(speaker: speaker, activeProfile: "work"), "work")
        XCTAssertEqual(AppState.readAloudKeptProfile(speaker: nil, activeProfile: "default"), "default")
    }

    func testRoomBotReadSpeaksAsItsProfileUntilAChatReadTakesItBack() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        var built: [String] = []
        harness.appState.readAloudGatewayFactoryForTesting = { profile in
            built.append(profile)
            return MockVoiceGateway(pausesAfterEmission: true, profile: profile)
        }

        harness.appState.toggleReadAloud(messageID: "room:r:e1", content: "Hello from Atlas", speakingAs: "atlas")
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "atlas")
        let botGateway = harness.readAloudController.gateway
        await awaitUntil("the bot's read to play") {
            harness.readAloudController.state == .playing(messageID: "room:r:e1")
        }

        // A capability refresh keeps the bot's gateway, so it isn't cut off.
        harness.appState.refreshReadAloudGateway()
        XCTAssertTrue(harness.readAloudController.gateway === botGateway)
        XCTAssertEqual(harness.readAloudController.state, .playing(messageID: "room:r:e1"))

        // The same bot again reuses it; the active profile's own id doesn't
        // build a second gateway for itself.
        harness.appState.toggleReadAloud(messageID: "room:r:e2", content: "More", speakingAs: "atlas")
        XCTAssertTrue(harness.readAloudController.gateway === botGateway)
        harness.appState.toggleReadAloud(messageID: "room:r:e3", content: "Me", speakingAs: "Default")
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "default")

        // A chat read speaks as the active profile.
        harness.appState.toggleReadAloud(messageID: "room:r:e1", content: "Hello from Atlas", speakingAs: "atlas")
        let message = ChatMessage(id: "msg-a", role: .assistant, content: "Response A", timestamp: "1")
        harness.appState.toggleReadAloud(message: message)
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "default")
        XCTAssertEqual(built, ["atlas", "default", "atlas", "default"])

        harness.readAloudController.stop()
    }

    /// Issue 2768: a Bot Chat's message is read in its bot's voice, not the
    /// active profile's, from the button and from Read replies aloud.
    func testABotChatsRepliesSpeakAsItsBotWhicheverProfileIsActive() async {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        var built: [String] = []
        app.readAloudGatewayFactoryForTesting = { profile in
            built.append(profile)
            return MockVoiceGateway(pausesAfterEmission: true, profile: profile)
        }
        app.botChatSessionProfiles["bot-chat"] = "atlas"
        app.activeSessionId = "bot-chat"
        XCTAssertEqual(app.openChatReadAloudSpeaker, "atlas")

        // The button.
        let message = ChatMessage(id: "msg-a", role: .assistant, content: "Hello from Atlas", timestamp: "1")
        app.toggleReadAloud(message: message)
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "atlas")
        harness.readAloudController.stop()

        // A workspace chat takes the active profile's voice back.
        app.activeSessionId = "workspace-chat"
        XCTAssertNil(app.openChatReadAloudSpeaker)
        app.toggleReadAloud(message: ChatMessage(id: "msg-b", role: .assistant, content: "Hello", timestamp: "2"))
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "default")
        harness.readAloudController.stop()

        // Read replies aloud, back in the Bot Chat.
        app.appDefaults.set(true, forKey: ReadRepliesAloud.preferenceKey)
        app.activeSessionId = "bot-chat"
        app.notifyVoiceAssistant(.started(sessionID: "bot-chat"))
        app.notifyVoiceAssistant(.delta(sessionID: "bot-chat", text: "Here is the plan for today, step by step. "))
        app.notifyVoiceAssistant(.completed(sessionID: "bot-chat", content: nil, alreadyShown: true))
        await awaitUntil("the followed reply to read in the bot's voice") {
            harness.readAloudController.gateway?.profile == "atlas" && built.count == 3
        }
        XCTAssertEqual(built, ["atlas", "default", "atlas"])
        harness.readAloudController.stop()
    }

    /// Issue 5308: an Inbox report is read from its page, its title and text
    /// but not its links, in the active profile's voice, and a second tap
    /// stops it.
    func testAnInboxReportReadsItsTitleAndTextButNotItsLinks() async throws {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        // The active profile's gateway, which the harness starts with.
        let gateway = harness.readAloudGateway
        app.botChatSessionProfiles["bot-chat"] = "atlas"
        app.activeSessionId = "bot-chat"
        let report = try XCTUnwrap(FeedReport([
            "id": "r_0123456789abcdef", "feed": "f_0123456789ab", "feed_name": "Backups", "title": "Backup failed",
            "body": "The disk is full.\n\n*Run it again after cleaning up.*\n\n*Filed by Hermes*", "by": "hermes",
            "links": [["title": "The log", "url": "https://example.com/log"]],
        ]))
        let row = FeedReportRow(source: FeedSource(profile: "work", label: "Work"), report: report)
        let id = AppState.feedReadAloudID(row)

        app.toggleReadAloud(feedReport: row)
        await awaitUntil("the report to play") { harness.readAloudController.state == .playing(messageID: id) }
        await awaitUntil("the report's words to be sent") { gateway.streams.first?.appended.isEmpty == false }
        XCTAssertTrue(harness.readAloudController.gateway === gateway, "not the open Bot Chat's bot")
        // A line in italics is the report's own words, not a narrated action.
        XCTAssertEqual(gateway.streams.first?.appended,
                       ["Backup failed\n\nThe disk is full.\n\n*Run it again after cleaning up.*"])

        app.toggleReadAloud(feedReport: row)
        XCTAssertEqual(harness.readAloudController.state, .idle)
    }

    /// Issue 5308: a scheduled job's report in a Bot Chat is read from its
    /// card, in the bot's voice, without the path of a file it delivered.
    func testAScheduledReportsCardReadsTheJobAndItsReportAsTheBot() async throws {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        var gateway: MockVoiceGateway?
        app.readAloudGatewayFactoryForTesting = { profile in
            let made = MockVoiceGateway(pausesAfterEmission: true, profile: profile)
            gateway = made
            return made
        }
        app.botChatSessionProfiles["bot-chat"] = "atlas"
        app.activeSessionId = "bot-chat"
        let report = CronBotChatReport(job: "Morning news", report: "*Rain at nine today.*\n@image:/cards/map.png\n@file:output/results.bin")

        app.toggleReadAloud(cronReport: report, messageID: "note-1")
        await awaitUntil("the report to play") { harness.readAloudController.state == .playing(messageID: "note-1") }
        await awaitUntil("the report's words to be sent") { gateway?.streams.first?.appended.isEmpty == false }
        XCTAssertEqual(harness.readAloudController.gateway?.profile, "atlas")
        let said = try XCTUnwrap(gateway?.streams.first?.appended.first)
        XCTAssertEqual(said, "Morning news\n\n*Rain at nine today.*")
        XCTAssertEqual(ReadAloudNowPlaying.title(for: "*End of day totals*\nAll good.", isReport: true), "End of day totals")

        // A chat's reading still says why it failed on the chat's error line.
        app.readAloudFailed("No voice")
        XCTAssertEqual(app.errorMessage, "No voice")
        harness.readAloudController.stop()
    }

    /// Issue 2768: Classic talks in the open chat, so in a Bot Chat it speaks
    /// in the bot's Hermes voice and still listens through the active profile.
    /// Issue 5623: another bot's alert leaves its profile in use. A Bot
    /// Chat's mic stays its bot's: Chat voice button, and who transcribes.
    func testABotChatsMicIsItsBotsWhicheverProfileIsActive() {
        let app = makeHarness(snapshot: ttsOnlySnapshot).appState
        var own = VoiceProfilePreferences()
        own.chatVoiceButton = ChatVoiceButtonAction.voiceMessage.rawValue
        app.saveVoiceProfilePreferences(own, profile: "default")
        app.botChatSessionProfiles["default-bot-chat"] = "default"
        app.botChatSessionProfiles["atlas-bot-chat"] = "atlas"
        func mic() -> String? { ComposerInputs(app, chat: app).chatVoiceButtonOverride }

        app.activeProfile = "atlas"
        app.activeSessionId = "default-bot-chat"
        XCTAssertEqual(mic(), "voice_message", "the default bot's choice, not the profile in use's")
        XCTAssertEqual(app.makeDictationGateway()?.profile, "default")
        XCTAssertEqual(app.voiceMessageProfile(forSession: "default-bot-chat"), "default")

        // The profile in use's own chat, and its own Bot Chat, keep its mic.
        for id in ["atlas-report", "atlas-bot-chat"] {
            app.activeSessionId = id
            XCTAssertNil(mic(), "\(id) follows the app's choice")
            XCTAssertEqual(app.makeDictationGateway()?.profile, "atlas", id)
            XCTAssertEqual(app.voiceMessageProfile(forSession: id), "atlas", id)
        }
        // A message for a chat that was left is still that chat's bot's.
        XCTAssertEqual(app.voiceMessageProfile(forSession: "default-bot-chat"), "default")

        // The other way round: default in use, in atlas's Bot Chat.
        app.activeProfile = "default"
        XCTAssertNil(mic(), "default's choice doesn't reach atlas's chat")
        XCTAssertEqual(app.makeDictationGateway()?.profile, "atlas")
        app.activeSessionId = "workspace-chat"
        XCTAssertEqual(mic(), "voice_message")
        XCTAssertEqual(app.makeDictationGateway()?.profile, "default")

        // A chat whose session was opened for another profile (a voice
        // job's) is that profile's, live and after the send alike.
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://example.com", ticket: "ticket"), profile: "default")
        client.noteSessionProfile("atlas", for: ["job"])
        app.client = client
        app.activeSessionId = "job"
        XCTAssertNil(mic(), "default's choice doesn't reach atlas's job")
        XCTAssertEqual(app.makeDictationGateway()?.profile, "atlas")
        XCTAssertEqual(app.voiceMessageProfile(forSession: "job"), "atlas")
    }

    func testClassicInABotChatSpeaksAsItsBot() {
        let harness = makeHarness(snapshot: ttsOnlySnapshot)
        let app = harness.appState
        app.botChatSessionProfiles["bot-chat"] = "atlas"
        app.activeSessionId = "bot-chat"
        let botGateway = app.makeClassicVoiceGateway()
        XCTAssertEqual(botGateway?.speechProfile, "atlas")
        XCTAssertEqual(botGateway?.profile, "default")

        app.activeSessionId = "workspace-chat"
        let ownGateway = app.makeClassicVoiceGateway()
        XCTAssertEqual(ownGateway?.speechProfile, "default")
        XCTAssertEqual(ownGateway?.profile, "default")
    }
}
