//
//  HermesVoiceGatewayTimeoutTests+LocalLive.swift
//  ConduitTests
//
//  Local Live: a live call through the user's own speech server, with each
//  turn the server asks for run as a Hermes chat turn. The session's wire
//  format and turn frames, the turn runner, and the mode switch.
//  Extensions of existing suites: the CI test planner was at capacity for
//  new XCTestCase classes.
//

import XCTest
@testable import Conduit

@MainActor
final class FakeLocalLiveConnection: LocalLiveConnecting {
    private(set) var requests = 0

    func socketRequest() async throws -> URLRequest {
        requests += 1
        return URLRequest(url: URL(string: "wss://example.com/api/plugins/conduit_push/local-live/socket?ticket=t-\(requests)")!)
    }
}

/// Yields on the main actor until `done` holds, for at most `limit`. A cap,
/// not a timing: it returns as soon as `done` holds.
@MainActor
private func localLiveSettle(until done: () -> Bool, limit: Duration = .seconds(10)) async {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while !done(), ContinuousClock.now < deadline { await Task.yield() }
}

// MARK: - Wire format and session

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    func testLocalLiveSessionUpdateLetsTheServerAnswerEachTurnWithNoTools() throws {
        let update = LocalLiveProtocol.sessionUpdate
        XCTAssertEqual(update["type"] as? String, "session.update")
        let session = try XCTUnwrap(update["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "realtime")
        XCTAssertNil(session["tools"], "the speech server refuses tool_choice; Hermes does the work")
        XCTAssertNil(session["instructions"])
        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])
        let detection = try XCTUnwrap(input["turn_detection"] as? [String: Any])
        XCTAssertEqual(detection["create_response"] as? Bool, true)
        XCTAssertEqual(detection["interrupt_response"] as? Bool, true)
        XCTAssertEqual((input["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertEqual(((audio["output"] as? [String: Any])?["format"] as? [String: Any])?["rate"] as? Int, 24_000)
    }

    func testLocalLiveReadsOnlyThePluginsTurnFrames() throws {
        func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        XCTAssertEqual(LocalLiveProtocol.turnFrame(try data(["type": "conduit.turn", "turn_id": "t1", "text": "Hi"])), .turn(id: "t1", text: "Hi"))
        XCTAssertEqual(LocalLiveProtocol.turnFrame(try data(["type": "conduit.turn.cancel", "turn_id": "t1"])), .cancel(id: "t1"))
        XCTAssertNil(LocalLiveProtocol.turnFrame(try data(["type": "conduit.turn", "text": "no id"])))
        XCTAssertNil(LocalLiveProtocol.turnFrame(try data(["type": "response.output_audio.delta", "delta": "AAAA"])))
        // The model saying the words is not a turn frame.
        XCTAssertNil(LocalLiveProtocol.turnFrame(try data(["type": "response.output_audio_transcript.delta", "delta": "\"conduit.turn\""])))
    }

    func testLocalLiveStopsPlaybackWhenTheServerClearsOrCancelsItsAudio() throws {
        func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        for type in ["output_audio_buffer.clear", "output_audio_buffer.cleared", "response.cancel", "response.cancelled"] {
            XCTAssertTrue(LocalLiveProtocol.stopsPlayback(try data(["type": type])), type)
        }
        XCTAssertTrue(LocalLiveProtocol.stopsPlayback(try data(["type": "response.done", "response": ["status": "cancelled"]])))
        XCTAssertFalse(LocalLiveProtocol.stopsPlayback(try data(["type": "response.done", "response": ["status": "completed"]])))
        XCTAssertFalse(LocalLiveProtocol.stopsPlayback(try data(["type": "response.output_audio.delta", "delta": "AAAA"])))
        // The model saying the words doesn't stop it.
        XCTAssertFalse(LocalLiveProtocol.stopsPlayback(try data(["type": "response.output_audio_transcript.delta", "delta": "response.cancel \"cancelled\""])))
    }

    func testLocalLiveSessionStopsTheReplyWhenTheServerCutsItsAudio() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var interruptions = 0
        session.onEvent = { event in
            if case .interrupted = event { interruptions += 1 }
        }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated", "session": [String: Any]()])
        try await passLocalLiveReadiness(socket, session: session)
        // The check's own response ends first: its events aren't the call's.
        socket.deliver(["type": "response.done"])
        XCTAssertEqual(interruptions, 0)

        socket.deliver(["type": "output_audio_buffer.clear"])
        await localLiveSettle(until: { interruptions == 1 })
        socket.deliver(["type": "response.done", "response": ["status": "cancelled"]])
        await localLiveSettle(until: { interruptions == 2 })
        XCTAssertEqual(interruptions, 2)
        session.stop()
    }

    /// Local Live traces the same turn steps as Grok Live (#1418).
    func testLocalLiveSessionTracesTurnDetectionAndTheUsersTurns() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var trace: [String] = []
        session.onTrace = { trace.append($0) }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated", "session": ["turn_detection": ["type": "server_vad", "silence_duration_ms": 500]]])
        try await passLocalLiveReadiness(socket, session: session)
        socket.deliver(["type": "response.done"])

        session.send(.audio(Data(count: 3_200)))
        socket.deliver(["type": "input_audio_buffer.speech_started"])
        socket.deliver(["type": "input_audio_buffer.speech_stopped"])
        socket.deliver(["type": "response.created"])
        await localLiveSettle(until: { trace.contains("Reply started") })
        XCTAssertEqual(trace, [
            "Turn detection: server_vad, silence ms 500",
            "Speech start heard (before it: microphone loudest -96 dBFS, quietest -96 dBFS)",
            "Speech end heard after 0.0 s (no microphone audio)",
            "Reply started",
        ])
        session.stop()
    }

    func testLocalLiveSplitsLongRepliesIntoFramesThePluginTakes() {
        XCTAssertEqual(LocalLiveProtocol.deltaChunks(""), [])
        XCTAssertEqual(LocalLiveProtocol.deltaChunks("Hello."), ["Hello."])
        let long = String(repeating: "a", count: LocalLiveProtocol.maximumDeltaCharacters * 2 + 5)
        let chunks = LocalLiveProtocol.deltaChunks(long)
        XCTAssertEqual(chunks.map(\.count), [LocalLiveProtocol.maximumDeltaCharacters, LocalLiveProtocol.maximumDeltaCharacters, 5])
        XCTAssertEqual(chunks.joined(), long)

        // The plugin counts code points: a flag is two.
        let flags = String(repeating: "🇯🇵", count: LocalLiveProtocol.maximumDeltaCharacters)
        let flagChunks = LocalLiveProtocol.deltaChunks(flags)
        XCTAssertEqual(flagChunks.map(\.unicodeScalars.count), [LocalLiveProtocol.maximumDeltaCharacters, LocalLiveProtocol.maximumDeltaCharacters])
        XCTAssertEqual(flagChunks.joined(), flags)
    }

    private func makeLocalLiveSession(
        readinessTimeout: Duration = .seconds(3_600),
        readinessAskGrace: Duration = .seconds(3_600),
        heldTurnLimit: Duration = .seconds(3_600)
    ) -> (LocalLiveSession, () -> [FakeGeminiLiveSocket]) {
        var sockets: [FakeGeminiLiveSocket] = []
        let session = LocalLiveSession(
            client: FakeLocalLiveConnection(),
            openSocket: { request in
                let socket = FakeGeminiLiveSocket(url: request.url!)
                sockets.append(socket)
                return socket
            },
            readinessTimeout: readinessTimeout,
            readinessAskGrace: readinessAskGrace,
            keepaliveInterval: .seconds(3_600),
            heldTurnLimit: heldTurnLimit,
            reconnectDelay: { _ in }
        )
        return (session, { sockets })
    }

    /// The words of the session's readiness check, once it went out.
    private func localLiveReadinessMarker(_ socket: FakeGeminiLiveSocket) async throws -> String {
        await localLiveSettle(until: { socket.sent.contains { $0["type"] as? String == "response.create" } })
        let check = try XCTUnwrap(socket.sent.last { $0["type"] as? String == "response.create" })
        let response = try XCTUnwrap(check["response"] as? [String: Any])
        let item = try XCTUnwrap((response["input"] as? [[String: Any]])?.first)
        let content = try XCTUnwrap((item["content"] as? [[String: Any]])?.first)
        return try XCTUnwrap(content["text"] as? String)
    }

    /// The server's ask for the check's reply, as the plugin hands it to
    /// the call: the session is ready once it arrives.
    private func passLocalLiveReadiness(_ socket: FakeGeminiLiveSocket, session: LocalLiveSession) async throws {
        let marker = try await localLiveReadinessMarker(socket)
        socket.deliver(["type": "conduit.turn", "turn_id": "ready", "text": marker])
        await localLiveSettle(until: { session.state == .ready })
    }

    func testLocalLiveAgentFramesCarryTheCallsToolsAndAnswers() throws {
        func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let declaration = GeminiLiveProtocol.FunctionDeclaration(
            name: "start_job", description: "Start a job.",
            parameters: ["type": "OBJECT", "properties": ["instructions": ["type": "STRING"]]], behavior: .nonBlocking)
        let configure = LocalLiveProtocol.agentConfigure(.init(instructions: "Be brief.", functions: [declaration]))
        XCTAssertEqual(configure["type"] as? String, "conduit.agent")
        XCTAssertEqual(configure["instructions"] as? String, "Be brief.")
        let tool = try XCTUnwrap((configure["tools"] as? [[String: Any]])?.first)
        XCTAssertEqual(tool["name"] as? String, "start_job")
        XCTAssertEqual((tool["parameters"] as? [String: Any])?["type"] as? String, "object", "JSON Schema types are lowercase")

        // The same tools come out byte for byte the same on every call, so
        // a local server's prompt cache can reuse them (#2669).
        let wide = GeminiLiveProtocol.FunctionDeclaration(
            name: "conduit_reminders", description: "Read and change reminders.",
            parameters: ["type": "OBJECT", "properties": Dictionary(uniqueKeysWithValues: (0..<24).map {
                ("field\($0)", ["type": "STRING", "description": "Field \($0)."] as [String: Any])
            }), "required": ["field0"]], behavior: .nonBlocking)
        // Sorted keys whatever order Swift iterates in: with 24 properties an
        // unsorted encoder all but never matches.
        let wideSetup = LocalLiveProtocol.agentConfigure(.init(instructions: "Be brief.", functions: [declaration, wide]))
        let sorted = String(decoding: try JSONSerialization.data(withJSONObject: wideSetup, options: [.sortedKeys]), as: UTF8.self)
        XCTAssertEqual(try LocalLiveProtocol.encode(wideSetup), sorted, "one call's tools encode like the last call's")
        XCTAssertEqual(try GeminiLiveProtocol.encode(wideSetup), sorted, "Gemini's and Qwen's encoder sorts too")
        XCTAssertEqual(try LocalLiveProtocol.encode(["b": 1, "a": ["d": 2, "c": 3]]), "{\"a\":{\"c\":3,\"d\":2},\"b\":1}")
        XCTAssertEqual(try GeminiLiveProtocol.encode(["b": 1, "a": ["d": 2, "c": 3]]), "{\"a\":{\"c\":3,\"d\":2},\"b\":1}")

        let call = LocalLiveProtocol.agentFrame(try data(["type": "conduit.tool.call", "call_id": "ll1", "name": "start_job",
                                                           "arguments": "{\"instructions\":\"check mail\"}"]))
        XCTAssertEqual(call, .toolCall(GeminiLiveProtocol.FunctionCall(id: "ll1", name: "start_job", arguments: ["instructions": "check mail"])))
        XCTAssertEqual(LocalLiveProtocol.agentFrame(try data(["type": "conduit.tool.late", "call_id": "ll1"])), .late(callID: "ll1"))
        XCTAssertNil(LocalLiveProtocol.agentFrame(try data(["type": "conduit.agent.ready", "tools": 1])))
        XCTAssertNil(LocalLiveProtocol.agentFrame(try data(["type": "conduit.turn", "turn_id": "t1", "text": "Hi"])))

        let result = LocalLiveProtocol.toolResult(callID: "ll1", result: ["status": "started"], speak: true)
        XCTAssertEqual(result["output"] as? String, "{\"status\":\"started\"}")
        XCTAssertEqual(result["speak"] as? Bool, true)
    }

    func testLocalLiveAgentModeRunsTheFastModelsToolCallsHere() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var events: [GeminiLiveProtocol.ServerEvent] = []
        session.onEvent = { events.append($0) }
        session.agentSetup = { .init(instructions: "Be brief.", functions: GeminiLiveToolBridge.declarations(webSearch: false)) }
        session.start()
        await localLiveSettle(until: { (sockets().first?.sent.count ?? 0) >= 2 })
        let socket = try XCTUnwrap(sockets().first)
        XCTAssertEqual(socket.sent.prefix(2).map { $0["type"] as? String }, ["conduit.agent", "session.update"],
                       "the plugin has the tools before the session is set up and before the readiness check")
        XCTAssertNil((socket.sent[1]["session"] as? [String: Any])?["tools"],
                     "the call's own session.update names no tool: the plugin adds them for a server whose model answers")
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        // The check's response ends, so an asked turn can go (issue 2524).
        socket.deliver(["type": "response.done"])

        socket.deliver(["type": "conduit.tool.call", "call_id": "ll1", "name": "list_jobs", "arguments": "{}"])
        await localLiveSettle(until: { !events.isEmpty })
        XCTAssertEqual(events, [.toolCall([GeminiLiveProtocol.FunctionCall(id: "ll1", name: "list_jobs", arguments: [:])])])

        let before = socket.sent.count
        session.send(.toolResponse(id: "ll1", name: "list_jobs", result: ["jobs": "none"], scheduling: nil))
        session.send(.contextNote("typed in the chat"))
        await localLiveSettle(until: { socket.sent.count >= before + 2 })
        XCTAssertEqual(socket.sent[before]["type"] as? String, "conduit.tool.result")
        XCTAssertEqual(socket.sent[before]["call_id"] as? String, "ll1")
        XCTAssertEqual(socket.sent[before]["speak"] as? Bool, true)
        XCTAssertEqual(socket.sent[before + 1]["type"] as? String, "conduit.agent.note")

        // An answer the fast model stopped waiting for is said as an update.
        socket.deliver(["type": "conduit.tool.late", "call_id": "ll1"])
        await localLiveSettle(until: { socket.sent.count >= before + 4 })
        XCTAssertEqual(socket.sent.suffix(2).map { $0["type"] as? String }, ["conversation.item.create", "response.create"])
        let item = try XCTUnwrap(socket.sent[before + 2]["item"] as? [String: Any])
        let text = try XCTUnwrap(((item["content"] as? [[String: Any]])?.first)?["text"] as? String)
        XCTAssertTrue(text.contains("list_jobs") && text.contains("jobs: none"), text)
        session.stop()
    }

    func testLocalLiveSessionAnswersThePluginsTurnsOnTheSameSocket() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var turns: [String] = []
        session.onTurn = { id, text in turns.append("\(id):\(text)") }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        XCTAssertEqual(socket.sent.first?["type"] as? String, "session.update")
        XCTAssertEqual(session.state, .connecting)

        socket.deliver(["type": "session.created"])
        socket.deliver(["type": "session.updated", "session": [String: Any]()])
        try await passLocalLiveReadiness(socket, session: session)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(turns, [], "the readiness check's ask isn't a turn of the call")

        socket.deliver(["type": "conduit.turn", "turn_id": "t1", "text": "What's on today?"])
        await localLiveSettle(until: { !turns.isEmpty })
        XCTAssertEqual(turns, ["t1:What's on today?"])

        session.sendTurnDelta("t9", text: "not a turn of this call")
        session.sendTurnDelta("t1", text: "Two meetings.")
        session.sendTurnDone("t1")
        session.sendTurnDelta("t1", text: "too late")
        await localLiveSettle(until: { socket.sent.count >= 5 })
        let frames = socket.sent.dropFirst(3).map { "\($0["type"] as? String ?? ""):\($0["turn_id"] as? String ?? ""):\($0["text"] as? String ?? "")" }
        XCTAssertEqual(frames, ["conduit.turn.delta:t1:Two meetings.", "conduit.turn.done:t1:"])
        session.stop()
    }

    func testLocalLiveSessionSendsTypedTurnsForAnAnswerAndKeepsContextNotesBack() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)

        var notesSent = 0
        session.send(.contextNote("typed in the chat"), onSent: { notesSent += 1 }, onFailure: nil)
        XCTAssertEqual(notesSent, 1, "Hermes has the chat: the note is settled without going out")
        // The check's response ends, so the typed turn can go (issue 2524).
        socket.deliver(["type": "response.done"])
        session.send(.textTurn("Remind me at five"))
        await localLiveSettle(until: { socket.sent.count >= 5 })
        XCTAssertEqual(socket.sent.dropFirst(3).map { $0["type"] as? String }, ["conversation.item.create", "response.create"])
        session.stop()
    }

    func testLocalLiveSessionTellsTheServerTheUserStoppedTheReplyAheadOfTheirAudio() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        session.cancelResponse()
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        XCTAssertFalse(socket.sent.contains { $0["type"] as? String == "response.cancel" }, "nothing goes out before the call is ready")
        // The check's answer is written after the call went ready.
        await localLiveSettle(until: { socket.sent.contains { $0["type"] as? String == "conduit.turn.done" } })

        // The Interrupt button, then the user speaking again (#1325): a
        // server that shuts its microphone while it speaks opens it first.
        let before = socket.sent.count
        session.cancelResponse()
        session.send(.audio(Data(repeating: 1, count: 640)))
        await localLiveSettle(until: { socket.sent.count >= before + 2 })
        XCTAssertEqual(socket.sent.dropFirst(before).map { $0["type"] as? String }, ["response.cancel", "input_audio_buffer.append"])
        session.stop()
        session.cancelResponse()
        XCTAssertEqual(socket.sent.count, before + 2, "a stopped call sends nothing")
    }

    func testLocalLiveSessionDropsOpenTurnsWhenItsConnectionEnds() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var dropped = 0
        var replaced = 0
        session.onTurnsDropped = { dropped += 1 }
        session.onConnectionReplaced = { replaced += 1 }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let first = try XCTUnwrap(sockets().first)
        first.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(first, session: session)
        var turns = 0
        session.onTurn = { _, _ in turns += 1 }
        first.deliver(["type": "conduit.turn", "turn_id": "t1", "text": "Hello"])
        await localLiveSettle(until: { turns == 1 })

        first.serverClose(nil)
        await localLiveSettle(until: { sockets().count == 2 && sockets()[1].sent.isEmpty == false })
        XCTAssertEqual(dropped, 1)
        let second = try XCTUnwrap(sockets().last)
        second.deliver(["type": "session.updated"])
        XCTAssertEqual(replaced, 0, "not back until the new connection passes its readiness check")
        try await passLocalLiveReadiness(second, session: session)
        await localLiveSettle(until: { replaced == 1 })
        XCTAssertEqual(replaced, 1)
        await localLiveSettle(until: { second.sent.count >= 3 })

        session.sendTurnDelta("t1", text: "for the old connection")
        await Task.yield()
        XCTAssertEqual(second.sent.count, 3, "a turn from the dropped connection can't be answered on the new one")
        session.stop()
    }

    func testLocalLiveSessionConnectsUntilTheServerAsksHermesForTheCheck() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var turns: [String] = []
        var events: [GeminiLiveProtocol.ServerEvent] = []
        session.onTurn = { id, _ in turns.append(id) }
        session.onEvent = { events.append($0) }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        let marker = try await localLiveReadinessMarker(socket)
        XCTAssertTrue(marker.hasPrefix("conduit-ready-"), marker)
        let check = try XCTUnwrap(socket.sent.last)
        XCTAssertEqual((check["response"] as? [String: Any])?["conversation"] as? String, "none",
                       "out of band: the call's conversation never holds the check")
        XCTAssertEqual(session.state, .connecting, "the server is set up but hasn't asked Hermes yet")
        var audioFailed = false
        session.send(.audio(Data(count: 320)), onSent: nil, onFailure: { audioFailed = true })
        XCTAssertTrue(audioFailed, "nothing goes to the server before it's ready")

        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "conduit.turn", "turn_id": "t1", "text": marker])
        await localLiveSettle(until: { session.state == .ready })
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(turns, [])
        await localLiveSettle(until: { socket.sent.count >= 3 })
        XCTAssertEqual(socket.sent.last?["type"] as? String, "conduit.turn.done", "the check is answered with nothing")
        XCTAssertEqual(socket.sent.last?["turn_id"] as? String, "t1")

        // The check's own response finishing isn't a turn of the call.
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "stray"])
        socket.deliver(["type": "response.done"])
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "Hello"])
        await localLiveSettle(until: { !events.isEmpty })
        XCTAssertEqual(events, [.outputTranscription("Hello")])
        session.stop()
    }

    func testLocalLiveSessionKeepsARetriedCheckOutOfTheChatAndPlaysTheFirstReply() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var turns: [String] = []
        var events: [GeminiLiveProtocol.ServerEvent] = []
        session.onTurn = { id, _ in turns.append(id) }
        session.onEvent = { events.append($0) }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        let marker = try await localLiveReadinessMarker(socket)
        socket.deliver(["type": "conduit.turn", "turn_id": "t1", "text": marker])
        await localLiveSettle(until: { session.state == .ready })

        // The server retries the check's ask: answered with nothing again.
        socket.deliver(["type": "conduit.turn", "turn_id": "t2", "text": marker])
        await localLiveSettle(until: { socket.sent.count >= 4 })
        XCTAssertEqual(socket.sent.last?["turn_id"] as? String, "t2")
        XCTAssertEqual(turns, [])

        // The user's first turn, with the check's response.done never seen:
        // its reply still plays.
        socket.deliver(["type": "conduit.turn", "turn_id": "t3", "text": "What's on today?"])
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "Two meetings."])
        await localLiveSettle(until: { !events.isEmpty })
        XCTAssertEqual(turns, ["t3"])
        XCTAssertEqual(events, [.outputTranscription("Two meetings.")])
        session.stop()
    }

    func testLocalLiveSessionSaysTheGreetingAsTheCheckAnswerOncePerCall() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var events: [GeminiLiveProtocol.ServerEvent] = []
        session.onEvent = { events.append($0) }
        session.greeting = { "Hello there." }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let first = try XCTUnwrap(sockets().first)
        first.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(first, session: session)
        await localLiveSettle(until: { first.sent.count >= 4 })
        let answer = first.sent.dropFirst(2).map { "\($0["type"] as? String ?? ""):\($0["text"] as? String ?? "")" }
        XCTAssertEqual(answer, ["conduit.turn.delta:Hello there.", "conduit.turn.done:"])
        // The greeting is the call's own reply: it plays.
        first.deliver(["type": "response.output_audio_transcript.delta", "delta": "Hello there."])
        await localLiveSettle(until: { !events.isEmpty })
        XCTAssertEqual(events, [.outputTranscription("Hello there.")])

        // A reconnect checks again but doesn't greet again.
        first.serverClose(nil)
        await localLiveSettle(until: { sockets().count == 2 && sockets()[1].sent.isEmpty == false })
        let second = try XCTUnwrap(sockets().last)
        second.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(second, session: session)
        await localLiveSettle(until: { second.sent.count >= 3 })
        XCTAssertEqual(second.sent.dropFirst(2).map { $0["type"] as? String }, ["conduit.turn.done"])
        session.stop()
    }

    func testLocalLiveStuckVideoReconnectsOnceAndStopCancelsTheNextStall() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.supportsVideo = { true }
        session.start()
        defer {
            session.stop()
            sockets().forEach { $0.releaseSend() }
        }
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let first = try XCTUnwrap(sockets().first)
        first.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(first, session: session)
        await localLiveSettle(until: { first.sent.last?["type"] as? String == "conduit.turn.done" })
        XCTAssertEqual(first.sent.last?["type"] as? String, "conduit.turn.done")
        let jpeg = Data(repeating: 1, count: 190_000)
        first.holdsNextSend = true
        session.sendLiveVideoFrame(jpeg)
        await localLiveSettle(until: { first.isHoldingSend })
        XCTAssertTrue(first.isHoldingSend)
        let pcm = Data([1, 0, 3, 0])
        for _ in 0..<LiveVoiceSocketWriter.defaultMaxQueuedAudio { session.send(.audio(pcm)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !first.closed, ContinuousClock.now < deadline {
            session.send(.audio(pcm))
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(first.closed)
        first.releaseSend()
        await localLiveSettle(until: { first.sent.last?["type"] as? String == "conduit.video.frame" })
        await localLiveSettle(until: { sockets().count == 2 && !sockets()[1].sent.isEmpty })
        let second = try XCTUnwrap(sockets().dropFirst().first)
        XCTAssertEqual(first.sent.last?["type"] as? String, "conduit.video.frame")
        second.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(second, session: session)
        session.send(.audio(Data([5, 0])))
        await localLiveSettle(until: { second.sent.last?["type"] as? String == "input_audio_buffer.append" })
        XCTAssertEqual(second.sent.last?["audio"] as? String, Data([5, 0]).base64EncodedString())

        second.holdsNextSend = true
        session.sendLiveVideoFrame(jpeg)
        await localLiveSettle(until: { second.isHoldingSend })
        XCTAssertTrue(second.isHoldingSend)
        for _ in 0...LiveVoiceSocketWriter.defaultMaxQueuedAudio { session.send(.audio(pcm)) }
        session.stop()
        second.releaseSend()
        await localLiveSettle(until: { second.sent.last?["type"] as? String == "conduit.video.frame" })
        XCTAssertTrue(second.closed)
        XCTAssertEqual(session.state, .stopped)
        XCTAssertEqual(sockets().count, 2)
        XCTAssertEqual(second.sent.filter { $0["type"] as? String == "input_audio_buffer.append" }.count, 1)
    }

    /// The upsampler is the connection's: a dropped connection's held
    /// sample never reaches the next connection's first chunk.
    func testLocalLiveReconnectStartsTheMicrophoneStreamAfresh() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let first = try XCTUnwrap(sockets().first)
        first.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(first, session: session)
        // 1, 3 go out as 1, 2; the 3 is held for the next chunk.
        session.send(.audio(Data([1, 0, 3, 0])))
        await localLiveSettle(until: { first.sent.last?["type"] as? String == "input_audio_buffer.append" })

        first.serverClose(nil)
        await localLiveSettle(until: { sockets().count == 2 && sockets()[1].sent.isEmpty == false })
        let second = try XCTUnwrap(sockets().last)
        second.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(second, session: session)
        session.send(.audio(Data([5, 0])))
        await localLiveSettle(until: { second.sent.last?["type"] as? String == "input_audio_buffer.append" })
        XCTAssertEqual(second.sent.last?["audio"] as? String, Data([5, 0]).base64EncodedString(), "Nothing held from the dropped connection")
        session.stop()
    }

    /// Notifier issue 2085: a server that says a line of its own as the call
    /// connects ends that response before it asks Hermes for the check.
    func testLocalLiveSessionWaitsForTheChecksAskPastALineOfTheServersOwn() async throws {
        let (session, sockets) = makeLocalLiveSession()
        var events: [GeminiLiveProtocol.ServerEvent] = []
        session.onEvent = { events.append($0) }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        let marker = try await localLiveReadinessMarker(socket)
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "Welcome."])
        socket.deliver(["type": "response.done"])
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "conduit.turn", "turn_id": "ready", "text": marker])
        await localLiveSettle(until: { session.state != .connecting })
        XCTAssertEqual(session.state, .ready)

        // The check's response never ends: the call's first one still plays.
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "stray"])
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "response.output_audio_transcript.delta", "delta": "Hello"])
        await localLiveSettle(until: { !events.isEmpty })
        XCTAssertEqual(events, [.outputTranscription("Hello")])
        session.stop()
    }

    func testLocalLiveSessionGivesTheChecksOwnResponseTheFullTimeoutToAsk() async throws {
        let (session, sockets) = makeLocalLiveSession(readinessAskGrace: .milliseconds(20))
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        let marker = try await localLiveReadinessMarker(socket)
        // The server's own line ends, and the check's response starts: a
        // cold model may ask long after the grace.
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "response.done"])
        socket.deliver(["type": "response.created"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.state, .connecting)
        socket.deliver(["type": "conduit.turn", "turn_id": "ready", "text": marker])
        await localLiveSettle(until: { session.state != .connecting })
        XCTAssertEqual(session.state, .ready)
        session.stop()
    }

    func testLocalLiveSessionFailsWhenTheServerAnswersWithoutAskingHermes() async throws {
        let (session, sockets) = makeLocalLiveSession(readinessAskGrace: .milliseconds(20))
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        _ = try await localLiveReadinessMarker(socket)
        // A model address that isn't this profile's plugin answers by itself.
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "response.output_audio_transcript.done", "transcript": "Conduit isn't in a Local Live call right now."])
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { if case .failed = session.state { return true }; return false })
        XCTAssertEqual(session.state, .failed(LocalLiveProtocol.answeredWithoutHermesReason))
    }

    func testLocalLiveSessionFailsWhenTheServerNeverAsksHermes() async throws {
        let (session, sockets) = makeLocalLiveSession(readinessTimeout: .milliseconds(50))
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        _ = try await localLiveReadinessMarker(socket)
        await localLiveSettle(until: { if case .failed = session.state { return true }; return false })
        XCTAssertEqual(session.state, .failed(LocalLiveProtocol.readinessTimedOutReason))
    }

    // MARK: Asked turns wait for the server's response (issue 2524)

    /// The text of each conversation item the call asked the server to answer.
    private func localLiveAskedTexts(_ socket: FakeGeminiLiveSocket) -> [String] {
        socket.sent.compactMap { frame in
            guard frame["type"] as? String == "conversation.item.create",
                  let item = frame["item"] as? [String: Any],
                  let content = (item["content"] as? [[String: Any]])?.first else { return nil }
            return content["text"] as? String
        }
    }

    /// The call's own response.create frames (the readiness check's carries
    /// its input in `response`).
    private func localLiveResponseCreates(_ socket: FakeGeminiLiveSocket) -> Int {
        socket.sent.filter { $0["type"] as? String == "response.create" && $0["response"] == nil }.count
    }

    /// A call from Hermes' opening is asked as the call goes ready, while the
    /// readiness check's response is still open: speech-to-speech refuses a
    /// second response.create then, so the opening waits for response.done.
    func testLocalLiveSessionHoldsAnOpeningAskedBeforeTheChecksResponseEnded() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        await localLiveSettle(until: { socket.sent.contains { $0["type"] as? String == "conduit.turn.done" } })

        var sent = 0
        session.send(.textTurn("Hermes called: the build finished."), onSent: { sent += 1 }, onFailure: nil)
        await localLiveSettle(until: { false }, limit: .milliseconds(100))
        XCTAssertEqual(localLiveAskedTexts(socket), [], "held while the check's response is open")
        XCTAssertEqual(sent, 0)

        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { sent == 1 })
        XCTAssertEqual(localLiveAskedTexts(socket), ["Hermes called: the build finished."])
        XCTAssertEqual(socket.sent.last?["type"] as? String, "response.create")

        // A second ask before the first one's response even started waits
        // for that response to end too (the reporter's 50 ms repro).
        session.send(.textTurn("Second"))
        await localLiveSettle(until: { false }, limit: .milliseconds(100))
        XCTAssertEqual(localLiveAskedTexts(socket).count, 1)
        socket.deliver(["type": "response.created"])
        await localLiveSettle(until: { false }, limit: .milliseconds(50))
        XCTAssertEqual(localLiveAskedTexts(socket).count, 1, "the first ask's reply is still going")
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { localLiveAskedTexts(socket).count == 2 })
        XCTAssertEqual(localLiveAskedTexts(socket), ["Hermes called: the build finished.", "Second"])
        session.stop()
    }

    func testLocalLiveSessionAsksAgainWhenTheServerRefusesTheTurnForAnActiveResponse() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { false }, limit: .milliseconds(50))

        session.send(.textTurn("Opening"))
        await localLiveSettle(until: { localLiveAskedTexts(socket).count == 1 })
        // A response the session never heard of was going.
        socket.deliver(["type": "error", "error": [
            "code": "conversation_already_has_active_response",
            "message": "Conversation already has an active response",
        ]])
        await localLiveSettle(until: { false }, limit: .milliseconds(100))
        XCTAssertEqual(localLiveAskedTexts(socket).count, 1, "waits for the response going to end")
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { localLiveResponseCreates(socket) == 2 })
        XCTAssertEqual(localLiveResponseCreates(socket), 2, "asked once more, not dropped")
        XCTAssertEqual(localLiveAskedTexts(socket), ["Opening"], "the server kept the item: the words go once")

        // A refusal for another reason isn't asked again, and doesn't hold
        // the next turn.
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { false }, limit: .milliseconds(50))
        session.send(.textTurn("Bad"))
        await localLiveSettle(until: { localLiveAskedTexts(socket).count == 2 })
        socket.deliver(["type": "error", "error": ["message": "Invalid item"]])
        await localLiveSettle(until: { false }, limit: .milliseconds(50))
        session.send(.textTurn("Next"))
        await localLiveSettle(until: { localLiveAskedTexts(socket).count == 3 })
        XCTAssertEqual(Array(localLiveAskedTexts(socket).suffix(2)), ["Bad", "Next"])
        session.stop()
    }

    /// The server starts a response on the user's speech while the asked
    /// turn is on its way: that response.created isn't the turn's, and the
    /// refusal that follows still asks again.
    func testLocalLiveSessionAsksAgainWhenTheUsersOwnResponseStartedFirst() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { false }, limit: .milliseconds(50))

        session.send(.textTurn("Opening"))
        await localLiveSettle(until: { localLiveResponseCreates(socket) == 1 })
        socket.deliver(["type": "response.created"])
        socket.deliver(["type": "error", "error": ["code": "conversation_already_has_active_response"]])
        await localLiveSettle(until: { false }, limit: .milliseconds(100))
        XCTAssertEqual(localLiveResponseCreates(socket), 1, "waits for the user's reply to end")
        socket.deliver(["type": "response.done"])
        await localLiveSettle(until: { localLiveResponseCreates(socket) == 2 })
        XCTAssertEqual(localLiveResponseCreates(socket), 2)
        XCTAssertEqual(localLiveAskedTexts(socket), ["Opening"])
        session.stop()
    }

    func testLocalLiveSessionSendsAHeldTurnWhenTheServerNeverEndsItsResponse() async throws {
        let (session, sockets) = makeLocalLiveSession(heldTurnLimit: .milliseconds(50))
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(socket, session: session)
        session.send(.textTurn("Opening"))
        await localLiveSettle(until: { localLiveAskedTexts(socket).count == 1 })
        XCTAssertEqual(localLiveAskedTexts(socket), ["Opening"], "tried anyway after the limit")
        session.stop()
    }

    func testLocalLiveSessionFailsAHeldTurnWhenItsConnectionEnds() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let first = try XCTUnwrap(sockets().first)
        first.deliver(["type": "session.updated"])
        try await passLocalLiveReadiness(first, session: session)
        var failed = 0
        session.send(.textTurn("Opening"), onSent: nil, onFailure: { failed += 1 })
        first.serverClose(nil)
        await localLiveSettle(until: { failed == 1 })
        XCTAssertEqual(failed, 1, "its sender asks again on the next connection")
        XCTAssertEqual(localLiveAskedTexts(first), [])
        session.stop()
    }

    func testLocalLiveSessionGoesReadyWhenTheServerCantTakeTheCheck() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated"])
        _ = try await localLiveReadinessMarker(socket)
        socket.deliver(["type": "error", "error": ["message": "Unsupported conversation"]])
        await localLiveSettle(until: { session.state == .ready })
        XCTAssertEqual(session.state, .ready)
        session.stop()
    }

    func testLocalLiveFilesTheDefaultProfileTheWayItsKeyNamesIt() throws {
        XCTAssertEqual(LocalLiveProtocol.profileQueryItems("default"), [], "the key for the dashboard's own profile names no profile")
        XCTAssertEqual(LocalLiveProtocol.profileQueryItems(""), [])
        XCTAssertEqual(LocalLiveProtocol.profileQueryItems("work"), [URLQueryItem(name: "profile", value: "work")])
        let request = try HermesVoiceGateway.speechServerSpeechRequest(
            baseURL: "https://hermes.example", ticket: "t", profile: "default", cloudflareAccess: nil)
        let items = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(items.first { $0.name == "profile" })
        XCTAssertEqual(items.first { $0.name == "mode" }?.value, "speak")
    }

    func testVoiceRoutesNameAnotherProfileAsConduitProfileWhenThePluginTakesIt() throws {
        // Hermes 0.22.3+ sends ?profile=<another profile> to that profile's
        // plugin host, which has no sockets (#1336).
        var plugin = NotifierPluginStatus()
        XCTAssertEqual(plugin.dashboardProfileParameter, "profile", "not asked yet: as before")
        plugin.state = .reported(version: "0.89.0", capabilities: ["local-live"])
        XCTAssertEqual(plugin.dashboardProfileParameter, "profile", "an older plugin keeps ?profile=")
        plugin.state = .reported(version: "0.90.0", capabilities: ["local-live", DashboardPath.dashboardProfilesCapability])
        XCTAssertEqual(plugin.dashboardProfileParameter, DashboardPath.conduitProfileParameter)

        XCTAssertEqual(DashboardPath.withProfile(LocalLiveProtocol.statusPath, profile: "work", parameter: "conduit_profile"),
                       LocalLiveProtocol.statusPath + "?conduit_profile=work")
        XCTAssertEqual(DashboardPath.withProfile(LocalLiveProtocol.statusPath, profile: "default", parameter: "conduit_profile"),
                       LocalLiveProtocol.statusPath, "the dashboard's own profile still goes without one")
        XCTAssertEqual(LocalLiveProtocol.profileQueryItems("work", parameter: "conduit_profile"),
                       [URLQueryItem(name: "conduit_profile", value: "work")])
        // Grok's and the listening socket: as before with ?profile=, and
        // without the dashboard's own profile with ?conduit_profile=.
        XCTAssertEqual(DashboardPath.socketProfileItems("default", parameter: "profile"),
                       [URLQueryItem(name: "profile", value: "default")])
        XCTAssertEqual(DashboardPath.socketProfileItems("default", parameter: "conduit_profile"), [])
        XCTAssertEqual(DashboardPath.socketProfileItems("work", parameter: "conduit_profile"),
                       [URLQueryItem(name: "conduit_profile", value: "work")])
        let speak = try HermesVoiceGateway.speechServerSpeechRequest(
            baseURL: "https://hermes.example", ticket: "t", profile: "work", profileParameter: "conduit_profile", cloudflareAccess: nil)
        let speakItems = URLComponents(url: try XCTUnwrap(speak.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(speakItems.first { $0.name == "conduit_profile" }?.value, "work")
        XCTAssertNil(speakItems.first { $0.name == "profile" })
        let listen = try HermesVoiceGateway.speechServerRequest(
            baseURL: "https://hermes.example", ticket: "t", profile: "work", profileParameter: "conduit_profile", cloudflareAccess: nil)
        let listenItems = URLComponents(url: try XCTUnwrap(listen.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(listenItems.first { $0.name == "conduit_profile" }?.value, "work")
        XCTAssertNil(listenItems.first { $0.name == "profile" })
    }

    func testLocalLiveSetupCopiesAsOneBlockForAnAgent() throws {
        let status = SpeechServerVoiceStatus(response: [
            "available": true,
            "model_path": "/api/plugins/conduit_push/local-live/v1",
            "model_name": "conduit",
            "api_key": "cll1.-.secret",
            "speech_server": ["url": "ws://10.0.0.5:8765/v1/realtime"],
        ], dashboardBaseURL: "https://hermes.example")
        let setup = try XCTUnwrap(status.agentSetupText)
        XCTAssertTrue(setup.contains("ws://10.0.0.5:8765/v1/realtime"))
        XCTAssertTrue(setup.contains("base URL: https://hermes.example/api/plugins/conduit_push/local-live/v1"))
        XCTAssertTrue(setup.contains("API key: cll1.-.secret"))
        XCTAssertTrue(setup.contains(try XCTUnwrap(status.serverFlags)))
        XCTAssertTrue(setup.contains("--num_pipelines 2"))
        XCTAssertNil(SpeechServerVoiceStatus(unavailable: "No key").agentSetupText)
    }

    func testLocalLiveSessionFailsWhenTheServerRefusesTheSetup() async throws {
        let (session, sockets) = makeLocalLiveSession()
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "error", "error": ["message": "Only 'realtime' session type is supported"]])
        await localLiveSettle(until: { if case .failed = session.state { return true }; return false })
        guard case .failed(let message) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertTrue(message.contains("Only 'realtime' session type is supported"), message)
    }
}

// MARK: - Turns

@MainActor
private final class LocalLiveTurnScript {
    var busy = false
    var chat = LocalLiveTurnRunner.Chat(runtimeID: "rt-1")
    var submission: LocalLiveTurnRunner.Submission = .started(runtimeID: "rt-1")
    var redirectResult: VoiceRedirectResult = .redirected
    var busyReadFails = false
    /// Runs while a correction is on its way to Hermes.
    var duringRedirect: (@MainActor () async -> Void)?
    /// What Hermes admits the next send as, and what runs before it says.
    var admission: String?
    var duringSubmit: (() -> Void)?
    private(set) var submitted: [String] = []
    private(set) var redirected: [String] = []
    private(set) var spoken: [String] = []
    private(set) var done: [String] = []
    private(set) var shown: [String] = []
    private(set) var approvalAnswers: [String] = []
    var hasScreen = true

    func makeRunner() -> LocalLiveTurnRunner {
        let runner = LocalLiveTurnRunner(backend: LocalLiveTurnRunner.Backend(
            resolveChat: { [unowned self] in self.chat },
            isBusy: { [unowned self] _ in
                if self.busyReadFails { throw URLError(.timedOut) }
                return self.busy
            },
            submit: { [unowned self] _, text in
                self.submitted.append(text)
                self.duringSubmit?()
                if let admission = self.admission { SubmissionReceipts.current?.note(admission) }
                return self.submission
            },
            redirect: { [unowned self] _, text in
                self.redirected.append(text)
                await self.duringRedirect?()
                return self.redirectResult
            },
            respondToApproval: { [unowned self] _, choice, _ in
                self.approvalAnswers.append(choice)
                return true
            }
        ))
        runner.onDelta = { [unowned self] id, text in self.spoken.append("\(id):\(text)") }
        runner.onDone = { [unowned self] id in self.done.append(id) }
        runner.onVisual = { [unowned self] markdown in
            self.shown.append(markdown)
            return self.hasScreen
        }
        return runner
    }
}

@MainActor
extension VoiceConversationControllerTests {
    /// Issue 1797: a call whose chat was deleted goes on in a new one, on
    /// the lost chat's bot, kept for the rest of the call.
    func testLocalLiveCallGoesOnInANewChatWhenItsChatWasDeleted() async throws {
        let attached = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot", title: "Furina", profile: "furina")
        var made: [String?] = []
        let create: @MainActor (String?) async throws -> VoiceThreadTarget = { profile in
            made.append(profile)
            return VoiceThreadTarget(runtimeSessionID: "rt-new\(made.count)", storedSessionID: "st-new\(made.count)", title: "", profile: profile)
        }

        // Found: the attached chat, then the call's own.
        var live = try await LocalLiveTurnRunner.callChat(attached: attached, own: nil, runtime: { _ in "rt-bot-2" }, create: create)
        XCTAssertEqual(live.chat, LocalLiveTurnRunner.Chat(runtimeID: "rt-bot-2", profile: "furina"))
        XCTAssertNil(live.own)
        XCTAssertTrue(made.isEmpty)

        // The attached chat is gone: a new chat on its bot, kept as the call's own.
        let lost = try await LocalLiveTurnRunner.callChat(attached: attached, own: nil, runtime: { _ in nil }, create: create)
        XCTAssertEqual(made, ["furina"])
        XCTAssertEqual(lost.chat, LocalLiveTurnRunner.Chat(runtimeID: "rt-new1", profile: "furina"))
        XCTAssertEqual(lost.own?.storedSessionID, "st-new1")

        // The next turn runs there.
        live = try await LocalLiveTurnRunner.callChat(attached: nil, own: lost.own, runtime: { $0.runtimeSessionID }, create: create)
        XCTAssertEqual(live.chat.runtimeID, "rt-new1")
        XCTAssertEqual(live.own, lost.own)
        XCTAssertEqual(made.count, 1)

        // Resumed on another runtime: the own chat follows it (no stored id),
        // so isDeletedChat matches a delete that names only the new runtime.
        let legacy = VoiceThreadTarget(runtimeSessionID: "rt-old", storedSessionID: nil, title: "")
        let resumed = try await LocalLiveTurnRunner.callChat(attached: nil, own: legacy, runtime: { _ in "rt-reopened" }, create: create)
        XCTAssertEqual(resumed.chat.runtimeID, "rt-reopened")
        XCTAssertEqual(resumed.own?.runtimeSessionID, "rt-reopened")
        XCTAssertEqual(made.count, 1)

        // A call from Home whose own chat was deleted makes another.
        let home = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: "st-home", title: "")
        let again = try await LocalLiveTurnRunner.callChat(attached: nil, own: home, runtime: { _ in nil }, create: create)
        XCTAssertEqual(made, ["furina", nil])
        XCTAssertEqual(again.chat, LocalLiveTurnRunner.Chat(runtimeID: "rt-new2"))
        XCTAssertEqual(again.own?.runtimeSessionID, "rt-new2")

        // Any other failure is the turn's: the chat is kept.
        do {
            _ = try await LocalLiveTurnRunner.callChat(attached: nil, own: home, runtime: { _ in throw URLError(.timedOut) }, create: create)
            XCTFail("a failed resume isn't a deleted chat")
        } catch {}
        XCTAssertEqual(made.count, 2)
    }

    func testLocalLiveYesAnswersTheApprovalTheReplyWaitsOn() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Clear the old logs")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        let approval = ApprovalActivity(sessionId: "rt-1", requestId: "req-1", command: "rm -rf logs/old",
                                        description: "Delete the old logs", choices: nil, allowPermanent: false,
                                        smartDenied: false, status: .pending, choice: nil, error: nil)
        runner.observe(.approval(sessionId: "rt-1", activity: approval))
        XCTAssertTrue(script.spoken.last?.contains("Delete the old logs") == true, "the call says what it asks")

        // The yes answers it: it isn't put into the paused reply or sent as a turn.
        runner.start(turnID: "t2", text: "Yes")
        await localLiveSettle(until: { !script.approvalAnswers.isEmpty })
        XCTAssertEqual(script.approvalAnswers, ["once"])
        XCTAssertEqual(script.redirected, [])
        XCTAssertEqual(script.submitted, ["Clear the old logs"])
        // The reply goes on and answers the turn that said yes.
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Done."))
        XCTAssertEqual(script.spoken.last, "t2:Done.")
    }

    /// The words waited in the chat's queue and were taken back there: the
    /// turn ends, so a later reply in the chat isn't spoken as its answer.
    /// Another message withdrawn, a background update say, ends nothing.
    func testLocalLiveTurnEndsWhenItsOwnWaitingMessageIsWithdrawn() async {
        let script = LocalLiveTurnScript()
        script.admission = "adm-1"
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "What's next?")
        await localLiveSettle(until: { script.submitted.count == 1 })
        runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-update"))
        XCTAssertTrue(runner.isFollowingReply)
        XCTAssertEqual(script.done, [])
        runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-1"))
        XCTAssertFalse(runner.isFollowingReply)
        XCTAssertEqual(script.done, ["t1"])
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Someone else's answer."))
        XCTAssertEqual(script.spoken, [])

        // Withdrawn before Hermes' receipt came back.
        script.admission = "adm-2"
        script.duringSubmit = { runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-2")) }
        runner.start(turnID: "t2", text: "And after that?")
        await localLiveSettle(until: { script.done.count == 2 })
        XCTAssertEqual(script.done, ["t1", "t2"])
        XCTAssertFalse(runner.isFollowingReply)
    }

    /// The words still wait in the queue while newer ones go into the reply
    /// running there, or behind it: the older ones taken back, then or while
    /// the newer are on their way, leave the newer turn its answer.
    func testLocalLiveNewerTurnKeepsItsAnswerWhenOlderWaitingWordsAreWithdrawn() async {
        for (result, whileCorrecting) in [(VoiceRedirectResult.redirected, false), (.redirected, true), (.queued, false)] {
            let script = LocalLiveTurnScript()
            script.admission = "adm-1"
            script.redirectResult = result
            let runner = script.makeRunner()
            runner.start(turnID: "t1", text: "What's next?")
            await localLiveSettle(until: { script.submitted.count == 1 })
            let withdraw = { runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-1")) }
            if whileCorrecting { script.duringRedirect = withdraw }
            runner.start(turnID: "t2", text: "Only today's, please")
            await localLiveSettle(until: { script.redirected.count == 1 && !runner.isCorrecting })
            if !whileCorrecting { withdraw() }
            XCTAssertTrue(runner.isFollowingReply)
            XCTAssertEqual(script.done, [])
            if result == .queued {
                runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m0", content: "", reasoning: nil))
            }
            runner.observe(.messageDelta(sessionId: "rt-1", text: "One meeting."))
            runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "One meeting.", reasoning: nil))
            XCTAssertEqual(script.spoken, ["t2:One meeting."])
            XCTAssertEqual(script.done, ["t2"])
        }
    }

    /// Taken back after the newer turn began but before its words went
    /// anywhere, the older words leave it to go on as a turn of its own;
    /// also when their receipt, which names them, comes only then.
    func testLocalLiveNewerTurnStillGoesWhenOlderWordsAreWithdrawnBeforeItSends() async {
        for beforeReceipt in [false, true] {
            let script = LocalLiveTurnScript()
            script.admission = "adm-1"
            let runner = script.makeRunner()
            let newer = {
                runner.start(turnID: "t2", text: "Only today's, please")
                runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-1"))
            }
            if beforeReceipt {
                script.duringSubmit = {
                    script.duringSubmit = nil
                    newer()
                }
            }
            runner.start(turnID: "t1", text: "What's next?")
            await localLiveSettle(until: { script.submitted.count >= 1 })
            if !beforeReceipt {
                // Past its receipt, so the notice is known to be its own.
                for _ in 0..<50 { await Task.yield() }
                newer()
            }
            XCTAssertEqual(script.done, [], "the newer turn isn't over")
            await localLiveSettle(until: { script.submitted.count == 2 }, limit: .seconds(2))
            XCTAssertEqual(script.submitted, ["What's next?", "Only today's, please"])
            XCTAssertEqual(script.redirected, [], "no reply runs there to take them")
            runner.observe(.messageDelta(sessionId: "rt-1", text: "One meeting."))
            runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "One meeting.", reasoning: nil))
            XCTAssertEqual(script.spoken, ["t2:One meeting."])
            XCTAssertEqual(script.done, ["t2"])
        }
    }

    /// A correction answered only after its call hung up and another began
    /// says nothing about the new call's reply, whose turn still ends when
    /// its own words are taken back.
    func testLocalLiveALateCorrectionLeavesTheNextCallsTurnAlone() async {
        let script = LocalLiveTurnScript()
        script.admission = "adm-1"
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "What's next?")
        await localLiveSettle(until: { script.submitted.count == 1 })
        var answered = false
        script.duringRedirect = {
            runner.reset()
            script.admission = "adm-2"
            runner.start(turnID: "n1", text: "Hello again")
            await localLiveSettle(until: { script.submitted.count == 2 })
            for _ in 0..<50 { await Task.yield() }
            answered = true
        }
        runner.start(turnID: "t2", text: "Only today's, please")
        await localLiveSettle(until: { answered })
        for _ in 0..<50 { await Task.yield() }
        runner.observe(.queuedMessageWithdrawn(sessionId: "rt-1", admissionID: "adm-2"))
        XCTAssertEqual(script.done, ["n1"])
        XCTAssertFalse(runner.isFollowingReply)
    }

    func testLocalLiveTurnStreamsHermesReplyAsItIsWritten() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "  What's on today?  ")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        XCTAssertEqual(script.submitted, ["What's on today?"])

        runner.observe(.messageDelta(sessionId: "other-chat", text: "not this call's"))
        runner.observe(.messageStart(sessionId: "rt-1"))
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Two "))
        runner.observe(.messageDelta(sessionId: "rt-1", text: "meetings."))
        XCTAssertEqual(script.spoken, ["t1:Two ", "t1:meetings."])
        XCTAssertEqual(script.done, [])
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Two meetings.", reasoning: nil))
        XCTAssertEqual(script.spoken, ["t1:Two ", "t1:meetings."], "the reply isn't said twice")
        XCTAssertEqual(script.done, ["t1"])
        XCTAssertFalse(runner.isFollowingReply)
    }

    func testLocalLiveTurnLeavesNarratedActionsOutOfSpeech() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Is it done?")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        let chunks = ["Order! *sets", " down the gav", "el* The heist ", "is done, 5 * 3", " ways."]
        for chunk in chunks {
            runner.observe(.messageDelta(sessionId: "rt-1", text: chunk))
        }
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: chunks.joined(), reasoning: nil))
        // A dropped action leaves a space, which can double across deltas.
        let said = script.spoken.map { $0.replacingOccurrences(of: "t1:", with: "") }.joined()
            .replacingOccurrences(of: "  ", with: " ")
        XCTAssertEqual(said, "Order! The heist is done, 5 * 3 ways.", "the action is left out, the spaced * is said")
        XCTAssertEqual(script.done, ["t1"])
    }

    func testLocalLiveSaysHeldWordsBeforeTheCallsOwnLine() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Clear the old logs")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Let me check *the calendar for"))
        let approval = ApprovalActivity(sessionId: "rt-1", requestId: "req-1", command: "rm -rf logs/old",
                                        description: "Delete the old logs", choices: nil, allowPermanent: false,
                                        smartDenied: false, status: .pending, choice: nil, error: nil)
        runner.observe(.approval(sessionId: "rt-1", activity: approval))
        let said = script.spoken.map { $0.replacingOccurrences(of: "t1:", with: "") }.joined()
        XCTAssertTrue(said.hasPrefix("Let me check *the calendar for\n"), "an unclosed marker's words are said, not dropped")
        XCTAssertTrue(said.contains("Delete the old logs"))
    }

    func testLocalLiveTurnShowsWhatsToBeSeenAndSaysTheRest() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Weather this week?")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        let reply = "Mild all week.\n| Day | High |\n|---|---|\n| Mon | 20 |\nSee [the forecast](https://example.com/f)."
        for chunk in stride(from: 0, to: reply.count, by: 4) {
            let start = reply.index(reply.startIndex, offsetBy: chunk)
            let end = reply.index(start, offsetBy: 4, limitedBy: reply.endIndex) ?? reply.endIndex
            runner.observe(.messageDelta(sessionId: "rt-1", text: String(reply[start..<end])))
        }
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: reply, reasoning: nil))
        let said = script.spoken.map { $0.replacingOccurrences(of: "t1:", with: "") }.joined()
        XCTAssertEqual(said, "Mild all week.\nSee the forecast.\n" + LocalLiveTurnRunner.onScreenLine)
        XCTAssertEqual(script.shown, ["| Day | High |\n|---|---|\n| Mon | 20 |\n\n- [the forecast](https://example.com/f)"])
        XCTAssertEqual(script.done, ["t1"])
    }

    func testLocalLiveTurnDoesntShowWhatHermesShowedOrHasNoScreenFor() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Show me the table")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.observe(.toolStart(sessionId: "rt-1", toolName: PresentedCard.toolName, toolInput: nil))
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "It's up.\n| a |", reasoning: nil))
        XCTAssertEqual(script.shown, [], "conduit_show already put it on screen")
        XCTAssertEqual(script.spoken, ["t1:It's up.\n"])

        script.hasScreen = false
        runner.start(turnID: "t2", text: "And the code?")
        await localLiveSettle(until: { script.submitted.count == 2 })
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m2", content: "Here.\n```\nx = 1\n```", reasoning: nil))
        XCTAssertEqual(script.shown, ["```\nx = 1\n```"])
        XCTAssertEqual(script.spoken.last, "t2:Here.\n", "no screen took it: the call doesn't say it's there")

        script.hasScreen = true
        runner.start(turnID: "t3", text: "And now?")
        await localLiveSettle(until: { script.submitted.count == 3 })
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m3", content: "Now.\n| b |", reasoning: nil))
        XCTAssertEqual(Array(script.spoken.suffix(2)), ["t3:Now.\n", "t3:" + LocalLiveTurnRunner.onScreenLine],
                       "a line already ended: no extra pause")

        // A card stands for the tables, but a file the reply attached still shows.
        runner.start(turnID: "t4", text: "And the report?")
        await localLiveSettle(until: { script.submitted.count == 4 })
        runner.observe(.toolStart(sessionId: "rt-1", toolName: PresentedCard.toolName, toolInput: nil))
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: "m4", content: "It's up.\nMEDIA:/r.pdf\n| c |", reasoning: nil))
        XCTAssertEqual(script.shown.last, "MEDIA:/r.pdf")
        XCTAssertEqual(Array(script.spoken.suffix(2)), ["t4:It's up.\n", "t4:" + LocalLiveTurnRunner.onScreenLine])
        XCTAssertEqual(script.done, ["t1", "t2", "t3", "t4"])
    }

    func testSpokenVisualSplitterGivesTheSameResultHoweverTheReplyIsSplit() {
        let reply = """
        Here's the plan, or https://example.com/plan.
        https://example.com/raw
        ```swift
        let x = 1
        ```
        Inline ![chart](https://example.com/c.png) and [a link](https://example.com/l)!
        ~~~
        open fence
        """
        func split(every size: Int) -> (String, String) {
            var splitter = SpokenVisualSplitter()
            var said = ""
            var index = reply.startIndex
            while index < reply.endIndex {
                let end = reply.index(index, offsetBy: size, limitedBy: reply.endIndex) ?? reply.endIndex
                said += splitter.feed(String(reply[index..<end]))
                index = end
            }
            said += splitter.finish()
            return (said, splitter.visualMarkdown)
        }
        let whole = split(every: reply.count)
        XCTAssertEqual(whole.0, "Here's the plan, or .\nInline  and a link!\n")
        XCTAssertEqual(whole.1, """
        - https://example.com/plan
        - https://example.com/raw

        ```swift
        let x = 1
        ```

        - ![chart](https://example.com/c.png)
        - [a link](https://example.com/l)

        ~~~
        open fence
        ~~~
        """)
        // A word ending in "h" or "ht" is said whole, at once.
        var words = SpokenVisualSplitter()
        XCTAssertEqual(words.feed("Go with"), "Go with")
        XCTAssertEqual(words.feed(" light h"), " light ")
        XCTAssertEqual(words.feed("ttps://a.b ok"), " ok")
        XCTAssertEqual(words.visualMarkdown, "- https://a.b")
        // So is a word ending in "!".
        var exclaimed = SpokenVisualSplitter()
        XCTAssertEqual(exclaimed.feed("Hello!"), "Hello!")
        XCTAssertEqual(exclaimed.feed(" See !"), " See ")
        // A fence opened with a language inside a block is content, not its end.
        var nested = SpokenVisualSplitter()
        XCTAssertEqual(nested.feed("```markdown\n```bash\nls\n"), "", "ls is still inside the block")
        XCTAssertEqual(nested.feed("```\nAfter.\n"), "After.\n")
        XCTAssertEqual(nested.visualMarkdown, "```markdown\n```bash\nls\n```")

        for size in 1...9 {
            let parts = split(every: size)
            XCTAssertEqual(parts.0, whole.0, "split every \(size)")
            XCTAssertEqual(parts.1, whole.1, "split every \(size)")
        }
    }

    func testSpokenVisualSplitterLeavesFileTagsUnsaid() {
        // Ernest's Local voice call on the farm (2026-10-28): his reply was
        // a text_to_speech file tag, which the speech server read out.
        let reply = "Here's your briefing.\nMEDIA:/opt/data/cache/audio/tts_20261028_111922_603221.mp3\nSocial media: fine, and MEDIA:/tmp/b.pdf too [[audio_as_voice]]"
        func split(every size: Int) -> String {
            var splitter = SpokenVisualSplitter()
            var said = ""
            var index = reply.startIndex
            while index < reply.endIndex {
                let end = reply.index(index, offsetBy: size, limitedBy: reply.endIndex) ?? reply.endIndex
                said += splitter.feed(String(reply[index..<end]))
                index = end
            }
            return said + splitter.finish()
        }
        let whole = split(every: reply.count)
        XCTAssertFalse(whole.contains("MEDIA"), whole)
        XCTAssertFalse(whole.contains("/opt/"), whole)
        XCTAssertFalse(whole.contains("[["), whole)
        XCTAssertTrue(whole.hasPrefix("Here's your briefing.\nSocial media: fine, and"), whole)
        for size in 1...9 {
            XCTAssertEqual(split(every: size), whole, "split every \(size)")
        }
        XCTAssertEqual(SpokenMediaTagFilter.filter("MEDIA:/opt/data/cache/audio/tts_1.mp3"), "", "only a tag: nothing said")
        XCTAssertEqual(SpokenMediaTagFilter.filter("Call me Medina, not media."), "Call me Medina, not media.")
        // The files go on the call's screen, as the chat shows them.
        var splitter = SpokenVisualSplitter()
        _ = splitter.feed(reply) + splitter.finish()
        XCTAssertEqual(splitter.visualMarkdown, "MEDIA:/opt/data/cache/audio/tts_20261028_111922_603221.mp3\nMEDIA:/tmp/b.pdf")
        // A tag written as a link is said by its label, and its file goes on
        // the screen as a file, not as a link.
        splitter.reset()
        XCTAssertEqual(splitter.feed("See [the report](MEDIA:/r.pdf) now.\n") + splitter.finish(), "See the report now.\n")
        XCTAssertEqual(splitter.visualMarkdown, "MEDIA:/r.pdf")
        splitter.reset()
        XCTAssertEqual(splitter.feed("See [the report](media:/r.pdf) now.\n") + splitter.finish(), "See the report now.\n")
        XCTAssertEqual(splitter.visualMarkdown, "MEDIA:/r.pdf")
        // A reply the call cuts off for its own line keeps its files.
        splitter.reset()
        _ = splitter.feed("Here you go.\nMEDIA:/r.pdf\nAnd then")
        splitter.dropSpeech()
        XCTAssertEqual(splitter.fileMarkdown, "MEDIA:/r.pdf")
        XCTAssertEqual(splitter.visualMarkdown, "MEDIA:/r.pdf")
        // An image of Hermes' own on its line is a file as well.
        splitter.reset()
        _ = splitter.feed("![chart](MEDIA:/tmp/a.png)\nDone.") + splitter.finish()
        XCTAssertEqual(splitter.fileMarkdown, "MEDIA:/tmp/a.png")
        // One with words after it is said, and its file shown.
        splitter.reset()
        XCTAssertEqual(splitter.feed("![chart](MEDIA:/tmp/a.png) Here it is.\n") + splitter.finish(), "chart Here it is.\n")
        XCTAssertEqual(splitter.fileMarkdown, "MEDIA:/tmp/a.png")
        // Windows line ends read as lines, however they arrive.
        let crlf = "Here you go.\r\nMEDIA:/r.pdf\r\nDone."
        let scalars = Array(crlf.unicodeScalars)
        for size in [1, 2, scalars.count] {
            splitter.reset()
            var said = ""
            for start in stride(from: 0, to: scalars.count, by: size) {
                var piece = String.UnicodeScalarView()
                piece.append(contentsOf: scalars[start..<min(start + size, scalars.count)])
                said += splitter.feed(String(piece))
            }
            XCTAssertEqual(said + splitter.finish(), "Here you go.\nDone.", "split every \(size)")
            XCTAssertEqual(splitter.fileMarkdown, "MEDIA:/r.pdf")
        }
    }

    func testLocalLiveTurnSaysAWholeReplyThatCameWithoutDeltas() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Hi")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Hello there.", reasoning: nil))
        XCTAssertEqual(script.spoken, ["t1:Hello there."])
        XCTAssertEqual(script.done, ["t1"])
    }

    func testLocalLiveSaysWhyATurnCouldNotGoToTheChat() {
        // #1061: the chat is open in Hermes Desktop and couldn't be taken
        // over. The call says so rather than a bare failure.
        let reason = AppLocalization.string("This chat is open in Hermes Desktop. Take it over to send from here.", table: .chat)
        XCTAssertEqual(LocalLiveTurnRunner.spokenFailure(for: VoiceAudioError.unavailable(reason)), reason)
        XCTAssertEqual(LocalLiveTurnRunner.spokenFailure(for: VoiceThreadBusyError()), LocalLiveTurnRunner.busyLine)
        XCTAssertEqual(LocalLiveTurnRunner.spokenFailure(for: URLError(.timedOut)), LocalLiveTurnRunner.failureLine)
    }

    func testLocalLiveTurnWaitsForNoTypedTurnAndSaysTheChatIsBusy() async {
        let script = LocalLiveTurnScript()
        script.busy = true
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Hi")
        await localLiveSettle(until: { !script.done.isEmpty })
        XCTAssertEqual(script.submitted, [], "a turn already running in the chat is never steered")
        XCTAssertEqual(script.spoken, ["t1:\(LocalLiveTurnRunner.busyLine)"])
        XCTAssertEqual(script.done, ["t1"])

        // A chat whose state can't be read isn't sent to either.
        script.busy = false
        script.busyReadFails = true
        runner.start(turnID: "t2", text: "Hi")
        await localLiveSettle(until: { script.done.count == 2 })
        XCTAssertEqual(script.submitted, [])
        XCTAssertEqual(script.spoken.last, "t2:\(LocalLiveTurnRunner.failureLine)")
    }

    func testLocalLiveSaysWhatHermesDidWithWordsItDidNotStartATurnFor() async {
        let script = LocalLiveTurnScript()
        script.submission = .notStarted(message: "Queued in the chat.")
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Hi")
        await localLiveSettle(until: { !script.done.isEmpty })
        XCTAssertEqual(script.spoken, ["t1:Queued in the chat."])
        XCTAssertFalse(runner.isFollowingReply)
    }

    func testLocalLiveTurnSpokenOverHermesGoesIntoTheRunningReply() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Check my email")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Looking"))

        // The user speaks again: the plugin cancels t1 and sends t2.
        runner.cancel(turnID: "t1")
        // The talked-over reply's words still in flight aren't t2's answer.
        script.duringRedirect = { runner.observe(.messageDelta(sessionId: "rt-1", text: " through everything")) }
        runner.start(turnID: "t2", text: "only the work inbox")
        await localLiveSettle(until: { !script.redirected.isEmpty && !runner.isCorrecting })
        script.duringRedirect = nil
        XCTAssertEqual(script.spoken, ["t1:Looking"])
        XCTAssertEqual(script.redirected, ["only the work inbox"])
        XCTAssertEqual(script.submitted, ["Check my email"], "no second turn starts")

        // The marker for the cut-off words isn't the reply's end.
        runner.observe(.messageInterrupted(sessionId: "rt-1"))
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: nil, reasoning: nil))
        XCTAssertEqual(script.done, ["t2"], "an empty completion still ends the turn")

        script.redirectResult = .notRunning
        runner.start(turnID: "t3", text: "Thanks")
        await localLiveSettle(until: { script.submitted.count == 2 })
        XCTAssertEqual(script.redirected.count, 1, "nothing was running to redirect into")
        XCTAssertEqual(script.submitted.last, "Thanks")
    }

    func testLocalLiveTurnsRunOneAtATimeAndSkipOnesTheUserTalkedOver() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Check my email")
        await localLiveSettle(until: { !script.submitted.isEmpty })

        // Two turns back to back: the first was let go before it ran.
        runner.start(turnID: "t2", text: "only the work")
        runner.start(turnID: "t3", text: "only the work inbox")
        await localLiveSettle(until: { !script.redirected.isEmpty && !runner.isCorrecting })
        // t2 ran before t3 in the chain: it is settled too.
        XCTAssertEqual(script.redirected, ["only the work inbox"])
        XCTAssertEqual(script.submitted, ["Check my email"])
    }

    func testLocalLiveCancelledTurnStopsSpeakingButHermesKeepsWorking() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Plan my week")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.cancel(turnID: "t1")
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Monday…"))
        XCTAssertEqual(script.spoken, [])
        XCTAssertTrue(runner.isFollowingReply, "the reply still lands in the chat")
        runner.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Monday…", reasoning: nil))
        XCTAssertEqual(script.done, [], "the plugin already let the cancelled turn go")
        XCTAssertFalse(runner.isFollowingReply)
    }

    func testLocalLiveTurnSaysWhenHermesRanIntoAnError() async {
        let script = LocalLiveTurnScript()
        let runner = script.makeRunner()
        runner.start(turnID: "t1", text: "Delete the old files")
        await localLiveSettle(until: { !script.submitted.isEmpty })
        runner.observe(.messageError(sessionId: "other", message: "x"))
        XCTAssertEqual(script.done, [])
        runner.observe(.messageError(sessionId: "rt-1", message: "Provider timeout"))
        XCTAssertEqual(script.spoken, ["t1:\(LocalLiveTurnRunner.errorLine)"])
        XCTAssertEqual(script.done, ["t1"])

        runner.start(turnID: "t2", text: "Try again")
        await localLiveSettle(until: { script.submitted.count == 2 })
        runner.observe(.messageDelta(sessionId: "rt-1", text: "Here's the table:\n| a |"))
        runner.observe(.messageError(sessionId: "rt-1", message: "Provider timeout"))
        XCTAssertEqual(Array(script.spoken.suffix(2)), ["t2:Here's the table:\n", "t2:\(LocalLiveTurnRunner.errorLine)"],
                       "what the broken reply still held isn't said after the call's line")
        XCTAssertEqual(script.shown, [])
    }
}

