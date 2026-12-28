//
//  NotificationE2ETests.swift
//
//  End-to-end encrypted notifications (#431). The vectors below were sealed
//  by hermes-conduit-notifier's e2e.py (fixed nonces), so these tests pin
//  the key derivation, associated data, compression and answer format to
//  what the plugin actually sends and accepts.
//

import CryptoKit
import XCTest
@testable import Conduit

@MainActor
final class NotificationE2ETests: XCTestCase {
    private static let kid = "0123456789abcdef0123456789abcdef"
    private static let secret = Data(0..<32)
    private static let installationID = "11111111-2222-3333-4444-555555555555"
    private static let gatewayID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    private static let dashboardID = "0F5C8A34-1B2D-4E5F-8A9B-0C1D2E3F4A5B"
    private static let issuedAt: TimeInterval = 1_760_000_000

    /// e2e.seal_event for an input.needed clarify ("Deploy to prod?",
    /// Yes/No, session sess-1, profile coder) at iat 1760000000.
    private static let envelope: [String: Any] = [
        "v": 1,
        "kid": kid,
        "msg": "input:9ab3405eb5333adb44e353fcd81508e8",
        "iat": 1_760_000_000,
        "tok": "5d671a3554c84fb7",
        "z": 1,
        "req": "conduit-push-abc123def456",
        "n": "BwcHBwcHBwcHBwcH",
        "ct": "YEtXcEZp_hUYxXaIBmF-kC5gT4i7IomTbFRQmwF8LiFNeAzHOrZSd-VdKXI8WBkdjNd9GCKsCqePYurZuUJCINjnT2wiVZAGyBa2rq2UZfKo9399Ql8p-f4Rywl3wgNKh33TNk8pGP0EvdOuI6zi3Haw-c1-bCrheVS1BkufqRdPe2WPDPElQCiw0RU6PRCeEwLbFd7G30C0RKQDmExz-ZyYrQ",
    ]

    /// e2e.seal_answer("Yes", request conduit-push-abc123def456, question q0).
    private static let pythonAnswer = "e2e1.0123456789abcdef0123456789abcdef.CQkJCQkJCQkJCQkJ.ql5wF3j3B9LkSwjxp3TxEr5fYg"

    private var record: E2EKeyRecord {
        E2EKeyRecord(
            kid: Self.kid,
            secret: Self.secret,
            installationID: Self.installationID,
            gatewayID: Self.gatewayID,
            dashboardID: Self.dashboardID,
            profile: "coder",
            createdAt: Date(timeIntervalSince1970: Self.issuedAt)
        )
    }

    private var now: Date { Date(timeIntervalSince1970: Self.issuedAt + 60) }

    /// What the relay delivers: generic alert, routing stub, envelope.
    private func delivered(envelope: [String: Any] = NotificationE2ETests.envelope, type: String = "input.needed", gatewayID: String = "relay-says-anything") -> [AnyHashable: Any] {
        let routing: [String: Any] = ["type": type, "e2e": 1, "gateway_id": gatewayID, "dashboard_id": "99999999-9999-4999-8999-999999999999"]
        return [
            "aps": ["alert": ["title": "Input needed", "body": "Hermes needs your response before it can continue."], "mutable-content": 1],
            "conduit": routing,
            "body": ["conduit": routing],
            "conduit_e2e": envelope,
        ]
    }

    /// e2e.seal_event for an approval.needed push from a plugin that takes
    /// answers from it ("Clear the cache", command `rm -rf build` with its
    /// sha256, session sess-1, profile coder) at iat 1760000000 (issue 3548).
    private static let approvalEnvelope: [String: Any] = [
        "v": 1,
        "kid": kid,
        "msg": "approval:32ba15c2742bb0a492258d4258b1225e",
        "iat": 1_760_000_000,
        "tok": "5d671a3554c84fb7",
        "z": 1,
        "req": "",
        "n": "CAgICAgICAgICAgI",
        "ct": "SOzxStcrriOwQa1bH9SKBwKyK13GOkECr0B6umKoPLN2fL2Em6VyzPF5-QCb7blYBSHLFMtyyqC0CN00NNJSGbqgBEF4zXURTC755r5pkywgwGR2-53TrEKRELGAZCbC1A8XyrZ1R9Iw5fqynZgkfmzUVIk3Gm6E4prEZBQjH0d_UWoBp0Z6s8irX6z6QHRs-TsXPaKNebxHEN39xHTwu673aLxu-wTF8QHqMmUxJF5iH8pt1y0M6ojUThLYhJyvkG3J2ZsXG1cqDO15HpOMG9IDtII",
    ]

    // MARK: Answering an approval from its notification

    func testASealedApprovalPushAnswersOnceAndApprovesOnlyItsCommand() throws {
        let push = delivered(envelope: Self.approvalEnvelope, type: "approval.needed")
        let seen = E2ESeenStore(url: nil)
        func target(_ userInfo: [AnyHashable: Any], approve: Bool, records: [E2EKeyRecord]? = nil) -> ApprovalAnswerTarget? {
            PushNotificationService.approvalAnswerTarget(userInfo, approve: approve, records: records ?? [record],
                                                         knownGatewayIDs: [], keysProvisioned: false, seen: seen, now: now)
        }
        let approved = try XCTUnwrap(target(push, approve: true))
        XCTAssertEqual(approved.sessionID, "sess-1")
        XCTAssertEqual(approved.profile, "coder")
        XCTAssertEqual(approved.commandSHA, ApprovalNotifications.commandSHA("rm -rf build"))
        // Each sealed push answers once: a second tap, or a replay, can't.
        XCTAssertNil(target(push, approve: true))
        XCTAssertNil(target(push, approve: false))
        // One that doesn't verify answers nothing.
        XCTAssertNil(target(delivered(envelope: Self.approvalEnvelope, type: "approval.needed"), approve: false, records: []))
        // A plaintext approval push from a plugin that takes answers: Reject only.
        let decision: [String: Any] = ["kind": "approval", "session_key": "sess-2", "description": "Clear the cache",
                                       "choices": ["once", "deny"], "push_answers": true,
                                       "command": "rm -rf build", "command_sha": ApprovalNotifications.commandSHA("rm -rf build")]
        let routing: [String: Any] = ["type": "approval.needed", "session_id": "sess-2", "decision": decision]
        let plaintext: [AnyHashable: Any] = ["aps": ["alert": "Approval needed"], "conduit": routing]
        XCTAssertNil(PushNotificationService.approvalAnswerTarget(plaintext, approve: true, records: [], knownGatewayIDs: [],
                                                                  keysProvisioned: false, seen: seen, now: now))
        let rejected = try XCTUnwrap(PushNotificationService.approvalAnswerTarget(plaintext, approve: false, records: [],
                                                                                  knownGatewayIDs: [], keysProvisioned: false,
                                                                                  seen: seen, now: now))
        XCTAssertEqual(rejected.sessionID, "sess-2")
        XCTAssertNil(rejected.commandSHA, "a plaintext push never names a command")
    }

    /// e2e.seal_event for a confirmation's phone.changes push
    /// (tests/test_e2e.py _confirm_event), profile coder (issue 5409).
    private static let confirmEnvelope: [String: Any] = [
        "v": 1,
        "kid": kid,
        "msg": "present:c26649912430c66f0841684b89d7d660",
        "iat": 1_760_000_000,
        "tok": "05f32a669b8b602d",
        "z": 1,
        "req": "",
        "n": "CgoKCgoKCgoKCgoK",
        "ct": "Tk40A856BAG11HPBBJFI0ikmPpVT95Y1yA-LOwKzN-zGm8mWrt0OxJNWm6qVudcshzVJ5S-udPef6MMbiv3BDGrKUr67y2-EjvFFxR05FWf4Fp9yK5AOPHCEa1q-emHfQxs0lXRTUXAL6IssSIApOhdWSXc0NyWtRc2fSSTlPkWU",
    ]

