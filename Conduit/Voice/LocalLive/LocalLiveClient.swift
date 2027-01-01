//
//  LocalLiveClient.swift
//  Conduit
//
//  Local Live runs through the Hermes host: the conduit_push plugin relays
//  the call's audio to the user's speech server, the one Classic voice
//  listens through, and sends the call's turns to Conduit on the same
//  socket. The socket is opened with the same single-use dashboard ticket
//  the speech stream uses.
//

import Foundation

enum LocalLiveClientError: LocalizedError, Equatable {
    case unavailable(String)
    case pluginOff(String)
    case socketUnavailable

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return PluginUpdateAsk.reason(reason) ?? reason
        case .pluginOff(let remedy):
            return remedy
        case .socketUnavailable:
            return AppLocalization.string("Could not open the Local Live connection.", table: .voice)
        }
    }
}

@MainActor
final class LocalLiveClient: LocalLiveConnecting {
    typealias Request = GrokLiveClient.Request
    typealias SocketRequest = GrokLiveClient.SocketRequest
    typealias MintTicket = GrokLiveClient.MintTicket

    private let request: Request
    private let mintTicket: MintTicket
    private let makeSocketRequest: SocketRequest
    private let profile: @MainActor () -> String
    /// The query parameter naming the profile (DashboardPath.conduitProfileParameter).
    private let profileParameter: @MainActor () -> String
    /// The dashboard address, for the model address the status shows.
    private let dashboardBaseURL: @MainActor () -> String?

    init(
        profile: @escaping @MainActor () -> String = { "default" },
        profileParameter: @escaping @MainActor () -> String = { "profile" },
        dashboardBaseURL: @escaping @MainActor () -> String? = { nil },
        request: @escaping Request,
        mintTicket: @escaping MintTicket,
        socketRequest: @escaping SocketRequest
    ) {
        self.profile = profile
        self.profileParameter = profileParameter
        self.dashboardBaseURL = dashboardBaseURL
        self.request = request
        self.mintTicket = mintTicket
        self.makeSocketRequest = socketRequest
    }

    /// Whether the host can run a call: a speech server address set, and a
    /// key the server can use to reach the plugin.
    func status() async throws -> SpeechServerVoiceStatus {
        let response: [String: Any]
        do {
            response = try await request(DashboardPath.withProfile(LocalLiveProtocol.statusPath, profile: profile(), parameter: profileParameter()), "GET", nil, 30_000)
        } catch let error as DashboardTicketBridgeError {
            if let remedy = DashboardTicketBridgeError.pluginOffDetail(of: error) { return .pluginOff(remedy) }
            if GeminiLiveTokenClient.isMissingRoute(error) { return Self.pluginMissing }
            throw error
        }
        return SpeechServerVoiceStatus(response: response, dashboardBaseURL: dashboardBaseURL())
    }

    // Legacy hosts answer the video-only read with full profile status;
    // a MiniCPM audio connection cannot become omni until another dial.
    private var legacyOmni = false

    func prepareVideoConnection() async {
        let path = DashboardPath.withProfile(LocalLiveProtocol.statusPath, profile: profile(), parameter: profileParameter())
        let result = try? await request(path, "GET", nil, 3_000)
        guard !Task.isCancelled else { return }
        let server = result?["speech_server"] as? [String: Any]
        legacyOmni = server?["protocol"] as? String == "map.realtime" && Self.videoEnabled(server?["video"])
    }

    private static func videoEnabled(_ value: Any?) -> Bool {
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }

    func videoPermission() async -> Bool {
        let path = DashboardPath.withProfile(LocalLiveProtocol.statusPath + "?video_only=true",
                                             profile: profile(), parameter: profileParameter())
        guard let result = try? await request(path, "GET", nil, 3_000) else { return false }
        if let server = result["speech_server"] as? [String: Any], server["protocol"] as? String == "map.realtime" {
            return legacyOmni && Self.videoEnabled(server["video"]) && Self.videoEnabled(result["video"])
        }
        return Self.videoEnabled(result["video"])
    }

    func socketRequest() async throws -> URLRequest {
        let ticket = try await mintTicket()
        return try await makeSocketRequest(LocalLiveProtocol.socketPath,
                                           [URLQueryItem(name: "ticket", value: ticket)] + LocalLiveProtocol.profileQueryItems(profile(), parameter: profileParameter()))
    }

    static var pluginMissing: SpeechServerVoiceStatus {
        var status = SpeechServerVoiceStatus(unavailable: LocalLiveProtocol.pluginMissingReason)
        status.pluginMissing = true
        return status
    }

    /// Why a call can't start with this status; nil when it can.
    static func unavailableReason(_ status: SpeechServerVoiceStatus) -> String? {
        guard !status.available else { return nil }
        if let reason = status.reason, !reason.isEmpty { return reason }
        return AppLocalization.string("Local Live is not available on this Hermes server.", table: .voice)
    }
}
