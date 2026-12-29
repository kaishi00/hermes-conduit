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

/// A transcriber whose answers the test gives, in any order.
@MainActor
final class GatedLiveCallGapTranscriber: LiveCallGapTranscribing {
    private var pending: [CheckedContinuation<String?, Never>?] = []
    var waiting: Int { pending.count }
    func transcribe(_ audio: VoiceCapturedAudio) async -> String? {
        await withCheckedContinuation { pending.append($0) }
    }
    func answer(_ index: Int, _ words: String?) {
        pending[index]?.resume(returning: words)
        pending[index] = nil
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

    private func makeLiveController(notificationCenter: NotificationCenter = NotificationCenter(), endPhrases: [String] = []) -> (GeminiLiveConversationController, FakeGeminiLiveSessionControl, FakeGeminiLiveInput, FakeLiveCallGapTranscriber) {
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
            endConversationPhrases: { endPhrases },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            notificationCenter: notificationCenter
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

    /// A request in one drop and a goodbye in the next, on the calls Gemini,
    /// Qwen, Grok and Local Live share: the request still goes, and the call
    /// ends once the model is done with it.
    func testALiveCallGivesTheModelARequestSaidBeforeAGoodbyeInALaterDrop() async {
        let session = FakeGeminiLiveSessionControl()
        let input = FakeGeminiLiveInput()
        let tokens = FakeGeminiLiveTokens()
        var current = Date(timeIntervalSince1970: 1_000)
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            tools: GeminiLiveToolBridge(supervisor: VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))),
            input: input,
            output: FakeGeminiLiveOutput(),
            now: { current },
            routePolicy: { .fullDuplex },
            endConversationPhrases: { ["goodbye"] },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        controller.playDropCue = {}
        let transcriber = FakeLiveCallGapTranscriber()
        controller.gapTranscriber = transcriber
        await controller.start()
        session.becomeReady()
        for words in ["Take the next exit.", "Goodbye."] {
            transcriber.words = words
            session.isReady = false
            session.onStateChange?(.reconnecting)
            input.onChunk?(chunk(level: 8_000))
            session.becomeReady()
            await settle(until: { controller.transcript.last?.text == words })
        }
        XCTAssertFalse(controller.isEnding, "the request hasn't gone yet")
        // At the limit it goes, quiet moment or not, and the call waits for it.
        current += LiveLeaveTaking.answer + 1
        XCTAssertFalse(controller.endIfLeavingIsDue())
        XCTAssertFalse(controller.endIfLeavingIsDue())
        controller.flushPendingTextIfIdle()
        XCTAssertEqual(session.textTurns, [LiveCallGap.note("Take the next exit.")])
        session.onEvent?(.turnComplete)
        // Down again, with nothing said: never ended meanwhile, and the goodbye stands.
        session.isReady = false
        session.onStateChange?(.reconnecting)
        current += 60
        XCTAssertFalse(controller.endIfLeavingIsDue())
        session.becomeReady()
        session.onEvent?(.turnComplete)
        current += LiveLeaveTaking.quiet - 0.5
        XCTAssertFalse(controller.endIfLeavingIsDue(), "it may still hand the request over")
        current += 1
        XCTAssertTrue(controller.endIfLeavingIsDue())
        XCTAssertTrue(controller.isEnding)
        controller.stop()
    }

    /// "Sure." isn't the end of a request: a goodbye in a drop right after
    /// it still leaves the model time to hand the request over.
    func testAGoodbyeRightAfterTheModelsFirstWordStillWaitsForTheRequest() async {
        for quietFor in [1.0, 10] {
            let call = await makeLeavingCall()
            await call.drop(saying: "Take the next exit.")
            call.now += 5
            call.controller.flushPendingTextIfIdle()
            XCTAssertEqual(call.session.textTurns.count, 1)
            call.session.onEvent?(.turnComplete)
            call.now += quietFor
            await call.drop(saying: "Goodbye.")
            guard quietFor < LiveLeaveTaking.quiet else {
                XCTAssertTrue(call.controller.isEnding, "that request was settled long ago")
                call.controller.stop()
                continue
            }
            XCTAssertFalse(call.controller.isEnding)
            call.now += LiveLeaveTaking.quiet - 0.5
            XCTAssertFalse(call.controller.endIfLeavingIsDue())
            call.now += 1
            XCTAssertTrue(call.controller.endIfLeavingIsDue())
            call.controller.stop()
        }
    }

