import XCTest
@testable import Conduit

@MainActor
final class HermesVoiceConfigurationServiceTests: XCTestCase {
    func testParserUsesSchemaProvidersAndProfileConfig() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "research",
            schema: [
                "fields": [
                    ["key": "stt.provider", "options": ["stepfun", "xiaomi_mimo"]],
                    ["key": "tts.provider", "options": [["value": "stepfun"], ["value": "xiaomi_mimo"]]]
                ]
            ],
            config: [
                "stt": ["provider": "xiaomi_mimo", "xiaomi_mimo": ["model": "custom-asr"]],
                "tts": ["provider": "stepfun", "stepfun": ["voice": "custom-voice"]]
            ],
            sttReadiness: ["providers": [["stt_provider": "xiaomi_mimo", "status": "ready", "is_active": true]]],
            ttsReadiness: ["providers": [["tts_provider": "stepfun", "status": "ready", "is_active": true]]],
            environment: [
                "MIMO_API_KEY": ["is_set": true, "redacted_value": "mi…123"],
                "STEPFUN_API_KEY": ["is_set": false, "redacted_value": NSNull()]
            ],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.profile, "research")
        XCTAssertEqual(snapshot.selectedSTTProvider, "xiaomi_mimo")
        XCTAssertEqual(snapshot.selectedTTSProvider, "stepfun")
        XCTAssertEqual(snapshot.values["stt.xiaomi_mimo.model"], "custom-asr")
        XCTAssertEqual(snapshot.values["tts.stepfun.voice"], "custom-voice")
        XCTAssertTrue(snapshot.capability.supportsTranscription)
        XCTAssertTrue(snapshot.capability.supportsSpeech)
        XCTAssertEqual(snapshot.sttProviders.map(\.descriptor.id), ["stepfun", "xiaomi_mimo"])
    }

    func testCredentialMetadataDropsAValueThatIsNotMasked() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: ["stt": [String: Any](), "tts": [String: Any]()],
            sttReadiness: nil, ttsReadiness: nil,
            environment: ["MIMO_API_KEY": ["is_set": true, "redacted_value": "should-not-be-copied", "description": "MiMo key"]],
            ttsToolsetConfigAvailable: false
        )

        XCTAssertEqual(snapshot.credentials, [.init(key: "MIMO_API_KEY", isSet: true, description: "MiMo key")])
        // Profile config loaded with no stt.enabled=false: the missing
        // toolset readiness surface cannot disable Hermes transcription —
        // only TTS remains unconfirmed (no readiness rows to vouch for it).
        XCTAssertTrue(snapshot.capability.supportsTranscription)
        XCTAssertFalse(snapshot.capability.supportsSpeech)
        XCTAssertEqual(snapshot.capability.unavailableReason, "The selected text-to-speech provider is not ready for this profile.")
    }

    /// An OpenAI-compatible service with its key in tts.openai.api_key
    /// speaks, since Hermes reads that key before the env ones its
    /// readiness row checks.
    func testOpenAIKeyInConfigCountsAsReadySpeech() {
        func snapshot(key: String?, baseURL: String = "https://api.fish.audio/compat/v1") -> VoiceConfigurationSnapshot {
            var openai: [String: Any] = ["base_url": baseURL]
            if let key { openai["api_key"] = key }
            return VoiceConfigurationParser.parse(
                profile: "default", schema: nil,
                config: ["stt": ["provider": "local"], "tts": ["provider": "openai", "openai": openai]],
                sttReadiness: nil,
                ttsReadiness: ["providers": [["tts_provider": "openai", "status": "needs_keys", "is_active": true]]],
                environment: nil,
                ttsToolsetConfigAvailable: true
            )
        }
        XCTAssertTrue(snapshot(key: "sk-fish").capability.supportsSpeech)
        XCTAssertFalse(snapshot(key: "  ").capability.supportsSpeech)
        XCTAssertFalse(snapshot(key: nil).capability.supportsSpeech)
        // OpenAI's own API with a key left behind isn't counted.
        XCTAssertFalse(snapshot(key: "sk-fish", baseURL: "").capability.supportsSpeech)
    }

    /// fish.audio's address fills in its 44.1 kHz rate; other hosts don't.
    func testCompatiblePresetMatchesByHost() {
        XCTAssertEqual(VoiceSettingsView.compatiblePreset(forAddress: "https://api.fish.audio/compat/v1")?.sampleRate, "44100")
        XCTAssertEqual(VoiceSettingsView.compatiblePreset(forAddress: " api.fish.audio/compat/v1 ")?.id, "fish")
        XCTAssertNil(VoiceSettingsView.compatiblePreset(forAddress: "https://fish.audio.example.com/v1"))
        XCTAssertNil(VoiceSettingsView.compatiblePreset(forAddress: "http://192.168.1.20:4123/v1"))
        XCTAssertEqual(VoiceSettingsView.sampleRateTitle("44100"), "44.1 kHz")
        XCTAssertEqual(VoiceSettingsView.sampleRateTitle("24000"), "24 kHz")
    }

    /// The OpenAI-compatible service choice only counts a Base URL that
    /// points somewhere other than OpenAI's own API.
    func testOwnVoiceServerExcludesOpenAIHost() {
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer(""))
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer("   "))
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer("http://"))
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer("https://api.openai.com/v1"))
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer("api.openai.com/v1"))
        XCTAssertFalse(VoiceSettingsView.isOwnVoiceServer("https://API.OpenAI.com./v1"))
        XCTAssertTrue(VoiceSettingsView.isOwnVoiceServer("http://192.168.1.20:4123/v1"))
        XCTAssertTrue(VoiceSettingsView.isOwnVoiceServer("chatterbox.local:4123"))
        XCTAssertTrue(VoiceSettingsView.isOwnVoiceServer("https://openai.example.com/v1"))
        XCTAssertTrue(VoiceSettingsView.isOpenAIsOwnServer("https://API.OpenAI.com./v1"))
        XCTAssertTrue(VoiceSettingsView.isOpenAIsOwnServer("api.openai.com/v1"))
        XCTAssertFalse(VoiceSettingsView.isOpenAIsOwnServer("api .fish.audio/v1"))
        XCTAssertFalse(VoiceSettingsView.isOpenAIsOwnServer("https://"))
    }

    /// Toolset readiness metadata is picker/diagnostic surface only: when
    /// /api/tools/toolsets/stt/config is unavailable but the profile config
    /// loads, Hermes transcription stays attemptable and the unavailable
    /// reason must not claim the audio endpoint is absent.
    func testMissingToolsetReadinessDoesNotDisableHermesTranscription() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            sttReadiness: nil,
            ttsReadiness: nil,
            environment: [:],
            ttsToolsetConfigAvailable: false
        )

        XCTAssertTrue(snapshot.capability.supportsTranscription)
        XCTAssertNotEqual(
            snapshot.capability.unavailableReason,
            "This Hermes gateway does not expose a speech-to-text endpoint."
        )
        XCTAssertNotEqual(
            snapshot.capability.unavailableReason,
            "This Hermes gateway does not provide voice endpoints. Text chat remains available."
        )
    }

    func testXiaomiCatalogContainsDocumentedBuiltInVoicesAndManualField() {
        let descriptor = VoiceConfigurationParser.catalogDescriptor(id: "xiaomi_mimo", kind: .tts)
        XCTAssertEqual(descriptor?.voices, ["mimo_default", "冰糖", "茉莉", "苏打", "白桦", "Mia", "Chloe", "Milo", "Dean"])
        let fields = VoiceConfigurationParser.typedFields(id: "xiaomi_mimo", kind: .tts)
        XCTAssertTrue(fields.contains { $0.key == "tts.xiaomi_mimo.voice" })
        XCTAssertTrue(fields.contains { $0.key == "tts.xiaomi_mimo.delivery_instructions" })
    }

    func testStepFunFieldKeysStayInTheProviderSections() {
        let fields = VoiceConfigurationParser.typedFields(id: "stepfun", kind: .tts)
        XCTAssertTrue(fields.contains { $0.key == "tts.stepfun.endpoint_preset" })
        XCTAssertTrue(fields.contains { $0.key == "tts.stepfun.endpoint" })
        XCTAssertTrue(fields.contains { $0.key == "tts.stepfun.instruction" })
        XCTAssertTrue(fields.allSatisfy { $0.key.hasPrefix("tts.stepfun.") })
    }

    func testUnsetPluginCredentialStillAppearsFromReadinessMetadata() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["provider": "stepfun"], "tts": ["provider": "stepfun"]],
            sttReadiness: [
                "providers": [[
                    "stt_provider": "stepfun",
                    "status": "needs_keys",
                    "is_active": true,
                    "env_vars": [["key": "STEPFUN_API_KEY", "is_set": false, "prompt": "StepFun API key"]]
                ]]
            ],
            ttsReadiness: ["providers": []],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.credentials, [
            .init(key: "STEPFUN_API_KEY", isSet: false, description: "StepFun API key")
        ])
        // Readiness is diagnostic: needs_keys surfaces in Settings but the
        // real transcription attempt is what reports the missing key.
        XCTAssertTrue(snapshot.capability.supportsTranscription)
    }

    func testLocalWhisperReadinessUsesCanonicalProviderAndVisibleDefaultModel() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["provider": "local"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [[
                    "name": "Local Whisper",
                    "status": "ready",
                    "is_active": true,
                    "env_vars": []
                ]]
            ],
            ttsReadiness: [
                "providers": [[
                    "name": "Microsoft Edge TTS",
                    "tts_provider": "edge",
                    "status": "ready",
                    "is_active": true,
                    "env_vars": []
                ]]
            ],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.sttProviders.map(\.descriptor.id), ["local"])
        XCTAssertEqual(snapshot.sttProviders.first?.descriptor.displayName, "Local")
        XCTAssertEqual(snapshot.sttProviders.first?.fields.first(where: { $0.key == "stt.local.model" })?.defaultValue, "base")
        XCTAssertTrue(snapshot.capability.supportsTranscription)
    }

    // MARK: - Nous Subscription vs direct OpenAI (Reddit-reported regression)

    /// Rows shaped exactly like the upstream toolset payload: STT rows carry
    /// only a picker `name` — no `stt_provider` field. The managed Nous row
    /// and the direct OpenAI row must become distinct provider identities and
    /// each must keep its own readiness status.
    func testNousSubscriptionAndDirectOpenAIRemainDistinctProviders() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            ttsReadiness: ["providers": []],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.sttProviders.map(\.descriptor.id), ["nous", "openai"])
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "nous" }?.readiness?.status, "needs_auth")
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "openai" }?.readiness?.status, "ready")
        // Selection attaches to the row it names — never the managed row.
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "openai" }?.readiness?.isActive, true)
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "nous" }?.readiness?.displayName, "Nous Subscription")
    }

    /// The Reddit reproduction: OpenAI selected and ready, Nous Subscription
    /// logged out. The direct route must not inherit the managed row's
    /// needs_auth state and transcription must stay available.
    func testDirectOpenAIIsNotDisabledBecauseNousSubscriptionNeedsAuth() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            ttsReadiness: [
                "providers": [["name": "Microsoft Edge TTS", "tts_provider": "edge", "status": "ready", "is_active": true]]
            ],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertTrue(snapshot.capability.supportsTranscription)
        XCTAssertNil(snapshot.capability.unavailableReason)
    }

    /// Readiness is a diagnostic: needs_keys on the selected provider must
    /// still surface in Settings, but it must not preemptively disable the
    /// mic — the real transcription attempt reports the provider error.
    func testNeedsKeysReadinessStaysDiagnosticAndDoesNotDisableTranscription() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "needs_keys", "is_active": true]
                ]
            ],
            ttsReadiness: [
                "providers": [["name": "Microsoft Edge TTS", "tts_provider": "edge", "status": "ready", "is_active": true]]
            ],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "openai" }?.readiness?.status, "needs_keys")
        XCTAssertTrue(snapshot.capability.supportsTranscription)
    }

    /// Hermes 0.16–0.18 send TTS rows without `status` or `tts_provider`
    /// (rows shaped as 0.16.0 sends them). A row is ready once every key it
    /// lists is set, so Voice starts on those hosts instead of saying no
    /// assistant voice is ready.
    func testHermesWithoutReadinessStatusJudgesRowsByTheirKeys() {
        let ttsRows: [[String: Any]] = [
            ["name": "Microsoft Edge TTS", "badge": "★ recommended · free", "tag": "Good quality, no API key needed",
             "env_vars": [[String: Any]](), "post_setup": NSNull(), "requires_nous_auth": false, "is_active": true],
            ["name": "OpenAI TTS", "badge": "paid", "tag": "",
             "env_vars": [["key": "VOICE_TOOLS_OPENAI_KEY", "prompt": "OpenAI API key", "is_set": false]],
             "post_setup": NSNull(), "requires_nous_auth": false, "is_active": false],
            ["name": "xAI TTS", "badge": "paid", "tag": "", "env_vars": [[String: Any]](), "post_setup": "xai_grok",
             "requires_nous_auth": false, "is_active": false],
        ]
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["provider": "local"], "tts": ["provider": "edge"]],
            sttReadiness: nil,
            ttsReadiness: ["name": "tts", "has_category": true, "providers": ttsRows, "active_provider": "Microsoft Edge TTS"],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertTrue(snapshot.capability.supportsSpeech)
        XCTAssertNil(snapshot.capability.unavailableReason)
        let status = { (id: String) in snapshot.ttsProviders.first { $0.descriptor.id == id }?.readiness?.status }
        XCTAssertEqual(status("edge"), "ready")
        XCTAssertEqual(status("openai"), "needs_keys")
        XCTAssertEqual(status("xai"), "ready")

        let openAI = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["provider": "local"], "tts": ["provider": "openai"]],
            sttReadiness: nil,
            ttsReadiness: ["providers": [ttsRows[1].merging(["is_active": true]) { $1 }]],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )
        XCTAssertFalse(openAI.capability.supportsSpeech)
    }

    func testDisabledSTTConfigStillDisablesHermesTranscription() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["enabled": false, "provider": "openai"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [["name": "OpenAI", "status": "ready", "is_active": true]]
            ],
            ttsReadiness: [
                "providers": [["name": "Microsoft Edge TTS", "tts_provider": "edge", "status": "ready", "is_active": true]]
            ],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertFalse(snapshot.capability.supportsTranscription)
        XCTAssertEqual(snapshot.capability.unavailableReason, "Speech-to-text is disabled for this Hermes profile.")
    }

    /// Normalization against Hermes' current STT picker catalog: every row
    /// name maps to the provider ID Hermes writes into stt.provider, and the
    /// managed TTS row stays distinct from the direct OpenAI TTS row even
    /// though both rows' vendor field says "openai".
    func testCurrentUpstreamPickerCatalogMapsToCanonicalProviderIDs() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default",
            schema: nil,
            config: ["stt": ["provider": "local"], "tts": ["provider": "edge"]],
            sttReadiness: [
                "providers": [
                    ["name": "Local Whisper", "status": "ready", "is_active": true],
                    // Managed flag must outrank the vendor stt_provider field.
                    ["name": "Nous Subscription", "stt_provider": "openai", "requires_nous_auth": true, "managed_nous_feature": "stt", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "needs_keys", "is_active": false],
                    ["name": "Groq", "status": "ready", "is_active": false],
                    ["name": "xAI", "status": "ready", "is_active": false],
                    ["name": "ElevenLabs Scribe", "status": "needs_keys", "is_active": false],
                    ["name": "DeepInfra", "status": "needs_keys", "is_active": false]
                ]
            ],
            ttsReadiness: [
                "providers": [
                    ["name": "Nous Subscription", "tts_provider": "openai", "requires_nous_auth": true, "managed_nous_feature": "tts", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI TTS", "tts_provider": "openai", "status": "needs_keys", "is_active": false]
                ]
            ],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(
            snapshot.sttProviders.map(\.descriptor.id),
            ["local", "nous", "openai", "groq", "xai", "elevenlabs", "deepinfra"]
        )
        XCTAssertEqual(
            snapshot.ttsProviders.map(\.descriptor.id),
            ["nous", "openai", "edge"]
        )
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "nous" }?.descriptor.displayName, "Nous Subscription")
        XCTAssertEqual(snapshot.sttProviders.first { $0.descriptor.id == "openai" }?.descriptor.displayName, "OpenAI")
    }

    /// The managed Nous selection resolves model/language through the vendor
    /// config section upstream, so its editors must target stt.openai.* keys.
    func testManagedNousFieldEditorsTargetVendorConfigKeys() {
        let fields = VoiceConfigurationParser.typedFields(id: "nous", kind: .stt)
        XCTAssertTrue(fields.contains { $0.key == "stt.openai.model" })
        XCTAssertTrue(fields.contains { $0.key == "stt.openai.language" })
        let elevenlabs = VoiceConfigurationParser.typedFields(id: "elevenlabs", kind: .stt)
        XCTAssertTrue(elevenlabs.contains { $0.key == "stt.elevenlabs.model_id" })
    }

    // MARK: - Provider selection save path

    /// Row-backed providers must be selected through the gateway's toolset
    /// provider endpoint under the row's display name — Hermes owns the
    /// row→config mapping (managed rows become `stt.provider = nous` on
    /// current gateways and the gateway-intent equivalent on older ones).
    /// Conduit must never write a Conduit-side ID such as "nous" itself.
    func testProviderSelectionSubmitsRowNameToGatewayEndpoint() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []],
            "/api/tools/toolsets/stt/provider": ["ok": true]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("nous", kind: .stt)

        XCTAssertTrue(saved)
        let providerPUT = requester.recorded.first {
            $0.method == "PUT" && $0.path == "/api/tools/toolsets/stt/provider"
        }
        XCTAssertEqual(providerPUT?.body as? [String: String], ["provider": "Nous Subscription"])
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// Schema-only providers (gateways without toolset readiness) keep the
    /// legacy direct config write: their raw IDs are plain vendor values, and
    /// the section write strips any stale `use_gateway` intent.
    func testSchemaOnlyProviderSelectionFallsBackToDirectConfigWrite() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "stepfun", "use_gateway": true],
                "tts": ["provider": "stepfun"]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("stepfun", kind: .stt)

        XCTAssertTrue(saved)
        XCTAssertTrue(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
        XCTAssertFalse(requester.recorded.contains { $0.path == "/api/tools/toolsets/stt/provider" })
        let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config" }
        let writtenSection = (configPUT?.body?["config"] as? [String: Any])?["stt"] as? [String: Any]
        XCTAssertEqual(writtenSection?["provider"] as? String, "stepfun")
        XCTAssertNil(writtenSection?["use_gateway"])
        XCTAssertEqual(service.snapshot.selectedSTTProvider, "stepfun")
    }

    /// A managed-row selection on a signed-out account still saves — Hermes
    /// writes the selection and flags the missing entitlement, which Conduit
    /// surfaces as a notice instead of hiding it.
    func testManagedSelectionSurfacesNeedsAuthNoticeFromGateway() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []],
            "/api/tools/toolsets/stt/provider": ["ok": true, "needs_nous_auth": true, "feature": "stt"]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("nous", kind: .stt)

        XCTAssertTrue(saved)
        XCTAssertNotNil(service.errorMessage)
    }

    /// The managed row must fail loud when the gateway's provider endpoint is
    /// unavailable — a direct `stt.provider = "nous"` write is only valid on
    /// gateways whose endpoint translates the row, never as a fallback.
    func testManagedRowSelectionFailsLoudWithoutProviderEndpoint() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("nous", kind: .stt)

        XCTAssertFalse(saved)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// Vendor rows carry IDs that are valid config values upstream, so when
    /// the provider endpoint is unreachable their selection degrades to the
    /// legacy direct write instead of failing outright.
    func testVendorRowSelectionFallsBackToDirectConfigWriteWhenEndpointMissing() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("openai", kind: .stt)

        XCTAssertTrue(saved)
        XCTAssertTrue(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
        XCTAssertEqual(service.snapshot.selectedSTTProvider, "openai")
    }

    /// Row-backed TTS selection uses the same gateway contract on the tts
    /// toolset: the row's display name, not a Conduit-side ID.
    func testTTSRowSelectionSubmitsRowNameToGatewayEndpoint() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "local"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": [
                "providers": [
                    ["name": "Nous Subscription", "tts_provider": "openai", "requires_nous_auth": true, "managed_nous_feature": "tts", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI TTS", "tts_provider": "openai", "status": "needs_keys", "is_active": false]
                ]
            ],
            "/api/tools/toolsets/tts/provider": ["ok": true]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("nous", kind: .tts)

        XCTAssertTrue(saved)
        let providerPUT = requester.recorded.first {
            $0.method == "PUT" && $0.path == "/api/tools/toolsets/tts/provider"
        }
        XCTAssertEqual(providerPUT?.body as? [String: String], ["provider": "Nous Subscription"])
    }

    /// When the toolset provider endpoint is unavailable, the legacy vendor
    /// fallback must update the section atomically: write the vendor provider
    /// AND remove stale `use_gateway` gateway-routing intent — a leftover
    /// `use_gateway: true` would override the fresh BYOK selection on legacy
    /// runtimes.
    func testLegacyVendorFallbackRemovesStaleUseGatewayFromSTT() async throws {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["provider": "openai", "use_gateway": true],
                "tts": ["provider": "edge"]
            ],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []],
            HermesVoiceConfigurationService.configUnsetPath: ["ok": true, "removed": ["stt.use_gateway"]]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("openai", kind: .stt)

        XCTAssertTrue(saved)
        let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config" }
        let writtenSection = try XCTUnwrap((configPUT?.body?["config"] as? [String: Any])?["stt"] as? [String: Any])
        XCTAssertEqual(writtenSection["provider"] as? String, "openai")
        XCTAssertNil(writtenSection["use_gateway"])
        // Hermes' PUT keeps a key left out of it: the plugin takes it out
        // (issue 3155).
        XCTAssertEqual(requester.unsetKeys, [["stt.use_gateway"]])
        // After the save, so a save that fails leaves the old provider
        // with its routing.
        let order = requester.recorded.filter { $0.method != "GET" }.map(\.path)
        XCTAssertEqual(Array(order.suffix(2)), ["/api/config", HermesVoiceConfigurationService.configUnsetPath])
    }

    /// A plugin without the unset route (before 0.195.8) still gets the
    /// provider saved; the stale key stays, as it did before.
    func testLegacyVendorFallbackSavesTheProviderOnAPluginWithoutTheUnsetRoute() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "stepfun", "use_gateway": true], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        requester.missingRoutes = [HermesVoiceConfigurationService.configUnsetPath]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("groq", kind: .stt)

        XCTAssertTrue(saved)
        XCTAssertTrue(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// Leaving an OpenAI-compatible service takes its keys out in one
    /// request, so a failure can't leave its address without its key.
    func testClearingSeveralKeysIsOneRequestAndAllOrNothing() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["tts": ["provider": "openai", "openai": ["base_url": "https://api.fish.audio/compat/v1", "voice": "v1"]]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()
        let keys = VoiceSettingsView.compatibleServiceKeys

        let cleared = await service.clear(keys: keys)

        XCTAssertTrue(cleared)
        XCTAssertEqual(requester.unsetKeys, [keys])
        XCTAssertNil(service.snapshot.values["tts.openai.base_url"])

        let old = MockVoiceConfigurationRequester()
        old.routes = requester.routes
        old.missingRoutes = [HermesVoiceConfigurationService.configUnsetPath]
        let oldService = HermesVoiceConfigurationService(requester: old, profile: "default")
        await oldService.reload()
        let kept = await oldService.clear(keys: keys)
        XCTAssertFalse(kept)
        XCTAssertNotNil(oldService.errorMessage)
        XCTAssertFalse(old.recorded.contains { $0.method == "PUT" })
    }

    func testLegacyVendorFallbackRemovesStaleUseGatewayFromTTS() async throws {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["provider": "local"],
                "tts": ["provider": "openai", "use_gateway": true]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": [
                "providers": [
                    ["name": "Nous Subscription", "tts_provider": "openai", "requires_nous_auth": true, "managed_nous_feature": "tts", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI TTS", "tts_provider": "openai", "status": "needs_keys", "is_active": false]
                ]
            ]
        ]
        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("openai", kind: .tts)

        XCTAssertTrue(saved)
        let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config" }
        let writtenSection = try XCTUnwrap((configPUT?.body?["config"] as? [String: Any])?["tts"] as? [String: Any])
        XCTAssertEqual(writtenSection["provider"] as? String, "openai")
        XCTAssertNil(writtenSection["use_gateway"])
    }

    /// If the legacy fallback's config PUT itself fails, the selection fails
    /// loudly with an error message and nothing is reported as saved.
    func testLegacyVendorFallbackFailsLoudWhenConfigPutFails() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Nous Subscription", "status": "needs_auth", "is_active": false],
                    ["name": "OpenAI", "status": "ready", "is_active": true]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        requester.failingPUTPaths = ["/api/config"]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("openai", kind: .stt)

        XCTAssertFalse(saved)
        XCTAssertTrue(service.errorMessage?.hasPrefix("Could not save stt.provider") ?? false)
    }

    /// Managed Nous identity is structural, not label-based: a managed row
    /// with an unfamiliar display name must still fail closed when the
    /// toolset provider endpoint is unavailable — never raw-write "nous"
    /// through the legacy config fallback.
    func testManagedNousRowWithUnfamiliarDisplayNameFailsClosed() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": [
                "providers": [
                    ["name": "Managed Speech", "managed_nous_feature": "stt", "stt_provider": "openai", "status": "needs_auth", "is_active": false]
                ]
            ],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let nousRow = service.snapshot.sttProviders.first { $0.descriptor.id == "nous" }?.readiness
        XCTAssertEqual(nousRow?.displayName, "Managed Speech")
        XCTAssertEqual(nousRow?.isManagedNous, true)

        let saved = await service.saveProvider("nous", kind: .stt)

        XCTAssertFalse(saved)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// A gateway whose toolset readiness endpoints are entirely unavailable
    /// still exposes Hermes transcription once the profile config loads —
    /// the readiness surface missing is a diagnostics limitation, not a
    /// transcription capability limitation.
    func testReloadCapabilitySurvivesUnavailableToolsetReadinessEndpoint() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "edge"]]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        await service.reload()

        XCTAssertTrue(service.snapshot.capability.supportsTranscription)
        XCTAssertNotEqual(
            service.snapshot.capability.unavailableReason,
            "This Hermes gateway does not provide voice endpoints. Text chat remains available."
        )
    }

    // MARK: - TTS provider configuration parity (custom OpenAI-compatible endpoints)

    /// Upstream reads `tts.openai.base_url` (tools/tts_tool_openai.py: the
    /// config override beats the managed-gateway default) and accepts
    /// `tts.openai.speed` clamped to 0.25–4.0. `tts.openai.instruction` is
    /// never read upstream — speaking style arrives only through the
    /// per-request TTS tool parameter — so the editor must not offer it.
    /// The upstream-supported keys stay singular: no duplicate editors.
    func testOpenAITTSExposesBaseURLAndSpeedWithoutDeadInstructionKey() {
        let fields = VoiceConfigurationParser.typedFields(id: "openai", kind: .tts)
        XCTAssertEqual(fields.first { $0.key == "tts.openai.base_url" }?.kind, .text)
        let speed = fields.first { $0.key == "tts.openai.speed" }
        XCTAssertEqual(speed?.kind, .decimal)
        XCTAssertEqual(speed?.numericRange, 0.25...4.0)
        XCTAssertFalse(fields.contains { $0.key == "tts.openai.instruction" })
        XCTAssertEqual(fields.count, Set(fields.map(\.key)).count)
        XCTAssertTrue(fields.contains { $0.key == "tts.openai.model" })
        XCTAssertTrue(fields.contains { $0.key == "tts.openai.voice" })
        XCTAssertTrue(fields.contains { $0.key == "tts.openai.language" })
    }

    /// The managed Nous TTS route shares the vendor config section upstream,
    /// so its editors carry the same endpoint keys and the same dead-key
    /// exclusion.
    func testManagedNousTTSEditorsShareOpenAIEndpointKeys() {
        let fields = VoiceConfigurationParser.typedFields(id: "nous", kind: .tts)
        XCTAssertTrue(fields.contains { $0.key == "tts.openai.base_url" })
        XCTAssertTrue(fields.contains { $0.key == "tts.openai.speed" })
        XCTAssertFalse(fields.contains { $0.key == "tts.openai.instruction" })
    }

    /// Upstream clamps OpenAI speech speed into [0.25, 4.0]
    /// (`max(0.25, min(4.0, speed))`) and reads the stored value with
    /// `float(config.get("speed", default))`, so an absent key restores
    /// the default while a stored empty string would be a parse error.
    /// Conduit therefore accepts empty/whitespace as a clear (removal),
    /// accepts comma-decimal input, and rejects malformed or out-of-range
    /// non-empty values instead of silently letting upstream clamp them.
    func testOpenAISpeedValidationAcceptsClearAndRejectsInvalidValues() {
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "1", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "0.25", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "4.0", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "0,25", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "   ", key: "tts.openai.speed"))
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "", key: "tts.openai.base_url"))
        XCTAssertNotNil(VoiceConfigurationParser.validationMessage(for: "0.1", key: "tts.openai.speed"))
        XCTAssertNotNil(VoiceConfigurationParser.validationMessage(for: "4.5", key: "tts.openai.speed"))
        XCTAssertNotNil(VoiceConfigurationParser.validationMessage(for: "0,1", key: "tts.openai.speed"))
        XCTAssertNotNil(VoiceConfigurationParser.validationMessage(for: "fast", key: "tts.openai.speed"))
    }

    /// Clearing speed (empty or whitespace-only) removes the override key
    /// from the profile config — upstream's `.get("speed", default)`
    /// fallback then applies — and the snapshot no longer carries the key.
    func testClearingOpenAISpeedRemovesTheOverride() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai", "openai": ["speed": 1.5, "voice": "alloy"]]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true, "removed": ["tts.openai.speed"]]

        let saved = await service.save(value: "  ", for: "tts.openai.speed")

        XCTAssertTrue(saved)
        // Hermes' PUT would merge the key back in, so the plugin takes it
        // out and nothing is PUT (issue 3155).
        XCTAssertEqual(requester.unsetKeys, [["tts.openai.speed"]])
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
        XCTAssertNil(service.snapshot.values["tts.openai.speed"])
    }

    /// Locale canonicalization is scoped to the validated ranged decimal:
    /// an unrelated non-ranged decimal value such as a StepFun sample rate
    /// of "24,000" must pass through untouched. Text overrides persist
    /// trimmed (pasted padding never reaches Hermes) while interior
    /// whitespace stays verbatim.
    func testCommaCanonicalizationDoesNotRewriteUnrangedDecimalFields() {
        XCTAssertEqual(
            VoiceConfigurationParser.storedValue(for: "1,5", key: "tts.openai.speed"),
            "1.5"
        )
        XCTAssertEqual(
            VoiceConfigurationParser.storedValue(for: "24,000", key: "tts.stepfun.sample_rate"),
            "24,000"
        )
        XCTAssertNil(VoiceConfigurationParser.validationMessage(for: "24,000", key: "tts.stepfun.sample_rate"))
        XCTAssertEqual(
            VoiceConfigurationParser.storedValue(for: "  https://host/v1  ", key: "tts.openai.base_url"),
            "https://host/v1"
        )
        XCTAssertEqual(
            VoiceConfigurationParser.storedValue(for: "  alloy  voice  ", key: "tts.elevenlabs.voice_id"),
            "alloy  voice"
        )
    }

    /// Comma-decimal input from locale decimal pads is canonicalized to the
    /// "." form Hermes parses with float().
    func testSavingCommaDecimalSpeedIsCanonicalizedForHermes() async throws {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai"]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.save(value: "1,5", for: "tts.openai.speed")

        XCTAssertTrue(saved)
        let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config" }
        let openai = try XCTUnwrap(
            ((configPUT?.body?["config"] as? [String: Any])?["tts"] as? [String: Any])?["openai"] as? [String: Any]
        )
        XCTAssertEqual(openai["speed"] as? String, "1.5")
        XCTAssertEqual(service.snapshot.values["tts.openai.speed"], "1.5")
    }

    /// The save path must refuse an out-of-range speed before any config
    /// write reaches the gateway.
    func testSavingOutOfRangeOpenAISpeedIsRejectedBeforeConfigWrite() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true, "provider": "openai"], "tts": ["provider": "openai"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.save(value: "9", for: "tts.openai.speed")

        XCTAssertFalse(saved)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// A configured custom endpoint parses into the snapshot values and the
    /// OpenAI provider's editable fields.
    func testConfiguredOpenAIBaseURLParsesIntoSnapshotAndFields() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai", "openai": ["base_url": "https://tts.example.com/v1", "speed": 1.5]]
            ],
            sttReadiness: ["providers": []],
            ttsReadiness: ["providers": [["name": "OpenAI TTS", "tts_provider": "openai", "status": "ready", "is_active": true]]],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.values["tts.openai.base_url"], "https://tts.example.com/v1")
        XCTAssertEqual(snapshot.values["tts.openai.speed"], "1.5")
        let openai = snapshot.ttsProviders.first { $0.descriptor.id == "openai" }
        XCTAssertTrue(openai?.fields.contains { $0.key == "tts.openai.base_url" } ?? false)
        XCTAssertTrue(openai?.fields.contains { $0.key == "tts.openai.speed" } ?? false)
    }

    /// Field saves send the exact dotted key alone, under the profile's
    /// request scope: Hermes merges it over the file, and the rest of the
    /// document would put back another client's save (issue 5282).
    func testSavingOpenAIBaseURLWritesProfileScopedConfigKey() async throws {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config?profile=research": [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai", "openai": ["voice": "alloy"]]
            ],
            "/api/tools/toolsets/stt/config?profile=research": ["providers": []],
            "/api/tools/toolsets/tts/config?profile=research": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "research")
        await service.reload()

        let saved = await service.save(value: "https://tts.example.com/v1", for: "tts.openai.base_url")

        XCTAssertTrue(saved)
        let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config?profile=research" }
        let tts = try XCTUnwrap((configPUT?.body?["config"] as? [String: Any])?["tts"] as? [String: Any])
        let openai = try XCTUnwrap(tts["openai"] as? [String: Any])
        XCTAssertEqual(openai["base_url"] as? String, "https://tts.example.com/v1")
        XCTAssertEqual(Array(openai.keys), ["base_url"])
        XCTAssertEqual(Array(tts.keys), ["openai"])
        XCTAssertEqual((configPUT?.body?["config"] as? [String: Any]).map { Array($0.keys) }, ["tts"])
        XCTAssertEqual(service.snapshot.values["tts.openai.base_url"], "https://tts.example.com/v1")
    }

    /// Clearing a text override REMOVES the key from the profile config
    /// rather than writing an empty string: Hermes reads provider keys with
    /// `config.get(key, default)`, which only applies the default when the
    /// key is absent — a stored "" would be used verbatim and break
    /// synthesis. Removal is behavior-identical for keys upstream treats as
    /// unset when empty (`base_url`'s falsy-or chains).
    func testClearingOpenAIBaseURLRemovesTheOverride() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai", "openai": ["base_url": "https://tts.example.com/v1", "voice": "alloy"]]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()
        XCTAssertEqual(service.snapshot.values["tts.openai.base_url"], "https://tts.example.com/v1")

        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true, "removed": ["tts.openai.base_url"]]

        // Whitespace-only input is a clear, never a persisted override.
        let saved = await service.save(value: "   ", for: "tts.openai.base_url")

        XCTAssertTrue(saved)
        // Only that key is named, so unrelated provider values stay.
        XCTAssertEqual(requester.unsetKeys, [["tts.openai.base_url"]])
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
        XCTAssertNil(service.snapshot.values["tts.openai.base_url"])
    }

    /// Clearing the ElevenLabs voice override removes `voice_id` entirely
    /// (upstream reads it with `.get(key, DEFAULT)`; the plugin prunes the
    /// provider section it leaves empty), and leaves the snapshot
    /// consistent with an absent override.
    func testClearingElevenLabsVoiceIDRemovesTheOverride() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "local"],
                "tts": ["provider": "elevenlabs", "elevenlabs": ["voice_id": "custom-voice"]]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        requester.routes[HermesVoiceConfigurationService.configUnsetPath] = ["ok": true, "removed": ["tts.elevenlabs.voice_id"]]

        let saved = await service.save(value: "", for: "tts.elevenlabs.voice_id")

        XCTAssertTrue(saved)
        XCTAssertEqual(requester.unsetKeys, [["tts.elevenlabs.voice_id"]])
        XCTAssertNil(service.snapshot.values["tts.elevenlabs.voice_id"])
    }

    /// A plugin before 0.195.8 has no route that takes a key out, and
    /// Hermes' own save would keep it: the clear fails and says to update
    /// the plugin, rather than showing a field cleared that isn't
    /// (issue 3155).
    func testClearingOnAPluginWithoutTheRouteAsksForAnUpdate() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "local"],
                "tts": ["provider": "openai", "openai": ["voice": "nova"]]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        requester.missingRoutes = [HermesVoiceConfigurationService.configUnsetPath]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.save(value: "", for: "tts.openai.voice")

        XCTAssertFalse(saved)
        XCTAssertEqual(service.errorMessage, "Update the Conduit plugin on your Hermes host to clear this setting.")
        XCTAssertFalse(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
        XCTAssertEqual(service.snapshot.values["tts.openai.voice"], "nova")
    }

    /// A value the plugin reads (the speech server's, Local Live's fast
    /// model and its key) is cleared as "" in Hermes' own save, which the
    /// plugin reads as unset; the unset route takes only stt and tts.
    func testClearingAValueThePluginReadsStaysInHermesSave() async throws {
        for (key, path) in [("voice.speech_server.model", ["speech_server", "model"]),
                            ("voice.local_live.front_model.api_key", ["local_live", "front_model", "api_key"]),
                            (LocalLiveFrontModelSettingsView.reasoningEffortKey, ["local_live", "front_model", "reasoning_effort"])] {
            let requester = MockVoiceConfigurationRequester()
            requester.routes = [
                "/api/config": ["voice": ["speech_server": ["model": "own"], "local_live": ["front_model": ["api_key": "sk-old"]]]],
                "/api/tools/toolsets/stt/config": ["providers": []],
                "/api/tools/toolsets/tts/config": ["providers": []]
            ]
            let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
            await service.reload()

            let saved = await service.save(value: "", for: key)

            XCTAssertTrue(saved, key)
            XCTAssertEqual(requester.unsetKeys.count, 0, key)
            let configPUT = requester.recorded.first { $0.method == "PUT" && $0.path == "/api/config" }
            var value: Any? = (configPUT?.body?["config"] as? [String: Any])?["voice"]
            for part in path { value = (value as? [String: Any])?[part] }
            XCTAssertEqual(try XCTUnwrap(value as? String, key), "", key)
        }
    }

    /// Local's fast model says how much it thinks: "" leaves it to the
    /// model, and nil is a plugin without the setting, which gets no choice.
    func testTheFastModelsThinkingIsReadFromItsStatus() {
        func effort(_ row: [String: Any]) -> String? { LocalLiveFrontModelStatus(response: row).reasoningEffort }
        XCTAssertNil(effort(["configured": true]))
        XCTAssertEqual(effort(["reasoning_effort": NSNull()]), "")
        XCTAssertEqual(effort(["reasoning_effort": "none"]), "none")
        XCTAssertEqual(effort(["reasoning_effort": " Off "]), "none")
        XCTAssertEqual(effort(["reasoning_effort": "very hard"]), "very hard")
    }

    /// Thinking offers the model's own default and four levels; one set by
    /// hand in the config is kept, in its place among them.
    func testTheFastModelsThinkingChoicesKeepALevelSetByHand() {
        func choices(_ effort: String) -> [String] {
            LocalLiveFrontModelSettingsView.thinkingChoices(keeping: effort).map(\.id)
        }
        XCTAssertEqual(choices(""), ["", "none", "low", "medium", "high"])
        XCTAssertEqual(choices("high"), ["", "none", "low", "medium", "high"])
        XCTAssertEqual(choices("minimal"), ["", "none", "minimal", "low", "medium", "high"])
        XCTAssertEqual(choices("very hard"), ["", "none", "low", "medium", "high", "very hard"])
        XCTAssertEqual(LocalLiveFrontModelSettingsView.thinkingChoices(keeping: "").map(\.title),
                       ["Model default", "Off", "Low", "Medium", "High"])
    }

    /// The plugin has the route but the removal fails: the pick says so
    /// rather than reporting it saved with the routing still there.
    func testLegacyVendorFallbackFailsWhenTheRemovalFails() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "stepfun", "use_gateway": true], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        // No answer mocked for the unset route: the request fails.
        let saved = await service.saveProvider("groq", kind: .stt)

        XCTAssertFalse(saved)
        XCTAssertEqual(service.errorMessage?.hasPrefix("Saved, but the old gateway routing (stt.use_gateway) couldn't be removed"), true)
        XCTAssertTrue(requester.recorded.contains { $0.method == "PUT" && $0.path == "/api/config" })
    }

    /// A provider save that fails leaves the stale routing where it was:
    /// the plugin is asked only after the save.
    func testLegacyVendorFallbackKeepsUseGatewayWhenTheSaveFails() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "stepfun", "use_gateway": true], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []],
            HermesVoiceConfigurationService.configUnsetPath: ["ok": true]
        ]
        requester.failingPUTPaths = ["/api/config"]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveProvider("groq", kind: .stt)

        XCTAssertFalse(saved)
        XCTAssertEqual(requester.unsetKeys.count, 0)
    }

    /// A failed clear must leave the snapshot matching the server: the
    /// in-memory values only update once the write is confirmed, so the
    /// settings UI never shows a cleared override that did not persist.
    func testFailedClearKeepsSnapshotConsistentWithServer() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": [
                "stt": ["enabled": true, "provider": "openai"],
                "tts": ["provider": "openai", "openai": ["base_url": "https://tts.example.com/v1"]]
            ],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": []]
        ]
        // No answer from the plugin's unset route: the request fails.
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.save(value: "", for: "tts.openai.base_url")

        XCTAssertFalse(saved)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertEqual(service.snapshot.values["tts.openai.base_url"], "https://tts.example.com/v1")
    }

    /// Hermes keys ElevenLabs TTS as `voice_id`/`model_id`
    /// (tools/tts_tool_providers.py) and reads `base_url` for both
    /// whole-file and streaming synthesis. The old generic
    /// `voice`/`model`/`language` keys were never read there.
    func testElevenLabsTTSFieldsTargetUpstreamKeys() {
        let fields = VoiceConfigurationParser.typedFields(id: "elevenlabs", kind: .tts)
        XCTAssertEqual(fields.first { $0.key == "tts.elevenlabs.voice_id" }?.kind, .text)
        XCTAssertEqual(fields.first { $0.key == "tts.elevenlabs.model_id" }?.kind, .text)
        XCTAssertEqual(fields.first { $0.key == "tts.elevenlabs.base_url" }?.kind, .text)
        XCTAssertFalse(fields.contains { $0.key == "tts.elevenlabs.model" })
        XCTAssertFalse(fields.contains { $0.key == "tts.elevenlabs.voice" })
        XCTAssertFalse(fields.contains { $0.key == "tts.elevenlabs.language" })
        XCTAssertFalse(fields.contains { $0.key == "tts.elevenlabs.instruction" })
    }

    /// Each built-in voice offers only the keys Hermes reads for it: xAI,
    /// Mistral and MiniMax take `voice_id`, and a voice saved as `voice`
    /// there saved and changed nothing (issue 5525).
    func testBuiltInVoicesOfferOnlyTheKeysHermesReads() {
        let expected: [String: [String]] = [
            "edge": ["tts.edge.voice"],
            "xai": ["tts.xai.voice_id", "tts.xai.language"],
            "mistral": ["tts.mistral.model", "tts.mistral.voice_id"],
            "minimax": ["tts.minimax.model", "tts.minimax.voice_id"],
            "gemini": ["tts.gemini.model", "tts.gemini.voice"],
            "deepinfra": ["tts.deepinfra.model", "tts.deepinfra.voice"],
            "kittentts": ["tts.kittentts.model", "tts.kittentts.voice"],
            "neutts": ["tts.neutts.model"],
            "piper": ["tts.piper.voice"]
        ]
        for (id, keys) in expected {
            XCTAssertEqual(VoiceConfigurationParser.typedFields(id: id, kind: .tts).map(\.key), keys, id)
        }
        XCTAssertEqual(
            VoiceConfigurationParser.typedFields(id: "xai", kind: .stt).map(\.key),
            ["stt.xai.model", "stt.xai.language"]
        )
    }

    /// Hermes trims and lowercases the voice provider it's set to, so one typed
    /// into the config as XAI is the xAI row, with its fields.
    func testAProviderTypedInCapitalsIsTheOneHermesReads() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: ["tts": ["provider": " XAI "]],
            sttReadiness: nil, ttsReadiness: nil, environment: nil, ttsToolsetConfigAvailable: false
        )
        XCTAssertEqual(snapshot.selectedTTSProvider, "xai")
        XCTAssertEqual(snapshot.ttsProviders.map(\.descriptor.id), ["xai"])
        XCTAssertEqual(snapshot.ttsProviders.first?.fields.first?.key, "tts.xai.voice_id")
    }

    /// A provider that runs the user's own command is read from
    /// `<kind>.providers.<name>`, or `<kind>.<name>` without one there.
    func testACommandProvidersFieldsAreSavedWhereHermesReadsThem() {
        let config: [String: Any] = [
            "tts": ["provider": "kokoro",
                    "providers": ["kokoro": ["type": "command", "command": "say {input_path}"],
                                  "xai": ["command": "ignored"]],
                    "older": ["command": "say {input_path}"],
                    "acme_voice": ["voice": "a"]],
            "stt": ["providers": ["mine": ["command": "hear {input_path}"]]]
        ]
        func keys(_ id: String, _ kind: VoiceProviderDescriptor.Kind) -> [String] {
            VoiceConfigurationParser.typedFields(id: id, kind: kind, config: config).map(\.key)
        }
        XCTAssertEqual(keys("kokoro", .tts), ["tts.providers.kokoro.model", "tts.providers.kokoro.voice"])
        XCTAssertEqual(keys("older", .tts), ["tts.older.model", "tts.older.voice"])
        XCTAssertEqual(keys("mine", .stt), ["stt.providers.mine.model", "stt.providers.mine.language"])
        // Hermes' own names never mean a command, and a plugin's keeps its section.
        XCTAssertEqual(keys("xai", .tts), ["tts.xai.voice_id", "tts.xai.language"])
        XCTAssertTrue(keys("acme_voice", .tts).contains("tts.acme_voice.voice"))

        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil, config: config, sttReadiness: nil, ttsReadiness: nil,
            environment: nil, ttsToolsetConfigAvailable: false
        )
        XCTAssertEqual(
            snapshot.ttsProviders.first { $0.descriptor.id == "kokoro" }?.fields.map(\.key),
            ["tts.providers.kokoro.model", "tts.providers.kokoro.voice"]
        )
    }

    /// Provider-specific editors stay scoped: openai/elevenlabs fields must
    /// not leak into other providers' editors, and unknown providers keep
    /// the full generic surface (plugin configs live in their own sections
    /// upstream).
    func testProviderSpecificFieldsStayScopedToTheirProvider() {
        for id in ["stepfun", "xiaomi_mimo", "acme_voice"] {
            let fields = VoiceConfigurationParser.typedFields(id: id, kind: .tts)
            XCTAssertFalse(fields.contains { $0.key == "tts.openai.base_url" }, id)
            XCTAssertFalse(fields.contains { $0.key == "tts.openai.speed" }, id)
            XCTAssertFalse(fields.contains { $0.key == "tts.elevenlabs.base_url" }, id)
            XCTAssertTrue(fields.allSatisfy { $0.key.hasPrefix("tts.\(id).") }, id)
        }
        let unknown = VoiceConfigurationParser.typedFields(id: "acme_voice", kind: .tts)
        XCTAssertTrue(unknown.contains { $0.key == "tts.acme_voice.model" })
        XCTAssertTrue(unknown.contains { $0.key == "tts.acme_voice.language" })
        XCTAssertTrue(unknown.contains { $0.key == "tts.acme_voice.voice" })
        XCTAssertTrue(unknown.contains { $0.key == "tts.acme_voice.instruction" })
    }

    /// Streaming labels require positive evidence: a provider Conduit has no
    /// catalog entry for must not be labeled streaming-capable.
    func testUnknownTTSProviderDoesNotClaimStreamingCapability() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: ["stt": ["enabled": true, "provider": "local"], "tts": ["provider": "acme_voice"]],
            sttReadiness: ["providers": []],
            ttsReadiness: ["providers": [["name": "Acme Voice", "tts_provider": "acme_voice", "status": "ready", "is_active": true]]],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        let unknown = snapshot.ttsProviders.first { $0.descriptor.id == "acme_voice" }
        XCTAssertEqual(unknown?.descriptor.displayName, "Acme Voice")
        XCTAssertFalse(unknown?.descriptor.supportsStreaming ?? true)
    }

    /// Known streaming capability is catalogued from upstream evidence
    /// (StreamingTTSProvider registrations: elevenlabs, openai, gemini,
    /// xai) — and the claim stays attached to the right kind.
    func testKnownStreamingTTSProvidersCarryPositiveEvidence() {
        for id in ["elevenlabs", "xai", "gemini"] {
            XCTAssertEqual(VoiceConfigurationParser.catalogDescriptor(id: id, kind: .tts)?.supportsStreaming, true, id)
        }
        XCTAssertEqual(VoiceConfigurationParser.catalogDescriptor(id: "elevenlabs", kind: .stt)?.supportsStreaming, false)
    }

    /// `stt.streaming` is Hermes' live speech-to-text switch; off unless set.
    func testLiveTranscriptionReadsSTTStreaming() {
        func snapshot(_ stt: [String: Any]) -> VoiceConfigurationSnapshot {
            VoiceConfigurationParser.parse(
                profile: "default", schema: nil,
                config: ["stt": stt, "tts": [String: Any]()],
                sttReadiness: nil, ttsReadiness: nil, environment: nil,
                ttsToolsetConfigAvailable: false
            )
        }
        XCTAssertFalse(snapshot([:]).liveTranscription)
        XCTAssertTrue(snapshot(["streaming": true]).liveTranscription)
        XCTAssertFalse(snapshot(["streaming": false]).liveTranscription)
    }

    /// The voice reply model is Hermes' `auxiliary.voice_chat` row; a Hermes
    /// without it hides the setting.
    func testVoiceReplyModelReadsAndWritesTheVoiceChatSlot() {
        let response: [String: Any] = ["tasks": [
            ["task": "vision", "provider": "auto", "model": ""],
            ["task": "voice_chat", "provider": "openrouter", "model": "fast/model", "reasoning_effort": "none"]
        ]]
        XCTAssertEqual(
            VoiceReplyModelSetting(auxiliaryResponse: response),
            VoiceReplyModelSetting(provider: "openrouter", model: "fast/model", reasoningEffort: "none")
        )
        XCTAssertNil(VoiceReplyModelSetting(auxiliaryResponse: ["tasks": [["task": "vision"]]]))
        let inherited = VoiceReplyModelSetting(auxiliaryResponse: ["tasks": [
            ["task": "voice_chat", "provider": "auto", "model": "", "reasoning_effort": NSNull()]
        ]])
        XCTAssertNotNil(inherited)
        XCTAssertNil(inherited?.reasoningEffort)

        let body = VoiceReplyModelSetting(provider: "auto", model: "", reasoningEffort: nil).assignmentBody(profile: "work")
        XCTAssertEqual(body["scope"] as? String, "auxiliary")
        XCTAssertEqual(body["task"] as? String, "voice_chat")
        XCTAssertEqual(body["provider"] as? String, "auto")
        XCTAssertEqual(body["model"] as? String, "")
        XCTAssertTrue(body["reasoning_effort"] is NSNull)
        XCTAssertEqual(body["profile"] as? String, "work")
        XCTAssertEqual(
            VoiceReplyModelSetting(provider: "openrouter", model: "fast/model", reasoningEffort: "low")
                .assignmentBody(profile: "default")["reasoning_effort"] as? String,
            "low"
        )
    }

    /// STT suggestions mirror upstream `STT_MODEL_CATALOG`: local `turbo`
    /// is offered, Groq's retired distil model is gone, and Mistral, xAI
    /// and ElevenLabs list their models.
    func testSTTModelSuggestionsMatchHermesCatalog() {
        let expected: [String: [String]] = [
            "local": ["base", "tiny", "small", "medium", "large-v3", "turbo"],
            "groq": ["whisper-large-v3-turbo", "whisper-large-v3"],
            "openai": ["whisper-1", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "gpt-transcribe"],
            "mistral": ["voxtral-mini-latest", "voxtral-mini-2602"],
            "xai": ["grok-voice-transcribe-2.0", "grok-voice-transcribe-1.0"],
            "elevenlabs": ["scribe_v2", "scribe_v1"]
        ]
        for (id, models) in expected {
            XCTAssertEqual(VoiceConfigurationParser.catalogDescriptor(id: id, kind: .stt)?.models, models, id)
        }
    }

    /// Profiles configured before the ElevenLabs key fix may still carry the
    /// legacy `voice`/`model`/`language` values. They stay visible in the
    /// parsed values (so nothing is silently dropped), but no editor is
    /// offered because upstream never reads them.
    func testLegacyElevenLabsKeysRemainParsedWithoutEditors() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: [
                "stt": ["enabled": true, "provider": "local"],
                "tts": [
                    "provider": "elevenlabs",
                    "elevenlabs": ["voice": "legacy-voice", "model": "legacy-model", "voice_id": "current-voice"]
                ]
            ],
            sttReadiness: ["providers": []],
            ttsReadiness: ["providers": [["name": "ElevenLabs", "tts_provider": "elevenlabs", "status": "ready", "is_active": true]]],
            environment: [:],
            ttsToolsetConfigAvailable: true
        )

        XCTAssertEqual(snapshot.values["tts.elevenlabs.voice"], "legacy-voice")
        XCTAssertEqual(snapshot.values["tts.elevenlabs.model"], "legacy-model")
        let elevenlabs = snapshot.ttsProviders.first { $0.descriptor.id == "elevenlabs" }
        XCTAssertFalse(elevenlabs?.fields.contains { $0.key == "tts.elevenlabs.voice" } ?? true)
        XCTAssertFalse(elevenlabs?.fields.contains { $0.key == "tts.elevenlabs.model" } ?? true)
        XCTAssertTrue(elevenlabs?.fields.contains { $0.key == "tts.elevenlabs.voice_id" } ?? false)
    }
}

