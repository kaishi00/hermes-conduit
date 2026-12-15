import XCTest
import UIKit
@testable import Conduit

/// Hermes' pets on the phone (BotPets): the pose a bot's activity picks, the
/// sheet row each pose plays (an older sheet without `waiting` plays idle),
/// `pet.info`'s answer read into a sheet, and the gallery's order.
@MainActor
final class BotPetsTests: XCTestCase {
    private func sheetImage(width: Int = 8 * 4, height: Int = 9 * 4) throws -> CGImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height),
                                               format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        return try XCTUnwrap(renderer.image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }.cgImage)
    }

    func testPoseOrder() {
        XCTAssertEqual(PetPose.of(needsYou: true, running: true, failed: true), .failed)
        XCTAssertEqual(PetPose.of(needsYou: true, running: true), .waiting)
        XCTAssertEqual(PetPose.of(needsYou: false, running: true, thinking: true), .review)
        XCTAssertEqual(PetPose.of(needsYou: false, running: true), .run)
        XCTAssertEqual(PetPose.of(needsYou: false, running: false), .idle)
    }

    func testBotsHomeStatusesTakeTheWorkingLinesPoses() {
        XCTAssertEqual(PetPose(BotPortraitStatus.needsYou(2)), .waiting)
        XCTAssertEqual(PetPose(BotPortraitStatus.waitingOn("Furina")), .waiting)
        XCTAssertEqual(PetPose(BotPortraitStatus.helping("Furina")), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.working(1)), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.agents(1)), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.inRooms(["Lab"])), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.replying()), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.replying(BotLiveStep(phase: .tool, tool: .terminal, since: 0))), .run)
        XCTAssertEqual(PetPose(BotPortraitStatus.replying(BotLiveStep(phase: .thinking, tool: nil, since: 0))), .review)
        XCTAssertEqual(PetPose(BotPortraitStatus.replying(BotLiveStep(phase: .approval, tool: nil, since: 0))), .waiting)
        XCTAssertEqual(PetPose(BotPortraitStatus.replying(BotLiveStep(phase: .input, tool: nil, since: 0))), .waiting)
        XCTAssertEqual(PetPose(BotPortraitStatus.idle), .idle)
    }

    func testRowsFollowTheSheetAndFallBackToIdle() throws {
        let full = PetSheet(slug: "ember", displayName: "Ember", revision: "1", image: try sheetImage(),
                            frameWidth: 4, frameHeight: 4, rows: [], framesPerState: 6,
                            framesByState: ["waiting": 4], loopSeconds: 1.1)
        XCTAssertEqual(full.row(for: .idle).row, 0)
        XCTAssertEqual(full.row(for: .run).row, 7)
        XCTAssertEqual(full.row(for: .review).row, 8)
        XCTAssertEqual(full.row(for: .waiting).row, 6)
        XCTAssertEqual(full.row(for: .waiting).frames, 4)
        XCTAssertEqual(full.row(for: .wave).row, 3)

        let older = PetSheet(slug: "old", displayName: "Old", revision: "1", image: try sheetImage(),
                             frameWidth: 4, frameHeight: 4,
                             rows: ["idle", "running-right", "running-left", "waving", "jumping", "failed", "running", "review"],
                             framesPerState: 6, framesByState: [:], loopSeconds: 1.1)
        XCTAssertEqual(older.row(for: .waiting).row, 0, "no waiting row: idle plays")
        XCTAssertEqual(older.row(for: .run).row, 6)
        XCTAssertNotNil(older.cell(row: 6, column: 5))
    }

    func testInfoAnswerReadsIntoASheet() throws {
        let png = try XCTUnwrap(UIImage(cgImage: try sheetImage()).pngData())
        let answer: [String: AnyCodable] = [
            "enabled": .bool(true), "slug": .string("ember"), "displayName": .string("Ember"),
            "spritesheetBase64": .string(png.base64EncodedString()), "spritesheetRevision": .string("abc"),
            "frameW": .number(4), "frameH": .number(4), "loopMs": .number(900),
            "framesByState": .object(["idle": .number(3)]),
        ]
        let sheet = try XCTUnwrap(PetSheet.from(answer))
        XCTAssertEqual(sheet.revision, "abc")
        XCTAssertEqual(sheet.row(for: .idle).frames, 3)
        XCTAssertEqual(sheet.loopSeconds, 0.9, accuracy: 0.001)
        XCTAssertNil(PetSheet.from(["enabled": .bool(false)]), "no pet, no sheet")
    }

    func testGalleryPutsTheBotsOwnAndInstalledFirst() {
        let gallery = PetGallery([
            "enabled": .bool(true), "active": .string("moth"),
            "pets": .array([
                .object(["slug": .string("zebra"), "displayName": .string("Zebra")]),
                .object(["slug": .string("ant"), "displayName": .string("Ant"), "curated": .bool(true)]),
                .object(["slug": .string("cat"), "displayName": .string("Cat"), "installed": .bool(true)]),
                .object(["slug": .string("moth"), "displayName": .string("Moth"), "installed": .bool(true)]),
            ]),
        ])
        XCTAssertEqual(gallery.ranked("").map(\.slug), ["moth", "cat", "ant", "zebra"])
        XCTAssertEqual(gallery.ranked("ZE").map(\.slug), ["zebra"])
        XCTAssertEqual(gallery.ranked("", cap: 2).count, 2)
    }

    func testKeysSeparateDashboardsAndIgnoreCase() {
        XCTAssertEqual(BotPets.key(dashboard: "a", profile: "Furina"), BotPets.key(dashboard: "a", profile: "furina"))
        XCTAssertNotEqual(BotPets.key(dashboard: "a", profile: "furina"), BotPets.key(dashboard: "b", profile: "furina"))
        XCTAssertEqual(BotPets.key(dashboard: "a", profile: " "), BotPets.key(dashboard: "a", profile: "default"))
    }
}