    /// A goodbye still being written when the call drops again never ends it
    /// in the middle of that drop: they may say something else in it.
    func testAGoodbyeWrittenDuringAnotherDropWaitsForTheCallToBeBack() async {
        for next in ["Wait, one more thing.", nil] {
            let call = await makeLeavingCall()
            let transcriber = GatedLiveCallGapTranscriber()
            call.controller.gapTranscriber = transcriber
            call.goDown()
            call.input.onChunk?(chunk(level: 8_000))
            call.session.becomeReady()
            await settle(until: { transcriber.waiting == 1 })
            call.goDown()
            transcriber.answer(0, "Goodbye.")
            await settle(until: { call.controller.transcript.last?.text == "Goodbye." })
            call.now += 60
            XCTAssertFalse(call.controller.endIfLeavingIsDue())
            XCTAssertFalse(call.controller.isEnding)
            if let next {
                call.input.onChunk?(chunk(level: 8_000))
                call.session.becomeReady()
                await settle(until: { transcriber.waiting == 2 })
                transcriber.answer(1, next)
                await settle(until: { call.controller.transcript.last?.text == next })
            } else {
                call.session.becomeReady()
            }
            call.now += LiveLeaveTaking.quiet + 0.5
            XCTAssertEqual(call.controller.endIfLeavingIsDue(), next == nil)
            call.controller.stop()
        }
    }

    func testLiveGoodbyeAfterReconnectWaitsForTheQuietSendAndReply() async {
        let call = await makeLeavingCall()
        defer { call.controller.stop() }
        let request = "Remind me to call the garage."
        await call.drop(saying: request)
        call.session.onEvent?(.inputTranscription("Goodbye."))
        call.now += call.controller.lateEndPhraseDelay
        call.controller.endIfUnansweredGoodbye()
        call.controller.flushPendingTextIfIdle()
        XCTAssertFalse(call.controller.isEnding)
        XCTAssertTrue(call.session.textTurns.isEmpty, "the user hasn't been quiet for two seconds")

        call.now += 1
        call.controller.flushPendingTextIfIdle()
        call.controller.flushPendingTextIfIdle()
        XCTAssertEqual(call.session.textTurns, [LiveCallGap.note(request)])
        // The same goodbye is checked again when this reply finishes.
        call.session.onEvent?(.turnComplete)
        XCTAssertFalse(call.controller.isEnding)
        call.now += LiveLeaveTaking.quiet + 1
        XCTAssertTrue(call.controller.endIfLeavingIsDue())
        XCTAssertEqual(call.session.textTurns.count, 1)
    }

    func testLiveGoodbyeAtTurnCompleteKeepsAMutedRequestAcrossAnotherDrop() async {
        let call = await makeLeavingCall()
        defer { call.controller.stop() }
        call.controller.setSpeakerMuted(true)
        let request = "Check the train."
        await call.drop(saying: request)
        call.session.onEvent?(.inputTranscription("Goodbye."))
        call.session.onEvent?(.outputTranscription("Bye."))
        call.controller.endIfUnansweredGoodbye()
        call.session.onEvent?(.turnComplete)
        XCTAssertFalse(call.controller.isEnding)
        call.goDown()
        call.now += 60
        XCTAssertFalse(call.controller.endIfLeavingIsDue())
        XCTAssertTrue(call.session.textTurns.isEmpty)
        call.session.becomeReady()
        call.now += LiveLeaveTaking.answer + 1
        call.controller.flushPendingTextIfIdle()
        XCTAssertTrue(call.session.textTurns.isEmpty)
        XCTAssertFalse(call.controller.endIfLeavingIsDue())
        XCTAssertEqual(call.session.textTurns, [LiveCallGap.note(request)])
        call.session.onEvent?(.turnComplete)
        call.now += LiveLeaveTaking.quiet + 1
        XCTAssertTrue(call.controller.endIfLeavingIsDue())
    }

