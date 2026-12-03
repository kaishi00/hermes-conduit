import XCTest
@testable import Conduit

/// Two or more pictures in one message draw as one mosaic (issue 1801,
/// desktop issue 1161), in a sent message's attachments and a reply's
/// pictures alike. An extension, so the test plan gains no class.
extension ChatTypographyTests {
    func testPictureGridLaysTwoSideBySide() {
        let plan = PictureGrid.plan(count: 2, width: 290)

        XCTAssertEqual(plan.size, CGSize(width: 290, height: 174))
        XCTAssertEqual(plan.frames, [
            CGRect(x: 0, y: 0, width: 144, height: 174),
            CGRect(x: 146, y: 0, width: 144, height: 174),
        ])
    }

    func testPictureGridLaysThreeAsOneWideOverTwo() {
        let plan = PictureGrid.plan(count: 3, width: 300)

        XCTAssertEqual(plan.size, CGSize(width: 300, height: 225))
        XCTAssertEqual(plan.frames.count, 3)
        XCTAssertEqual(plan.frames[0], CGRect(x: 0, y: 0, width: 300, height: 134))
        XCTAssertEqual(plan.frames[1], CGRect(x: 0, y: 136, width: 149, height: 89))
        XCTAssertEqual(plan.frames[2], CGRect(x: 151, y: 136, width: 149, height: 89))
    }

    func testPictureGridLaysFourAndMoreAsTwoByTwo() {
        for count in [4, 9] {
            let plan = PictureGrid.plan(count: count, width: 300)
            XCTAssertEqual(plan.size, CGSize(width: 300, height: 300))
            XCTAssertEqual(plan.frames.count, 4)
            XCTAssertEqual(plan.frames[3], CGRect(x: 151, y: 151, width: 149, height: 149))
        }
    }

    func testPictureGridKeepsItsSizeOnAWideChat() {
        // A Mac's or an iPad's wide chat draws the same mosaic, never wider.
        XCTAssertEqual(PictureGrid.plan(count: 4, width: 760), PictureGrid.plan(count: 4, width: 300))
        // Asked for its ideal size, it wants its full width, so a bubble
        // hugging that ideal (a group room's) still gives it that.
        XCTAssertEqual(PictureGrid.plan(count: 3, width: nil).size.width, PictureGrid.maxWidth)
        XCTAssertEqual(PictureGrid.plan(count: 3, width: .infinity), PictureGrid.plan(count: 3, width: nil))
        XCTAssertEqual(PictureGrid.plan(count: 0, width: 300).size, .zero)
        // A narrow column narrows it.
        XCTAssertLessThanOrEqual(PictureGrid.plan(count: 2, width: 180).size.width, 180)
    }

    func testPictureGridShowsFourTilesTheLastSayingHowManyMore() {
        XCTAssertEqual(PictureGrid.shownCount(4), 4)
        XCTAssertNil(PictureGrid.moreCount(total: 4))
        XCTAssertEqual(PictureGrid.shownCount(9), 4)
        // The badge covers the fourth picture, so it counts it too: seven
        // say "+4", as on the desktop.
        XCTAssertEqual(PictureGrid.moreCount(total: 7), 4)
        XCTAssertEqual(PictureGrid.moreCount(total: 5), 2)
    }

    func testPictureViewerStripAndGridOnlyForMoreThanOnePicture() {
        XCTAssertFalse(ImageGallery.showsStrip(count: 1))
        XCTAssertTrue(ImageGallery.showsStrip(count: 2))
        // Closing a grid a "+N" opened closes the viewer; one opened from
        // the viewer goes back to the picture.
        XCTAssertTrue(ImageGallery.closingGridClosesViewer(openedOnGrid: true))
        XCTAssertFalse(ImageGallery.closingGridClosesViewer(openedOnGrid: false))
    }

    func testRepliesGroupTwoOrMorePicturesInARow() {
        let blocks: [MarkdownBlock] = [
            .paragraph("Here they are"),
            .image(url: "https://example.com/a.png", alt: "A"),
            .image(url: "MEDIA: /tmp/b.png", alt: "B"),
            .paragraph("And one more"),
            .image(url: "https://example.com/c.png", alt: "C"),
            .image(url: "MEDIA: /tmp/clip.mp4", alt: "Clip"),
            .image(url: "MEDIA: /tmp/d.jpg", alt: "D"),
            .image(url: "MEDIA: /tmp/e.jpg", alt: "E")
        ]

        // A lone picture keeps its own shape, and a video Hermes sent
        // keeps its card between pictures.
        let pictures = MarkdownProseRun.pictureRanges(in: blocks)
        XCTAssertEqual(pictures, [1..<3, 6..<8])

        let pieces = MarkdownProseRun.pieces(blockCount: blocks.count, runs: [], pictures: pictures)
        XCTAssertEqual(pieces.map(\.blocks), [0..<1, 1..<3, 3..<4, 4..<5, 5..<6, 6..<8])
        XCTAssertEqual(pieces.map(\.isPictures), [false, true, false, false, false, true])
        XCTAssertFalse(pieces.contains { $0.isPictures && $0.isRun })
    }

    func testPictureGridsSitBetweenProseRuns() {
        let blocks: [MarkdownBlock] = [
            .heading(level: 2, text: "Shots"),
            .paragraph("Alpha"),
            .image(url: "https://example.com/a.png", alt: ""),
            .image(url: "https://example.com/b.png", alt: ""),
            .paragraph("Bravo"),
            .unorderedList(["One", "Two"])
        ]

        let pieces = MarkdownProseRun.pieces(
            blockCount: blocks.count,
            runs: MarkdownProseRun.ranges(in: blocks),
            pictures: MarkdownProseRun.pictureRanges(in: blocks)
        )
        XCTAssertEqual(pieces.map(\.blocks), [0..<2, 2..<4, 4..<6])
        XCTAssertEqual(pieces.map(\.isRun), [true, false, true])
        XCTAssertEqual(pieces.map(\.isPictures), [false, true, false])
    }

    /// A large document or a budgeted reply mounts some blocks only: a
    /// grid draws the run's pictures that are mounted, at the first of them.
    func testPictureSlotsGridTheMountedPicturesOfARun() {
        let runs = [2..<6]

        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 1, in: runs, shown: 0..<10), .single)
        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 2, in: runs, shown: 0..<10), .grid(2..<6))
        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 3, in: runs, shown: 0..<10), .covered)
        // A window ending inside the run grids what it shows of it.
        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 2, in: runs, shown: 0..<4), .grid(2..<4))
        // A tail starting inside the run starts its own grid there.
        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 4, in: runs, shown: 4..<10), .grid(4..<6))
        // One picture of the run shown alone keeps its own shape.
        XCTAssertEqual(MarkdownProseRun.pictureSlot(at: 2, in: runs, shown: 0..<3), .single)
        XCTAssertEqual(MarkdownProseRun.pictureRanges(flags: [true, false, true, true, true]), [2..<5])
    }
}
