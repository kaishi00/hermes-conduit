//
//  HermesVoiceConfigurationService.swift
//  Conduit
//
//  Profile-scoped voice configuration is intentionally kept on the Hermes
//  host. This client only reads credential metadata (set or not, and the
//  masked value Hermes shows) and submits a new value when the user
//  explicitly saves one.
//

import Combine
import Foundation

struct VoiceCredentialStatus: Equatable, Identifiable {
    let key: String
    let isSet: Bool
    let description: String
    /// Hermes' masked form ("sk-p...abcd"), shown so the user can tell
    /// which key is on the host. Never the key itself.
    var redactedValue: String? = nil

    var id: String { key }

    /// A masked value as Hermes sends it ("sk-p...abcd", or "***" for a
    /// short key). A value with no mask in it could be a whole key, so it
    /// is dropped rather than shown.
    static func maskedValue(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let masked = text.contains("…") || text.contains("...") || text.contains("*")
        return masked ? text : nil
    }
}

struct VoiceProviderReadiness: Equatable, Identifiable {
    let id: String
    let kind: VoiceProviderDescriptor.Kind
    let status: String
    let isActive: Bool
    /// The gateway's own picker row label. Provider selection is submitted
    /// under this name so Hermes — not Conduit — owns the row→config mapping.
    let displayName: String
    /// Structured marker for the managed Nous route, set once at parse time
    /// from upstream semantics (`managed_nous_feature` for the row's kind, or
    /// the legacy managed-row label). Selection writes for these rows are
    /// server-owned: when the toolset provider endpoint is unavailable they
    /// must fail closed, never fall back to a raw config write of "nous".
    let isManagedNous: Bool
    let requiredCredentials: [VoiceCredentialStatus]

    var statusLabel: String { Self.label(forStatus: status) }

    /// A readiness status as a label. Hermes sends a code ("needs_keys");
    /// one Conduit doesn't know is shown capitalized, underscores as spaces.
    static func label(forStatus status: String) -> String {
        switch status.lowercased() {
        case "ready": return AppLocalization.string("Ready")
        case "needs_keys": return AppLocalization.string("Needs an API key", table: .voice)
        case "needs_auth": return AppLocalization.string("Needs sign-in")
        case "needs_install": return AppLocalization.string("Not installed")
        default: return status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

struct VoiceTypedField: Equatable, Identifiable {
    enum Kind: Equatable { case text, decimal, choice([String]) }

    let key: String
    let label: String
    let help: String
    let kind: Kind
    let defaultValue: String
    /// Inclusive bounds for `.decimal` values when the provider documents
    /// them (Hermes clamps `tts.openai.speed` to 0.25–4.0). Out-of-range
    /// values are rejected at save time, never silently rewritten.
    var numericRange: ClosedRange<Double>?

    var id: String { key }
}

struct VoiceProviderConfiguration: Equatable, Identifiable {
    let descriptor: VoiceProviderDescriptor
    let fields: [VoiceTypedField]
    let readiness: VoiceProviderReadiness?

    var id: String { "\(descriptor.kind.rawValue).\(descriptor.id)" }
}

struct VoiceConfigurationSnapshot: Equatable {
    var profile: String
    var capability: VoiceCapabilitySnapshot
    var sttProviders: [VoiceProviderConfiguration]
    var ttsProviders: [VoiceProviderConfiguration]
    var selectedSTTProvider: String
    var selectedTTSProvider: String
    /// Values are explicit strings, never credential values.
    var values: [String: String]
    var credentials: [VoiceCredentialStatus]
    /// Every `/api/env` row Hermes reported, keyed by variable name, so a
    /// live mode's key (GEMINI_API_KEY, XAI_API_KEY…) can be shown where
    /// that mode is turned on.
    var environment: [String: VoiceCredentialStatus] = [:]
    /// False when `/api/env` didn't answer: then "not set" is unknown.
    var environmentLoaded = false
    /// `stt.streaming`: Hermes recognizes speech while the user talks
    /// (providers with a live wire), so Voice shows the words as they come.
    var liveTranscription = false

    static func unavailable(profile: String, reason: String) -> Self {
        .init(
            profile: profile,
            capability: .init(
                isGatewayConnected: false,
                supportsTranscription: false,
                supportsSpeech: false,
                unavailableReason: reason
            ),
            sttProviders: [], ttsProviders: [], selectedSTTProvider: "",
            selectedTTSProvider: "", values: [:], credentials: []
        )
    }
}

/// A small adapter protocol makes the schema/config parser deterministic in
/// tests without exposing WebKit or dashboard cookies to the view layer.
@MainActor
protocol VoiceConfigurationRequesting: AnyObject {
    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any]
}

@MainActor
extension DashboardTicketBridge: VoiceConfigurationRequesting {
    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        try await requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 12_000)
    }
}

@MainActor
final class HermesVoiceConfigurationService: ObservableObject {
    @Published private(set) var snapshot: VoiceConfigurationSnapshot
    @Published private(set) var isLoading = false
    /// Whether Hermes answered the last read: nil until one ends. Until it
    /// answers, the snapshot is the one kept on the phone, if any; a read
    /// that fails keeps what's shown (#1533).
    @Published private(set) var answered: Bool?
    @Published private(set) var errorMessage: String?
    /// The config read Hermes didn't answer last: nil until one fails and
    /// once one answers (issues 2711, 2712). The Hermes step words it
    /// with the connection as it is now (unansweredReason(hermesConnected:)).
    @Published private(set) var unansweredRead: Result<[String: Any], Error>?
    /// Why Hermes didn't answer the last read, worded for the connection
    /// as the last reload was told it.
    var unansweredReason: String? { unansweredReason(hermesConnected: hermesConnected) }
    /// Why Hermes didn't answer the last read, worded for `hermesConnected`,
    /// so a connection that drops or comes back after it failed changes
    /// what the step says.
    func unansweredReason(hermesConnected: Bool) -> String? {
        unansweredRead.map { Self.unansweredReason($0, hermesConnected: hermesConnected) }
    }
    /// The last speech server status read for this profile, for the setup step.
    @Published private(set) var speechServer: SpeechServerStatus?
    /// The last read of what the speech server needs to speak the replies,
    /// for the Assistant voice step.
    @Published private(set) var speechServerVoice: SpeechServerVoiceStatus?
    /// Local's fast model as the host last gave it, kept on the phone, for
    /// its settings to open on; a read that fails keeps it (#1533).
    private(set) var lastFrontModel: LocalLiveFrontModelStatus?
    /// Hermes' last `/api/env` answer, in memory only, never on the phone's
    /// disk: a read of it that fails keeps which keys the page showed set
    /// (#1533).
    private var lastEnvironment: [String: Any]?

    /// A read is out, or none has ended: Hermes is still to say.
    var isChecking: Bool { isLoading || answered == nil }

    /// Hermes is still to say which keys are set: `/api/env` is never
    /// kept, so a page opened on its kept answers doesn't know, and a read
    /// of it that fails leaves it unknown. A key row offers no field until
    /// it says, since a key Hermes holds would be written over unseen
    /// (#1533).
    var awaitsKeys: Bool { !snapshot.environmentLoaded }

    // Scope a save to its bridge and profile, even with another dashboard
    // on screen. Several saves can wait on the profile write queue.
    struct VideoScope: Hashable {
        let bridge: ObjectIdentifier
        let profile: String
    }
    static let videoChanged = PassthroughSubject<VideoScope, Never>()
    static private(set) var videoWrites: [VideoScope: Int] = [:]

    private func beginVideoChange(_ changesVideo: Bool) -> () -> Void {
        guard changesVideo else { return {} }
        let scope = VideoScope(bridge: ObjectIdentifier(requester), profile: profile)
        Self.videoWrites[scope, default: 0] += 1
        Self.videoChanged.send(scope)
        return {
            if let count = Self.videoWrites[scope] { Self.videoWrites[scope] = count > 1 ? count - 1 : nil }
            Self.videoChanged.send(scope)
        }
    }

    private let requester: VoiceConfigurationRequesting
    private let answers: KeptAnswers?
    let profile: String
    /// The dashboard address this phone uses, which the speech server's
    /// model address starts with. Nil when the service has no bridge.
    let dashboardBaseURL: String?
    /// The query parameter naming `profile` on Local Live's status and key
    /// routes (DashboardPath.conduitProfileParameter), read at each request:
    /// the plugin's capabilities can arrive after Settings opened.
    let profileParameter: @MainActor () -> String

    init(requester: VoiceConfigurationRequesting, profile: String, dashboardBaseURL: String? = nil,
         profileParameter: @escaping @MainActor () -> String = { "profile" },
         answers: KeptAnswers? = nil) {
        self.requester = requester
        self.answers = answers
        self.profile = profile
        self.dashboardBaseURL = dashboardBaseURL
        self.profileParameter = profileParameter
        snapshot = Self.keptSnapshot(profile: profile, answers: answers)
            ?? .unavailable(profile: profile, reason: AppLocalization.string("Voice settings have not been loaded.", table: .voice))
        speechServer = answers?.kept(KeptRead.speechServer).map(SpeechServerStatus.init(response:))
        lastFrontModel = (answers?.kept(KeptRead.speechServerVoice)?["front_model"] as? [String: Any])
            .map(LocalLiveFrontModelStatus.init(response:))
    }