    /// Said while the words from the drop are still being written.
    func testLiveGoodbyeWaitsForWordsStillBeingWritten() async {
        // (checked before the words land, what came of them)
        for (checkedFirst, words) in [(true, "Book a table."), (false, "Book a table."), (true, nil)] as [(Bool, String?)] {
            let (call, transcriber) = await makeWritingCall()
            call.session.onEvent?(.inputTranscription("Goodbye."))
            if checkedFirst {
                call.session.onEvent?(.outputTranscription("Bye."))
                call.session.onEvent?(.turnComplete)
                call.now += 60
                XCTAssertFalse(call.controller.endIfLeavingIsDue(), "the words are still to come")
                XCTAssertFalse(call.controller.isEnding)
            }
            transcriber.answer(0, words)
            guard let words else {
                await settle(until: { call.controller.isEnding })
                XCTAssertTrue(call.controller.isEnding, "nothing was asked")
                XCTAssertTrue(call.session.textTurns.isEmpty)
                call.controller.stop()
                continue
            }
            await settle(until: { call.controller.transcript.last?.text == words })
            call.controller.endIfUnansweredGoodbye()
            XCTAssertFalse(call.controller.isEnding)
            call.now += 5
            call.controller.flushPendingTextIfIdle()
            XCTAssertEqual(call.session.textTurns, [LiveCallGap.note(words)])
            // Said again before the answer: it changes nothing.
            call.session.onEvent?(.inputTranscription("Goodbye."))
            call.session.onEvent?(.turnComplete)
            XCTAssertFalse(call.controller.isEnding)
            call.now += LiveLeaveTaking.quiet + 0.5
            XCTAssertTrue(call.controller.endIfLeavingIsDue())
            XCTAssertEqual(call.session.textTurns.count, 1)
            call.controller.stop()
        }
    }

    /// Down again before the words are written: silence leaves the goodbye
    /// standing, more words take it back, and the request goes once.
    func testLiveGoodbyeKeepsWordsStillBeingWrittenOverAnotherDrop() async {
        for next in [nil, "Wait, one more thing."] as [String?] {
            let (call, transcriber) = await makeWritingCall()
            call.session.onEvent?(.inputTranscription("Goodbye."))
            call.session.onEvent?(.turnComplete)
            call.goDown()
            if next != nil { call.input.onChunk?(chunk(level: 8_000)) }
            transcriber.answer(0, "Book a table.")
            await settle(until: { call.controller.transcript.last?.text == "Book a table." })
            call.now += 60
            XCTAssertFalse(call.controller.endIfLeavingIsDue(), "never in the middle of a drop")
            call.session.becomeReady()
            if let next {
                await settle(until: { transcriber.waiting == 2 })
                transcriber.answer(1, next)
                await settle(until: { call.controller.transcript.last?.text == next })
            }
            call.now += 5
            call.controller.flushPendingTextIfIdle()
            XCTAssertEqual(call.session.textTurns, [LiveCallGap.note("Book a table.")])
            call.session.onEvent?(.turnComplete)
            call.now += LiveLeaveTaking.quiet + 0.5
            XCTAssertEqual(call.controller.endIfLeavingIsDue(), next == nil)
            XCTAssertEqual(call.controller.isEnding, next == nil)
            call.controller.stop()
        }
    }

