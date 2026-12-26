//
//  GPTLiveClient.swift
//  Conduit
//
//  GPT-Live starts on the Hermes host, never the phone: the conduit_push
//  dashboard plugin holds the host's Codex (ChatGPT) sign-in, exchanges
//  Conduit's WebRTC offer for GPT-Live's answer, and bills the ChatGPT
//  subscription. The OAuth token never reaches Conduit.
//
//  A profile can instead choose GPT-Live on the host's OpenAI API key,
//  billed per minute (`GPTLiveBilling.api`), or on its Nous credits, billed
//  per second until the host closes the call (`.nous`). Conduit names the path in
//  every request, the host answers with the path it used (`auth`), and a
//  call whose answer names any other path is dropped before its audio
//  starts. No path ever falls back to another.
//

import Foundation

extension GPTLiveBilling {
    /// The short label the call screen, the minimised bar and Settings
    /// show, so a call always says which path it's on.
    var badge: String {
        switch self {
        case .subscription: return AppLocalization.string("ChatGPT plan")
        case .api: return AppLocalization.string("API key · billed per minute", table: .voice)
        case .nous: return AppLocalization.string("Nous credits · billed per second", table: .voice)
        }
    }
}

enum GPTLiveAvailability: Equatable {
    case available(model: String, voice: String?)
    /// Reachable, but the host cannot serve GPT-Live (no Codex sign-in…).
    /// `reason` is the host's own explanation when it gave one.
    case unavailable(reason: String?)
    /// The conduit_push plugin (or its GPT-Live routes) is not installed.
    case pluginMissing

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// What Voice settings and the GPT-Live sheet show.
    var userFacingReason: String? {
        switch self {
        case .available:
            return nil
        case .unavailable(let reason):
            if let reason, !reason.isEmpty {
                return AppLocalization.string("GPT-Live is not available on this Hermes server: \(reason)", table: .voice)
            }
            return AppLocalization.string("GPT-Live is not available on this Hermes server.")
        case .pluginMissing:
            return PluginUpdateAsk.text(AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server."))
        }
    }
}

/// A call on Nous credits the host keeps open, and bills, until it's told
/// to close it. `path` carries the profile the call started on.
struct GPTLiveRelease: Equatable {
    let id: String
    let path: String
}

/// The host's answer to Conduit's offer.
struct GPTLiveSessionAnswer: Equatable {
    let sessionID: String?
    let sdp: String
    /// The voice the host started the call with; nil from a host that
    /// doesn't report it (an older plugin).
    var voice: String? = nil
    /// True when the host put Conduit's briefing into the session (the
    /// public API's instructions, or the subscription's first seeded item,
    /// notifier 0.164.4+); an older plugin ignores it and the briefing must
    /// be sent as context after the call starts.
    var briefingApplied: Bool = false
    /// True when the host cut what Hermes remembers (then the persona) to
    /// fit Codex's seeded-items budget (notifier #719). Read only for the
    /// call trace.
    var briefingClipped: Bool = false
    /// What of the briefing the host's session couldn't take, for Conduit to
    /// send after the start: the host seeded the start of a briefing too long
    /// for Codex's budget, with its language rule (notifier, issues 4342 and
    /// 4445). Only with `briefingApplied`; nil when it took all of it.
    var briefingRest: String? = nil
    /// The profile's own voice instructions (`voice.gpt_live.instructions`)
    /// for Conduit to send with its briefing after the start: the host sends
    /// them when the session didn't take the briefing it seeded them in, as
    /// on Codex's GA endpoint, where nothing the request carried reaches the
    /// model (notifier, issue 4846). Nil from an older plugin.
    var voiceInstructions: String? = nil
    /// True when the host made the model speak first: a greeting (#290) or
    /// the opening of a call Hermes placed (`call_opening`, #544). An older
    /// plugin keeps it silent and the opening is asked for after the call
    /// starts.
    var greetingApplied: Bool = false
    /// The path the host confirmed it billed.
    var billing: GPTLiveBilling = .subscription
    /// True when the host started a ChatGPT-plan call on Codex's GA
    /// endpoint (`events: "ga"`), which speaks the GA Live events like an
    /// API-key call and drops the instructions the request carried. An
    /// older plugin, or an account the GA endpoint hasn't reached, speaks
    /// the frameless events (issue 2236).
    var gaEvents: Bool = false
    /// Who built the session: "hermes" (Hermes' own GPT-Live code) or
    /// "plugin" (the plugin's). Nil from a host that doesn't say. Read
    /// only for the call trace (#1611).
    var source: String? = nil
    /// What ends the call's billing on the host; nil on the other paths.
    var release: GPTLiveRelease? = nil
}

enum GPTLiveClientError: LocalizedError, Equatable {
    case unavailable(GPTLiveAvailability)
    /// The host refused or failed the exchange. `detail` is its own message
    /// (which always says no API fallback was used), shown as-is.
    case host(String)
    /// The host refused the session with an explicit HTTP status (e.g. 429
    /// daily cap, 401/403 auth/access denial).
    case hostRefused(status: Int, detail: String)
    case malformedResponse
    /// The host answered with something other than subscription billing.
    case notSubscription(String?)
    /// Asked for the API key, the host answered with another path (an
    /// older plugin answers every request on the subscription).
    case notAPIKey(String?)
    /// Asked for Nous credits, the host answered with another path.
    case notNous(String?)