// MARK: - Mode

@MainActor
extension AppStateVoiceCapabilityTests {
    func testLocalLiveIsOneLiveModeAndOpensItsOwnSheet() async {
        let defaults = makeScratchDefaults("LocalLiveAppState")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: false, supportsSpeech: false, unavailableReason: "No STT"),
            isVoiceEnabled: false,
            transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        XCTAssertFalse(appState.isLocalLiveEnabled, "Off by default")
        XCTAssertNil(appState.configuredLiveVoiceEngine(profile: appState.activeProfile))

        appState.setGrokLiveEnabled(true)
        appState.setLocalLiveEnabled(true)
        XCTAssertTrue(appState.isLocalLiveEnabled)
        XCTAssertFalse(appState.isGrokLiveEnabled, "turning Local Live on turns the others off")
        XCTAssertEqual(appState.configuredLiveVoiceEngine(profile: appState.activeProfile), .localLive)
        XCTAssertNil(appState.phoneVoiceUnavailableReason, "Local Live does not need Hermes speech providers")

        let opened = await appState.openVoiceConversation(
            PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: false, source: .composer)
        )
        XCTAssertTrue(opened)
        XCTAssertTrue(appState.showLocalLiveSheet)
        XCTAssertFalse(appState.showVoiceSheet)

        appState.setGeminiLiveEnabled(true)
        XCTAssertFalse(appState.isLocalLiveEnabled)
        XCTAssertFalse(appState.showLocalLiveSheet, "another live mode closes Local Live")
    }

    func testLocalLiveAgentModeGivesTheFastModelGrokLivesTools() {
        let defaults = makeScratchDefaults("LocalLiveAgent")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.setLocalLiveEnabled(true)
        XCTAssertFalse(appState.isLocalLiveAgent)
        XCTAssertNil(appState.localLiveAgentSetup(), "Classic's hands-free option: Hermes answers each turn")

        appState.setLocalLiveAgent(true)
        let setup = appState.localLiveAgentSetup()
        let names = setup?.functions.map(\.name) ?? []
        XCTAssertTrue(names.contains("start_job") && names.contains("list_jobs") && names.contains("cancel_job"), "\(names)")
        XCTAssertTrue(setup?.instructions.contains("call start_job") == true)
        XCTAssertTrue(setup?.instructions.contains(LocalLiveProtocol.agentInstructions) == true)
        XCTAssertTrue(setup?.instructions.hasSuffix(LiveVoiceLanguage.rule(language: LiveVoiceLanguage.current)) == true,
                      "the language goes after the call's own blocks (issue 1868)")
        XCTAssertEqual(appState.configuredLiveVoiceEngine(profile: appState.activeProfile), .localLive)
    }

    func testLocalLiveAgentModeTakesThePersonalityAndTheUsersInstructions() {
        // Issue 583: the fast model can speak as SOUL.md and follow the
        // user's own instructions, after Conduit's rules.
        let defaults = makeScratchDefaults("LocalLiveAgentPersona")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.setLocalLiveEnabled(true)
        appState.setLocalLiveAgent(true)
        XCTAssertFalse(appState.localLivePersonalityEnabled, "off until the user turns it on")
        appState.setLocalLivePersonalityEnabled(true)
        XCTAssertTrue(appState.localLivePersonalityEnabled)
        var style = appState.liveVoiceStyle
        style.extraInstructions = "Answer like a ship's captain."
        appState.setLiveVoiceStyle(style)
        XCTAssertEqual(appState.liveVoiceStyle.extraInstructions, "Answer like a ship's captain.")

        let setup = appState.localLiveAgentSetup()
        XCTAssertTrue(setup?.instructions.contains("<user_instructions>\nAnswer like a ship's captain.") == true)
        XCTAssertFalse(setup?.instructions.contains("<hermes_persona>") == true, "SOUL.md is read when the call starts")
        appState.installLocalLivePersonaForTesting()
        XCTAssertTrue(appState.liveVoiceHostContextForTesting.contains("localPersona"))
        XCTAssertTrue(appState.localLiveAgentSetup()?.instructions.contains("<hermes_persona>\npersona") == true)
        appState.closeLocalLiveConversation()
        XCTAssertFalse(appState.liveVoiceHostContextForTesting.contains("localPersona"), "dropped when the call closes")

        let preview = appState.liveVoiceInstructionsPreview()
        XCTAssertEqual(preview?.mode, "Local Live")
        XCTAssertEqual(preview?.instructions.contains("SOUL.md"), true)
        XCTAssertEqual(preview?.instructions.contains(LocalLiveProtocol.agentInstructions), true)
        XCTAssertEqual(preview?.instructions.contains("Answer like a ship's captain."), true)

        appState.setLocalLiveAgent(false)
        XCTAssertNil(appState.liveVoiceInstructionsPreview(), "Hermes answers each turn: nothing is sent")
    }

    func testHermesSettingLocalVoiceModeMeansAgentModeAndClassicKeepsHandsFree() throws {
        let defaults = makeScratchDefaults("LocalLiveVoiceMode")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let mode = try XCTUnwrap(appState.agentSettingsCatalog.first { $0.key == "voice.mode" })

        appState.setLocalLiveEnabled(true)
        XCTAssertEqual(mode.read(), .string("classic"), "the hands-free option is part of Classic")
        mode.write(.string("classic"))
        XCTAssertTrue(appState.isLocalLiveEnabled, "choosing Classic keeps its hands-free option")

        mode.write(.string("local"))
        XCTAssertTrue(appState.isLocalLiveAgent)
        XCTAssertEqual(mode.read(), .string("local"))

        mode.write(.string("classic"))
        XCTAssertFalse(appState.isLocalLiveEnabled)
        XCTAssertEqual(mode.read(), .string("classic"))
    }

    func testLocalLivePreferenceDecodesOffFromOlderBlobs() throws {
        let old = try JSONDecoder().decode(VoiceProfilePreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(old.localLiveEnabled)
        XCTAssertFalse(old.localLiveAgent, "an existing Local Live call stays one Hermes turn per utterance")
        var preferences = VoiceProfilePreferences()
        preferences.localLiveEnabled = true
        let roundTrip = try JSONDecoder().decode(VoiceProfilePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(roundTrip.localLiveEnabled)
    }
}

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    func testLocalLiveVideoProtocolAndSessionFrames() async throws {
        let state = LocalLiveProtocol.videoState(active: true, source: "camera")
        XCTAssertEqual(state["type"] as? String, "conduit.video.state")
        XCTAssertEqual(state["active"] as? Bool, true)
        XCTAssertEqual(state["source"] as? String, "camera")

        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let frame = LocalLiveProtocol.videoFrame(jpeg: sampleJPEG, pinned: true, source: "photo")
        XCTAssertEqual(frame["type"] as? String, "conduit.video.frame")
        XCTAssertEqual(frame["pinned"] as? Bool, true)
        XCTAssertEqual(frame["source"] as? String, "photo")
        XCTAssertEqual(frame["data"] as? String, sampleJPEG.base64EncodedString())

        let (session, sockets) = makeLocalLiveSession()
        var videoAllowed = false
        session.supportsVideo = { videoAllowed }
        session.start()
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated", "session": [String: Any]()])
        try await passLocalLiveReadiness(socket, session: session)
        socket.deliver(["type": "response.done"])

        // When supportsVideo is false, images are dropped silently.
        let countBefore = socket.sent.count
        var sentWithoutVideo = false
        session.send(.image(jpeg: sampleJPEG), onSent: { sentWithoutVideo = true }, onFailure: nil)
        XCTAssertTrue(sentWithoutVideo)
        XCTAssertEqual(socket.sent.count, countBefore)

        // When supportsVideo is true, pinned photos and 1 fps live frames stream as conduit.video.* frames.
        videoAllowed = true
        XCTAssertTrue(session.takesPhotos)
        session.sendLiveVideoState(active: true, source: "camera")
        session.sendLiveVideoFrame(sampleJPEG, source: "camera")
        session.send(.image(jpeg: sampleJPEG), onSent: nil, onFailure: nil)
        await localLiveSettle(until: { socket.sent.count >= countBefore + 3 })
        let tail = Array(socket.sent.suffix(3))
        XCTAssertEqual(tail.map { $0["type"] as? String }, ["conduit.video.state", "conduit.video.frame", "conduit.video.frame"])
        XCTAssertEqual(tail[1]["pinned"] as? Bool, false)
        XCTAssertEqual(tail[2]["pinned"] as? Bool, true)
        session.stop()
    }

    func testLocalLiveVideoOnlyReadRequiresABooleanOnTheCallProfile() async {
        var result: [String: Any] = [:]
        let client = LocalLiveClient(profile: { "work" }, request: { path, method, _, _ in
            XCTAssertEqual(path, LocalLiveProtocol.statusPath + "?video_only=true&profile=work")
            XCTAssertEqual(method, "GET")
            return result
        }, mintTicket: { "test" }, socketRequest: { _, _ in throw LocalLiveClientError.socketUnavailable })
        for value: Any? in [nil, "true", 1, false, true] as [Any?] {
            result["video"] = value
            let allowed = await client.videoPermission()
            XCTAssertEqual(allowed, value is Bool && (value as? Bool) == true)
        }
    }

    func testLocalLiveVideoLegacyMiniCPMRequiresANewOmniConnection() async throws {
        var enabled = false
        let client = LocalLiveClient(request: { _, _, _, _ in
            ["video": enabled, "speech_server": ["protocol": "map.realtime", "video": enabled] as [String: Any]]
        }, mintTicket: { "test" }, socketRequest: { _, _ in throw LocalLiveClientError.socketUnavailable })
        await client.prepareVideoConnection()
        enabled = true
        let before = await client.videoPermission()
        XCTAssertFalse(before)
        await client.prepareVideoConnection()
        let after = await client.videoPermission()
        XCTAssertTrue(after)
        enabled = false
        let stopped = await client.videoPermission()
        XCTAssertFalse(stopped)
    }

    func testLocalLiveVideoOffDropsQueuedPicturesAndDoesNotRestartCapture() async throws {
        let (session, sockets) = makeLocalLiveSession()
        let camera = LocalLiveVideoController(forceSyntheticCapture: true)
        var allowed = false
        var setting = false
        session.supportsVideo = { allowed }
        session.readVideoPermission = { setting }
        session.onVideoPermission = { value in
            allowed = value
            if !value { camera.stop() }
        }
        camera.mayStart = { allowed }
        camera.onStateChanged = { active, _, _ in session.sendLiveVideoState(active: active) }
        camera.onFrame = { jpeg, _ in session.sendLiveVideoFrame(jpeg) }
        session.start()
        defer { camera.stop(); session.stop() }
        await localLiveSettle(until: { sockets().first?.sent.isEmpty == false })
        let socket = try XCTUnwrap(sockets().first)
        socket.deliver(["type": "session.updated", "session": [String: Any]()])
        try await passLocalLiveReadiness(socket, session: session)
        socket.deliver(["type": "response.done"])
        camera.start()
        XCTAssertFalse(camera.isStreaming)
        setting = true
        session.refreshVideoPermission()
        await localLiveSettle(until: { session.takesPhotos })
        XCTAssertFalse(camera.isStreaming)
        camera.start()
        await localLiveSettle(until: { socket.sent.contains { $0["type"] as? String == "conduit.video.frame" } })
        XCTAssertTrue(camera.isStreaming)
        let count = socket.sent.count
        let jpeg = Data([1, 2, 3])
        var delivered: Bool?
        let grant = session.videoEpoch
        XCTAssertTrue(session.sendPinnedVideoFrame(jpeg) { delivered = $0 })
        session.send(.image(jpeg: jpeg), onSent: nil, onFailure: nil)
        session.sendLiveVideoState(active: true)
        session.sendLiveVideoFrame(jpeg)
        setting = false
        session.refreshVideoPermission()
        XCTAssertFalse(camera.isStreaming)
        XCTAssertNil(camera.latestFrameJPEG)
        XCTAssertFalse(session.takesPhotos)
        session.sendLiveAudioState(muted: true)
        await localLiveSettle(until: { socket.sent.last?["muted"] as? Bool == true })
        XCTAssertEqual(socket.sent.dropFirst(count).compactMap { $0["type"] as? String },
                       ["conduit.video.state", "conduit.audio.state"])
        XCTAssertEqual(socket.sent.dropFirst(count).first?["active"] as? Bool, false)
        XCTAssertEqual(delivered, false)
        XCTAssertNotEqual(session.videoEpoch, grant)
        setting = true
        session.refreshVideoPermission()
        await localLiveSettle(until: { session.takesPhotos })
        XCTAssertFalse(camera.isStreaming)
        XCTAssertTrue(session.sendPinnedVideoFrame(jpeg))
    }

    func testLocalLiveSyntheticVideoCaptureEmitsBoundedJPEGFramesAndStopsCleanly() async throws {
        let video = LocalLiveVideoController(forceSyntheticCapture: true)
        var states: [(Bool, String)] = []
        var frames: [Data] = []
        video.onStateChanged = { active, source, _ in states.append((active, source)) }
        video.onFrame = { jpeg, _ in frames.append(jpeg) }

        video.start()
        XCTAssertTrue(video.isStreaming)
        await localLiveSettle(until: { !frames.isEmpty })
        let first = try XCTUnwrap(frames.first)
        XCTAssertLessThanOrEqual(first.count, LiveVoicePhotoFrame.maximumBytes)
        XCTAssertNotNil(video.previewImage)

        video.flipCamera()
        XCTAssertEqual(video.cameraPosition, .front)
        video.stop()
        XCTAssertFalse(video.isStreaming)
        XCTAssertNil(video.previewImage)
        XCTAssertEqual(states.map(\.0), [true, true, false])
    }

    func testBackgroundProgressStepLabelsCategorizeHermesTools() {
        XCTAssertEqual(VoiceBackgroundJobSupervisor.progressStepLabel(forTool: "terminal"), "running terminal commands")
        XCTAssertEqual(VoiceBackgroundJobSupervisor.progressStepLabel(forTool: "read_file"), "inspecting files")
        XCTAssertEqual(VoiceBackgroundJobSupervisor.progressStepLabel(forTool: "edit_file"), "editing files")
        XCTAssertEqual(VoiceBackgroundJobSupervisor.progressStepLabel(forTool: "web_search"), "searching and browsing")
        XCTAssertEqual(VoiceBackgroundJobSupervisor.progressStepLabel(forTool: "delegate_task"), "coordinating subagents")
    }

    /// A step that came too soon after the last note is told once the wait is over, if it still runs.
    func testAStepHeldBackByTheWaitIsToldLater() async throws {
        let fake = FakeVoiceJobBackend()
        var clock = Date()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        supervisor.now = { clock }
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-call", storedSessionID: "st-call", title: "Call"),
            receivesProgressNotes: true
        )
        _ = await supervisor.startJob(instructions: "Compare prices", profile: nil, joinsCall: false, onJobCreated: nil)
        let sessionID = try XCTUnwrap(supervisor.jobs.first?.runtimeSessionID)
        func step(_ tool: String, after seconds: TimeInterval) {
            clock = clock.addingTimeInterval(seconds)
            supervisor.observe(.toolStart(sessionId: sessionID, toolName: tool, toolInput: "x", toolID: UUID().uuidString))
        }
        step("terminal", after: 13)
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("running terminal commands") == true)
        step("web_search", after: 15)
        XCTAssertNil(supervisor.takePendingChatContext())
        // One long search, with nothing more from Hermes: told as the wait ends.
        let jobID = try XCTUnwrap(supervisor.jobs.first?.id)
        clock = clock.addingTimeInterval(6)
        supervisor.tellHeldProgress(jobID)
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)
        // Told once: the same step again is no news.
        step("web_search", after: 30)
        XCTAssertNil(supervisor.takePendingChatContext())
        // It is to the next call, which never heard it.
        supervisor.detachLiveThread()
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-next", storedSessionID: "st-next", title: "Next"),
            receivesProgressNotes: true
        )
        step("web_search", after: 1)
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)
    }

    func testHeldProgressAfterAnswersAndReplay() async throws {
        let fake = FakeVoiceJobBackend()
        var backend = fake.backend
        backend.respondToApproval = { _, _, _ in true }
        backend.respondToClarify = { activity, _, _, _, _ in
            var answered = activity
            answered.questions[0].status = .answered
            return answered
        }
        var clock = Date()
        let supervisor = VoiceBackgroundJobSupervisor(backend: backend, pollInterval: .seconds(3_600))
        supervisor.now = { clock }
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-call", storedSessionID: "st-call", title: "Call"),
            receivesProgressNotes: true
        )
        _ = await supervisor.startJob(instructions: "Compare prices", profile: nil, joinsCall: false, onJobCreated: nil)
        let sessionID = try XCTUnwrap(supervisor.jobs.first?.runtimeSessionID)
        let jobID = try XCTUnwrap(supervisor.jobs.first?.id)
        func start(_ name: String) {
            supervisor.observe(.toolStart(sessionId: sessionID, toolName: name, toolInput: nil, toolID: name))
        }
        func due() {
            clock = clock.addingTimeInterval(21)
            supervisor.tellHeldProgress(jobID)
            XCTAssertNil(supervisor.takePendingChatContext())
        }
        func receipt(_ kind: String, _ id: String) throws {
            let frame: AnyCodable = .object([
                "type": .string(kind + ".settled"), "session_id": .string(sessionID),
                "payload": .object(["prompt_id": .string(id), "execution_generation": .number(1)])
            ])
            supervisor.observe(try XCTUnwrap(StreamEventParser.parse(params: frame)))
        }
        let question = ClarifyActivity(requestId: "q", question: "Which city?", choices: [])
        // Exercise the scheduled check itself while a question is open.
        clock = try XCTUnwrap(supervisor.jobs.first?.startedAt).addingTimeInterval(11.98)
        start("web_search")
        supervisor.observe(.clarify(sessionId: sessionID, activity: question))
        clock = clock.addingTimeInterval(1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(supervisor.takePendingChatContext())
        _ = await supervisor.answerJobQuestion(jobID, answer: "London")
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)

        start("terminal")
        var approval = ApprovalActivity(sessionId: sessionID, requestId: "p", command: "make", description: "Build",
                                        choices: nil, allowPermanent: false, smartDenied: false, status: .pending)
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        supervisor.observe(.toolComplete(sessionId: sessionID, toolName: "web_search", toolOutput: nil))
        try receipt("approval", "older")
        due()
        try receipt("approval", "p")
        try await Task.sleep(for: .seconds(1))
        let external = try XCTUnwrap(supervisor.takePendingChatContext())
        XCTAssertTrue(external.contains("running terminal commands"))
        XCTAssertTrue(external.contains("outcome is unknown"))
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        XCTAssertNil(supervisor.jobs.first?.waitingApproval)
        approval.status = .approved
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        try receipt("approval", "p")
        XCTAssertEqual(supervisor.jobs.first?.status, .running)
        XCTAssertNil(supervisor.takePendingChatContext())

        start("read_file")
        var next = question
        next.requestId = "q2"
        supervisor.observe(.clarify(sessionId: sessionID, activity: next))
        due()
        try receipt("clarify", "q2")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("inspecting files") == true)

        supervisor.observe(.clarify(sessionId: sessionID, activity: next))
        XCTAssertNil(supervisor.jobs.first?.waitingQuestion)
        start("edit_file")
        approval.requestId = "p2"
        approval.status = .pending
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        due()
        supervisor.observe(.approvalWithdrawn(sessionId: sessionID, requestId: "p2", reason: "resolved"))
        supervisor.observe(.toolComplete(sessionId: sessionID, toolName: "tool_call", toolOutput: nil))
        supervisor.tellHeldProgress(jobID)
        XCTAssertNil(supervisor.takePendingChatContext())

        // A due note was queued but the call hadn't drained it before input.
        start("web_search")
        next.requestId = "q3"
        supervisor.observe(.clarify(sessionId: sessionID, activity: next))
        XCTAssertNil(supervisor.takePendingChatContext())
        supervisor.observe(.clarifyExpire(sessionId: sessionID, requestId: "q3", reason: "resolved"))
        supervisor.tellHeldProgress(jobID)
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)

        start("terminal")
        approval.requestId = "deny"
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        due()
        supervisor.observe(.jobDenialPending(sessionId: sessionID, requestID: "deny", pending: true))
        try receipt("approval", "deny")
        supervisor.tellHeldProgress(jobID)
        XCTAssertNil(supervisor.takePendingChatContext())
        supervisor.observe(.jobPromptClosed(sessionId: sessionID, requestID: "deny", approval: true, continues: false))
        // A second local send lost the race; its cleanup cannot undo the first.
        supervisor.observe(.jobDenialPending(sessionId: sessionID, requestID: "deny", pending: false))
        supervisor.tellHeldProgress(jobID)
        XCTAssertNil(supervisor.takePendingChatContext())
        supervisor.observe(.toolComplete(sessionId: sessionID, toolName: "terminal", toolOutput: nil))
        start("read_file")
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("inspecting files") == true)

        start("terminal")
        start("web_search")
        approval.requestId = "overlap"
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        due()
        _ = await supervisor.answerJobApproval(jobID, choice: "deny")
        XCTAssertNil(supervisor.takePendingChatContext())
        supervisor.observe(.toolComplete(sessionId: sessionID, toolName: "terminal", toolOutput: nil, toolID: "terminal"))
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)
    }

    /// Another tool's end leaves the held step alone, its own drops it, and a wait that ends
    /// while the step needs a yes tells it after the yes.
    func testAHeldStepOutlivesAnotherToolsEndAndAnApproval() async throws {
        let fake = FakeVoiceJobBackend()
        var backend = fake.backend
        backend.respondToApproval = { _, _, _ in true }
        var clock = Date()
        let supervisor = VoiceBackgroundJobSupervisor(backend: backend, pollInterval: .seconds(3_600))
        supervisor.now = { clock }
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-call", storedSessionID: "st-call", title: "Call"),
            receivesProgressNotes: true
        )
        _ = await supervisor.startJob(instructions: "Compare prices", profile: nil, joinsCall: false, onJobCreated: nil)
        let sessionID = try XCTUnwrap(supervisor.jobs.first?.runtimeSessionID)
        let jobID = try XCTUnwrap(supervisor.jobs.first?.id)
        func start(_ tool: String, id: String) {
            supervisor.observe(.toolStart(sessionId: sessionID, toolName: tool, toolInput: "x", toolID: id))
        }
        func complete(_ tool: String, id: String) {
            supervisor.observe(.toolComplete(sessionId: sessionID, toolName: tool, toolOutput: "ok", toolID: id))
        }
        start("read_file", id: "a")
        start("web_search", id: "b")
        complete("read_file", id: "a")
        clock = clock.addingTimeInterval(13)
        supervisor.tellHeldProgress(jobID)
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("searching and browsing") == true)

        // Over before its wait was: never told.
        start("edit_file", id: "c")
        complete("edit_file", id: "c")
        clock = clock.addingTimeInterval(21)
        supervisor.tellHeldProgress(jobID)
        XCTAssertNil(supervisor.takePendingChatContext())

        start("read_file", id: "d")
        XCTAssertNotNil(supervisor.takePendingChatContext())
        start("terminal", id: "e")
        let approval = ApprovalActivity(sessionId: sessionID, requestId: "req-1", command: "make",
                                        description: "Build it", choices: nil, allowPermanent: false,
                                        smartDenied: false, status: .pending, choice: nil, error: nil)
        supervisor.observe(.approval(sessionId: sessionID, activity: approval))
        clock = clock.addingTimeInterval(21)
        supervisor.tellHeldProgress(jobID)
        _ = supervisor.takePendingChatContext()
        supervisor.observe(.jobDenialPending(sessionId: sessionID, requestID: "req-1", pending: true))
        _ = await supervisor.answerJobApproval(jobID, choice: "once")
        supervisor.observe(.jobDenialPending(sessionId: sessionID, requestID: "req-1", pending: false))
        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("running terminal commands") == true)
    }

    func testToolStartEventBindsToolNamePreservesPhotoNotesAndClearsOnSettle() async throws {
        let fake = FakeVoiceJobBackend()
        var clock = Date()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        supervisor.now = { clock }
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-call", storedSessionID: "st-call", title: "Call"),
            receivesProgressNotes: true
        )

        _ = await supervisor.startJob(instructions: "Inspect build logs", profile: nil, joinsCall: false, onJobCreated: nil)
        let job = try XCTUnwrap(supervisor.jobs.first)
        let sessionID = try XCTUnwrap(job.runtimeSessionID)

        // Queue a waiting photo note before any tool progress notes arrive.
        supervisor.notePhotoShared(attachmentURI: "file:///tmp/photo.jpg", seenByModel: true)

        // Advance past the 12 s initial delay and emit a toolStart where toolName ("terminal")
        // differs from toolInput ("pwd --secret-token=xyz").
        clock = clock.addingTimeInterval(13)
        supervisor.observe(.toolStart(
            sessionId: sessionID,
            toolName: "terminal",
            toolInput: "pwd --secret-token=xyz",
            toolID: "t-1"
        ))

        let updated = try XCTUnwrap(supervisor.jobs.first)
        XCTAssertEqual(updated.currentStep, "running terminal commands")
        let pending = supervisor.pendingChatContext
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(pending.first, VoiceBackgroundJobSupervisor.photoSeenPrompt)
        XCTAssertTrue(pending.last?.contains("running terminal commands") == true)
        XCTAssertFalse(pending.joined(separator: "\n").contains("pwd"))
        XCTAssertFalse(pending.joined(separator: "\n").contains("secret-token"))

        // A second step change after 15 s (< 20 s post-first-note cooldown) updates currentStep
        // for list_jobs without queuing a second progress note.
        clock = clock.addingTimeInterval(15)
        supervisor.observe(.toolStart(
            sessionId: sessionID,
            toolName: "web_search",
            toolInput: "latest docs",
            toolID: "t-1b"
        ))
        XCTAssertEqual(supervisor.jobs.first?.currentStep, "searching and browsing")
        XCTAssertTrue(supervisor.pendingChatContext.last?.contains("running terminal commands") == true)

        // Once 20 s have elapsed since the first note, the next step change replaces it.
        clock = clock.addingTimeInterval(6)
        supervisor.observe(.toolStart(
            sessionId: sessionID,
            toolName: "read_file",
            toolInput: "README.md",
            toolID: "t-1c"
        ))
        XCTAssertEqual(supervisor.jobs.first?.currentStep, "inspecting files")
        XCTAssertTrue(supervisor.pendingChatContext.last?.contains("inspecting files") == true)

        // Settling the job clears currentStep and invalidates the queued progress note,
        // while keeping the waiting photo note intact!
        supervisor.observe(.messageComplete(
            sessionId: sessionID,
            messageId: "m-1",
            content: "All logs clean.",
            reasoning: nil
        ))
        XCTAssertNil(supervisor.jobs.first?.currentStep)
        XCTAssertEqual(supervisor.takePendingChatContext(), VoiceBackgroundJobSupervisor.photoSeenPrompt)
        XCTAssertNil(supervisor.takePendingChatContext())

        // Non-Local-Live calls (Gemini/Qwen/Grok/GPT-Live use default receivesProgressNotes: false)
        // still update currentStep for list_jobs but must never queue quiet progress notes.
        supervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "rt-paid", storedSessionID: "st-paid", title: "Paid Call")
        )
        _ = await supervisor.startJob(instructions: "Paid call audit", profile: nil, joinsCall: false, onJobCreated: nil)
        let paidSession = try XCTUnwrap(supervisor.jobs.last?.runtimeSessionID)
        clock = clock.addingTimeInterval(15)
        supervisor.observe(.toolStart(
            sessionId: paidSession,
            toolName: "read_file",
            toolInput: "/etc/hosts",
            toolID: "t-2"
        ))
        XCTAssertEqual(supervisor.jobs.last?.currentStep, "inspecting files")
        XCTAssertNil(supervisor.takePendingChatContext())

        // After hang-up (detachLiveThread), late toolStart events on another running job
        // must never queue stale progress notes for a future call.
        supervisor.detachLiveThread()
        clock = clock.addingTimeInterval(25)
        supervisor.observe(.toolStart(
            sessionId: paidSession,
            toolName: "terminal",
            toolInput: "ls",
            toolID: "t-3"
        ))
        XCTAssertEqual(supervisor.jobs.last?.currentStep, "running terminal commands")
        XCTAssertNil(supervisor.takePendingChatContext())
    }

    @MainActor
    func testFreezeSnapshotVideoLabelAndAudioStateFrames() async throws {
        let stateFrame = LocalLiveProtocol.videoState(active: true, source: "camera", label: "Back Camera")
        XCTAssertEqual(stateFrame["type"] as? String, "conduit.video.state")
        XCTAssertEqual(stateFrame["active"] as? Bool, true)
        XCTAssertEqual(stateFrame["label"] as? String, "Back Camera")

        let audioFrame = LocalLiveProtocol.audioState(muted: true)
        XCTAssertEqual(audioFrame["type"] as? String, "conduit.audio.state")
        XCTAssertEqual(audioFrame["muted"] as? Bool, true)

        XCTAssertTrue(LocalLiveProtocol.freezeSnapshotPrompt.contains("[SILENT]"))

        let video = LocalLiveVideoController(forceSyntheticCapture: true)
        var events: [(Bool, String, String?)] = []
        video.onStateChanged = { active, source, label in
            events.append((active, source, label))
        }
        video.start()
        await localLiveSettle(until: { video.captureHighResImage() != nil })
        XCTAssertNotNil(video.captureHighResImage())

        // Hardware path preserves full-resolution image separately from the 320 px preview.
        let fullSize = UIGraphicsImageRenderer(size: CGSize(width: 1280, height: 720)).image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        }
        let previewSize = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        }
        video.receiveHardwareFrame(fullImage: fullSize, previewImage: previewSize, jpeg: Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(video.previewImage?.size, CGSize(width: 320, height: 180))
        XCTAssertEqual(video.captureHighResImage()?.size, CGSize(width: 1280, height: 720))

        video.flipCamera()
        video.stop()
        XCTAssertNil(video.captureHighResImage())
        XCTAssertEqual(events.map(\.2), ["Back Camera", "Front Camera", "Front Camera"])

        // Freeze on a call with no attached chat returns the localized alert message instead of silently dropping.
        let appState = AppState()
        let noChatError = await appState.freezeLocalLiveVideoSnapshot(fullSize)
        XCTAssertNotNil(noChatError)
        XCTAssertTrue(noChatError?.contains("Ask for something first") == true)

        // Mute hook fires on setMicrophoneMuted toggles (wired to LocalLiveSession.sendLiveAudioState).
        let controller = appState.localLiveController
        var muteEvents: [Bool] = []
        controller.onMicrophoneMuteChanged = { muteEvents.append($0) }
        controller.setMicrophoneMuted(true)
        controller.setMicrophoneMuted(true) // duplicate no-op
        controller.setMicrophoneMuted(false)
        XCTAssertEqual(muteEvents, [true, false])
    }
}