    /// A goodbye they went on from, in a drop still being written or not
    /// checked yet when the call dropped, never ends it over the newer words.
    func testNewerWordsTakeAnUncheckedGoodbyeBack() async {
        let call = await makeLeavingCall()
        let transcriber = GatedLiveCallGapTranscriber()
        call.controller.gapTranscriber = transcriber
        for _ in 0..<2 {
            call.goDown()
            call.input.onChunk?(chunk(level: 8_000))
            call.session.becomeReady()
        }
        await settle(until: { transcriber.waiting == 1 })
        call.session.onEvent?(.inputTranscription("Goodbye."))
        call.goDown()
        call.input.onChunk?(chunk(level: 8_000))
        call.session.becomeReady()
        transcriber.answer(0, "Book a table.")
        await settle(until: { transcriber.waiting == 2 })
        transcriber.answer(1, "For four.")
        await settle(until: { transcriber.waiting == 3 })
        transcriber.answer(2, "Wait, one more thing.")
        await settle(until: { call.controller.transcript.last?.text == "Wait, one more thing." })
        call.session.onEvent?(.turnComplete)
        call.now += 60
        XCTAssertFalse(call.controller.endIfLeavingIsDue())
        XCTAssertFalse(call.controller.isEnding)
        call.controller.stop()
    }

    /// The model closing the call itself waits for the words too, and is
    /// answered so it can take them.
    func testTheModelsOwnEndWaitsForWordsStillBeingWritten() async {
        let (call, transcriber) = await makeWritingCall()
        call.session.onEvent?(.inputTranscription("Okay, goodbye then, talk to you soon."))
        call.session.onEvent?(.toolCall([.init(id: "e1", name: "end_conversation", arguments: [:])]))
        await settle(until: { !call.session.sent.isEmpty })
        XCTAssertTrue("\(call.session.sent)".contains("not_ended"))
        // Their goodbye is written behind it: nothing new.
        call.session.onEvent?(.inputTranscription(" Bye, talk to you soon."))
        XCTAssertFalse(call.controller.isEnding)
        transcriber.answer(0, "Book a table.")
        await settle(until: { call.controller.pendingTextTurnCountForTesting > 0 })
        call.session.onEvent?(.turnComplete)
        call.now += 5
        call.controller.flushPendingTextIfIdle()
        XCTAssertEqual(call.session.textTurns, [LiveCallGap.note("Book a table.")])
        call.session.onEvent?(.turnComplete)
        call.now += LiveLeaveTaking.quiet + 0.5
        XCTAssertTrue(call.controller.endIfLeavingIsDue())
        call.controller.stop()
    }

    /// Said right after the model closed the call itself: no goodbye.
    func testAVetoRightAfterTheModelsOwnEndKeepsTheCall() async {
        let (call, transcriber) = await makeWritingCall()
        call.session.onEvent?(.inputTranscription("I have to go."))
        call.session.onEvent?(.toolCall([.init(id: "e1", name: "end_conversation", arguments: [:])]))
        await settle(until: { !call.session.sent.isEmpty })
        call.now += 1
        call.session.onEvent?(.inputTranscription(" Wait, don't hang up."))
        transcriber.answer(0, "Book a table.")
        await settle(until: { call.controller.pendingTextTurnCountForTesting > 0 })
        call.session.onEvent?(.turnComplete)
        call.now += 5
        call.controller.flushPendingTextIfIdle()
        XCTAssertEqual(call.session.textTurns, [LiveCallGap.note("Book a table.")])
        call.session.onEvent?(.turnComplete)
        call.now += 60
        XCTAssertFalse(call.controller.endIfLeavingIsDue())
        XCTAssertFalse(call.controller.isEnding)
        call.controller.stop()
    }

    func testTalkingOnAfterALiveGoodbyeKeepsTheCallAndEndIsImmediate() async {
        for byHand in [false, true] {
            let (call, transcriber) = await makeWritingCall()
            call.session.onEvent?(.inputTranscription("Goodbye."))
            call.session.onEvent?(.turnComplete)
            if byHand {
                call.controller.requestEnd()
                XCTAssertTrue(call.controller.isEnding, "never waits for the words")
            } else {
                call.session.onEvent?(.inputTranscription("Wait, one more thing."))
            }
            transcriber.answer(0, "Book a table.")
            if !byHand { await settle(until: { call.controller.transcript.last?.text == "Book a table." }) }
            call.now += 60
            XCTAssertFalse(call.controller.endIfLeavingIsDue())
            XCTAssertEqual(call.controller.isEnding, byHand)
            call.controller.stop()
        }
    }