    convenience init(bridge: DashboardTicketBridge, profile: String, profileParameter: @escaping @MainActor () -> String = { "profile" },
                     answers: KeptAnswers? = nil) {
        self.init(requester: bridge, profile: profile, dashboardBaseURL: bridge.baseURL, profileParameter: profileParameter, answers: answers)
    }

    /// The reads the page keeps the answers of (#1533). The config and its
    /// schema are the ones the agent settings pages keep, so each page opens
    /// on whichever read them last. `/api/env` is never kept.
    enum KeptRead {
        static let config = AppState.KeptRoute.config
        static let schema = AppState.KeptRoute.configSchema
        static let sttToolset = "/api/tools/toolsets/stt/config"
        static let ttsToolset = "/api/tools/toolsets/tts/config"
        /// Speech to text's speech server as the notifier reads it: what's
        /// set, not whether it answers.
        static let speechServer = SpeechServerTranscription.statusPath
        /// Assistant speech's status, kept without the server's key, as no
        /// key is: only Local's fast model is drawn from it, since the
        /// server's address and steps hang on the key.
        static let speechServerVoice = SpeechServerSpeechStream.statusPath
    }

    /// The page as Hermes last answered it, from the answers kept on the
    /// phone; nil unless the config and both speech toolsets are kept, so a
    /// voice never reads not ready for want of a kept answer. Which keys
    /// are set isn't kept, so none reads as missing.
    private static func keptSnapshot(profile: String, answers: KeptAnswers?) -> VoiceConfigurationSnapshot? {
        guard let answers, answers.kept(KeptRead.sttToolset) != nil, answers.kept(KeptRead.ttsToolset) != nil else { return nil }
        return redrawn(profile: profile, answers: answers, environment: nil)
    }

    /// The page from the config kept on the phone, the one a reload drew
    /// or kept, with which keys are set as `environment` says; toolsets
    /// this Hermes doesn't offer stay out, as when it answered. Nil
    /// without a kept config.
    private static func redrawn(
        profile: String, answers: KeptAnswers?, environment: [String: Any]?
    ) -> VoiceConfigurationSnapshot? {
        guard let answers, let config = answers.kept(KeptRead.config) else { return nil }
        let ttsReadiness = answers.kept(KeptRead.ttsToolset)
        return VoiceConfigurationParser.parse(
            profile: profile, schema: answers.kept(KeptRead.schema), config: config,
            sttReadiness: answers.kept(KeptRead.sttToolset), ttsReadiness: ttsReadiness,
            environment: environment, ttsToolsetConfigAvailable: ttsReadiness != nil
        )
    }

    /// How long the config read waits before asking a second time: long
    /// enough for a dashboard bridge that's still starting to be ready.
    static var configRetryDelay: Duration = .seconds(1)

    /// Whether Conduit's connection to Hermes was up at the last reload
    /// told, so the reloads after a save word a failure the same way.
    private var hermesConnected = false

    /// Conduit came back while a read was out: that read asks once more if
    /// Hermes didn't answer it, whichever path started it (issue 2729).
    private var reconnectedDuringRead = false

    /// Conduit's connection to Hermes as it changes.
    func noteHermesConnected(_ connected: Bool) {
        hermesConnected = connected
        if connected, isLoading { reconnectedDuringRead = true }
    }

    /// Reads the page from Hermes. `hermesConnected` is whether Conduit's
    /// connection to Hermes is up, so a read that fails says what failed
    /// rather than asking to connect (issue 2711); nil keeps the last told.
    func reload(hermesConnected connected: Bool? = nil) async {
        await reload(hermesConnected: connected, followingReconnect: false)
    }

    /// `followingReconnect`: this is the one read again after a reconnect
    /// landed while the first was out; it says what it got either way.
    private func reload(hermesConnected connected: Bool?, followingReconnect: Bool) async {
        if let connected { hermesConnected = connected }
        reconnectedDuringRead = false
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil

        async let schemaResult = result(for: KeptRead.schema, keeping: true)
        // The read the page hangs on asks twice before it says Hermes
        // didn't answer: one dropped request isn't a lost connection.
        async let configResult = result(for: KeptRead.config, keeping: true, retrying: true)
        async let sttResult = result(for: KeptRead.sttToolset, keeping: true)
        async let ttsResult = result(for: KeptRead.ttsToolset, keeping: true)
        async let environmentResult = result(for: "/api/env")

        let schema = await schemaResult
        let config = await configResult
        let stt = await sttResult
        let tts = await ttsResult
        let environment = await environmentResult

        if case .success(let answer) = environment { lastEnvironment = answer }

        guard case .success(let configObject) = config else {
            if reconnectedDuringRead, !followingReconnect, !Task.isCancelled {
                await reload(hermesConnected: nil, followingReconnect: true)
                return
            }
            // The Hermes step says what failed; the line under the steps
            // would only say it again.
            answered = false
            unansweredRead = config
            let reason = Self.unansweredReason(config, hermesConnected: hermesConnected)
            // A read that fails keeps the settings shown, Hermes' answer
            // from before or the one kept on the phone (#1533), with which
            // keys are set if Hermes said this time.
            guard !snapshot.capability.isGatewayConnected else {
                if !snapshot.environmentLoaded, lastEnvironment != nil,
                   let kept = Self.redrawn(profile: profile, answers: answers, environment: lastEnvironment) {
                    snapshot = kept
                }
                return
            }
            snapshot = .unavailable(profile: profile, reason: reason)
            return
        }
        unansweredRead = nil

        // A read that fails among the others keeps what it showed, Hermes'
        // answer from before, kept on the phone (#1533).
        let sttReadiness = (try? stt.get()) ?? answers?.kept(KeptRead.sttToolset)
        let ttsReadiness = (try? tts.get()) ?? answers?.kept(KeptRead.ttsToolset)
        let parsed = VoiceConfigurationParser.parse(
            profile: profile,
            schema: (try? schema.get()) ?? answers?.kept(KeptRead.schema),
            config: configObject,
            sttReadiness: sttReadiness,
            ttsReadiness: ttsReadiness,
            environment: lastEnvironment,
            // STT toolset readiness is intentionally NOT passed to the
            // parser: it cannot influence transcription capability, only the
            // picker population and diagnostics built from its rows.
            ttsToolsetConfigAvailable: ttsReadiness != nil
        )
        snapshot = parsed
        answered = true
        // The speech server step refreshes with the rest once it was shown.
        if speechServer != nil { _ = await speechServerStatus() }
        if speechServerVoice != nil { _ = await speechServerVoiceStatus() }
        // Toolset config was added after some public gateways. Its absence is
        // a capability limitation, not a failed text-chat connection.
        if sttReadiness == nil && ttsReadiness == nil {
            errorMessage = AppLocalization.string("Update Hermes to use Voice. This version can't tell Conduit whether voice is ready.", table: .voice)
        }
    }

    /// Provider selection follows the Hermes client contract: when the row
    /// came from the toolset readiness matrix, its display name is submitted
    /// to the toolset provider endpoint and the GATEWAY owns the config write
    /// (managed "Nous Subscription" rows become `stt.provider = nous` on
    /// current Hermes and the gateway-intent equivalent on older ones).
    /// Writing a Conduit-side ID such as "nous" directly would corrupt the
    /// profile config on gateways that predate that value.
    func saveProvider(_ provider: String, kind: VoiceProviderDescriptor.Kind) async -> Bool {
        let providers = kind == .stt ? snapshot.sttProviders : snapshot.ttsProviders
        guard let row = providers.first(where: { $0.descriptor.id == provider })?.readiness else {
            // Schema-only provider (gateway without toolset readiness). The
            // raw ID is a plain vendor config value, safe to write directly —
            // except the canonical managed Nous ID, whose meaning is
            // server-owned and never written raw.
            guard provider.lowercased() != "nous" else {
                errorMessage = AppLocalization.string("Hermes must translate this managed selection; its provider endpoint is unavailable.", table: .voice)
                return false
            }
            return await saveVendorSelection(provider, kind: kind)
        }
        if await saveProviderSelection(rowName: row.displayName, kind: kind) { return true }
        // The toolset endpoint failed. Managed Nous rows must fail closed:
        // "nous" is only meaningful on gateways whose provider endpoint
        // translates the row, so it is never raw-written through the legacy
        // config fallback. Vendor rows carry IDs that ARE the config values
        // upstream persists, so their legacy write stays safe.
        guard !row.isManagedNous else { return false }
        errorMessage = nil
        return await saveVendorSelection(provider, kind: kind)
    }

