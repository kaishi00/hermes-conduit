import CryptoKit
import Foundation

/// A guest device's keys for one owner: an Ed25519 key that signs (its
/// inbox is named after it) and an X25519 key envelopes are sealed to.
struct GuestKeys: Codable, Equatable, Sendable {
    var signPrivate: Data
    var signPublic: Data
    var sealPrivate: Data
    var sealPublic: Data

    var inbox: String { RoomEnvelope.inboxID(signPublic) }

    static func generate() -> GuestKeys {
        let sign = Curve25519.Signing.PrivateKey()
        let seal = Curve25519.KeyAgreement.PrivateKey()
        return GuestKeys(signPrivate: sign.rawRepresentation, signPublic: sign.publicKey.rawRepresentation,
                         sealPrivate: seal.rawRepresentation, sealPublic: seal.publicKey.rawRepresentation)
    }

    /// Keys from their private halves (the publics are worked out).
    init(signPrivate: Data, sealPrivate: Data) throws {
        let sign = try Curve25519.Signing.PrivateKey(rawRepresentation: signPrivate)
        let seal = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealPrivate)
        self.init(signPrivate: signPrivate, signPublic: sign.publicKey.rawRepresentation,
                  sealPrivate: sealPrivate, sealPublic: seal.publicKey.rawRepresentation)
    }

    init(signPrivate: Data, signPublic: Data, sealPrivate: Data, sealPublic: Data) {
        self.signPrivate = signPrivate
        self.signPublic = signPublic
        self.sealPrivate = sealPrivate
        self.sealPublic = sealPublic
    }

    func signingKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: signPrivate)
    }
}

enum EnvelopeError: Error, Equatable {
    case malformed, tooLarge, notForMe, wrongSender, badSignature, badSeal, stale

    /// The plugin's code for it (room_envelope.EnvelopeError.code).
    var code: String {
        switch self {
        case .malformed: "malformed"
        case .tooLarge: "too_large"
        case .notForMe: "not_for_me"
        case .wrongSender: "wrong_sender"
        case .badSignature: "bad_signature"
        case .badSeal: "bad_seal"
        case .stale: "stale"
        }
    }
}

/// The rooms mailbox's envelopes, as the plugin's `room_envelope.py` makes
/// and opens them (v1): a header in the clear, a body sealed to the
/// recipient's X25519 key with a fresh ephemeral key (HKDF-SHA256, then
/// ChaCha20-Poly1305 with the header as associated data), all signed with
/// the sender's Ed25519 key. The mailbox sees who sends to whom, never what.
enum RoomEnvelope {
    static let version = 1
    static let maxBytes = 262_144
    static let label = Data("conduit-rooms-envelope-v1".utf8)
    // Seconds since 1970 are 64 bits here: an older Apple Watch's `Int` has 32, which ends in 2038.
    static let maxAt: Int64 = 4_102_444_800
    static let clockSkew: Int64 = 3600
    static let maxAge: Int64 = 7 * 86400 + 3600

    struct Opened: Equatable, Sendable {
        let link: String
        let from: String
        let to: String
        let id: String
        let kind: String
        let at: Int64
        let body: GuestJSON
        let senderSign: Data
    }

    static func inboxID(_ signPublic: Data) -> String {
        Data(SHA256.hash(data: signPublic)).base64URLEncoded()
    }

