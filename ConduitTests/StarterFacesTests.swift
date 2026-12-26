import XCTest
import SwiftUI
@testable import Conduit

/// Starter faces (StarterFaces). An extension rather than its own class:
/// the hosted CI planner balances shards per class.
extension BotModeTests {
    private func starterRoster(_ rows: [[String: AnyCodable]]) throws -> [BotProfile] {
        try XCTUnwrap(BotRosterDecoder.decode(.object(["profiles": .array(rows.map(AnyCodable.object))]))).bots
    }

    private func starterRow(_ name: String, created: Double? = nil, face: Int? = nil, isDefault: Bool = false) -> [String: AnyCodable] {
        var meta: [String: AnyCodable] = [:]
        if let created { meta["created"] = .number(created) }
        if let face { meta["face"] = .number(Double(face)) }
        return [
            "name": .string(name),
            "is_default": .bool(isDefault),
            "ui_meta": .object(["hermes-bots": .object(meta)])
        ]
    }

    /// The main bot gets the first face, the rest the next free ones in the
    /// order they were made, whatever order the roster lists them in.
    func testStarterFacesGoToTheMainBotFirstThenByWhenEachWasMade() throws {
        let bots = try starterRoster([
            starterRow("scout", created: 3_000),
            starterRow("atlas", created: 2_000),
            starterRow("default", isDefault: true),
            starterRow("undated")
        ])
        let faces = Dictionary(uniqueKeysWithValues: bots.map { ($0.name, $0.starterFace) })
        XCTAssertEqual(faces["default"], 0)
        XCTAssertEqual(faces["atlas"], 1)
        XCTAssertEqual(faces["scout"], 2)
        XCTAssertEqual(faces["undated"], 3, "a bot with no date comes after the dated ones")
    }

    /// A face held in ui_meta is kept, even when another bot holds it too,
    /// and the others skip it.
    func testAStoredStarterFaceIsKeptAndSkippedByTheOthers() throws {
        let bots = try starterRoster([
            starterRow("default", isDefault: true),
            starterRow("atlas", created: 1, face: 0),
            starterRow("scout", created: 2, face: 0),
            starterRow("juno", created: 3)
        ])
        let faces = Dictionary(uniqueKeysWithValues: bots.map { ($0.name, $0.starterFace) })
        XCTAssertEqual(faces["atlas"], 0)
        XCTAssertEqual(faces["scout"], 0, "a picked face is kept even if another bot has it")
        XCTAssertEqual(faces["default"], 1)
        XCTAssertEqual(faces["juno"], 2)
        XCTAssertEqual(StarterFaces.nextFree(after: bots), 3)
    }

    /// A bot's color is the one Hermes keeps, else its face's; past the
    /// twelve, faces keep coming.
    func testABotWithoutAColorTakesItsStarterFacesColor() throws {
        var bots = try starterRoster([starterRow("default", isDefault: true)])
        XCTAssertEqual(bots[0].shownColor, StarterFaces.set[0].hex)
        bots = try starterRoster([[
            "name": .string("atlas"),
            "ui_meta": .object(["hermes-bots": .object(["color": .string("hsl(30 68% 58%)")])])
        ]])
        XCTAssertEqual(bots[0].shownColor, "hsl(30 68% 58%)")
        XCTAssertEqual(StarterFaces.set.count, 12)
        XCTAssertEqual(Set(StarterFaces.set.map(\.hex)).count, 12, "no two starter faces share a color")
        XCTAssertNotEqual(StarterFaces.face(12), StarterFaces.face(13))
    }

    /// The kept copy carries each bot's face, so a kept row wears the same
    /// one before Hermes answers.
    func testTheKeptRosterCarriesEachBotsStarterFace() throws {
        let bots = try starterRoster([starterRow("default", isDefault: true), starterRow("atlas", created: 1)])
        let data = try JSONEncoder().encode(KeptBotRoster(bots: bots, desktopGroups: []))
        let kept = try JSONDecoder().decode(KeptBotRoster.self, from: data)
        XCTAssertEqual(kept.bots.map(\.starterFace), [0, 1])
        XCTAssertEqual(StarterFaces.assign(kept.bots).map(\.starterFace), [0, 1])
    }

