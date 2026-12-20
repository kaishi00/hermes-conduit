//
//  GuestAccessTests+Transcript.swift
//  ConduitTests
//
//  Guest access: placing a reply (GuestTranscript). The desktop's
//  test/guestTranscript.test.ts runs the same cases by name.
//

import CryptoKit
import XCTest
@testable import Conduit

extension GuestAccessTests {
    static let turn = "turn_0000000a"

    static func stream(_ n: Int, _ text: String) -> GuestJSON {
        .obj(["turn": .string(turn), "n": .int(n), "items": .array([.obj(["t": .string("delta"), "text": .string(text)])])])
    }

    static func done(_ n: Int, _ text: String, part: Int = 0, parts: Int = 1, usage: GuestJSON? = nil) -> GuestJSON {
        var body = GuestJSON.obj(["turn": .string(turn), "n": .int(n), "part": .int(part), "parts": .int(parts), "text": .string(text)])
        if let usage { body = body.setting("usage", usage) }
        return body
    }

    func testBatchesPlaceInOrderOfN() {
        var transcript = GuestTranscript(turn: Self.turn)
        transcript.place(kind: "guest.stream", body: Self.stream(0, "Luca’s "))
        transcript.place(kind: "guest.stream", body: Self.stream(1, "has a table"))
        XCTAssertEqual(transcript.text, "Luca’s has a table")
        XCTAssertEqual(transcript.lastContiguousN, 1)
        XCTAssertEqual(transcript.state, .arriving)
    }

    func testAGapHoldsLaterTextAndAsksForSync() {
        var transcript = GuestTranscript(turn: Self.turn)
        let now = Date()
        transcript.place(kind: "guest.stream", body: Self.stream(0, "one "))
        transcript.place(kind: "guest.stream", body: Self.stream(2, "three"))
        XCTAssertEqual(transcript.text, "one ")
        XCTAssertTrue(transcript.hasGap)
        XCTAssertTrue(transcript.needsSync(now: now, lastHeard: now))
        transcript.place(kind: "guest.stream", body: Self.stream(1, "two "))
        XCTAssertEqual(transcript.text, "one two three")
        XCTAssertFalse(transcript.needsSync(now: now, lastHeard: now))
    }

    func testADuplicateBatchIsPlacedOnce() {
        var transcript = GuestTranscript(turn: Self.turn)
        XCTAssertTrue(transcript.place(kind: "guest.stream", body: Self.stream(0, "Hi")))
        XCTAssertFalse(transcript.place(kind: "guest.stream", body: Self.stream(0, "Hi")))
        XCTAssertEqual(transcript.text, "Hi")
        XCTAssertFalse(transcript.place(kind: "guest.stream", body: Self.stream(1, "x").setting("turn", .string("turn_other0"))))
    }

    func testDonePartsOutOfOrderReplaceStreamedText() throws {
        let cases = try XCTUnwrap(try Self.vectors()["done_parts"]?.array)
        for vector in cases {
            let name = vector["name"]?.string ?? "?"
            let spec = try XCTUnwrap(vector["text"])
            let text = String(repeating: try XCTUnwrap(spec["pattern"]?.string), count: try XCTUnwrap(spec["count"]?.int))
            XCTAssertEqual(Data(SHA256.hash(data: Data(text.utf8))).map { String(format: "%02x", $0) }.joined(), vector["text_sha256"]?.string, name)
            let parts = try XCTUnwrap(vector["parts"]?.array)
            var bytes = Data(text.utf8)[...]
            var bodies: [GuestJSON] = []
            for part in parts {
                let count = try XCTUnwrap(part["text_utf8_bytes"]?.int)
                let chunk = String(decoding: bytes.prefix(count), as: UTF8.self)
                bytes = bytes.dropFirst(count)
                var body = part.setting("text", .string(chunk))
                for key in ["text_utf8_bytes", "text_sha256"] {
                    body = .object((body.members ?? []).filter { $0.key != key })
                }
                bodies.append(body.setting("turn", .string(Self.turn)))
            }
            var transcript = GuestTranscript(turn: Self.turn)
            if try XCTUnwrap(vector["first_n"]?.int) > 0 {
                transcript.place(kind: "guest.stream", body: Self.stream(0, "streamed, and different"))
            }
            for body in bodies.reversed() {
                XCTAssertFalse(transcript.state.isClosed, name)
                transcript.place(kind: "guest.done", body: body)
            }
            XCTAssertEqual(transcript.text, text, name)
            guard case .done(let usage) = transcript.state else { return XCTFail("\(name): not done") }
            XCTAssertEqual(usage, vector["usage"], name)
        }
    }

    func testADoneAheadOfArrivedShowsTheDoneTextWithoutSync() {
        var transcript = GuestTranscript(turn: Self.turn)
        let now = Date()
        transcript.place(kind: "guest.stream", body: Self.stream(0, "Book"))
        transcript.place(kind: "guest.done", body: Self.done(4, "Booked for four at 7."))
        XCTAssertEqual(transcript.text, "Booked for four at 7.")
        XCTAssertEqual(transcript.state, .done(usage: nil))
        XCTAssertFalse(transcript.needsSync(now: now, lastHeard: now.addingTimeInterval(-60)))
    }

    func testAnUnfinishedDoneAsksForSync() {
        var transcript = GuestTranscript(turn: Self.turn)
        let now = Date()
        transcript.place(kind: "guest.done", body: Self.done(3, "second half", part: 1, parts: 2))
        XCTAssertFalse(transcript.state.isClosed)
        XCTAssertTrue(transcript.needsSync(now: now, lastHeard: now))
    }

