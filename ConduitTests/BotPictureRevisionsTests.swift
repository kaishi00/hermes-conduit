//
//  BotPictureRevisionsTests.swift
//  Conduit
//
//  A bot's picture changed on the Hermes host showed only after a pull or
//  the profile picker's 10 minutes (desktop issue 2086). The plugin gives
//  each picture file a revision, and a picture is read again only when its
//  revision moves.
//

import XCTest
@testable import Conduit

@MainActor
final class BotPictureRevisionsTests: XCTestCase {
    func testOnlyAMovedRevisionReadsAPictureAgain() {
        let first = BotPictureRevisions.moves(seen: [:], answer: ["revisions": ["furina": "webp:1:10", "nahida": NSNull()]])
        // First sight moves nothing: the picture read this run is the one it names.
        XCTAssertEqual(first.moved, [])
        XCTAssertFalse(first.cameOrWent)
        XCTAssertEqual(first.revisions, ["furina": "webp:1:10", "nahida": ""])

        let same = BotPictureRevisions.moves(seen: first.revisions, answer: ["revisions": ["furina": "webp:1:10"]])
        XCTAssertEqual(same.moved, [])
        XCTAssertEqual(same.revisions, first.revisions)

        let swapped = BotPictureRevisions.moves(seen: first.revisions, answer: ["revisions": ["furina": "webp:2:12", "nahida": NSNull()]])
        XCTAssertEqual(swapped.moved, ["furina"])
        XCTAssertFalse(swapped.cameOrWent)
    }

    func testAPictureThatComesOrGoesReadsTheRosterAgain() {
        let added = BotPictureRevisions.moves(seen: ["nahida": ""], answer: ["revisions": ["nahida": "png:3:5"]])
        XCTAssertEqual(added.moved, ["nahida"])
        XCTAssertTrue(added.cameOrWent)
        let removed = BotPictureRevisions.moves(seen: ["nahida": "png:3:5"], answer: ["revisions": ["nahida": NSNull()]])
        XCTAssertTrue(removed.cameOrWent)
    }

    func testAnAnswerWithoutRevisionsChangesNothing() {
        let kept = BotPictureRevisions.moves(seen: ["furina": "webp:1:10"], answer: ["detail": "Not Found"])
        XCTAssertEqual(kept, .init(revisions: ["furina": "webp:1:10"], moved: [], cameOrWent: false))
    }

    func testTheRouteNamesEveryBot() {
        XCTAssertEqual(BotPictureRevisions.route(names: ["furina", "nahida"]),
                       "/api/plugins/conduit_push/profiles/avatars?names=furina%2Cnahida")
        XCTAssertNil(BotPictureRevisions.route(names: []))
    }
}
