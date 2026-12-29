import AVFAudio
import XCTest
@testable import Conduit

@MainActor
final class ClassicAdmissionTests: XCTestCase {
    func testOnlyCompleteDirectCommandsEndClassic() {
        for text in ["You can hang up.", "Please end the call!", "Hang up!!", "Ouais, c’est bon, tu peux raccrocher.",
                     "tu peux raccrocher", "Goodbye."] {
            XCTAssertTrue(ClassicEndCommand.matches(text, endPhrases: ["goodbye"]))
            XCTAssertFalse(ClassicEndCommand.matches(text, endPhrases: []))
        }
        for text in ["Ouais, c'est bon, tu peux raccro", "End the call?", "hang up...", "“hang up”",
                     "« tu peux raccrocher »", "he said hang up", "don't hang up", "ne raccroche pas",
                     "end call: goodbye", "hang up and call me", "'goodbye'"] {
            XCTAssertFalse(ClassicEndCommand.matches(text, endPhrases: ["goodbye"]))
        }
    }

    func testFinishedPCMIsNotAlsoTheNextSteersPreRoll() throws {
        let capture = AVAudioCaptureService()
        let original = Data([1, 0, 2, 0])
        capture.capturedPCM = original
        capture.preRollPCM = original
        XCTAssertEqual(try capture.finishUtterance().pcm16Data, original)
        XCTAssertTrue(capture.preRollPCM.isEmpty)
        let opening = Data([3, 0])
        capture.preRollPCM = opening
        XCTAssertThrowsError(try capture.finishUtterance())
        XCTAssertEqual(capture.preRollPCM, opening)
    }

    func testEchoCaptureIncludesOnlyNewTalkOverFrames() throws {
        let capture = EchoCancellingVoiceCapture(audio: ClassicTestEngine())
        try capture.startListening(includePreRoll: false)
        capture.receive(Data([1, 0, 2, 0]))
        _ = try capture.finishUtterance()
        try capture.beginBargeInMonitoring()
        capture.receive(Data([3, 0]))
        try capture.startListening(includePreRoll: true)
        XCTAssertEqual(try capture.finishUtterance().pcm16Data, Data([3, 0]))
    }

    func testDuplicateFinishSignalsAndIdenticalFreshCapture() async {
        let capture = MockCapture(permissionGranted: true)
        let gateway = MockGateway(transcript: "Ouais, c'est bon, tu peux raccro")
        let spy = SubmitSpy()
        let controller = VoiceConversationController(
            capture: capture, playback: MockPlayback(), gateway: gateway,
            submit: { await spy.submit($0) }, interrupt: { true }
        )
        controller.beginVoiceTurn(sessionID: "session")
        defer { controller.stop() }
        await controller.startListening()
        for count in 1...2 {
            let start = Date()
            controller.ingestAudioLevel(0.1, at: start)
            controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
            controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.4))
            await spy.waitUntilSubmitted(count)
            XCTAssertEqual(capture.finishUtteranceCount, count)
            XCTAssertEqual(gateway.transcriptionCount, count)
            XCTAssertEqual(spy.count, count)
            controller.receiveAssistantEvent(.started(sessionID: "session"))
            controller.receiveAssistantEvent(.completed(sessionID: "session", content: ""))
            let rearmed = await controller.waitForState(.listening)
            XCTAssertTrue(rearmed)
        }
    }

    func testCutoffDoesNotAuthorizeHangUpButNextCompleteCommandClosesLocally() async {
        let spy = SubmitSpy()
        let closed = AwaitableCounter()
        let controller = VoiceConversationController(
            capture: MockCapture(permissionGranted: true), playback: MockPlayback(),
            gateway: MockGateway(transcript: "tu peux raccrocher"),
            submit: { await spy.submit($0) }, interrupt: { true }, onEndConversation: { closed.increment() }
        )
        var preferences = VoiceProfilePreferences()
        preferences.spokenEndConversationPhrases = ["goodbye"]
        preferences.continuousConversation = false
        controller.setProfilePreferences(preferences)
        controller.beginVoiceTurn(sessionID: "session")
        defer { controller.stop() }
        await controller.startListening()
        controller.ingestAudioLevel(0.1, at: Date().addingTimeInterval(301))
        await spy.waitUntilSubmitted(1)
        XCTAssertEqual(closed.value, 0)
        controller.receiveAssistantEvent(.started(sessionID: "session"))
        controller.receiveAssistantEvent(.completed(sessionID: "session", content: ""))
        let settled = await controller.waitForState(.idle)
        XCTAssertTrue(settled)
        await controller.startListening()
        let start = Date()
        controller.ingestAudioLevel(0.1, at: start)
        controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await closed.waitUntil(1)
        XCTAssertEqual(closed.value, 1)
        XCTAssertEqual(spy.count, 1)
    }
}

@MainActor
private final class ClassicTestEngine: EchoCancellingVoiceEngine {
    var onChunk: (@MainActor (Data) -> Void)?
    var onInterrupted: (@MainActor () -> Void)?
    var isPlaying = false
    func startInput() throws {}
    func stopInput() {}
    func play(_ pcm: Data, sampleRate: Double) throws {}
    func play(_ buffer: AVAudioPCMBuffer) throws {}
    func discardRemainder() {}
    func interrupt() {}
    func stopOutput() {}
}