    func testASealedConfirmationAnswersOnceFromItsNotification() throws {
        let push = delivered(envelope: Self.confirmEnvelope, type: "phone.changes")
        func target(_ userInfo: [AnyHashable: Any], records: [E2EKeyRecord], seen: E2ESeenStore) -> ApprovalAnswerTarget? {
            PushNotificationService.approvalAnswerTarget(userInfo, approve: true, records: records, knownGatewayIDs: [],
                                                         keysProvisioned: false, seen: seen, now: now)
        }
        let seen = E2ESeenStore(url: nil)
        let approved = try XCTUnwrap(target(push, records: [record], seen: seen))
        XCTAssertEqual(approved.confirmID, "prompt-0001")
        XCTAssertEqual(approved.profile, "coder")
        XCTAssertEqual(approved.dashboardID, Self.dashboardID)
        XCTAssertEqual(approved.answerPath, "/api/plugins/conduit_push/present/answer")
        XCTAssertNil(target(push, records: [record], seen: seen), "a second tap, or a replay, answers nothing")
        XCTAssertNil(target(push, records: [], seen: E2ESeenStore(url: nil)), "one that doesn't verify answers nothing")
        // Plaintext never answers, whatever it carries.
        let routing: [String: Any] = ["type": "phone.changes", "confirm": ["id": "prompt-0001", "title": "Allow?", "text": "x"]]
        XCTAssertNil(target(["aps": ["alert": "x"], "conduit": routing], records: [], seen: E2ESeenStore(url: nil)))
    }

    // MARK: Derivation and wire format

    func testKeyDerivationMatchesThePlugin() {
        let keys = NotificationE2E.keys(secret: Self.secret)
        let push = keys.push.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        let answer = keys.answer.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(push, "a5a8884943a780bbf4f846cf294f149d8c668f58312ca26841ec7f78e5a1a099")
        XCTAssertEqual(answer, "08c9b2cf01c5f94ed56658fc2a8b90d25b0361ab943f9efa4a857f3c44409b27")
    }

    func testTheRoutingPayloadCarriesNoDisplayText() {
        guard case .verified(let opened) = NotificationE2E.evaluate(delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now) else {
            return XCTFail("the plugin's envelope should verify")
        }
        var content = opened.content
        content.merge(["title_label": "response.ready", "session_title": "Deploy", "headline": "Report finished"]) { $1 }
        let routing = NotificationE2E.Verified(record: opened.record, envelope: opened.envelope, type: "response.ready", content: content).routingPayload
        for banner in ["title", "body", "title_label", "session_title", "headline"] {
            XCTAssertNil(routing[banner], banner)
        }
        XCTAssertEqual(routing["type"] as? String, "response.ready")
        XCTAssertEqual(routing["gateway_id"] as? String, Self.gatewayID)
        XCTAssertEqual(routing["session_id"] as? String, "sess-1")
    }

    func testPluginSealedPushOpensAndRoutesFromVerifiedDataOnly() throws {
        guard case .verified(let verified) = NotificationE2E.evaluate(delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now) else {
            return XCTFail("the plugin's envelope should verify")
        }
        XCTAssertEqual(verified.content["title"] as? String, "Hermes")
        XCTAssertEqual(verified.content["body"] as? String, "Deploy to prod?")

        let target = try XCTUnwrap(PushNotificationService.parseNotificationTarget(from: delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
        XCTAssertEqual(target.sessionId, "sess-1")
        XCTAssertEqual(target.profile, "coder")
        XCTAssertEqual(target.type, "input.needed")
        // The pairing the key belongs to, never the relay's routing stub.
        XCTAssertEqual(target.relayGatewayID, Self.gatewayID)
        XCTAssertEqual(target.dashboardID, UUID(uuidString: Self.dashboardID))
        XCTAssertEqual(target.decision, .clarify(requestId: "conduit-push-abc123def456", question: "Deploy to prod?", choices: ["Yes", "No"]))
    }

    func testPluginSealedAnswerOpensWithTheAppsAnswerKeyAndAAD() throws {
        let parts = Self.pythonAnswer.dropFirst(NotificationE2E.answerPrefix.count).split(separator: ".").map(String.init)
        let nonce = try XCTUnwrap(NotificationE2E.base64URLDecoded(parts[1]))
        let sealed = try XCTUnwrap(NotificationE2E.base64URLDecoded(parts[2]))
        let aad = NotificationE2E.answerAAD(kid: Self.kid, installationID: Self.installationID, gatewayID: Self.gatewayID, requestID: "conduit-push-abc123def456", questionID: "q0")
        let opened = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: nonce + sealed), using: NotificationE2E.keys(secret: Self.secret).answer, authenticating: aad)
        XCTAssertEqual(String(decoding: opened, as: UTF8.self), "Yes")
    }

    func testAppSealedAnswerIsBoundToItsRequestAndQuestion() throws {
        let sealed = try NotificationE2E.sealAnswer("Blue", record: record, requestID: "conduit-push-abc123def456", questionID: "q1")
        let parts = sealed.dropFirst(NotificationE2E.answerPrefix.count).split(separator: ".").map(String.init)
        XCTAssertTrue(sealed.hasPrefix("e2e1.\(Self.kid)."))
        XCTAssertEqual(parts.count, 3)
        let box = try ChaChaPoly.SealedBox(combined: XCTUnwrap(NotificationE2E.base64URLDecoded(parts[1])) + XCTUnwrap(NotificationE2E.base64URLDecoded(parts[2])))
        let keys = NotificationE2E.keys(secret: Self.secret)
        let right = NotificationE2E.answerAAD(kid: Self.kid, installationID: Self.installationID, gatewayID: Self.gatewayID, requestID: "conduit-push-abc123def456", questionID: "q1")
        XCTAssertEqual(String(decoding: try ChaChaPoly.open(box, using: keys.answer, authenticating: right), as: UTF8.self), "Blue")
        let otherQuestion = NotificationE2E.answerAAD(kid: Self.kid, installationID: Self.installationID, gatewayID: Self.gatewayID, requestID: "conduit-push-abc123def456", questionID: "q0")
        XCTAssertThrowsError(try ChaChaPoly.open(box, using: keys.answer, authenticating: otherQuestion))
    }

    /// Issue 1866: `ChaChaPoly.Nonce()` is a random nonce, so no two answers
    /// sealed with a pairing's key share a keystream, even the same answer to
    /// the same question.
    func testEveryAnswerIsSealedWithItsOwnNonce() throws {
        let sealed = try (0..<8).map { _ in
            try NotificationE2E.sealAnswer("Yes", record: record, requestID: "conduit-push-abc123def456", questionID: "q1")
        }
        let parts = sealed.map { $0.dropFirst(NotificationE2E.answerPrefix.count).split(separator: ".").map(String.init) }
        let nonces = try parts.map { try XCTUnwrap(NotificationE2E.base64URLDecoded($0[1])) }
        XCTAssertEqual(Set(nonces).count, nonces.count, "a fresh nonce each time")
        XCTAssertFalse(nonces.contains(Data(count: 12)), "never the zero nonce")
        XCTAssertEqual(Set(parts.map { $0[2] }).count, parts.count, "so the same answer never seals the same way")
    }

    // MARK: Trust