    /// Legacy provider-selection fallback for gateways whose toolset provider
    /// endpoint is unavailable. Writes the section atomically the way
    /// upstream's single-provider selection model expects: the vendor value
    /// lands in `<section>.provider` and any stale `use_gateway`
    /// gateway-routing intent is removed — a leftover `use_gateway: true`
    /// would override the user's fresh BYOK selection on legacy runtimes.
    /// Hermes' PUT merges what it's sent over the file, so leaving the key
    /// out of it keeps it: the plugin takes it out once the provider is
    /// saved (unsetConfig), and a plugin without that route leaves it, as
    /// every Conduit did before (issue 3155). Like the other config
    /// editors, it sends only what it changes (issue 5282), and runs in
    /// ProfileConfigWriteQueue behind the saves before it.
    private func saveVendorSelection(_ vendor: String, kind: VoiceProviderDescriptor.Kind) async -> Bool {
        let sectionKey = kind.rawValue
        let saved = await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            guard let config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
                errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
                return false
            }
            let hadGateway = (config[sectionKey] as? [String: Any])?["use_gateway"] != nil
            do {
                _ = try await requester.requestJSON(
                    path: profilePath("/api/config"), method: "PUT",
                    body: ["config": [sectionKey: ["provider": vendor]]]
                )
            } catch {
                errorMessage = AppLocalization.string("Could not save \(sectionKey).provider: \(UserFacingError.message(for: error))", table: .voice)
                return false
            }
            guard hadGateway else { return true }
            // After the save, so one that fails leaves the old provider
            // with its routing.
            do {
                try await unsetConfig(keys: ["\(sectionKey).use_gateway"])
            } catch let error as DashboardTicketBridgeError where GeminiLiveTokenClient.isMissingRoute(error) {
                // A plugin before 0.195.8: the key stays, as before.
            } catch {
                errorMessage = AppLocalization.string("Saved, but the old gateway routing (\(sectionKey).use_gateway) couldn't be removed: \(UserFacingError.message(for: error))", table: .voice)
                return false
            }
            return true
        }
        if saved { await reload() }
        return saved
    }

    private func saveProviderSelection(rowName: String, kind: VoiceProviderDescriptor.Kind) async -> Bool {
        // Hermes writes the profile config for this one, so it waits its
        // turn behind (and holds off) the GET→PUT saves.
        let needsNousAuth: Bool? = await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool? in
            do {
                let response = try await requester.requestJSON(
                    path: profilePath("/api/tools/toolsets/\(kind.rawValue)/provider"),
                    method: "PUT",
                    body: ["provider": rowName]
                )
                if let error = response["error"] as? String, !error.isEmpty {
                    errorMessage = AppLocalization.string("Could not select \(rowName): \(error)", table: .voice)
                    return nil
                }
                return response["needs_nous_auth"] as? Bool == true
            } catch {
                errorMessage = AppLocalization.string("Could not select \(rowName): \(UserFacingError.message(for: error))", table: .voice)
                return nil
            }
        }
        guard let needsNousAuth else { return false }
        await reload()
        if needsNousAuth {
            // The write landed; Hermes is flagging that the managed route
            // still needs sign-in. Diagnostic, never a silent failure.
            let feature = kind == .stt ? "speech-to-text" : "speech"
            errorMessage = AppLocalization.string("Hermes saved this selection, but the Nous subscription needs sign-in before \(feature) can use it.", table: .voice)
        }
        return true
    }

    func save(value: String, for key: String) async -> Bool {
        if let message = VoiceConfigurationParser.validationMessage(for: value, key: key) {
            errorMessage = message
            return false
        }
        let finish = beginVideoChange(["voice.speech_server.url", "voice.local_live.front_model.base_url",
                                       "voice.local_live.front_model.model"].contains(key))
        defer { finish() }
        let stored = VoiceConfigurationParser.storedValue(for: value, key: key)
        // The whole GET→PUT waits for any other config save, here or on
        // another settings page: overlapping, the later PUT would put back
        // what the earlier one changed, such as a speech server key.
        return await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            await writeValue(stored, original: value, for: key)
        }
    }

    /// Takes several Hermes speech keys out in one request, so they all go
    /// or none do (leaving an OpenAI-compatible service never strands its
    /// address without its key).
    func clear(keys: [String]) async -> Bool {
        await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            guard var config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
                errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
                return false
            }
            for key in keys { Self.removeNested(in: &config, dottedKey: key) }
            do {
                try await unsetConfig(keys: keys, leaving: config)
                for key in keys { snapshot.values.removeValue(forKey: key) }
                return true
            } catch let error as DashboardTicketBridgeError where GeminiLiveTokenClient.isMissingRoute(error) {
                errorMessage = DashboardTicketBridgeError.pluginOffDetail(of: error)
                    ?? PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to clear this setting.", table: .voice))
                return false
            } catch {
                errorMessage = AppLocalization.string("Could not save \(keys.joined(separator: ", ")): \(UserFacingError.message(for: error))")
                return false
            }
        }
    }

    private func writeValue(_ stored: String, original value: String, for key: String) async -> Bool {
        guard var config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
            errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
            return false
        }
        // One clear decision, derived from trimmed input, drives both the
        // config mutation and the snapshot: whitespace-only input means the
        // user is clearing the override, never persisting blank text.
        // Clearing REMOVES the override key: Hermes reads provider keys
        // like `config.get(key, default)`, which applies the default only
        // when the key is ABSENT, so a stored "" would be used verbatim.
        // Hermes' PUT merges what it's sent over the file, so a key left
        // out of it keeps its old value: the plugin takes a speech
        // provider's key out (unsetConfig, issue 3155). Every other value
        // saved here is one the plugin reads (the speech server's, Local
        // Live's fast model), and it reads "" as unset, so those are
        // saved as "" ("Remove key" left the key, app issue 3153).
        let clears = stored.isEmpty
        let unsets = clears && Self.hermesSpeechPrefixes.contains { key.hasPrefix($0) }
        var change: [String: Any] = [:]
        if unsets {
            Self.removeNested(in: &config, dottedKey: key)
        } else {
            Self.setNested(stored, in: &config, dottedKey: key)
            Self.setNested(stored, in: &change, dottedKey: key)
        }
        do {
            if unsets {
                try await unsetConfig(keys: [key], leaving: config)
            } else {
                try await putConfig(change, leaving: config)
            }
            // The snapshot only reflects a confirmed write; a failed PUT
            // must leave it matching the server. A key saved into the config
            // (the speech server's) is never kept in memory.
            if clears || key.hasSuffix("api_key") {
                snapshot.values.removeValue(forKey: key)
            } else {
                snapshot.values[key] = stored
            }
            if key == "stt.provider" { snapshot.selectedSTTProvider = value }
            if key == "tts.provider" { snapshot.selectedTTSProvider = value }
            return true
        } catch let error as DashboardTicketBridgeError where unsets && GeminiLiveTokenClient.isMissingRoute(error) {
            // A plugin before 0.195.8 can't take a key out, and Hermes'
            // own save would keep it: say so rather than show it cleared.
            // A profile that turned the plugin off says how to turn it on.
            errorMessage = DashboardTicketBridgeError.pluginOffDetail(of: error)
                ?? PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to clear this setting.", table: .voice))
            return false
        } catch {
            errorMessage = AppLocalization.string("Could not save \(key): \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// Turns Hermes' live speech-to-text (`stt.streaming`) on or off for
    /// this profile. It is a Hermes setting, so it also applies to Hermes'
    /// own CLI and Desktop voice input.
    func saveLiveTranscription(_ enabled: Bool) async -> Bool {
        await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            await writeLiveTranscription(enabled)
        }
    }

    private func writeLiveTranscription(_ enabled: Bool) async -> Bool {
        guard var config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
            errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
            return false
        }
        var stt = config["stt"] as? [String: Any] ?? [:]
        stt["streaming"] = enabled
        config["stt"] = stt
        do {
            try await putConfig(["stt": ["streaming": enabled]], leaving: config)
            snapshot.liveTranscription = enabled
            return true
        } catch {
            errorMessage = AppLocalization.string("Could not save live transcription: \(UserFacingError.message(for: error))", table: .voice)
            return false
        }
    }

    /// Has the plugin run every turn on the speech server
    /// (`voice.speech_server.drive_turns`), written as a Boolean, false
    /// when off.
    func saveSpeechServerDrivesTurns(_ enabled: Bool) async -> Bool {
        await saveSpeechServer(names: [:], drivesTurns: enabled)
    }

    /// Has the speech server's own model answer Live > Local calls
    /// (`voice.speech_server.own_model`), written as a Boolean, false when
    /// off.
    func saveSpeechServerOwnModel(_ enabled: Bool) async -> Bool {
        await saveSpeechServer(names: [:], drivesTurns: nil, ownModel: enabled)
    }

    /// The speech server's names (`model`, `voice`, `transcription_model`
    /// under voice.speech_server; an emptied one saved as "") and, when
    /// given, the Hermes answers and own model switches, in one GET→PUT: a
    /// picked preset lands whole or not at all. Nothing is removed: Hermes'
    /// PUT merges what it's sent over the file, so a key left out keeps its
    /// old value, and Hermes answers couldn't be turned off (app issue
    /// 3153). The plugin reads "" and false as unset.
    func saveSpeechServer(
        names: [String: String],
        drivesTurns: Bool?,
        ownModel: Bool? = nil,
        protocolName: String? = nil,
        video: Bool? = nil
    ) async -> Bool {
        // A redirect must never carry existing camera consent to a different destination.
        let finish = beginVideoChange(video != nil || protocolName != nil || names["url"] != nil)
        defer { finish() }
        return await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            let key = "voice.speech_server"
            guard var config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
                errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
                return false
            }
            var voice = config["voice"] as? [String: Any] ?? [:]
            var change: [String: Any] = names.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let drivesTurns {
                change["drive_turns"] = drivesTurns
            }
            if let ownModel {
                change["own_model"] = ownModel
            }
            if let protocolName {
                change["protocol"] = protocolName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let video {
                change["video"] = video
            }
            let server = voice["speech_server"] as? [String: Any] ?? [:]
            voice["speech_server"] = server.merging(change) { _, new in new }
            config["voice"] = voice
            do {
                try await putConfig(["voice": ["speech_server": change]], leaving: config)
                return true
            } catch {
                errorMessage = AppLocalization.string("Could not save \(key): \(UserFacingError.message(for: error))")
                return false
            }
        }
    }

    /// Saves Local Live's multimodal front-model settings (`audio_input`,
    /// `vision`, `speech_url`) explicitly as Booleans and "" when cleared,
    /// matching Hermes' merge semantics (issue 3153).
    func saveLocalLiveFrontOmni(audioInput: Bool?, vision: Bool?, speechURL: String?) async -> Bool {
        let finish = beginVideoChange(vision != nil)
        defer { finish() }
        return await ProfileConfigWriteQueue.run { @MainActor [self] () -> Bool in
            let key = "voice.local_live.front_model"
            guard var config = try? await requester.requestJSON(path: profilePath("/api/config"), method: "GET", body: nil) else {
                errorMessage = AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
                return false
            }
            var change: [String: Any] = [:]
            if let audioInput { change["audio_input"] = audioInput }
            if let vision { change["vision"] = vision }
            if let speechURL { change["speech_url"] = speechURL.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !change.isEmpty else { return true }
            var voice = config["voice"] as? [String: Any] ?? [:]
            var localLive = voice["local_live"] as? [String: Any] ?? [:]
            let front = localLive["front_model"] as? [String: Any] ?? [:]
            localLive["front_model"] = front.merging(change) { _, new in new }
            voice["local_live"] = localLive
            config["voice"] = voice
            do {
                try await putConfig(["voice": ["local_live": ["front_model": change]]], leaving: config)
                return true
            } catch {
                errorMessage = AppLocalization.string("Could not save \(key): \(UserFacingError.message(for: error))")
                return false
            }
        }
    }

    /// The speech servers the plugin knows by name; none from a plugin
    /// before the list (0.174.0) or when the host doesn't answer.
    func speechServerPresets() async -> [SpeechServerPreset] {
        guard let response = try? await requester.requestJSON(
            path: SpeechServerTranscription.presetsPath, method: "GET", body: nil) else { return [] }
        return SpeechServerPreset.list(response: response)
    }

    /// The user's own speech server as the notifier reads it
    /// (`voice.speech_server`). A plugin without the route predates it.
    func speechServerStatus() async -> SpeechServerStatus {
        let status: SpeechServerStatus
        do {
            let response = try await keeping(KeptRead.speechServer) {
                try await requester.requestJSON(path: profilePath(KeptRead.speechServer), method: "GET", body: nil)
            }
            status = SpeechServerStatus(response: response)
        } catch let error as DashboardTicketBridgeError where GeminiLiveTokenClient.isMissingRoute(error) {
            // A profile that turned the plugin off says how to turn it on.
            status = DashboardTicketBridgeError.pluginOffDetail(of: error).map(SpeechServerStatus.pluginOff) ?? .pluginMissing
        } catch {
            status = .failed(UserFacingError.message(for: error))
        }
        // A profile switch cancels the older read; it must not overwrite the
        // newer profile's status. One that fails keeps the status shown, the
        // kept one included (#1533).
        if !Task.isCancelled, !status.readFailed || speechServer == nil { speechServer = status }
        return status
    }

    /// What the speech server needs to speak Classic's replies: the model
    /// address and key the notifier's Local Live route takes.
    func speechServerVoiceStatus() async -> SpeechServerVoiceStatus {
        var status: SpeechServerVoiceStatus
        do {
            let response = try await keeping(KeptRead.speechServerVoice) {
                try await requester.requestJSON(
                    path: dashboardProfilePath(SpeechServerSpeechStream.statusPath), method: "GET", body: nil)
            }
            status = SpeechServerVoiceStatus(response: response, dashboardBaseURL: dashboardBaseURL)
        } catch let error as DashboardTicketBridgeError where GeminiLiveTokenClient.isMissingRoute(error) {
            // A profile that turned the plugin off says how to turn it on.
            status = DashboardTicketBridgeError.pluginOffDetail(of: error).map(SpeechServerVoiceStatus.pluginOff) ?? .pluginMissing
        } catch {
            status = SpeechServerVoiceStatus(unavailable: UserFacingError.message(for: error))
            status.readFailed = true
        }
        // As the speech server's: a profile switch's older read changes
        // nothing, and one that fails keeps the status shown, so the
        // Assistant voice step stays as it was (#1533).
        if !Task.isCancelled, !status.readFailed || speechServerVoice == nil {
            speechServerVoice = status
            if !status.readFailed { lastFrontModel = status.frontModel }
        }
        return status
    }

    /// A new key for the speech server; the old one stops working at once.
    func rotateSpeechServerVoiceKey() async -> Bool {
        do {
            let response = try await requester.requestJSON(
                path: dashboardProfilePath(SpeechServerSpeechStream.keyPath), method: "POST", body: [:])
            if let key = response["api_key"] as? String, !key.isEmpty {
                // The status shown carries the new key, should the read
                // after this fail: the old key stopped working (#1533).
                if speechServerVoice?.apiKey != nil { speechServerVoice?.apiKey = key }
                errorMessage = nil
                return true
            }
            let reason = (response["error"] as? String ?? response["detail"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? AppLocalization.string("Your Hermes host didn't send a key.", table: .voice)
            errorMessage = AppLocalization.string("Could not make a new key: \(reason)", table: .voice)
            return false
        } catch {
            errorMessage = AppLocalization.string("Could not make a new key: \(UserFacingError.message(for: error))", table: .voice)
            return false
        }
    }

    /// Asks the Hermes host to dial the speech server and report back.
    func testSpeechServer() async -> SpeechServerTestResult {
        do {
            let response = try await requester.requestJSON(
                path: profilePath(SpeechServerTranscription.testPath), method: "POST", body: [:])
            return SpeechServerTestResult(response: response)
        } catch let error as DashboardTicketBridgeError where GeminiLiveTokenClient.isMissingRoute(error) {
            return SpeechServerTestResult(connected: false, latencyMilliseconds: nil,
                                          reason: DashboardTicketBridgeError.pluginOffDetail(of: error) ?? SpeechServerStatus.pluginMissingReason)
        } catch {
            return SpeechServerTestResult(connected: false, latencyMilliseconds: nil, reason: UserFacingError.message(for: error))
        }
    }

    /// The first of `keys` that is set on Hermes, else nil. Used for keys
    /// Hermes reads in order (GEMINI_API_KEY, then GOOGLE_API_KEY).
    func configuredCredential(among keys: [String]) -> VoiceCredentialStatus? {
        keys.lazy.compactMap { self.credential($0) }.first(where: \.isSet)
    }

    /// The `/api/env` row, unless only a provider's readiness row knows the
    /// key is set (Hermes can read it from outside the profile's .env).
    func credential(_ key: String) -> VoiceCredentialStatus? {
        let row = snapshot.environment[key]
        let listed = snapshot.credentials.first(where: { $0.key == key })
        if row?.isSet == true { return row }
        if listed?.isSet == true { return listed }
        return row ?? listed
    }

    /// This deliberately never requests `/api/env/reveal`; Conduit only
    /// reads whether a credential is set and Hermes' masked form of it.
    func saveCredential(_ value: String, key: String) async -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !key.isEmpty else { return false }
        do {
            let response = try await requester.requestJSON(
                path: profilePath("/api/env"), method: "PUT",
                body: ["key": key, "value": value, "profile": profile]
            )
            if let error = response["error"] as? String, !error.isEmpty {
                errorMessage = AppLocalization.string("Could not save credential: \(error)")
                return false
            }
            replaceCredential(VoiceCredentialStatus(key: key, isSet: true, description: credentialDescription(key)))
            await reload()
            return true
        } catch {
            errorMessage = AppLocalization.string("Could not save credential: \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// A read, its answer kept for the page when `keeps`.
    private func result(for path: String, keeping keeps: Bool = false, retrying: Bool = false) async -> Result<[String: Any], Error> {
        let read = { [self] () async throws -> [String: Any] in
            try await requester.requestJSON(path: profilePath(path), method: "GET", body: nil)
        }
        let first: Result<[String: Any], Error>
        do { first = .success(keeps ? try await keeping(path, read) : try await read()) }
        catch { first = .failure(error) }
        // A route Hermes doesn't have stays missing, and a page closed
        // mid-read asks nothing more.
        guard retrying, case .failure(let error) = first, !Self.isRouteMissing(first),
              !(error is CancellationError), !Task.isCancelled else { return first }
        try? await Task.sleep(for: Self.configRetryDelay)
        guard !Task.isCancelled else { return first }
        return await result(for: path, keeping: keeps)
    }

    /// Saves `change`, which Hermes merges over the profile's file: only
    /// what the save changes, never the whole document, which would put
    /// back what another client saved since it was read (issue 5282).
    /// `config`, the document with it, is what the page opens on next, kept
    /// on the phone as the other settings pages' saves are.
    private func putConfig(_ change: [String: Any], leaving config: [String: Any]) async throws {
        _ = try await keeping(KeptRead.config, writes: true) {
            _ = try await requester.requestJSON(path: profilePath("/api/config"), method: "PUT", body: ["config": change])
            return config
        }
    }

    /// The sections Hermes itself reads its speech providers from, with a
    /// default only when a key is absent: the keys the plugin's unset
    /// route takes.
    static let hermesSpeechPrefixes = ["stt.", "tts."]

    /// The plugin's route that takes keys out of the profile's config
    /// (plugin 0.195.8, notifier `dashboard/api/config_unset.py`).
    static let configUnsetPath = "/api/plugins/conduit_push/config/unset"

    /// Takes `keys` (under `stt` or `tts`) out of the profile's config, so
    /// Hermes' defaults apply again. `config`, the document without them,
    /// is kept as what the page opens on next, as putConfig's is.
    private func unsetConfig(keys: [String], leaving config: [String: Any]? = nil) async throws {
        func unset() async throws {
            _ = try await requester.requestJSON(path: profilePath(Self.configUnsetPath), method: "POST", body: ["keys": keys])
        }
        guard let config else { return try await unset() }
        _ = try await keeping(KeptRead.config, writes: true) {
            try await unset()
            return config
        }
    }

    /// Runs `read` and keeps its answer for the route, so the page opens on
    /// it next time (#1533); `writes` for a save answering with what it
    /// wrote.
    private func keeping(
        _ route: String, writes: Bool = false, _ read: () async throws -> [String: Any]
    ) async throws -> [String: Any] {
        guard let answers else { return try await read() }
        return try await answers.keep(route, writes, read)
    }

    private func profilePath(_ path: String) -> String {
        DashboardPath.withProfile(path, profile: profile)
    }

    /// A route that needs the dashboard process (Local Live's key check).
    private func dashboardProfilePath(_ path: String) -> String {
        DashboardPath.withProfile(path, profile: profile, parameter: profileParameter())
    }

    private func replaceCredential(_ credential: VoiceCredentialStatus) {
        if snapshot.credentials.contains(where: { $0.key == credential.key }) {
            snapshot.credentials.removeAll { $0.key == credential.key }
            snapshot.credentials.append(credential)
            snapshot.credentials.sort { $0.key < $1.key }
        }
        snapshot.environment[credential.key] = credential
        // So does the answer a failed read falls back on.
        if lastEnvironment != nil {
            let row: [String: Any] = ["is_set": credential.isSet, "description": credential.description]
            lastEnvironment?[credential.key] = row
        }
    }

    private func credentialDescription(_ key: String) -> String {
        credential(key)?.description ?? key
    }

    /// Why a config read Hermes didn't answer left voice unusable: a
    /// Hermes that answers without the voice routes needs updating; with
    /// Conduit's connection down, connecting; with it up, what failed
    /// (issue 2711).
    static func unansweredReason(_ result: Result<[String: Any], Error>, hermesConnected: Bool) -> String {
        if isRouteMissing(result) {
            return AppLocalization.string("This Hermes server doesn't offer voice settings. Update Hermes to use Voice. Text chat still works.", table: .voice)
        }
        guard hermesConnected, case .failure(let error) = result else {
            return AppLocalization.string("Connect to Hermes before starting voice.", table: .voice)
        }
        let failure = UserFacingError.message(for: error)
        return AppLocalization.string("Connected, but Hermes didn't send its voice settings: \(failure)", table: .voice)
    }

    /// Hermes answered that it has no such route: an older Hermes.
    private static func isRouteMissing(_ result: Result<[String: Any], Error>) -> Bool {
        guard case .failure(let error) = result,
              case DashboardTicketBridgeError.http(let status, _) = error else { return false }
        return status == 404 || status == 405 || status == 410
    }

    private static func setNested(_ value: String, in object: inout [String: Any], dottedKey: String) {
        let pieces = dottedKey.split(separator: ".").map(String.init)
        guard let leaf = pieces.last else { return }
        setNested(value, in: &object, path: Array(pieces.dropLast()), leaf: leaf)
    }

    private static func setNested(_ value: String, in object: inout [String: Any], path: [String], leaf: String) {
        guard let key = path.first else { object[leaf] = value; return }
        var child = object[key] as? [String: Any] ?? [:]
        setNested(value, in: &child, path: Array(path.dropFirst()), leaf: leaf)
        object[key] = child
    }

    /// Removes the value at a dotted key, pruning parent dictionaries that
    /// become empty so a cleared override cannot leave an empty section
    /// behind in the profile config.
    private static func removeNested(in object: inout [String: Any], dottedKey: String) {
        var path = dottedKey.split(separator: ".").map(String.init)
        guard let leaf = path.popLast() else { return }
        removeNested(in: &object, path: path, leaf: leaf)
    }

    private static func removeNested(in object: inout [String: Any], path: [String], leaf: String) {
        guard let key = path.first else { object.removeValue(forKey: leaf); return }
        guard var child = object[key] as? [String: Any] else { return }
        removeNested(in: &child, path: Array(path.dropFirst()), leaf: leaf)
        if child.isEmpty { object.removeValue(forKey: key) } else { object[key] = child }
    }
}

enum VoiceConfigurationParser {
    /// A Base URL that isn't empty and isn't OpenAI's own API: an
    /// OpenAI-compatible service such as fish.audio.
    static func isOwnVoiceServer(_ baseURL: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // "api.openai.com/v1" has no scheme, so URL finds no host in it.
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        let host = (URL(string: withScheme)?.host?.lowercased() ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return !host.isEmpty && host != "api.openai.com"
    }

    static func parse(
        profile: String,
        schema: [String: Any]?,
        config: [String: Any],
        sttReadiness: [String: Any]?,
        ttsReadiness: [String: Any]?,
        environment: [String: Any]?,
        ttsToolsetConfigAvailable: Bool
    ) -> VoiceConfigurationSnapshot {
        let selectedSTT = nestedString(config, "stt.provider") ?? "local"
        let selectedTTS = speechProviderID(nestedString(config, "tts.provider")) ?? "edge"
        let readiness = readinessRows(sttReadiness, kind: .stt) + readinessRows(ttsReadiness, kind: .tts)
        let environmentRows = allCredentialRows(environment)
        let credentials = mergedCredentials(
            credentialRows(environment) + readiness.flatMap(\.requiredCredentials)
        ).map { credential in
            var credential = credential
            if credential.isSet { credential.redactedValue = environmentRows[credential.key]?.redactedValue }
            return credential
        }
        let schemaProviderIDs = providerIDs(schema)
        let sttIDs = unique(schemaProviderIDs.stt + readiness.filter { $0.kind == .stt }.map(\.id) + [selectedSTT])
        let ttsIDs = unique(schemaProviderIDs.tts + readiness.filter { $0.kind == .tts }.map(\.id) + [selectedTTS])
        let values = allVoiceValues(config)

        let stt = sttIDs.map { id in providerConfiguration(id: id, kind: .stt, config: config, readiness: readiness, credentials: credentials) }
        let tts = ttsIDs.map { id in providerConfiguration(id: id, kind: .tts, config: config, readiness: readiness, credentials: credentials) }
        let sttEnabled = nestedBool(config, "stt.enabled") ?? true
        // Hermes reads tts.openai.api_key before the OpenAI env keys, so an
        // OpenAI-compatible service with its own key in the config speaks
        // although the readiness row, which checks only the env, says it
        // needs keys. Only with the service's address: a key left there
        // isn't OpenAI's own.
        let ownOpenAIKey = selectedTTS == "openai"
            && isOwnVoiceServer(nestedString(config, "tts.openai.base_url") ?? "")
            && !(nestedString(config, "tts.openai.api_key") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let selectedTTSReady = ownOpenAIKey || selectedProviderIsReady(tts, selectedID: selectedTTS)
        // Hermes Desktop's dictation principle: once the profile config is
        // loaded, `stt.enabled != false` is the only capability gate. The
        // toolset readiness response is picker/diagnostic surface — its
        // availability says nothing about POST /api/audio/transcribe, and its
        // metadata cannot model every runtime credential source
        // (stt.openai.api_key, VOICE_TOOLS_OPENAI_KEY, OPENAI_API_KEY,
        // managed Nous sign-in). A real endpoint problem surfaces from the
        // actual transcription attempt.
        let supportsTranscription = sttEnabled
        let supportsSpeech = ttsToolsetConfigAvailable && selectedTTSReady
        let unavailableReason: String?
        if !sttEnabled {
            unavailableReason = AppLocalization.string("Speech-to-text is disabled for this Hermes profile.", table: .voice)
        } else if !supportsSpeech {
            unavailableReason = AppLocalization.string("The selected text-to-speech provider is not ready for this profile.", table: .voice)
        } else {
            unavailableReason = nil
        }
        let capability = VoiceCapabilitySnapshot(
            isGatewayConnected: true,
            supportsTranscription: supportsTranscription,
            supportsSpeech: supportsSpeech,
            unavailableReason: unavailableReason,
            selectedTTSProvider: selectedTTS
        )
        return .init(
            profile: profile, capability: capability, sttProviders: stt, ttsProviders: tts,
            selectedSTTProvider: selectedSTT, selectedTTSProvider: selectedTTS,
            values: values, credentials: credentials,
            environment: environmentRows, environmentLoaded: environment != nil,
            liveTranscription: nestedBool(config, "stt.streaming") ?? false
        )
    }

    /// `tts.provider` as Hermes reads it: `XAI` typed into the config is
    /// `xai`, its section too. Blank is none set. Hermes takes
    /// `stt.provider` as written, so that one isn't changed.
    private static func speechProviderID(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else { return nil }
        return name
    }

    private static func providerConfiguration(
        id: String, kind: VoiceProviderDescriptor.Kind, config: [String: Any],
        readiness: [VoiceProviderReadiness], credentials: [VoiceCredentialStatus]
    ) -> VoiceProviderConfiguration {
        let catalog = catalogDescriptor(id: id, kind: kind)
        // Unknown providers get a neutral descriptor: Conduit does not claim
        // streaming capability without positive evidence, and the runtime's
        // existing whole-file fallback keeps them functional either way.
        let descriptor = catalog ?? VoiceProviderDescriptor(
            id: id, displayName: id.replacingOccurrences(of: "_", with: " ").capitalized,
            kind: kind, supportsStreaming: false
        )
        // Two rows can name one provider (a plugin's row beside a built-in
        // one): the row Hermes marks active speaks for the selection.
        let matching = readiness.filter { $0.id == id && $0.kind == kind }
        let row = matching.first(where: \.isActive) ?? matching.first
        let fields = typedFields(id: id, kind: kind, config: config)
        let required = row?.requiredCredentials ?? credentials.filter { credential in
            (id == "stepfun" && credential.key == "STEPFUN_API_KEY") ||
            (id == "xiaomi_mimo" && credential.key == "MIMO_API_KEY")
        }
        return .init(descriptor: descriptor, fields: fields, readiness: row.map {
            .init(id: $0.id, kind: $0.kind, status: $0.status, isActive: $0.isActive, displayName: $0.displayName, isManagedNous: $0.isManagedNous, requiredCredentials: required)
        })
    }

    /// Display catalog matching Hermes' current STT picker (STT model lists
    /// mirror upstream `STT_MODEL_CATALOG` in tools/transcription_common.py,
    /// first entry = Hermes' default). Providers outside
    /// this table (plugin rows such as StepFun/Xiaomi MiMo, or future
    /// gateways) fall back to a generated descriptor and still work.
    static func catalogDescriptor(id: String, kind: VoiceProviderDescriptor.Kind) -> VoiceProviderDescriptor? {
        switch (id, kind) {
        case ("local", .stt):
            return .init(id: id, displayName: AppLocalization.string("Local"), kind: kind, models: ["base", "tiny", "small", "medium", "large-v3", "turbo"], supportsStreaming: false)
        case ("nous", .stt), ("openai", .stt):
            // The managed Nous route resolves models from the same
            // OpenAI-compatible catalog as the direct key.
            return .init(id: id, displayName: id == "nous" ? AppLocalization.string("Nous Subscription", table: .voice) : "OpenAI", kind: kind, models: ["whisper-1", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "gpt-transcribe"], supportsStreaming: false)
        case ("groq", .stt):
            return .init(id: id, displayName: "Groq", kind: kind, models: ["whisper-large-v3-turbo", "whisper-large-v3"], supportsStreaming: false)
        case ("mistral", .stt):
            return .init(id: id, displayName: "Mistral", kind: kind, models: ["voxtral-mini-latest", "voxtral-mini-2602"], supportsStreaming: false)
        case ("xai", .stt):
            return .init(id: id, displayName: "xAI", kind: kind, models: ["grok-voice-transcribe-2.0", "grok-voice-transcribe-1.0"], supportsStreaming: false)
        case ("elevenlabs", .stt):
            return .init(id: id, displayName: "ElevenLabs Scribe", kind: kind, models: ["scribe_v2", "scribe_v1"], supportsStreaming: false)
        case ("deepinfra", .stt):
            return .init(id: id, displayName: "DeepInfra", kind: kind, supportsStreaming: false)
        case ("nous", .tts):
            return .init(id: id, displayName: AppLocalization.string("Nous Subscription", table: .voice), kind: kind, supportsStreaming: true)
        case ("openai", .tts):
            return .init(id: id, displayName: "OpenAI", kind: kind, supportsStreaming: true)
        // Streaming claims mirror upstream's StreamingTTSProvider registry
        // (tools/tts_streaming.py): elevenlabs, openai, gemini, and xai have
        // chunked-PCM implementations; everything else stays unlabeled.
        // stepfun/xiaomi_mimo are NOT upstream builtins — they are plugin
        // rows observed live on real gateways, whose plugins implement
        // their own streaming, so their flags come from that observation
        // rather than the upstream registry. The label is informational;
        // the runtime relies on the server's fallback signal either way.
        case ("elevenlabs", .tts):
            return .init(id: id, displayName: "ElevenLabs", kind: kind, supportsStreaming: true)
        case ("xai", .tts):
            return .init(id: id, displayName: "xAI", kind: kind, supportsStreaming: true)
        case ("gemini", .tts):
            return .init(id: id, displayName: "Gemini", kind: kind, supportsStreaming: true)
        case ("edge", .tts):
            // Hermes' default voice: free, no key, nothing to install.
            return .init(id: id, displayName: "Edge TTS", kind: kind, supportsStreaming: false)
        case ("stepfun", .stt):
            return .init(id: id, displayName: "StepFun", kind: kind, models: ["stepaudio-2.5-asr", "step-asr"], supportsStreaming: false)
        case ("stepfun", .tts):
            return .init(id: id, displayName: "StepFun", kind: kind, models: ["stepaudio-2.5-tts"], voices: [], supportsStreaming: true)
        case ("xiaomi_mimo", .stt):
            return .init(id: id, displayName: AppLocalization.string("Xiaomi MiMo", table: .voice), kind: kind, models: ["mimo-v2.5-asr"], supportsStreaming: false)
        case ("xiaomi_mimo", .tts):
            return .init(id: id, displayName: AppLocalization.string("Xiaomi MiMo", table: .voice), kind: kind, models: ["mimo-v2.5-tts"], voices: ["mimo_default", "冰糖", "茉莉", "苏打", "白桦", "Mia", "Chloe", "Milo", "Dean"], supportsStreaming: true)
        default: return nil
        }
    }

    /// The settings Hermes reads for each of its built-in speech voices, in
    /// the order shown (speech/synthesis/providers.py, local.py and
    /// openai_compatible.py). A key it doesn't read saves and does nothing,
    /// so none is offered (issue 5525). OpenAI and ElevenLabs have their own
    /// fields below; a provider not listed is a plugin's or a command.
    /// The notifier's upstream/test_speech_fields.py checks these keys
    /// against new Hermes builds: change both together.
    private static let builtInSpeechKeys: [String: [String]] = [
        "edge": ["voice"],
        "xai": ["voice_id", "language"],
        "mistral": ["model", "voice_id"],
        "minimax": ["model", "voice_id"],
        "gemini": ["model", "voice"],
        "deepinfra": ["model", "voice"],
        "kittentts": ["model", "voice"],
        "neutts": ["model"],
        "piper": ["voice"]
    ]

    /// Names Hermes keeps for its own speech to text, which a command can't take.
    private static let builtInTranscriptionIDs: Set<String> = [
        "local", "local_command", "groq", "openai", "nous", "mistral", "xai", "elevenlabs", "deepinfra", "gemini"
    ]

    /// Where Hermes reads a provider that runs the user's own command:
    /// `<kind>.providers.<id>`, or `<kind>.<id>` without one there. Nil for
    /// a provider that isn't a command.
    private static func commandRoot(id: String, kind: VoiceProviderDescriptor.Kind, config: [String: Any]) -> String? {
        let section = config[kind.rawValue] as? [String: Any]
        let named = (section?["providers"] as? [String: Any])?[id] as? [String: Any]
        guard let provider = named ?? section?[id] as? [String: Any],
              let command = provider["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let type = (provider["type"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard type.isEmpty || type == "command" else { return nil }
        return named == nil ? "\(kind.rawValue).\(id)" : "\(kind.rawValue).providers.\(id)"
    }

    /// The field for one of the keys in `builtInSpeechKeys`.
    private static func speechField(_ key: String, root: String) -> VoiceTypedField {
        switch key {
        case "model":
            return .init(key: "\(root).model", label: AppLocalization.string("Model"), help: AppLocalization.string("You can enter any installed model identifier.", table: .voice), kind: .text, defaultValue: "")
        case "language":
            // xAI's: left out, Hermes speaks English rather than detecting.
            return .init(key: "\(root).language", label: AppLocalization.string("Language"), help: AppLocalization.string("A language code such as en or pt-BR, or auto to detect it. Leave blank for English.", table: .voice), kind: .text, defaultValue: "")
        default:
            return .init(key: "\(root).\(key)", label: AppLocalization.string("Voice ID", table: .voice), help: AppLocalization.string("Built-in voices are suggestions; custom voice IDs remain supported.", table: .voice), kind: .text, defaultValue: "")
        }
    }

    static func typedFields(id: String, kind: VoiceProviderDescriptor.Kind, config: [String: Any] = [:]) -> [VoiceTypedField] {
        if kind == .tts, let keys = builtInSpeechKeys[id] {
            return keys.map { speechField($0, root: "tts.\(id)") }
        }
        // The managed Nous selection shares the vendor's config section
        // upstream (Hermes resolves stt.nous through stt.openai), so its
        // editors must read and write the vendor keys.
        var root = id == "nous" ? "\(kind.rawValue).openai" : "\(kind.rawValue).\(id)"
        // Hermes keys the ElevenLabs STT model `stt.elevenlabs.model_id`.
        let modelKey = kind == .stt && id == "elevenlabs" ? "model_id" : "model"
        let defaultModel = id == "local" && kind == .stt ? "base" : ""

        // Hermes' ElevenLabs TTS section keys voice/model `voice_id`/`model_id`
        // (tools/tts_tool_providers.py) and reads `base_url` for both
        // whole-file and streaming synthesis; the generic `voice`/`model`/
        // `language` keys were never read there. `wss_url` is deliberately
        // not offered: upstream derives it from base_url when unset.
        if kind == .tts, id == "elevenlabs" {
            return [
                VoiceTypedField(key: "tts.elevenlabs.voice_id", label: AppLocalization.string("Voice ID", table: .voice), help: AppLocalization.string("Voice ID from your ElevenLabs-compatible endpoint. Leave blank for the provider default.", table: .voice), kind: .text, defaultValue: ""),
                VoiceTypedField(key: "tts.elevenlabs.model_id", label: AppLocalization.string("Model"), help: AppLocalization.string("You can enter any installed model identifier.", table: .voice), kind: .text, defaultValue: ""),
                VoiceTypedField(key: "tts.elevenlabs.base_url", label: AppLocalization.string("Base URL", table: .voice), help: Self.customEndpointHelp("ElevenLabs"), kind: .text, defaultValue: "")
            ]
        }

        // The user's own command: Hermes hands it the model and the voice,
        // or the model and the language when it transcribes.
        let isBuiltIn = kind == .stt ? builtInTranscriptionIDs.contains(id) : id == "openai" || id == "nous"
        if !isBuiltIn, let command = commandRoot(id: id, kind: kind, config: config) {
            if kind == .tts { return ["model", "voice"].map { speechField($0, root: command) } }
            root = command
        }

        var shared = [
            VoiceTypedField(key: "\(root).\(modelKey)", label: AppLocalization.string("Model"), help: AppLocalization.string("You can enter any installed model identifier.", table: .voice), kind: .text, defaultValue: defaultModel),
            VoiceTypedField(key: "\(root).language", label: AppLocalization.string("Language"), help: AppLocalization.string("Leave blank for automatic language detection.", table: .voice), kind: .text, defaultValue: "")
        ]
        if kind == .tts {
            shared += [
                .init(key: "\(root).voice", label: AppLocalization.string("Voice ID", table: .voice), help: AppLocalization.string("Built-in voices are suggestions; custom voice IDs remain supported.", table: .voice), kind: .text, defaultValue: "")
            ]
            // OpenAI resolves speaking style through the per-request TTS tool
            // parameter — upstream never reads tts.openai.instruction — so
            // no editor is offered for that dead key. The managed Nous route
            // shares the section and the same constraint.
            if id != "openai" && id != "nous" {
                let instructionKey = id == "xiaomi_mimo" ? "delivery_instructions" : "instruction"
                shared += [
                    .init(key: "\(root).\(instructionKey)", label: AppLocalization.string("Delivery instruction", table: .voice), help: AppLocalization.string("Optional speaking style guidance sent to the provider.", table: .voice), kind: .text, defaultValue: "")
                ]
            }
            if id == "openai" || id == "nous" {
                shared += [
                    .init(key: "\(root).base_url", label: AppLocalization.string("Base URL", table: .voice), help: Self.customEndpointHelp("OpenAI"), kind: .text, defaultValue: ""),
                    .init(key: "\(root).speed", label: AppLocalization.string("Speed"), help: AppLocalization.string("Speech rate multiplier (0.25–4.0); Hermes clamps this range. Leave blank to remove the override. Note: applies to Hermes' whole-file synthesis — upstream's current PCM streaming path does not use this setting.", table: .voice), kind: .decimal, defaultValue: "1", numericRange: 0.25...4.0)
                ]
            }
        }
        if id == "stepfun" {
            shared += [
                .init(key: "\(root).endpoint_preset", label: AppLocalization.string("Endpoint"), help: AppLocalization.string("Open Platform, Step Plan, International, or a custom endpoint.", table: .voice), kind: .choice(["open_platform", "step_plan", "international", "custom"]), defaultValue: "open_platform"),
                .init(key: "\(root).endpoint", label: AppLocalization.string("Custom endpoint"), help: AppLocalization.string("Used only when Endpoint is Custom.", table: .voice), kind: .text, defaultValue: "")
            ]
            if kind == .tts {
                shared += [
                    .init(key: "\(root).speed", label: AppLocalization.string("Speed"), help: AppLocalization.string("Provider speech-rate multiplier.", table: .voice), kind: .decimal, defaultValue: "1"),
                    .init(key: "\(root).volume", label: AppLocalization.string("Volume", table: .voice), help: AppLocalization.string("Provider output volume multiplier.", table: .voice), kind: .decimal, defaultValue: "1"),
                    .init(key: "\(root).sample_rate", label: AppLocalization.string("Sample rate", table: .voice), help: AppLocalization.string("PCM sample rate requested from Hermes.", table: .voice), kind: .decimal, defaultValue: "24000")
                ]
            }
        }
        return shared
    }

    /// Shared help copy for provider endpoint overrides: this redirects the
    /// provider Hermes calls, never Conduit's own dashboard connection.
    private static func customEndpointHelp(_ provider: String) -> String {
        AppLocalization.string("Optional \(provider)-compatible speech endpoint Hermes should call (for example https://your-host/v1). Leave blank for the provider default. This does not change the server Conduit connects to.", table: .voice)
    }

    private static func decimalField(for key: String) -> VoiceTypedField? {
        let parts = key.split(separator: ".").map(String.init)
        guard parts.count >= 2, parts[0] == "stt" || parts[0] == "tts" else { return nil }
        let kind: VoiceProviderDescriptor.Kind = parts[0] == "stt" ? .stt : .tts
        return typedFields(id: String(parts[1]), kind: kind).first(where: { $0.key == key })
    }

    /// Save-time validation from the typed field metadata: a `.decimal`
    /// field with a `numericRange` must parse and stay inside the range.
    /// Empty/whitespace input clears the override — upstream reads the
    /// stored speed with `float(config.get("speed", default))`, so a
    /// REMOVED key restores the default while an empty string would be a
    /// parse error. For non-empty values, note upstream CLAMPS OpenAI
    /// speech speed into the range; Conduit chooses to reject values it
    /// would otherwise silently let upstream rewrite. Text fields always
    /// validate; saving empty removes the override key.
    static func validationMessage(for value: String, key: String) -> String? {
        guard let field = decimalField(for: key),
            case .decimal = field.kind,
            let range = field.numericRange else { return nil }
        let normalized = normalizedNumber(value)
        guard !normalized.isEmpty else { return nil }
        guard let parsed = Double(normalized) else {
            return AppLocalization.string("\(field.label) must be a number between \(String(range.lowerBound)) and \(String(range.upperBound)), or leave blank to remove the override.", table: .voice)
        }
        guard range.contains(parsed) else {
            return AppLocalization.string("\(field.label) must be between \(String(range.lowerBound)) and \(String(range.upperBound)). Hermes clamps values into this range; Conduit refuses them instead of saving something upstream would silently rewrite.", table: .voice)
        }
        return nil
    }

    /// The canonical form to persist for a value: leading/trailing
    /// whitespace never survives a save (the clear decision and the stored
    /// payload derive from the same normalization), and RANGED decimal
    /// fields (the OpenAI speed override) are additionally stored with "."
    /// separators because Hermes parses them with `float()` while iOS
    /// decimal pads submit the device locale's separator. Unranged decimals
    /// and other text pass through otherwise untouched — this deliberately
    /// does not rewrite values such as a StepFun sample rate of "24,000".
    static func storedValue(for value: String, key: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let field = decimalField(for: key),
            case .decimal = field.kind,
            field.numericRange != nil else { return trimmed }
        return normalizedNumber(trimmed)
    }

    private static func normalizedNumber(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
    }

    private static func providerIDs(_ schema: [String: Any]?) -> (stt: [String], tts: [String]) {
        let fields = schema?["fields"] as? [[String: Any]] ?? []
        var stt: [String] = []
        var tts: [String] = []
        for field in fields {
            let key = (field["key"] as? String ?? field["name"] as? String ?? "").lowercased()
            guard key == "stt.provider" || key == "tts.provider" else { continue }
            let values = optionStrings(field["options"] ?? field["choices"])
            if key.hasPrefix("stt") { stt += values } else { tts += values }
        }
        return (unique(stt), unique(tts))
    }

    private static func optionStrings(_ value: Any?) -> [String] {
        if let strings = value as? [String] { return strings }
        if let rows = value as? [[String: Any]] {
            return rows.compactMap { $0["value"] as? String ?? $0["id"] as? String ?? $0["name"] as? String }
        }
        return []
    }

    private static func readinessRows(_ payload: [String: Any]?, kind: VoiceProviderDescriptor.Kind) -> [VoiceProviderReadiness] {
        let rows = payload?["providers"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            let id = providerID(for: row, kind: kind)
            guard let id, !id.isEmpty else { return nil }
            let envRows = row["env_vars"] as? [[String: Any]] ?? []
            let credentials = envRows.compactMap { item -> VoiceCredentialStatus? in
                guard let key = item["key"] as? String else { return nil }
                return .init(key: key, isSet: item["is_set"] as? Bool ?? false, description: item["prompt"] as? String ?? key)
            }
            let status: String
            if let text = row["status"] as? String { status = text }
            else if let object = row["status"] as? [String: Any] { status = object["state"] as? String ?? object["label"] as? String ?? AppLocalization.string("Unknown") }
            else { status = legacyStatus(credentials) }
            // providerID resolves to "nous" only for the managed route (the
            // managed feature marker or the legacy managed-row label), so the
            // canonical ID doubles as the structured managed marker.
            return .init(id: id, kind: kind, status: status, isActive: row["is_active"] as? Bool ?? false, displayName: row["name"] as? String ?? id, isManagedNous: id == "nous", requiredCredentials: credentials)
        }
    }

    /// Hermes before 0.19 sends no readiness status, only each row's keys.
    /// Its own picker then showed a row as ready once every key it lists was
    /// set, keyless rows included, so Conduit judges those hosts the same way
    /// instead of refusing Voice on a host that can speak. The real speech
    /// attempt reports anything else (a logged-out Nous row, say).
    private static func legacyStatus(_ credentials: [VoiceCredentialStatus]) -> String {
        credentials.allSatisfy(\.isSet) ? "ready" : "needs_keys"
    }

    /// Hermes' toolset response keys each row by its picker label; only TTS
    /// rows additionally carry a `tts_provider` config key. Normalize rows to
    /// the provider IDs Hermes itself writes into `stt.provider`/`tts.provider`
    /// so Conduit never conflates two different routes.
    ///
    /// The managed "Nous Subscription" row is its own selection upstream:
    /// current Hermes writes `stt.provider = "nous"` (serviced by the
    /// OpenAI-compatible implementation through the managed gateway) while the
    /// direct "OpenAI" row writes `stt.provider = "openai"` with the user's
    /// own key. The two must stay distinct — the row's vendor field, when
    /// present, names the shared implementation, not the selection — so the
    /// managed flags decide identity before any vendor field is read.
    private static func providerID(for row: [String: Any], kind: VoiceProviderDescriptor.Kind) -> String? {
        let name = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if row["managed_nous_feature"] as? String == kind.rawValue || name.lowercased() == "nous subscription" {
            return "nous"
        }
        if kind == .stt, let id = row["stt_provider"] as? String, !id.isEmpty { return id }
        if kind == .tts, let id = row["tts_provider"] as? String, !id.isEmpty { return id }
        guard !name.isEmpty else { return nil }
        switch name.lowercased() {
        case "local whisper": return "local"
        case "openai", "openai tts": return "openai"
        case "elevenlabs scribe": return "elevenlabs"
        case "microsoft edge tts": return "edge"
        // Hermes before 0.19 sends TTS rows without `tts_provider`.
        case "xai tts": return "xai"
        case "mistral (voxtral tts)": return "mistral"
        case "google gemini tts": return "gemini"
        default: break
        }
        return name
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
            .lowercased()
    }

    private static func credentialRows(_ payload: [String: Any]?) -> [VoiceCredentialStatus] {
        guard let payload else { return [] }
        return payload.compactMap { key, value in
            guard let row = value as? [String: Any], key == "STEPFUN_API_KEY" || key == "MIMO_API_KEY" else { return nil }
            return .init(key: key, isSet: row["is_set"] as? Bool ?? false, description: row["description"] as? String ?? key)
        }.sorted { $0.key < $1.key }
    }

    private static func allCredentialRows(_ payload: [String: Any]?) -> [String: VoiceCredentialStatus] {
        var rows: [String: VoiceCredentialStatus] = [:]
        for (key, value) in payload ?? [:] {
            guard let row = value as? [String: Any] else { continue }
            let isSet = row["is_set"] as? Bool ?? false
            rows[key] = .init(
                key: key, isSet: isSet,
                description: row["description"] as? String ?? key,
                redactedValue: isSet ? VoiceCredentialStatus.maskedValue(row["redacted_value"]) : nil
            )
        }
        return rows
    }

    private static func mergedCredentials(_ values: [VoiceCredentialStatus]) -> [VoiceCredentialStatus] {
        var result: [String: VoiceCredentialStatus] = [:]
        for value in values {
            if let existing = result[value.key] {
                result[value.key] = .init(
                    key: value.key,
                    isSet: existing.isSet || value.isSet,
                    description: existing.description == existing.key ? value.description : existing.description
                )
            } else {
                result[value.key] = value
            }
        }
        return result.values.sorted { $0.key < $1.key }
    }

    private static func allVoiceValues(_ config: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        for root in ["stt", "tts"] {
            guard let section = config[root] as? [String: Any] else { continue }
            flatten(section, prefix: root, output: &values)
        }
        return values
    }

    private static func flatten(_ object: [String: Any], prefix: String, output: inout [String: String]) {
        for (key, value) in object {
            let path = "\(prefix).\(key)"
            if let nested = value as? [String: Any] { flatten(nested, prefix: path, output: &output) }
            else if let text = value as? String { output[path] = text }
            else if let number = value as? NSNumber { output[path] = number.stringValue }
        }
    }

    private static func nestedString(_ object: [String: Any], _ key: String) -> String? {
        var current: Any = object
        for piece in key.split(separator: ".") {
            guard let map = current as? [String: Any], let next = map[String(piece)] else { return nil }
            current = next
        }
        return current as? String
    }

    private static func nestedBool(_ object: [String: Any], _ key: String) -> Bool? {
        var current: Any = object
        for piece in key.split(separator: ".") {
            guard let map = current as? [String: Any], let next = map[String(piece)] else { return nil }
            current = next
        }
        if let value = current as? Bool { return value }
        if let value = current as? NSNumber { return value.boolValue }
        if let value = current as? String {
            switch value.lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off": return false
            default: return nil
            }
        }
        return nil
    }

    /// Whether Hermes reports the selected provider ready. The row's own
    /// `status` decides, for any provider id: Hermes computes `is_active`
    /// only for rows it knows how to match to `tts.provider` (built-ins
    /// carrying `tts_provider`), so a plugin or newer provider's row (a
    /// custom OpenAI-compatible one, say) reads inactive even while it is
    /// the one selected, and requiring it would call that voice not ready.
    private static func selectedProviderIsReady(
        _ providers: [VoiceProviderConfiguration],
        selectedID: String
    ) -> Bool {
        guard let selected = providers.first(where: { $0.descriptor.id == selectedID }),
              let readiness = selected.readiness else { return false }
        return readiness.status.caseInsensitiveCompare("ready") == .orderedSame
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || !seen.insert(value).inserted ? nil : value
        }
    }
}