    var errorDescription: String? {
        switch self {
        case .unavailable(let availability):
            return availability.userFacingReason
        case .host(let detail), .hostRefused(_, let detail):
            return detail
        case .malformedResponse:
            return AppLocalization.string("Hermes returned an invalid GPT-Live answer.", table: .voice)
        case .notSubscription:
            return AppLocalization.string("Hermes did not start GPT-Live on the ChatGPT subscription, so Conduit did not connect.", table: .voice)
        case .notAPIKey:
            return PluginUpdateAsk.text(
                AppLocalization.string("Hermes did not start GPT-Live on the API key, so Conduit did not connect. Update the Hermes notifier plugin.", table: .voice),
                lead: AppLocalization.string("Hermes did not start GPT-Live on the API key, so Conduit did not connect.", table: .voice)
            )
        case .notNous:
            return PluginUpdateAsk.text(
                AppLocalization.string("Hermes did not start GPT-Live on Nous credits, so Conduit did not connect. Update the Hermes notifier plugin.", table: .voice),
                lead: AppLocalization.string("Hermes did not start GPT-Live on Nous credits, so Conduit did not connect.", table: .voice)
            )
        }
    }

    /// Whether retrying immediately on the same host/account will just hit the
    /// same refusal again (HTTP 401/403 auth refusal, HTTP 429 quota/daily cap,
    /// billing mismatch, or mode unavailable). Plain rate-limit 429s keep retrying.
    var isTerminalReconnectFailure: Bool {
        switch self {
        case .unavailable, .notSubscription, .notAPIKey, .notNous:
            return true
        case .hostRefused(let status, let detail):
            return status == 401 || status == 403 || Self.isTerminalHostDetail(detail)
        case .host(let detail):
            return Self.isTerminalHostDetail(detail)
        case .malformedResponse:
            return false
        }
    }