    func testLostListsToolsInThreeStates() throws {
        let failed = try XCTUnwrap(try Self.vectors()["envelopes"]?.array?.first { $0["kind"]?.string == "guest.failed" }?["body"])
        let turn = try XCTUnwrap(failed["turn"]?.string)
        var transcript = GuestTranscript(turn: turn)
        // The vector's failure is n = 3: the turn closes once 0 to 2 are in.
        for n in 0..<3 {
            transcript.place(kind: "guest.stream", body: .obj(["turn": .string(turn), "n": .int(n),
                                                               "items": .array([.obj(["t": .string("delta"), "text": .string("x")])])]))
        }
        transcript.place(kind: "guest.failed", body: failed)
        XCTAssertEqual(transcript.state, .lost(tools: [.init(name: "web_search", state: "done"),
                                                       .init(name: "book_table", state: "unknown"),
                                                       .init(name: "send_message", state: "failed")]))
    }

    func testFailedWithToolsOnAnyCode() {
        var transcript = GuestTranscript(turn: Self.turn)
        transcript.place(kind: "guest.failed", body: .obj(["turn": .string(Self.turn), "n": .int(0), "code": .string("stopped"),
                                                           "tools": .array([.obj(["name": .string("book_table"), "state": .string("unknown")])])]))
        XCTAssertEqual(transcript.state, .failed(code: "stopped", tools: [.init(name: "book_table", state: "unknown")]))
        var plain = GuestTranscript(turn: Self.turn)
        plain.place(kind: "guest.failed", body: .obj(["turn": .string(Self.turn), "n": .int(0), "code": .string("turn_failed")]))
        XCTAssertEqual(plain.state, .failed(code: "turn_failed", tools: nil))
    }

    /// A failure that arrives past a gap doesn't close the turn: the gap is still synced for.
    func testAFailedCloseAfterAGapWaitsForTheGap() {
        var transcript = GuestTranscript(turn: Self.turn)
        let now = Date()
        transcript.place(kind: "guest.stream", body: Self.stream(0, "one "))
        transcript.place(kind: "guest.failed", body: .obj(["turn": .string(Self.turn), "n": .int(2), "code": .string("turn_failed")]))
        XCTAssertFalse(transcript.state.isClosed)
        XCTAssertTrue(transcript.needsSync(now: now, lastHeard: now))
        transcript.place(kind: "guest.stream", body: Self.stream(1, "two"))
        XCTAssertEqual(transcript.state, .failed(code: "turn_failed", tools: nil))
        XCTAssertEqual(transcript.text, "one two")
    }

    /// A held gap failure doesn't linger once the turn closes another way.
    func testAClosedTurnDropsAHeldGapFailure() {
        var transcript = GuestTranscript(turn: Self.turn)
        transcript.place(kind: "guest.failed", body: .obj(["turn": .string(Self.turn), "n": .int(2), "code": .string("turn_failed")]))
        XCTAssertTrue(transcript.hasPendingFailure)
        transcript.place(kind: "guest.done", body: Self.done(1, "Done"))
        XCTAssertEqual(transcript.text, "Done")
        XCTAssertTrue(transcript.state.isClosed)
        XCTAssertFalse(transcript.hasPendingFailure)
    }

    func testSilenceFor20sAsksForSync() {
        var transcript = GuestTranscript(turn: Self.turn)
        transcript.place(kind: "guest.stream", body: Self.stream(0, "Hi"))
        let heard = Date()
        XCTAssertFalse(transcript.needsSync(now: heard.addingTimeInterval(19), lastHeard: heard))
        XCTAssertTrue(transcript.needsSync(now: heard.addingTimeInterval(20), lastHeard: heard))
    }

    func testPromptIsHeldUntilAnswered() {
        var transcript = GuestTranscript(turn: Self.turn)
        let prompt = GuestJSON.obj(["turn": .string(Self.turn), "n": .int(0), "prompt": .string("run_1:approval"),
                                    "kind": .string("approval"), "text": .string("Book a table?"),
                                    "choices": .array([.string("once"), .string("always"), .string("deny")])])
        transcript.place(kind: "guest.prompt", body: prompt)
        XCTAssertEqual(transcript.openPrompt?.id, "run_1:approval")
        XCTAssertEqual(transcript.openPrompt?.choices, ["once", "always", "deny"])
        let heard = Date()
        XCTAssertFalse(transcript.needsSync(now: heard.addingTimeInterval(120), lastHeard: heard), "a waiting turn is quiet")
        transcript.answered(prompt: "run_1:approval", choice: "once")
        XCTAssertNil(transcript.openPrompt)
    }

    func testToolStepsFollowTheirStates() {
        var transcript = GuestTranscript(turn: Self.turn)
        transcript.place(kind: "guest.stream", body: .obj(["turn": .string(Self.turn), "n": .int(0), "items": .array([
            .obj(["t": .string("tool"), "name": .string("web_search"), "state": .string("started")]),
            .obj(["t": .string("tool"), "name": .string("web_search"), "state": .string("completed")]),
            .obj(["t": .string("tool"), "name": .string("book_table"), "state": .string("started")]),
        ])]))
        XCTAssertEqual(transcript.tools, [.init(name: "web_search", state: "completed"), .init(name: "book_table", state: "started")])
    }
}
