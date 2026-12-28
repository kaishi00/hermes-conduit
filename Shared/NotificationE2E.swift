import CryptoKit
import Foundation
import Security

/// End-to-end encrypted notification content (#431), shared by Conduit and
/// its Notification Service Extension.
///
/// Each relay pairing gets a 32-byte root secret created on this iPhone and
/// handed to the Hermes notifier plugin over the dashboard connection, so it
/// never passes through the push relay or APNs. Both sides derive separate
/// keys from it with HKDF-SHA256 (gateway → device content, device → gateway
/// clarify answers) and seal with ChaCha20-Poly1305. The associated data binds
/// every envelope to its pairing and to the fields the relay can see.
///
/// Wire format and derivation mirror hermes-conduit-notifier's `e2e.py`;
/// NotificationE2ETests checks both against vectors produced by it.
enum NotificationE2E {
    static let appGroup = "group.com.milim.relay.notifications"
    static let userInfoKey = "conduit_e2e"
    static let answerPrefix = "e2e1."
    static let maxAge: TimeInterval = 24 * 60 * 60
    static let maxClockSkew: TimeInterval = 60 * 60

    private static let salt = Data("conduit-e2e-v1".utf8)
    private static let pushInfo = Data("conduit-e2e-v1 push gateway-to-device".utf8)
    private static let answerInfo = Data("conduit-e2e-v1 answer device-to-gateway".utf8)
    private static let aadTag = "conduit-e2e/1"

    struct Keys {
        let push: SymmetricKey
        let answer: SymmetricKey
    }

