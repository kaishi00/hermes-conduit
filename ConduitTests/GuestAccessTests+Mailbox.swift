//
//  GuestAccessTests+Mailbox.swift
//  ConduitTests
//
//  Guest access: the mailbox client, invites and the Keychain record.
//

import CryptoKit
import XCTest
@testable import Conduit

final class GuestMailboxURLProtocolStub: URLProtocol {
    /// (status, body, extra headers) for each request.
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data, [String: String]))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var seen = request
        if seen.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            seen.httpBody = data
        }
        Self.requests.append(seen)
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, body, headers) = try handler(seen)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })
            else { throw URLError(.badURL) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuestMailboxURLProtocolStub.self]
        return URLSession(configuration: configuration)
    }
}

extension GuestAccessTests {
    private func stubbedMailbox(clock: Int64 = 1_797_600_000) -> GuestMailbox {
        GuestMailboxURLProtocolStub.requests = []
        return GuestMailbox(url: URL(string: "https://rooms.milim.dev")!, session: GuestMailboxURLProtocolStub.session(),
                            clock: { clock })
    }

    func testMailboxStopsAtDeclaredAndStreamedLimits() async throws {
        let guest = try Self.keys("guest")
        let mailbox = stubbedMailbox()
        defer { GuestMailboxURLProtocolStub.handler = nil }
        // register ignores the answer, so a JSON parse failure cannot mask an unbounded read.
        let cap = GuestMailbox.maxAnswerBytes
        GuestMailboxURLProtocolStub.handler = { _ in (201, Data(repeating: 32, count: cap), [:]) }
        try await mailbox.register(keys: guest)
        for (status, count, headers) in [(201, 2, ["Content-Length": String(cap + 1)]),
                                         (201, cap + 1, [:]), (403, GuestMailbox.maxRefusalBytes + 1, [:])] {
            GuestMailboxURLProtocolStub.handler = { _ in (status, Data(repeating: 32, count: count), headers) }
            do {
                try await mailbox.register(keys: guest)
                XCTFail("Oversized answer accepted")
            } catch let error as GuestMailboxError {
                XCTAssertEqual(error, GuestMailboxError(code: "bad_answer", status: status))
            }
        }
    }

    @MainActor
    func testRelaySweepKeepsGuestBindingBeforeTheKeyArrives() throws {
        let dashboard = UUID(), synthetic = UUID()
        var access = try Self.access()
        access.pushDashboardID = synthetic
        func gateway(_ binding: UUID) -> RelayMetaInfo.Gateway {
            RelayMetaInfo.Gateway(id: UUID().uuidString, name: "Hermes", pluginVersion: nil, pluginCapabilities: [],
                                  lastEventAt: nil, dashboardID: binding.uuidString.lowercased())
        }
        let guest = gateway(synthetic), old = gateway(synthetic), removed = gateway(UUID())
        let listed = [guest, old, removed, gateway(dashboard)]
        let key = E2EKeyRecord(kid: "active", secret: Data(), installationID: "install", gatewayID: guest.id,
                               dashboardID: synthetic.uuidString, profile: nil, createdAt: Date())
        func protected(_ access: GuestAccess, registering: Set<UUID>, keys: [E2EKeyRecord]?, now: Date = Date()) throws -> Set<String>? {
            let record = try JSONEncoder().encode([access])
            return RemovedDashboardPairings.protectedGuestGateways(listed, guests: GuestAccessStore(read: { .data(record) }),
                                                                    registering: registering, removed: [removed.id], readKeys: { keys },
                                                                    now: now)
        }
        XCTAssertEqual(try protected(access, registering: [synthetic], keys: []), Set([guest.id, old.id]))
        // Off or rollback failed at the relay: the retained UUID alone no longer shields either gateway.
        XCTAssertEqual(try protected(access, registering: [], keys: [key]), Set<String>())
        // A crash between claiming and saving the key shields that synthetic binding only briefly.
        let recent = Date(timeIntervalSince1970: 1_000_000)
        access.pushStartedAt = recent
        XCTAssertEqual(try protected(access, registering: [], keys: [], now: recent.addingTimeInterval(60)), Set([guest.id, old.id]))
        XCTAssertEqual(try protected(access, registering: [], keys: [], now: recent.addingTimeInterval(301)), Set<String>())
        access.pushStartedAt = nil
        access.pushKid = key.kid
        let kept = try XCTUnwrap(protected(access, registering: [], keys: [key]))
        // Only the exact gateway of the active key is kept; sharing an installation
        // or a retained synthetic dashboard UUID does not shield another claim.
        XCTAssertEqual(kept, [guest.id])
        XCTAssertEqual(RemovedDashboardPairings.toDrop(gateways: listed, savedDashboardIDs: [dashboard],
                                                       savedGatewayIDs: kept, removedGatewayIDs: []), [old.id, removed.id])
        XCTAssertFalse(RemovedDashboardPairings.stillDrops(guest, savedDashboardIDs: [dashboard],
                                                           savedGatewayIDs: kept, removedGatewayIDs: [guest.id]))
        XCTAssertEqual(try protected(access, registering: [], keys: nil), Set([guest.id, old.id]))
        let legacy = RelayMetaInfo.Gateway(id: UUID().uuidString, name: "Hermes", pluginVersion: nil,
                                           pluginCapabilities: [], lastEventAt: nil, dashboardID: nil)
        let explicit = Set([removed.id, legacy.id])
        let locked = RemovedDashboardPairings.protectedGuestGateways(listed + [legacy], guests: GuestAccessStore(read: { .unreadable }),
                                                                     registering: [], removed: explicit, readKeys: { [] })
        XCTAssertEqual(RemovedDashboardPairings.toDrop(gateways: listed + [legacy], savedDashboardIDs: [dashboard],
                                                       savedGatewayIDs: locked, removedGatewayIDs: explicit), [removed.id, legacy.id])
    }

