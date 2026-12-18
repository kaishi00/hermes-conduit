//
//  PlacesPageTests.swift
//  Conduit
//
//  Places (Eric 2026-12-15): what each place shows of itself. Studio is
//  drawn by the film changed last, its first shot's poster, and what waits
//  on the person; Pulse by its two newest open cards; Artifacts by its
//  pictures before its files. In an extension of SidebarLayoutTests, so
//  the test planner sees no new class.
//

import XCTest
@testable import Conduit

extension SidebarLayoutTests {
    func testPlacesShowsTheFilmChangedLastFirst() throws {
        let rows: [[String: Any]] = [
            ["id": "a1b2c3d4e5", "title": "Old", "updated": 10],
            ["id": "b1b2c3d4e5", "title": "New", "updated": 30],
            ["id": "c1b2c3d4e5", "title": "Never"],
        ]
        let films = rows.compactMap(StudioFilmSummary.init)
        XCTAssertEqual(PlacesPreview.films(films).map(\.title), ["New", "Old", "Never"])
    }

    func testPlacesDrawsAFilmByItsFirstShotsPosterElseAShelfStill() throws {
        let posters: [String: Any] = ["posters/renders/shot-02.mp4.jpg": [:], "posters/renders/shot-01.mp4.jpg": [:],
                                      "shelf/poster.png": [:]]
        let shelf: [[String: Any]] = [["id": "s1", "title": "Poster", "kind": "image", "file": "shelf/poster.png"]]
        let film = try XCTUnwrap(StudioFilm(placesFilm(previews: posters, shelf: shelf)))
        XCTAssertEqual(PlacesPreview.poster(film), "posters/renders/shot-01.mp4.jpg")
        // No shot rendered yet: a still on the Shelf the host keeps a preview of.
        let still = try XCTUnwrap(StudioFilm(placesFilm(previews: ["shelf/poster.png": [:]], shelf: shelf)))
        XCTAssertEqual(PlacesPreview.poster(still), "shelf/poster.png")
        // A still without a preview, or turned down, draws nothing.
        XCTAssertNil(PlacesPreview.poster(try XCTUnwrap(StudioFilm(placesFilm(previews: [:], shelf: shelf)))))
        let declined: [[String: Any]] = [["id": "s1", "kind": "image", "file": "shelf/poster.png", "declined": true]]
        XCTAssertNil(PlacesPreview.poster(try XCTUnwrap(StudioFilm(placesFilm(previews: ["shelf/poster.png": [:]], shelf: declined)))))
    }

    func testPlacesCountsWhatAFilmWaitsOnThePersonFor() throws {
        let needs: [[String: Any]] = [
            ["id": "n1", "prompt": "A neon sign", "by": "nahida"],
            ["id": "n0", "prompt": "Given already", "by": "nahida", "filled": "s1"],
        ]
        let shelf: [[String: Any]] = [
            ["id": "s1", "kind": "image", "file": "shelf/a.png"],
            ["id": "s2", "kind": "image", "file": "shelf/b.png", "approved": true],
            ["id": "s3", "kind": "image", "file": "shelf/c.png", "declined": true],
            ["id": "s4", "kind": "image", "file": "shelf/d.png", "mine": true],
        ]
        let film = try XCTUnwrap(StudioFilm(placesFilm(previews: [:], shelf: shelf, needs: needs)))
        // One open ask, and one still neither kept nor turned down.
        XCTAssertEqual(PlacesPreview.waiting(film), 2)
    }

    func testPlacesShowsPulsesTwoNewestOpenCards() throws {
        let cards = try [
            pulseCard(#"{"id": 4, "kind": "followup", "title": "Rain at 5", "created_at": 1800000400}"#),
            pulseCard(#"{"id": 3, "kind": "followup", "title": "Done one", "created_at": 1800000300, "done_at": 1800000350}"#),
            pulseCard(#"{"id": 2, "kind": "followup", "title": "Package", "created_at": 1800000200, "seen_at": 1800000250}"#),
            pulseCard(#"{"id": 1, "kind": "followup", "title": "Older", "created_at": 1800000100}"#),
        ]
        let shown = PlacesPreview.pulseCards(cards)
        XCTAssertEqual(shown.map(\.id), [4, 2])
        // Newest first whatever order the feed sends them in.
        XCTAssertEqual(PlacesPreview.pulseCards(cards.reversed()).map(\.id), [4, 2])
        // Nothing open: no cards, so Places shows Pulse as one row.
        XCTAssertTrue(PlacesPreview.pulseCards([cards[1]]).isEmpty)
    }

    func testPlacesShowsPicturesBeforeFiles() throws {
        let picture = try artifact(kind: "image", name: "city.png", at: 100)
        let older = try artifact(kind: "image", name: "forest.png", at: 50)
        let notes = try artifact(kind: "document", name: "notes.txt", at: 300)
        let plan = try artifact(kind: "page", name: "trip.html", at: 200)
        let gone = try artifact(kind: "document", name: "gone.txt", at: 400, exists: false)
        // Newer text files don't push a picture out: pictures first, then
        // the newest files that still open fill the row.
        let shown = PlacesPreview.artifacts(images: [older, picture], all: [notes, picture, gone, plan])
        XCTAssertEqual(shown.map(\.name), ["city.png", "forest.png", "notes.txt", "trip.html"])
        let many = try (0..<6).map { try artifact(kind: "image", name: "p\($0).png", at: TimeInterval($0)) }
        XCTAssertEqual(PlacesPreview.artifacts(images: many, all: [notes]).map(\.name), ["p5.png", "p4.png", "p3.png", "p2.png"])
        XCTAssertTrue(PlacesPreview.artifacts(images: [], all: []).isEmpty)
    }

    func testAnArtifactOpenFromPlacesIsForgottenWhenNotTakenAtOnce() throws {
        let request = ArtifactOpenRequest(item: try artifact(kind: "image", name: "city.png", at: 1))
        XCTAssertTrue(request.isFresh(now: request.at.addingTimeInterval(1)))
        XCTAssertFalse(request.isFresh(now: request.at.addingTimeInterval(10)))
    }

    private func placesFilm(previews: [String: Any], shelf: [[String: Any]], needs: [[String: Any]] = []) -> [String: Any] {
        ["id": "a1b2c3d4e5", "title": "Lighthouse", "view": ["shelf": shelf, "needs": needs], "previews": previews]
    }

    private func pulseCard(_ text: String) throws -> PulseCard {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try XCTUnwrap(PulseCard(json: object))
    }

    private func artifact(kind: String, name: String, at timestamp: TimeInterval, exists: Bool = true) throws -> ArtifactItem {
        try XCTUnwrap(ArtifactItem([
            "kind": kind, "source": "delivered", "name": name, "path": "/files/\(name)", "exists": exists,
            "session_id": "s1", "message_id": 1, "timestamp": timestamp,
        ]))
    }
}
