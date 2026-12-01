//
//  BotDirectoryTests.swift
//  ConduitTests
//
//  The bot directory (BotDirectoryClient): a bot's Holds and the category
//  table read from the plugin's routes, and the user's changes written
//  back to them.
//

import XCTest
@testable import Conduit

@MainActor
final class BotDirectoryTests: XCTestCase {
    private func row(_ overrides: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = [
            "id": "0190-a", "title": "Router manual", "summary": "PDF from the box", "relation": "maintains",
            "category": "documents", "sensitive": false, "aliases": ["router"], "via": "~/Documents/router.pdf",
            "visibility": ["level": "my_bots", "bots": [], "own": "category", "set_by": "bot"],
            "confirmed_at": 1_700_000_000.0, "needs_confirmation": false, "checked_at": 1_700_100_000.0,
            "check_ok": true, "flag": NSNull(), "found": 3, "asked": 1,
        ]
        for (key, value) in overrides { row[key] = value }
        return row
    }

    func testAHoldReadsItsStandingVisibilityAndFileCheck() throws {
        let hold = try XCTUnwrap(BotHold(row()))
        XCTAssertEqual(hold.relation, .maintains)
        XCTAssertEqual(hold.level, .myBots)
        XCTAssertEqual(hold.own.level, .category)
        XCTAssertEqual(hold.standing, .confirmed(Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(hold.fileCheck, BotHold.FileCheck(present: true, at: Date(timeIntervalSince1970: 1_700_100_000)))
        XCTAssertEqual(hold.found, 3)
        XCTAssertEqual(hold.asked, 1)
    }

    /// Stale is still listed, marked; what its owner said wins over age;
    /// a file check is its own line, never a confirmation.
    func testStandingFollowsTheOwnersWordThenAge() throws {
        let stale = try XCTUnwrap(BotHold(row(["needs_confirmation": true, "check_ok": false])))
        XCTAssertEqual(stale.standing, .needsConfirmation(since: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(stale.fileCheck?.present, false)
        let moved = try XCTUnwrap(BotHold(row(["flag": "moved", "flag_detail": "Zhongli"])))
        XCTAssertEqual(moved.standing, .moved(to: "Zhongli"))
        let gone = try XCTUnwrap(BotHold(row(["flag": "no_longer_held", "needs_confirmation": true])))
        XCTAssertEqual(gone.standing, .noLongerHeld)
        let unchecked = try XCTUnwrap(BotHold(row(["checked_at": NSNull()])))
        XCTAssertNil(unchecked.fileCheck)
    }

    func testSelectedBotsNameTheBotsThatFindIt() throws {
        let hold = try XCTUnwrap(BotHold(row([
            "visibility": ["level": "selected", "bots": ["zhongli", "nahida"], "own": "selected", "set_by": "user"],
        ])))
        XCTAssertEqual(hold.own, BotDirectoryVisibility(level: .selected, bots: ["zhongli", "nahida"]))
        let bots = [["profile": "zhongli", "name": "Zhongli"], ["profile": "nahida", "name": "Nahida"]]
            .compactMap(BotDirectoryBot.init)
        XCTAssertEqual(BotHoldsList.foundBy(hold, bots: bots), ["Zhongli", "Nahida"].formatted(.list(type: .and)))
    }

    /// Following a Selected category, the entry's own setting names no bots.
    func testAnEntryFollowingASelectedCategoryHasNoBotsOfItsOwn() throws {
        let hold = try XCTUnwrap(BotHold(row([
            "visibility": ["level": "selected", "bots": ["zhongli"], "own": "category", "set_by": "bot"],
        ])))
        XCTAssertEqual(hold.levelBots, ["zhongli"])
        XCTAssertEqual(hold.own, BotDirectoryVisibility(level: .category, bots: []))
    }

    func testTheHoldsAnswerAndAMalformedOne() throws {
        let holds = try BotHolds(["ok": true, "limit": 60, "entries": [row(), ["id": "bad"]],
                                  "bots": [["profile": "furina", "name": "Furina"], ["name": "no profile"]]])
        XCTAssertEqual(holds.entries.map(\.id), ["0190-a"], "a row it can't read is left out")
        XCTAssertEqual(holds.limit, 60)
        XCTAssertEqual(holds.bots.map(\.name), ["Furina"])
        XCTAssertThrowsError(try BotHolds(["ok": false]))
    }

    func testThePolicyTableAndItsDefaults() throws {
        var policy = try BotDirectoryPolicy(["ok": true, "categories": [
            ["category": "documents", "sensitive": false, "default": "my_bots", "level": "my_bots", "bots": []],
            ["category": "health", "sensitive": true, "default": "private", "level": "selected", "bots": ["nahida"]],
        ], "bots": [["profile": "nahida", "name": "Nahida"]]])
        XCTAssertEqual(policy.categories.map(\.level), [.myBots, .selected])
        XCTAssertEqual(policy.categories[1].bots, ["nahida"])
        XCTAssertEqual(policy.categories[1].defaultLevel, .private)
        let saved = try XCTUnwrap(BotDirectoryCategory(["category": "health", "sensitive": true, "default": "private",
                                                        "level": "private", "bots": ["nahida"]]))
        XCTAssertEqual(saved.bots, [], "bots only count for Selected bots")
        policy.replace(saved)
        XCTAssertEqual(policy.categories.map(\.level), [.myBots, .private])
    }

    /// The user's writes: the bot's profile in the route, the setting and
    /// its bots in the body, and only Selected bots carries bots.
    func testWritesNameTheProfileAndTheSetting() async throws {
        var sent: [(String, String, [String: Any]?)] = []
        let client = BotDirectoryClient(request: { path, method, body in
            sent.append((path, method, body))
            if path.contains("/visibility") { return ["ok": true, "entry": self.row()] }
            if path.contains("/policy") {
                return ["ok": true, "category": ["category": "finance", "sensitive": true, "default": "private",
                                                 "level": "my_bots", "bots": []]]
            }
            return ["ok": true, "removed": "0190-a"]
        })
        try await client.remove("0190-a", profile: "nahida")
        _ = try await client.setVisibility("0190-a", to: BotDirectoryVisibility(level: .myBots), profile: "nahida")
        let saved = try await client.setPolicy("finance", to: .myBots, bots: ["ignored"], profile: "default")
        XCTAssertEqual(sent.map(\.0), [
            "/api/plugins/conduit_push/directory/holds/remove?profile=nahida",
            "/api/plugins/conduit_push/directory/holds/visibility?profile=nahida",
            "/api/plugins/conduit_push/directory/policy",
        ])
        XCTAssertEqual(sent.map(\.1), ["POST", "POST", "POST"])
        XCTAssertEqual(sent[0].2?["id"] as? String, "0190-a")
        XCTAssertEqual(sent[1].2?["visibility"] as? String, "my_bots")
        XCTAssertEqual(sent[2].2?["bots"] as? [String], [])
        XCTAssertEqual(saved.level, .myBots)
    }
}