    func testTamperedOrStaleOrForeignEnvelopesAreUntrusted() {
        var retyped = delivered(type: "approval.needed")
        XCTAssertUntrusted(NotificationE2E.evaluate(retyped, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))

        var rethreaded = Self.envelope
        rethreaded["tok"] = "0000000000000000"
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(envelope: rethreaded), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))

        var moved = Self.envelope
        moved["req"] = "conduit-push-000000000000"
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(envelope: moved), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))

        let stale = Date(timeIntervalSince1970: Self.issuedAt + NotificationE2E.maxAge + 1)
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: stale))
        let early = Date(timeIntervalSince1970: Self.issuedAt - NotificationE2E.maxClockSkew - 1)
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: early))

        // Another pairing's key, or none at all.
        let other = E2EKeyRecord(kid: Self.kid, secret: Data(repeating: 1, count: 32), installationID: Self.installationID, gatewayID: Self.gatewayID, dashboardID: nil, profile: nil, createdAt: now)
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(), records: [other], knownGatewayIDs: [], keysProvisioned: false, now: now))
        XCTAssertUntrusted(NotificationE2E.evaluate(delivered(), records: [], knownGatewayIDs: [], keysProvisioned: false, now: now))

        retyped["conduit_e2e"] = "garbage"
        XCTAssertUntrusted(NotificationE2E.evaluate(retyped, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: delivered(type: "approval.needed"), records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
    }

    func testPlaintextIsADowngradeOnlyForPairingsWithAKey() {
        let plaintext: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-1", "gateway_id": Self.gatewayID]]
        XCTAssertUntrusted(NotificationE2E.evaluate(plaintext, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: plaintext, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))

        // A known pairing that never provisioned a key keeps today's behavior.
        let legacy: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-2", "gateway_id": "another-gateway"]]
        let known: Set<String> = [Self.gatewayID, "another-gateway"]
        XCTAssertEqual(PushNotificationService.parseNotificationTarget(from: legacy, records: [record], knownGatewayIDs: known, keysProvisioned: false, now: now)?.sessionId, "sess-2")
        // Even listed, a keyed pairing's plaintext stays a downgrade.
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: plaintext, records: [record], knownGatewayIDs: known, keysProvisioned: false, now: now))
        // A pairing this iPhone has never seen can't vouch for plaintext.
        let invented: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-4", "gateway_id": "made-up-gateway"]]
        XCTAssertUntrusted(NotificationE2E.evaluate(invented, records: [record], knownGatewayIDs: known, keysProvisioned: false, now: now))
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: invented, records: [record], knownGatewayIDs: known, keysProvisioned: false, now: now))
        // With no key at all, every plaintext push behaves as before.
        XCTAssertEqual(PushNotificationService.parseNotificationTarget(from: invented, records: [], knownGatewayIDs: [], keysProvisioned: false, now: now)?.sessionId, "sess-4")

        // No gateway named: unattributable once this iPhone holds any key.
        let unscoped: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-3"]]
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: unscoped, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
        XCTAssertEqual(PushNotificationService.parseNotificationTarget(from: unscoped, records: [], knownGatewayIDs: [], keysProvisioned: false, now: now)?.sessionId, "sess-3")
    }

    func testAnUnreadableKeychainIsNotTreatedAsNoKeys() {
        let plaintext: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-5", "gateway_id": "another-gateway"]]
        // Keys were stored but couldn't be read (say, before first unlock):
        // plaintext is a downgrade, not legacy.
        XCTAssertUntrusted(NotificationE2E.evaluate(plaintext, records: [], knownGatewayIDs: [], keysProvisioned: true, now: now))
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: plaintext, records: [], knownGatewayIDs: [], keysProvisioned: true, now: now))
        // Even naming a listed pairing (which may be the keyed one).
        let keyed: [AnyHashable: Any] = ["conduit": ["type": "response.ready", "session_id": "sess-6", "gateway_id": Self.gatewayID]]
        let listed: Set<String> = [Self.gatewayID, "another-gateway"]
        XCTAssertUntrusted(NotificationE2E.evaluate(keyed, records: [], knownGatewayIDs: listed, keysProvisioned: true, now: now))
        XCTAssertUntrusted(NotificationE2E.evaluate(plaintext, records: [], knownGatewayIDs: listed, keysProvisioned: true, now: now))
    }

    func testKeylessPairingsListedAfterTheFirstKeyNeverBecomeTrusted() {
        XCTAssertEqual(NotificationE2E.knownGatewayIDs(listed: ["a", "b"], previous: [], holdsKeys: false), ["a", "b"])
        // Once a key is held the set only shrinks: a pairing the relay lists
        // later (real or made up) never joins.
        XCTAssertEqual(NotificationE2E.knownGatewayIDs(listed: ["a", "b", "phantom"], previous: ["a", "b"], holdsKeys: true), ["a", "b"])
        XCTAssertEqual(NotificationE2E.knownGatewayIDs(listed: ["b"], previous: ["a", "b"], holdsKeys: true), ["b"])
    }

    func testSeenStoreRecordsEachMessageOncePerUse() {
        let store = E2ESeenStore(url: nil)
        XCTAssertTrue(store.insert("k:m", namespace: "delivered", now: now))
        XCTAssertFalse(store.insert("k:m", namespace: "delivered", now: now))
        XCTAssertTrue(store.insert("k:m", namespace: "routed", now: now))
        // Pruned once past retention, when the envelope is too old anyway.
        XCTAssertTrue(store.insert("k:m", namespace: "delivered", now: now.addingTimeInterval(E2ESeenStore.retention + 1)))
    }

    func testSeenStoreSharesItsRecordsThroughTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-seen-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(atPath: url.path + ".lock")
        }
        XCTAssertTrue(E2ESeenStore(url: url).insert("k:m", namespace: "delivered", now: now))
        // Another process (a second instance here) sees the first one's record.
        XCTAssertFalse(E2ESeenStore(url: url).insert("k:m", namespace: "delivered", now: now))
    }

    // MARK: Provisioning and answers

    func testOnlyThisIPhonesPairingsWithoutAKnownKeyGetOne() {
        let paired: [String: Any] = ["ok": true, "paired": true, "installation_id": Self.installationID, "gateway_id": Self.gatewayID, "e2e": NSNull(), "crypto": true]
        XCTAssertEqual(PushNotificationService.gatewayNeedingEncryptionKey(status: paired, installationID: Self.installationID, records: []), Self.gatewayID)

        var held = paired
        held["e2e"] = ["kid": Self.kid]
        XCTAssertNil(PushNotificationService.gatewayNeedingEncryptionKey(status: held, installationID: Self.installationID, records: [record]))
        // The plugin holds a key this iPhone lost: replace it.
        XCTAssertEqual(PushNotificationService.gatewayNeedingEncryptionKey(status: held, installationID: Self.installationID, records: []), Self.gatewayID)

        var otherPhone = paired
        otherPhone["installation_id"] = "other"
        XCTAssertNil(PushNotificationService.gatewayNeedingEncryptionKey(status: otherPhone, installationID: Self.installationID, records: []))
        var noCrypto = paired
        noCrypto["crypto"] = false
        XCTAssertNil(PushNotificationService.gatewayNeedingEncryptionKey(status: noCrypto, installationID: Self.installationID, records: []))
        XCTAssertNil(PushNotificationService.gatewayNeedingEncryptionKey(status: ["ok": true, "paired": false], installationID: Self.installationID, records: []))
        var noGateway = paired
        noGateway["gateway_id"] = NSNull()
        XCTAssertNil(PushNotificationService.gatewayNeedingEncryptionKey(status: noGateway, installationID: Self.installationID, records: []))
    }

    func testAnswersAreSealedOnlyForGatewaysWithAKey() throws {
        let body = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "Yes", questionID: "q0", relayGatewayID: Self.gatewayID)
        let sealed = try PushNotificationService.sealedRespondBody(body, requestID: "conduit-push-abc123def456", installationID: Self.installationID, records: [record])
        XCTAssertTrue(sealed["answer"]?.hasPrefix("e2e1.") == true)
        XCTAssertEqual(sealed["question_id"], "q0")
        XCTAssertEqual(sealed["gateway_id"], Self.gatewayID)

        let legacy = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "Yes", relayGatewayID: "another-gateway")
        XCTAssertEqual(try PushNotificationService.sealedRespondBody(legacy, requestID: "conduit-push-abc123def456", installationID: Self.installationID, records: [record]), legacy)
    }

    func testAFormsBlankFieldGoesEmptyWhereTheRelayTakesIt() throws {
        // Sealed, any relay passes it on; in plaintext only a relay with
        // clarify-skip (0.18) takes an empty answer.
        XCTAssertEqual(PushNotificationService.blankAnswer(sealed: true, relayCapabilities: nil), "")
        XCTAssertEqual(PushNotificationService.blankAnswer(sealed: false, relayCapabilities: ["decisions", "clarify-skip"]), "")
        XCTAssertEqual(PushNotificationService.blankAnswer(sealed: false, relayCapabilities: ["decisions"]), PushNotificationService.leftBlankAnswer)
        XCTAssertEqual(PushNotificationService.blankAnswer(sealed: false, relayCapabilities: nil), PushNotificationService.leftBlankAnswer)
        XCTAssertNil(PushNotificationService.decisionAnswerError(""))
        let body = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "", questionID: "q1", relayGatewayID: Self.gatewayID)
        let sealed = try PushNotificationService.sealedRespondBody(body, requestID: "conduit-push-abc123def456", installationID: Self.installationID, records: [record])
        XCTAssertTrue(sealed["answer"]?.hasPrefix("e2e1.") == true, "A blank is sealed like any answer")
    }

    func testNewRecordsHaveFreshRandomKeys() {
        let first = NotificationE2E.newRecord(installationID: "i", gatewayID: "g", dashboardID: nil, profile: nil)
        let second = NotificationE2E.newRecord(installationID: "i", gatewayID: "g", dashboardID: nil, profile: nil)
        XCTAssertEqual(first.secret.count, 32)
        XCTAssertNotNil(first.kid.range(of: "^[0-9a-f]{32}$", options: .regularExpression))
        XCTAssertNotEqual(first.kid, second.kid)
        XCTAssertNotEqual(first.secret, second.secret)
    }

    private func XCTAssertUntrusted(_ evaluation: NotificationE2E.Evaluation, file: StaticString = #filePath, line: UInt = #line) {
        guard case .untrusted = evaluation else {
            return XCTFail("expected untrusted, got \(evaluation)", file: file, line: line)
        }
    }
}

