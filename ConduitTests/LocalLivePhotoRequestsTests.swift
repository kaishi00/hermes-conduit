//
//  LocalLivePhotoRequestsTests.swift
//  ConduitTests
//
//  Local Live's request_photo: each request is answered once, with what the
//  user did, and nothing is sent before their tap.
//

import XCTest
@testable import Conduit

@MainActor
final class LocalLivePhotoRequestsTests: XCTestCase {
    private func settle(until done: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !done(), ContinuousClock.now < deadline { await Task.yield() }
    }

    private func ask(_ requests: LocalLivePhotoRequests, _ id: String) async -> Task<LocalLivePhotoRequests.Answer, Never> {
        let task = Task { await requests.ask(id: id, reason: "to read the label", isOnScreen: true) }
        await settle { requests.request?.id == id }
        return task
    }

    func testARequestIsAnsweredWithWhatTheUserDid() async throws {
        let requests = LocalLivePhotoRequests()
        let declined = await ask(requests, "a")
        requests.decline(try XCTUnwrap(requests.request))
        let first = await declined.value
        XCTAssertEqual(first, .declined)
        XCTAssertNil(requests.request)

        let sent = await ask(requests, "b")
        let shown = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(shown))
        XCTAssertFalse(requests.startSending(shown), "a second tap sends nothing")
        requests.decline(shown)
        XCTAssertNotNil(requests.request, "its picture is on the way")
        requests.finishSending(shown, failure: nil, seen: false)
        let second = await sent.value
        XCTAssertEqual(second, .sent(seen: false))
        XCTAssertEqual(second.modelResult?["message"]?.contains("not shown it"), true)
    }

    func testAFailedPictureLeavesTheCardForAnotherTry() async throws {
        let requests = LocalLivePhotoRequests()
        let task = await ask(requests, "a")
        let shown = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(shown))
        requests.finishSending(shown, failure: "No chat yet.", seen: true)
        XCTAssertEqual(requests.failure, "No chat yet.")
        XCTAssertEqual(requests.request, shown)
        requests.decline(shown)
        let answer = await task.value
        XCTAssertEqual(answer, .failed("No chat yet."))

        let again = await ask(requests, "b")
        let retried = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(retried))
        requests.finishSending(retried, failure: "No chat yet.", seen: false)
        XCTAssertTrue(requests.startSending(retried), "another try")
        XCTAssertNil(requests.failure)
        requests.finishSending(retried, failure: nil, seen: true)
        let second = await again.value
        XCTAssertEqual(second, .sent(seen: true))
    }

    func testANewerRequestReplacesOneThatWaitsButNotOneBeingSent() async throws {
        let requests = LocalLivePhotoRequests()
        let old = await ask(requests, "a")
        let new = await ask(requests, "b")
        let replaced = await old.value
        XCTAssertEqual(replaced, .superseded)
        let shown = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(shown))
        let third = await requests.ask(id: "c", reason: "again", isOnScreen: true)
        XCTAssertEqual(third, .busy)
        requests.finishSending(shown, failure: nil, seen: true)
        let answer = await new.value
        XCTAssertEqual(answer, .sent(seen: true))
    }

    func testAnOpenCameraKeepsItsRequest() async throws {
        let requests = LocalLivePhotoRequests()
        let task = await ask(requests, "a")
        let shown = try XCTUnwrap(requests.request)
        requests.setTaking(true, for: shown)
        let newer = await requests.ask(id: "b", reason: "again", isOnScreen: true)
        XCTAssertEqual(newer, .busy)
        XCTAssertTrue(requests.startSending(shown), "its picture still goes")
        requests.finishSending(shown, failure: nil, seen: true)
        let answer = await task.value
        XCTAssertEqual(answer, .sent(seen: true))

        let next = await ask(requests, "c")
        requests.setTaking(false, for: shown)
        XCTAssertEqual(requests.request?.id, "c")
        requests.end()
        _ = await next.value
    }

    func testARequestNobodySeesAnyMoreIsAnswered() async throws {
        let requests = LocalLivePhotoRequests()
        let hidden = await ask(requests, "a")
        requests.hide()
        let first = await hidden.value
        XCTAssertEqual(first, .notOnScreen)
        XCTAssertNil(requests.request)

        let sending = await ask(requests, "b")
        let shown = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(shown))
        requests.hide()
        requests.finishSending(shown, failure: nil, seen: true)
        let second = await sending.value
        XCTAssertEqual(second, .sent(seen: true), "one on its way goes on")

        let failing = await ask(requests, "c")
        let last = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(last))
        requests.hide()
        requests.finishSending(last, failure: "No chat yet.", seen: false)
        let third = await failing.value
        XCTAssertEqual(third, .failed("No chat yet."), "nobody sees the card for another try")
        XCTAssertNil(requests.request)

        let reopened = await ask(requests, "d")
        let seen = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(seen))
        requests.hide()
        requests.show()
        requests.finishSending(seen, failure: "No chat yet.", seen: false)
        XCTAssertEqual(requests.request, seen, "back on screen, it stays for another try")
        requests.end()
        _ = await reopened.value
    }

    func testACallThatEndsWhileAPictureIsSentFreesTheNextOne() async throws {
        let requests = LocalLivePhotoRequests()
        let old = await ask(requests, "a")
        let gone = try XCTUnwrap(requests.request)
        XCTAssertTrue(requests.startSending(gone))
        requests.end()
        let withdrawn = await old.value
        XCTAssertEqual(withdrawn, .withdrawn)
        XCTAssertNil(withdrawn.modelResult)

        let next = await ask(requests, "b")
        requests.finishSending(gone, failure: nil, seen: true)
        XCTAssertEqual(requests.request?.id, "b", "the old picture answers nothing")
        requests.withdraw(["other"])
        XCTAssertNotNil(requests.request)
        requests.withdraw(["b"])
        let answer = await next.value
        XCTAssertEqual(answer, .withdrawn)
    }

    func testTheToolAsksOnTheCallScreenAndSaysWhenNobodySeesIt() async throws {
        let supervisor = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
        var visible = false
        supervisor.liveCallScreenIsVisible = { visible }
        let bridge = GeminiLiveToolBridge(supervisor: supervisor, holdsJobCalls: false)
        let requests = LocalLivePhotoRequests()
        bridge.photoRequests = requests
        func call(_ id: String) -> GeminiLiveProtocol.FunctionCall {
            .init(id: id, name: "request_photo", arguments: ["reason": " to read\n\nthe label "])
        }

        let hidden = await bridge.handle(call("a"))
        guard case .toolResponse("a", "request_photo", let result, _)? = hidden.first else { return XCTFail("no answer") }
        XCTAssertEqual(result["status"], "unavailable")

        visible = true
        let asked = Task { await bridge.handle(call("b")) }
        await settle { requests.request != nil }
        XCTAssertEqual(requests.request?.reason, "to read the label")
        requests.decline(try XCTUnwrap(requests.request))
        let answered = await asked.value
        guard case .toolResponse("b", _, let declined, .whenIdle?)? = answered.first else { return XCTFail("no answer") }
        XCTAssertEqual(declined["status"], "declined")

        // Its connection was replaced meanwhile: the outcome goes out as text.
        let text = GeminiLiveConversationController.fallbackText(for: declined, name: "request_photo")
        XCTAssertEqual(text?.contains("chose not to share a photo"), true)

        let left = Task { await bridge.handle(call("d")) }
        await settle { requests.request != nil }
        bridge.beginCall()
        _ = await left.value
        XCTAssertNil(requests.request, "a new call starts without the last one's card")

        let dropped = Task { await bridge.handle(call("c")) }
        await settle { requests.request != nil }
        bridge.conversationEnded()
        let nothing = await dropped.value
        XCTAssertTrue(nothing.isEmpty)
        XCTAssertNil(requests.request)
    }

    func testAPictureThatCannotReachAChatKeepsTheCard() async throws {
        let appState = AppState()
        let requests = appState.localLivePhotoRequests
        let task = await ask(requests, "a")
        let shown = try XCTUnwrap(requests.request)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        await appState.answerLocalLivePhotoRequest(shown, with: image, for: appState.voicePhotoTarget)
        XCTAssertEqual(requests.request, shown)
        XCTAssertEqual(requests.failure?.contains("Ask for something first"), true)
        requests.end()
        _ = await task.value
    }

    func testOnlyACallWithACameraIsOfferedTheTool() {
        XCTAssertTrue(GeminiLiveToolBridge.declarations(webSearch: false, photos: true).contains { $0.name == "request_photo" })
        XCTAssertFalse(GeminiLiveToolBridge.declarations(webSearch: false).contains { $0.name == "request_photo" })
        XCTAssertTrue(LocalLiveProtocol.requestedPhotoPrompt(reason: "to read the label").contains("[SILENT]"))
    }
}
