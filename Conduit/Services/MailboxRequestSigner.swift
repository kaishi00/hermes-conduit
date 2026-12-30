import CryptoKit
import Foundation

/// How an inbox's owner signs a rooms mailbox request (hermes-conduit-notifier
/// `room_mailbox.owner_authorization`): Ed25519 over
/// `mailbox-v1\nMETHOD\nhost\npath?query\nts\nnonce\nb64url(sha256(body))`.
/// Phone sign-in (`ComputerSignIn`) and guest access (`GuestMailbox`) use it.
enum MailboxRequestSigner {
    static func signedMessage(method: String, host: String, target: String, ts: Int64, nonce: String, body: Data) -> Data {
        let parts = ["mailbox-v1", method.uppercased(), host, target, String(ts), nonce,
                     Data(SHA256.hash(data: body)).base64URLEncoded()]
        return Data(parts.joined(separator: "\n").utf8)
    }

    static func authorization(_ key: Curve25519.Signing.PrivateKey, method: String, host: String, target: String,
                              body: Data, ts: Int64, nonce: String) throws -> String {
        let signature = try key.signature(for: signedMessage(method: method, host: host, target: target, ts: ts, nonce: nonce, body: body))
        return "Mailbox-Ed25519 ts=\(ts),nonce=\(nonce),sig=\(signature.base64URLEncoded())"
    }

    /// A fresh nonce (18 random bytes): a retry or a second poll in one second never reads as a replay.
    static func newNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<18).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64URLEncoded()
    }
}