// MARK: - API keys shown where a voice provider is turned on

extension HermesVoiceConfigurationServiceTests {
    func testEveryEnvironmentRowKeepsOnlyItsMaskedValue() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: ["stt": [String: Any](), "tts": [String: Any]()],
            sttReadiness: nil, ttsReadiness: nil,
            environment: [
                "GEMINI_API_KEY": ["is_set": true, "redacted_value": "AIza...wxyz", "description": "Google key"],
                "XAI_API_KEY": ["is_set": false, "redacted_value": NSNull()],
                "MIMO_API_KEY": ["is_set": true, "redacted_value": "mi…123"],
                "STEPFUN_API_KEY": ["is_set": true, "redacted_value": "short1"]
            ],
            ttsToolsetConfigAvailable: false
        )

        XCTAssertTrue(snapshot.environmentLoaded)
        XCTAssertEqual(snapshot.environment["GEMINI_API_KEY"]?.redactedValue, "AIza...wxyz")
        XCTAssertEqual(snapshot.environment["XAI_API_KEY"]?.isSet, false)
        XCTAssertNil(snapshot.environment["XAI_API_KEY"]?.redactedValue)
        XCTAssertEqual(snapshot.credentials.first { $0.key == "MIMO_API_KEY" }?.redactedValue, "mi…123")
        // A short value with no mask could be the whole key.
        XCTAssertNil(snapshot.environment["STEPFUN_API_KEY"]?.redactedValue)
    }

    func testMissingEnvironmentIsNotReadAsUnset() {
        let snapshot = VoiceConfigurationParser.parse(
            profile: "default", schema: nil,
            config: ["stt": [String: Any](), "tts": [String: Any]()],
            sttReadiness: nil, ttsReadiness: nil, environment: nil,
            ttsToolsetConfigAvailable: false
        )

        XCTAssertFalse(snapshot.environmentLoaded)
        XCTAssertTrue(snapshot.environment.isEmpty)
    }

    func testConfiguredCredentialFollowsTheHostOrder() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "openai"], "tts": ["provider": "openai"]],
            "/api/env": [
                "GEMINI_API_KEY": ["is_set": false],
                "GOOGLE_API_KEY": ["is_set": true, "redacted_value": "AIza...abcd"]
            ]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        await service.reload()

        XCTAssertEqual(service.configuredCredential(among: ["GEMINI_API_KEY", "GOOGLE_API_KEY"])?.key, "GOOGLE_API_KEY")
        XCTAssertEqual(service.configuredCredential(among: ["GEMINI_API_KEY", "GOOGLE_API_KEY"])?.redactedValue, "AIza...abcd")
        XCTAssertNil(service.configuredCredential(among: ["XAI_API_KEY"]))
    }

    func testReadinessKnowsAKeyTheEnvironmentDoesNot() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "openai"], "tts": ["provider": "openai"]],
            "/api/tools/toolsets/tts/config": ["providers": [[
                "tts_provider": "openai", "status": "ready", "is_active": true,
                "env_vars": [["key": "VOICE_TOOLS_OPENAI_KEY", "is_set": true, "prompt": "OpenAI key"]]
            ]]],
            "/api/env": ["VOICE_TOOLS_OPENAI_KEY": ["is_set": false]]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        await service.reload()

        XCTAssertEqual(service.credential("VOICE_TOOLS_OPENAI_KEY")?.isSet, true)
    }

    func testAddingAKeyWritesItToTheProfileEnvironment() async throws {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "openai"], "tts": ["provider": "openai"]],
            "/api/env": ["XAI_API_KEY": ["is_set": false]]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveCredential("  xai-secret  ", key: "XAI_API_KEY")

        XCTAssertTrue(saved)
        let put = try XCTUnwrap(requester.recorded.first { $0.method == "PUT" })
        XCTAssertEqual(put.path, "/api/env")
        XCTAssertEqual(put.body?["key"] as? String, "XAI_API_KEY")
        XCTAssertEqual(put.body?["value"] as? String, "xai-secret")
        XCTAssertFalse(requester.recorded.contains { $0.path.contains("reveal") })
    }
}