    /// A registration completing between awaited DELETEs refreshes the sweep's
    /// live protection even after the registering set is empty.
    @MainActor
    func testGuestPairingProtectionRefreshesWhenARegistrationCompletes() throws {
        let synthetic = UUID()
        var access = try Self.access()
        access.pushDashboardID = synthetic
        access.pushStartedAt = Date()
        func gateway(_ binding: UUID) -> RelayMetaInfo.Gateway {
            RelayMetaInfo.Gateway(id: UUID().uuidString, name: "Hermes", pluginVersion: nil, pluginCapabilities: [],
                                  lastEventAt: nil, dashboardID: binding.uuidString.lowercased())
        }
        let guest = gateway(synthetic), old = gateway(synthetic)
        var recordData = try JSONEncoder().encode([access])
        var keys: [E2EKeyRecord] = []
        var keyReads = 0
        let store = GuestAccessStore(read: { .data(recordData) }, write: { recordData = $0; return true },
                                     clear: { recordData = Data(); return true }, appliesPending: false)
        let protection = GuestPairingProtection(store: store, readKeys: { keyReads += 1; return keys })
        // A claim still registering shields the synthetic binding.
        XCTAssertEqual(protection.protected([guest, old], registering: [synthetic], removed: []), [guest.id, old.id])
        // Registration finishes while a DELETE is awaited; its key is saved and
        // the live registering set is already empty at the next recheck.
        access.pushStartedAt = nil
        access.pushKid = "active"
        recordData = try JSONEncoder().encode([access])
        store.reload()
        keys = [E2EKeyRecord(kid: "active", secret: Data(), installationID: "install", gatewayID: guest.id,
                             dashboardID: synthetic.uuidString, profile: nil, createdAt: Date())]
        let nowRegistering = Set<UUID>()
        let protected = protection.protected([guest, old], registering: nowRegistering, removed: [])
        XCTAssertEqual(protected, [guest.id])
        XCTAssertGreaterThanOrEqual(keyReads, 2, "the completed registration refreshes the key snapshot")
        XCTAssertTrue(RemovedDashboardPairings.stillDrops(old, savedDashboardIDs: [],
                                                          savedGatewayIDs: protected, removedGatewayIDs: []))
        XCTAssertFalse(RemovedDashboardPairings.stillDrops(guest, savedDashboardIDs: [],
                                                           savedGatewayIDs: protected, removedGatewayIDs: []))
    }