    static func isTerminalHostDetail(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("http 401")
            || lower.contains("http 402")
            || lower.contains("http 403")
            || lower.contains("daily limit")
            || lower.contains("daily cap")
            || lower.contains("quota exceeded")
    }
}

@MainActor
protocol GPTLiveSessionProviding: AnyObject {
    func availability() async throws -> GPTLiveAvailability
    /// Exchanges a WebRTC offer for GPT-Live's answer. `history` seeds the
    /// conversation (the host passes it as `initial_items`).
    /// `voice` overrides the host's configured voice for this call.
    /// `briefing` is Conduit's rules, persona and memory for this call: the
    /// host adds it to the session's instructions. `greeting` (nil for none,
    /// empty for the model's own words) makes the model greet first.
    /// `callOpening` marks a call Hermes placed: the model speaks first with
    /// the opening the briefing gives (#544). Callers send no greeting with
    /// it; the host lets it win over one.
    func createSession(offer: String, history: [[String: Any]], voice: String?, briefing: String?, greeting: String?, callOpening: Bool) async throws -> GPTLiveSessionAnswer
    /// Has the host close a call on Nous credits, whose billing runs until
    /// then. Best effort: the Nous gateway settles a missed one itself.
    func release(_ call: GPTLiveRelease)
}

extension GPTLiveSessionProviding {
    func release(_ call: GPTLiveRelease) {}
}

@MainActor
final class GPTLiveClient: GPTLiveSessionProviding {
    static let statusPath = "/api/plugins/conduit_push/gpt-live/status"
    static let sessionPath = "/api/plugins/conduit_push/gpt-live/session"
    static let releasePath = "/api/plugins/conduit_push/gpt-live/release"
    /// When a release that didn't reach the host is sent again.
    static var releaseRetryDelays: [Duration] = [.zero, .seconds(2), .seconds(6), .seconds(15)]
    /// The host gives OpenAI 30 s and itself 32 s; wait a little longer so
    /// its own timeout message is the one the user sees.
    static let sessionTimeoutMilliseconds = 40_000

    /// The authenticated dashboard request, injected so tests can script
    /// responses. Production binds it to `DashboardTicketBridge.requestJSON`.
    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?, _ timeoutMilliseconds: Int) async throws -> [String: Any]

    private let request: Request
    /// The Hermes profile whose sign-in and settings the host uses.
    private let profile: @MainActor () -> String
    /// The path the next check and call are billed on, read each time so a
    /// change in Settings applies to the next call.
    private let billing: @MainActor () -> GPTLiveBilling
    /// A request bound to the host a call starts on: its release goes there,
    /// also when the call ends because the user switched to another.
    private let pinnedRequest: (@MainActor () -> Request)?
    private var releaseRequests: [String: Request] = [:]

    init(profile: @escaping @MainActor () -> String = { "default" }, billing: @escaping @MainActor () -> GPTLiveBilling = { .subscription }, pinnedRequest: (@MainActor () -> Request)? = nil, request: @escaping Request) {
        self.pinnedRequest = pinnedRequest
        self.profile = profile
        self.billing = billing
        self.request = request
    }

    private func scoped(_ path: String) -> String {
        DashboardPath.withProfile(path, profile: profile())
    }

    func availability() async throws -> GPTLiveAvailability {
        try await availability(billing: billing())
    }

    /// The readiness of one path, whatever the profile chose: the Watch's
    /// GPT-Live never runs on the API key.
    func availability(billing: GPTLiveBilling) async throws -> GPTLiveAvailability {
        let response: [String: Any]
        do {
            response = try await request(scoped(Self.statusPath), "GET", nil, 12_000)
        } catch let error as DashboardTicketBridgeError {
            if let remedy = DashboardTicketBridgeError.pluginOffDetail(of: error) { return .unavailable(reason: remedy) }
            if GeminiLiveTokenClient.isMissingRoute(error) { return .pluginMissing }
            throw error
        }
        return Self.availability(from: response, billing: billing)
    }

