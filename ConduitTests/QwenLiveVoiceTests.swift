import XCTest
@testable import Conduit

@MainActor
private final class QwenTestSocket: GeminiLiveSocket {
    var frames: [[String: Any]] = []
    var sent: [[String: Any]] = []
    var failsSends = false
    func send(_ text: String) async throws {
        if failsSends { throw URLError(.networkConnectionLost) }
        sent.append(try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any])
    }
    func receive() async throws -> Data {
        guard !frames.isEmpty else { throw QwenLiveError.invalidFrame }
        return try JSONSerialization.data(withJSONObject: frames.removeFirst())
    }
    func close() {}
}

@MainActor
private final class QwenTestTokens: GeminiLiveTokenProviding {
    let directProvider: DirectLiveProvider = .qwen
    let value = GeminiLiveToken(token: "st-test", expiresAt: nil, newSessionExpiresAt: nil,
        model: "qwen3.8-omni-flash-realtime",
        webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime")!, provider: .qwen)
    func availability() async throws -> GeminiLiveAvailability { .available(model: value.model) }
    func freshToken() async throws -> GeminiLiveToken { value }
}

// Keep these in the existing direct-session CI lane.
extension HermesVoiceGatewayTimeoutTests {
    @MainActor
    func testQwenUsesInjectedSocketFactoryWithAuthorizationHeader() async throws {
        var captured: URLRequest?
        let session = GeminiLiveSession(tokens: QwenTestTokens(), systemInstruction: "Test", functions: [],
            openSocket: { request in
                captured = request
                return FakeGeminiLiveSocket(url: request.url!)
            })
        defer { session.stop() }
        session.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while captured == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer st-test")
        XCTAssertFalse(request.url!.absoluteString.contains("access_token"))
    }

    @MainActor
    func testQwenFailureMessagesAndWireIdentityDoNotFallBackToGemini() throws {
        let missing = GeminiLiveAvailability.unavailable(reason: "no_api_key")
        XCTAssertEqual(missing.userFacingReason(for: .qwen), AppLocalization.string("Add a DashScope API key on your Hermes server."))
        let close = GeminiLiveServerClose(code: 401, reason: "refused", isHTTPStatus: true)
        XCTAssertEqual(GeminiLiveSession.refusalMessage(close, provider: .qwen),
            AppLocalization.string("Qwen Live refused the connection: \(close.summary)"))
        var wire = WatchVoiceWire.DirectToken(QwenTestTokens().value)
        XCTAssertEqual(wire.provider, .qwen)
        XCTAssertEqual(wire.geminiToken?.effectiveProvider, .qwen)
        wire.model = ""
        XCTAssertNil(wire.geminiToken)
        wire.model = "gemini-test"
        XCTAssertNil(wire.geminiToken)
    }

    @MainActor
    func testQwenIsAnIndependentPickerAndHistoryIdentity() {
        XCTAssertEqual(VoiceModeChoice(engine: .qwenLive), .qwen)
        XCTAssertEqual(VoiceModeChoice(engine: .geminiLive), .gemini)
        XCTAssertEqual(VoiceCallEngine.qwenLive.rawValue, "qwen-live")
        XCTAssertEqual(VoiceCallEngine.watchBridge("qwen-live"), .qwenLive)
        XCTAssertNotEqual(LiveVoiceProviderConsent.key(for: .qwenLive), LiveVoiceProviderConsent.key(for: .geminiLive))
    }