extension HermesVoiceConfigurationServiceTests {
    func testKeySaveFailsWhenHermesAnswersWithAnError() async {
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["provider": "openai"], "tts": ["provider": "openai"]],
            "/api/env": ["error": "Unknown key", "XAI_API_KEY": ["is_set": false]]
        ]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")
        await service.reload()

        let saved = await service.saveCredential("xai-secret", key: "XAI_API_KEY")

        XCTAssertFalse(saved)
        XCTAssertNotEqual(service.credential("XAI_API_KEY")?.isSet, true)
        XCTAssertNotNil(service.errorMessage)
    }
}

extension HermesVoiceConfigurationServiceTests {
    func testProviderKeysThatShareAFallbackBecomeOneRowWritingTheFirst() {
        let groups = VoiceSettingsView.keyGroups([
            .init(key: "OPENAI_API_KEY", isSet: true, description: "OpenAI key"),
            .init(key: "VOICE_TOOLS_OPENAI_KEY", isSet: false, description: "VOICE_TOOLS_OPENAI_KEY"),
            .init(key: "STEPFUN_API_KEY", isSet: false, description: "STEPFUN_API_KEY")
        ])

        XCTAssertEqual(groups.map(\.keys), [["VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY"], ["STEPFUN_API_KEY"]])
        XCTAssertEqual(groups.first?.note, "OpenAI key")
        XCTAssertNil(groups.last?.note)
    }

