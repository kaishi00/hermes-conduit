import XCTest
@testable import Conduit

/// #1004: config saves that overlap, on one settings page or two, each
/// keep the other's change. Before, both read the same old document and
/// the later PUT erased the earlier change (a speech server key saved a
/// moment before the address).
extension HermesVoiceConfigurationServiceTests {
    func testOverlappingConfigSavesKeepEachOthersChanges() async {
        let requester = SlowConfigRequester(config: ["stt": ["provider": "local"]])
        let voicePage = HermesVoiceConfigurationService(requester: requester, profile: "default")
        // The speech server page has a service of its own.
        let speechServerPage = HermesVoiceConfigurationService(requester: requester, profile: "default")

        async let key = speechServerPage.save(value: "sk-secret", for: SpeechServerSettingsView.apiKeyKey)
        async let url = speechServerPage.save(value: "http://10.0.0.2:8000", for: SpeechServerSettingsView.urlKey)
        async let live = voicePage.saveLiveTranscription(true)
        let saved = await [key, url, live]

        XCTAssertEqual(saved, [true, true, true])
        let server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["api_key"] as? String, "sk-secret")
        XCTAssertEqual(server?["url"] as? String, "http://10.0.0.2:8000")
        let stt = requester.config["stt"] as? [String: Any]
        XCTAssertEqual(stt?["streaming"] as? Bool, true)
        XCTAssertEqual(stt?["provider"] as? String, "local")
        XCTAssertEqual(requester.maximumInFlight, 1, "a GET→PUT ran while another was in flight")
    }

    /// Issue 3153: the switches off and a removed key are written as false
    /// and "", not taken out, since Hermes merges a save over the file and
    /// a removed key kept its old value.
    func testTheHermesAnswersSwitchTurnsOffThroughHermesMerge() async {
        let requester = SlowConfigRequester(config: ["voice": ["speech_server": [
            "url": "ws://10.0.0.2:8765/v1/realtime", "api_key": "sk-secret", "drive_turns": true, "own_model": true,
        ]]])
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        let off = await service.saveSpeechServerDrivesTurns(false)
        let disowned = await service.saveSpeechServerOwnModel(false)
        let keyRemoved = await service.save(value: "", for: SpeechServerSettingsView.apiKeyKey)

        XCTAssertEqual([off, disowned, keyRemoved], [true, true, true])
        let server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["drive_turns"] as? Bool, false)
        XCTAssertEqual(server?["own_model"] as? Bool, false)
        XCTAssertEqual(server?["api_key"] as? String, "")
        XCTAssertEqual(server?["url"] as? String, "ws://10.0.0.2:8765/v1/realtime")
    }

    /// Issue 2438: the Hermes answers switch is a Boolean in the config,
    /// false when off, and waits its turn behind another save.
    func testTheHermesAnswersSwitchWritesABooleanAndKeepsAnOverlappingSave() async {
        let requester = SlowConfigRequester(config: ["voice": ["speech_server": ["url": "ws://10.0.0.2:8765/v1/realtime"]]])
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        async let key = service.save(value: "sk-secret", for: SpeechServerSettingsView.apiKeyKey)
        async let drives = service.saveSpeechServerDrivesTurns(true)
        let saved = await [key, drives]

        XCTAssertEqual(saved, [true, true])
        var server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)
        XCTAssertEqual(server?["api_key"] as? String, "sk-secret")
        XCTAssertEqual(server?["url"] as? String, "ws://10.0.0.2:8765/v1/realtime")
        XCTAssertEqual(requester.maximumInFlight, 1, "a GET→PUT ran while another was in flight")

        let off = await service.saveSpeechServerDrivesTurns(false)
        XCTAssertTrue(off)
        server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["drive_turns"] as? Bool, false)
        XCTAssertEqual(server?["api_key"] as? String, "sk-secret")
    }

    /// Issue 2438, stage 2: a picked server's names and its Hermes answers
    /// setting land in one write, an emptied name is saved as "", and what
    /// the write doesn't name stays.
    func testASpeechServersNamesAndSwitchSaveInOneWrite() async {
        let requester = SlowConfigRequester(config: ["voice": ["speech_server": [
            "url": "wss://api.openai.com/v1/realtime", "api_key": "sk-secret", "voice": "alloy",
        ]]])
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        let saved = await service.saveSpeechServer(
            names: ["model": " gpt-realtime ", "voice": "", "transcription_model": "gpt-4o-mini-transcribe"],
            drivesTurns: true)

        XCTAssertTrue(saved)
        XCTAssertEqual(requester.maximumInFlight, 1)
        var server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["model"] as? String, "gpt-realtime")
        XCTAssertEqual(server?["voice"] as? String, "")
        XCTAssertEqual(server?["transcription_model"] as? String, "gpt-4o-mini-transcribe")
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)
        XCTAssertEqual(server?["api_key"] as? String, "sk-secret")
        XCTAssertEqual(server?["url"] as? String, "wss://api.openai.com/v1/realtime")

        // Names alone leave the switch as it is.
        let renamed = await service.saveSpeechServer(names: ["voice": "marin"], drivesTurns: nil)
        XCTAssertTrue(renamed)
        server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["voice"] as? String, "marin")
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)

        // Stage 3: the own model switch is a Boolean of its own, false
        // when off, and leaves the rest alone.
        let owned = await service.saveSpeechServerOwnModel(true)
        XCTAssertTrue(owned)
        server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["own_model"] as? Bool, true)
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)
        XCTAssertEqual(server?["voice"] as? String, "marin")
        let disowned = await service.saveSpeechServerOwnModel(false)
        XCTAssertTrue(disowned)
        server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["own_model"] as? Bool, false)
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)
    }

    /// Issue 5282: another client's save between this one's read and its
    /// write stays: only what this one changes is sent.
    func testASaveKeepsWhatAnotherClientSavedSinceItsRead() async {
        let requester = SlowConfigRequester(config: [
            "approvals": ["mode": "ask"],
            "stt": ["provider": "local"],
            "voice": ["speech_server": ["url": "ws://a", "voice": "alloy"]],
        ])
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        requester.otherClientSaves = [
            "approvals": ["mode": "smart"], "stt": ["provider": "groq"], "voice": ["speech_server": ["url": "ws://b"]],
        ]

        let live = await service.saveLiveTranscription(true)
        let voice = await service.save(value: "marin", for: "voice.speech_server.voice")
        let drives = await service.saveSpeechServerDrivesTurns(true)

        XCTAssertEqual([live, voice, drives], [true, true, true])
        XCTAssertEqual((requester.config["approvals"] as? [String: Any])?["mode"] as? String, "smart")
        let stt = requester.config["stt"] as? [String: Any]
        XCTAssertEqual(stt?["provider"] as? String, "groq")
        XCTAssertEqual(stt?["streaming"] as? Bool, true)
        let server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(server?["url"] as? String, "ws://b")
        XCTAssertEqual(server?["voice"] as? String, "marin")
        XCTAssertEqual(server?["drive_turns"] as? Bool, true)
    }

    /// What a settings page's save sends: the keys it changed, whole lists,
    /// and a switch turned into a Boolean where a number stood.
    func testConfigChangesAreOnlyWhatChanged() {
        let read: [String: Any] = [
            "model": "m", "approvals": ["mode": "ask", "timeout": 60], "agent": ["reasoning_effort": "low"],
            "fallback_providers": [["model": "a"]], "display": ["language": "en", "raw": 1], "empty": [String: Any](),
        ]
        var new = read
        new["approvals"] = ["mode": "smart", "timeout": 60]
        new["fallback_providers"] = [["model": "a"], ["model": "b"]]
        new["display"] = ["language": "en", "raw": true]
        new["agent"] = nil
        new["voice"] = ["enabled": false]
        let changes = ProfileConfigChanges.from(read, to: new)

        XCTAssertEqual(Set(changes.keys), ["approvals", "fallback_providers", "display", "voice"])
        XCTAssertEqual(changes["approvals"] as? [String: String], ["mode": "smart"])
        XCTAssertEqual((changes["fallback_providers"] as? [[String: String]])?.count, 2)
        XCTAssertEqual(changes["display"] as? [String: Bool], ["raw": true])
        XCTAssertEqual(changes["voice"] as? [String: Bool], ["enabled": false])
        XCTAssertTrue(ProfileConfigChanges.from(read, to: read).isEmpty)
    }

    func testAFailedSaveDoesNotHoldUpTheNextOne() async {
        let requester = SlowConfigRequester(config: [:])
        requester.failsPUTsSettingURL = true
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        // Either may reach the queue first: the address save fails either way.
        async let urlSave = service.save(value: "http://10.0.0.2:8000", for: SpeechServerSettingsView.urlKey)
        async let keySave = service.save(value: "sk-secret", for: SpeechServerSettingsView.apiKeyKey)
        let urlSaved = await urlSave
        let keySaved = await keySave

        XCTAssertFalse(urlSaved)
        XCTAssertTrue(keySaved)
        let server = (requester.config["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertNil(server?["url"])
        XCTAssertEqual(server?["api_key"] as? String, "sk-secret")
    }
}

/// One profile config document, with a pause in every request so
/// overlapping saves interleave unless something keeps them apart. A PUT
/// merges what it's sent over the document, as Hermes' does, so a key a
/// save leaves out keeps its old value.
@MainActor
private final class SlowConfigRequester: VoiceConfigurationRequesting {
    private(set) var config: [String: Any]
    /// Refuses a PUT that sets the speech server address.
    var failsPUTsSettingURL = false
    /// What another client saves right after each read.
    var otherClientSaves: [String: Any] = [:]
    private var inFlight = 0
    private(set) var maximumInFlight = 0

    init(config: [String: Any]) {
        self.config = config
    }

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        guard path.hasPrefix("/api/config") || path.contains("/api/config?") else {
            throw DashboardTicketBridgeError.requestFailed("No mock response for \(path)")
        }
        switch method {
        case "GET":
            inFlight += 1
            maximumInFlight = max(maximumInFlight, inFlight)
            let read = config
            config = Self.merged(config, otherClientSaves)
            for _ in 0..<5 { await Task.yield() }
            return read
        default:
            for _ in 0..<5 { await Task.yield() }
            inFlight -= 1
            let sent = body?["config"] as? [String: Any] ?? [:]
            let server = (sent["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
            if failsPUTsSettingURL, server?["url"] != nil {
                throw DashboardTicketBridgeError.requestFailed("Mock PUT failure")
            }
            config = Self.merged(config, sent)
            return ["ok": true]
        }
    }

    /// Hermes' _deep_merge: an object over an object merges, anything else replaces.
    private static func merged(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in over {
            if let old = result[key] as? [String: Any], let new = value as? [String: Any] {
                result[key] = merged(old, new)
            } else {
                result[key] = value
            }
        }
        return result
    }
}

extension HermesVoiceConfigurationServiceTests {
    /// Capabilities changes Hermes keeps in the profile config wait their
    /// turn with the config saves; keys, tests and reads don't.
    func testCapabilityWritesThatChangeTheConfigJoinTheQueue() {
        XCTAssertTrue(CapabilitiesStore.writesProfileConfig(method: "PUT", path: "/api/tools/toolsets/web/provider?profile=work"))
        XCTAssertTrue(CapabilitiesStore.writesProfileConfig(method: "PUT", path: "/api/mcp/servers/github/enabled"))
        XCTAssertTrue(CapabilitiesStore.writesProfileConfig(method: "DELETE", path: "/api/mcp/servers/github"))
        XCTAssertTrue(CapabilitiesStore.writesProfileConfig(method: "POST", path: "/api/mcp/catalog/install"))
        XCTAssertFalse(CapabilitiesStore.writesProfileConfig(method: "GET", path: "/api/mcp/servers"))
        XCTAssertFalse(CapabilitiesStore.writesProfileConfig(method: "PUT", path: "/api/env?profile=work"))
        XCTAssertFalse(CapabilitiesStore.writesProfileConfig(method: "POST", path: "/api/mcp/servers/github/test"))
    }
}
