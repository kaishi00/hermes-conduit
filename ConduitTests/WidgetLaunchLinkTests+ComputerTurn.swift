import XCTest
@testable import Conduit

/// The card the relay starts for a turn sent from Conduit for desktop
/// (issue 3605): what the start push carries, how its sealed details open
/// and what the card shows. An extension of an existing class, so the CI
/// planner's lanes stay within their batch budget.
extension WidgetLaunchLinkTests {
    /// hermes-conduit-notifier `e2e.seal_live_activity`'s output for these
    /// inputs (kid, secret 0...31, installation, gateway gw-1, session
    /// stored-1, iat 1765400000, nonce 100...111) with details
    /// {"title":"Trip plans","profile":"furina","profile_name":"Furina"}.
    private static let computerTurnSealed = HermesTurnSealed(
        v: 1,
        kid: "0123456789abcdef0123456789abcdef",
        msg: "live:3a6e22e4b6df882ba2973052d40f4719",
        iat: 1_765_400_000,
        tok: "d640da904110b138",
        z: 1,
        req: "",
        n: "ZGVmZ2hpamtsbW5v",
        ct: "Fm8o88zlxHmxo24brVT3NutMuafpBx6fDHK5hK_vwKxKFq2u9recbHqcaomW-fMp4ahxZ1-bPhKMkVeoUmSvOS3JBn47nsXWYkqLgK2wyIWy6ElVzOg"
    )
    private static let computerTurnSealedAt = Date(timeIntervalSince1970: 1_765_400_000)

    private static func computerTurnRecord(kid: String = computerTurnSealed.kid, profile: String? = "default") -> E2EKeyRecord {
        E2EKeyRecord(
            kid: kid,
            secret: Data(0..<32),
            installationID: "11111111-2222-3333-4444-555555555555",
            gatewayID: "gw-1",
            dashboardID: "D1",
            profile: profile,
            createdAt: computerTurnSealedAt
        )
    }