    func testAGroupKeepsTheFirstUsefulNote() {
        let groups = VoiceSettingsView.keyGroups([
            .init(key: "VOICE_TOOLS_OPENAI_KEY", isSet: false, description: "VOICE_TOOLS_OPENAI_KEY"),
            .init(key: "OPENAI_API_KEY", isSet: true, description: "OpenAI API key")
        ])

        XCTAssertEqual(groups, [.init(keys: ["VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY"], note: "OpenAI API key")])
    }

    func testMiniCPMPresetAndOmniLocalLiveSettingsParseAndSaveExplicitly() async throws {
        let presets = SpeechServerPreset.list(response: [
            "presets": [[
                "id": "minicpm-o-realtime",
                "name": "MiniCPM-o 5.5 Realtime",
                "url_hint": "ws://192.168.1.20:8000/v1/realtime",
                "model": "minicpm-o5-5-realtime",
                "needs_key": false,
                "drive_turns": false,
                "own_model": true,
                "protocol": "map.realtime",
                "video": true,
            ]]
        ])
        let preset = try XCTUnwrap(presets.first)
        XCTAssertTrue(preset.ownModel)
        XCTAssertEqual(preset.protocolName, "map.realtime")
        XCTAssertTrue(preset.video)

        let voiceStatus = SpeechServerVoiceStatus(
            response: [
                "available": true,
                "omni_direct": true,
                "video": true,
                "omni": [
                    "audio_input": true,
                    "vision": true,
                    "speech_url": "http://192.168.1.20:8011/v1",
                    "speech_model": "minicpm-o-5.5-speech",
                    "speech_voice": "default",
                    "speech_available": true,
                ],
                "front_model": [
                    "configured": true,
                    "available": true,
                    "base_url": "http://192.168.1.20:8010/v1",
                    "model": "minicpm-o-5.5",
                    "has_key": false,
                ],
            ],
            dashboardBaseURL: "https://hermes.local"
        )
        XCTAssertTrue(voiceStatus.omniDirect)
        XCTAssertTrue(voiceStatus.video)
        XCTAssertEqual(voiceStatus.omni?.audioInput, true)
        XCTAssertEqual(voiceStatus.omni?.vision, true)
        XCTAssertEqual(voiceStatus.omni?.speechURL, "http://192.168.1.20:8011/v1")

        let requester = MockVoiceConfigurationRequester()
        requester.routes = ["/api/config": ["voice": [String: Any]()]]
        let service = HermesVoiceConfigurationService(requester: requester, profile: "default")

        let scope = HermesVoiceConfigurationService.VideoScope(bridge: ObjectIdentifier(requester), profile: "default")
        var protectedReads = 0
        requester.onGET = { path in
            if path == "/api/config" {
                XCTAssertEqual(HermesVoiceConfigurationService.videoWrites[scope], 1)
                protectedReads += 1
            }
        }
        let savedPreset = await service.saveSpeechServer(
            names: ["model": "minicpm-o5-5-realtime"],
            drivesTurns: false,
            ownModel: true,
            protocolName: "map.realtime",
            video: true
        )
        XCTAssertTrue(savedPreset)

        // Turning omni switches off and clearing speech_url writes explicit false and "" (issue 3153).
        let savedOmni = await service.saveLocalLiveFrontOmni(audioInput: false, vision: false, speechURL: "  ")
        XCTAssertTrue(savedOmni)
        XCTAssertEqual(protectedReads, 2)
        XCTAssertNil(HermesVoiceConfigurationService.videoWrites[scope])

        let puts = requester.recorded.filter { $0.method == "PUT" && $0.path == "/api/config" }
        XCTAssertEqual(puts.count, 2)
        let speechPut = ((puts[0].body?["config"] as? [String: Any])?["voice"] as? [String: Any])?["speech_server"] as? [String: Any]
        XCTAssertEqual(speechPut?["own_model"] as? Bool, true)
        XCTAssertEqual(speechPut?["protocol"] as? String, "map.realtime")
        XCTAssertEqual(speechPut?["video"] as? Bool, true)

        let omniPut = (((puts[1].body?["config"] as? [String: Any])?["voice"] as? [String: Any])?["local_live"] as? [String: Any])?["front_model"] as? [String: Any]
        XCTAssertEqual(omniPut?["audio_input"] as? Bool, false)
        XCTAssertEqual(omniPut?["vision"] as? Bool, false)
        XCTAssertEqual(omniPut?["speech_url"] as? String, "")
    }
}

