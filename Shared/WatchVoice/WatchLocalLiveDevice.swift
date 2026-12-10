//
//  WatchLocalLiveDevice.swift
//  Conduit and the Conduit Watch app
//
//  A Watch registered as a device (watch_local_live_devices.py on the
//  Hermes host): a Watch whose Local Live calls its Hermes host answers on
//  its own, with no iPhone to wake. The iPhone registers the device once and
//  refreshes it while the app runs, hands the key to the Watch in its
//  application context, and the Watch dials the push relay directly:
//  one sealed call, one sealed answer, and the answer carries the call's
//  whole grant — the same LocalLiveCall the iPhone's localLiveStart answer
//  sends. The sealing mirrors the tool grant's (WatchToolSeal), with the
//  device id in place of the grant id and the plugin's own labels
//  (conduit-watch-local-live/1).
//

import Foundation

/// The device the iPhone gave this Watch, as the application context
/// carries it.
struct WatchLocalLiveDevice: Codable, Equatable {
    /// The relay's device id: the URL segment and the AAD's device binding.
    var deviceID: String
    /// The relay's https base URL.
    var relayURL: String
    /// The 32-byte root (base64url) behind the call and answer keys.
    var key: String
    var expiresAt: Date?
    /// The user lets the Watch start Local Live calls on its own; the
    /// iPhone's setting, off restores the iPhone path alone.
    var enabled: Bool = true
    /// The profile the device was registered on, so a profile switch is
    /// noticed instead of waiting for the TTL.
    var profile: String?
    /// The dashboard that issued it, for the same reason on a switch.
    var dashboardID: String?
    /// The greeting and end phrases the host replays on every call. Held
    /// here so editing them in Settings refreshes the device at once.
    var greeting: String?
    var endPhrases: [String] = []
    /// The registered agent's instructions: the front model is only as
    /// current as the device that carries it.
    var agentInstructions: String?

    private enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case relayURL = "relay_url"
        case key
        case expiresAt = "expires_at"
        case enabled, profile, greeting, agentInstructions = "agent_instructions"
        case endPhrases = "end_phrases"
        case dashboardID = "dashboard_id"
    }

    init(deviceID: String, relayURL: String, key: String, expiresAt: Date?,
         enabled: Bool = true, profile: String? = nil, dashboardID: String? = nil,
         greeting: String? = nil, endPhrases: [String] = [], agentInstructions: String? = nil) {
        self.deviceID = deviceID
        self.relayURL = relayURL
        self.key = key
        self.expiresAt = expiresAt
        self.enabled = enabled
        self.profile = profile
        self.dashboardID = dashboardID
        self.greeting = greeting
        self.endPhrases = endPhrases
        self.agentInstructions = agentInstructions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        relayURL = try c.decode(String.self, forKey: .relayURL)
        key = try c.decode(String.self, forKey: .key)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        profile = try c.decodeIfPresent(String.self, forKey: .profile)
        dashboardID = try c.decodeIfPresent(String.self, forKey: .dashboardID)
        greeting = try c.decodeIfPresent(String.self, forKey: .greeting)
        agentInstructions = try c.decodeIfPresent(String.self, forKey: .agentInstructions)
        endPhrases = try c.decodeIfPresent([String].self, forKey: .endPhrases) ?? []
        // The gateway sends epoch seconds, the iPhone an ISO string, and a
        // hand-written fixture either — accept both rather than throw.
        if let seconds = try? c.decodeIfPresent(Double.self, forKey: .expiresAt) {
            expiresAt = Date(timeIntervalSince1970: seconds)
        } else if let stamp = try? c.decodeIfPresent(String.self, forKey: .expiresAt) {
            expiresAt = ISO8601DateFormatter().date(from: stamp) ?? Double(stamp).map { Date(timeIntervalSince1970: $0) }
        } else {
            expiresAt = nil
        }
    }

    /// Encoding must match the decoder above. The synthesized encoder writes
    /// seconds since 2001 while the decoder reads 1970, so a registration
    /// that round-tripped through the keychain came back already expired.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(relayURL, forKey: .relayURL)
        try c.encode(key, forKey: .key)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encodeIfPresent(dashboardID, forKey: .dashboardID)
        try c.encodeIfPresent(greeting, forKey: .greeting)
        try c.encodeIfPresent(agentInstructions, forKey: .agentInstructions)
        try c.encode(endPhrases, forKey: .endPhrases)
        try c.encodeIfPresent(expiresAt?.timeIntervalSince1970, forKey: .expiresAt)
    }

    /// Whether this device can answer a call now: on, not closing, and the
    /// relay and key readable. A device a hair from its end is skipped —
    /// the iPhone will have a fresh one any moment.
    func usable(now: Date = Date(), margin: TimeInterval = 60) -> Bool {
        guard enabled, !key.isEmpty, !deviceID.isEmpty,
              relayURL.hasPrefix("https://")
                || relayURL.hasPrefix("http://127.0.0.1")
                || relayURL.hasPrefix("http://localhost") else { return false }
        guard let expiresAt else { return true }
        return expiresAt.timeIntervalSince(now) > margin
    }
}

/// The answer to one device call: the session the iPhone would have sent,
/// as the plugin's poller builds it. `ok: false` carries the host's refusal,
/// worded for the Watch.
struct WatchLocalLiveAnswer: Codable, Equatable {
    var ok: Bool
    var grant: WatchVoiceWire.DirectToolGrant?
    var greeting: String?
    var endPhrases: [String]?
    var status: Int?
    var error: String?

    private enum CodingKeys: String, CodingKey {
        case ok, grant, greeting, status, error
        case endPhrases = "end_phrases"
    }

    /// The call the device's answer opens, or the reason it can't.
    enum Outcome: Equatable {
        case call(WatchVoiceWire.LocalLiveCall)
        case refused(String)
    }

    var outcome: Outcome {
        guard ok, let grant, let audio = grant.audio, audio.engines.contains(WatchAudioBridgeWire.localLive) else {
            return .refused(error ?? (grant == nil ? "The host couldn't open the call's grant." : "This host's Local Live isn't ready for the Watch."))
        }
        return .call(.init(grant: grant, greeting: greeting, endPhrases: endPhrases))
    }
}
