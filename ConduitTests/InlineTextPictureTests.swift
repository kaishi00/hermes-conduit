import SwiftUI
import XCTest
@testable import Conduit

/// A web picture inside a link's words draws in the line, as an icon the
/// line's height (issue 3485): `[![T3](…/favicon.png) Open in T3](…)`.
@MainActor
final class InlineTextPictureTests: XCTestCase {
    private let icon = URL(string: "https://app.t3.codes/favicon-32x32.png")!

    override func setUp() {
        super.setUp()
        InlineTextPictures.resetForTesting()
    }

    override func tearDown() {
        InlineTextPictures.resetForTesting()
        super.tearDown()
    }

    private func bridged(_ source: String, font: UIFont = .systemFont(ofSize: 17)) -> NSAttributedString {
        SelectableTextView.bridge(
            InlineMarkdownContent.attributed(source: source, references: .empty),
            defaultFont: font,
            defaultColor: .label,
            linkColor: .link
        )
    }

    private func pictures(in text: NSAttributedString) -> [(range: NSRange, picture: InlineTextPicture)] {
        var found: [(NSRange, InlineTextPicture)] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, range, _ in
            if let picture = value as? InlineTextPicture { found.append((range, picture)) }
        }
        return found
    }

    func testAPictureBesideALinksWordsDrawsAsAnIconInsideTheLink() throws {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes/threads/abc)")
        XCTAssertEqual(text.string, "\u{FFFC} Open in T3")
        let found = pictures(in: text)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.picture.pictureURL, icon)
        XCTAssertEqual(found.first?.picture.altText, "T3")
        // Part of the link, so a tap on the icon follows it too.
        guard text.length > 2 else { return XCTFail("the text came out too short") }
        let iconLink = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil))
        let wordsLink = try XCTUnwrap(text.attribute(.link, at: 2, effectiveRange: nil))
        XCTAssertEqual("\(iconLink)", "https://app.t3.codes/threads/abc")
        XCTAssertEqual("\(wordsLink)", "https://app.t3.codes/threads/abc")
    }

    func testTheIconTakesTheLinesHeightSoTheLineNeverGrows() {
        let font = UIFont.systemFont(ofSize: 17)
        let picture = pictures(in: bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://x.example)", font: font)).first?.picture
        XCTAssertEqual(picture?.bounds.height, font.ascender - font.descender)
        XCTAssertEqual(picture?.bounds.width, font.ascender - font.descender)
        XCTAssertEqual(picture?.bounds.minY, font.descender)
    }

    func testTheIconFollowsTheRunsFontInAHeading() {
        let heading = UIFont.systemFont(ofSize: 28, weight: .bold)
        let picture = pictures(in: bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://x.example)", font: heading)).first?.picture
        XCTAssertEqual(picture?.side, heading.ascender - heading.descender)
    }

    func testALinkThatIsOnlyAPictureKeepsItsAltText() {
        let text = bridged("[![Screenshot](https://example.com/shot.png)](https://example.com)")
        XCTAssertEqual(text.string, "Screenshot")
        XCTAssertTrue(pictures(in: text).isEmpty)
    }

    func testAPictureOutsideALinkKeepsItsAltText() {
        let text = bridged("See ![chart](https://example.com/chart.png) here")
        XCTAssertEqual(text.string, "See chart here")
        XCTAssertTrue(pictures(in: text).isEmpty)
    }

    func testAPictureThatFailedBeforeKeepsItsAltText() {
        InlineTextPictures.markFailedForTesting(icon)
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        XCTAssertEqual(text.string, "T3 Open in T3")
    }

    func testOnlyWebPicturesDrawInTheLine() {
        let text = bridged("[![doc](file:///tmp/a.png) Open](https://example.com)")
        XCTAssertTrue(pictures(in: text).isEmpty)
    }

    func testTwoLinksEachWithAnIconDrawBoth() {
        let text = bridged("[![A](https://a.example/i.png) A](https://a.example) and [![B](https://b.example/i.png) B](https://b.example)")
        XCTAssertEqual(text.string, "\u{FFFC} A and \u{FFFC} B")
        XCTAssertEqual(pictures(in: text).map(\.picture.altText), ["A", "B"])
    }

    func testAPictureWithNoAltTextBesideALinksWordsStillDraws() {
        let text = bridged("[![](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        XCTAssertEqual(text.string, "\u{FFFC} Open in T3")
        XCTAssertEqual(pictures(in: text).first?.picture.altText, "")
    }

    func testAPictureWithNoAltTextOutsideALinkLeavesNothingBehind() {
        XCTAssertEqual(bridged("See ![](https://example.com/chart.png) here").string, "See  here")
    }

    func testAPictureInCodeStaysAsWritten() {
        let source = "`[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://app.t3.codes)`"
        XCTAssertEqual(bridged(source).string, "[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://app.t3.codes)")
    }

    func testFoundationGetsThePicturesAddressBackInsideALink() {
        let parsed = InlineMarkdownContent.attributed(
            source: "[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)",
            references: .empty
        )
        XCTAssertEqual(String(parsed.characters), "T3 Open in T3")
        let run = parsed.runs.first { $0.imageURL != nil }
        XCTAssertEqual(run?.imageURL, icon)
        XCTAssertNotNil(run?.link)
    }

    func testAPictureAddressWithBalancedParenthesesIsWhole() {
        let text = bridged("[![C](https://en.wikipedia.org/wiki/Comet_(2026).png) Comet](https://en.wikipedia.org)")
        XCTAssertEqual(text.string, "\u{FFFC} Comet")
        XCTAssertEqual(pictures(in: text).first?.picture.pictureURL.absoluteString, "https://en.wikipedia.org/wiki/Comet_(2026).png")
    }

    func testAPinnedPassageIsFoundWhereItsPictureIsDrawn() throws {
        let text = bridged("Go: [![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        let readable = try XCTUnwrap(InlineTextPictures.readable(text))
        XCTAssertEqual(readable.string, "Go: T3 Open in T3")
        let found = (readable.string as NSString).range(of: "T3 Open")
        let drawn = InlineTextPictures.drawnRanges([found], offsets: readable.drawnOffsets)
        XCTAssertEqual(drawn, [NSRange(location: 4, length: 6)])
        XCTAssertEqual((text.string as NSString).substring(with: drawn[0]), "\u{FFFC} Open")
        XCTAssertNil(InlineTextPictures.readable(bridged("No pictures")))
    }

    func testTheWatchCallsBackWhenItsPictureArrivesOrFails() {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://app.t3.codes)")
        let watch = InlineTextPictureWatch()
        var calls = 0
        watch.watch(text) { calls += 1 }
        NotificationCenter.default.post(name: InlineTextPictures.didChange, object: URL(string: "https://other.example/i.png")!)
        XCTAssertEqual(calls, 0, "another picture's arrival changes nothing here")
        InlineTextPictures.markFailedForTesting(icon)
        NotificationCenter.default.post(name: InlineTextPictures.didChange, object: icon)
        XCTAssertEqual(calls, 1)
        NotificationCenter.default.post(name: InlineTextPictures.didChange, object: icon)
        XCTAssertEqual(calls, 2, "a later load (its picture dropped from memory) redraws too")
    }

    func testTheWatchStopsForATextWithNothingLoading() {
        let watch = InlineTextPictureWatch()
        var calls = 0
        watch.watch(bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://app.t3.codes)")) { calls += 1 }
        watch.watch(bridged("Plain words")) { calls += 1 }
        NotificationCenter.default.post(name: InlineTextPictures.didChange, object: icon)
        XCTAssertEqual(calls, 0)
    }

    func testCopyGivesTheAltTextInThePicturesPlace() {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        let copied = MarkdownProseRun.copyableText(text)
        XCTAssertEqual(copied.string, "T3 Open in T3")
        XCTAssertTrue(pictures(in: copied).isEmpty)
    }

    func testCopyInAPlainTextViewGivesTheAltText() {
        let textView = SelectableTextView.makeTextView()
        textView.attributedText = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        textView.selectedRange = NSRange(location: 0, length: textView.attributedText.length)
        // Clears only, never a read of what was there before: that read can
        // wedge a CI simulator (see ComposerPasteTextViewTests).
        let pasteboard = UIPasteboard.general
        pasteboard.items = []
        defer { pasteboard.items = [] }
        textView.copy(nil)
        XCTAssertEqual(pasteboard.string, "T3 Open in T3")
    }

    func testTheSameMarkdownMadeTwiceIsEqualText() {
        let source = "[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)"
        XCTAssertTrue(bridged(source).isEqual(to: bridged(source)))
    }

    func testAPictureStillLoadingIsUnsettledAndAFailedOneIsSettled() {
        XCTAssertFalse(InlineTextPictures.isSettled(icon))
        InlineTextPictures.markFailedForTesting(icon)
        XCTAssertTrue(InlineTextPictures.isSettled(icon))
    }

    func testAFailureIsTriedAgainAfterAWhile() {
        InlineTextPictures.markFailedForTesting(icon, at: Date().addingTimeInterval(-InlineTextPictures.failureLifetime - 1))
        XCTAssertTrue(InlineTextPictures.canDraw(icon), "a phone back online gets its icons")
        // The next time the text is made, the icon is back in place and loading again.
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        XCTAssertEqual(text.string, "\u{FFFC} Open in T3")
        XCTAssertFalse(InlineTextPictures.isSettled(icon))
    }

    func testAPictureThatCantDrawDoesntCountAsALinksWords() {
        InlineTextPictures.markFailedForTesting(URL(string: "https://b.example/i.png")!)
        let text = bridged("[![A](https://a.example/i.png)![B](https://b.example/i.png)](https://a.example)")
        XCTAssertTrue(pictures(in: text).isEmpty)
        XCTAssertEqual(text.string, "AB")
    }

    func testAnEmptyAltTextInALinkThatIsOnlyAPictureLeavesNothingBehind() {
        XCTAssertEqual(bridged("[![](https://a.example/i.png)](https://a.example) end").string, " end")
    }

    func testCopyTableLeavesOutTheEmptyAltStandIn() {
        let text = MarkdownTableLayout.plainText(
            headers: ["Link"],
            rows: [["[![](https://a.example/i.png) Open](https://a.example)"]],
            references: .empty
        )
        XCTAssertEqual(text, "Link\n Open")
    }
}
