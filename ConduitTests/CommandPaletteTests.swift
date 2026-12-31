import XCTest
@testable import Conduit

final class CommandPaletteTests: XCTestCase {
    private func row(_ id: String, _ group: CommandPaletteGroup, _ title: String, subtitle: String? = nil, keywords: String = "") -> CommandPaletteCandidate {
        CommandPaletteCandidate(id: id, group: group, title: title, subtitle: subtitle, keywords: keywords, symbol: "circle")
    }

    func testEmptyQueryShowsCommandsAndGoToOnly() {
        let all = [
            row("new", .commands, "New Chat"),
            row("go-sessions", .go, "Sessions"),
            row("chat-1", .chats, "Weekly review"),
            row("bot-1", .bots, "juniper")
        ]
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "  ").map(\.id), ["new", "go-sessions"])
    }

    func testRankingOrdersPrefixWordStartSubstringKeywordSubsequence() {
        let all = [
            row("subseq", .commands, "Moe"),
            row("keyword", .commands, "Zed", keywords: "me"),
            row("sub", .commands, "Xme"),
            row("word", .commands, "Send me"),
            row("prefix", .commands, "Me")
        ]
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "me").map(\.id), ["prefix", "word", "sub", "keyword", "subseq"])
    }

    func testWordStartAnywhereBeatsAnEarlierSubstring() {
        let all = [
            row("time", .commands, "Time"),
            row("remember", .commands, "Remember me")
        ]
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "me").map(\.id), ["remember", "time"])
    }

    func testMultiTokenAndAccents() {
        let all = [
            row("appearance", .commands, "Appearance", subtitle: "Settings", keywords: "theme avatar"),
            row("resume", .commands, "Résumé")
        ]
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "theme appearance").map(\.id), ["appearance"])
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "RÉSUMÉ").map(\.id), ["resume"])
        XCTAssertEqual(CommandPaletteSearch.filter(all, query: "chat nomatch").map(\.id), [])
    }
}
