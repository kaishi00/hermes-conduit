import Foundation
import XCTest
@testable import Conduit

/// Bots Home's search and New chat in's sheet find a bot by its profile
/// name or the name it shows, accents, case and width aside (desktop#610).
final class BotSearchTests: XCTestCase {
    private func bot(_ name: String, title: String? = nil, display: String = "") -> BotProfile {
        BotProfile(name: name, botTitle: title, displayName: display, profileDescription: "", model: nil,
                   provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                   appearanceColor: nil, canonicalSession: nil, lastActive: nil)
    }

    /// Issue 3490: Bots Home's search counts the group's grid once per
    /// Hermes plus the hidden bots, and this dashboard's matches stay mixed
    /// while another dashboard's bots are there, whatever matches.
    func testBotsHomeSearchCountsTheGridAndHiddenBotsAndStaysMixed() {
        let far = UUID()
        let section = CombinedDashboardBotsSection(
            dashboardID: far, badge: V2DashboardBadge(letter: "V", colorIndex: 1, name: "VPS"), bots: [bot("atlas")], avatars: [:]
        )
        let own = [CombinedBotsHomeItem(dashboardID: nil, kind: .own(bot("coder"))), CombinedBotsHomeItem(dashboardID: nil, kind: .own(bot("writer")))]
        let group = own + [CombinedBotsHomeItem(dashboardID: far, kind: .other(bot("atlas"), section))]
        XCTAssertEqual(BotsHomeSearch.botCount(items: group, hidden: 2), 5)
        XCTAssertFalse(BotsHomeSearch.isMixed(items: own))
        XCTAssertTrue(BotsHomeSearch.isMixed(items: group))
        // A query matching only this dashboard's bots: the matches hold no
        // other dashboard's, and the decision still reads the whole grid.
        XCTAssertFalse(group.filter { BotSearch.matches($0.bot, query: "coder") }.containsOther)
    }

    func testEmptyQueryMatchesEveryBot() {
        XCTAssertTrue(BotSearch.matches(bot("curie"), query: ""))
        XCTAssertTrue(BotSearch.matches(bot("curie"), query: "   "))
        XCTAssertFalse(BotSearch.isActive("  "))
        XCTAssertTrue(BotSearch.isActive(" c "))
    }

    func testMatchesTheShownNameByAnyPart() {
        let lab = bot("genix-qa", title: "Genix Lab · Qualidade (Curie)")
        XCTAssertTrue(BotSearch.matches(lab, query: "curie"))
        XCTAssertTrue(BotSearch.matches(lab, query: "QUALIDADE"))
        XCTAssertFalse(BotSearch.matches(lab, query: "raiden"))
    }

    func testMatchesTheProfileName() {
        XCTAssertTrue(BotSearch.matches(bot("genix-qa", title: "Curie"), query: "genix"))
    }

    func testFoldsAccentsAndWidth() {
        XCTAssertTrue(BotSearch.matches(bot("joao", display: "João"), query: "JOÃO"))
        XCTAssertTrue(BotSearch.matches(bot("assistant", display: "Équipe"), query: "equipe"))
        XCTAssertTrue(BotSearch.matches(["ｃｕｒｉｅ"], query: "curie"))
    }

    func testOfferedFromThreeBots() {
        XCTAssertFalse(BotSearch.offered(bots: 2))
        XCTAssertTrue(BotSearch.offered(bots: 3))
    }

    func testNewChatInIsASheetPastItsMenu() {
        let eight = (1...8).map { "bot\($0)" }
        XCTAssertFalse(NewChatInPicker.searches(eight))
        XCTAssertTrue(NewChatInPicker.searches(eight + ["bot9"]))
    }
}