// MARK: - Relay errors

extension NotificationE2ETests {
    func testRelayErrorsSayWhatTheRelayRefused() {
        func message(_ json: String) -> String { PushNotificationService.relayErrorMessage(data: Data(json.utf8)) }
        let generic = AppLocalization.string("Push relay request failed.", table: .notifications)
        // The relay answers {"error": "<code>"} (relay/src/server.mjs).
        for code in ["unauthorized", "invalid_topic", "production_only", "invalid_device_token", "token_proof_required",
                     "token_proof_invalid", "installation_limit_reached", "gateway_limit_reached", "rate_limited",
                     "answer_too_large"] {
            let text = message(#"{"error":"\#(code)"}"#)
            XCTAssertNotEqual(text, generic, code)
            XCTAssertFalse(text.contains(code), "A known code reads as a sentence: \(code)")
        }
        // An unknown code still says which it was.
        XCTAssertTrue(message(#"{"error":"something_new"}"#).contains("something_new"))
        // A relay that says it in words (none does today) is shown as is.
        XCTAssertEqual(message(#"{"message":"Relay is down for maintenance"}"#), "Relay is down for maintenance")
        XCTAssertEqual(message("not json"), generic)
        XCTAssertEqual(message("{}"), generic)
    }

    func testAClarifyAnswerTooLongForTheRelayIsRefusedWithAReason() {
        // The relay takes plaintext answers of 2,000 UTF-16 units after
        // trimming, and answers 413 answer_too_large beyond (or for a sealed
        // answer over its cap).
        XCTAssertNil(PushNotificationService.decisionAnswerError(String(repeating: "a", count: 2_000)))
        XCTAssertNil(PushNotificationService.decisionAnswerError("  " + String(repeating: "a", count: 2_000) + "\n"))
        let tooLong = PushNotificationService.decisionAnswerError(String(repeating: "😀", count: 1_001))
        XCTAssertNotNil(tooLong, "Counted as the relay counts: 2,002 UTF-16 units")
        let refused = PushNotificationService.decisionError(status: 413, data: Data(#"{"error":"answer_too_large"}"#.utf8))
        XCTAssertEqual(refused.errorDescription, tooLong?.errorDescription)
        XCTAssertNotEqual(refused.errorDescription, PushNotificationService.RelayDecisionError.server(413).errorDescription)
        // Other refusals keep the generic text.
        XCTAssertEqual(PushNotificationService.decisionError(status: 400, data: Data(#"{"error":"invalid_answer"}"#.utf8)).errorDescription,
                       PushNotificationService.RelayDecisionError.server(400).errorDescription)
    }

    // MARK: Key rotation and the padlock

    func testHostKeepsReplacedKeysReadsTheRotateFieldFromJSON() throws {
        func status(_ json: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
        XCTAssertTrue(PushNotificationService.hostKeepsReplacedKeys(status: try status(#"{"ok":true,"rotate":false}"#)))
        XCTAssertTrue(PushNotificationService.hostKeepsReplacedKeys(status: try status(#"{"ok":true,"rotate":true}"#)))
        // Before notifier 0.71 the field is missing.
        XCTAssertFalse(PushNotificationService.hostKeepsReplacedKeys(status: try status(#"{"ok":true}"#)))
        XCTAssertFalse(PushNotificationService.hostKeepsReplacedKeys(status: try status(#"{"ok":true,"rotate":null}"#)))
    }

    private func rotated(kid: String, createdAt: Date, retiredAt: Date? = nil) -> E2EKeyRecord {
        E2EKeyRecord(
            kid: kid, secret: Data(repeating: 7, count: 32), installationID: Self.installationID, gatewayID: Self.gatewayID,
            dashboardID: Self.dashboardID, profile: "coder", createdAt: createdAt, retiredAt: retiredAt
        )
    }

    func testAnswersAreSealedWithTheNewestKeyNotReplacedByARotation() throws {
        let newer = rotated(kid: String(repeating: "b", count: 32), createdAt: now)
        let pending = rotated(kid: String(repeating: "c", count: 32), createdAt: now.addingTimeInterval(60), retiredAt: now)
        let old = record.retired(at: now)
        XCTAssertEqual(NotificationE2E.currentRecord(gatewayID: Self.gatewayID, installationID: Self.installationID, records: [old, newer, pending]), newer)
        XCTAssertNil(NotificationE2E.currentRecord(gatewayID: Self.gatewayID, installationID: Self.installationID, records: [old]))

        let body = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "Yes", relayGatewayID: Self.gatewayID)
        let sealed = try PushNotificationService.sealedRespondBody(body, requestID: "conduit-push-abc123def456", installationID: Self.installationID, records: [old, newer])
        XCTAssertTrue(sealed["answer"]?.hasPrefix("e2e1.\(newer.kid).") == true)
    }

    func testAReplacedKeyStillOpensPushesUntilItExpires() throws {
        let old = record.retired(at: now)
        guard case .verified = NotificationE2E.evaluate(delivered(), records: [old], knownGatewayIDs: [], keysProvisioned: true, now: now) else {
            return XCTFail("A replaced key still opens pushes sealed before the rotation")
        }
        XCTAssertEqual(NotificationE2E.expiredRecords([old], now: now.addingTimeInterval(NotificationE2E.previousKeyGrace - 1)), [])
        XCTAssertEqual(NotificationE2E.expiredRecords([old, rotated(kid: String(repeating: "b", count: 32), createdAt: now)],
                                                     now: now.addingTimeInterval(NotificationE2E.previousKeyGrace)), [old])
    }

    func testExpiredRetiredKeyIsRejectedByEvaluateAndOpenSealed() throws {
        let old = record.retired(at: now)
        func sealPush(type: String, at timestamp: Date) throws -> [String: Any] {
            let iat = Int(timestamp.timeIntervalSince1970)
            let msg = "msg-\(iat)"
            let tok = "5d671a3554c84fb7"
            let aad = NotificationE2E.pushAAD(
                kid: old.kid, installationID: old.installationID, gatewayID: old.gatewayID,
                msg: msg, type: type, iat: iat, tok: tok, z: 0, requestID: ""
            )
            let plaintext = try JSONSerialization.data(withJSONObject: ["title": "Done", "body": "Ready"])
            let nonce = ChaChaPoly.Nonce()
            let box = try ChaChaPoly.seal(plaintext, using: NotificationE2E.keys(secret: old.secret).push, nonce: nonce, authenticating: aad)
            let nonceData = nonce.withUnsafeBytes { Data($0) }
            return [
                "v": 1, "kid": old.kid, "msg": msg, "iat": iat, "tok": tok, "z": 0, "req": "",
                "n": NotificationE2E.base64URL(nonceData),
                "ct": NotificationE2E.base64URL(box.ciphertext + box.tag),
            ]
        }

        let justBefore = now.addingTimeInterval(NotificationE2E.previousKeyGrace - 1)
        let beforeEnvelope = try sealPush(type: "response.ready", at: justBefore)
        guard case .verified = NotificationE2E.evaluate(
            delivered(envelope: beforeEnvelope, type: "response.ready"),
            records: [old], knownGatewayIDs: [], keysProvisioned: true, now: justBefore
        ) else {
            return XCTFail("A retired key inside its grace period must still open pushes")
        }
        XCTAssertNotNil(NotificationE2E.openSealed(beforeEnvelope, type: "response.ready", records: [old], now: justBefore))

        let expiredAt = now.addingTimeInterval(NotificationE2E.previousKeyGrace)
        let expiredEnvelope = try sealPush(type: "response.ready", at: expiredAt)
        guard case .untrusted = NotificationE2E.evaluate(
            delivered(envelope: expiredEnvelope, type: "response.ready"),
            records: [old], knownGatewayIDs: [], keysProvisioned: true, now: expiredAt
        ) else {
            return XCTFail("A retired key past previousKeyGrace must be rejected by evaluate")
        }
        XCTAssertNil(
            NotificationE2E.openSealed(expiredEnvelope, type: "response.ready", records: [old], now: expiredAt),
            "A retired key past previousKeyGrace must be rejected by openSealed"
        )
    }

    func testAPairingThatNeverRotatesKeepsWorking() throws {
        // An older app or notifier never rotates: its one key keeps opening
        // pushes, sealing answers and closing the padlock, at any age.
        guard case .verified = NotificationE2E.evaluate(delivered(), records: [record], knownGatewayIDs: [], keysProvisioned: true, now: now) else {
            return XCTFail("A key that was never rotated still opens pushes")
        }
        let years = now.addingTimeInterval(3 * 365 * 24 * 3600)
        XCTAssertEqual(NotificationE2E.expiredRecords([record], now: years), [], "Only a replaced key expires")
        XCTAssertEqual(NotificationE2E.currentRecord(gatewayID: Self.gatewayID, installationID: Self.installationID, records: [record]), record)
        let body = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "Yes", relayGatewayID: Self.gatewayID)
        let sealed = try PushNotificationService.sealedRespondBody(body, requestID: "conduit-push-abc123def456", installationID: Self.installationID, records: [record])
        XCTAssertTrue(sealed["answer"]?.hasPrefix("e2e1.\(Self.kid).") == true)
        let keeps = PushNotificationService.EncryptionConfirmation(kid: Self.kid, rotates: false)
        XCTAssertEqual(PushNotificationService.encryptionAssurance(gatewayID: Self.gatewayID, installationID: Self.installationID,
                                                                   records: [record], confirmation: keeps, now: years),
                       .ensured(keyCreatedAt: record.createdAt, rotates: false, quantumSafe: false))
    }

    func testRetiredAtIsOptionalInStoredRecords() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any] ?? [:]
        json.removeValue(forKey: "retiredAt")
        let decoded = try JSONDecoder().decode(E2EKeyRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.retiredAt)
        XCTAssertEqual(decoded, record)
    }

    func testTheHostConfirmsOnlyAKeyThisIPhoneHolds() {
        let status: [String: Any] = ["ok": true, "paired": true, "installation_id": Self.installationID, "gateway_id": Self.gatewayID,
                                     "e2e": ["kid": Self.kid, "created_at": "2026-10-24T00:00:00Z"], "crypto": true, "rotate": false]
        XCTAssertEqual(PushNotificationService.confirmedKey(status: status, installationID: Self.installationID, records: [record]), record)
        XCTAssertNil(PushNotificationService.confirmedKey(status: status, installationID: Self.installationID, records: []))
        XCTAssertNil(PushNotificationService.confirmedKey(status: status, installationID: "other", records: [record]))
        var noKey = status
        noKey["e2e"] = NSNull()
        XCTAssertNil(PushNotificationService.confirmedKey(status: noKey, installationID: Self.installationID, records: [record]))
    }

    func testThePadlockClosesOnlyForAKeyTheHostConfirmed() {
        typealias Confirmation = PushNotificationService.EncryptionConfirmation
        func assurance(_ records: [E2EKeyRecord], _ confirmation: Confirmation?, at date: Date? = nil) -> PushNotificationService.EncryptionAssurance {
            PushNotificationService.encryptionAssurance(gatewayID: Self.gatewayID, installationID: Self.installationID,
                                                        records: records, confirmation: confirmation, now: date ?? now)
        }
        let confirmed = Confirmation(kid: Self.kid, rotates: true)
        XCTAssertEqual(assurance([record], confirmed), .ensured(keyCreatedAt: record.createdAt, rotates: true, quantumSafe: false))
        var pq = record
        pq.suite = NotificationKeyRotation.suitePQ
        XCTAssertEqual(assurance([pq], confirmed), .ensured(keyCreatedAt: record.createdAt, rotates: true, quantumSafe: true))
        XCTAssertEqual(assurance([], nil), .notEncrypted)
        XCTAssertEqual(assurance([record], nil), .unconfirmed)
        // The host seals with a key this iPhone lost, or holds for another installation.
        XCTAssertEqual(assurance([], confirmed), .mismatched)
        let otherInstallation = E2EKeyRecord(kid: Self.kid, secret: Self.secret, installationID: "other", gatewayID: Self.gatewayID,
                                             dashboardID: nil, profile: nil, createdAt: record.createdAt)
        XCTAssertEqual(assurance([otherInstallation], confirmed), .mismatched)
        // Rotation kept failing past the grace period.
        let late = now.addingTimeInterval(NotificationE2E.keyMaxAge + NotificationE2E.previousKeyGrace)
        XCTAssertEqual(assurance([record], confirmed, at: late), .overdue(keyCreatedAt: record.createdAt))
        // A host that can't rotate isn't overdue: nothing could be done.
        let keeps = Confirmation(kid: Self.kid, rotates: false)
        XCTAssertEqual(assurance([record], keeps, at: late), .ensured(keyCreatedAt: record.createdAt, rotates: false, quantumSafe: false))
    }

    // MARK: Inline rotation (conduit-e2e/2)

    func testRotationDerivationMatchesThePlugin() {
        // tests/test_e2e.py ROTATION_VECTOR in hermes-conduit-notifier.
        let info = NotificationKeyRotation.info(
            kid: Self.kid, kidNew: "fedcba9876543210fedcba9876543210", installationID: Self.installationID, gatewayID: "gw-1",
            suite: NotificationKeyRotation.suitePQ, ek: Data(0..<16), xpub: Data(count: 32), hostXpub: Data(repeating: 1, count: 32),
            ct: Data(0..<8)
        )
        let secret = NotificationKeyRotation.rotatedSecret(
            ssPQ: Data(repeating: 2, count: 32), ssX: Data(repeating: 3, count: 32), oldSecret: Self.secret, info: info
        )
        XCTAssertEqual(secret.map { String(format: "%02x", $0) }.joined(),
                       "3e1d41576dbc23aae71465d40df6185ddc2dedef720e3f6da49a767b2f89b1fd")
    }

    /// tests/rotation_classical_vector.json in hermes-conduit-notifier: a
    /// classical (X25519-only) rotation the plugin's answer_rotation really
    /// answered, the suite every iOS 18 to 25 device runs. The phone must
    /// open that reply and reach the same secret.
    func testAClassicalRotationMatchesThePlugin() throws {
        let current = E2EKeyRecord(
            kid: "0123456789abcdef0123456789abcdef", secret: Self.secret, installationID: "11111111-2222-3333-4444-555555555555",
            gatewayID: "gw-1", dashboardID: nil, profile: nil, createdAt: now
        )
        let devicePrivate = try XCTUnwrap(NotificationE2E.base64URLDecoded("QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8"))
        let deviceKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: devicePrivate)
        let pending = try NotificationKeyRotation.start(
            current: current, suite: NotificationKeyRotation.suiteClassical, kidNew: "fedcba9876543210fedcba9876543210",
            xPrivate: deviceKey
        )
        // The plugin's recorded request carries this device's share.
        let recorded: [String: String] = ["n": "G1bbJOSYgHDLmk24",
                                          "ct": "frWCv8aycNJd8WKC3xj-tDboB5FYtHvuz1uckJvrnslmY-uVYmIelIm0O3KSlm_veDbks2zaE6LijvhaROO0EQJMxHIG3hQK_tF57D_jThoB7Ok7-CqiAQ7bXyJorxoX_WItM7jsjemXM9K8hLOoAMXTHo9IgxQUUdITQhUEYSWngUR7"]
        let combined = try XCTUnwrap(recorded["ct"].flatMap(NotificationE2E.base64URLDecoded))
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: try XCTUnwrap(recorded["n"].flatMap(NotificationE2E.base64URLDecoded))),
            ciphertext: combined.prefix(combined.count - 16), tag: combined.suffix(16)
        )
        let plain = try ChaChaPoly.open(box, using: NotificationE2E.keys(secret: current.secret).answer, authenticating:
            NotificationKeyRotation.requestAAD(kid: current.kid, installationID: current.installationID,
                                               gatewayID: current.gatewayID, suite: NotificationKeyRotation.suiteClassical))
        let inner = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: String])
        XCTAssertEqual(inner["xpub"], NotificationE2E.base64URL(deviceKey.publicKey.rawRepresentation))
        XCTAssertEqual(inner["kid_new"], pending.kidNew)
        XCTAssertEqual(inner["suite"], NotificationKeyRotation.suiteClassical)
        XCTAssertNil(inner["ek"])
        let reply: [String: Any] = [
            "kid": "0123456789abcdef0123456789abcdef",
            "kid_new": "fedcba9876543210fedcba9876543210",
            "suite": "x25519",
            "sealed": ["n": "NfqplFqJzYGbbg4Q",
                       "ct": "gZzIeKHVc67cbdJwbY7DuTj7pa1v0Qy3UAnW4R57DQNG-Ao_uTauSxRZEljpIYkLBVA-dnVf0mC1-Hs4pBj3th6k3kLwaLfoJGSkCIRrUi5TxbUSOaBUtSlWgo0k7sM0GYWR7gb1akaW0ueO-wzEWtY3V-72Uv01fwT6skEzhe-a85e3ziiXb-o"],
        ]
        let rotated = try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil, now: now)
        XCTAssertEqual(NotificationE2E.base64URL(rotated.secret), "2DFqSXVOCpSVMZq_GdnfcMhJS-s-JJmdgKbJHulcM38")
        XCTAssertEqual(rotated.kid, "fedcba9876543210fedcba9876543210")
        XCTAssertEqual(rotated.suite, NotificationKeyRotation.suiteClassical)
    }

    func testTheBestSuiteBothSidesRunIsChosen() {
        let both = [NotificationKeyRotation.suitePQ, NotificationKeyRotation.suiteClassical]
        XCTAssertEqual(NotificationKeyRotation.suite(hostSuites: both, supportsPQ: true), NotificationKeyRotation.suitePQ)
        XCTAssertEqual(NotificationKeyRotation.suite(hostSuites: both, supportsPQ: false), NotificationKeyRotation.suiteClassical)
        XCTAssertEqual(NotificationKeyRotation.suite(hostSuites: [NotificationKeyRotation.suiteClassical], supportsPQ: true),
                       NotificationKeyRotation.suiteClassical)
        XCTAssertNil(NotificationKeyRotation.suite(hostSuites: [], supportsPQ: true))
    }

    func testHandedOverAndClassicalKeysAreReplacedInline() {
        var key = record
        XCTAssertTrue(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suiteClassical, hostAsks: false),
                      "A key handed over through the dashboard is replaced at once")
        key.suite = NotificationKeyRotation.suiteClassical
        XCTAssertFalse(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suiteClassical, hostAsks: false))
        XCTAssertTrue(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suitePQ, hostAsks: false),
                      "After an update to iOS 26 the next rotation is quantum-safe")
        XCTAssertTrue(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suiteClassical, hostAsks: true))
        key.suite = NotificationKeyRotation.suitePQ
        XCTAssertFalse(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suitePQ, hostAsks: false))
    }

    /// The host's side, as e2e.answer_rotation does it.
    private func hostAnswer(_ request: [String: Any], current: E2EKeyRecord) throws -> (reply: [String: Any], secret: Data) {
        let suite = try XCTUnwrap(request["suite"] as? String)
        let sealed = try XCTUnwrap(request["sealed"] as? [String: String])
        let combined = try XCTUnwrap(sealed["ct"].flatMap(NotificationE2E.base64URLDecoded))
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: try XCTUnwrap(sealed["n"].flatMap(NotificationE2E.base64URLDecoded))),
            ciphertext: combined.prefix(combined.count - 16), tag: combined.suffix(16)
        )
        let plain = try ChaChaPoly.open(box, using: NotificationE2E.keys(secret: current.secret).answer, authenticating:
            NotificationKeyRotation.requestAAD(kid: current.kid, installationID: current.installationID, gatewayID: current.gatewayID, suite: suite))
        let inner = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: String])
        let kidNew = try XCTUnwrap(inner["kid_new"])
        let xpub = try XCTUnwrap(inner["xpub"].flatMap(NotificationE2E.base64URLDecoded))
        let host = Curve25519.KeyAgreement.PrivateKey()
        let ssX = try host.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: xpub)).withUnsafeBytes { Data($0) }
        var ek = Data(), ct = Data(), ssPQ = Data()
        var content: [String: String] = ["kid_new": kidNew, "suite": suite, "host_xpub": NotificationE2E.base64URL(host.publicKey.rawRepresentation)]
        if suite == NotificationKeyRotation.suitePQ {
            guard #available(iOS 26.0, *) else { throw XCTSkip("ML-KEM needs iOS 26") }
            ek = try XCTUnwrap(inner["ek"].flatMap(NotificationE2E.base64URLDecoded))
            XCTAssertEqual(ek.count, NotificationKeyRotation.mlkemEncapsulationKeyBytes)
            let result = try MLKEM768.PublicKey(rawRepresentation: ek).encapsulate()
            ct = result.encapsulated
            ssPQ = result.sharedSecret.withUnsafeBytes { Data($0) }
            content["ct"] = NotificationE2E.base64URL(ct)
        }
        let secret = NotificationKeyRotation.rotatedSecret(
            ssPQ: ssPQ, ssX: ssX, oldSecret: current.secret,
            info: NotificationKeyRotation.info(kid: current.kid, kidNew: kidNew, installationID: current.installationID,
                                               gatewayID: current.gatewayID, suite: suite, ek: ek, xpub: xpub,
                                               hostXpub: host.publicKey.rawRepresentation, ct: ct)
        )
        let nonce = ChaChaPoly.Nonce()
        let replyBox = try ChaChaPoly.seal(
            try JSONSerialization.data(withJSONObject: content), using: NotificationE2E.keys(secret: current.secret).push, nonce: nonce,
            authenticating: NotificationKeyRotation.replyAAD(kid: current.kid, kidNew: kidNew, installationID: current.installationID,
                                                             gatewayID: current.gatewayID, suite: suite)
        )
        let reply: [String: Any] = [
            "kid": current.kid, "kid_new": kidNew, "suite": suite,
            "sealed": ["n": NotificationE2E.base64URL(nonce.withUnsafeBytes { Data($0) }),
                       "ct": NotificationE2E.base64URL(replyBox.ciphertext + replyBox.tag)],
        ]
        return (reply, secret)
    }

    func testAClassicalRotationDerivesTheHostsSecret() throws {
        let pending = try NotificationKeyRotation.start(current: record, suite: NotificationKeyRotation.suiteClassical)
        let (reply, secret) = try hostAnswer(pending.request, current: record)
        let rotated = try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil)
        XCTAssertEqual(rotated.secret, secret)
        XCTAssertEqual(rotated.suite, NotificationKeyRotation.suiteClassical)
        XCTAssertNotEqual(rotated.kid, record.kid)
        XCTAssertEqual(rotated.gatewayID, record.gatewayID)
    }