    /// A long sweep reads the Keychain once, not once a DELETE, until a registration changes (issue 5110).
    @MainActor
    func testALongRelaySweepReadsTheKeychainOnce() throws {
        let synthetic = UUID()
        var access = try Self.access()
        access.pushDashboardID = synthetic
        access.pushKid = "active"
        let recordData = try JSONEncoder().encode([access])
        let store = GuestAccessStore(read: { .data(recordData) }, appliesPending: false)
        let gateways = (0..<100).map { _ in
            RelayMetaInfo.Gateway(id: UUID().uuidString, name: "Hermes", pluginVersion: nil, pluginCapabilities: [],
                                  lastEventAt: nil, dashboardID: synthetic.uuidString.lowercased())
        }
        var keyReads = 0
        let protection = GuestPairingProtection(store: store, readKeys: {
            keyReads += 1
            return [E2EKeyRecord(kid: "active", secret: Data(), installationID: "install", gatewayID: gateways[7].id,
                                 dashboardID: synthetic.uuidString, profile: nil, createdAt: Date())]
        })
        let kept = gateways.filter { !protection.protected([$0], registering: [], removed: []).isEmpty }
        XCTAssertEqual(kept.map(\.id), [gateways[7].id])
        XCTAssertEqual(keyReads, 1)
        _ = protection.protected([gateways[0]], registering: [synthetic], removed: [])
        XCTAssertEqual(keyReads, 2)
    }

    /// A page with a full 1 MB envelope, whole and unchanged, read a byte at a time (issue 5110). The time in the
    /// log is an unoptimised simulator build's, off the main actor.
    func testAFullSizedPageIsReadWholeAndInTime() async throws {
        let guest = try Self.keys("guest")
        let mailbox = stubbedMailbox()
        defer { GuestMailboxURLProtocolStub.handler = nil }
        let sealed = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let page = Data(#"{"envelopes":[{"seq":7,"sender":"lane","body":"\#(sealed.base64EncodedString())"}],"next":7}"#.utf8)
        GuestMailboxURLProtocolStub.handler = { _ in (200, page, [:]) }
        // The work it takes, not the time on the wall: a hosted simulator can stand still for 20 s (#5347).
        let began = ContinuousClock.now, worked = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let got = try await mailbox.fetch(keys: guest, after: 0, limit: 50, wait: 0)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - worked) / 1_000_000_000
        print("guest mailbox page: \(page.count) bytes, \(seconds) s of work in \(began.duration(to: .now))")
        XCTAssertEqual(got.next, 7)
        XCTAssertEqual(got.envelopes.map(\.data), [sealed])
        XCTAssertLessThan(seconds, 20)
    }

    func testFetchSignsAndSendsWait() async throws {
        let guest = try Self.keys("guest")
        let mailbox = stubbedMailbox()
        let envelope = Data("sealed".utf8)
        GuestMailboxURLProtocolStub.handler = { _ in
            (200, GuestJSON.obj(["envelopes": .array([.obj(["seq": .int(13), "sender": .string("lane"),
                                                             "received_at": .int(1), "body": .string(envelope.base64EncodedString())])]),
                                 "next": .int(13)]).encoded(), [:])
        }
        let page = try await mailbox.fetch(keys: guest, after: 12, wait: 25)
        XCTAssertEqual(page.next, 13)
        XCTAssertEqual(page.envelopes, [GuestDelivered(seq: 13, sender: "lane", data: envelope)])
        let request = try XCTUnwrap(GuestMailboxURLProtocolStub.requests.first)
        let target = "/v1/inboxes/\(guest.inbox)/envelopes?after=12&limit=50&wait=25"
        XCTAssertEqual(request.url?.absoluteString, "https://rooms.milim.dev" + target)
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(header.hasPrefix("Mailbox-Ed25519 ts=1797600000,nonce="), header)
        let nonce = try XCTUnwrap(header.components(separatedBy: "nonce=").last?.components(separatedBy: ",").first)
        let signature = try XCTUnwrap(Data(base64URL: XCTUnwrap(header.components(separatedBy: "sig=").last)))
        let message = MailboxRequestSigner.signedMessage(method: "GET", host: "rooms.milim.dev", target: target,
                                                         ts: 1_797_600_000, nonce: nonce, body: Data())
        XCTAssertTrue(try Curve25519.Signing.PublicKey(rawRepresentation: guest.signPublic).isValidSignature(signature, for: message))
        XCTAssertGreaterThanOrEqual(request.timeoutInterval, 55)
    }

