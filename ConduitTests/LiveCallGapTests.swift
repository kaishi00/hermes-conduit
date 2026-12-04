//
//  LiveCallGapTests.swift
//  ConduitTests
//
//  Issue 3874: what the user says while a live call reconnects reaches the
//  model once it's back, and a cue plays on the drop.
//

import XCTest
@testable import Conduit

@MainActor
final class FakeLiveCallGapTranscriber: LiveCallGapTranscribing {
    var words: String?
    private(set) var heard: [VoiceCapturedAudio] = []
    func transcribe(_ audio: VoiceCapturedAudio) async -> String? {
        heard.append(audio)
        return words
    }
}

@MainActor
private func settle(until done: () -> Bool, limit: Duration = .seconds(5)) async {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while !done(), ContinuousClock.now < deadline { await Task.yield() }
}

/// Half a second of 16 kHz PCM16 at `level`.
private func chunk(level: Int16, seconds: Double = 0.5) -> Data {
    let count = Int(LiveCallGapRecorder.sampleRate * seconds)
    var samples = [Int16](repeating: 0, count: count)
    for index in samples.indices where index % 2 == 0 { samples[index] = level }
    return samples.withUnsafeBufferPointer { Data(buffer: $0) }
}

@MainActor
final class LiveCallGapTests: XCTestCase {
    // MARK: The recorder

    func testTheRecorderKeepsSpeechAndDropsSilence() {
        let recorder = LiveCallGapRecorder()
        recorder.append(chunk(level: 8_000))
        XCTAssertNil(recorder.finish(), "nothing is kept before a drop")

        recorder.begin()
        recorder.append(chunk(level: 40))
        XCTAssertNil(recorder.finish(), "road noise holds no words")

        recorder.begin()
        recorder.append(chunk(level: 8_000))
        recorder.append(chunk(level: 40))
        let audio = recorder.finish()
        XCTAssertEqual(audio?.sampleRate, 16_000)
        XCTAssertEqual(audio?.duration ?? 0, 1, accuracy: 0.01)
        XCTAssertEqual(audio?.wavData.prefix(4), Data("RIFF".utf8))
        XCTAssertFalse(recorder.isRecording)
    }

    func testTheRecorderKeepsTheStartOfALongGap() {
        let recorder = LiveCallGapRecorder()
        recorder.begin()
        for _ in 0..<130 { recorder.append(chunk(level: 8_000)) }
        XCTAssertEqual(recorder.finish()?.duration ?? 0, LiveCallGapRecorder.maximumSeconds, accuracy: 0.01)
    }

    func testTheNoteQuotesTheWordsWithoutClosingItself() {
        let note = LiveCallGap.note("take [the] \"next\" exit")
        XCTAssertTrue(note.hasPrefix("[While the connection was down"))
        XCTAssertTrue(note.contains("take (the) 'next' exit"))
        XCTAssertEqual(note.filter { $0 == "]" }.count, 1)
    }

    // MARK: Gemini, Qwen, Grok and Local Live

