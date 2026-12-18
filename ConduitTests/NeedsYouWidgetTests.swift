import XCTest
@testable import Conduit

final class NeedsYouWidgetTests: XCTestCase {
    func testWorkspaceResetRemovesPreviousCountsAndNoOtherWidgetData() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let neighbor = dir.appendingPathComponent("another-widget.json")
        try Data([1]).write(to: neighbor)
        let store = NeedsYouWidgetStore(directory: dir)
        let now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        XCTAssertTrue(try store.publish(count(2, now)))
        XCTAssertEqual(store.read(at: now)?.approvals, 2)
        XCTAssertTrue(try store.clear())
        XCTAssertNil(store.read(at: now))
        XCTAssertFalse(try store.clear())
        XCTAssertEqual(try Data(contentsOf: neighbor), Data([1]))
        XCTAssertTrue(try store.publish(count(0, now)))
        XCTAssertEqual(store.read(at: now)?.total, 0)
    }

    func testStaleAndFutureValuesAreNotPresentedAsZero() {
        let now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let snapshot = count(0, now)
        XCTAssertTrue(snapshot.isFresh(at: now))
        XCTAssertTrue(snapshot.isFresh(at: snapshot.expiresAt.addingTimeInterval(-1)))
        XCTAssertFalse(snapshot.isFresh(at: snapshot.expiresAt))
        XCTAssertFalse(snapshot.isFresh(at: now.addingTimeInterval(-1)))
    }

    func testRepublishesAfterChangeOrRefreshThresholdAndBoundsCounts() {
        let now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let previous = count(2, now)
        XCTAssertFalse(count(2, now.addingTimeInterval(1)).shouldReplace(previous))
        XCTAssertTrue(count(3, now.addingTimeInterval(1)).shouldReplace(previous))
        XCTAssertTrue(count(2, now.addingTimeInterval(NeedsYouWidgetSnapshot.refreshThreshold)).shouldReplace(previous))
        XCTAssertEqual(count(Int.max, now).approvals, NeedsYouWidgetSnapshot.limit)
        XCTAssertEqual(count(Int.min, now).approvals, 0)
    }

    func testDeepLinkCanOnlyOpenTheInAppNeedsYouList() {
        XCTAssertTrue(NeedsYouWidgetSnapshot.isOpenURL(NeedsYouWidgetSnapshot.openURL))
        for unsafe in [
            "conduit://widget/needs-you?approve=1",
            "conduit://widget/needs-you#confirm",
            "conduit://widget/needs-you/abc",
            "conduit://widget:90/needs-you",
            "conduit://user@widget/needs-you",
            "conduit://widget/needs%2Dyou",
            "https://widget/needs-you",
        ] {
            XCTAssertFalse(NeedsYouWidgetSnapshot.isOpenURL(URL(string: unsafe)!), unsafe)
        }
    }

    func testMalformedSnapshotIsUnavailable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("needs-you-v1.json")
        let now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        for json in [
            "{\"approvals\":0,\"questions\":0,\"workstreams\":100,\"fetchedAt\":2000000}",
            "{\"approvals\":-1,\"questions\":0,\"workstreams\":0,\"fetchedAt\":2000000}",
            "{\"approvals\":0,\"questions\":0,\"workstreams\":0}",
        ] {
            try Data(json.utf8).write(to: file)
            XCTAssertNil(NeedsYouWidgetStore(directory: dir).read(at: now))
        }
    }

    private func count(_ approvals: Int, _ date: Date) -> NeedsYouWidgetSnapshot {
        NeedsYouWidgetSnapshot(approvals: approvals, questions: 0, workstreams: 0, fetchedAt: date)
    }
}
