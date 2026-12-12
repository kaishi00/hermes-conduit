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
        var attributes = try computerTurnAttributes()
        // Details no key opens (and that no other test's opened copy is
        // cached under).
        attributes.sealed?.tok = "0000000000000000"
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
        // A color changed after a read is drawn: the file is read again once
        // its date moves (set here, so the clock's tick doesn't decide).
        HermesTurnGlows.save(["furina": "#abcdef"], dashboardID: "D1", url: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        XCTAssertEqual(HermesTurnGlows.hex(dashboardID: "D1", profile: "furina", url: url), "#abcdef")

        // Removing one dashboard drops only its glow entries; removing the last deletes the file.
        HermesTurnGlows.remove(dashboardID: "D1", url: url)
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D1", profile: "furina", url: url))
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D1", profile: "default", url: url))
        XCTAssertEqual(HermesTurnGlows.hex(dashboardID: "D2", profile: "furina", url: url), "#778899")
        HermesTurnGlows.remove(dashboardID: "D2", url: url)
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D2", profile: "furina", url: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// What the relay is told about the push-to-start token: the token while
    /// turns from the computer show, none once they don't, and nothing it
    /// already has.
    func testComputerTurnStartTokenGoesToTheRelayOnlyWhenItChanges() {
        typealias Registration = LiveTurnActivities.StartTokenRegistration
        func target(on: Bool = true, token: String? = "t1", installation: String? = "i1", language: String = "de", sent: Registration? = nil) -> Registration? {
            LiveTurnActivities.startTokenTarget(startsComputerTurns: on, token: token, installationID: installation, language: language, sent: sent)
        }
        let given = Registration(token: "t1", installationID: "i1", language: "de")
        XCTAssertEqual(target(), given)
        XCTAssertNil(target(sent: given), "The relay already has it")
        XCTAssertEqual(target(language: "fr", sent: given), Registration(token: "t1", installationID: "i1", language: "fr"), "Another language goes again")
        XCTAssertEqual(target(installation: "i2", sent: given), Registration(token: "t1", installationID: "i2", language: "de"), "So does another relay installation")
        XCTAssertEqual(target(token: "t2", sent: given), Registration(token: "t2", installationID: "i1", language: "de"), "And a new token")
        XCTAssertNil(target(token: nil), "On, with no token from iOS yet: nothing to say")
        XCTAssertNil(target(installation: nil), "No relay installation: nothing to say")
        let none = Registration(token: nil, installationID: "i1", language: nil)
        XCTAssertEqual(target(on: false, sent: given), none, "Off takes the token back")
        XCTAssertEqual(target(on: false), none, "Even one an earlier run gave")
        XCTAssertNil(target(on: false, sent: none))
    }

    /// A send the relay didn't confirm may still have landed: turned on (off
    /// confirmed before), then off while the token was on its way, and the
    /// answer lost, takes the token back at once.
    func testComputerTurnStartTokenUnconfirmedSendIsFollowedByTheNewState() {
        typealias Registration = LiveTurnActivities.StartTokenRegistration
        func resends(on: Bool, token: String? = "t1", attempted: Registration) -> Bool {
            LiveTurnActivities.resendsAfterFailedSend(attempted: attempted, startsComputerTurns: on, token: token, installationID: "i1", language: "de")
        }
        let none = Registration(token: nil, installationID: "i1", language: nil)
        let put = LiveTurnActivities.startTokenTarget(startsComputerTurns: true, token: "t1", installationID: "i1", language: "de", sent: none)
        XCTAssertEqual(put, Registration(token: "t1", installationID: "i1", language: "de"))
        XCTAssertTrue(resends(on: false, attempted: put!), "Off mid-flight: the token the relay may hold goes back")
        XCTAssertFalse(resends(on: true, attempted: put!), "Nothing changed: the next chance sends again, no loop")
        XCTAssertTrue(resends(on: true, token: "t2", attempted: put!), "A new token goes at once")
        XCTAssertFalse(resends(on: true, token: nil, attempted: none), "On, no token yet: nothing to say")
        XCTAssertTrue(resends(on: true, attempted: none), "On mid-way through taking it back: the token goes")
    }

    /// The opened details kept for a card's later draws: only for that very
    /// envelope, and only on a card whose chats they name.
    func testComputerTurnCachedDetailsAreBoundToTheirEnvelopeAndCard() throws {
        let records = { [Self.computerTurnRecord()] }
        let at = Self.computerTurnSealedAt
        let opened = try XCTUnwrap(HermesTurnSealedCard.cached(Self.computerTurnSealed, sessionIDs: ["stored-1"], records: records, now: at))
        XCTAssertEqual(opened.title, "Trip plans")
        XCTAssertEqual(HermesTurnSealedCard.cached(Self.computerTurnSealed, sessionIDs: ["stored-1"], records: { [] }, now: at), opened,
                       "A later draw takes the opened details without the Keychain")
        XCTAssertNil(HermesTurnSealedCard.cached(Self.computerTurnSealed, sessionIDs: ["other"], records: records, now: at),
                     "A hit for a card whose chats it doesn't name gives nothing")
        var forged = Self.computerTurnSealed
        forged.ct = String(forged.ct.reversed())
        XCTAssertNil(HermesTurnSealedCard.cached(forged, sessionIDs: ["stored-1"], records: records, now: at),
                     "The same kid and msg with another ciphertext isn't the cached card")
    }

    func testComputerTurnGlowsTrimsOldestEntriesInsteadOfWipingAllDashboardsAndUpdatesCacheUnderLock() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glows-trim-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        // Save more than HermesTurnGlows.limit entries across dashboards.
        HermesTurnGlows.save(["oldest": "#000001"], dashboardID: "D0", url: url)
        for index in 1..<(HermesTurnGlows.limit + 10) {
            HermesTurnGlows.save(["bot-\(index)": String(format: "#%06x", index)], dashboardID: "D-\(index % 4)", url: url)
        }

        // Oldest entry was trimmed, while recent entries across other dashboards survive (no full wipe).
        XCTAssertNil(HermesTurnGlows.hex(dashboardID: "D0", profile: "oldest", url: url))
        let lastIndex = HermesTurnGlows.limit + 9
        XCTAssertEqual(
            HermesTurnGlows.hex(dashboardID: "D-\(lastIndex % 4)", profile: "bot-\(lastIndex)", url: url),
            String(format: "#%06x", lastIndex)
        )
        let earlierSurviving = HermesTurnGlows.limit
        XCTAssertEqual(
            HermesTurnGlows.hex(dashboardID: "D-\(earlierSurviving % 4)", profile: "bot-\(earlierSurviving)", url: url),
            String(format: "#%06x", earlierSurviving)
        )

        // Updating an entry refreshes the in-process cache immediately without advancing mtime.
        HermesTurnGlows.save(["bot-\(lastIndex)": "#fedcba"], dashboardID: "D-\(lastIndex % 4)", url: url)
        XCTAssertEqual(
            HermesTurnGlows.hex(dashboardID: "D-\(lastIndex % 4)", profile: "bot-\(lastIndex)", url: url),
            "#fedcba"
        )
    }
}
