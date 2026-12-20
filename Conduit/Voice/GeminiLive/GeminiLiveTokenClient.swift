//
//  GeminiLiveTokenClient.swift
//  Conduit
//
//  Gemini Live credentials come from the Hermes host, never the phone: the
//  conduit_push dashboard plugin keeps GEMINI_API_KEY and mints a
//  single-use Google ephemeral token per WebSocket connection. Conduit
//  calls it through the same authenticated dashboard bridge it uses for
//  /api/audio/*.
//

import Foundation
import OSLog

private let geminiLiveMemoryLogger = Logger(subsystem: "com.milim.relay", category: "GeminiLiveMemory")

/// A quick lookup the host couldn't answer. Its text goes to the model,
/// not the screen.
struct GeminiLiveWebSearchError: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }
}

/// A memory recall the host couldn't answer. Its text goes to the model,
/// not the screen.
struct GeminiLiveMemoryError: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }
}

/// What the Hermes host remembers, for a Gemini Live conversation: the
/// memory it gives its own agent, and whether its memory provider can be
/// searched for more.
struct GeminiLiveMemoryContext: Equatable {
    let text: String
    let canRecall: Bool
    /// The host profile's configured deadline for a bounded automatic recall.
    /// Older hosts don't send it, so the historical 750 ms stays the default.
    let automaticRecallTimeoutMilliseconds: Int

    init(text: String, canRecall: Bool, automaticRecallTimeoutMilliseconds: Int = 750) {
        self.text = text
        self.canRecall = canRecall
        self.automaticRecallTimeoutMilliseconds = automaticRecallTimeoutMilliseconds
    }
}

/// One web result for a quick lookup.
struct GeminiLiveWebResult: Equatable {
    let title: String
    let url: String
    let snippet: String
}

/// Quick lookups on the Hermes host's own web search backend.
@MainActor
protocol GeminiLiveWebSearching: AnyObject {
    func webSearch(query: String) async throws -> [GeminiLiveWebResult]
}

/// Searches the Hermes host's memory provider, whichever one it runs.
@MainActor
protocol GeminiLiveMemoryRecalling: AnyObject {
    func recallMemory(query: String) async throws -> String
}

@MainActor
final class GeminiLiveTokenClient: GeminiLiveTokenProviding, GeminiLiveWebSearching, GeminiLiveMemoryRecalling {
    static let statusPath = "/api/plugins/conduit_push/gemini-live/status"
    static let tokenPath = "/api/plugins/conduit_push/gemini-live/token"
    static let webSearchStatusPath = "/api/plugins/conduit_push/web-search/status"
    static let webSearchPath = "/api/plugins/conduit_push/web-search"
    static let memoryContextPath = "/api/plugins/conduit_push/memory/context"
    static let memoryRecallPath = "/api/plugins/conduit_push/memory/recall"
    static let personalityPath = "/api/plugins/conduit_push/personality"
    /// Results a lookup asks for: enough to answer, short enough to read.
    static let webSearchLimit = 3
    /// How long the dashboard requests wait by default.
    static let defaultTimeoutMilliseconds = 12_000
    /// A lookup waits past the host's own 20 s search timeout, so a slow
    /// backend ends in the host's answer (a 504 the model can explain)
    /// rather than the phone giving up first with a bare abort.
    static let webSearchTimeoutMilliseconds = 25_000
    /// Past the host's 12 s bound on a memory recall, for the same reason.
    static let memoryRecallTimeoutMilliseconds = 15_000
    /// Automatic voice recall is optional context, so it never waits on the
    /// ordinary memory request's long timeout. Older hosts ignore the extra
    /// body fields; their entire answer must still fit the caller's budget.
    static let automaticMemoryTimeoutMilliseconds = 2_000
    static let automaticMemoryProviderTimeoutMilliseconds = 750
    static let automaticMemoryProviderMinimumMilliseconds = 100
    static let automaticMemoryProviderMaximumMilliseconds = 2_000
    /// Extra time past the provider budget before the phone aborts the read.
    static let automaticMemoryHTTPGraceMilliseconds = 250
    /// Past the host's 15 s timeout to Google when it mints a token, so a
    /// slow mint isn't spent for nothing.
    static let tokenTimeoutMilliseconds = 20_000