    static func keys(secret: Data) -> Keys {
        let root = SymmetricKey(data: secret)
        func derive(_ info: Data) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: salt, info: info, outputByteCount: 32)
        }
        return Keys(push: derive(pushInfo), answer: derive(answerInfo))
    }

    /// A key this old is rotated on the next dashboard connect, by hosts
    /// whose plugin keeps the replaced key (notifier 0.71+); the host asks
    /// with `rotate` and says the same age (plugin E2E_KEY_MAX_AGE_S).
    static let keyMaxAge: TimeInterval = 7 * 24 * 60 * 60
    /// How long a replaced key is kept, here and on the host: pushes and
    /// answers sealed with it before the rotation still open. Same as the
    /// plugin's e2e.PREVIOUS_KEY_GRACE_S.
    static let previousKeyGrace: TimeInterval = 7 * 24 * 60 * 60

    /// The key this iPhone seals a pairing's answers with: the newest one
    /// not replaced by a rotation.
    static func currentRecord(gatewayID: String, installationID: String?, records: [E2EKeyRecord]) -> E2EKeyRecord? {
        records
            .filter { $0.gatewayID == gatewayID && $0.installationID == installationID && $0.retiredAt == nil }
            .max { $0.createdAt < $1.createdAt }
    }

    /// Whether a replaced key is past the grace period and must no longer open
    /// notifications or sealed envelopes.
    static func isExpired(_ record: E2EKeyRecord, now: Date = Date()) -> Bool {
        record.retiredAt.map { now.timeIntervalSince($0) >= previousKeyGrace } ?? false
    }

    /// Replaced keys past the grace period, which nothing opens with anymore.
    static func expiredRecords(_ records: [E2EKeyRecord], now: Date = Date()) -> [E2EKeyRecord] {
        records.filter { isExpired($0, now: now) }
    }

    /// A new pairing key: a random secret and an unrelated random key id.
    static func newRecord(installationID: String, gatewayID: String, dashboardID: String?, profile: String?, now: Date = Date()) -> E2EKeyRecord {
        E2EKeyRecord(
            kid: newKid(),
            secret: randomBytes(32),
            installationID: installationID,
            gatewayID: gatewayID,
            dashboardID: dashboardID,
            profile: profile,
            createdAt: now
        )
    }

    /// A random key id, unrelated to any secret: 32 lowercase hex digits.
    static func newKid() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    // MARK: Envelope

    /// The `conduit_e2e` object exactly as the relay forwarded it.
    struct Envelope: Equatable {
        let kid: String
        let msg: String
        let iat: Int
        let tok: String
        let z: Int
        let req: String
        let nonce: Data
        let ciphertext: Data

        /// Identifies one sealed message across deliveries (replay checks).
        var replayKey: String { "\(kid):\(msg)" }

        init?(_ value: Any?) {
            guard let object = value as? [String: Any],
                  (object["v"] as? NSNumber)?.intValue == 1,
                  let kid = object["kid"] as? String, kid.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
                  let msg = object["msg"] as? String, !msg.isEmpty,
                  let iat = (object["iat"] as? NSNumber)?.intValue, iat > 0,
                  let tok = object["tok"] as? String, tok.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil,
                  let z = (object["z"] as? NSNumber)?.intValue, z == 0 || z == 1,
                  let req = object["req"] as? String,
                  let nonce = (object["n"] as? String).flatMap(NotificationE2E.base64URLDecoded), nonce.count == 12,
                  let ciphertext = (object["ct"] as? String).flatMap(NotificationE2E.base64URLDecoded), ciphertext.count >= 16
            else { return nil }
            self.kid = kid
            self.msg = msg
            self.iat = iat
            self.tok = tok
            self.z = z
            self.req = req
            self.nonce = nonce
            self.ciphertext = ciphertext
        }
    }

    static func pushAAD(kid: String, installationID: String, gatewayID: String, msg: String, type: String, iat: Int, tok: String, z: Int, requestID: String) -> Data {
        Data([
            aadTag, "push", "kid=\(kid)", "inst=\(installationID)", "gw=\(gatewayID)",
            "msg=\(msg)", "type=\(type)", "iat=\(iat)", "tok=\(tok)", "z=\(z)", "req=\(requestID)",
        ].joined(separator: "\n").utf8)
    }

    static func answerAAD(kid: String, installationID: String, gatewayID: String, requestID: String, questionID: String) -> Data {
        Data([
            aadTag, "answer", "kid=\(kid)", "inst=\(installationID)", "gw=\(gatewayID)",
            "req=\(requestID)", "qid=\(questionID)",
        ].joined(separator: "\n").utf8)
    }

    // MARK: Trust

    /// How a delivered notification may be used.
    enum Evaluation {
        /// No envelope, from a pairing that never set up encryption: today's
        /// plaintext behavior.
        case legacy
        /// Unauthenticated: an envelope that doesn't verify, is stale or
        /// unknown, or plaintext for a pairing that has a key. Shows only
        /// generic text and drives no routing or decision card.
        case untrusted(type: String?)
        case verified(Verified)
    }

    struct Verified {
        let record: E2EKeyRecord
        let envelope: Envelope
        let type: String
        /// The decrypted content: title, body, session_id, profile,
        /// stored_session_id, decision.
        let content: [String: Any]

        /// The routing payload Conduit's push parser reads, built only from
        /// authenticated data: the decrypted content, the type bound in the
        /// associated data, and the gateway and dashboard this key was
        /// provisioned for (never the relay's routing stub).
        var routingPayload: [String: Any] {
            var payload = content
            for banner in ["title", "body", "title_label", "session_title", "headline", "place"] { payload.removeValue(forKey: banner) }
            payload["type"] = type
            payload["gateway_id"] = record.gatewayID
            if let dashboardID = record.dashboardID { payload["dashboard_id"] = dashboardID }
            return payload
        }
    }

    /// The key id a sealed push names, read without opening it; nil for plaintext.
    static func envelopeKid(_ userInfo: [AnyHashable: Any]) -> String? {
        Envelope(userInfo[userInfoKey])?.kid
    }

    /// What the extension keeps of a sealed push it couldn't verify or show with routing:
    /// only the key id it was sealed for, so the app can still open the guest home for a
    /// guest key that was removed or has expired, never a dashboard.
    static let guestHomeOnlyKey = "conduit_guest_home_kid"

    /// The key id a push kept as guest-home-only names, if it is one.
    static func guestHomeKid(_ userInfo: [AnyHashable: Any]) -> String? {
        userInfo[guestHomeOnlyKey] as? String
    }

    /// The relay's routing stub (top-level `conduit`, else `body.conduit`).
    static func routingStub(_ userInfo: [AnyHashable: Any]) -> [String: Any]? {
        (userInfo["conduit"] as? [String: Any]) ?? ((userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any])
    }

    /// A plaintext push's routing, from the copy that carries the most. The
    /// relay's optimized APNs layout keeps a structured decision, a call's
    /// details (#449) and a turn's group room (issue 2064) ONLY in
    /// body.conduit, with the top-level conduit copy reduced to a routing
    /// stub for raw-APNs readers, so whichever copy carries one wins, nested
    /// first. The relay builds body.conduit from that same stub, so a nested
    /// copy naming another chat, type or pairing than the stub `evaluate`
    /// checked is not taken. Payloads with none fall back to plain routing,
    /// preferring the legacy top-level copy.
    static func plaintextRouting(_ userInfo: [AnyHashable: Any]) -> [String: Any] {
        let direct = userInfo["conduit"] as? [String: Any]
        let nested = (userInfo["body"] as? [String: Any])?["conduit"] as? [String: Any]
        func carriesMore(_ copy: [String: Any]?) -> Bool {
            copy?["decision"] is [String: Any] || copy?["call"] is [String: Any] || copy?["room"] is [String: Any]
        }
        func agreesWithStub(_ copy: [String: Any]) -> Bool {
            guard let direct else { return true }
            return routingIdentity.allSatisfy { (copy[$0] as? String) == (direct[$0] as? String) }
        }
        if carriesMore(nested), let nested, agreesWithStub(nested) { return nested }
        if carriesMore(direct) { return direct ?? [:] }
        return direct ?? nested ?? [:]
    }

    /// The stub's fields that say which push this is and where it's from.
    private static let routingIdentity = ["type", "session_id", "profile", "gateway", "gateway_id", "dashboard_id"]

    /// `knownGatewayIDs` are the keyless relay pairings this iPhone may still
    /// trust plaintext from (see `knownGatewayIDs(listed:previous:holdsKeys:)`),
    /// shared through the App Group so the extension applies the same rule.
    /// `keysProvisioned` is the App Group marker that this iPhone has stored a
    /// key: with it set, an empty `records` means the keys couldn't be read
    /// (before first unlock, say) or were lost and are being replaced; either
    /// way any pairing may be an encrypted one.
    static func evaluate(
        _ userInfo: [AnyHashable: Any],
        records: [E2EKeyRecord],
        knownGatewayIDs: Set<String>,
        keysProvisioned: Bool,
        now: Date = Date()
    ) -> Evaluation {
        let stub = routingStub(userInfo)
        let type = (stub?["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard userInfo[userInfoKey] != nil else {
            // Plaintext. With no key at all, today's behavior. Once this
            // iPhone holds any key, plaintext is trusted only from a keyless
            // pairing it already knew about when it stored its first key:
            // naming a keyed pairing, no pairing, or any pairing listed
            // since is a downgrade, so a relay can't invent one later.
            if records.isEmpty {
                // Keys were stored but none could be read: every pairing
                // may be an encrypted one, so no plaintext is trusted.
                return keysProvisioned ? .untrusted(type: type) : .legacy
            }
            let gatewayID = (stub?["gateway_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !gatewayID.isEmpty,
                  knownGatewayIDs.contains(gatewayID),
                  !records.contains(where: { $0.gatewayID == gatewayID }) else {
                return .untrusted(type: type)
            }
            return .legacy
        }
        guard let envelope = Envelope(userInfo[userInfoKey]),
              let type, !type.isEmpty,
              let record = records.first(where: { $0.kid == envelope.kid }),
              !isExpired(record, now: now) else {
            return .untrusted(type: type)
        }
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(envelope.iat))
        guard issuedAt >= now.addingTimeInterval(-maxAge), issuedAt <= now.addingTimeInterval(maxClockSkew) else {
            return .untrusted(type: type)
        }
        let aad = pushAAD(
            kid: record.kid, installationID: record.installationID, gatewayID: record.gatewayID,
            msg: envelope.msg, type: type, iat: envelope.iat, tok: envelope.tok, z: envelope.z, requestID: envelope.req
        )
        guard let box = try? ChaChaPoly.SealedBox(combined: envelope.nonce + envelope.ciphertext),
              let opened = try? ChaChaPoly.open(box, using: keys(secret: record.secret).push, authenticating: aad),
              let content = inflate(opened, compressed: envelope.z == 1) else {
            return .untrusted(type: type)
        }
        // A decision answers to the request the ciphertext is bound to.
        if let decision = content["decision"] as? [String: Any],
           let requestID = decision["request_id"] as? String,
           requestID != envelope.req {
            return .untrusted(type: type)
        }
        return .verified(Verified(record: record, envelope: envelope, type: type, content: content))
    }

    /// The keyless pairings plaintext may still come from, after the relay
    /// lists `listed`. Before this iPhone holds a key, that's whatever the
    /// relay lists. After, the set only shrinks: a pairing first listed
    /// once encryption is on (or one a hostile relay makes up) never joins.
    /// A host paired later with an old notifier therefore shows only generic
    /// text until it updates and gets its own key.
    static func knownGatewayIDs(listed: Set<String>, previous: Set<String>, holdsKeys: Bool) -> Set<String> {
        holdsKeys ? previous.intersection(listed) : listed
    }

    /// An envelope the plugin sealed outside a notification (a Live
    /// Activity's card details, #3605), opened with the pairing key it
    /// names: that key's record and the content, or nil when no key opens
    /// it or it's stale. `type` is what the plugin bound it to.
    static func openSealed(_ object: [String: Any], type: String, records: [E2EKeyRecord], now: Date = Date()) -> (record: E2EKeyRecord, content: [String: Any])? {
        guard let envelope = Envelope(object), envelope.req.isEmpty,
              let record = records.first(where: { $0.kid == envelope.kid }),
              !isExpired(record, now: now) else { return nil }
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(envelope.iat))
        guard issuedAt >= now.addingTimeInterval(-maxAge), issuedAt <= now.addingTimeInterval(maxClockSkew) else { return nil }
        let aad = pushAAD(
            kid: record.kid, installationID: record.installationID, gatewayID: record.gatewayID,
            msg: envelope.msg, type: type, iat: envelope.iat, tok: envelope.tok, z: envelope.z, requestID: envelope.req
        )
        guard let box = try? ChaChaPoly.SealedBox(combined: envelope.nonce + envelope.ciphertext),
              let opened = try? ChaChaPoly.open(box, using: keys(secret: record.secret).push, authenticating: aad),
              let content = inflate(opened, compressed: envelope.z == 1) else { return nil }
        return (record, content)
    }

    private static func inflate(_ data: Data, compressed: Bool) -> [String: Any]? {
        var raw = data
        if compressed {
            // Raw DEFLATE, which the Compression framework calls zlib.
            guard let inflated = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
            raw = inflated
        }
        return (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
    }

    /// A clarify answer sealed for the gateway that asked, bound to its
    /// request and question.
    static func sealAnswer(_ answer: String, record: E2EKeyRecord, requestID: String, questionID: String?) throws -> String {
        let nonce = ChaChaPoly.Nonce()
        let aad = answerAAD(
            kid: record.kid, installationID: record.installationID, gatewayID: record.gatewayID,
            requestID: requestID, questionID: questionID ?? ""
        )
        let box = try ChaChaPoly.seal(Data(answer.utf8), using: keys(secret: record.secret).answer, nonce: nonce, authenticating: aad)
        let nonceData = nonce.withUnsafeBytes { Data($0) }
        return "\(answerPrefix)\(record.kid).\(base64URL(nonceData)).\(base64URL(box.ciphertext + box.tag))"
    }

    // MARK: Base64url

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecoded(_ value: String) -> Data? {
        guard value.range(of: "^[A-Za-z0-9_-]*$", options: .regularExpression) != nil, value.count % 4 != 1 else { return nil }
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// One pairing's key as this iPhone stores it. `installationID` and
/// `gatewayID` are the relay pairing the plugin accepted it for;
/// `dashboardID` and `profile` are where its notifications belong.
struct E2EKeyRecord: Codable, Equatable {
    let kid: String
    let secret: Data
    let installationID: String
    let gatewayID: String
    let dashboardID: String?
    let profile: String?
    let createdAt: Date
    /// When a rotation replaced this key. It still opens pushes and seals
    /// nothing; it is deleted after `NotificationE2E.previousKeyGrace`.
    var retiredAt: Date? = nil
    /// How the key was made: nil for one handed over through the dashboard,
    /// else the inline rotation suite (`NotificationKeyRotation`).
    var suite: String? = nil

    func retired(at date: Date?) -> E2EKeyRecord {
        var copy = self
        copy.retiredAt = date
        return copy
    }
}

protocol E2EKeyStoring {
    func records() -> [E2EKeyRecord]
    /// The stored keys, or nil when the store can't be read right now (as
    /// opposed to holding none).
    func readRecords() -> [E2EKeyRecord]?
    /// Deletes stored keys this build can't parse, so they aren't orphaned
    /// when provisioning replaces them.
    func removeUnparseable()
    @discardableResult func save(_ record: E2EKeyRecord) -> Bool
    func remove(kid: String)
}

/// Pairing keys in the Keychain, shared with the Notification Service
/// Extension through the App Group (an App Group is also a keychain access
/// group). Readable after first unlock so the extension can decrypt while the
/// iPhone is locked, and never synced or restored to another device.
struct KeychainE2EKeyStore: E2EKeyStoring {
    static let service = "com.milim.relay.e2e"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: NotificationE2E.appGroup,
        ]
    }

    func records() -> [E2EKeyRecord] {
        readRecords() ?? []
    }

    func readRecords() -> [E2EKeyRecord]? {
        guard let found = items() else { return nil }
        let decoder = JSONDecoder()
        return found.compactMap { item in
            (item[kSecValueData as String] as? Data).flatMap { try? decoder.decode(E2EKeyRecord.self, from: $0) }
        }
    }

    func removeUnparseable() {
        let decoder = JSONDecoder()
        for item in items() ?? [] {
            guard let kid = item[kSecAttrAccount as String] as? String else { continue }
            let data = item[kSecValueData as String] as? Data
            if data.flatMap({ try? decoder.decode(E2EKeyRecord.self, from: $0) }) == nil {
                remove(kid: kid)
            }
        }
    }

    /// Every stored item with its attributes; nil when the Keychain can't be
    /// read yet.
    private func items() -> [[String: Any]]? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            break
        case errSecInteractionNotAllowed, errSecNotAvailable:
            // Locked before first unlock, or the Keychain is unavailable:
            // the keys are there but can't be read yet.
            return nil
        default:
            // Nothing stored, or an error waiting won't fix: treat as no
            // keys so provisioning sets them up again.
            return []
        }
        // An array for kSecMatchLimitAll; a lone item is accepted too.
        switch result {
        case let array as [[String: Any]]: return array
        case let single as [String: Any]: return [single]
        default: return []
        }
    }

    @discardableResult
    func save(_ record: E2EKeyRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        remove(kid: record.kid)
        var query = baseQuery
        query[kSecAttrAccount as String] = record.kid
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func remove(kid: String) {
        var query = baseQuery
        query[kSecAttrAccount as String] = kid
        SecItemDelete(query as CFDictionary)
    }
}

