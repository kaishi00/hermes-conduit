//
//  GuestAccessTests.swift
//  ConduitTests
//
//  Guest access, stage 2 (docs/superpowers/plans/2026-12-19-guest-access-stage-2-app.md).
//  The protocol checks read the plugin's vectors: hermes-conduit-notifier
//  tests/fixtures/guest_vectors.json (made by scripts/guest_vectors.py, notifier#1771),
//  copied to Fixtures/. Copy it again when the plugin changes it.
//

import CryptoKit
import XCTest
@testable import Conduit

final class GuestAccessTests: XCTestCase {
    /// Where the running test's files go (`tempRoot`, `sampleFile`): the whole folder goes with the test.
    static var folder = FileManager.default.temporaryDirectory

    override func setUp() {
        super.setUp()
        Self.folder = FileManager.default.temporaryDirectory.appendingPathComponent("guest-tests-" + UUID().uuidString, isDirectory: true)
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        GuestMailboxURLProtocolStub.handler = nil
        GuestMailboxURLProtocolStub.requests = []
        GuestAccessStore.clearPersistedPendingState()
    }

    override func tearDown() {
        GuestMailboxURLProtocolStub.handler = nil
        GuestMailboxURLProtocolStub.requests = []
        GuestAccessStore.clearPersistedPendingState()
        try? FileManager.default.removeItem(at: Self.folder)
        super.tearDown()
    }

    static func vectors() throws -> GuestJSON {
        let url = try XCTUnwrap(Bundle(for: GuestAccessTests.self).url(forResource: "guest_vectors", withExtension: "json"))
        return try GuestJSON.parse(Data(contentsOf: url))
    }

    static func keys(_ name: String) throws -> GuestKeys {
        let identity = try XCTUnwrap(try vectors()["identities"]?[name])
        return try GuestKeys(signPrivate: XCTUnwrap(Data(base64URL: XCTUnwrap(identity["sign_private"]?.string))),
                             sealPrivate: XCTUnwrap(Data(base64URL: XCTUnwrap(identity["seal_private"]?.string))))
    }

    static func data(_ text: String?) throws -> Data {
        try XCTUnwrap(Data(base64URL: XCTUnwrap(text)))
    }

    // MARK: - RoomEnvelope

    func testIdentitiesMatchTheirVectorPublics() throws {
        for name in ["owner", "guest", "stranger"] {
            let identity = try XCTUnwrap(try Self.vectors()["identities"]?[name])
            let keys = try Self.keys(name)
            XCTAssertEqual(keys.signPublic.base64URLEncoded(), identity["sign_public"]?.string, name)
            XCTAssertEqual(keys.sealPublic.base64URLEncoded(), identity["seal_public"]?.string, name)
        }
    }

    func testInboxIsSha256OfSignKey() throws {
        let identity = try XCTUnwrap(try Self.vectors()["identities"]?["guest"])
        XCTAssertEqual(try Self.keys("guest").inbox, identity["inbox"]?.string)
        XCTAssertEqual(try Self.keys("guest").inbox.count, 43)
    }