    func createSession(offer: String, history: [[String: Any]], voice: String? = nil, briefing: String? = nil, greeting: String? = nil, callOpening: Bool = false) async throws -> GPTLiveSessionAnswer {
        let billing = self.billing()
        // Named here, not by the host's answer, so a call ended before that
        // answer arrives can still be closed.
        let release = billing == .nous ? GPTLiveRelease(id: UUID().uuidString, path: scoped(Self.releasePath)) : nil
        if let release { releaseRequests[release.id] = pinnedRequest?() ?? request }
        do {
            var answer = try await exchange(offer: offer, history: history, voice: voice, briefing: briefing, greeting: greeting, callOpening: callOpening, billing: billing, startID: release?.id)
            answer.release = release
            return answer
        } catch {
            // Whatever failed on the way back (a hang-up, a lost connection, a
            // proxy's timeout), the host may still have opened the call.
            if let release {
                if error is GPTLiveSession.UnsentBriefingChanged { releaseRequests[release.id] = nil } else { self.release(release) }
            }
            throw error
        }
    }

    func release(_ call: GPTLiveRelease) {
        guard let request = releaseRequests.removeValue(forKey: call.id) else { return }
        // Hanging up is often the last thing done before the phone locks.
        let end = BackgroundTaskHold.begin("conduit.gptLive.release")
        Task {
            // The network that dropped the call often takes a moment to come
            // back, and the call is billed until this arrives.
            for delay in Self.releaseRetryDelays {
                if delay > .zero { try? await Task.sleep(for: delay) }
                if (try? await request(call.path, "POST", ["release_id": call.id], 10_000)) != nil { break }
            }
            end()
        }
    }

    private func exchange(offer: String, history: [[String: Any]], voice: String?, briefing: String?, greeting: String?, callOpening: Bool, billing: GPTLiveBilling, startID: String?) async throws -> GPTLiveSessionAnswer {
        // Always named, the subscription too: the host bills only the path
        // asked for (an older plugin ignores it and uses the subscription).
        var body: [String: Any] = ["sdp": offer, "billing": billing.rawValue]
        if let briefing, !briefing.isEmpty { body["briefing"] = briefing }
        if let greeting { body["greeting"] = greeting }
        // An older plugin ignores it and keeps the model silent; Conduit
        // then sends the opening turn itself (greeting_applied false).
        if callOpening { body["call_opening"] = true }
        if !history.isEmpty { body["history"] = history }
        if let voice, !voice.isEmpty { body["voice"] = voice }
        if let startID { body["start_id"] = startID }
        let response: [String: Any]
        do {
            response = try await request(scoped(Self.sessionPath), "POST", body, Self.sessionTimeoutMilliseconds)
        } catch let error as DashboardTicketBridgeError {
            if let remedy = DashboardTicketBridgeError.pluginOffDetail(of: error) { throw GPTLiveClientError.unavailable(.unavailable(reason: remedy)) }
            if GeminiLiveTokenClient.isMissingRoute(error) { throw GPTLiveClientError.unavailable(.pluginMissing) }
            // The host's `detail` already names the problem and says no API
            // fallback was used: shown as it is. Preserve HTTP refusal status
            // codes (401/403, and 429 so quota/daily-cap details fail fast while
            // transient rate-limit 429s keep retrying).
            if case .http(let status, let detail) = error, !detail.isEmpty {
                if status == 401 || status == 403 || status == 429 {
                    throw GPTLiveClientError.hostRefused(status: status, detail: detail)
                }
                throw GPTLiveClientError.host(detail)
            }
            throw error
        }
        return try Self.answer(from: response, billing: billing)
    }

    // MARK: Parsing (static for tests)