    /// ProfileAvatarView's look: the dashboard on screen's or another
    /// combined dashboard's, by exact name, else by the one name that
    /// differs only in case. Two such names, or a dashboard not read here,
    /// give none.
    func testTheFaceDirectoryLooksUpEachDashboardsBotsByName() throws {
        let directory = BotFaceDirectory()
        let here = try starterRoster([starterRow("default", isDefault: true), starterRow("Atlas", created: 1)])
        directory.update(here)
        XCTAssertEqual(directory.look(for: "default")?.face, StarterFaces.face(0))
        XCTAssertEqual(directory.look(for: "atlas")?.face, StarterFaces.face(1), "one case variant folds")

        let twins = try starterRoster([starterRow("atlas", created: 1), starterRow("Atlas", created: 2)])
        directory.update(twins)
        XCTAssertEqual(directory.look(for: "Atlas")?.face, StarterFaces.face(1), "an exact name wins")
        XCTAssertNil(directory.look(for: "ATLAS"), "two case variants give none")

        let far = UUID()
        let there = try starterRoster([starterRow("default", face: 5, isDefault: true)])
        directory.updateOthers([far: there])
        XCTAssertEqual(directory.look(for: "default", on: far)?.face, StarterFaces.face(5))
        XCTAssertEqual(directory.look(for: "default", on: far)?.color, StarterFaces.face(5).hex)
        XCTAssertNil(directory.look(for: "default", on: UUID()), "a dashboard not read here has none")

        directory.updateOthers([:])
        XCTAssertNil(directory.look(for: "default", on: far), "a dashboard that left the group is dropped")
    }

    /// Tips take turns (TipQueue): the Bots Home gestures' tip before the
    /// avatar shape's, the next once the first is gone, and none while a
    /// banner lies over the main screen (Eric, 2026-12-05: the shape's tip
    /// never showed under the plugin update notice).
    func testTipsTakeTurnsAndWaitForBanners() {
        let gestures = BotsHomeGesturesTip().id
        let shape = AvatarShapeTip().id
        XCTAssertEqual(TipQueue.order, [HelperModelTip.id, WorkstreamsGuide.id, gestures, shape])
        XCTAssertEqual(TipQueue.turn(ready: [shape, HelperModelTip.id]), HelperModelTip.id)
        XCTAssertEqual(TipQueue.turn(ready: [shape, gestures]), gestures)
        XCTAssertEqual(TipQueue.turn(ready: [shape]), shape)
        XCTAssertNil(TipQueue.turn(ready: []))
        XCTAssertEqual(TipQueue.turn(ready: ["SomeNewTip"]), "SomeNewTip")
        // A place is ready only while TipKit would show its tip, its tab is
        // shown, nothing is pushed over it and nothing covers its window.
        XCTAssertTrue(TipQueue.placeReady(shouldDisplay: true, tabActive: true, rootCovered: false, screenCovered: false))
        XCTAssertFalse(TipQueue.placeReady(shouldDisplay: false, tabActive: true, rootCovered: false, screenCovered: false))
        XCTAssertFalse(TipQueue.placeReady(shouldDisplay: true, tabActive: false, rootCovered: false, screenCovered: false), "a hidden tab")
        XCTAssertFalse(TipQueue.placeReady(shouldDisplay: true, tabActive: true, rootCovered: true, screenCovered: false), "a screen pushed over it")
        XCTAssertFalse(TipQueue.placeReady(shouldDisplay: true, tabActive: true, rootCovered: false, screenCovered: true), "a banner or a call")
        // A bot's Work panel: its open list shown, and no banner over it.
        func panel(list: Bool = true, tab: Bool = true, beside: Bool = true, covered: Bool = false) -> Bool {
            TipQueue.panelReady(openListShown: list, tabActive: tab, besideChat: beside, screenCovered: covered)
        }
        XCTAssertTrue(panel())
        XCTAssertFalse(panel(list: false), "Resolved or Coordination in its place")
        XCTAssertFalse(panel(tab: false), "a hidden tab")
        XCTAssertFalse(panel(covered: true), "a banner over the panel beside a chat")
        XCTAssertTrue(panel(beside: false, covered: true), "the Bot Overview's sheet lies above it")
    }

