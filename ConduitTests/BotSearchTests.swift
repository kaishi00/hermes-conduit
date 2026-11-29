import Foundation
import XCTest
@testable import Conduit

/// Bots Home's search and New chat in's sheet find a bot by its profile
/// name or the name it shows, accents, case and width aside (desktop#610).
final class BotSearchTests: XCTestCase {
    private func bot(_ name: String, title: String? = nil, display: String = "") -> BotProfile {
        BotProfile(name: name, botTitle: title, displayName: display, profileDescription: "", model: nil,
                   provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                   appearanceColor: nil, canonicalSession: nil, lastActive: nil, lastPreview: nil)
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