    static func availability(from response: [String: Any], billing: GPTLiveBilling = .subscription) -> GPTLiveAvailability {
        switch billing {
        case .subscription: break
        case .api: return apiAvailability(from: response)
        case .nous: return nousAvailability(from: response)
        }
        let reason = response["reason"] as? String ?? response["detail"] as? String ?? response["error"] as? String
        guard response["ok"] as? Bool == true, response["available"] as? Bool == true else {
            return .unavailable(reason: reason)
        }
        // Only the subscription route is ever used; anything else (or a host
        // that doesn't say) is not GPT-Live on this plan.
        guard response["auth"] as? String == "subscription" else {
            return .unavailable(reason: reason)
        }
        let model = (response["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "gpt-live"
        let voice = (response["voice"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .available(model: model, voice: voice)
    }

    /// The API-key path's readiness, which the host reports under `api`; a
    /// plugin without it can't start an API-billed call.
    static func apiAvailability(from response: [String: Any]) -> GPTLiveAvailability {
        guard response["ok"] as? Bool == true else {
            return .unavailable(reason: response["reason"] as? String ?? response["detail"] as? String ?? response["error"] as? String)
        }
        guard let api = response["api"] as? [String: Any] else {
            return .unavailable(reason: PluginUpdateAsk.text(
                AppLocalization.string("GPT-Live on an API key needs the Hermes notifier plugin 0.22 or newer.", table: .voice),
                lead: AppLocalization.string("Needs Conduit plugin \("0.22") or later.")
            ))
        }
        return availability(of: .api, in: api, defaultModel: "gpt-live-1")
    }

    /// The Nous path's readiness, which the host reports under `nous`.
    static func nousAvailability(from response: [String: Any]) -> GPTLiveAvailability {
        guard response["ok"] as? Bool == true else {
            return .unavailable(reason: response["reason"] as? String ?? response["detail"] as? String ?? response["error"] as? String)
        }
        guard let nous = response["nous"] as? [String: Any] else {
            return .unavailable(reason: AppLocalization.string("GPT-Live on Nous credits needs a newer Hermes notifier plugin.", table: .voice))
        }
        return availability(of: .nous, in: nous, defaultModel: "gpt-live-1.2")
    }

    private static func availability(of billing: GPTLiveBilling, in block: [String: Any], defaultModel: String) -> GPTLiveAvailability {
        guard block["available"] as? Bool == true, block["auth"] as? String == billing.rawValue else {
            return .unavailable(reason: block["reason"] as? String)
        }
        let model = (block["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultModel
        let voice = (block["voice"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .available(model: model, voice: voice)
    }

    static func answer(from response: [String: Any], billing: GPTLiveBilling = .subscription) throws -> GPTLiveSessionAnswer {
        guard response["ok"] as? Bool == true else {
            let detail = response["detail"] as? String ?? response["reason"] as? String ?? response["error"] as? String
            if let detail, !detail.isEmpty { throw GPTLiveClientError.host(detail) }
            throw GPTLiveClientError.malformedResponse
        }
        // The path the host billed must be the one asked for, or nothing
        // connects: the peer is closed before any audio flows.
        guard response["auth"] as? String == billing.rawValue else {
            switch billing {
            case .subscription: throw GPTLiveClientError.notSubscription(response["auth"] as? String)
            case .api: throw GPTLiveClientError.notAPIKey(response["auth"] as? String)
            case .nous: throw GPTLiveClientError.notNous(response["auth"] as? String)
            }
        }
        guard let transport = response["transport"] as? [String: Any],
              transport["type"] as? String == "webrtc",
              let sdp = transport["sdp"] as? String, sdp.hasPrefix("v=0") else {
            throw GPTLiveClientError.malformedResponse
        }
        let sessionID = (response["session"] as? [String: Any])?["id"] as? String
        let voice = (response["voice"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return GPTLiveSessionAnswer(
            sessionID: sessionID,
            sdp: sdp,
            voice: voice,
            briefingApplied: response["briefing_applied"] as? Bool == true,
            briefingClipped: response["briefing_clipped"] as? Bool == true,
            briefingRest: response["briefing_applied"] as? Bool == true
                ? (response["briefing_rest"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                : nil,
            voiceInstructions: (response["voice_instructions"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
            greetingApplied: response["greeting_applied"] as? Bool == true,
            billing: billing,
            gaEvents: response["events"] as? String == "ga",
            // Only the two names the plugin sends: nothing else the host
            // says reaches the trace.
            source: (response["source"] as? String).flatMap { ["hermes", "plugin"].contains($0) ? $0 : nil }
        )
    }
}
