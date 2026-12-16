import Combine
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

    func testAFarDashboardsBotIsReadOnItsOwnDashboard() throws {
        let pets = BotPets()
        let onScreen = UUID()
        let far = UUID()
        let screenClient = HermesClient(connection: HermesConnection(baseUrl: "https://screen.example", ticket: "t"), profile: "default")
        let farClient = HermesClient(connection: HermesConnection(baseUrl: "https://far.example", ticket: "t"), profile: "default")
        pets.current = { (screenClient, onScreen.uuidString) }
        var asked: [UUID] = []
        pets.farClient = { asked.append($0); return $0 == far ? farClient : nil }
        XCTAssertTrue(pets.place(nil).client === screenClient)
        XCTAssertTrue(pets.place(onScreen).client === screenClient)
        XCTAssertEqual(pets.place(onScreen).dashboard, onScreen.uuidString)
        XCTAssertEqual(asked, [], "the dashboard on screen reads on its own client")
        XCTAssertTrue(pets.place(far).client === farClient)
        XCTAssertEqual(pets.place(far).dashboard, far.uuidString)
        XCTAssertEqual(asked, [far, far])
        // The same profile's pet on each dashboard is its own.
        let image = try sheetImage()
        let screenSheet = PetSheet.from(["enabled": .bool(true), "slug": .string("ember"), "spritesheetRevision": .string("1"),
                                         "frameW": .number(4), "frameH": .number(4)], image: image)
        let farSheet = PetSheet.from(["enabled": .bool(true), "slug": .string("moss"), "spritesheetRevision": .string("2"),
                                      "frameW": .number(4), "frameH": .number(4)], image: image)
        pets.holdForTesting(screenSheet, profile: "furina", dashboard: onScreen.uuidString)
        pets.holdForTesting(farSheet, profile: "furina", dashboard: far.uuidString)
        XCTAssertEqual(pets.pet(for: "furina")?.slug, "ember")
        XCTAssertEqual(pets.pet(for: "Furina", on: onScreen)?.slug, "ember")
        XCTAssertEqual(pets.pet(for: "furina", on: far)?.slug, "moss")
        XCTAssertNil(pets.pet(for: "furina", on: UUID()), "an unread dashboard's bot has none yet")
    }

    func testAFarChatsWorkingLineReadsItsBotsPetOnItsOwnDashboard() {
        let far = UUID()
        XCTAssertEqual(ChatRowState.petDashboard(inScope: false, chatDashboard: far), far)
        XCTAssertNil(ChatRowState.petDashboard(inScope: true, chatDashboard: far), "a chat in scope reads on the dashboard on screen")
    }

    func testAFarBotsLineIsReadOnItsOwnDashboardOnly() {
        let screen = (connected: true, serves: true, bridge: Optional("screen"))
        XCTAssertEqual(BotPets.saidSource(onScreen: true, screen: screen, far: nil), "screen")
        XCTAssertEqual(BotPets.saidSource(onScreen: false, screen: screen, far: (true, true, "far")), "far")
        XCTAssertNil(BotPets.saidSource(onScreen: false, screen: screen, far: nil), "a dropped far dashboard never reads the screen's")
        XCTAssertNil(BotPets.saidSource(onScreen: false, screen: screen, far: (false, true, "far")), "nor one that's down")
        XCTAssertNil(BotPets.saidSource(onScreen: false, screen: screen, far: (true, false, "far")), "nor an older plugin")
    }

    func testASaidLineLastsAsAskedFromWhenItWasRead() throws {
        let seen = Date(timeIntervalSince1970: 1_000)
        let line = try XCTUnwrap(PetSaidLine(["said": ["id": "a", "text": " On it ", "tone": "wait", "at": 5_000, "until": 5_020]], seen: seen))
        XCTAssertEqual(line.text, "On it")
        XCTAssertEqual(line.tone, .wait)
        XCTAssertEqual(line.until, seen.addingTimeInterval(20))
        // A line kept longer than a line can be is cut to two minutes; an odd tone is none.
        let long = try XCTUnwrap(PetSaidLine(["said": ["id": "b", "text": "Hi", "tone": "loud", "at": 0, "until": 1_000]], seen: seen))
        XCTAssertEqual(long.until, seen.addingTimeInterval(120))
        XCTAssertNil(long.tone)
        XCTAssertNil(PetSaidLine(["said": NSNull()], seen: seen))
        XCTAssertNil(PetSaidLine(["said": ["id": "c", "text": "  ", "at": 0, "until": 10]], seen: seen))
        XCTAssertNil(PetSaidLine(["said": ["id": "c", "text": "x", "at": 10, "until": 10]], seen: seen))
    }

    func testTheWorkingLineFollowsWhatTheBotSays() async {
        let pets = BotPets()
        pets.current = { (nil, "d") }
        pets.saidPace = 0.01
        final class Answers { var left: [PetSaidRead] = [] }
        let answers = Answers()
        answers.left = [.read(["said": ["id": "a", "text": "Halfway there", "at": 0, "until": 60]]), .failed, .none]
        let done = expectation(description: "read three times")
        pets.readSaid = { _, _ in
            guard !answers.left.isEmpty else { return .none }
            let next = answers.left.removeFirst()
            if answers.left.isEmpty { done.fulfill() }
            return next
        }
        let follow = Task { await pets.followSaid("Furina") }
        // The line shows after the first read, stays through a failed one, and goes once there's none.
        var shown: [String?] = []
        let watch = pets.$said.sink { said in shown.append(said.values.first?.text) }
        await fulfillment(of: [done], timeout: 5)
        try? await Task.sleep(for: .milliseconds(50))
        follow.cancel()
        watch.cancel()
        XCTAssertEqual(shown.compactMap { $0 }, ["Halfway there"])
        XCTAssertNil(pets.said(for: "furina"))
    }

    func testAHatchedPetIsDeletedAndAPetdexOneOnlyUninstalled() {
        let gallery = PetGallery([
            "enabled": .bool(true), "active": .string("mine"),
            "pets": .array([
                .object(["slug": .string("mine"), "displayName": .string("Mine"), "installed": .bool(true), "generated": .bool(true)]),
                .object(["slug": .string("dex"), "displayName": .string("Dex"), "installed": .bool(true)]),
            ]),
        ])
        XCTAssertEqual(gallery.pets.map(\.generated), [true, false])
        let withoutMine = gallery.without("mine")
        XCTAssertEqual(withoutMine.pets.map(\.slug), ["dex"])
        XCTAssertFalse(withoutMine.enabled)
        XCTAssertEqual(withoutMine.active, "")
        let withoutDex = gallery.without("dex")
        XCTAssertEqual(withoutDex.pets.map(\.installed), [true, false])
        XCTAssertEqual(withoutDex.active, "mine")
    }

    func testANewPetIsNamedFromItsDescription() {
        XCTAssertEqual(PetHatchName.from("a cute sleepy red panda in a scarf"), "Sleepy Red Panda")
        XCTAssertEqual(PetHatchName.from("the of"), "The Of")
        XCTAssertEqual(PetHatchName.from("🐉!!"), AppLocalization.string("Pet", table: .bots))
    }

    func testAPetActsTheCall() {
        XCTAssertEqual(PetPose(call: .listening), .waiting)
        XCTAssertEqual(PetPose(call: .speaking), .wave)
        XCTAssertEqual(PetPose(call: .connecting), .run)
        XCTAssertEqual(PetPose(call: .failed), .failed)
        XCTAssertEqual(PetPose(call: .muted), .idle)
        XCTAssertEqual(PetPose(call: .ending), .idle)
    }

    func testADraftLookReadsFromItsDataURI() throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.pngData())
        let look = PetDraftLook.from(.object(["index": .number(2), "dataUri": .string("data:image/png;base64," + png.base64EncodedString())]))
        XCTAssertEqual(look?.index, 2)
        XCTAssertNil(PetDraftLook.from(.object(["index": .number(1), "dataUri": .string("nope")])))
    }
}