    func testAQuantumSafeRotationDerivesTheHostsSecret() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("ML-KEM needs iOS 26") }
        let pending = try NotificationKeyRotation.start(current: record, suite: NotificationKeyRotation.suitePQ)
        let (reply, secret) = try hostAnswer(pending.request, current: record)
        let rotated = try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil)
        XCTAssertEqual(rotated.secret, secret)
        XCTAssertEqual(rotated.suite, NotificationKeyRotation.suitePQ)
    }

    func testARotationReplyThatIsTamperedOrForAnotherRequestIsRefused() throws {
        let pending = try NotificationKeyRotation.start(current: record, suite: NotificationKeyRotation.suiteClassical)
        var (reply, _) = try hostAnswer(pending.request, current: record)
        var wrongKid = reply
        wrongKid["kid_new"] = String(repeating: "c", count: 32)
        XCTAssertThrowsError(try NotificationKeyRotation.finish(pending, reply: wrongKid, dashboardID: nil, profile: nil))
        var sealed = try XCTUnwrap(reply["sealed"] as? [String: String])
        let ct = try XCTUnwrap(sealed["ct"])
        sealed["ct"] = String(ct.dropLast(2)) + (ct.hasSuffix("AA") ? "BB" : "AA")
        reply["sealed"] = sealed
        XCTAssertThrowsError(try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil))
    }

    /// A lost reply's resend adopts a new key; a Rotate tap (or the host's
    /// request) in the same run must not rotate that pairing again.
    func testAPairingRotatedEarlierInTheRunIsNotRotatedAgain() {
        var key = record
        key.suite = NotificationKeyRotation.suitePQ
        XCTAssertTrue(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suitePQ, hostAsks: true))
        XCTAssertFalse(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suitePQ, hostAsks: true,
                                                                   rotatedThisRun: true))
        key.suite = nil
        XCTAssertFalse(PushNotificationService.wantsInlineRotation(held: key, suite: NotificationKeyRotation.suitePQ, hostAsks: false,
                                                                   rotatedThisRun: true),
                       "Not even a handed-over key: the next run replaces it")
    }

    /// A Rotate tap is used up by a run that gave a pairing a new key, also
    /// one made while that run was going (it joins the rotation); a run that
    /// rotated nothing keeps it.
    func testARotateTapJoinsTheRunThatRotates() {
        XCTAssertFalse(PushNotificationService.rotationStillRequested(atStart: true, tappedSince: false, rotatedAny: true))
        XCTAssertFalse(PushNotificationService.rotationStillRequested(atStart: false, tappedSince: true, rotatedAny: true),
                       "A tap during a rotation doesn't rotate again on the next connect")
        XCTAssertFalse(PushNotificationService.rotationStillRequested(atStart: true, tappedSince: true, rotatedAny: true))
        XCTAssertTrue(PushNotificationService.rotationStillRequested(atStart: true, tappedSince: false, rotatedAny: false))
        XCTAssertTrue(PushNotificationService.rotationStillRequested(atStart: false, tappedSince: true, rotatedAny: false))
        XCTAssertFalse(PushNotificationService.rotationStillRequested(atStart: false, tappedSince: false, rotatedAny: false))
    }

    /// A verified rotation whose key the Keychain refused stays pending, and
    /// asking again with that same request derives the same key, so the
    /// host's new key isn't lost to a handover through the dashboard.
    func testAnUnsavedRotationStaysPendingAndYieldsTheSameKeyAgain() throws {
        typealias Outcome = PushNotificationService.InlineRotationOutcome
        XCTAssertTrue(Outcome.unsaved.keepsPending)
        XCTAssertTrue(Outcome.unreachable.keepsPending)
        XCTAssertFalse(Outcome.refused.keepsPending, "A refused or unverifiable reply would only be refused again")
        XCTAssertFalse(Outcome.rotated.keepsPending)
        XCTAssertTrue(Outcome.unsaved.waitsForNextConnect,
                      "A resend that still can't be saved waits for the next connect, not a handover in the same run")
        XCTAssertFalse(Outcome.unreachable.waitsForNextConnect, "An unreachable host still gets the handover fallback")
        XCTAssertFalse(Outcome.refused.waitsForNextConnect)
        XCTAssertFalse(Outcome.rotated.waitsForNextConnect)

        let pending = try NotificationKeyRotation.start(current: record, suite: NotificationKeyRotation.suiteClassical)
        let (reply, secret) = try hostAnswer(pending.request, current: record)
        let first = try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil)
        // The host answers the resent request with the same reply.
        let again = try NotificationKeyRotation.finish(pending, reply: reply, dashboardID: nil, profile: nil)
        XCTAssertEqual(first.secret, secret)
        XCTAssertEqual(again.secret, secret)
        XCTAssertEqual(again.kid, first.kid)
    }

    // MARK: Setting keys up (issue 5499)

    /// A registered iPhone whose keys, marker and Keychain live in memory.
    private func registeredService(holding records: [E2EKeyRecord]) throws -> (PushNotificationService, GuestFakeKeyStore) {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-marker-\(UUID().uuidString)")
        let previousStore = PushNotificationService.e2eKeyStore
        let keys = GuestFakeKeyStore()
        for record in records { keys.save(record) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        PushNotificationService.e2eKeyStore = keys
        NotificationSharedSettings.markerURLOverride = marker
        let confirmations = UserDefaults.standard.data(forKey: "conduit.e2e.confirmations")
        addTeardownBlock { @MainActor in
            KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
            PushNotificationService.e2eKeyStore = previousStore
            NotificationSharedSettings.markerURLOverride = nil
            UserDefaults.standard.set(confirmations, forKey: "conduit.e2e.confirmations")
            try? FileManager.default.removeItem(at: marker)
        }
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": Self.installationID,
            "relayURL": "https://relay.example.com",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        return (PushNotificationService(retryDelay: .zero), keys)
    }

    private func hostStatus(gatewayID: String, kid: String?, suites: [String] = []) -> [String: Any] {
        [
            "ok": true, "paired": true, "crypto": true, "installation_id": Self.installationID, "gateway_id": gatewayID,
            "e2e": kid.map { ["kid": $0] as Any } ?? (NSNull() as Any), "rotate": false, "rotate_suites": suites,
        ]
    }

    /// Fails, rather than hangs, when what the test waits for never comes.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A profile paired while keys are being set up gets its key when that
    /// run ends: without one its calls end at once here.
    func testAPairingMadeWhileKeysAreSetUpGetsItsKey() async throws {
        let (service, keys) = try registeredService(holding: [record])
        let dashboardID = try XCTUnwrap(UUID(uuidString: Self.dashboardID))
        var gateway = Self.gatewayID
        var hostKid: String? = Self.kid
        var held: CheckedContinuation<Void, Never>?
        var asked = 0
        let host: (String, String, [String: Any]?) async throws -> [String: Any] = { _, method, body in
            if method == "GET" {
                asked += 1
                let status = self.hostStatus(gatewayID: gateway, kid: hostKid)
                if asked == 1 { await withCheckedContinuation { held = $0 } }
                return status
            }
            XCTAssertEqual(body?["gateway_id"] as? String, gateway)
            hostKid = body?["kid"] as? String
            return ["ok": true, "kid": hostKid ?? ""]
        }

        let first = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        try await waitUntil { held != nil }
        // Paired again: the relay names a new gateway, which has no key yet.
        gateway = "gateway-paired-again"
        hostKid = nil
        let second = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        let third = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        try await waitUntil { service.encryptionRunWaiters.count == 2 }
        XCTAssertEqual(asked, 1, "One run at a time")
        held?.resume()
        await first.value
        await second.value
        await third.value

        XCTAssertEqual(asked, 2, "One more run covers both that waited")
        let kid = try XCTUnwrap(hostKid, "The new pairing was handed a key")
        XCTAssertTrue(keys.records().contains { $0.kid == kid && $0.gatewayID == "gateway-paired-again" })
        XCTAssertFalse(service.isProvisioningEncryption)
    }

    /// Two calls waited and the first couldn't reach the host: the other
    /// still runs, and the new pairing gets its key.
    func testAWaitingCallRunsWhenTheOneBeforeItCouldNotReachTheHost() async throws {
        let (service, keys) = try registeredService(holding: [record])
        let dashboardID = try XCTUnwrap(UUID(uuidString: Self.dashboardID))
        var gateway = Self.gatewayID
        var hostKid: String? = Self.kid
        var held: CheckedContinuation<Void, Never>?
        var asked = 0
        let host: (String, String, [String: Any]?) async throws -> [String: Any] = { _, method, body in
            if method == "GET" {
                asked += 1
                let status = self.hostStatus(gatewayID: gateway, kid: hostKid)
                if asked == 1 { await withCheckedContinuation { held = $0 } }
                if asked == 2 { throw URLError(.timedOut) }
                return status
            }
            hostKid = body?["kid"] as? String
            return ["ok": true, "kid": hostKid ?? ""]
        }

        let first = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        try await waitUntil { held != nil }
        gateway = "gateway-paired-again"
        hostKid = nil
        let second = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        let third = Task { await service.provisionEncryption(dashboardID: dashboardID, profiles: ["coder"], request: host) }
        try await waitUntil { service.encryptionRunWaiters.count == 2 }
        held?.resume()
        await first.value
        await second.value
        await third.value

        XCTAssertEqual(asked, 3, "The run that got no answer covers nobody")
        let kid = try XCTUnwrap(hostKid, "The new pairing was handed a key")
        XCTAssertTrue(keys.records().contains { $0.kid == kid && $0.gatewayID == "gateway-paired-again" })
    }

    /// The host rotated but its answer was lost: asked again at once, so the
    /// key it now seals with is held here before its next call.
    func testALostRotationReplyIsAskedForAgainInTheSameRun() async throws {
        let current = record
        let (service, keys) = try registeredService(holding: [current])
        var requests: [String] = []
        var reply: [String: Any]?
        var secret: Data?
        await service.provisionEncryption(dashboardID: try XCTUnwrap(UUID(uuidString: Self.dashboardID)), profiles: ["coder"]) { _, method, body in
            guard method == "POST" else {
                return self.hostStatus(gatewayID: Self.gatewayID, kid: Self.kid, suites: [NotificationKeyRotation.suiteClassical])
            }
            let request = try XCTUnwrap(body)
            requests.append(try XCTUnwrap((request["sealed"] as? [String: String])?["ct"]))
            if let reply { return ["ok": true, "rotation": reply] }
            let answer = try self.hostAnswer(request, current: current)
            reply = answer.reply
            secret = answer.secret
            throw URLError(.networkConnectionLost)
        }

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests).count, 1, "The same request, which the host answers the same way")
        let kid = try XCTUnwrap(reply?["kid_new"] as? String)
        XCTAssertEqual(keys.records().first { $0.kid == kid }?.secret, secret)
        XCTAssertNil(keys.records().first { $0.kid == kid }?.retiredAt)
        XCTAssertNotNil(keys.records().first { $0.kid == Self.kid }?.retiredAt)
    }

    func testANewKeyIDIsRandomHex() {
        let kid = NotificationE2E.newKid()
        XCTAssertNotNil(kid.range(of: "^[0-9a-f]{32}$", options: .regularExpression))
        XCTAssertNotEqual(kid, NotificationE2E.newKid())
    }
}