    /// Back from a drop, with what was said in it still being written.
    private func makeWritingCall() async -> (LeavingCall, GatedLiveCallGapTranscriber) {
        let call = await makeLeavingCall()
        let transcriber = GatedLiveCallGapTranscriber()
        call.controller.gapTranscriber = transcriber
        call.goDown()
        call.input.onChunk?(chunk(level: 8_000))
        call.session.becomeReady()
        await settle(until: { transcriber.waiting == 1 })
        return (call, transcriber)
    }

    func testEndingByHandOrLosingTheCallCancelsTheLiveGoodbyeWait() async {
        for failed in [false, true] {
            let call = await makeLeavingCall()
            await call.drop(saying: "Check the train.")
            call.session.onEvent?(.inputTranscription("Goodbye."))
            call.controller.endIfUnansweredGoodbye()
            XCTAssertFalse(call.controller.isEnding)
            if failed {
                call.session.onStateChange?(.failed("offline"))
                XCTAssertFalse(call.controller.isActive)
            } else {
                call.controller.requestEnd()
                XCTAssertTrue(call.controller.isEnding)
            }
            call.now += 60
            XCTAssertFalse(call.controller.endIfLeavingIsDue())
            call.controller.flushPendingTextIfIdle()
            XCTAssertTrue(call.session.textTurns.isEmpty)
            call.controller.stop()
        }
    }

    @MainActor
    private final class LeavingCall {
        let session = FakeGeminiLiveSessionControl()
        let input = FakeGeminiLiveInput()
        let transcriber = FakeLiveCallGapTranscriber()
        var now = Date(timeIntervalSince1970: 1_000)
        var controller: GeminiLiveConversationController!

        func goDown() {
            session.isReady = false
            session.onStateChange?(.reconnecting)
        }

        func drop(saying words: String) async {
            transcriber.words = words
            goDown()
            input.onChunk?(chunk(level: 8_000))
            session.becomeReady()
            await settle(until: { controller.transcript.last?.text == words })
        }
    }

