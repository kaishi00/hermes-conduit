import XCTest
@testable import Conduit

/// A lone ~ is a range or "about" in Korean and Japanese (10~20분, ~¥500),
/// so only two tildes strike text (issue 3532, desktop issue 825).
final class MarkdownTildesTests: XCTestCase {

    func testEscapesOnlyLoneTildes() {
        XCTAssertEqual(MarkdownTildes.escapingLone("10~20 and ~~gone~~"), #"10\~20 and ~~gone~~"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("~~~"), "~~~")
        XCTAssertEqual(MarkdownTildes.escapingLone("no tildes"), "no tildes")
    }

    func testLeavesCodeSpansAutolinksAndEscapesAsWritten() {
        XCTAssertEqual(MarkdownTildes.escapingLone("`a~b` 1~2"), #"`a~b` 1\~2"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("``x ` ~ y`` ~"), #"``x ` ~ y`` \~"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("<https://x.y/~me> ~"), #"<https://x.y/~me> \~"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("<kei~chan@example.com> ~"), #"<kei~chan@example.com> \~"#)
        // Not autolinks: a ~ in an address's domain, a one-letter scheme, a space inside.
        XCTAssertEqual(MarkdownTildes.escapingLone("<x~a@y~z>"), #"<x\~a@y\~z>"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("<a:x~1>"), #"<a:x\~1>"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("<3 ~ 5>"), #"<3 \~ 5>"#)
        XCTAssertEqual(MarkdownTildes.escapingLone(#"already \~ escaped"#), #"already \~ escaped"#)
        // An unclosed backtick is text, so the tilde after it still counts.
        XCTAssertEqual(MarkdownTildes.escapingLone("` 3~5"), #"` 3\~5"#)
    }

    func testTwoRangesInAReplyKeepTheirTildes() {
        let drawn = InlineMarkdownContent.attributed(source: "Takes 10~20 minutes, about 3~5 items.", references: .empty)
        XCTAssertEqual(String(drawn.characters), "Takes 10~20 minutes, about 3~5 items.")
        XCTAssertFalse(drawn.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
    }

    func testCJKRangesAndPricesKeepTheirTildes() {
        let drawn = InlineMarkdownContent.attributed(source: "10~20분 걸려요. 3~5個, ~¥500", references: .empty)
        XCTAssertEqual(String(drawn.characters), "10~20분 걸려요. 3~5個, ~¥500")
    }

    func testTwoTildesStillStrike() {
        let drawn = InlineMarkdownContent.attributed(source: "was ~~wrong~~ right", references: .empty)
        XCTAssertEqual(String(drawn.characters), "was wrong right")
        XCTAssertTrue(drawn.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
    }

    func testALinkWithATildeStillOpensItsAddress() {
        let drawn = InlineMarkdownContent.attributed(source: "[home](https://x.y/~me) 1~2", references: .empty)
        XCTAssertEqual(String(drawn.characters), "home 1~2")
        XCTAssertEqual(drawn.runs.compactMap(\.link).first?.absoluteString, "https://x.y/~me")
    }

    func testABareAddressKeepsItsTildeAsWritten() {
        XCTAssertEqual(MarkdownTildes.escapingLone("see https://example.com/~user and 1~2"), #"see https://example.com/~user and 1\~2"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("www.example.com/~me 3~5"), #"www.example.com/~me 3\~5"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("a:b ~"), #"a:b \~"#)
        // The address ends at its link's ")" or the bracket around it, so ranges after it still count.
        XCTAssertEqual(MarkdownTildes.escapingLone("[home](https://x.y/~me)1~2,3~4"), #"[home](https://x.y/~me)1\~2,3\~4"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("(see https://x.y/a_(b)~c)1~2"), #"(see https://x.y/a_(b)~c)1\~2"#)
        // Issue 3557: only http, https and ftp are linked bare, and an escaped
        // parenthesis in an address isn't counted.
        XCTAssertEqual(MarkdownTildes.escapingLone("irc://a~1 and 3~5"), #"irc://a\~1 and 3\~5"#)
        XCTAssertEqual(MarkdownTildes.escapingLone("ftp://x.y/~me 3~5"), #"ftp://x.y/~me 3\~5"#)
        XCTAssertEqual(MarkdownTildes.escapingLone(#"[home](https://x.y/a\(b)1~2,3~4"#), #"[home](https://x.y/a\(b)1\~2,3\~4"#)
    }

    func testAnAutolinksSchemeIsAtMost32Characters() {
        let scheme = String(repeating: "a", count: 33)
        XCTAssertEqual(MarkdownTildes.escapingLone("<\(scheme):x~1>"), "<\(scheme):x\\~1>")
        let fits = String(repeating: "a", count: 32)
        XCTAssertEqual(MarkdownTildes.escapingLone("<\(fits):x~1>"), "<\(fits):x~1>")
    }

    func testAnEmailAutolinkDrawsAsALinkWithItsTilde() throws {
        let drawn = InlineMarkdownContent.attributed(source: "<kei~chan@example.com> 1~2", references: .empty)
        XCTAssertEqual(String(drawn.characters), "kei~chan@example.com 1~2")
        let link = try XCTUnwrap(drawn.runs.compactMap(\.link).first)
        XCTAssertTrue(link.absoluteString.hasSuffix("kei~chan@example.com"), link.absoluteString)
    }

    func testABareAddressKeepsItsTilde() {
        let drawn = InlineMarkdownContent.attributed(source: "see https://example.com/~user and 1~2", references: .empty)
        XCTAssertEqual(String(drawn.characters), "see https://example.com/~user and 1~2")
    }

    func testPreviewsAndPulseKeepTheTildes() {
        XCTAssertEqual(PreviewText.plain("**Soon**: 10~20 minutes, 3~5 items"), "Soon: 10~20 minutes, 3~5 items")
        XCTAssertEqual(PulseWidgetFeed.plain("Rain 3~5 mm, wind 10~20 km/h", markdown: true), "Rain 3~5 mm, wind 10~20 km/h")
        let card = PulseCard.formatted("Rain 3~5 mm, wind 10~20 km/h", markdown: true)
        XCTAssertEqual(String(card.characters), "Rain 3~5 mm, wind 10~20 km/h")
        XCTAssertFalse(card.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
    }
}