// MARK: - Room invites (Linked Rooms)

extension NotificationE2ETests {
    /// e2e.seal_event for notifier 0.105's room.invite (Furina invited you
    /// to Zoo trip: Link lk1a2b3c4d5e6f, room conduit-7f3e9a, profile "") at
    /// iat 1760000000. The plugin seals the room whole, ids included.
    private static let roomInviteEnvelope: [String: Any] = [
        "v": 1,
        "kid": kid,
        "msg": "event:d3a5c0e0b041ad48e882433999e96ce0",
        "iat": 1_760_000_000,
        "tok": "e842a6e15927fc0d",
        "z": 1,
        "req": "",
        "n": "BwcHBwcHBwcHBwcH",
        "ct": "QIqncEYJ_uyt5HGBUiMwPBN1pn7xQ1wIA_-AL89btZ5nGM2VcszWCVNOF2-JjhABnC0MDD1C2GzuldU78RN746B42PL4n-2CUNBntiO6eCbGJLcdb8PycXdYwRMnLYXbyzExm3eVRK3Ijv8iva4JcxXCoiShIj_UQabdr8ycvHnKc2mxACo13iCKYIvlRpgXuxgb5abiZlkWtgErQZ10gJuBMuNOcGSv8Y467BE",
    ]

    func testRoomInviteTapReadsTheRoomFromTheSealOrThePayload() throws {
        let sealed = delivered(envelope: Self.roomInviteEnvelope, type: "room.invite")
        guard case .verified(let verified) = NotificationE2E.evaluate(sealed, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now) else {
            return XCTFail("the plugin's invite should verify")
        }
        XCTAssertEqual(verified.content["title"] as? String, "Furina invited you to Zoo trip")
        XCTAssertEqual(verified.content["title_label"] as? String, "room.invite")

        let target = try XCTUnwrap(PushNotificationService.parseRoomInviteTarget(from: sealed, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now))
        // The ids from the seal, and the pairing its key belongs to, never
        // the relay's routing stub.
        XCTAssertEqual(target, RoomInviteTarget(
            link: "lk1a2b3c4d5e6f", roomID: "conduit-7f3e9a",
            dashboardID: UUID(uuidString: Self.dashboardID), relayGatewayID: Self.gatewayID
        ))
        XCTAssertTrue(PushNotificationService.isRoomInvitePush(sealed))
        XCTAssertNil(PushNotificationService.parseNotificationTarget(from: sealed, records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now),
                     "an invite opens no chat")
        // The type is bound in the seal, and so is when it was sent.
        XCTAssertNil(PushNotificationService.parseRoomInviteTarget(
            from: delivered(envelope: Self.roomInviteEnvelope, type: "response.ready"),
            records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now
        ))
        var redated = Self.roomInviteEnvelope
        redated["iat"] = 1_760_000_001
        XCTAssertNil(PushNotificationService.parseRoomInviteTarget(
            from: delivered(envelope: redated, type: "room.invite"),
            records: [record], knownGatewayIDs: [], keysProvisioned: false, now: now
        ))

        // A plain push, from a pairing without a key: the relay's layout,
        // with the room in body.conduit.
        func plain(_ room: [String: Any]?, type: String = "room.invite", dashboardID: String = Self.dashboardID,
                   gatewayID: String = "plain-gateway") -> [AnyHashable: Any] {
            let routing: [String: Any] = ["type": type, "profile": "", "gateway_id": gatewayID, "dashboard_id": dashboardID]
            var nested = routing
            if let room { nested["room"] = room }
            return [
                "aps": ["alert": ["title": "Room invite", "body": "Someone you've linked with invited you to a room."]],
                "conduit": routing,
                "body": ["conduit": nested],
            ]
        }
        func parse(_ userInfo: [AnyHashable: Any], records: [E2EKeyRecord] = [], known: Set<String> = []) -> RoomInviteTarget? {
            PushNotificationService.parseRoomInviteTarget(from: userInfo, records: records, knownGatewayIDs: known, keysProvisioned: !records.isEmpty, now: now)
        }
        let room: [String: Any] = ["link": "lk1a2b3c4d5e6f", "id": "conduit-7f3e9a"]
        XCTAssertEqual(parse(plain(room)), RoomInviteTarget(
            link: "lk1a2b3c4d5e6f", roomID: "conduit-7f3e9a",
            dashboardID: UUID(uuidString: Self.dashboardID), relayGatewayID: "plain-gateway"
        ))
        XCTAssertTrue(PushNotificationService.isRoomInvitePush(plain(room)))
        XCTAssertNil(parse(plain(nil)), "too big for APNs, the relay dropped the room: nothing to open")
        XCTAssertNil(parse(plain(room, type: "response.ready")))
        XCTAssertFalse(PushNotificationService.isRoomInvitePush(plain(room, type: "response.ready")))
        XCTAssertNil(parse(plain(["link": "lk 1", "id": "conduit-7f3e9a"])), "ids checked as the relay checks them")
        XCTAssertNil(parse(plain(["link": "lk1a2b3c4d5e6f", "id": "-conduit"])))
        XCTAssertNil(parse(plain(["link": "lk1a2b3c4d5e6f"])))
        let malformed = try XCTUnwrap(parse(plain(room, dashboardID: "not-a-uuid")))
        XCTAssertTrue(malformed.hasMalformedDashboardID, "fails closed, as a chat's tap does")
        XCTAssertNil(malformed.dashboardID)
        // Plaintext naming a pairing that has a key is a downgrade.
        XCTAssertNil(parse(plain(room, gatewayID: Self.gatewayID), records: [record], known: [Self.gatewayID]))
    }
}
