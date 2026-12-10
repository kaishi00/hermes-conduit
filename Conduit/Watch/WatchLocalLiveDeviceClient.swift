//
//  WatchLocalLiveDeviceClient.swift
//  Conduit
//
//  Registers this user's Apple Watch as a device (watch_local_live_devices.py
//  on the Hermes host), so its Local Live calls reach Hermes without waking
//  this phone. The client mints a 32-byte device key, gives the host the
//  key and the call's grant shape (its web_search tool, the greeting and
//  end phrases), and returns the device to store and share with the Watch
//  in its application context. The key is regenerated on every
//  registration; the id stays the same while the device lives, and the
//  relay treats a re-registration as a refresh.
//

import CryptoKit
import Foundation

@MainActor
final class WatchLocalLiveDeviceClient {
    static let registerPath = "/api/plugins/conduit_push/watch-devices/register"
    static let revokePath = "/api/plugins/conduit_push/watch-devices/revoke"
    /// A device a day old (DEVICE_TTL_S), refreshed on every launch.
    static let deviceTTL = TimeInterval(24 * 3600)
    /// Re-register once this little is left, so the Watch is never left
    /// holding an expired device while the app is being used.
    static let renewMargin = TimeInterval(4 * 3600)
    /// The Watch skips a device this close to its end (Watch side).
    static let expiryMargin = TimeInterval(60)

    private let request: GeminiLiveTokenClient.Request
    private let profileParameter: @MainActor () -> String

    init(request: @escaping GeminiLiveTokenClient.Request, profileParameter: @escaping @MainActor () -> String = { "profile" }) {
        self.request = request
        self.profileParameter = profileParameter
    }

    /// A client for whichever Hermes dashboard is active when it asks.
    static func activeDashboard() -> WatchLocalLiveDeviceClient {
        WatchLocalLiveDeviceClient(request: { path, method, body, timeout in
            guard let bridge = AppStateRuntimeRegistry.shared.appState.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        }, profileParameter: {
            AppStateRuntimeRegistry.shared.appState.notifierPlugin.dashboardProfileParameter
        })
    }

    private func path(_ path: String, profile: String) -> String {
        DashboardPath.withProfile(path, profile: profile, parameter: profileParameter())
    }

    /// What one of the device's calls carries, as the phone's Local Live
    /// grant request would send it: the tool set, the jobs as the user
    /// allows, and the spoken phrases the answer returns.
    struct Registration: Equatable {
        var profile: String
        var tools: [String]
        var maxJobs: Int?
        var jobOptions: [String: String]
        var jobProfiles: [String]
        var greeting: String?
        var endPhrases: [String]
        /// The phone's voice-approval setting, carried so a device call can
        /// ask for approvals with no iPhone present.
        var voiceApprovals: Bool = false
    }

    /// Registers the device (or refreshes it), and returns it for the
    /// application context. Throws when the host or relay can't take one:
    /// the Watch then starts its calls the old way, through this phone.
    func register(_ registration: Registration, deviceID: String? = nil, ttlS: Int = Int(WatchLocalLiveDeviceClient.deviceTTL),
                  agent: LocalLiveProtocol.AgentSetup? = nil) async throws -> WatchLocalLiveDevice {
        var grantBody: [String: Any] = ["tools": registration.tools]
        if let maxJobs = registration.maxJobs { grantBody["max_jobs"] = maxJobs }
        if !registration.jobOptions.isEmpty { grantBody["job_options"] = registration.jobOptions }
        if !registration.jobProfiles.isEmpty { grantBody["job_profiles"] = registration.jobProfiles }
        grantBody["voice_approvals"] = registration.voiceApprovals
        // The same frame the phone sends as conduit.agent, so a call the
        // Watch dials answers in agent mode exactly as the phone's does.
        if let agent { grantBody["agent"] = LocalLiveProtocol.agentConfigure(agent) }
        var body: [String: Any] = [
            "device_id": deviceID ?? Self.newDeviceID(),
            "device_key": WatchToolSeal.base64URL(Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })),
            "ttl_s": ttlS,
            "grant_body": grantBody,
        ]
        if let greeting = registration.greeting { body["greeting"] = greeting }
        if !registration.endPhrases.isEmpty { body["end_phrases"] = registration.endPhrases }
        let response = try await request(path(Self.registerPath, profile: registration.profile), "POST", body, 4_000)
        guard response["ok"] as? Bool == true,
              let id = response["device_id"] as? String, id.count == 22,
              let key = response["device_key"] as? String, !key.isEmpty,
              let relayURL = response["relay_url"] as? String,
                  relayURL.hasPrefix("https://")
                    || relayURL.hasPrefix("http://localhost")
                    || relayURL.hasPrefix("http://127.0.0.1") else {
            throw WatchDirectPrepareError(AppLocalization.string("Hermes couldn't register your Watch for Local Live.", table: .watchCarPlay))
        }
        return WatchLocalLiveDevice(
            deviceID: id,
            relayURL: relayURL,
            key: key,
            expiresAt: GeminiLiveTokenClient.date(response["expires_at"]) ?? Date().addingTimeInterval(Self.deviceTTL),
            enabled: true
        )
    }

    /// Best effort: the device ends on its own when it expires.
    func revoke(deviceID: String, profile: String) async {
        _ = try? await request(path(Self.revokePath, profile: profile), "POST", ["device_id": deviceID], 4_000)
    }

    /// A new device id: 16 random bytes, base64url (the relay's 22 chars).
    static func newDeviceID() -> String {
        WatchToolSeal.base64URL(Data(SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) }))
    }
}