@MainActor
final class MockVoiceConfigurationRequester: VoiceConfigurationRequesting {
    var routes: [String: [String: Any]] = [:]
    /// Paths whose PUT requests must fail (route-missing already fails GETs
    /// and PUTs alike; this simulates a read-succeeds/write-fails gateway).
    var failingPUTPaths: Set<String> = []
    /// Paths whose GET requests fail while their PUTs answer.
    var failingGETPaths: Set<String> = []
    /// Paths whose next GET fails once, then answers.
    var failingGETPathsOnce: Set<String> = []
    /// Paths Hermes answers 404 for, as a Hermes without those routes does.
    var missingRoutes: Set<String> = []
    private(set) var recorded: [(path: String, method: String, body: [String: Any]?)] = []
    /// The keys each request to the plugin's unset route named.
    var unsetKeys: [[String]] {
        recorded.filter { $0.method == "POST" && $0.path == HermesVoiceConfigurationService.configUnsetPath }
            .map { $0.body?["keys"] as? [String] ?? [] }
    }
    /// Runs as each GET goes out, before it answers.
    var onGET: ((String) async -> Void)?

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        recorded.append((path: path, method: method, body: body))
        if method == "GET", let onGET { await onGET(path) }
        if method == "PUT", failingPUTPaths.contains(path) {
            throw DashboardTicketBridgeError.requestFailed("Mock PUT failure for \(path)")
        }
        if method == "GET", failingGETPathsOnce.remove(path) != nil {
            throw DashboardTicketBridgeError.requestFailed("Mock GET failure for \(path)")
        }
        if method == "GET", failingGETPaths.contains(path) {
            throw DashboardTicketBridgeError.requestFailed("Mock GET failure for \(path)")
        }
        if missingRoutes.contains(path) {
            throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
        }
        guard let response = routes[path] else {
            throw DashboardTicketBridgeError.requestFailed("No mock response for \(path)")
        }
        return response
    }
}