    /// `body` (a JSON object) sealed to the recipient and signed by `from`, as the bytes to send.
    /// `ephemeral` and `nonce` are for the vector tests only: real sends leave them nil.
    static func seal(_ body: GuestJSON, kind: String, id: String, link: String, from: GuestKeys,
                     toSign: Data, toSeal: Data, at: Int64,
                     ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil,
                     nonce: ChaChaPoly.Nonce? = nil) throws -> Data {
        guard body.isObject, toSign.count == 32, toSeal.count == 32 else { throw EnvelopeError.malformed }
        let header = Header(link: link, from: from.inbox, to: inboxID(toSign), id: id, kind: kind, at: at)
        try header.check()
        let ephemeralKey = ephemeral ?? Curve25519.KeyAgreement.PrivateKey()
        let epkData = ephemeralKey.publicKey.rawRepresentation
        let epk = epkData.base64URLEncoded()
        let key = try bodyKey(ephemeralKey, peer: toSeal, ephemeralPublic: epkData, recipientSeal: toSeal)
        let aad = header.lines(epk: epk)
        let box = try ChaChaPoly.seal(body.encoded(), using: key, nonce: nonce ?? ChaChaPoly.Nonce(), authenticating: aad)
        let nonceText = Data(box.nonce).base64URLEncoded()
        let ciphertext = (box.ciphertext + box.tag).base64URLEncoded()
        let signature = try from.signingKey().signature(for: signed(header, epk: epk, nonce: nonceText, ciphertext: ciphertext))
        let envelope = GuestJSON.obj([
            "v": .int(version), "link": .string(header.link), "from": .string(header.from), "to": .string(header.to),
            "id": .string(header.id), "kind": .string(header.kind), "at": .integer(header.at), "epk": .string(epk),
            "nonce": .string(nonceText), "ct": .string(ciphertext), "sig": .string(signature.base64URLEncoded()),
        ]).encoded()
        guard envelope.count <= maxBytes else { throw EnvelopeError.tooLarge }
        return envelope
    }

    /// The header, unchecked: who it says it's from. Nothing in it counts until `open` checks it.
    static func peek(_ data: Data) throws -> (from: String, link: String, kind: String) {
        let (header, _) = try parse(data)
        return (header.from, header.link, header.kind)
    }

    /// The checked header and body. `senderSign` is the sender's known signing key, or nil for a
    /// first message whose key rides inside the body (`sign`). With `now`, `at` must be fresh.
    static func open(_ data: Data, as keys: GuestKeys, senderSign: Data?, now: Int64? = nil) throws -> Opened {
        let (header, fields) = try parse(data)
        guard header.to == keys.inbox else { throw EnvelopeError.notForMe }
        let signedBytes = signed(header, epk: fields.epk, nonce: fields.nonce, ciphertext: fields.ct)
        guard let signature = Data(base64URL: fields.sig) else { throw EnvelopeError.malformed }
        if let senderSign {
            guard inboxID(senderSign) == header.from else { throw EnvelopeError.wrongSender }
            guard verify(senderSign, signedBytes, signature) else { throw EnvelopeError.badSignature }
        }
        let body = try openBody(keys, header: header, fields: fields)
        var checkedSign = senderSign
        if checkedSign == nil {
            guard let inner = body["sign"]?.string, inner.count == 43, let key = Data(base64URL: inner),
                  inboxID(key) == header.from else { throw EnvelopeError.wrongSender }
            guard verify(key, signedBytes, signature) else { throw EnvelopeError.badSignature }
            checkedSign = key
        }
        if let now, header.at < now - maxAge || header.at > now + clockSkew { throw EnvelopeError.stale }
        return Opened(link: header.link, from: header.from, to: header.to, id: header.id, kind: header.kind,
                      at: header.at, body: body, senderSign: checkedSign ?? Data())
    }

    // MARK: - Helpers

    private struct Header {
        let link, from, to, id, kind: String
        let at: Int64

        func check() throws {
            guard RoomEnvelope.matches(link, "^[A-Za-z0-9_-]{1,48}$"),
                  RoomEnvelope.matches(from, "^[A-Za-z0-9_-]{43}$"),
                  RoomEnvelope.matches(to, "^[A-Za-z0-9_-]{43}$"),
                  RoomEnvelope.matches(id, "^[A-Za-z0-9_.:-]{1,128}$"),
                  RoomEnvelope.matches(kind, "^[a-z][a-z0-9_.]{0,63}$"),
                  (0...RoomEnvelope.maxAt).contains(at) else { throw EnvelopeError.malformed }
        }