    func testQwenPreferencesDoNotOverwriteGeminiPreferences() throws {
        var preferences = try JSONDecoder().decode(VoiceProfilePreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(preferences.qwenLiveEnabled)
        preferences.geminiLiveVoice = "Kore"
        preferences.geminiLiveMemory = true
        preferences.qwenLiveVoice = "Tina"
        preferences.qwenLiveMemory = false
        let decoded = try JSONDecoder().decode(VoiceProfilePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(decoded.geminiLiveVoice, "Kore")
        XCTAssertEqual(decoded.qwenLiveVoice, "Tina")
        XCTAssertEqual(decoded.geminiLiveMemory, true)
        XCTAssertEqual(decoded.qwenLiveMemory, false)
    }

    @MainActor
    func testEachDirectProviderUsesItsOwnCredentialRoutes() async throws {
        for provider in [DirectLiveProvider.gemini, .qwen] {
            var paths: [String] = []
            let client = GeminiLiveTokenClient(profile: { "work" }, provider: { provider }, request: { path, _, _, _ in
                paths.append(path)
                if path.contains("/status") { return ["ok": true, "available": true, "model": provider == .qwen ? "qwen-test" : "gemini-test"] }
                return ["ok": true, "model": provider == .qwen ? "qwen-test" : "gemini-test",
                        "token": provider == .qwen ? "st-test" : "google-test",
                        "websocket_url": provider == .qwen ? "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime" : "wss://generativelanguage.googleapis.com/ws/live"]
            })
            _ = try await client.availability()
            _ = try await client.freshToken()
            let prefix = "/api/plugins/conduit_push/" + (provider == .qwen ? "qwen-live" : "gemini-live")
            XCTAssertEqual(paths, [prefix + "/status?profile=work", prefix + "/token?profile=work"])
        }
    }

    func testWatchStartCarriesExplicitProvider() throws {
        let qwen = WatchVoiceWire.Message.directStart(callID: 9, version: WatchVoiceWire.version, provider: .qwen)
        let gemini = WatchVoiceWire.Message.directStart(callID: 9, version: WatchVoiceWire.version)
        XCTAssertNotEqual(qwen, gemini)
        XCTAssertEqual(WatchVoiceWire.decode(WatchVoiceWire.encode(qwen)), qwen)
        XCTAssertEqual(WatchVoiceWire.decode(WatchVoiceWire.encode(gemini)), gemini)
    }

    @MainActor
    func testQwenVoiceDefaultsForMissingOrBlankNames() {
        var token = GeminiLiveToken(token: "st-test", expiresAt: nil, newSessionExpiresAt: nil,
            model: "qwen3.8-omni-flash-realtime",
            webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime")!)
        let voices: [String?] = [nil, "", " \n\t"]
        for voice in voices {
            token.voice = voice
            XCTAssertEqual(token.qwenVoice, "Tina")
        }
        token.voice = "Serena"
        XCTAssertEqual(token.qwenVoice, "Serena")
    }

    @MainActor
    func testPreQwenWatchIsRefusedBeforeReceivingCredentials() {
        let broker = WatchDirectBroker(link: WatchVoiceLink.shared)
        var reply: WatchVoiceWire.Message?
        broker.handle(.directStart(callID: 71, version: 2), reply: { reply = WatchVoiceWire.decode($0) })
        guard case .callRefused(let id, let reason)? = reply else { return XCTFail("Old Watch must be refused") }
        XCTAssertEqual(id, 71)
        XCTAssertEqual(reason, WatchVoiceStartFailure.versionMismatch)
    }

    @MainActor
    func testGoogleOnlyConsentDoesNotAuthorizeQwen() throws {
        let name = "qwen-consent-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "conduit.liveVoiceProviderConsent.gemini-live")
        XCTAssertTrue(LiveVoiceProviderConsent.isGranted(.geminiLive, defaults: defaults))
        XCTAssertFalse(LiveVoiceProviderConsent.isGranted(.qwenLive, defaults: defaults))
        LiveVoiceProviderConsent.setGranted(true, for: .qwenLive, defaults: defaults)
        XCTAssertTrue(LiveVoiceProviderConsent.isGranted(.qwenLive, defaults: defaults))
        LiveVoiceProviderConsent.setGranted(false, for: .qwenLive, defaults: defaults)
        XCTAssertTrue(LiveVoiceProviderConsent.isGranted(.geminiLive, defaults: defaults))
    }

    @MainActor
    func testQwenCredentialSurvivesWatchWireWithoutPermanentKey() throws {
        let token = GeminiLiveToken(token: "st-watch", expiresAt: nil, newSessionExpiresAt: nil,
            model: "qwen3.8-omni-flash-realtime",
            webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime")!, voice: "Tina")
        let wire = WatchVoiceWire.DirectToken(token)
        let encoded = try JSONEncoder().encode(wire)
        let decoded = try JSONDecoder().decode(WatchVoiceWire.DirectToken.self, from: encoded)
        XCTAssertEqual(decoded.geminiToken, token)
    }

    @MainActor
    func testQwenCredentialUsesBearerAndNeverURLQuery() throws {
        let token = GeminiLiveToken(token: "st-test", expiresAt: nil, newSessionExpiresAt: nil,
            model: "qwen3.8-omni-flash-realtime",
            webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime")!)
        let request = try QwenLiveSocket.request(token: token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer st-test")
        XCTAssertFalse(token.connectURL.absoluteString.contains("st-test"))
        let bad = GeminiLiveToken(token: "st-test", expiresAt: nil, newSessionExpiresAt: nil,
            model: token.model, webSocketURL: URL(string: "wss://evil.example/api-ws/v1/realtime")!)
        XCTAssertThrowsError(try QwenLiveSocket.request(token: bad))
    }

    @MainActor
    func testQwenSetupConvertsToolsAndDoesNotSendGoogleSettings() throws {
        let setup = GeminiLiveProtocol.setupMessage(systemInstruction: "Use Hermes.", functions: [
            .init(name: "start_job", description: "Work", parameters: ["type": "OBJECT", "properties": [
                "request": ["type": "STRING"]]], behavior: .nonBlocking),
        ], resumptionHandle: "google-only-handle")
        let update = QwenLiveSocket.sessionUpdate(setup: setup["setup"] as! [String: Any], voice: "Tina")
        let session = update["session"] as! [String: Any]
        let function = (session["tools"] as! [[String: Any]])[0]["function"] as! [String: Any]
        let parameters = function["parameters"] as! [String: Any]
        XCTAssertEqual(parameters["type"] as? String, "object")
        XCTAssertNil(function["behavior"])
        XCTAssertNil(session["enable_search"])
        XCTAssertNil(session["sessionResumption"])
        XCTAssertEqual((session["input_audio_transcription"] as? [String: String])?["model"], "qwen3-asr-flash-realtime")
    }

    @MainActor
    func testQwenAudioAndInterruptDecodeThroughSharedSession() async throws {
        let fake = QwenTestSocket()
        let audio = Data([1, 2, 3, 4])
        fake.frames = [["type": "session.updated"], ["type": "response.audio.delta", "delta": audio.base64EncodedString()],
                       ["type": "input_audio_buffer.speech_started"],
                       ["type": "conversation.item.input_audio_transcription.completed", "transcript": "你好"]]
        let socket = QwenLiveSocket(upstream: fake)
        let setup = GeminiLiveProtocol.decode(try await socket.receive())
        let output = GeminiLiveProtocol.decode(try await socket.receive())
        let interruption = GeminiLiveProtocol.decode(try await socket.receive())
        let transcript = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(setup, [.setupComplete])
        XCTAssertEqual(output, [.audio(audio, sampleRate: 24000)])
        XCTAssertEqual(interruption, [.interrupted])
        XCTAssertEqual(transcript, [.inputTranscription("你好")])
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.audioMessage(pcm16: audio)))
        XCTAssertEqual(fake.sent.last?["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(fake.sent.last?["audio"] as? String, audio.base64EncodedString())
    }

    /// Qwen's turn detection, speech start and end and the audio sent
    /// reach the call's trace (#1418), as Grok Live's and Local Live's do.
    /// Issue 1959: the session reads frames through `receive(decoding:)`
    /// and sends the microphone through `sendAudio`, which a network socket
    /// runs off the main actor. Qwen maps the model's speech inside that
    /// decode, and every other event on the main actor, as before.
    @MainActor
    func testQwenSpeechMapsInsideTheSocketsDecodeAndAudioGoesAsAnAppend() async throws {
        let fake = QwenTestSocket()
        let audio = Data([5, 6, 7, 8])
        fake.frames = [["type": "response.audio.delta", "delta": audio.base64EncodedString()],
                       ["type": "response.audio_transcript.delta", "delta": "Hi"],
                       ["type": "response.done"]]
        let socket = QwenLiveSocket(upstream: fake)
        let decode: @Sendable (Data) -> [GeminiLiveProtocol.ServerEvent] = { GeminiLiveProtocol.decode($0) }
        let speech = try await socket.receive(decoding: decode)
        let words = try await socket.receive(decoding: decode)
        let end = try await socket.receive(decoding: decode)
        XCTAssertEqual(speech, [.audio(audio, sampleRate: 24000)])
        XCTAssertEqual(words, [.outputTranscription("Hi")])
        XCTAssertEqual(end, [.turnComplete])
        XCTAssertNil(QwenLiveSocket.mappedSpeech(Data(#"{"type":"response.audio_transcript.delta","delta":"x"}"#.utf8)))

        try await socket.sendAudio(audio) { _ in XCTFail("Qwen sends its own append"); return "" }
        XCTAssertEqual(fake.sent.last?["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(fake.sent.last?["audio"] as? String, audio.base64EncodedString())
        XCTAssertNotNil(fake.sent.last?["event_id"] as? String)
    }

    @MainActor
    func testQwenTracesTurnDetectionAndTheUsersTurns() async throws {
        let fake = QwenTestSocket()
        fake.frames = [
            ["type": "session.updated", "session": ["turn_detection": ["type": "server_vad", "threshold": 0.5, "silence_duration_ms": 800]]],
            ["type": "input_audio_buffer.speech_started"],
            ["type": "input_audio_buffer.speech_stopped"],
            ["type": "response.created"],
            ["type": "response.done"],
        ]
        var trace: [String] = []
        let socket = QwenLiveSocket(upstream: fake, onTrace: { trace.append($0) })
        _ = try await socket.receive()
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.audioMessage(pcm16: Data(count: 3_200))))
        _ = try await socket.receive()
        _ = try await socket.receive()
        XCTAssertEqual(trace, [
            "Turn detection: server_vad, threshold 0.5, silence ms 800",
            "Speech start heard (before it: microphone loudest -96 dBFS, quietest -96 dBFS)",
            "Speech end heard after 0.0 s (no microphone audio)",
            "Reply started",
        ])
    }

    @MainActor
    func testQwenToolOutputWaitsForResponseToFinish() async throws {
        let fake = QwenTestSocket()
        fake.frames = [["type": "response.created"],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "c1", "name": "start_job"]],
            ["type": "response.function_call_arguments.done", "call_id": "c1", "arguments": "{\"request\":\"check mail\"}"],
            ["type": "response.done"]]
        let socket = QwenLiveSocket(upstream: fake)
        let calls = GeminiLiveProtocol.decode(try await socket.receive())
        guard let first = calls.first, case .toolCall(let functions) = first else { return XCTFail("Missing tool call") }
        XCTAssertEqual(functions.first?.name, "start_job")
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.toolResponseMessage(
            id: "c1", name: "start_job", result: ["status": "started"], scheduling: .whenIdle)))
        XCTAssertEqual(fake.sent.count, 1)
        XCTAssertEqual((fake.sent[0]["item"] as? [String: Any])?["type"] as? String, "function_call_output")
        _ = try await socket.receive()
        XCTAssertEqual(fake.sent.last?["type"] as? String, "response.create")
    }

    @MainActor
    func testQwenContextNoteDoesNotStartResponseAndErrorIsVisible() async throws {
        let fake = QwenTestSocket()
        let socket = QwenLiveSocket(upstream: fake)
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.contextNoteMessage("Job is running")))
        XCTAssertEqual(fake.sent.count, 1)
        fake.frames = [["type": "error", "error": ["message": "sensitive provider body"]]]
        do {
            _ = try await socket.receive()
            XCTFail("Provider error was swallowed")
        } catch {
            XCTAssertTrue(error is QwenLiveError)
            XCTAssertFalse(error.localizedDescription.contains("sensitive provider body"))
        }
    }

    /// The call screen's Camera: Gemini takes the photo as one video frame,
    /// and Qwen's adapter turns that frame into its image buffer, after a
    /// moment of audio when none went yet, since Qwen takes a picture only
    /// after some.
    @MainActor
    func testAPhotoGoesAsAVideoFrameAndQwenAppendsItToItsImageBuffer() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let frame = GeminiLiveProtocol.message(for: .image(jpeg: jpeg))
        let video = try XCTUnwrap((frame["realtimeInput"] as? [String: Any])?["video"] as? [String: Any])
        XCTAssertEqual(video["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(video["data"] as? String, jpeg.base64EncodedString())
        XCTAssertFalse(LiveVoiceClientMessage.image(jpeg: jpeg).isAudio, "a backed-up connection never drops a photo as it may audio")

        let fake = QwenTestSocket()
        let socket = QwenLiveSocket(upstream: fake)
        try await socket.send(GeminiLiveProtocol.encode(frame))
        XCTAssertEqual(fake.sent.map { $0["type"] as? String }, ["input_audio_buffer.append", "input_image_buffer.append"])
        XCTAssertEqual(fake.sent.last?["image"] as? String, jpeg.base64EncodedString())

        fake.sent = []
        try await socket.send(GeminiLiveProtocol.encode(frame))
        XCTAssertEqual(fake.sent.map { $0["type"] as? String }, ["input_image_buffer.append"], "audio already went")
        XCTAssertFalse(fake.sent.contains { $0["type"] as? String == "response.create" }, "a photo asks for no reply")
    }

    @MainActor
    func testQwenParallelToolsWaitForAllResults() async throws {
        let fake = QwenTestSocket()
        fake.frames = [
            ["type": "response.created"],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "a", "name": "list_jobs"]],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "b", "name": "start_job"]],
            ["type": "response.function_call_arguments.done", "call_id": "a", "arguments": "{}"],
            ["type": "response.function_call_arguments.done", "call_id": "b", "arguments": "{}"],
            ["type": "response.done"],
        ]
        let socket = QwenLiveSocket(upstream: fake)
        for _ in 0..<3 { _ = try await socket.receive() }
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.toolResponseMessage(
            id: "a", name: "list_jobs", result: [:], scheduling: .whenIdle)))
        XCTAssertEqual(fake.sent.count, 1)
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.toolResponseMessage(
            id: "b", name: "start_job", result: [:], scheduling: .whenIdle)))
        XCTAssertEqual(fake.sent.count, 3)
        XCTAssertEqual(fake.sent.last?["type"] as? String, "response.create")
    }

    @MainActor
    func testQwenUndeliveredToolsDoNotBlockLaterTextTurns() async throws {
        for status in ["cancelled", "incomplete", "completed"] {
            let fake = QwenTestSocket()
            fake.frames = [
                ["type": "response.created"],
                ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "abandoned", "name": "start_job"]],
                ["type": "response.done", "response": ["status": status]],
            ]
            let socket = QwenLiveSocket(upstream: fake)
            let done = GeminiLiveProtocol.decode(try await socket.receive())
            XCTAssertEqual(done, [.turnComplete])
            try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.textTurnMessage("The job is done")))
            XCTAssertEqual(fake.sent.compactMap { $0["type"] as? String },
                           ["conversation.item.create", "response.create"], status)
        }
    }

    @MainActor
    func testQwenResponseDoneRetainsDeliveredToolWaiters() async throws {
        let fake = QwenTestSocket()
        fake.frames = [
            ["type": "response.created"],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "delivered", "name": "list_jobs"]],
            ["type": "response.function_call_arguments.done", "call_id": "delivered", "arguments": "{}"],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "abandoned", "name": "start_job"]],
            ["type": "response.done", "response": ["status": "cancelled"]],
        ]
        let socket = QwenLiveSocket(upstream: fake)
        _ = try await socket.receive() // Delivered call is still awaiting its result.
        _ = try await socket.receive() // Undelivered call is discarded at response.done.
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.textTurnMessage("An update")))
        XCTAssertEqual(fake.sent.count, 1, "Delivered call must still block response.create")
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.toolResponseMessage(
            id: "delivered", name: "list_jobs", result: ["status": "done"], scheduling: .whenIdle)))
        XCTAssertEqual(fake.sent.compactMap { $0["type"] as? String },
                       ["conversation.item.create", "conversation.item.create", "response.create"])
    }

    /// Issue 4307: DashScope ends a session after 300 s with no reply or
    /// settings update, and microphone audio doesn't count. After two quiet
    /// minutes the adapter sends the call's settings again; their answer is
    /// no new setup. Never while the user speaks or a reply runs.
    @MainActor
    func testQwenSendsItsSettingsAgainAfterTwoQuietMinutes() async throws {
        let fake = QwenTestSocket()
        let start = ContinuousClock.now
        var clock = start
        let socket = QwenLiveSocket(upstream: fake, now: { clock }, keepsAliveOnItsOwn: false)
        defer { socket.close() }
        func at(_ seconds: Int) { clock = start + .seconds(seconds) }
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.setupMessage(
            systemInstruction: "Be brief.", functions: [], resumptionHandle: nil)))
        at(600)
        let beforeSetup = await socket.keepAliveIfQuiet()
        XCTAssertFalse(beforeSetup, "nothing to keep alive before Qwen set the session up")
        at(0)
        fake.frames = [["type": "session.updated"]]
        let setupFrame = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(setupFrame, [.setupComplete])

        at(119)
        let early = await socket.keepAliveIfQuiet()
        XCTAssertFalse(early)
        at(120)
        let quiet = await socket.keepAliveIfQuiet()
        XCTAssertTrue(quiet)
        XCTAssertEqual(fake.sent.count, 2)
        XCTAssertEqual(fake.sent[1]["type"] as? String, "session.update")
        XCTAssertEqual((fake.sent[1]["session"] as? [String: Any])?["instructions"] as? String,
                       (fake.sent[0]["session"] as? [String: Any])?["instructions"] as? String)

        // Its answer isn't a new setup, and the next waits another 120 s.
        fake.frames = [["type": "session.updated"], ["type": "response.audio_transcript.delta", "delta": "Hi"]]
        let afterAck = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(afterAck, [.outputTranscription("Hi")])
        at(239)
        let soon = await socket.keepAliveIfQuiet()
        XCTAssertFalse(soon)

        // Not while the user speaks.
        at(400)
        fake.frames = [["type": "input_audio_buffer.speech_started"]]
        _ = try await socket.receive()
        let speaking = await socket.keepAliveIfQuiet()
        XCTAssertFalse(speaking)

        // Nor while a reply runs; a reply's start and end count as activity.
        at(410)
        fake.frames = [["type": "input_audio_buffer.speech_stopped"], ["type": "response.created"],
                       ["type": "response.audio_transcript.delta", "delta": "Sure"]]
        _ = try await socket.receive()
        at(1_000)
        let replying = await socket.keepAliveIfQuiet()
        XCTAssertFalse(replying)
        fake.frames = [["type": "response.done"]]
        let replyEnd = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(replyEnd, [.turnComplete])
        at(1_119)
        let justAfterReply = await socket.keepAliveIfQuiet()
        XCTAssertFalse(justAfterReply, "the reply's end counts as activity")
        at(1_120)
        let afterReply = await socket.keepAliveIfQuiet()
        XCTAssertTrue(afterReply)
        XCTAssertEqual(fake.sent.filter { $0["type"] as? String == "session.update" }.count, 3)
    }

    /// A keepalive whose send fails isn't counted: it isn't traced, and the
    /// next check tries again instead of waiting another 120 s.
    @MainActor
    func testQwenFailedKeepaliveIsNotCounted() async throws {
        let fake = QwenTestSocket()
        let start = ContinuousClock.now
        var clock = start
        var trace: [String] = []
        let socket = QwenLiveSocket(upstream: fake, onTrace: { trace.append($0) }, now: { clock }, keepsAliveOnItsOwn: false)
        defer { socket.close() }
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.setupMessage(
            systemInstruction: "Be brief.", functions: [], resumptionHandle: nil)))
        fake.frames = [["type": "session.updated"]]
        _ = try await socket.receive()
        clock = start + .seconds(120)
        fake.failsSends = true
        let failed = await socket.keepAliveIfQuiet()
        XCTAssertFalse(failed)
        XCTAssertFalse(trace.contains("Settings sent again to keep the quiet call open"))
        fake.failsSends = false
        clock = start + .seconds(130)
        let retried = await socket.keepAliveIfQuiet()
        XCTAssertTrue(retried, "the next check tries again")
        // Only the sent one's answer is swallowed: a later session.updated is no keepalive's.
        fake.frames = [["type": "session.updated"], ["type": "session.updated"]]
        let afterAck = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(afterAck, [.setupComplete])
    }

    /// Issue 4307: Qwen's idle close is no provider failure (no "check the
    /// model, workspace and quota"), and its 1007 is no refusal.
    @MainActor
    func testQwenIdleCloseIsNoProviderFailureOrRefusal() async throws {
        let fake = QwenTestSocket()
        let socket = QwenLiveSocket(upstream: fake)
        fake.frames = [qwenIdleError]
        do {
            _ = try await socket.receive()
            XCTFail("The idle close was swallowed")
        } catch {
            XCTAssertTrue(error is QwenLiveIdleClose)
            XCTAssertFalse(error is QwenLiveError)
        }
        let idle = GeminiLiveServerClose(code: 1007, reason: "Your session was closed because no response was generated for 300 seconds.")
        XCTAssertTrue(idle.isIdleTimeout)
        XCTAssertFalse(idle.isRefusal)
        XCTAssertFalse(GeminiLiveServerClose(code: 1007, reason: "response_idle_timeout").isRefusal)
        XCTAssertTrue(GeminiLiveServerClose(code: 1007, reason: "Request contains an invalid argument.").isRefusal)
        // Only Qwen's 1007 is its idle close: another refusal with those words still ends the call.
        XCTAssertTrue(GeminiLiveServerClose(code: 1008, reason: "no response was generated").isRefusal)
    }

    /// Issue 4307: the call reconnects on a fresh token as a new session,
    /// with the call's context restored, instead of failing.
    @MainActor
    func testQwenIdleCloseReconnectsAsAFreshSession() async throws {
        var sockets: [FakeGeminiLiveSocket] = []
        let session = GeminiLiveSession(tokens: QwenTestTokens(), systemInstruction: "Test", functions: [],
            openSocket: { request in
                let socket = FakeGeminiLiveSocket(url: request.url!)
                sockets.append(socket)
                return socket
            },
            reconnectDelay: { _ in })
        var fresh: [WatchRejoin.Cause] = []
        session.onFreshSession = { fresh.append($0) }
        defer { session.stop() }
        session.start()
        await qwenWait { sockets.count == 1 && !sockets[0].sent.isEmpty }
        let first = try XCTUnwrap(sockets.first)
        first.deliver(["type": "session.updated"])
        await qwenWait { session.state == .ready }
        XCTAssertEqual(session.state, .ready)

        first.deliver(qwenIdleError)
        await qwenWait { sockets.count == 2 && !sockets[1].sent.isEmpty }
        XCTAssertEqual(sockets.count, 2, "a new connection after the idle close")
        let second = try XCTUnwrap(sockets.dropFirst().first)
        XCTAssertTrue(first.closed)
        if case .failed = session.state { XCTFail("The call failed on the idle close") }
        XCTAssertEqual(second.sent.first?["type"] as? String, "session.update")
        second.deliver(["type": "session.updated"])
        await qwenWait { session.state == .ready }
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(fresh, [.broke], "the new session is told the call so far")
    }

    // MARK: Bailian (百炼) Token Plan

    private static func tokenPlanToken(_ credential: String = "st-plan", voice: String? = "longanqian") -> GeminiLiveToken {
        GeminiLiveToken(token: credential, expiresAt: nil, newSessionExpiresAt: nil,
            model: "qwen-audio-3.0-realtime-plus",
            webSocketURL: URL(string: "wss://token-plan.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen-audio-3.0-realtime-plus")!,
            voice: voice, provider: .qwen)
    }

    /// A plan key goes only to the Token Plan's own host; a temporary key
    /// works there as anywhere.
    @MainActor
    func testTokenPlanTakesItsPlanKeyOnlyOnItsOwnHost() throws {
        let short = Self.tokenPlanToken()
        XCTAssertTrue(short.isQwenTokenPlan)
        XCTAssertEqual(try QwenLiveSocket.request(token: short).value(forHTTPHeaderField: "Authorization"), "Bearer st-plan")
        // A personal plan's key and a team seat's (issue 5664).
        for key in ["sk-sp-plan", "sk-spd-team"] {
            let plan = Self.tokenPlanToken(key)
            XCTAssertEqual(try QwenLiveSocket.request(token: plan).value(forHTTPHeaderField: "Authorization"), "Bearer " + key)
            XCTAssertFalse(plan.connectURL.absoluteString.contains(key))
            let elsewhere = GeminiLiveToken(token: key, expiresAt: nil, newSessionExpiresAt: nil,
                model: "qwen3.8-omni-flash-realtime",
                webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime")!, provider: .qwen)
            XCTAssertFalse(elsewhere.isQwenTokenPlan)
            XCTAssertThrowsError(try QwenLiveSocket.request(token: elsewhere), "a plan key never goes to a workspace host")
        }
        let permanent = GeminiLiveToken(token: "sk-other", expiresAt: nil, newSessionExpiresAt: nil,
            model: short.model, webSocketURL: short.webSocketURL, provider: .qwen)
        XCTAssertThrowsError(try QwenLiveSocket.request(token: permanent))
    }

    /// The plan's qwen-audio speaks only its own voices: an omni voice
    /// chosen on the phone gives way to the host's.
    @MainActor
    func testTokenPlanVoiceIsALonganVoice() {
        XCTAssertEqual(Self.tokenPlanToken(voice: nil).qwenVoice, "longanqian")
        let token = Self.tokenPlanToken(voice: "longanlufeng")
        XCTAssertEqual(token.chosenQwenVoice(nil), "longanlufeng")
        XCTAssertEqual(token.chosenQwenVoice("Cherry"), "longanlufeng")
        XCTAssertEqual(token.chosenQwenVoice(" longanxiaoxin "), "longanxiaoxin")
        XCTAssertEqual(token.chosenQwenVoice("Longanqian"), "longanqian")
        let omni = GeminiLiveToken(token: "st-test", expiresAt: nil, newSessionExpiresAt: nil,
            model: "qwen3.8-omni-flash-realtime",
            webSocketURL: URL(string: "wss://workspace.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime")!, provider: .qwen)
        XCTAssertEqual(omni.chosenQwenVoice("Cherry"), "Cherry")
        XCTAssertEqual(omni.chosenQwenVoice(nil), "Tina")
    }

    /// The plan's settings are qwen-audio's flat ones, with the same tools.
    @MainActor
    func testTokenPlanSetupUsesQwenAudioSettings() throws {
        let setup = GeminiLiveProtocol.setupMessage(systemInstruction: "Use Hermes.", functions: [
            .init(name: "start_job", description: "Work", parameters: ["type": "OBJECT", "properties": [
                "request": ["type": "STRING"]]], behavior: .nonBlocking),
        ], resumptionHandle: nil)
        let update = QwenLiveSocket.tokenPlanSessionUpdate(setup: try XCTUnwrap(setup["setup"] as? [String: Any]), voice: "longanqian")
        XCTAssertEqual(update["type"] as? String, "session.update")
        let session = try XCTUnwrap(update["session"] as? [String: Any])
        XCTAssertEqual(session["voice"] as? String, "longanqian")
        XCTAssertEqual(session["input_audio_format"] as? String, "pcm")
        XCTAssertEqual(session["output_audio_format"] as? String, "pcm")
        XCTAssertEqual(session["instructions"] as? String, "Use Hermes.")
        XCTAssertEqual((session["turn_detection"] as? [String: Any])?["type"] as? String, "server_vad")
        XCTAssertNil(session["audio"], "the omni model's nested audio settings")
        XCTAssertNil(session["input_audio_transcription"], "qwen-audio transcribes on its own")
        let function = try XCTUnwrap((session["tools"] as? [[String: Any]])?.first?["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "start_job")
        XCTAssertEqual((function["parameters"] as? [String: Any])?["type"] as? String, "object")
    }

    /// Against a mock socket: setup, a tool call and its answer, speech and
    /// transcripts run as on the omni model; a photo frame sends nothing,
    /// and the keepalive leaves out the voice and turn detection, which
    /// qwen-audio takes only at setup.
    @MainActor
    func testTokenPlanCallRunsOnAMockSocket() async throws {
        let fake = QwenTestSocket()
        let start = ContinuousClock.now
        var clock = start
        let socket = QwenLiveSocket(upstream: fake, voice: "longanqian", tokenPlan: true, now: { clock }, keepsAliveOnItsOwn: false)
        defer { socket.close() }
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.setupMessage(
            systemInstruction: "Be brief.", functions: [], resumptionHandle: nil)))
        XCTAssertEqual((fake.sent.first?["session"] as? [String: Any])?["voice"] as? String, "longanqian")
        fake.frames = [["type": "session.created"], ["type": "session.updated"]]
        let frame1 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(frame1, [.setupComplete])

        fake.frames = [
            ["type": "conversation.item.input_audio_transcription.completed", "transcript": "明天天气"],
            ["type": "response.created"],
            ["type": "response.output_item.added", "item": ["type": "function_call", "call_id": "c1", "name": "start_job"]],
            ["type": "response.function_call_arguments.done", "call_id": "c1", "arguments": "{\"request\":\"weather\"}"],
            ["type": "response.done", "response": ["status": "completed"]],
        ]
        let frame2 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(frame2, [.inputTranscription("明天天气")])
        let call = GeminiLiveProtocol.decode(try await socket.receive())
        guard case .toolCall(let calls)? = call.first else { return XCTFail("expected a tool call, got \(call)") }
        XCTAssertEqual(calls.first?.id, "c1")
        let frame3 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(frame3, [.turnComplete])
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.toolResponseMessage(
            id: "c1", name: "start_job", result: ["result": "Sunny"], scheduling: .whenIdle)))
        XCTAssertEqual(fake.sent.suffix(2).map { $0["type"] as? String }, ["conversation.item.create", "response.create"])
        fake.frames = [["type": "response.created"], ["type": "response.audio.delta", "delta": Data([5, 6, 7, 8]).base64EncodedString()],
                       ["type": "response.audio_transcript.delta", "delta": "晴"], ["type": "response.done"]]
        let frame4 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertFalse(frame4.isEmpty)
        let frame5 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(frame5, [.outputTranscription("晴")])
        let frame6 = GeminiLiveProtocol.decode(try await socket.receive())
        XCTAssertEqual(frame6, [.turnComplete])

        let sentBeforePhoto = fake.sent.count
        try await socket.send(GeminiLiveProtocol.encode(GeminiLiveProtocol.message(for: .image(jpeg: Data([0xFF, 0xD8])))))
        XCTAssertEqual(fake.sent.count, sentBeforePhoto, "qwen-audio takes no picture")

        clock = start + .seconds(600)
        let kept = await socket.keepAliveIfQuiet()
        XCTAssertTrue(kept)
        let keepalive = try XCTUnwrap(fake.sent.last?["session"] as? [String: Any])
        XCTAssertEqual(keepalive["instructions"] as? String, "Be brief.")
        XCTAssertNil(keepalive["voice"])
        XCTAssertNil(keepalive["turn_detection"])
    }
}

private let qwenIdleError: [String: Any] = ["type": "error", "error": [
    "type": "invalid_request_error", "code": "response_idle_timeout",
    "message": "Your session was closed because no response was generated for 300 seconds.",
]]

@MainActor
private func qwenWait(_ done: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(2)
    while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
}
