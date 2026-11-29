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

    func testAPictureBesideALinksWordsDrawsAsAnIconInsideTheLink() {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes/threads/abc)")
        XCTAssertEqual(text.string, "\u{FFFC} Open in T3")
        let found = pictures(in: text)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.picture.pictureURL, icon)
        XCTAssertEqual(found.first?.picture.altText, "T3")
        // Part of the link, so a tap on the icon follows it too.
        let link = text.attribute(.link, at: 0, effectiveRange: nil)
        XCTAssertNotNil(link)
        XCTAssertEqual("\(link!)", "\(text.attribute(.link, at: 2, effectiveRange: nil)!)")
    }

    func testTheIconTakesTheLinesHeightSoTheLineNeverGrows() {
        let font = UIFont.systemFont(ofSize: 17)
        let picture = pictures(in: bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://x.example)", font: font)).first?.picture
        XCTAssertEqual(picture?.bounds.height, ceil(font.lineHeight))
        XCTAssertEqual(picture?.bounds.width, ceil(font.lineHeight))
        XCTAssertEqual(picture?.bounds.minY, floor(font.descender))
    }

    func testTheIconFollowsTheRunsFontInAHeading() {
        let heading = UIFont.systemFont(ofSize: 28, weight: .bold)
        let picture = pictures(in: bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://x.example)", font: heading)).first?.picture
        XCTAssertEqual(picture?.side, ceil(heading.lineHeight))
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

    func testCopyGivesTheAltTextInThePicturesPlace() {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)")
        let copied = MarkdownProseRun.copyableText(text)
        XCTAssertEqual(copied.string, "T3 Open in T3")
        XCTAssertTrue(pictures(in: copied).isEmpty)
    }

    func testTheSameMarkdownMadeTwiceIsEqualText() {
        let source = "[![T3](https://app.t3.codes/favicon-32x32.png) Open in T3](https://app.t3.codes)"
        XCTAssertTrue(bridged(source).isEqual(to: bridged(source)))
    }

    func testAPictureStillLoadingIsPendingAndAFailedOneIsNot() {
        let text = bridged("[![T3](https://app.t3.codes/favicon-32x32.png) Open](https://app.t3.codes)")
        XCTAssertEqual(InlineTextPictures.pendingURLs(in: text), [icon])
        InlineTextPictures.markFailedForTesting(icon)
        XCTAssertTrue(InlineTextPictures.pendingURLs(in: text).isEmpty)
    }
}