/// Sealed messages already seen, kept in the App Group container so the
/// extension and the app share it. Two uses: the extension records each
/// delivery (a second delivery of the same message is a replay and shows
/// only generic text), and the app records each message it routes from a tap
/// (a replay can't route again after the original was opened). Entries older
/// than the freshness window are pruned: the envelope check already rejects
/// anything that old.
final class E2ESeenStore {
    static let retention: TimeInterval = 2 * NotificationE2E.maxAge
    static let maxEntries = 4096

    private let url: URL?
    private var memory: [String: Double] = [:]

    init(url: URL?) {
        self.url = url
    }

    static var shared: E2ESeenStore {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NotificationE2E.appGroup)
        return E2ESeenStore(url: container?.appendingPathComponent("e2e-seen.json"))
    }

    /// Records `key` in `namespace`; false if it was already there. The app
    /// and the extension are separate processes, so the read-modify-write
    /// runs under a file lock beside the store.
    func insert(_ key: String, namespace: String, now: Date = Date()) -> Bool {
        withFileLock { insertLocked(key, namespace: namespace, now: now) }
    }

    /// Claims `key` for work that may not finish (an extension iOS can kill
    /// outright). False while it's answered, or claimed less than `ttl` ago;
    /// a claim nobody marked answered ages out, so a redelivery can try.
    /// Like `insert`, it goes ahead when the file lock can't be had: at
    /// worst two deliveries both answer, which the host takes as two fixes.
    func claim(_ key: String, namespace: String, ttl: TimeInterval, now: Date = Date()) -> Bool {
        withFileLock {
            var entries = load()
            if entries["\(namespace)-answered:\(key)"] != nil { return false }
            let entry = "\(namespace):\(key)"
            if let claimed = entries[entry], now.timeIntervalSince1970 - claimed < ttl { return false }
            let cutoff = now.timeIntervalSince1970 - Self.retention
            entries = entries.filter { $0.value >= cutoff }
            entries[entry] = now.timeIntervalSince1970
            store(entries)
            return true
        }
    }

    /// The claimed work is done: `key` stays a replay from now on.
    func markAnswered(_ key: String, namespace: String, now: Date = Date()) {
        withFileLock {
            var entries = load()
            entries["\(namespace)-answered:\(key)"] = now.timeIntervalSince1970
            store(entries)
        }
    }

    /// Forgets `key` in `namespace`, so a delivery whose work failed can be
    /// tried again when it's redelivered.
    func remove(_ key: String, namespace: String) {
        withFileLock {
            var entries = load()
            guard entries.removeValue(forKey: "\(namespace):\(key)") != nil else { return }
            store(entries)
        }
    }

    /// Waits up to about a second for the lock: a process suspended while
    /// holding it must not stall the extension past its time budget. If it
    /// can't be had, the insert runs unlocked (best effort, as before).
    private func withFileLock<T>(_ body: () -> T) -> T {
        guard let url else { return body() }
        let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { return body() }
        defer { close(descriptor) }
        var locked = false
        for _ in 0..<20 {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                locked = true
                break
            }
            usleep(50_000)
        }
        defer { if locked { flock(descriptor, LOCK_UN) } }
        return body()
    }

    private func insertLocked(_ key: String, namespace: String, now: Date) -> Bool {
        let entry = "\(namespace):\(key)"
        var entries = load()
        let cutoff = now.timeIntervalSince1970 - Self.retention
        entries = entries.filter { $0.value >= cutoff }
        if entries[entry] != nil {
            store(entries)
            return false
        }
        entries[entry] = now.timeIntervalSince1970
        if entries.count > Self.maxEntries {
            for (oldKey, _) in entries.sorted(by: { $0.value < $1.value }).prefix(entries.count - Self.maxEntries) {
                entries.removeValue(forKey: oldKey)
            }
        }
        store(entries)
        return true
    }

    private func load() -> [String: Double] {
        guard let url else { return memory }
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return entries
    }

    private func store(_ entries: [String: Double]) {
        guard let url else {
            memory = entries
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        // Readable after first unlock: the extension runs on a locked iPhone.
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Settings the extension needs from the app, mirrored into the App Group.
enum NotificationSharedSettings {
    private static let showPreviewsKey = "conduit.notifications.showPreviews"

    static var defaults: UserDefaults? { UserDefaults(suiteName: NotificationE2E.appGroup) }

    static var showPreviews: Bool {
        get { defaults?.bool(forKey: showPreviewsKey) ?? false }
        set { defaults?.set(newValue, forKey: showPreviewsKey) }
    }

    private static let showChatNamesKey = "conduit.notifications.showChatNames"

    /// Show previews off but the chat's title and the profile shown (#1415).
    static var showChatNames: Bool {
        get { defaults?.bool(forKey: showChatNamesKey) ?? false }
        set { defaults?.set(newValue, forKey: showChatNamesKey) }
    }

    private static let notificationSoundKey = "conduit.notifications.sound"

    /// The sound Conduit's notifications play, by NotificationSound's raw
    /// value ("default" for iOS's own), so the extension sets it on the
    /// pushes it rewrites and the app on the ones it posts. Kept as a name:
    /// the widgets and the location push extension compile this file
    /// without NotificationSound.
    static var notificationSoundName: String {
        get { defaults?.string(forKey: notificationSoundKey) ?? "default" }
        set {
            if newValue == "default" {
                defaults?.removeObject(forKey: notificationSoundKey)
            } else {
                defaults?.set(newValue, forKey: notificationSoundKey)
            }
        }
    }

    private static let appLanguageKey = "conduit.notifications.appLanguage"

    /// The App Language ("system" or a localization identifier), so the
    /// extension writes a notification's words in it (#1144).
    static var appLanguage: String? {
        get { defaults?.string(forKey: appLanguageKey) }
        set { defaults?.set(newValue, forKey: appLanguageKey) }
    }

    private static let mainProfileNamesKey = "conduit.notifications.mainProfileNames"
    private static let activeDashboardIDKey = "conduit.notifications.activeDashboardID"

    /// The main profile's Conduit name per dashboard (UUID string), so a
    /// push from it names it as the app does (NotificationCopy.named).
    static var mainProfileNames: [String: String] {
        get { defaults?.dictionary(forKey: mainProfileNamesKey) as? [String: String] ?? [:] }
        set { defaults?.set(newValue, forKey: mainProfileNamesKey) }
    }

    /// The dashboard open in the app, standing in for a push that names none.
    static var activeDashboardID: String? {
        get { defaults?.string(forKey: activeDashboardIDKey) }
        set { defaults?.set(newValue, forKey: activeDashboardIDKey) }
    }

    private static let knownGatewayIDsKey = "conduit.notifications.knownGatewayIDs"
    private static let keysProvisionedMarker = "e2e-keys-provisioned"

    /// Whether this iPhone has stored an encryption key: a file in the App
    /// Group container with no data protection, so the extension can usually
    /// check it while the Keychain and these defaults can't be read.
    static var keysProvisioned: Bool {
        guard let url = markerURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Writes the marker; false when it couldn't be written, and then no key
    /// may be stored.
    @discardableResult
    static func markKeysProvisioned() -> Bool {
        guard let url = markerURL else { return false }
        if keysProvisioned { return true }
        do {
            // No secret in it, and it must be readable while locked.
            try Data().write(to: url, options: [.noFileProtection])
            return true
        } catch {
            return false
        }
    }

    static func clearKeysProvisioned() {
        guard let url = markerURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Tests point the marker at a temporary file.
    nonisolated(unsafe) static var markerURLOverride: URL?

    private static var markerURL: URL? {
        if let markerURLOverride { return markerURLOverride }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NotificationE2E.appGroup)?
            .appendingPathComponent(keysProvisionedMarker)
    }

    /// The relay pairings last listed for this iPhone (see
    /// NotificationE2E.evaluate).
    static var knownGatewayIDs: Set<String> {
        get { Set(defaults?.stringArray(forKey: knownGatewayIDsKey) ?? []) }
        set { defaults?.set(newValue.sorted(), forKey: knownGatewayIDsKey) }
    }

    private static let pulseQuietGatewaysKey = "conduit.notifications.pulseQuietGateways"

    /// The relay gateways whose host's plugin takes Quiet for today, so the
    /// extension offers it on their Pulse pushes (PulseNotifications).
    static var pulseQuietGateways: Set<String> {
        get { Set(defaults?.stringArray(forKey: pulseQuietGatewaysKey) ?? []) }
        set { defaults?.set(newValue.sorted(), forKey: pulseQuietGatewaysKey) }
    }
}

/// The chat a delivered push belongs to, noted on it by the extension once
/// the push verified (#1579). A sealed push stops verifying a day after it
/// was sent, so Conduit finds an older notification's chat by this note to
/// clear it once that chat is read. It routes nothing: a tap still opens
/// only what verifies.
enum ReadChatHint {
    static let userInfoKey = "conduit_chat"
    /// Marks a Pulse push's note: a card on the Pulse screen, which the app
    /// icon's number never counts as a chat (AppIconBadge).
    static let pulseField = "pulse"
    /// The confirmation (conduit_present) a push is about.
    static let confirmField = "confirm_id"

    /// The routing fields that name the chat (or the room), its dashboard
    /// and the kind of push (one that waits on the user isn't cleared).
    /// `plaintext` marks a keyless pairing's push, trusted unverified, so
    /// it replaces only another such push of its room, never a verified one.
    /// `decisionRequestID` is the clarify request a question push answers,
    /// kept so a `waiting` clear naming that request can clear only this
    /// question and never a newer one in the same chat. The push's profile
    /// is kept too so a multi-profile dashboard reconciles each profile's
    /// waits from its own read rather than needing every profile to succeed.
    static func note(
        _ routing: [String: Any],
        plaintext: Bool = false,
        decisionRequestID: String? = nil,
        pulse: Bool = false
    ) -> [String: String] {
        var note: [String: String] = [:]
        for field in ["session_id", "stored_session_id", "session_key", "profile", "dashboard_id", "gateway_id", "type"] {
            if let value = routing[field] as? String, !value.isEmpty { note[field] = value }
        }
        // The group room a turn's push opens (issue 2064), so reading that
        // room clears it and the room's next reply replaces it.
        if let room = ((routing["room"] as? [String: Any])?["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !room.isEmpty { note["room_id"] = room }
        // The confirmation its buttons answer (issue 5409), so answering it
        // elsewhere clears it.
        if let confirm = (routing["confirm"] as? [String: Any])?["id"] as? String, !confirm.isEmpty { note[confirmField] = confirm }
        if let requestID = decisionRequestID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requestID.isEmpty { note["decision_request"] = requestID }
        if plaintext { note["plaintext"] = "1" }
        if pulse { note[pulseField] = "1" }
        return note
    }

    /// The pushes from a group room this Hermes hosts that keep one
    /// notification per room, each replacing the last (Eric, 2026-11-09,
    /// issue 2064): a bot's reply, a failed turn and a finished background
    /// task. An approval keeps its own until it's answered. Each bot's
    /// profile pairs and seals on its own, so the relay can't collapse them
    /// across bots; the extension does, by the room in the note.
    static let roomReplacingTypes: Set<String> = ["response.ready", "turn.failed", "background_task.finished"]

    /// The Notification Center stack a room's pushes share, or nil for a
    /// push that keeps its own. A keyless pairing's plaintext pushes stack
    /// apart from verified ones, so one can't take a verified one's place.
    static func roomThread(_ note: [String: String]) -> String? {
        guard let room = note["room_id"], let type = note["type"], roomReplacingTypes.contains(type) else { return nil }
        let trust = note["plaintext"] == "1" ? "plain:" : ""
        return "room:\(trust)\(note["dashboard_id"] ?? note["gateway_id"] ?? "-"):\(room)"
    }

    /// Whether a delivered notification's note is an earlier push of the
    /// room `note` is for, on the same dashboard: the new one replaces it.
    static func replaces(_ note: [String: String], delivered: [AnyHashable: Any]) -> Bool {
        guard let thread = roomThread(note), let other = read(delivered) else { return false }
        let strings = other.compactMapValues { $0 as? String }
        return roomThread(strings) == thread
    }

    /// Whether a delivered notification is of a confirmation `dashboardID`'s
    /// `profile` no longer waits on, given the ids it lists.
    static func isAnsweredConfirm(_ userInfo: [AnyHashable: Any], dashboardID: String, profile: String,
                                  waiting: Set<String>) -> Bool {
        guard let note = userInfo[userInfoKey] as? [String: Any], let id = note[confirmField] as? String,
              (note["dashboard_id"] as? String)?.lowercased() == dashboardID.lowercased(),
              ((note["profile"] as? String) ?? "default").lowercased() == profile.lowercased() else { return false }
        return !waiting.contains(id)
    }

    /// Trusted as the extension's own: it drops any note a push arrives
    /// with and writes one only on a push it verified, or a keyless
    /// pairing's group room push it trusts as plaintext. A push that skipped
    /// the extension could carry one, which only clears; taps verify.
    static func read(_ userInfo: [AnyHashable: Any]) -> [String: Any]? {
        guard let note = userInfo[userInfoKey] as? [String: Any], note["session_id"] is String else { return nil }
        return note
    }
}

/// The room notifications the extension handed to iOS in the last few
/// seconds (issue 2064). Two bots finishing together each read Notification
/// Center before the other's notification is in it, so neither would
/// replace the other: the later one waits for the earlier to show, then
/// replaces it.
struct RoomHandoffs: Codable, Equatable {
    /// How long ago a handoff may be for the next one in its room to wait on it.
    static let window: TimeInterval = 3
    /// The longest a notification waits for an earlier one to show.
    static let wait: TimeInterval = 1.5

    struct Entry: Codable, Equatable {
        let id: String
        let thread: String
        let at: Date
    }

    private(set) var entries: [Entry] = []

    /// Notes `id` handed over in `thread`, and answers the room's last
    /// handoff still within the window. Only the last: it waited on (and
    /// replaced) the one before it, so a third bot in a burst doesn't wait
    /// out the deadline on a notification already gone. A clock that moved
    /// back keeps what's in flight, and still drops what's long past.
    mutating func record(_ id: String, thread: String, now: Date) -> [String] {
        entries.removeAll { $0.id == id || abs(now.timeIntervalSince($0.at)) >= Self.window }
        let earlier = entries.last { $0.thread == thread }.map { [$0.id] } ?? []
        entries.append(Entry(id: id, thread: thread, at: now))
        return earlier
    }

    /// The handoffs in `thread` noted after `date`, other than `own`: a
    /// newer notification an earlier one, slow to look up what shows, must
    /// not remove (issue 2070).
    func handedOver(in thread: String, after date: Date, except own: String) -> Set<String> {
        Set(entries.filter { $0.thread == thread && $0.id != own && $0.at > date }.map(\.id))
    }

    private static let key = "conduit.notifications.roomHandoffs"
    private static let lock = NSLock()

    /// `record` on the list kept in the app group, one handoff at a time,
    /// and the time it was noted at. The time is taken inside the lock, so
    /// the list's order is the handoffs' order: one recorded after this one
    /// is never also earlier than it (issue 2117).
    static func record(
        _ id: String, thread: String, defaults: UserDefaults?, now: () -> Date = { Date() }
    ) -> (earlier: [String], at: Date) {
        lock.withLock {
            let at = now()
            var handoffs = defaults?.data(forKey: key)
                .flatMap { try? JSONDecoder().decode(RoomHandoffs.self, from: $0) } ?? RoomHandoffs()
            let earlier = handoffs.record(id, thread: thread, now: at)
            if let data = try? JSONEncoder().encode(handoffs) { defaults?.set(data, forKey: key) }
            return (earlier, at)
        }
    }

    /// A notification Notification Center shows, as a room push weighs it.
    struct Shown: Equatable {
        let id: String
        let date: Date
        /// Whether the push's note says it replaces this one (same room).
        let sameRoom: Bool
    }

    /// What a room push recorded at `recordedAt` removes of what's shown
    /// (`gone`), and which of the handoffs it waits on haven't shown yet
    /// (`waiting`). Never its own (`own`), which a timeout may already have
    /// shown, nor one handed over (`newer`) or shown after it: a lookup
    /// slower than the newer push's wait lands after that one showed, and
    /// its newer reply stays (issue 2070). A `pending` handoff goes once it
    /// shows, unless it is newer.
    static func replacing(
        _ shown: [Shown], own: String, newer: Set<String>, recordedAt: Date, pending: Set<String>
    ) -> (gone: Set<String>, waiting: Set<String>) {
        let ids = Set(shown.map(\.id))
        let earlier = shown
            .filter { $0.id != own && !newer.contains($0.id) && $0.date < recordedAt && $0.sameRoom }
            .map(\.id)
        let gone = Set(earlier).union(pending.intersection(ids).subtracting(newer)).subtracting([own])
        return (gone, pending.subtracting(ids))
    }

    /// `handedOver` on the list kept in the app group.
    static func handedOver(in thread: String, after date: Date, except own: String, defaults: UserDefaults?) -> Set<String> {
        lock.withLock {
            let handoffs = defaults?.data(forKey: key)
                .flatMap { try? JSONDecoder().decode(RoomHandoffs.self, from: $0) } ?? RoomHandoffs()
            return handoffs.handedOver(in: thread, after: date, except: own)
        }
    }
}