    /// The authenticated dashboard request, injected so tests can script
    /// responses. Production binds it to `DashboardTicketBridge.requestJSON`.
    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?, _ timeoutMilliseconds: Int) async throws -> [String: Any]

    private let request: Request
    /// The Hermes profile whose key the host should use, read at call time
    /// (same `?profile=` scoping as /api/audio/*).
    private let profile: @MainActor () -> String
    private let provider: @MainActor () -> DirectLiveProvider
    var directProvider: DirectLiveProvider { provider() }

    init(profile: @escaping @MainActor () -> String = { "default" }, provider: @escaping @MainActor () -> DirectLiveProvider = { .gemini }, request: @escaping Request) {
        self.profile = profile
        self.provider = provider
        self.request = request
    }

    convenience init(bridge: DashboardTicketBridge, profile: @escaping @MainActor () -> String) {
        self.init(profile: profile, request: { [weak bridge] path, method, body, timeout in
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        })
    }

    private func fetch(
        _ path: String,
        _ method: String,
        _ body: [String: Any]?,
        timeoutMilliseconds: Int = GeminiLiveTokenClient.defaultTimeoutMilliseconds
    ) async throws -> [String: Any] {
        try await request(path, method, body, timeoutMilliseconds)
    }

    private func scoped(_ path: String) -> String {
        DashboardPath.withProfile(path, profile: profile())
    }

    func availability() async throws -> GeminiLiveAvailability {
        let response: [String: Any]
        do {
            response = try await fetch(scoped(provider() == .qwen ? "/api/plugins/conduit_push/qwen-live/status" : Self.statusPath), "GET", nil)
        } catch let error as DashboardTicketBridgeError {
            if let remedy = DashboardTicketBridgeError.pluginOffDetail(of: error) { return .unavailable(reason: remedy) }
            if Self.isMissingRoute(error) { return .pluginMissing }
            throw error
        }
        return Self.availability(from: response)
    }

    func freshToken() async throws -> GeminiLiveToken {
        let response: [String: Any]
        do {
            response = try await fetch(scoped(provider() == .qwen ? "/api/plugins/conduit_push/qwen-live/token" : Self.tokenPath), "POST", [:], timeoutMilliseconds: Self.tokenTimeoutMilliseconds)
        } catch let error as DashboardTicketBridgeError {
            if let remedy = DashboardTicketBridgeError.pluginOffDetail(of: error) {
                throw provider() == .gemini ? GeminiLiveTokenError.unavailable(.unavailable(reason: remedy)) : GeminiLiveTokenError.providerUnavailable(.unavailable(reason: remedy), .qwen)
            }
            if Self.isMissingRoute(error) { throw provider() == .gemini ? GeminiLiveTokenError.unavailable(.pluginMissing) : GeminiLiveTokenError.providerUnavailable(.pluginMissing, .qwen) }
            throw error
        }
        var token: GeminiLiveToken
        do { token = try Self.token(from: response) }
        catch {
            if let tokenError = error as? GeminiLiveTokenError, case .unavailable(let availability) = tokenError {
                throw provider() == .gemini ? tokenError : GeminiLiveTokenError.providerUnavailable(availability, .qwen)
            }
            throw provider() == .gemini ? GeminiLiveTokenError.malformedResponse : GeminiLiveTokenError.invalidProviderToken(.qwen)
        }
        guard token.model.hasPrefix("qwen") == (provider() == .qwen),
              response["provider"] == nil || response["provider"] as? String == provider().rawValue else {
            throw GeminiLiveTokenError.invalidProviderToken(provider())
        }
        token.provider = provider()
        return token
    }

    /// Whether the host can answer quick lookups with its own backend. Any
    /// failure (an older plugin without the route, no backend) is false.
    func webSearchAvailable() async -> Bool {
        guard let response = try? await fetch(scoped(Self.webSearchStatusPath), "GET", nil) else { return false }
        return response["ok"] as? Bool == true && response["available"] as? Bool == true
    }

    func webSearch(query: String) async throws -> [GeminiLiveWebResult] {
        let response = try await fetch(
            scoped(Self.webSearchPath),
            "POST",
            ["query": query, "limit": Self.webSearchLimit],
            timeoutMilliseconds: Self.webSearchTimeoutMilliseconds
        )
        return try Self.webResults(from: response)
    }

    /// The host's memory for a new conversation. Nil when there is none
    /// or the plugin predates the route: the conversation goes on without.
    func memoryContext() async -> GeminiLiveMemoryContext? {
        do {
            let response = try await fetch(scoped(Self.memoryContextPath), "GET", nil)
            return Self.memoryContext(from: response)
        } catch let error as DashboardTicketBridgeError where Self.isMissingRoute(error) {
            geminiLiveMemoryLogger.notice("Hermes plugin has no memory route; Gemini Live starts without memory")
            return nil
        } catch {
            // Memory is extra context: the conversation still starts, but
            // the failure is logged rather than lost.
            geminiLiveMemoryLogger.error("Hermes memory context failed: \(LogRedaction.describing(error), privacy: .public)")
            return nil
        }
    }

    /// The profile's SOUL.md persona for a new conversation. Nil when it
    /// has none or the plugin predates the route.
    func personality() async -> String? {
        do {
            let response = try await fetch(scoped(Self.personalityPath), "GET", nil)
            return Self.personality(from: response)
        } catch let error as DashboardTicketBridgeError where Self.isMissingRoute(error) {
            geminiLiveMemoryLogger.notice("Hermes plugin has no personality route; Gemini Live starts without a persona")
            return nil
        } catch {
            geminiLiveMemoryLogger.error("Hermes personality failed: \(LogRedaction.describing(error), privacy: .public)")
            return nil
        }
    }

    func recallMemory(query: String) async throws -> String {
        let response = try await fetch(
            scoped(Self.memoryRecallPath),
            "POST",
            ["query": query],
            timeoutMilliseconds: Self.memoryRecallTimeoutMilliseconds
        )
        return try Self.memoryRecall(from: response)
    }

    /// A complete, byte-bounded result for one quiet GPT-Live append. Never
    /// shorten this at a character or line boundary: a fact can be multiline.
    /// `providerTimeoutMilliseconds` is the host's configured recall deadline
    /// (100–2000 ms), read from `/memory/context`; the transport waits past it.
    func recallMemory(query: String, maxUTF8Bytes: Int, turn: GPTLiveMemoryTurn? = nil,
                      providerTimeoutMilliseconds: Int = 750) async throws -> String {
        guard (1...4000).contains(maxUTF8Bytes) else {
            throw GeminiLiveMemoryError(reason: "The memory byte budget is invalid")
        }
        guard (Self.automaticMemoryProviderMinimumMilliseconds...Self.automaticMemoryProviderMaximumMilliseconds)
            .contains(providerTimeoutMilliseconds) else {
            throw GeminiLiveMemoryError(reason: "The memory timeout budget is invalid")
        }
        var body: [String: Any] = ["query": query, "max_utf8_bytes": maxUTF8Bytes,
                                   "timeout_ms": providerTimeoutMilliseconds]
        if let turn { body["voice_turn"] = turn.requestBody }
        let transportTimeout = max(Self.automaticMemoryTimeoutMilliseconds,
                                   providerTimeoutMilliseconds + Self.automaticMemoryHTTPGraceMilliseconds)
        let response = try await fetch(
            scoped(Self.memoryRecallPath), "POST", body,
            timeoutMilliseconds: transportTimeout
        )
        guard response["ok"] as? Bool == true,
              let available = response["available"] as? Bool,
              let text = response["results"] as? String else {
            throw GeminiLiveMemoryError(reason: "Hermes memory is not available for this voice lookup")
        }
        if !available {
            guard text.isEmpty else {
                throw GeminiLiveMemoryError(reason: "Hermes memory returned an invalid voice lookup")
            }
            return ""
        }
        // A healthy no-match or an old host's oversized answer is an
        // omission, not a failed backend that needs a retry cooldown.
        return text.utf8.count <= maxUTF8Bytes ? text : ""
    }

    // MARK: Parsing (static for tests)

    /// The most memory a conversation's instructions carry.
    static let memoryContextLimit = 8000
    /// The most a single recall hands the model.
    static let memoryRecallLimit = 4000

    static func memoryContext(from response: [String: Any]) -> GeminiLiveMemoryContext? {
        guard response["ok"] as? Bool == true, response["available"] as? Bool == true else { return nil }
        let text = String((response["context"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(memoryContextLimit))
        let canRecall = response["recall"] as? Bool == true
        guard !text.isEmpty || canRecall else { return nil }
        let timeout: Int
        if let value = response["voice_recall_timeout_ms"] as? Int,
           (Self.automaticMemoryProviderMinimumMilliseconds...Self.automaticMemoryProviderMaximumMilliseconds).contains(value) {
            timeout = value
        } else {
            timeout = Self.automaticMemoryProviderTimeoutMilliseconds
        }
        return GeminiLiveMemoryContext(text: text, canRecall: canRecall,
                                       automaticRecallTimeoutMilliseconds: timeout)
    }

    /// The most persona a conversation's instructions carry.
    static let personalityLimit = 8000

    static func personality(from response: [String: Any]) -> String? {
        guard response["ok"] as? Bool == true, response["available"] as? Bool == true else { return nil }
        let text = String((response["text"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(personalityLimit))
        return text.isEmpty ? nil : text
    }

    static func memoryRecall(from response: [String: Any]) throws -> String {
        guard response["ok"] as? Bool == true, response["available"] as? Bool != false,
              let results = response["results"] as? String else {
            let reason = response["detail"] as? String ?? response["error"] as? String ?? response["reason"] as? String
            throw GeminiLiveMemoryError(reason: reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Hermes memory is not available")
        }
        return String(results.trimmingCharacters(in: .whitespacesAndNewlines).prefix(memoryRecallLimit))
    }

    static func webResults(from response: [String: Any]) throws -> [GeminiLiveWebResult] {
        guard response["ok"] as? Bool == true, let items = response["results"] as? [[String: Any]] else {
            let reason = response["detail"] as? String ?? response["error"] as? String ?? response["reason"] as? String
            throw GeminiLiveWebSearchError(reason: reason.flatMap { $0.isEmpty ? nil : $0 } ?? "The Hermes web search returned no results")
        }
        return items.compactMap { item in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            return GeminiLiveWebResult(
                title: item["title"] as? String ?? "",
                url: url,
                snippet: item["snippet"] as? String ?? ""
            )
        }
    }

    static func isMissingRoute(_ error: DashboardTicketBridgeError) -> Bool {
        if case .http(let status, _) = error { return status == 404 || status == 410 }
        return false
    }

    static func availability(from response: [String: Any]) -> GeminiLiveAvailability {
        let reason = response["reason"] as? String ?? response["error"] as? String
        guard response["ok"] as? Bool == true else { return .unavailable(reason: reason) }
        guard response["available"] as? Bool == true else { return .unavailable(reason: reason) }
        let model = (response["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? GeminiLiveProtocol.model
        return .available(model: model)
    }

    static func token(from response: [String: Any]) throws -> GeminiLiveToken {
        guard response["ok"] as? Bool == true else {
            let reason = response["reason"] as? String ?? response["error"] as? String
            throw GeminiLiveTokenError.unavailable(.unavailable(reason: reason))
        }
        guard let token = response["token"] as? String, !token.isEmpty,
              let urlString = response["websocket_url"] as? String,
              let url = URL(string: urlString),
              url.scheme?.lowercased() == "wss" else {
            throw GeminiLiveTokenError.malformedResponse
        }
        let model = (response["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? GeminiLiveProtocol.model
        return GeminiLiveToken(
            token: token,
            expiresAt: date(response["expires_at"]),
            newSessionExpiresAt: date(response["new_session_expires_at"]),
            model: model,
            webSocketURL: url,
            voice: response["voice"] as? String
        )
    }

    /// ISO 8601 (with or without fractional seconds) or epoch seconds.
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue) }
        guard let string = value as? String, !string.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