        func lines(epk: String) -> Data {
            Data([String(data: RoomEnvelope.label, encoding: .utf8)!, String(RoomEnvelope.version), link, from, to, id,
                  kind, String(at), epk].joined(separator: "\n").utf8)
        }
    }

    private struct Fields {
        let epk, nonce, ct, sig: String
    }

    private static let fieldNames: Set<String> = ["v", "link", "from", "to", "id", "kind", "at", "epk", "nonce", "ct", "sig"]

    private static func parse(_ data: Data) throws -> (Header, Fields) {
        guard data.count <= maxBytes else { throw EnvelopeError.tooLarge }
        guard let json = try? GuestJSON.parse(data), let members = json.members,
              Set(members.map(\.key)) == fieldNames, members.count == fieldNames.count,
              json["v"]?.int == version else { throw EnvelopeError.malformed }
        guard let link = json["link"]?.string, let from = json["from"]?.string, let to = json["to"]?.string,
              let id = json["id"]?.string, let kind = json["kind"]?.string, let at = json["at"]?.int64
        else { throw EnvelopeError.malformed }
        let header = Header(link: link, from: from, to: to, id: id, kind: kind, at: at)
        try header.check()
        guard let epk = json["epk"]?.string, matches(epk, "^[A-Za-z0-9_-]{43}$"),
              let nonce = json["nonce"]?.string, matches(nonce, "^[A-Za-z0-9_-]{16}$"),
              let ct = json["ct"]?.string, matches(ct, "^[A-Za-z0-9_-]+$"),
              let sig = json["sig"]?.string, matches(sig, "^[A-Za-z0-9_-]{86}$") else { throw EnvelopeError.malformed }
        return (header, Fields(epk: epk, nonce: nonce, ct: ct, sig: sig))
    }

    private static func signed(_ header: Header, epk: String, nonce: String, ciphertext: String) -> Data {
        header.lines(epk: epk) + Data("\n\(nonce)\n\(ciphertext)".utf8)
    }

    private static func bodyKey(_ privateKey: Curve25519.KeyAgreement.PrivateKey, peer: Data, ephemeralPublic: Data,
                                recipientSeal: Data) throws -> SymmetricKey {
        let shared: SharedSecret
        do {
            shared = try privateKey.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer))
        } catch {
            throw EnvelopeError.badSeal
        }
        // The plugin refuses an all-zero result (sealing.agree).
        guard shared.withUnsafeBytes({ buffer in buffer.contains { $0 != 0 } }) else { throw EnvelopeError.badSeal }
        var info = label
        info.append(Data("\nbody\n".utf8))
        info.append(ephemeralPublic)
        info.append(recipientSeal)
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: label)),
                                              sharedInfo: info, outputByteCount: 32)
    }

    private static func openBody(_ keys: GuestKeys, header: Header, fields: Fields) throws -> GuestJSON {
        guard let ephemeralPublic = Data(base64URL: fields.epk) else { throw EnvelopeError.malformed }
        let ownKey: Curve25519.KeyAgreement.PrivateKey
        do {
            ownKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keys.sealPrivate)
        } catch {
            throw EnvelopeError.badSeal
        }
        let key = try bodyKey(ownKey, peer: ephemeralPublic, ephemeralPublic: ephemeralPublic, recipientSeal: keys.sealPublic)
        guard let nonceData = Data(base64URL: fields.nonce), nonceData.count == 12,
              let sealed = Data(base64URL: fields.ct), sealed.count >= 16 else { throw EnvelopeError.malformed }
        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonceData),
                                               ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: header.lines(epk: fields.epk))
        } catch {
            throw EnvelopeError.badSeal
        }
        guard let body = try? GuestJSON.parse(plaintext), body.isObject else { throw EnvelopeError.malformed }
        return body
    }

    private static func verify(_ signPublic: Data, _ message: Data, _ signature: Data) -> Bool {
        guard signPublic.count == 32, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signPublic) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil && !text.contains("\n")
    }
}
