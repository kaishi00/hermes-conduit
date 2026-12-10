//
//  WatchLocalLiveCallClient.swift
//  Conduit Watch
//
//  Dials the push relay for one Local Live call as a registered device
//  (watch_local_live_devices.py on the Hermes host): the Watch seals a
//  `{rid, call}` payload with its device key, POSTs it with the device key
//  as the bearer, and the relay holds the call until the Hermes profile
//  polls it. The host builds the call's whole grant — the same LocalLiveCall
//  the iPhone's localLiveStart answer sends — seals it back with the same
//  device key, and the Watch opens it. One HTTPS round trip: no iPhone
//  anywhere in the path.
//
//  Confidentiality: the device key is both the bearer credential and the seal
//  key, so the relay holds everything needed to open the payload — it can
//  decrypt the call and dial as the device. It is a routing layer, not a trust
//  boundary. Anyone who steals the key owns the device until its TTL expires.
//

import Foundation

enum WatchLocalLiveCallClient {
    /// The relay holds a device call this long for the host (CALL_WAIT_MS).
    static let relayWait = TimeInterval(25)
    /// Answer before the relay does, so the Watch falls back to the iPhone
    /// while the call is still open rather than after it dies.
    static let timeout = TimeInterval(20)

    enum CallError: Error, Equatable {
        case noDevice
        /// A device is registered, but its key won't parse: re-register
        /// rather than wait, since waiting on it will never succeed.
        case badKey
        case transport(String)
        case refused(String)
    }

    /// The URL one device's calls go to.
    static func callURL(device: WatchLocalLiveDevice) -> String {
        device.relayURL.hasSuffix("/")
            ? device.relayURL + "v1/watch-local-live/devices/\(device.deviceID)/calls"
            : device.relayURL + "/v1/watch-local-live/devices/\(device.deviceID)/calls"
    }

    /// Ask the host for a Local Live call under `device`. `call` is the
    /// plaintext the host reads — `{surface, engine}` — and the rid is the
    /// request id both sides bind the seal to.
    static func call(device: WatchLocalLiveDevice, call: [String: Any] = ["surface": "watch", "engine": WatchAudioBridgeWire.localLive]) async throws -> WatchLocalLiveAnswer {
        guard device.usable() else { throw CallError.noDevice }
        // A key that fails to parse is not the same as no device: the caller
        // must know a registration is on hand but poisoned, so it can fall
        // back or re-register instead of waiting on a device that exists.
        guard let root = WatchToolSeal.data(base64URL: device.key), let keys = WatchDeviceSeal.Keys(root: root)
        else { throw CallError.badKey }
        guard let url = URL(string: callURL(device: device)) else { throw CallError.badKey }
        let rid = WatchToolSeal.newRequestID()
        let sealed: WatchToolSeal.Sealed
        do {
            sealed = try WatchDeviceSeal.seal(
                try WatchToolSeal.json(["rid": rid, "call": call]),
                keys: keys, direction: .call, deviceID: device.deviceID, rid: rid
            )
        } catch {
            throw CallError.transport("Couldn't seal the call.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(device.key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let envelope: [String: String] = ["rid": rid, "n": sealed.n, "ct": sealed.ct]
        guard let body = try? JSONSerialization.data(withJSONObject: envelope) else { throw CallError.transport("Couldn't encode the call.") }
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw CallError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw CallError.transport("No response.") }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CallError.transport("The relay sent back something unreadable.")
        }
        // The relay's own answers: no host to ask, or the host was too slow.
        if let error = json["error"] as? String { throw CallError.refused(error) }
        let n = json["n"] as? String ?? ""
        let ct = json["ct"] as? String ?? ""
        guard !n.isEmpty, !ct.isEmpty else { throw CallError.transport("The host's answer had no envelope.") }
        let reply = WatchToolSeal.Sealed(n: n, ct: ct)
        guard let answerData = try? WatchDeviceSeal.open(reply, keys: keys, direction: .result, deviceID: device.deviceID, rid: rid) else {
            throw CallError.transport("The host's answer didn't verify.")
        }
        // The plugin emits expires_at as "%Y-%m-%dT%H:%M:%SZ", which a bare
        // decoder reads as garbage and throws on. The iPhone parses this same
        // field by hand (GeminiLiveTokenClient.date); the Watch declares it.
        // The answer is decrypted application data — a raw dump here puts the
        // grant's persona and instructions in Console.app.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let answer = try? decoder.decode(WatchLocalLiveAnswer.self, from: answerData)
        if answer == nil {
            do { _ = try decoder.decode(WatchLocalLiveAnswer.self, from: answerData) }
            catch { NSLog("[answer] decode error: %@", String(describing: error)) }
        }
        guard let answer else { throw CallError.transport("The host's answer was unreadable.") }
        NSLog("[answer] ok=%@ grantNil=%@ error=%@",
              answer.ok ? "yes" : "no",
              answer.grant == nil ? "YES" : "no",
              answer.error ?? "none")
        return answer.ok ? answer : .init(ok: false, status: answer.status, error: answer.error ?? "Hermes couldn't open the call.")
    }
}
