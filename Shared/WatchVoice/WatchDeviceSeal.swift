//
//  WatchDeviceSeal.swift
//  Conduit and the Conduit Watch app
//
//  The sealing of a device's Local Live calls: WatchToolSeal's scheme on
//  the device labels (conduit-watch-local-live-v1), with the AAD bound to
//  the device id in place of the grant id — so a sealed call belongs to its
//  device and its one request id, and the relay can neither read it nor
//  move it to another device. Mirrored in the plugin's
//  watch_local_live_devices.py, and pinned by golden vectors in
//  notifier/tests/test_watch_local_live_devices_relay_e2e.py: for a 32-byte
//  secret of 00..1f, device id "0123456789012345678901" and rid
//  "abcdefghijklmnopqrstuvwx", the call key is
//  55f6e71b3200b9b68bf80e28ab5df41386d237769031d3a3f6d1137cd157e4ae.
//

import CryptoKit
import Foundation

enum WatchDeviceSeal {
    enum Direction: String {
        /// What the Watch asks its host.
        case call
        /// What the host answers.
        case result
    }

    struct Keys {
        let call: SymmetricKey
        let result: SymmetricKey

        /// Nil unless `root` is 32 bytes.
        init?(root: Data) {
            guard root.count == 32 else { return nil }
            let material = SymmetricKey(data: root)
            func derive(_ direction: Direction) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: material,
                    salt: Data(WatchDeviceSeal.salt.utf8),
                    info: Data(WatchDeviceSeal.info(direction).utf8),
                    outputByteCount: 32
                )
            }
            call = derive(.call)
            result = derive(.result)
        }

        func key(_ direction: Direction) -> SymmetricKey {
            direction == .call ? call : result
        }
    }

    static let salt = "conduit-watch-local-live-v1"

    static func info(_ direction: Direction) -> String {
        switch direction {
        case .call: return "conduit-watch-local-live-v1 call watch-to-host"
        case .result: return "conduit-watch-local-live-v1 result host-to-watch"
        }
    }

    static func associatedData(_ direction: Direction, deviceID: String, rid: String) -> Data {
        Data(["conduit-watch-local-live/1", direction.rawValue, "device=\(deviceID)", "rid=\(rid)"].joined(separator: "\n").utf8)
    }

    /// A fixed nonce is for test vectors only.
    static func seal(
        _ plaintext: Data,
        keys: Keys,
        direction: Direction,
        deviceID: String,
        rid: String,
        nonce: ChaChaPoly.Nonce = ChaChaPoly.Nonce()
    ) throws -> WatchToolSeal.Sealed {
        let box = try ChaChaPoly.seal(
            plaintext,
            using: keys.key(direction),
            nonce: nonce,
            authenticating: associatedData(direction, deviceID: deviceID, rid: rid)
        )
        let nonceBytes = box.nonce.withUnsafeBytes { Data($0) }
        return .init(n: WatchToolSeal.base64URL(nonceBytes), ct: WatchToolSeal.base64URL(box.ciphertext + box.tag))
    }

    static func open(_ sealed: WatchToolSeal.Sealed, keys: Keys, direction: Direction, deviceID: String, rid: String) throws -> Data {
        guard let nonceBytes = WatchToolSeal.data(base64URL: sealed.n), nonceBytes.count == 12,
              let combined = WatchToolSeal.data(base64URL: sealed.ct), combined.count >= 16,
              let nonce = try? ChaChaPoly.Nonce(data: nonceBytes),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: combined.dropLast(16), tag: combined.suffix(16)) else {
            throw WatchToolSeal.Failure.malformed
        }
        do {
            return try ChaChaPoly.open(box, using: keys.key(direction), authenticating: associatedData(direction, deviceID: deviceID, rid: rid))
        } catch {
            throw WatchToolSeal.Failure.didNotVerify
        }
    }
}