    func testSealMatchesEveryVector() throws {
        let cases = try XCTUnwrap(try Self.vectors()["envelopes"]?.array)
        XCTAssertGreaterThanOrEqual(cases.count, 17)
        for vector in cases {
            let kind = try XCTUnwrap(vector["kind"]?.string)
            let from = try Self.keys(XCTUnwrap(vector["from"]?.string))
            let to = try Self.keys(XCTUnwrap(vector["to"]?.string))
            let sealed = try RoomEnvelope.seal(
                XCTUnwrap(vector["body"]), kind: kind, id: XCTUnwrap(vector["id"]?.string),
                link: XCTUnwrap(vector["link"]?.string), from: from, toSign: to.signPublic, toSeal: to.sealPublic,
                at: XCTUnwrap(vector["at"]?.int64),
                ephemeral: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.data(vector["ephemeral_private"]?.string)),
                nonce: ChaChaPoly.Nonce(data: Self.data(vector["nonce"]?.string)))
            let ours = try GuestJSON.parse(sealed)
            let theirs = try GuestJSON.parse(Data(XCTUnwrap(vector["data"]?.string).utf8))
            // CryptoKit's Ed25519 signatures are randomized, so sig is checked by opening; every other byte matches.
            XCTAssertEqual(ours.setting("sig", .null), theirs.setting("sig", .null), kind)
            XCTAssertNoThrow(try RoomEnvelope.open(sealed, as: to, senderSign: from.signPublic), kind)
        }
    }

    func testOpenReadsEveryVector() throws {
        for vector in try XCTUnwrap(try Self.vectors()["envelopes"]?.array) {
            let kind = try XCTUnwrap(vector["kind"]?.string)
            let to = try Self.keys(XCTUnwrap(vector["to"]?.string))
            let senderSign = try (vector["sender_sign"]?.string).map { try Self.data($0) }
            let opened = try RoomEnvelope.open(Data(XCTUnwrap(vector["data"]?.string).utf8), as: to, senderSign: senderSign)
            XCTAssertEqual(opened.kind, kind)
            XCTAssertEqual(opened.body, vector["body"], kind)
            XCTAssertEqual(opened.senderSign, try Self.keys(XCTUnwrap(vector["from"]?.string)).signPublic, kind)
        }
    }

    func testOpenRefusalsMatchTheirCodes() throws {
        var codes = Set<String>()
        for vector in try XCTUnwrap(try Self.vectors()["open_only"]?.array) {
            let code = try XCTUnwrap(vector["code"]?.string)
            let keys = try Self.keys(XCTUnwrap(vector["as"]?.string))
            let senderSign = try (vector["sender_sign"]?.string).map { try Self.data($0) }
            XCTAssertThrowsError(try RoomEnvelope.open(Data(XCTUnwrap(vector["data"]?.string).utf8), as: keys, senderSign: senderSign,
                                                       now: vector["now"]?.int64)) {
                XCTAssertEqual(($0 as? EnvelopeError)?.code, code)
            }
            codes.insert(code)
        }
        XCTAssertEqual(codes, ["bad_signature", "bad_seal", "not_for_me", "wrong_sender", "malformed", "stale"])
    }

    func testTooLargeIsRefusedBeforeSealing() throws {
        let owner = try Self.keys("owner"), guest = try Self.keys("guest")
        let body = GuestJSON.obj(["req": .string("req_00000001"), "text": .string(String(repeating: "a", count: 300_000))])
        XCTAssertThrowsError(try RoomEnvelope.seal(body, kind: "guest.send", id: "r.req_00000001", link: "dev_1", from: guest,
                                                   toSign: owner.signPublic, toSeal: owner.sealPublic, at: 1_797_600_000)) {
            XCTAssertEqual($0 as? EnvelopeError, .tooLarge)
        }
    }

    func testAStaleEnvelopeIsRefused() throws {
        let vector = try XCTUnwrap(try Self.vectors()["envelopes"]?.array?.first)
        let owner = try Self.keys("owner")
        let data = Data(try XCTUnwrap(vector["data"]?.string).utf8)
        let at = try XCTUnwrap(vector["at"]?.int64)
        XCTAssertNoThrow(try RoomEnvelope.open(data, as: owner, senderSign: nil, now: at + 60))
        XCTAssertThrowsError(try RoomEnvelope.open(data, as: owner, senderSign: nil, now: at + RoomEnvelope.maxAge + 1)) {
            XCTAssertEqual($0 as? EnvelopeError, .stale)
        }
    }

    /// The last second an envelope may name is one a 32-bit `Int` can't hold (older Apple Watches). It's sealed,
    /// written and read as it is, the next one is refused, and freshness is worked out past 2038 too.
    func testEnvelopeTimesGoPastWhatA32BitIntHolds() throws {
        let owner = try Self.keys("owner"), guest = try Self.keys("guest")
        func sealed(_ at: Int64) throws -> Data {
            try RoomEnvelope.seal(.obj(["req": .string("req_00000001")]), kind: "guest.bots", id: "r.req_00000001", link: "dev_1", from: guest,
                                  toSign: owner.signPublic, toSeal: owner.sealPublic, at: at)
        }
        XCTAssertEqual(RoomEnvelope.maxAt, 4_102_444_800)
        for at in [0, Int64(Int32.max), Int64(Int32.max) + 1, RoomEnvelope.maxAt] {
            let data = try sealed(at)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"at\":\(at),"))
            XCTAssertEqual(try RoomEnvelope.open(data, as: owner, senderSign: guest.signPublic, now: at).at, at)
            XCTAssertNoThrow(try RoomEnvelope.open(data, as: owner, senderSign: guest.signPublic, now: at + RoomEnvelope.maxAge))
            XCTAssertThrowsError(try RoomEnvelope.open(data, as: owner, senderSign: guest.signPublic, now: at + RoomEnvelope.maxAge + 1)) {
                XCTAssertEqual($0 as? EnvelopeError, .stale)
            }
        }
        for at in [-1, RoomEnvelope.maxAt + 1] {
            XCTAssertThrowsError(try sealed(at)) { XCTAssertEqual($0 as? EnvelopeError, .malformed) }
        }
    }

    // MARK: - GuestJSON

    /// Whole numbers are 64 bits on every device: one too long for a Watch's `Int` keeps its value and
    /// leaves the rest of the message readable.
    func testWholeNumbersAre64BitsEverywhere() throws {
        for value in [Int64.min, Int64(Int32.min) - 1, -1, 0, Int64(Int32.max), Int64(Int32.max) + 1, 4_102_444_800, .max] {
            let text = "{\"at\":\(value),\"n\":7}"
            let json = try GuestJSON.parse(Data(text.utf8))
            XCTAssertEqual(json["at"], .integer(value))
            XCTAssertEqual(json["at"]?.int64, value)
            XCTAssertEqual(json["at"]?.int, Int(exactly: value))
            XCTAssertEqual(json["n"]?.int, 7)
            XCTAssertEqual(json.text(), text)
        }
        XCTAssertThrowsError(try GuestJSON.parse(Data("9223372036854775808".utf8)))
    }

    /// A chat with no page yet works from `.distantPast`, which a 32-bit `Int` can't hold.
    @MainActor
    func testChatSecondsHoldEveryDate() {
        let past: Int64 = GuestChatModel.second(.distantPast)
        XCTAssertLessThan(past, Int64(Int32.min))
        let last: Int64 = GuestChatModel.second(Date(timeIntervalSince1970: 4_102_444_800.9))
        XCTAssertEqual(last, 4_102_444_800)
        for far in [TimeInterval(Int64.max), 1e300, .infinity] {
            XCTAssertEqual(GuestChatModel.second(Date(timeIntervalSince1970: far)), GuestChatModel.second(.distantFuture))
            XCTAssertEqual(GuestChatModel.second(Date(timeIntervalSince1970: -far)), past)
        }
    }

    /// A page whose times no calendar has still opens, with a message of this device's beside it.
    @MainActor
    func testAPageWithImpossibleTimesStillOpens() async throws {
        for at in [GuestJSON.integer(.max), .integer(.max - 511), .integer(.min), .double(1e300), .double(-1e300)] {
            let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
                guard opened.kind == "guest.send", let turn = opened.body["turn"] else { return [] }
                return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_1")]))
            })
            session.start()
            defer { session.stop() }
            let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1", now: { clock.now })
            _ = try await session.send(chat: "c_1", bot: "furina", text: "Hello")
            mailbox.respond = { Self.ok($0, .obj(["messages": .array([.obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"), "at": at])]),
                                                  "more": .bool(false)])) }
            await model.load()
            XCTAssertEqual(model.messages.map(\.id), [1])
            XCTAssertEqual(model.turns.map(\.text), ["Hello"])
        }
    }

    func testGuestJSONWritesAsPythonDoes() throws {
        let body = GuestJSON.obj(["b": .string("é\"\\\n\t\u{01}😀"), "a": .int(-3), "c": .array([.bool(true), .null])])
        XCTAssertEqual(body.text(), "{\"b\":\"é\\\"\\\\\\n\\t\\u0001😀\",\"a\":-3,\"c\":[true,null]}")
        XCTAssertEqual(try GuestJSON.parse(body.encoded()), body)
    }

    func testGuestJSONParsesSurrogatePairsAndRefusesJunk() throws {
        XCTAssertEqual(try GuestJSON.parse(Data("\"\\ud83d\\ude00\"".utf8)), .string("😀"))
        for junk in ["", "{", "[1,]", "{\"a\" 1}", "tru", "\"\u{01}\"", "1 2", "01", "-01", "+1", "1.", "1e", "1e+"] {
            XCTAssertThrowsError(try GuestJSON.parse(Data(junk.utf8)), junk)
        }
    }

    func testGuestJSONRefusesIntegersPastInt64() throws {
        XCTAssertEqual(try GuestJSON.parse(Data("9223372036854775807".utf8)), .integer(.max))
        XCTAssertEqual(try GuestJSON.parse(Data("-9223372036854775808".utf8)), .integer(.min))
        for big in ["9223372036854775808", "-9223372036854775809", "99999999999999999999"] {
            XCTAssertThrowsError(try GuestJSON.parse(Data(big.utf8)), big)
        }
        // A decimal past Double's range is refused too, never stored as infinity.
        XCTAssertThrowsError(try GuestJSON.parse(Data("1e400".utf8)))
    }

    func testGuestJSONKeepsCanonicallyEqualKeysApart() throws {
        // Python dicts compare keys by code points: é (U+00E9) and e + U+0301 are two keys.
        let parsed = try GuestJSON.parse(Data("{\"\u{00E9}\":1,\"e\u{0301}\":2}".utf8))
        XCTAssertEqual(parsed.members?.count, 2)
        XCTAssertEqual(parsed["\u{00E9}"], .int(1))
        XCTAssertEqual(parsed["e\u{0301}"], .int(2))
        let repeated = try GuestJSON.parse(Data("{\"a\":1,\"a\":2}".utf8))
        XCTAssertEqual(repeated.members?.count, 1)
        XCTAssertEqual(repeated["a"], .int(2))
    }

    // MARK: - MailboxRequestSigner

    func testSignerMatchesEveryMailboxAuthVector() throws {
        let guest = try Self.keys("guest")
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: guest.signPublic)
        for vector in try XCTUnwrap(try Self.vectors()["mailbox_auth"]?.array) {
            let method = try XCTUnwrap(vector["method"]?.string), target = try XCTUnwrap(vector["target"]?.string)
            let ts = try XCTUnwrap(vector["ts"]?.int64), nonce = try XCTUnwrap(vector["nonce"]?.string)
            let body = try XCTUnwrap(Data(base64URL: XCTUnwrap(vector["body_b64u"]?.string)))
            let host = try XCTUnwrap(vector["host"]?.string)
            let message = MailboxRequestSigner.signedMessage(method: method, host: host, target: target, ts: ts, nonce: nonce, body: body)
            XCTAssertEqual(String(decoding: message, as: UTF8.self), vector["signed_string"]?.string, target)
            let header = try MailboxRequestSigner.authorization(guest.signingKey(), method: method, host: host, target: target,
                                                                body: body, ts: ts, nonce: nonce)
            let prefix = "Mailbox-Ed25519 ts=\(ts),nonce=\(nonce),sig="
            XCTAssertTrue(header.hasPrefix(prefix), header)
            XCTAssertTrue(publicKey.isValidSignature(try XCTUnwrap(Data(base64URL: String(header.dropFirst(prefix.count)))), for: message))
            let theirs = try XCTUnwrap(vector["authorization"]?.string)
            XCTAssertTrue(publicKey.isValidSignature(try XCTUnwrap(Data(base64URL: String(theirs.dropFirst(prefix.count)))), for: message))
        }
    }
}