    /// A place counts toward its tip's turn only while it says it's ready
    /// (TipKit would show it and its tab is the one shown): two places
    /// for one tip each count, and a place leaving gives the turn on.
    @MainActor
    func testATipsTurnFollowsItsShownPlaces() {
        let queue = TipQueue()
        let gestures = BotsHomeGesturesTip().id
        let shape = AvatarShapeTip().id
        queue.setReady(shape, true)
        XCTAssertTrue(queue.shows(shape))
        queue.setReady(gestures, true)
        queue.setReady(gestures, true)
        XCTAssertTrue(queue.shows(gestures))
        XCTAssertFalse(queue.shows(shape))
        queue.setReady(gestures, false)
        XCTAssertTrue(queue.shows(gestures), "another place still holds it")
        queue.setReady(gestures, false)
        XCTAssertTrue(queue.shows(shape))
    }

    /// Settings > Appearance > Avatar shape: the squircle until a pick, a
    /// pick kept across launches, and the Sessions bar's pill concentric
    /// with the picture in each shape (a capsule round the circle).
    func testTheAvatarShapeIsKeptAndThePillFollowsIt() throws {
        let suite = "BotFaceStyleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let setting = BotFaceStyleSetting(defaults: defaults)
        XCTAssertEqual(setting.style, .squircle, "the squircle before a pick")
        setting.style = .circle
        XCTAssertEqual(BotFaceStyleSetting(defaults: defaults).style, .circle, "a pick is kept")

        XCTAssertEqual(BotFaceStyle.circle.concentricRadius(side: 34, padding: 3), 20, "a capsule round a 34 pt circle")
        XCTAssertEqual(BotFaceStyle.squircle.concentricRadius(side: 34, padding: 3), 34 * 0.2857 + 3, accuracy: 0.001)

        let rect = CGRect(x: 0, y: 0, width: 40, height: 40)
        let corner = CGPoint(x: 2, y: 2)
        XCTAssertFalse(BotFaceShape(style: .circle).path(in: rect).contains(corner))
        XCTAssertTrue(BotFaceShape(style: .squircle).path(in: rect).contains(CGPoint(x: 5, y: 5)))
        // A ring 4 pt outside a 44 pt face stays 4 pt away all round: the
        // frame grows by the inset, and so does the corner, not by the ratio.
        let face = CGRect(x: 0, y: 0, width: 44, height: 44)
        XCTAssertEqual(BotFaceShape(style: .squircle).inset(by: -4).path(in: face).boundingRect.width, 52, accuracy: 0.01)
        let ringRect = face.insetBy(dx: -4, dy: -4)
        XCTAssertEqual(
            BotFaceShape(style: .squircle).inset(by: -4).path(in: face),
            RoundedRectangle(cornerRadius: BotFaceStyle.squircle.concentricRadius(side: 44, padding: 4), style: .continuous).path(in: ringRect),
            "the ring's corner is the face's plus the 4 pt"
        )
        // A ring padded 4 pt out from a 44 pt face, as Edit Bot and Bots
        // Home draw them, has the same corner.
        XCTAssertEqual(
            BotFaceShape(style: .squircle, ringGap: 4).path(in: ringRect.offsetBy(dx: 4, dy: 4)),
            RoundedRectangle(cornerRadius: BotFaceStyle.squircle.concentricRadius(side: 44, padding: 4), style: .continuous).path(in: ringRect.offsetBy(dx: 4, dy: 4))
        )
        // strokeBorder's inset: the inner edge is the face's corner less the inset.
        XCTAssertEqual(
            BotFaceShape(style: .squircle).inset(by: 1).path(in: face),
            RoundedRectangle(cornerRadius: BotFaceStyle.squircle.cornerRadius(side: 44) - 1, style: .continuous).path(in: face.insetBy(dx: 1, dy: 1))
        )
    }
}