    private func makeLiveController() -> (GeminiLiveConversationController, FakeGeminiLiveSessionControl, FakeGeminiLiveInput, FakeLiveCallGapTranscriber) {
        let session = FakeGeminiLiveSessionControl()
        let input = FakeGeminiLiveInput()
        let tokens = FakeGeminiLiveTokens()
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            tools: GeminiLiveToolBridge(supervisor: supervisor),
            input: input,
            output: FakeGeminiLiveOutput(),
            routePolicy: { .fullDuplex },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            notificationCenter: NotificationCenter()
        )
        let transcriber = FakeLiveCallGapTranscriber()
        controller.gapTranscriber = transcriber
        return (controller, session, input, transcriber)
    }

    func testALiveCallGivesTheModelWhatWasSaidWhileItReconnected() async {
        let (controller, session, input, transcriber) = makeLiveController()
        var cues = 0
        controller.playDropCue = { cues += 1 }
        transcriber.words = "take the next exit"
        await controller.start()
        session.becomeReady()

        session.isReady = false
        session.onStateChange?(.reconnecting)
        // A failed retry within the same drop plays no second cue.
        session.onStateChange?(.reconnecting)
        XCTAssertEqual(cues, 1)
        input.onChunk?(chunk(level: 8_000))
        XCTAssertTrue(session.sent.isEmpty, "nothing goes out while reconnecting")

        session.becomeReady()
        await settle(until: { controller.pendingTextTurnCountForTesting > 0 })
        controller.flushPendingTextIfIdle()
        XCTAssertEqual(transcriber.heard.count, 1)
        XCTAssertEqual(session.textTurns.last, LiveCallGap.note("take the next exit"))
        XCTAssertEqual(controller.transcript.last?.text, "take the next exit")
        XCTAssertEqual(controller.transcript.last?.speaker, .user)
        controller.stop()
    }

    func testALiveCallKeepsNothingWhileMutedOrWhenNothingWasTranscribed() async {
        let (controller, session, input, transcriber) = makeLiveController()
        controller.playDropCue = {}
        await controller.start()
        session.becomeReady()

        controller.setMicrophoneMuted(true)
        session.isReady = false
        session.onStateChange?(.reconnecting)
        input.onChunk?(chunk(level: 8_000))
        session.becomeReady()
        await settle(until: { false }, limit: .milliseconds(50))
        XCTAssertTrue(transcriber.heard.isEmpty, "a muted user wasn't recorded")

        controller.setMicrophoneMuted(false)
        session.isReady = false
        session.onStateChange?(.reconnecting)
        input.onChunk?(chunk(level: 8_000))
        session.becomeReady()
        await settle(until: { transcriber.heard.count == 1 })
        await settle(until: { false }, limit: .milliseconds(50))
        XCTAssertEqual(controller.pendingTextTurnCountForTesting, 0, "no words, no note")
        controller.stop()
    }

    // MARK: GPT-Live

    func testGPTLiveRecordsWhileReconnectingThenHandsTheMicrophoneBack() async {
        let first = FakeGPTLiveSessionControl()
        let second = FakeGPTLiveSessionControl()
        var sessions = [first, second]
        let gapInput = FakeGeminiLiveInput()
        let transcriber = FakeLiveCallGapTranscriber()
        transcriber.words = "take the next exit"
        let client = FakeGPTLiveClient()
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in sessions.removeFirst() },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: supervisor,
            requestPermission: { true },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            reconnectDelay: { _ in }
        )
        var cues = 0
        controller.playDropCue = { cues += 1 }
        controller.makeGapInput = { gapInput }
        controller.gapTranscriber = transcriber
        await controller.start()
        first.becomeReady()

        first.onStateChange?(.dropped)
        XCTAssertEqual(cues, 1)
        XCTAssertTrue(gapInput.running, "the phone records while the call is down")
        gapInput.onChunk?(chunk(level: 8_000))
        await settle(until: { second.started == 1 })

        second.becomeReady()
        XCTAssertFalse(gapInput.running, "the microphone goes back to the call")
        XCTAssertEqual(second.audioResumed, 1)
        await settle(until: { !second.speakable.isEmpty })
        XCTAssertEqual(second.speakable.map(\.text), [GPTLiveConversationController.rejoinNote(saidMeanwhile: "take the next exit")])
        XCTAssertEqual(controller.transcript.last?.text, "take the next exit")
        controller.stop()
    }

    func testGPTLiveSaysTheWordsWereLostWhenNothingWasRecorded() async {
        let first = FakeGPTLiveSessionControl()
        let second = FakeGPTLiveSessionControl()
        var sessions = [first, second]
        let client = FakeGPTLiveClient()
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        let controller = GPTLiveConversationController(
            makeSession: { _ in sessions.removeFirst() },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: supervisor,
            requestPermission: { true },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            reconnectDelay: { _ in }
        )
        let gapInput = FakeGeminiLiveInput()
        gapInput.startError = VoiceAudioError.microphonePermissionDenied
        controller.playDropCue = {}
        controller.makeGapInput = { gapInput }
        await controller.start()
        first.becomeReady()
        first.onStateChange?(.dropped)
        await settle(until: { second.started == 1 })
        second.becomeReady()
        XCTAssertEqual(second.speakable.map(\.text), [GPTLiveConversationController.rejoinNote])
        controller.stop()
    }
}
