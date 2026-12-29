//
//  WatchToolGrantClient.swift
//  Conduit
//
//  Asks the Hermes host's conduit_push plugin for a Watch call's tool grant
//  and ends it again (designs/apple-watch-voice-direct.md, "Wrist-down
//  tools through the relay"). The grant lets the Watch run web_search and
//  chat reads through the push relay while it can't reach this phone,
//  and with the user's job setting Hermes jobs: one call, one profile,
//  those tools, half an hour, a call and job budget. It goes to the Watch
//  only; nothing here logs or keeps its keys.
//

import Foundation

@MainActor
final class WatchToolGrantClient {
    static let grantPath = "/api/plugins/conduit_push/watch-tools/grant"
    static let revokePath = "/api/plugins/conduit_push/watch-tools/revoke"
    /// Short: the grant is asked for while the call is set up, and a call
    /// without one still works through this phone.
    static let timeoutMilliseconds = 4_000

    private let request: GeminiLiveTokenClient.Request
    /// The query parameter naming the profile: a grant's bridge, jobs and
    /// chats live in the dashboard process (DashboardPath.conduitProfileParameter).
    private let profileParameter: @MainActor () -> String

    init(request: @escaping GeminiLiveTokenClient.Request, profileParameter: @escaping @MainActor () -> String = { "profile" }) {
        self.request = request
        self.profileParameter = profileParameter
    }

    /// A client for whichever Hermes dashboard is active when it asks.
    static func activeDashboard() -> WatchToolGrantClient {
        WatchToolGrantClient(request: { path, method, body, timeout in
            guard let bridge = AppStateRuntimeRegistry.shared.appState.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        }, profileParameter: {
            AppStateRuntimeRegistry.shared.appState.notifierPlugin.dashboardProfileParameter
        })
    }

    private func path(_ path: String, profile: String) -> String {
        DashboardPath.withProfile(path, profile: profile, parameter: profileParameter())
    }

    /// Throws when the host can't grant one: an older plugin or relay, no
    /// notification pairing, no network. The call's lookups then go
    /// through this phone only, as before.
    /// `maxJobs`, `jobOptions` (the voice-job model, provider and
    /// reasoning effort) and `carryJobsFrom` (a renewal's previous grant,
    /// whose jobs move to the new one) and `jobProfiles` (the user's other
    /// profiles a job may run on) go with job tools only. `audio`
    /// adds the call's audio bridge (GPT-Live on the Watch), which starts
    /// on the host with the grant. `audioBilling` is who pays for it, which
    /// the host repeats in the grant; on Nous credits it ends the call after
    /// `audioLimitMinutes`.
    /// `answerSessions`: the chat of the call from Hermes the grant's
    /// answer_call may answer (WatchCallAnswer), with that tool only;
    /// `answerApprovals` lets it approve or deny there (plugin 0.70).
    /// `freshChat` keeps the call out of the bot's Bot Chat; a host that
    /// knows how repeats it in the grant (`usesBotChatAnyway`).
    func grant(tools: [String], profile: String, maxJobs: Int? = nil, jobOptions: [String: String] = [:], carryJobsFrom: String? = nil, jobProfiles: [String] = [], audio: Bool = false, audioBilling: GPTLiveBilling = .subscription, audioLimitMinutes: Int = 0, answerSessions: [String] = [], answerApprovals: Bool = false, memoryScope: UUID? = nil, memoryRecall: Bool = false, freshChat: Bool = false) async throws -> WatchVoiceWire.DirectToolGrant {
        // A legacy host ignores these fields. Never give it a standalone
        // recall_memory grant masquerading as revocable memory.
        var body: [String: Any] = ["tools": tools.filter { $0 != WatchToolAnswer.recallMemory }]
        if let memoryScope {
            body["memory_scope"] = memoryScope.uuidString.lowercased()
            body["memory_recall"] = memoryRecall
        }
        if freshChat { body["fresh_chat"] = true }
        if audio { body["audio"] = true }
        if audio, audioBilling == .nous {
            body["audio_billing"] = audioBilling.rawValue
            body["audio_limit_minutes"] = audioLimitMinutes
        }
        if tools.contains(WatchCallAnswer.tool), !answerSessions.isEmpty {
            body["answer_sessions"] = Array(answerSessions.prefix(4))
            if answerApprovals { body["answer_approvals"] = true }
        }
        if !WatchJobAnswer.tools.isDisjoint(with: tools) {
            if let maxJobs { body["max_jobs"] = maxJobs }
            if !jobOptions.isEmpty { body["job_options"] = jobOptions }
            if let carryJobsFrom { body["carry_jobs_from"] = carryJobsFrom }
            if !jobProfiles.isEmpty { body["job_profiles"] = jobProfiles }
        }
        let response = try await request(
            path(Self.grantPath, profile: profile),
            "POST",
            body,
            Self.timeoutMilliseconds
        )
        guard var grant = Self.grant(from: response) else { throw WatchDirectPrepareError(AppLocalization.string("The Watch tool grant couldn't be read.", table: .watchCarPlay)) }
        if let memoryScope, WatchMemoryRead.flag(response["ok"]),
           response["memory_scope"] as? String == memoryScope.uuidString.lowercased(),
           grant.tools.contains(WatchMemoryRead.tool) {
            grant.memoryScope = memoryScope
        }
        return grant
    }