    /// Places past 2,147,483,647 are read and acked whole, and one row that can't be read holds up neither its
    /// neighbours nor `next`: an older Apple Watch, whose `Int` ends there, asked for the same page for ever.
    func testAPageGoesOnPastARowItCantRead() async throws {
        let guest = try Self.keys("guest")
        let mailbox = stubbedMailbox(clock: 4_000_000_000)
        let body = GuestJSON.string(Data("sealed".utf8).base64EncodedString())
        let far: Int64 = 9_000_000_000
        GuestMailboxURLProtocolStub.handler = { _ in
            (200, GuestJSON.obj(["envelopes": .array([
                .obj(["seq": .integer(far), "sender": .string("lane"), "body": body]),
                .obj(["seq": .double(1e30), "sender": .string("lane"), "body": body]),
                .obj(["seq": .integer(far + 2), "sender": .string("lane"), "body": .string("not base64!")]),
                .obj(["seq": .integer(far + 3), "sender": .string("lane"), "body": body])
            ]), "next": .integer(far + 3)]).encoded(), [:])
        }
        let page = try await mailbox.fetch(keys: guest, after: far - 1, wait: 0)
        XCTAssertEqual(page.envelopes.map(\.seq), [far, far + 3])
        XCTAssertEqual(page.next, far + 3)
        try await mailbox.ack(keys: guest, through: page.next)
        let requests = GuestMailboxURLProtocolStub.requests
        XCTAssertEqual(requests.first?.url?.query, "after=8999999999&limit=50")
        XCTAssertTrue(requests.first?.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Mailbox-Ed25519 ts=4000000000,") == true)
        XCTAssertEqual(requests.last?.httpBody, Data(#"{"through":9000000003}"#.utf8))
    }

    func testSendUsesBearerAndIdempotencyKey() async throws {
        let owner = try Self.keys("owner")
        let mailbox = stubbedMailbox()
        GuestMailboxURLProtocolStub.handler = { _ in (201, Data("{\"expires_at\":1}".utf8), [:]) }
        try await mailbox.send(inbox: owner.inbox, token: "device-token-0123456789", data: Data("x".utf8), idempotencyKey: "r.req_00000001")
        let request = try XCTUnwrap(GuestMailboxURLProtocolStub.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/inboxes/\(owner.inbox)/envelopes")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer device-token-0123456789")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "r.req_00000001")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.httpBody, Data("x".utf8))
    }

    func testClockOffFromDateHeader() async throws {
        let mailbox = stubbedMailbox(clock: 1_797_600_000)
        GuestMailboxURLProtocolStub.handler = { _ in (401, Data("{\"error\":\"unauthorized\"}".utf8), ["Date": "Sat, 19 Dec 2026 12:00:00 GMT"]) }
        do {
            _ = try await mailbox.fetch(keys: try Self.keys("guest"), after: 0, wait: 0)
            XCTFail("a 401 with a far clock is clock_off")
        } catch let error as GuestMailboxError {
            XCTAssertEqual(error.code, "clock_off")
        }
    }

    func testRetryableStatuses() {
        for status in [429, 502, 503, 504, 507] {
            XCTAssertTrue(GuestMailboxError(code: "x", status: status).isRetryable, "\(status)")
        }
        for status in [400, 401, 403, 404, 500] {
            XCTAssertFalse(GuestMailboxError(code: "x", status: status).isRetryable, "\(status)")
        }
        XCTAssertTrue(GuestMailboxError.unreachable.isRetryable)
        XCTAssertFalse(GuestMailboxError(code: "clock_off", status: nil).isRetryable)
    }

    func testRefusalCodeComesFromTheBody() async throws {
        let mailbox = stubbedMailbox()
        GuestMailboxURLProtocolStub.handler = { _ in (403, Data("{\"error\":\"registration_closed\"}".utf8), [:]) }
        do {
            try await mailbox.register(keys: try Self.keys("guest"))
            XCTFail("refused")
        } catch let error as GuestMailboxError {
            XCTAssertEqual(error, GuestMailboxError(code: "registration_closed", status: 403))
        }
    }

    // MARK: - GuestInvite

    func testInviteParsesTheVectorURL() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        let fields = try XCTUnwrap(vector["fields"])
        let invite = try XCTUnwrap(GuestInvite.parse(XCTUnwrap(vector["url"]?.string)))
        XCTAssertEqual(invite.owner, "Éric")
        XCTAssertEqual(invite.mailbox.absoluteString, fields["mailbox"]?.string)
        XCTAssertEqual(invite.inbox, fields["inbox"]?.string)
        XCTAssertEqual(invite.invite, "inv_abc123")
        XCTAssertEqual(invite.secret, fields["secret"]?.string)
        XCTAssertEqual(invite.token, fields["token"]?.string)
        XCTAssertEqual(invite.exp, fields["exp"]?.int64)
        XCTAssertEqual(invite.bots, [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli")])
    }

    func testInviteParsesFromPastedText() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        XCTAssertEqual(GuestInvite.parse(try XCTUnwrap(vector["pasted"]?.string)), GuestInvite.parse(try XCTUnwrap(vector["url"]?.string)))
        XCTAssertNil(GuestInvite.parse("no invite here"))
    }

    /// Bad rows are left out, and the invite still opens (issue 5195).
    func testInviteLeavesOutBotsItCantUse() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        let fields = try XCTUnwrap(vector["fields"])
        let row = { (id: String, name: String) in GuestJSON.obj(["id": .string(id), "name": .string(name)]) }
        let bots = GuestJSON.array([row("furina", "Furina"), row("furina", "Again"), row("", "Nobody"), row(" nahida", "Padded"),
                                    row("mona", "  "), .obj(["id": .string("zhongli")]), row("zhongli", "Zhongli")])
        let invite = try XCTUnwrap(GuestInvite.parse(GuestInvite.prefix + fields.setting("bots", bots).encoded().base64URLEncoded()))
        XCTAssertEqual(invite.bots, [GuestBot(id: "furina", name: "Furina"), GuestBot(id: "zhongli", name: "Zhongli")])
    }

