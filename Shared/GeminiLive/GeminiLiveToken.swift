//
//  GeminiLiveToken.swift
//  Conduit and the Conduit Watch app
//
//  Gemini Live's single-use tokens and the host's availability, moved out
//  of GeminiLiveTokenClient.swift unchanged so the Watch can run
//  GeminiLiveSession too (designs/apple-watch-voice-direct.md). Fetching
//  them stays on the iPhone: only it can reach the Hermes host.
//

import Foundation

enum DirectLiveProvider: String, Codable { case gemini, qwen }

enum GeminiLiveAvailability: Equatable {
    case available(model: String)
    /// Reachable, but the host cannot serve Gemini Live (no key, plugin
    /// disabled…). `reason` is the host's own explanation when it gave one.
    case unavailable(reason: String?)
    /// The conduit_push plugin (or its Gemini Live routes) is not installed.
    case pluginMissing

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// What Voice settings and the Voice sheet show. Never a silent
    /// fallback: when Gemini Live cannot run, the user is told why.
    var userFacingReason: String? { userFacingReason(for: .gemini) }

    /// The provider's plain "not available" line: what a start that has
    /// no more specific reason says.
    static func notAvailable(for provider: DirectLiveProvider) -> String {
        provider == .qwen
            ? AppLocalization.string("Qwen Live is not available on this Hermes server.")
            : AppLocalization.string("Gemini Live is not available on this Hermes server.")
    }

    func userFacingReason(for provider: DirectLiveProvider) -> String? {
        if provider == .qwen {
            switch self {
            case .available: return nil
            case .pluginMissing: return AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server.")
            case .unavailable(let reason):
                if reason == "no_api_key" { return AppLocalization.string("Add a DashScope API key on your Hermes server.") }
                if let reason, !reason.isEmpty { return AppLocalization.string("Qwen Live is not available on this Hermes server: \(reason)") }
                return Self.notAvailable(for: provider)
            }
        }
        switch self {
        case .available:
            return nil
        case .unavailable(let reason):
            if let reason, !reason.isEmpty {
                if reason == "no_api_key" {
                    return AppLocalization.string("Add a Gemini API key on your Hermes server.")
                }
                return AppLocalization.string("Gemini Live is not available on this Hermes server: \(reason)")
            }
            return Self.notAvailable(for: provider)
        case .pluginMissing:
            return AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server.")
        }
    }
}

struct GeminiLiveToken: Equatable {
    let token: String
    let expiresAt: Date?
    let newSessionExpiresAt: Date?
    let model: String
    let webSocketURL: URL
    var voice: String? = nil

    /// Explicit for current host/wire credentials; prefix fallback reads older credentials.
    var provider: DirectLiveProvider? = nil
    var effectiveProvider: DirectLiveProvider { provider ?? (model.hasPrefix("qwen") ? .qwen : .gemini) }
    var isQwen: Bool { effectiveProvider == .qwen }

    /// The Bailian (百炼) Token Plan's realtime host: a Hermes whose
    /// DashScope key is a plan key calls `qwen-audio` there, with
    /// the plan's own voices and session settings.
    static let qwenTokenPlanHost = "token-plan.cn-beijing.maas.aliyuncs.com"

    /// A plan's own key: a personal plan's (`sk-sp-`) or a team seat's
    /// (`sk-spd-`, issue 5664).
    static func isQwenTokenPlanKey(_ key: String) -> Bool {
        key.hasPrefix("sk-sp-") || key.hasPrefix("sk-spd-")
    }

    /// A Qwen call on the Token Plan's realtime model (`qwen-audio`), which
    /// takes voice only: no photos, `longan` voices.
    var isQwenTokenPlan: Bool { isQwen && webSocketURL.host?.lowercased() == Self.qwenTokenPlanHost }

    /// Qwen rejects empty voice names; nil or whitespace uses its default.
    var qwenVoice: String {
        let value = voice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? (isQwenTokenPlan ? "longanqian" : "Tina") : value
    }

    /// The voice a Qwen call asks for: this device's choice, else the host's.
    /// The Token Plan's model speaks only its own voices, so a choice made
    /// for the omni model (Tina, Cherry…) gives way to the host's there.
    func chosenQwenVoice(_ chosen: String?) -> String {
        let value = chosen?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else { return qwenVoice }
        guard isQwenTokenPlan else { return value }
        // The plan's voice ids are lowercase; "Longanqian" names the same one.
        let lowered = value.lowercased()
        return lowered.hasPrefix("longan") ? lowered : qwenVoice
    }

    /// The URL to open: the plugin's WebSocket URL with the single-use token
    /// as `access_token` (kept if the plugin already appended it).
    var connectURL: URL {
        // Qwen authenticates in the upgrade header, never in a URL.
        if isQwen { return webSocketURL }
        guard var components = URLComponents(url: webSocketURL, resolvingAgainstBaseURL: false) else {
            return webSocketURL
        }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "access_token" }) {
            items.append(URLQueryItem(name: "access_token", value: token))
        }
        components.queryItems = items
        return components.url ?? webSocketURL
    }
}

enum GeminiLiveTokenError: LocalizedError, Equatable {
    case unavailable(GeminiLiveAvailability)
    case malformedResponse
    case providerUnavailable(GeminiLiveAvailability, DirectLiveProvider)
    case invalidProviderToken(DirectLiveProvider)

    var errorDescription: String? {
        switch self {
        case .unavailable(let availability):
            return availability.userFacingReason
        case .malformedResponse:
            return AppLocalization.string("Hermes returned an invalid Gemini Live token.")
        case .providerUnavailable(let availability, let provider):
            return availability.userFacingReason(for: provider)
        case .invalidProviderToken(let provider):
            return provider == .qwen ? AppLocalization.string("Hermes returned an invalid Qwen Live token.") : AppLocalization.string("Hermes returned an invalid Gemini Live token.")
        }
    }
}

@MainActor
protocol GeminiLiveTokenProviding: AnyObject {
    var directProvider: DirectLiveProvider { get }
    func availability() async throws -> GeminiLiveAvailability
    /// A fresh single-use token. Call once per WebSocket connection,
    /// including resumptions: tokens are never reused.
    func freshToken() async throws -> GeminiLiveToken
}


extension GeminiLiveTokenProviding {
    var directProvider: DirectLiveProvider { .gemini }
}