    /// The relay's start push attributes (`liveActivityStartPush`): seconds
    /// since 1970, a blank title, the link as a string, and the sealed card.
    private func computerTurnAttributes() throws -> HermesTurnAttributes {
        let sealed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.computerTurnSealed))
        let object: [String: Any] = [
            "chatTitle": "",
            "startedAt": 1_765_400_000,
            "language": "",
            "link": "conduit://session/stored-1",
            "sessionIDs": ["stored-1"],
            "sealed": sealed,
        ]
        return try JSONDecoder().decode(HermesTurnAttributes.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testComputerTurnStartPushAttributesDecode() throws {
        let attributes = try computerTurnAttributes()
        XCTAssertEqual(attributes.startedAt, Self.computerTurnSealedAt, "The relay's seconds are since 1970")
        XCTAssertEqual(attributes.chatTitle, "")
        XCTAssertEqual(attributes.link.absoluteString, "conduit://session/stored-1")
        XCTAssertEqual(attributes.sessionIDs, ["stored-1"])
        XCTAssertEqual(attributes.sealed, Self.computerTurnSealed)
        XCTAssertNil(attributes.dashboardID)

        // Conduit's own attributes still read back as they were written.
        let link = try XCTUnwrap(URL(string: "conduit://session/rt?profile=default"))
        let own = HermesTurnAttributes(chatTitle: "Chat", startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000), language: "de", link: link, sessionIDs: ["rt"], dashboardID: "D1")
        let back = try JSONDecoder().decode(HermesTurnAttributes.self, from: JSONEncoder().encode(own))
        XCTAssertEqual(back.startedAt, own.startedAt)
        XCTAssertEqual(back.link, link)
        XCTAssertNil(back.sealed)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(own)) as? [String: Any])
        object["sealed"] = ["v": "not an envelope"]
        XCTAssertNil(try JSONDecoder().decode(HermesTurnAttributes.self, from: JSONSerialization.data(withJSONObject: object)).sealed,
                     "Sealed details that don't read leave the card as it is")
    }

    func testComputerTurnSealedDetailsOpenWithThePairingKey() throws {
        let opened = try XCTUnwrap(HermesTurnSealedCard.open(
            Self.computerTurnSealed, sessionIDs: ["stored-1"], records: [Self.computerTurnRecord()], now: Self.computerTurnSealedAt
        ))
        XCTAssertEqual(opened, HermesTurnSealedCard(title: "Trip plans", profile: "furina", profileName: "Furina", sessionID: "stored-1", dashboardID: "D1"))

        XCTAssertNil(HermesTurnSealedCard.open(Self.computerTurnSealed, sessionIDs: ["other"], records: [Self.computerTurnRecord()], now: Self.computerTurnSealedAt),
                     "Details sealed for another chat don't go on this card")
        XCTAssertNil(HermesTurnSealedCard.open(Self.computerTurnSealed, sessionIDs: ["stored-1"], records: [Self.computerTurnRecord(kid: "ffffffffffffffffffffffffffffffff")], now: Self.computerTurnSealedAt),
                     "No key of this iPhone's opens it")
        XCTAssertNil(HermesTurnSealedCard.open(Self.computerTurnSealed, sessionIDs: ["stored-1"], records: [Self.computerTurnRecord()], now: Self.computerTurnSealedAt.addingTimeInterval(2 * 24 * 60 * 60)),
                     "Stale details don't open")
        var moved = Self.computerTurnSealed
        moved.msg = "live:00000000000000000000000000000000"
        XCTAssertNil(HermesTurnSealedCard.open(moved, sessionIDs: ["stored-1"], records: [Self.computerTurnRecord()], now: Self.computerTurnSealedAt),
                     "The envelope's fields are bound to it")
    }

    func testComputerTurnCardShowsItsSealedDetails() throws {
        let attributes = try computerTurnAttributes()
        let opened = HermesTurnSealedCard(title: "Trip plans", profile: "furina", profileName: "Furina", sessionID: "stored-1", dashboardID: "D1")
        let card = HermesTurnCard(attributes, opened: .some(opened))
        XCTAssertEqual(card.title, "Trip plans")
        XCTAssertEqual(card.profileName, "Furina")
        XCTAssertEqual(card.profile, "furina")
        XCTAssertEqual(card.dashboardID, "D1")
        XCTAssertEqual(ConduitAppLink(url: card.link), .session(id: "stored-1", profile: "furina", dashboard: "D1"), "A tap opens the chat in its own profile and dashboard")

        let unopened = HermesTurnCard(attributes, opened: .some(nil))
        XCTAssertEqual(unopened.title, "")
        XCTAssertNil(unopened.dashboardID)
        XCTAssertEqual(ConduitAppLink(url: unopened.link), .session(id: "stored-1", profile: nil, dashboard: nil))

        // A card Conduit started shows its own attributes.
        let link = try XCTUnwrap(URL(string: "conduit://session/rt?profile=work&dashboard=D2"))
        let own = HermesTurnCard(HermesTurnAttributes(chatTitle: "Chat", startedAt: Self.computerTurnSealedAt, language: "system", link: link, sessionIDs: ["rt"], profileName: "Hermes", glowHex: "#c83a3a", dashboardID: "D2"))
        XCTAssertEqual(own.title, "Chat")
        XCTAssertEqual(own.profile, "work")
        XCTAssertEqual(own.dashboardID, "D2")
        XCTAssertEqual(own.glowHex, "#c83a3a")
        XCTAssertEqual(own.link, link)
    }

    /// A card whose details no key opens names no dashboard or profile, so
    /// the live registry settles it by its chat ids alone, like a card an
    /// older build started.
    func testComputerTurnUnopenedCardGoesByItsChatIDs() throws {
        let attributes = try computerTurnAttributes()
        let running = HermesTurnAttributes.ContentState(phase: .thinking)
        func verdict(_ live: Set<String>) -> LiveTurnProgress.RegistryVerdict {
            LiveTurnProgress.registryVerdict(attributes: attributes, state: running, liveSessionIDs: live, profile: "work", dashboardID: "D9",
                                             now: Self.computerTurnSealedAt.addingTimeInterval(120), grace: LiveTurnActivities.registryGrace)
        }
        XCTAssertEqual(verdict(["stored-1"]), .running)
        XCTAssertEqual(verdict([]), .absent)
    }

    func testComputerTurnGlowsAreKeptByDashboardAndProfile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glows-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D1", profile: "furina", url: url))
        HermesTurnGlows.save(["furina": "#112233", "default": "#445566"], dashboardID: "D1", url: url)
        HermesTurnGlows.save(["furina": "#778899"], dashboardID: "D2", url: url)
        XCTAssertEqual(HermesTurnGlows.hex(dashboardID: "D1", profile: "furina", url: url), "#112233")
        XCTAssertEqual(HermesTurnGlows.hex(dashboardID: "D2", profile: "furina", url: url), "#778899", "Another dashboard's same-named profile is another bot")
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D2", profile: "default", url: url))
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D1", profile: nil, url: url))
    }
}