    /// The https link the plugin makes, and the older conduit:// one, read as the same invite.
    func testInviteParsesTheWebLink() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        let url = try XCTUnwrap(vector["url"]?.string)
        let payload = try XCTUnwrap(url.components(separatedBy: "#").last)
        let old = try XCTUnwrap(GuestInvite.parse(GuestInvite.prefix + payload))
        XCTAssertEqual(GuestInvite.parse(GuestInvite.webPrefix + payload), old)
        XCTAssertEqual(GuestInvite.parse("Join my bots: " + GuestInvite.webPrefix + payload + " (Eric)"), old)
        XCTAssertNil(GuestInvite.parse("https://example.com/join#" + payload))
        // The first invite in the text wins, whichever spelling comes later.
        XCTAssertEqual(GuestInvite.parse(GuestInvite.prefix + payload + " then " + GuestInvite.webPrefix + "AAAA"), old)
        // A bare mention of the join page before the invite doesn't hide it, however many.
        XCTAssertEqual(GuestInvite.parse(String(repeating: GuestInvite.webPrefix + " ", count: 20) + GuestInvite.prefix + payload), old)
        XCTAssertEqual(GuestInvite.parse("Open " + GuestInvite.webPrefix + " or paste " + GuestInvite.prefix + payload), old)
    }

    /// A tapped invite link opens Join as guest on its card; other links are left for the rest of the app.
    @MainActor
    func testATappedInviteLinkOpensJoin() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        let payload = try XCTUnwrap(XCTUnwrap(vector["url"]?.string).components(separatedBy: "#").last)
        let app = GuestApp(store: GuestAccessStore(), mailbox: { _ in GuestFakeOwnerMailbox(owner: try! Self.keys("owner"), clock: GuestTestClock()) })
        XCTAssertFalse(app.openLink(try XCTUnwrap(URL(string: "conduit://new"))))
        // Another link that only carries an invite in it is left for its own handler.
        XCTAssertFalse(app.openLink(try XCTUnwrap(URL(string: "conduit://settings?x=" + GuestInvite.prefix.replacingOccurrences(of: "#", with: "") + "#" + payload))))
        XCTAssertNil(app.linkedInvite)
        for prefix in GuestInvite.prefixes {
            app.linkedInvite = nil
            XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: prefix + payload))))
            let linked = try XCTUnwrap(app.linkedInvite)
            let model = GuestJoinModel(app: app, deviceName: "Test")
            XCTAssertTrue(model.read(linked.text))
            guard case .card(let invite) = model.phase else { return XCTFail("no card for \(prefix)") }
            XCTAssertEqual(invite.invite, "inv_abc123")
            XCTAssertTrue(app.store.all.isEmpty, "an opened invite waits for Join; it never auto-accepts")
            // Tapped again while its card is up, that card stays (no second Join).
            XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: prefix + payload))))
            XCTAssertEqual(app.linkedInvite, linked)
            // So is the same invite in the other spelling.
            for other in GuestInvite.prefixes {
                XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: other + payload))))
                XCTAssertEqual(app.linkedInvite, linked)
            }
            // Once it's closed, a tap shows it again.
            app.linkedInvite = nil
            XCTAssertTrue(app.openLink(try XCTUnwrap(URL(string: prefix + payload))))
            XCTAssertEqual(app.linkedInvite?.text, linked.text)
        }
    }

    func testInviteRefusesOtherVersionsAndBadFields() throws {
        let vector = try XCTUnwrap(try Self.vectors()["invites"]?.array?.first)
        let fields = try XCTUnwrap(vector["fields"])
        func url(_ json: GuestJSON) -> String { GuestInvite.prefix + json.encoded().base64URLEncoded() }
        XCTAssertNotNil(GuestInvite.parse(url(fields)))
        XCTAssertNil(GuestInvite.parse(url(fields.setting("v", .int(2)))))
        XCTAssertNil(GuestInvite.parse(url(fields.setting("mailbox", .string("http://rooms.milim.dev")))))
        // The mailbox is an origin: a path, query or fragment would resolve register and send differently.
        for bad in ["https://rooms.milim.dev/mailbox", "https://rooms.milim.dev/?x=1", "https://rooms.milim.dev/#a"] {
            XCTAssertNil(GuestInvite.parse(url(fields.setting("mailbox", .string(bad)))), bad)
        }
        XCTAssertNotNil(GuestInvite.parse(url(fields.setting("mailbox", .string("https://rooms.milim.dev/")))))
        XCTAssertNil(GuestInvite.parse(url(fields.setting("inbox", .string(String(repeating: "A", count: 43))))))
        XCTAssertNil(GuestInvite.parse(url(fields.setting("secret", .string("short")))))
        XCTAssertNil(GuestInvite.parse(GuestInvite.prefix + "not base64 json"))
    }

    func testAnInviteExpires() throws {
        let invite = try XCTUnwrap(GuestInvite.parse(XCTUnwrap(try Self.vectors()["invites"]?.array?.first?["url"]?.string)))
        XCTAssertFalse(invite.isExpired(now: Date(timeIntervalSince1970: TimeInterval(invite.exp - 1))))
        XCTAssertTrue(invite.isExpired(now: Date(timeIntervalSince1970: TimeInterval(invite.exp))))
    }

    // MARK: - GuestAccessStore

    static func access(owner: String = "owner", name: String = "Eric", joined: Bool = true) throws -> GuestAccess {
        let ownerKeys = try keys(owner)
        return GuestAccess(ownerInbox: ownerKeys.inbox, ownerName: name, mailbox: URL(string: "https://rooms.milim.dev")!,
                           ownerSign: ownerKeys.signPublic, ownerSeal: ownerKeys.sealPublic, keys: try keys("guest"),
                           deviceID: "dev_\(owner)", laneToken: "lane-token-0123456789", pendingJoin: nil,
                           sendToken: joined ? "device-token-0123456789" : nil, guestID: joined ? "g_mei" : nil,
                           guestName: joined ? "Mei" : nil, bots: [GuestBot(id: "furina", name: "Furina")], cursor: 0, openTurns: [])
    }

    @MainActor
    func testStoreKeepsEachOwnerApart() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(try Self.access(owner: "owner", name: "Eric")))
        XCTAssertTrue(store.save(try Self.access(owner: "stranger", name: "Ana")))
        XCTAssertEqual(GuestAccessStore().all.map(\.ownerName), ["Eric", "Ana"])
        store.remove(ownerInbox: try Self.keys("owner").inbox)
        XCTAssertEqual(GuestAccessStore().all.map(\.ownerName), ["Ana"])
        store.remove(ownerInbox: try Self.keys("stranger").inbox)
        XCTAssertFalse(backend.hasAccount(KeychainHelper.guestAccessKey))
    }

    @MainActor
    func testStoreItemIsThisDeviceOnly() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        GuestAccessStore().save(try Self.access())
        XCTAssertEqual(backend.accessibility(ofAccount: KeychainHelper.guestAccessKey),
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }
}
