//
//  WatchAudioBridgeTests.swift
//  Conduit
//
//  GPT-Live on the Watch through the Hermes host's audio bridge
//  (designs/apple-watch-gpt-live.md): the sealing both ends share, the
//  control messages, the iPhone's hand-off, the delegation requests and
//  the call ledger's audio grant.
//  Written as an extension of an existing suite: the CI test planner was
//  at capacity for new XCTestCase classes when this file landed.
//

import CryptoKit
import XCTest
@testable import Conduit

extension HermesVoiceGatewayTimeoutTests {
    private static let bridgeGrantID = String(repeating: "G", count: 22)
    private static let bridgeRoot = Data(0..<32)
    private static let bridgeStreamID = Data(100..<116)

    private static func bridgeHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// The vectors conduit_push's tests/test_watch_audio.py checks the
    /// plugin against.
    func testWatchAudioBridgeSealMatchesTheHostPluginsVectors() throws {
        let keys = try XCTUnwrap(WatchAudioBridgeWire.Keys(root: Self.bridgeRoot, streamID: Self.bridgeStreamID))
        XCTAssertEqual(Self.bridgeHex(keys.watchToHost.withUnsafeBytes { Data($0) }), "a970c88b4c9fad954c1c7c46e50ba2a6cbb65e7cc660cb9c9903aaba94ec21d5")
        XCTAssertEqual(Self.bridgeHex(keys.hostToWatch.withUnsafeBytes { Data($0) }), "bfba0a519d8cc7330fb2c5eaafbada1094ba8906e9c613cdae24ec67a7f5791a")
        XCTAssertEqual(
            String(decoding: WatchAudioBridgeWire.associatedData(.watchToHost, grantID: Self.bridgeGrantID, streamID: Self.bridgeStreamID, kind: .control), as: UTF8.self),
            "conduit-watch-audio/1\nwatch-to-host\ngrant=GGGGGGGGGGGGGGGGGGGGGG\nsid=ZGVmZ2hpamtsbW5vcHFycw\ntype=3"
        )

        // The Watch's first sealed message on a stream: counter 0.
        var stream = try XCTUnwrap(WatchAudioBridgeStream(grantID: Self.bridgeGrantID, root: Self.bridgeRoot, streamID: Self.bridgeStreamID))
        let start = try stream.seal(Data(#"{"type":"start","engine":"gpt_live"}"#.utf8), kind: .control)
        XCTAssertEqual(Self.bridgeHex(start), "03000000000000000065911b5180de3d861bf69d75d796d56ed8363e51361e991a4f351df10440d35e3239930328e694505b7254359bab106607b55cf2")
        XCTAssertEqual(stream.sent, 1)

        // The host's audio, counter 1: PCM16LE samples 1 and 2.
        let audio = try XCTUnwrap(Data(hexString: "01000000000000000163f89b82063f879f7eccbfb0b3f896f105565f24"))
        let opened = try stream.open(audio)
        XCTAssertEqual(opened.kind, .audio)
        XCTAssertEqual(WatchAudioBridgeWire.samples(opened.plain), [1, 2])

        // Once only, and only as the host sealed it.
        XCTAssertThrowsError(try stream.open(audio)) {
            XCTAssertEqual($0 as? WatchAudioBridgeWire.Failure, .replayed)
        }
        var fresh = try XCTUnwrap(WatchAudioBridgeStream(grantID: Self.bridgeGrantID, root: Self.bridgeRoot, streamID: Self.bridgeStreamID))
        var flipped = audio
        flipped[flipped.count - 1] ^= 1
        XCTAssertThrowsError(try fresh.open(flipped)) {
            XCTAssertEqual($0 as? WatchAudioBridgeWire.Failure, .didNotVerify)
        }
        var retyped = audio
        retyped[0] = WatchAudioBridgeWire.Kind.control.rawValue
        XCTAssertThrowsError(try fresh.open(retyped))
        // The Watch's own message doesn't open as the host's.
        XCTAssertThrowsError(try fresh.open(start))
        var otherStream = try XCTUnwrap(WatchAudioBridgeStream(grantID: Self.bridgeGrantID, root: Self.bridgeRoot, streamID: Data(repeating: 0, count: 16)))
        XCTAssertThrowsError(try otherStream.open(audio))
        XCTAssertThrowsError(try fresh.open(audio.prefix(20))) {
            XCTAssertEqual($0 as? WatchAudioBridgeWire.Failure, .malformed)
        }
        XCTAssertEqual(try fresh.open(audio).kind, .audio)

        XCTAssertNil(WatchAudioBridgeWire.Keys(root: Data(0..<31), streamID: Self.bridgeStreamID))
        XCTAssertNil(WatchAudioBridgeWire.Keys(root: Self.bridgeRoot, streamID: Data(0..<15)))
        XCTAssertThrowsError(try stream.seal(Data(count: WatchAudioBridgeWire.maxPlainBytes + 1), kind: .audio)) {
            XCTAssertEqual($0 as? WatchAudioBridgeWire.Failure, .tooLarge)
        }
    }

    func testWatchAudioBridgeFramesAndControlMessages() throws {
        XCTAssertEqual(WatchAudioBridgeWire.hello(streamID: Self.bridgeStreamID), Data([4]) + Self.bridgeStreamID + Data([1]))
        XCTAssertEqual(WatchAudioBridgeWire.notice(Data([0, 1])), .watchConnected)
        XCTAssertEqual(WatchAudioBridgeWire.notice(Data([0, 2])), .watchGone)
        XCTAssertNil(WatchAudioBridgeWire.notice(Data([0, 9])))
        XCTAssertNil(WatchAudioBridgeWire.notice(Data([1, 1])))
        XCTAssertEqual(WatchAudioBridgeWire.newStreamID().count, 16)
        XCTAssertNotEqual(WatchAudioBridgeWire.newStreamID(), WatchAudioBridgeWire.newStreamID())

        let samples: [Int16] = [0, 1, -1, .max, .min]
        XCTAssertEqual(WatchAudioBridgeWire.pcm(samples), Data([0, 0, 1, 0, 0xff, 0xff, 0xff, 0x7f, 0, 0x80]))
        XCTAssertEqual(WatchAudioBridgeWire.samples(WatchAudioBridgeWire.pcm(samples)), samples)

        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: WatchAudioBridgeWire.start(
            engine: "gpt_live", voice: "cove", briefing: "Be brief.", greeting: "Say hi.", history: []
        )) as? [String: Any])
        XCTAssertEqual(first["type"] as? String, "start")
        XCTAssertEqual(first["engine"] as? String, "gpt_live")
        XCTAssertEqual(first["voice"] as? String, "cove")
        XCTAssertEqual(first["briefing"] as? String, "Be brief.")
        XCTAssertEqual(first["greeting"] as? String, "Say hi.")
        XCTAssertNil(first["history"])
        XCTAssertNil(first["call_opening"])
        // A call Hermes placed: the host leaves the opening to the Watch's turn (#544, notifier #541).
        let called = try XCTUnwrap(JSONSerialization.jsonObject(with: WatchAudioBridgeWire.start(
            engine: "gpt_live", voice: nil, briefing: "About this call", greeting: nil, callOpening: true, history: []
        )) as? [String: Any])
        XCTAssertEqual(called["call_opening"] as? Bool, true)
        // The Watch's own opening turn: only when the host didn't open (an
        // older plugin did), never on a rejoin.
        let olderHostOpened = WatchAudioBridgeWire.Started(engine: "gpt_live", voice: nil, inputRate: 16_000, outputRate: 24_000, briefingApplied: true, greetingApplied: true)
        var host = olderHostOpened
        host.greetingApplied = false
        XCTAssertFalse(WatchAudioBridgeWire.sendsOpeningTurn(rejoining: false, started: olderHostOpened))
        XCTAssertTrue(WatchAudioBridgeWire.sendsOpeningTurn(rejoining: false, started: host))
        XCTAssertFalse(WatchAudioBridgeWire.sendsOpeningTurn(rejoining: true, started: host))
        // A call with no reason of its own greets as the user's setting asks, as on the iPhone.
        XCTAssertFalse(LiveVoiceGreeting.turn("").contains("Say:"))
        XCTAssertTrue(LiveVoiceGreeting.turn("Hi Neal").contains(#"Say: "Hi Neal""#))
        XCTAssertEqual(LiveVoiceStyle(greeting: "Hi Neal").openingPrompt, LiveVoiceGreeting.turn("Hi Neal"))
        // A rejoin: the conversation so far, no second greeting.
        let rejoin = try XCTUnwrap(JSONSerialization.jsonObject(with: WatchAudioBridgeWire.start(
            engine: "gpt_live", voice: nil, briefing: nil, greeting: nil,
            history: [GPTLiveProtocol.historyItem(role: "user", text: "What's the capital of France?")]
        )) as? [String: Any])
        XCTAssertEqual(Set(rejoin.keys), ["type", "engine", "history"])
        XCTAssertEqual((rejoin["history"] as? [[String: Any]])?.first?["role"] as? String, "user")
        XCTAssertEqual(WatchAudioBridgeWire.end, Data(#"{"type":"end"}"#.utf8))

        XCTAssertEqual(
            WatchAudioBridgeWire.control(Data(#"{"type":"started","engine":"gpt_live","voice":"cove","input_rate":16000,"output_rate":24000,"briefing_applied":true,"greeting_applied":false}"#.utf8)),
            .started(.init(engine: "gpt_live", voice: "cove", inputRate: 16_000, outputRate: 24_000, briefingApplied: true, greetingApplied: false))
        )
        // Codex's GA endpoint (issue 2236): GA events, so the Watch sends the
        // briefing as instructions and makes the turns itself.
        guard case .started(let ga)? = WatchAudioBridgeWire.control(Data(#"{"type":"started","engine":"gpt_live","input_rate":16000,"output_rate":24000,"briefing_applied":true,"greeting_applied":false,"events":"ga"}"#.utf8)) else {
            return XCTFail("A GA start reads as started")
        }
        XCTAssertTrue(ga.gaEvents)
        // Issue 4846: what the Watch sends after the start, the profile's voice instructions in it.
        guard case .started(let handed)? = WatchAudioBridgeWire.control(Data(#"{"type":"started","engine":"gpt_live","input_rate":16000,"output_rate":24000,"briefing_applied":false,"greeting_applied":false,"events":"ga","voice_instructions":"<voice_instructions>\nX\n</voice_instructions>","briefing_rest":"[ignored]"}"#.utf8)) else {
            return XCTFail("a GA start with voice instructions")
        }
        XCTAssertEqual(handed.voiceInstructions, "<voice_instructions>\nX\n</voice_instructions>")
        XCTAssertNil(handed.briefingRest, "a rest only with a briefing the host took")
        guard case .started(let seeded)? = WatchAudioBridgeWire.control(Data(#"{"type":"started","engine":"gpt_live","input_rate":16000,"output_rate":24000,"briefing_applied":true,"greeting_applied":false,"briefing_rest":"[rest]"}"#.utf8)) else {
            return XCTFail("a seeded start with a rest")
        }
        XCTAssertEqual(seeded.briefingRest, "[rest]")
        XCTAssertEqual(ga.gptLiveDialect, .ga)
        XCTAssertEqual(olderHostOpened.gptLiveDialect, .frameless)
        XCTAssertEqual(WatchAudioBridgeWire.control(Data(#"{"type":"ended","reason":"ended"}"#.utf8)), .ended(reason: "ended"))
        XCTAssertEqual(WatchAudioBridgeWire.control(Data(#"{"type":"ended"}"#.utf8)), .ended(reason: nil))
        XCTAssertEqual(
            WatchAudioBridgeWire.control(Data(#"{"type":"error","code":"busy","message":"Another Watch call is running."}"#.utf8)),
            .error(code: "busy", message: "Another Watch call is running.")
        )
        // The plugin's refusal of a hello past the grant's streams (dashboard/api/watch_audio.py _hello).
        XCTAssertEqual(
            WatchAudioBridgeWire.control(Data(#"{"type":"error","code":"streams_spent","message":"Start the call again."}"#.utf8)),
            .error(code: WatchAudioBridgeWire.streamsSpent, message: "Start the call again.")
        )
        XCTAssertNil(WatchAudioBridgeWire.control(Data(#"{"type":"later"}"#.utf8)))
        XCTAssertNil(WatchAudioBridgeWire.control(Data("not json".utf8)))
    }

    /// What the iPhone hands the Watch: the grant with its audio bridge
    /// and the briefing, through the message dictionary.
    @MainActor
    func testWatchBridgeSessionCarriesTheGrantsBridgeAndTheBriefing() throws {
        let response: [String: Any] = [
            "ok": true,
            "grant_id": Self.bridgeGrantID,
            "relay_url": "https://relay.example.test",
            "key": WatchToolSeal.base64URL(Self.bridgeRoot),
            "watch_key": WatchToolSeal.base64URL(Data(repeating: 7, count: 32)),
            "expires_at": "2026-10-07T11:00:00Z",
            "tools": ["web_search", "start_job", "job_news", "answer_approval"],
            "max_calls": 60,
            "max_jobs": 3,
            "audio": ["url": "wss://relay.example.test/v1/watch-audio/\(Self.bridgeGrantID)/watch", "version": 1, "engines": ["gpt_live"]] as [String: Any],
        ]
        let grant = try XCTUnwrap(WatchToolGrantClient.grant(from: response))
        XCTAssertEqual(grant.audio, WatchVoiceWire.AudioBridge(url: "wss://relay.example.test/v1/watch-audio/\(Self.bridgeGrantID)/watch", version: 1, engines: ["gpt_live"]))
        var plain = response
        plain["audio"] = ["url": "ws://relay.example.test/v1/watch-audio/x/watch", "version": 1] as [String: Any]
        XCTAssertNil(try XCTUnwrap(WatchToolGrantClient.grant(from: plain)).audio)
        plain["audio"] = nil
        XCTAssertNil(try XCTUnwrap(WatchToolGrantClient.grant(from: plain)).audio)

        XCTAssertEqual(WatchToolGrantClient.audioRuntime(from: ["engines": ["gpt_live": ["runtime": "ready"]]]), .init(runtime: "ready", reason: nil))
        XCTAssertEqual(
            WatchToolGrantClient.audioRuntime(from: ["engines": ["gpt_live": ["runtime": "failed", "reason": "No compiler."]]]),
            .init(runtime: "failed", reason: "No compiler.")
        )
        XCTAssertEqual(WatchToolGrantClient.audioRuntime(from: [:]).runtime, "missing")

        let briefing = String(repeating: "Speak plainly and keep it short. ", count: 200)
        let packed = try XCTUnwrap(WatchVoiceWire.BridgeSession.pack(briefing))
        XCTAssertEqual(packed.bytes, briefing.utf8.count)
        XCTAssertLessThan(packed.data.count, packed.bytes)
        let session = WatchVoiceWire.BridgeSession(engine: "gpt_live", grant: grant, briefing: packed.data, briefingBytes: packed.bytes, greeting: "Say hi.", voice: "cove")
        XCTAssertEqual(session.briefingText, briefing)

        let messages: [WatchVoiceWire.Message] = [
            .bridgeStart(callID: 9, version: WatchVoiceWire.version, engine: "gpt_live"),
            .bridgeSession(callID: 9, session: session),
            .directEnd(callID: 9, transcript: .init(
                callUUID: "3F2504E0-4F89-11D3-9A0C-0305E82C3301",
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                endedAt: Date(timeIntervalSince1970: 1_700_000_600),
                turns: [.init(role: .user, text: "Hi", at: Date(timeIntervalSince1970: 1_700_000_001))],
                engine: "gpt_live"
            )),
        ]
        for message in messages {
            XCTAssertEqual(WatchVoiceWire.decode(WatchVoiceWire.encode(message)), message)
        }

        // A transcript from a Watch app before the bridge is a Gemini call.
        let older = Data(#"{"callUUID":"A","startedAt":0,"endedAt":1,"turns":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(WatchVoiceWire.DirectTranscript.self, from: older).engine)
        XCTAssertEqual(VoiceCallEngine.watchBridge("gpt_live"), .gptLive)
        XCTAssertEqual(VoiceCallEngine.watchBridge("grok"), .grokLive)
        XCTAssertNil(VoiceCallEngine.watchBridge("gemini"))
    }

    @MainActor
    func testWatchDelegationGroundsTheWholeRequestAndKeepsExplicitControls() {
        let words = "Compare the formats and tell me how long the route takes."
        let lines = [WatchBridgeDelegation.Line(role: .user, text: words, handled: false)]
        for prefix in ["", "Quick: ", "New job: "] {
            let item = WatchBridgeDelegation.groundedItem(prefix + "Estimate travel time", userWords: words)
            let request = WatchBridgeDelegation.request(itemText: item, lines: lines)
            XCTAssertEqual(request.components(separatedBy: WatchBridgeDelegation.contextMarker).first, prefix + words)
        }
        for marker in ["End call:", "Read chat: 2", "Job 2: make it Friday", "Add to job 2: include Sam"] {
            XCTAssertEqual(WatchBridgeDelegation.groundedItem(marker, userWords: words), marker)
        }

        // A preserved marker is routing information, not permission to steer.
        for spoken in ["", words, "Job 2: what's the status?", "Don't cancel job 2", "Cancel job 3"] {
            XCTAssertFalse(WatchBridgeDelegation.directedChange(spoken, number: 2))
            XCTAssertFalse(WatchBridgeDelegation.directedChange(spoken, number: 2, addition: true))
        }
        XCTAssertTrue(WatchBridgeDelegation.directedChange("For job 2, make it Friday.", number: 2))
        XCTAssertTrue(WatchBridgeDelegation.directedChange("Add to job 2: include Sam.", number: 2, addition: true))
        XCTAssertFalse(WatchBridgeDelegation.directedChange("Cancel job 2", number: 2, addition: true))
    }

    /// Lines Hermes never got go with the next request however far back
    /// they are, ahead of the newest ones when there's no room for all.
    @MainActor
    func testWatchBridgeRequestBringsTheLinesHermesNeverGot() {
        var kept = WatchBridgeDelegation.Line(role: .user, text: "Three raised beds.", handled: true)
        kept.kept = true
        let talk = (1...12).map { WatchBridgeDelegation.Line(role: .assistant, text: "Mm \($0).", handled: true) }
        let ask = WatchBridgeDelegation.Line(role: .user, text: "Try again.", handled: false)
        let request = WatchBridgeDelegation.request(itemText: "", lines: [kept] + talk + [ask])
        XCTAssertTrue(request.hasPrefix("Try again." + WatchBridgeDelegation.contextMarker
            + "User (handled separately): Three raised beds.\nAssistant: Mm 6.\n"), request)
        XCTAssertTrue(request.hasSuffix("Assistant: Mm 12.\nUser: Try again.\n"), request)

        kept.text = String(repeating: "beds ", count: 1_000)
        let long = WatchBridgeDelegation.request(itemText: "", lines: [kept] + talk + [ask])
        XCTAssertLessThanOrEqual(long.utf8.count, WatchBridgeDelegation.maxRequestBytes)
        XCTAssertTrue(long.contains("User (handled separately): beds beds"), long)
        XCTAssertFalse(long.contains("Mm 12."), long)
        XCTAssertEqual(WatchBridgeDelegation.requestWithKept(itemText: "", lines: [kept] + talk + [ask]).kept, [0], "its start went: it isn't sent again")
    }

    /// A talked-through idea goes whole with the next request, while it
    /// fits: every line no request brought before, past the newest eight.
    @MainActor
    func testWatchBridgeRequestBringsTheTalkSinceTheLastOne() {
        let heard = WatchBridgeDelegation.Line(role: .assistant, text: "Old news.", handled: true, heard: true)
        let talk = (1...12).map { WatchBridgeDelegation.Line(role: .assistant, text: "Mm \($0).", handled: true, heard: false) }
        let ask = WatchBridgeDelegation.Line(role: .user, text: "Save a brief.", handled: false, heard: false)
        let made = WatchBridgeDelegation.requestWithKept(itemText: "", lines: [heard] + talk + [ask])
        XCTAssertTrue(made.request.hasPrefix("Save a brief." + WatchBridgeDelegation.contextMarker + "Assistant: Mm 1.\n"), made.request)
        XCTAssertFalse(made.request.contains("Old news."), made.request)
        XCTAssertEqual(Set(made.fresh), Set(1...13))
        XCTAssertEqual(made.kept, [])

        let long = (1...40).map { WatchBridgeDelegation.Line(role: .assistant, text: "\($0) " + String(repeating: "word ", count: 30), handled: true, heard: false) }
        let cut = WatchBridgeDelegation.requestWithKept(itemText: "", lines: long + [ask])
        XCTAssertLessThanOrEqual(cut.request.utf8.count, WatchBridgeDelegation.maxRequestBytes)
        XCTAssertTrue(cut.fresh.contains(39), "the newest go first")
        XCTAssertFalse(cut.fresh.contains(0))
    }

    /// The Watch asks Hermes for a delegation's work as the phone does.
    @MainActor
    func testWatchBridgeDelegationAsksForTheWorkAsThePhoneDoes() {
        XCTAssertEqual(WatchBridgeDelegation.contextMarker, GPTLiveConversationController.delegationContextMarker)

        let lines: [WatchBridgeDelegation.Line] = [
            .init(role: .user, text: "Find a ramen place.", handled: true),
            .init(role: .assistant, text: "I've asked Hermes.", handled: true),
            .init(role: .user, text: "And check the weather in Tokyo.", handled: false),
        ]
        XCTAssertEqual(
            WatchBridgeDelegation.request(itemText: "", lines: lines),
            "And check the weather in Tokyo."
                + WatchBridgeDelegation.contextMarker
                + "User (handled separately): Find a ramen place.\nAssistant: I've asked Hermes.\nUser: And check the weather in Tokyo.\n"
        )
        // The low-level formatter accepts supplied text. The live caller
        // grounds ordinary model summaries before invoking it (tested above).
        XCTAssertTrue(WatchBridgeDelegation.request(itemText: "  Tokyo weather today ", lines: lines).hasPrefix("Tokyo weather today" + WatchBridgeDelegation.contextMarker))
        // Text that only repeats the user's words gives way to all of them:
        // Codex's ChatGPT-plan delegations carry the newest line (issue 2292).
        let paused: [WatchBridgeDelegation.Line] = [
            .init(role: .user, text: "Book a table for four", handled: false),
            .init(role: .user, text: "at the ramen place, um, on Friday.", handled: false),
        ]
        XCTAssertTrue(WatchBridgeDelegation.request(itemText: "at the ramen place, um, on Friday.", lines: paused)
            .hasPrefix("Book a table for four at the ramen place, um, on Friday." + WatchBridgeDelegation.contextMarker))
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "", userWords: "Book a table"), "Book a table")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Ramen place on Friday", userWords: "Book a table at the ramen place, on Friday."), "Book a table at the ramen place, on Friday.")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Quick: on Friday", userWords: "Book a table on Friday"), "Quick: Book a table on Friday")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "quickly, on Friday", userWords: "Book a table on Friday"), "quickly, Book a table on Friday")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Job 2: make it Friday", userWords: "Actually, make it Friday."), "Job 2: Actually, make it Friday.")
        // The model's own words stay: a summary, a part word, or no words of the user's.
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Reserve ramen for four on Friday", userWords: "Book a table on Friday"), "Reserve ramen for four on Friday")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "cat", userWords: "concatenate these files"), "cat")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "End call:", userWords: "bye"), "End call:")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "New job: on Friday", userWords: "Book a table on Friday"), "New job: Book a table on Friday")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Quick: Job 2: on Friday", userWords: "Make it on Friday"), "Quick: Job 2: Make it on Friday")
        // Commands keep their own words, even ones the user said.
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Read chat: 2", userWords: "Please read chat number 2"), "Read chat: 2")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Read chat: 2", userWords: "read chat 2"), "Read chat: 2")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Approve: yes", userWords: "yes"), "Approve: yes")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Answer:2", userWords: "answer 2"), "Answer:2")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Read chat 2", userWords: "Hi, read chat 2"), "Read chat 2")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Job 2: make it Friday", userWords: "For job 2, make it Friday."), "Job 2: For job 2, make it Friday.")
        // A time's colon is no marker: an echo with one still gives way, other text stays.
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "at 9:30 tomorrow", userWords: "Remind me to call Mom at 9:30 tomorrow"), "Remind me to call Mom at 9:30 tomorrow")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Remind me at 9:30", userWords: "Book a table for 30 people"), "Remind me at 9:30")
        XCTAssertEqual(WatchBridgeDelegation.requestWords(itemText: "Weather", userWords: ""), "Weather")

        // Nothing new: no request, so Hermes doesn't redo the last one.
        XCTAssertEqual(WatchBridgeDelegation.request(itemText: "", lines: Array(lines.prefix(2))), "")
        XCTAssertEqual(WatchBridgeDelegation.request(itemText: "Weather", lines: []), "Weather")

        // Within the host's bound, context dropped first.
        let long = String(repeating: "é", count: 2_000)
        let request = WatchBridgeDelegation.request(itemText: long, lines: lines)
        XCTAssertLessThanOrEqual(request.utf8.count, WatchBridgeDelegation.maxRequestBytes)
        XCTAssertEqual(request, String(repeating: "é", count: WatchBridgeDelegation.maxRequestBytes / 2))
        XCTAssertEqual(WatchBridgeDelegation.clipped("aé", bytes: 2), "a")

        XCTAssertEqual(WatchBridgeDelegation.relay("The job finished."), WatchJobAnswer.updatePrompt("The job finished."))
        XCTAssertTrue(WatchBridgeDelegation.working(title: "Tokyo weather").contains("\"Tokyo weather\""))
    }

    /// A bridge call adopted after a restart still asks for the audio
    /// bridge; calls stored before it read as no audio.
    @MainActor
    func testWatchBridgeCallLedgerKeepsTheAudioGrantAcrossARestart() throws {
        let suite = "WatchDirectCallLedger.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var ledger = WatchDirectCallLedger(defaults: defaults)
        ledger.begin(7, connection: WatchDirectConnection(profile: "default", dashboard: "A"), saveCalls: true)
        let scope = WatchDirectCallLedger.GrantScope(
            tools: ["web_search"],
            jobTools: [],
            liveToken: false,
            maxJobs: 0,
            jobOptions: [:],
            voiceApprovals: false,
            grantIDs: ["grant-1"],
            audio: true,
            freshChat: true
        )
        ledger.setGrant(scope, for: 7)
        XCTAssertEqual(WatchDirectCallLedger(defaults: defaults).call(7)?.grant?.audio, true)
        XCTAssertEqual(WatchDirectCallLedger(defaults: defaults).call(7)?.grant?.freshChat, true, "A restarted Conduit keeps the call out of the Bot Chat")

        let stored = Data(#"{"tools":[],"jobTools":[],"liveToken":false,"maxJobs":0,"jobOptions":{},"voiceApprovals":false,"grantIDs":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(WatchDirectCallLedger.GrantScope.self, from: stored).audio)
        XCTAssertNil(try JSONDecoder().decode(WatchDirectCallLedger.GrantScope.self, from: stored).freshChat)
    }

    /// A call the user wants in a fresh chat never lands in the Bot Chat of
    /// a plugin that doesn't know the ask: it leaves `fresh_chat` out.
    @MainActor
    func testAFreshChatIsAskedOfTheHostAndAnOlderPluginIsCaught() async throws {
        var bodies: [[String: Any]?] = []
        var reply: [String: Any] = ["ok": true, "grant_id": "g", "relay_url": "https://relay.example.test", "key": "k", "watch_key": "w",
                                    "tools": ["web_search", "start_job"], "max_calls": 5, "fresh_chat": true]
        let client = WatchToolGrantClient(request: { _, _, body, _ in
            bodies.append(body)
            return reply
        })
        let fresh = try await client.grant(tools: ["web_search", "start_job"], profile: "default", freshChat: true)
        XCTAssertEqual(bodies.last??["fresh_chat"] as? Bool, true)
        XCTAssertFalse(WatchToolGrantClient.usesBotChatAnyway(fresh, freshChat: true))

        reply["fresh_chat"] = nil
        let older = try await client.grant(tools: ["web_search", "start_job"], profile: "default", freshChat: true)
        XCTAssertTrue(WatchToolGrantClient.usesBotChatAnyway(older, freshChat: true))
        XCTAssertFalse(WatchToolGrantClient.usesBotChatAnyway(older, freshChat: false), "A call into the Bot Chat goes on")

        reply["tools"] = ["web_search"]
        let lookups = try await client.grant(tools: ["web_search"], profile: "default")
        XCTAssertNil(bodies.last??["fresh_chat"], "Only asked for when picked")
        XCTAssertFalse(WatchToolGrantClient.usesBotChatAnyway(lookups, freshChat: true), "The host opens no chat for lookups")
        XCTAssertTrue(WatchToolGrantClient.usesBotChatAnyway(lookups, freshChat: true, localLive: true), "Local Live always opens one")
    }

    /// The refusal says what still works, whoever updates the plugin.
    func testAFreshChatRefusalAlwaysOffersBotChat() {
        let own = WatchDirectBroker.freshChatRefusal(managedBy: nil)
        XCTAssertEqual(own, AppLocalization.string("A fresh chat needs a newer Conduit notifier plugin on your Hermes host. Update it, or pick Bot Chat on the Watch.", table: .watchCarPlay))
        let managed = WatchDirectBroker.freshChatRefusal(managedBy: "Nix")
        XCTAssertEqual(managed, PluginUpdateAsk.managedAsk(by: "Nix") + " " + AppLocalization.string("To call now, pick Bot Chat on the Watch.", table: .watchCarPlay))
    }

    /// A call whose Watch died ends on the phone after the silence limit
    /// (#1008), but not while a grant its Watch may use wrist down is open.
    @MainActor
    func testWatchCallSilenceDeadlineWaitsOutTheGrant() {
        let heard = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let limit = WatchDirectBroker.silenceLimit
        XCTAssertEqual(WatchDirectBroker.silenceDeadline(lastHeardAt: heard, grantExpiresAt: nil), heard.addingTimeInterval(limit))
        // A grant that ends before the limit changes nothing.
        XCTAssertEqual(
            WatchDirectBroker.silenceDeadline(lastHeardAt: heard, grantExpiresAt: heard.addingTimeInterval(10 * 60)),
            heard.addingTimeInterval(limit)
        )
        // One that runs past it keeps the call until it ends, plus a minute.
        let grantEnds = heard.addingTimeInterval(limit + 5 * 60)
        XCTAssertEqual(
            WatchDirectBroker.silenceDeadline(lastHeardAt: heard, grantExpiresAt: grantEnds),
            grantEnds.addingTimeInterval(WatchDirectBroker.grantGrace)
        )
    }

    /// The grant's end comes back with a call adopted after a restart, so
    /// its watchdogs wait it out; calls stored before it read as unknown.
    @MainActor
    func testWatchCallLedgerKeepsTheGrantsEndAcrossARestart() throws {
        let suite = "WatchDirectCallLedger.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var ledger = WatchDirectCallLedger(defaults: defaults)
        ledger.begin(9, connection: WatchDirectConnection(profile: "default", dashboard: "A"), saveCalls: true)
        let ends = Date(timeIntervalSinceReferenceDate: 800_001_800)
        let scope = WatchDirectCallLedger.GrantScope(
            tools: ["web_search"],
            jobTools: [],
            liveToken: true,
            maxJobs: 0,
            jobOptions: [:],
            voiceApprovals: false,
            grantIDs: ["grant-1"],
            expiresAt: ends
        )
        ledger.setGrant(scope, for: 9)
        XCTAssertEqual(WatchDirectCallLedger(defaults: defaults).call(9)?.grant?.expiresAt, ends)

        let stored = Data(#"{"tools":[],"jobTools":[],"liveToken":false,"maxJobs":0,"jobOptions":{},"voiceApprovals":false,"grantIDs":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(WatchDirectCallLedger.GrantScope.self, from: stored).expiresAt)
    }

    /// Corrections on a Watch call (#455): the marker, the words and what
    /// the model hears match the phone's, for GPT-Live and Gemini/Grok.
    @MainActor
    func testWatchJobFollowUpsMirrorThePhone() {
        for text in ["Job 2: make it Alex", "job #3, hold that", "JOB 12 - never mind", "Jobs: list them",
                     "Job 2 make it Alex", "Job 2:30 appointment reminder", "job 2.5 things to check"] {
            let watch = WatchBridgeDelegation.jobMarker(in: text)
            let phone = GPTLiveDelegationBridge.jobMarker(in: text)
            XCTAssertEqual(watch?.number, phone?.number, text)
            XCTAssertEqual(watch?.rest, phone?.rest, text)
        }
        // Additions steer the job (#1076), with the phone's marker.
        for text in ["Add to job 2: a quiet table", "add to job #3, the receipts", "Job 2: make it Alex", "Add to job 2:30 reminder"] {
            let watch = WatchBridgeDelegation.addToJobMarker(in: text)
            let phone = GPTLiveDelegationBridge.addToJobMarker(in: text)
            XCTAssertEqual(watch?.number, phone?.number, text)
            XCTAssertEqual(watch?.rest, phone?.rest, text)
        }
        XCTAssertEqual(WatchBridgeDelegation.addToJobMarker(in: "Add to job 2: a quiet table")?.rest, "a quiet table")
        // Separate work in a call about a question (#3328), with the phone's marker.
        for text in ["New job: check the weather", "new job, the receipts", "New jobs to do", "Job 2: make it Alex"] {
            XCTAssertEqual(WatchBridgeDelegation.newJobMarker(in: text), GPTLiveDelegationBridge.newJobMarker(in: text), text)
        }
        XCTAssertEqual(WatchBridgeDelegation.newJobMarker(in: "New job: check the weather"), "check the weather")
        XCTAssertEqual(WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": "watch-2", "message": "a quiet table", "kind": " ADD "]) as? [String: String],
                       ["job_id": "watch-2", "message": "a quiet table", "kind": "add"])
        // No kind, or one Conduit doesn't know, redirects as before.
        XCTAssertEqual(WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": "watch-2", "message": "hold that", "kind": ""]) as? [String: String],
                       ["job_id": "watch-2", "message": "hold that"])
        XCTAssertEqual(WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": "watch-2", "message": "hold that", "kind": "pause"]) as? [String: String],
                       ["job_id": "watch-2", "message": "hold that"])
        XCTAssertEqual(WatchBridgeDelegation.followUpWords(userWords: " make it Alex ", delegated: "Alex"), "make it Alex")
        XCTAssertEqual(WatchBridgeDelegation.followUpWords(userWords: "", delegated: " hold that "), "hold that")
        XCTAssertEqual(WatchBridgeDelegation.followUpWords(userWords: "", delegated: "hold that" + WatchBridgeDelegation.contextMarker + "User: hi\n"), "hold that")

        let pairs: [(WatchJobAnswer.FollowUp, VoiceFollowUpOutcome)] = [
            (.interrupted(title: "Tokyo weather"), .interrupted(title: "Tokyo weather")),
            (.queued(title: "Tokyo weather"), .queued(title: "Tokyo weather")),
            (.finished(title: ""), .finished(title: "")),
            (.failed("session not found"), .failed("session not found")),
        ]
        for (watch, phone) in pairs {
            XCTAssertEqual(WatchJobAnswer.followUpResult(watch), GeminiLiveToolBridge.followUpResult(phone))
            let reply = WatchBridgeDelegation.followUpReply(watch)
            XCTAssertEqual(
                GPTLiveDelegationBridge.followUpReply(delegationID: "d1", phone),
                .delegationReply(delegationID: "d1", text: reply.text, channel: reply.speakable ? .speakable : .commentary)
            )
        }

        XCTAssertEqual(WatchJobAnswer.FollowUp(body: ["ok": true, "outcome": "interrupted", "title": "T"]), .interrupted(title: "T"))
        XCTAssertEqual(WatchJobAnswer.FollowUp(body: ["ok": true, "outcome": "unknown_job"]), .unknownJob)
        let warning = "The change may already have reached Hermes. Do not resend unless the user asks."
        let unconfirmed = WatchJobAnswer.FollowUp(body: ["ok": true, "outcome": "unconfirmed", "error": warning])
        XCTAssertEqual(unconfirmed, .unconfirmed)
        let result = WatchJobAnswer.followUpResult(unconfirmed)
        XCTAssertEqual(result, ["status": "unknown", "delivery": "unknown", "message": warning])
        XCTAssertTrue(VoiceRequestWords.watchRequestTaken(result))
        let notice = WatchBridgeDelegation.followUpReply(unconfirmed)
        XCTAssertTrue(notice.speakable)
        XCTAssertEqual(notice.text, WatchBridgeDelegation.relay(warning))
        XCTAssertEqual(WatchJobAnswer.FollowUp(body: ["ok": true, "outcome": "failed", "error": "busy"]), .failed("busy"))
        XCTAssertEqual(WatchJobAnswer.FollowUp(body: ["ok": false, "detail": "message is required"]), .failed("message is required"))

        XCTAssertEqual(WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": " watch-2 ", "message": " make it Alex "]) as? [String: String],
                       ["job_id": "watch-2", "message": "make it Alex"])
        XCTAssertNil(WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": "watch-2"]))
        XCTAssertEqual(WatchJobAnswer.missingArguments(name: WatchJobAnswer.interruptJob, ["job_id": "watch-2"]), ["error": "message is required"])
        XCTAssertEqual(WatchJobAnswer.missingArguments(name: WatchJobAnswer.interruptJob, [:])["error"], "Unknown job_id. Call list_jobs for the jobs' ids.")
        XCTAssertEqual(WatchJobAnswer.scheduling(name: WatchJobAnswer.interruptJob, result: [:]), GeminiLiveProtocol.Scheduling.whenIdle.rawValue)

        // Numbered when the host takes corrections, as the phone's note.
        XCTAssertTrue(WatchBridgeDelegation.working(title: "Tokyo weather", number: 2).contains("starting with \"Job 2:\""))
        XCTAssertFalse(WatchBridgeDelegation.working(title: "Tokyo weather").contains("Job "))
    }

    /// The Grok and Local Live bridge's keepalive: a ping still unanswered
    /// when the next is due, or one that failed, is a miss. Two in a row is
    /// a dead socket (one can be a late pong after a suspension); an
    /// answered ping clears them.
    func testWatchBridgeKeepaliveCallsTwoMissedPingsADeadSocket() {
        var pings = WatchPingWatchdog()
        XCTAssertFalse(pings.pingDue(), "The first ping goes out")
        XCTAssertFalse(pings.pingDue(), "Unanswered once: maybe a late pong")
        XCTAssertTrue(pings.pingDue(), "Unanswered twice: the socket is dead")

        pings = WatchPingWatchdog()
        XCTAssertFalse(pings.pingDue())
        XCTAssertFalse(pings.pingDue())
        XCTAssertFalse(pings.answered(ok: true), "A pong clears the misses")
        XCTAssertEqual(pings.misses, 0)
        XCTAssertFalse(pings.pingDue())
        XCTAssertFalse(pings.answered(ok: false), "A failed ping is one miss")
        XCTAssertFalse(pings.pingDue())
        XCTAssertTrue(pings.answered(ok: false), "Two failed in a row: dead")
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

/// A Watch call whose sockets get no network (#1346): it ends on the
/// second refusal while none has opened, and never once one has.
extension HermesVoiceGatewayTimeoutTests {
    private static let watchOffline: [String: Any] = ["domain": NSURLErrorDomain, "code": URLError.notConnectedToInternet.rawValue]

    func testWatchNoNetworkEndsOnTheSecondRefusalBeforeAnySocketOpened() {
        var noNetwork = WatchNoNetwork()
        XCTAssertFalse(noNetwork.socketEnded(Self.watchOffline))
        XCTAssertTrue(noNetwork.socketEnded(Self.watchOffline))
        XCTAssertEqual(noNetwork.refusals, 2)
    }

    func testWatchNoNetworkLeavesDropsAfterAnOpenSocketToTheCall() {
        var noNetwork = WatchNoNetwork()
        XCTAssertFalse(noNetwork.socketEnded(Self.watchOffline))
        noNetwork.socketOpened()
        XCTAssertFalse(noNetwork.socketEnded(Self.watchOffline))
        XCTAssertFalse(noNetwork.socketEnded(Self.watchOffline))
    }

    func testWatchNoNetworkCountsOnlyOfflineErrors() {
        var noNetwork = WatchNoNetwork()
        let hostDown: [String: Any] = ["domain": NSURLErrorDomain, "code": URLError.cannotConnectToHost.rawValue]
        XCTAssertFalse(noNetwork.socketEnded(hostDown))
        XCTAssertFalse(noNetwork.socketEnded(["code": 1006, "reason": ""]))
        XCTAssertFalse(noNetwork.socketEnded(hostDown))
        XCTAssertEqual(noNetwork.refusals, 0)
        XCTAssertTrue(WatchNoNetwork.isOffline(["domain": NSURLErrorDomain, "code": URLError.dataNotAllowed.rawValue]))
    }
}