    private func makeLeavingCall() async -> LeavingCall {
        let call = LeavingCall()
        let tokens = FakeGeminiLiveTokens()
        call.controller = GeminiLiveConversationController(
            makeSession: { call.session },
            availability: { try await tokens.availability() },
            tools: GeminiLiveToolBridge(supervisor: VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))),
            input: call.input,
            output: FakeGeminiLiveOutput(),
            now: { call.now },
            routePolicy: { .fullDuplex },
            endConversationPhrases: { ["goodbye"] },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        call.controller.playDropCue = {}
        call.controller.gapTranscriber = call.transcriber
        await call.controller.start()
        call.session.becomeReady()
        return call
    }

    /// Issue 4096: speech during a reconnect that passed the recorder's
    /// speech threshold counts as the user speaking even when on-device
    /// transcription returns nothing, so an earlier call's job notice
    /// follows once quiet.
    func testTranscriptionlessReconnectSpeechReleasesEarlierCallsJobNotices() async {
        let session = FakeGeminiLiveSessionControl()
        let input = FakeGeminiLiveInput()
        let tokens = FakeGeminiLiveTokens()
        let output = FakeGeminiLiveOutput()
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        var current = Date(timeIntervalSince1970: 1_000)
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            tools: GeminiLiveToolBridge(supervisor: supervisor),
            input: input,
            output: output,
            now: { current },
            routePolicy: { .fullDuplex },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute())
        )
        controller.playDropCue = {}
        let transcriber = FakeLiveCallGapTranscriber()
        controller.gapTranscriber = transcriber

        _ = await supervisor.startJob(instructions: "check the server")
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "All green.", reasoning: nil))
        await controller.start()
        session.becomeReady()
        current += 10
        controller.flushPendingTextIfIdle()
        XCTAssertTrue(session.textTurns.isEmpty, "The earlier call's notice waits for the user")

        // The connection drops; the user speaks; nothing can be transcribed.
        session.isReady = false
        session.onStateChange?(.reconnecting)
        input.onChunk?(chunk(level: 8_000))
        session.becomeReady()
        await settle(until: { controller.pendingTextTurnCountForTesting > 0 })
        output.isPlaying = false
        current += max(GeminiLiveConversationController.userQuietInterval, GeminiLiveConversationController.modelQuietInterval) + 0.5
        controller.flushPendingTextIfIdle()
        // One turn goes per quiet window: the lost note first, then the
        // earlier call's notice once the model's reply to it has ended.
        session.onEvent?(.turnComplete)
        output.isPlaying = false
        current += max(GeminiLiveConversationController.userQuietInterval, GeminiLiveConversationController.modelQuietInterval) + 0.5
        controller.flushPendingTextIfIdle()

        XCTAssertTrue(session.textTurns.contains(LiveCallGap.lostNote),
                      "The reconnect's speech reaches the model as lost (heard \(transcriber.heard.count), phase \(controller.phase)): \(session.textTurns)")
        XCTAssertTrue(session.textTurns.contains { $0.contains("All green.") },
                      "The earlier call's notice follows once the user has spoken: \(session.textTurns)")
        XCTAssertTrue(supervisor.jobs[0].outcomeDelivered)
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
        await settle(until: { controller.pendingTextTurnCountForTesting > 0 })
        controller.flushPendingTextIfIdle()
        XCTAssertEqual(transcriber.heard.count, 1)
        XCTAssertEqual(session.textTurns.last, LiveCallGap.lostNote, "speech with no words: the model hears they were lost")
        controller.stop()
    }

    func testALiveCallFinishesItsGapWhenAPauseThatOutlastedTheReconnectEnds() async {
        struct CallInProgress: Error {}
        let center = NotificationCenter()
        let (controller, session, input, transcriber) = makeLiveController(notificationCenter: center)
        controller.playDropCue = {}
        transcriber.words = "take the next exit"
        await controller.start()
        session.becomeReady()

        session.isReady = false
        session.onStateChange?(.reconnecting)
        input.onChunk?(chunk(level: 8_000))
        // A phone call takes the audio before the call is back.
        input.startError = CallInProgress()
        input.stop()
        input.onInterrupted?()
        session.becomeReady()
        XCTAssertEqual(controller.phase, .paused)
        XCTAssertTrue(transcriber.heard.isEmpty)

        input.startError = nil
        AudioSessionInterruption.ended(shouldResume: true).post(on: center)
        await settle(until: { controller.pendingTextTurnCountForTesting > 0 })
        controller.flushPendingTextIfIdle()
        XCTAssertEqual(session.textTurns.last, LiveCallGap.note("take the next exit"))
        let before = session.sent.count
        input.onChunk?(chunk(level: 8_000))
        XCTAssertGreaterThan(session.sent.count, before, "the microphone reaches the model again")
        controller.stop()
    }

    // MARK: GPT-Live

    /// A goodbye said while either kind of call was down ends it once it's
    /// back, and the model isn't told the call goes on.
    func testAHangUpSaidWhileReconnectingEndsTheCall() async {
        let (live, session, input, heard) = makeLiveController(endPhrases: ["goodbye"])
        heard.words = "Hang up."
        // The real cue holds the simulator's main thread for seconds.
        live.playDropCue = {}
        await live.start()
        session.becomeReady()
        session.isReady = false
        session.onStateChange?(.reconnecting)
        input.onChunk?(chunk(level: 8_000))
        session.becomeReady()
        await settle(until: { live.isEnding })
        XCTAssertTrue(live.isEnding)
        XCTAssertFalse(session.textTurns.contains(LiveCallGap.note("Hang up.")))
        live.stop()

        let first = FakeGPTLiveSessionControl()
        let second = FakeGPTLiveSessionControl()
        var sessions = [first, second]
        let gapInput = FakeGeminiLiveInput()
        let client = FakeGPTLiveClient()
        let controller = GPTLiveConversationController(
            makeSession: { _ in sessions.removeFirst() },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600)),
            requestPermission: { true },
            endConversationPhrases: { ["goodbye"] },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            reconnectDelay: { _ in }
        )
        controller.playDropCue = {}
        controller.makeGapInput = { gapInput }
        controller.gapTranscriber = heard
        await controller.start()
        first.becomeReady()
        first.onStateChange?(.dropped)
        gapInput.onChunk?(chunk(level: 8_000))
        await settle(until: { second.started == 1 })
        second.becomeReady()
        await settle(until: { controller.phase == .ending })
        XCTAssertEqual(controller.phase, .ending)
        XCTAssertTrue(second.speakable.isEmpty)
        XCTAssertEqual(controller.transcript.last?.text, "Hang up.")
        controller.stop()
    }

    /// A drop while a handoff waits for the user's whole turn: it never goes
    /// out against what they say on the next session.
    func testGPTLiveHandoffThatWaitedThroughADropIsNotReplayed() async {
        let first = FakeGPTLiveSessionControl()
        let second = FakeGPTLiveSessionControl()
        var sessions = [first, second]
        let client = FakeGPTLiveClient()
        let fake = FakeVoiceJobBackend()
        let controller = GPTLiveConversationController(
            makeSession: { _ in sessions.removeFirst() },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600)),
            requestPermission: { true },
            endConversationPhrases: { ["goodbye"] },
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            reconnectDelay: { _ in }
        )
        controller.playDropCue = {}
        controller.makeGapInput = { FakeGeminiLiveInput() }
        await controller.start()
        first.becomeReady()
        first.onEvent?(.inputTranscript("Hang up"))
        first.onEvent?(.delegation(id: "del_1", text: "Add a laundry reminder."))
        first.onStateChange?(.dropped)
        await settle(until: { second.started == 1 })
        second.becomeReady()
        second.onEvent?(.turnDone(role: "user", transcript: "What time is it?"))
        for _ in 0..<40 { await Task.yield() }
        XCTAssertEqual(fake.submissions.count, 0)
        XCTAssertNotEqual(controller.phase, .ending)
        controller.stop()
    }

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

    func testGPTLiveKeepsTheWordsOfADropWhoseSessionDroppedBeforeThemCameBack() async {
        let first = FakeGPTLiveSessionControl()
        let second = FakeGPTLiveSessionControl()
        let third = FakeGPTLiveSessionControl()
        var sessions = [first, second, third]
        let gapInput = FakeGeminiLiveInput()
        let transcriber = GatedLiveCallGapTranscriber()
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
        controller.playDropCue = {}
        controller.makeGapInput = { gapInput }
        controller.gapTranscriber = transcriber
        await controller.start()
        first.becomeReady()

        first.onStateChange?(.dropped)
        gapInput.onChunk?(chunk(level: 8_000))
        await settle(until: { second.started == 1 })
        second.becomeReady()
        await settle(until: { transcriber.waiting == 1 })
        // Dropped again while the first drop's words are still being transcribed.
        second.onStateChange?(.dropped)
        gapInput.onChunk?(chunk(level: 8_000))
        await settle(until: { third.started == 1 })
        third.becomeReady()
        await settle(until: { false }, limit: .milliseconds(50))
        XCTAssertEqual(transcriber.waiting, 1, "one transcription at a time: the recognizer is shared")
        transcriber.answer(0, "take the next exit")
        await settle(until: { transcriber.waiting == 2 })
        transcriber.answer(1, "then left")

        await settle(until: { !third.speakable.isEmpty })
        XCTAssertTrue(second.speakable.isEmpty)
        XCTAssertEqual(third.speakable.map(\.text), [GPTLiveConversationController.rejoinNote(saidMeanwhile: "take the next exit then left")])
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