    /// Best effort: an unrevoked grant ends on its own within the half hour.
    func revoke(grantID: String, profile: String) async {
        _ = try? await request(
            path(Self.revokePath, profile: profile),
            "POST",
            ["grant_id": grantID],
            Self.timeoutMilliseconds
        )
    }

    static let audioStatusPath = "/api/plugins/conduit_push/watch-audio/status"
    static let audioPreparePath = "/api/plugins/conduit_push/watch-audio/prepare"

    /// GPT-Live's WebRTC runtime on the host: ready, preparing, failed or
    /// missing, with the host's reason when it isn't ready.
    struct AudioRuntime: Equatable {
        var runtime: String
        var reason: String?
    }

    /// Starts making the runtime unless it's there or on its way. The host
    /// makes it in the background and answers at once.
    func prepareAudio(profile: String) async throws -> AudioRuntime {
        let response = try await request(path(Self.audioPreparePath, profile: profile), "POST", [:], Self.timeoutMilliseconds)
        return Self.audioRuntime(from: response)
    }

    func audioStatus(profile: String) async throws -> AudioRuntime {
        let response = try await request(path(Self.audioStatusPath, profile: profile), "GET", nil, Self.timeoutMilliseconds)
        return Self.audioRuntime(from: response)
    }

    static func audioRuntime(from response: [String: Any]) -> AudioRuntime {
        let engines = response["engines"] as? [String: Any]
        let gptLive = engines?[WatchAudioBridgeWire.gptLive] as? [String: Any]
        return AudioRuntime(runtime: gptLive?["runtime"] as? String ?? "missing", reason: gptLive?["reason"] as? String)
    }

    static func grant(from response: [String: Any]) -> WatchVoiceWire.DirectToolGrant? {
        guard response["ok"] as? Bool == true,
              let grantID = response["grant_id"] as? String, !grantID.isEmpty,
              let relayURL = response["relay_url"] as? String, relayURL.hasPrefix("https://"),
              let key = response["key"] as? String, !key.isEmpty,
              let watchKey = response["watch_key"] as? String, !watchKey.isEmpty,
              let tools = response["tools"] as? [String], !tools.isEmpty,
              let maxCalls = response["max_calls"] as? Int, maxCalls > 0 else { return nil }
        var bridge: WatchVoiceWire.AudioBridge?
        if let audio = response["audio"] as? [String: Any],
           let url = audio["url"] as? String, url.hasPrefix("wss://"),
           let version = audio["version"] as? Int {
            bridge = .init(url: url, version: version, engines: audio["engines"] as? [String] ?? [], billing: audio["billing"] as? String)
        }
        return WatchVoiceWire.DirectToolGrant(
            grantID: grantID,
            relayURL: relayURL,
            key: key,
            watchKey: watchKey,
            expiresAt: GeminiLiveTokenClient.date(response["expires_at"]),
            tools: tools,
            maxCalls: maxCalls,
            maxJobs: response["max_jobs"] as? Int,
            jobsCarriedFrom: response["jobs_carried_from"] as? String,
            audio: bridge,
            hostJobProfiles: response["job_profiles"] as? [String],
            freshChat: response["fresh_chat"] as? Bool == true ? true : nil
        )
    }

    /// Whether the host would put a call the user wants in a fresh chat into
    /// the bot's Bot Chat all the same: a plugin that doesn't know the ask
    /// leaves it out of the grant. Only a grant that opens chats on the host
    /// counts: one with jobs, or a Local Live call's.
    static func usesBotChatAnyway(_ grant: WatchVoiceWire.DirectToolGrant, freshChat: Bool, localLive: Bool = false) -> Bool {
        freshChat && grant.freshChat != true && (localLive || !WatchJobAnswer.tools.isDisjoint(with: grant.tools))
    }
}
