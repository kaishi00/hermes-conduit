import XCTest
@testable import Conduit

final class LivePagesWidgetTests: XCTestCase {
    private let workspace = WidgetWorkspaceID(dashboardID: UUID(), profile: "default")

    private func make(_ slug: String = "habits", in scope: WidgetWorkspaceID? = nil,
                      title: String = "Habits", version: Int = 1) -> LivePagesWidgetSnapshot.Page {
        .init(workspace: scope ?? workspace, slug: slug, title: title, summary: "One\n  two",
              version: version, updated: Date(timeIntervalSince1970: 80))
    }

    func testPinSurvivesRenameButNeverFollowsTheSameSlugIntoAnotherProfileOrDashboard() {
        let pin = make().id
        let renamed = make(title: "Weekly", version: 3)
        let latest = make("latest")
        let list = LivePagesWidgetSnapshot(workspace: workspace, pages: [latest, renamed])
        XCTAssertEqual(list.selection(pin: pin, limit: 3), [renamed])
        XCTAssertEqual(list.selection(pin: nil, limit: 1), [latest])
        XCTAssertEqual(LivePagesWidgetSnapshot(workspace: workspace, pages: [latest]).selection(pin: pin, limit: 6), [])
        for other in [WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile),
                      WidgetWorkspaceID(dashboardID: workspace.dashboardID, profile: "other")] {
            let elsewhere = LivePagesWidgetSnapshot(workspace: other, pages: [make(in: other)])
            XCTAssertTrue(elsewhere.selection(pin: pin, limit: 1).isEmpty)
        }
    }

    /// Issue 4974: a tap the connection gate holds waits only in the
    /// workspace it was made in, and not past a sign-out it was made before.
    func testAHeldTapWaitsOnlyWhereAndWhileItWasMade() {
        let other = WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile)
        let tap = LivePagesWidgetHost.WaitingTap(workspace: workspace, signedIn: true)
        XCTAssertTrue(tap.stays(workspace: workspace, signInShown: false), "a reconnect opens it")
        XCTAssertFalse(tap.stays(workspace: other, signInShown: false), "another dashboard drops it")
        XCTAssertFalse(tap.stays(workspace: WidgetWorkspaceID(dashboardID: workspace.dashboardID, profile: "other"), signInShown: false),
                       "and so does another profile")
        XCTAssertFalse(tap.stays(workspace: nil, signInShown: false), "as does no dashboard")
        XCTAssertFalse(tap.stays(workspace: workspace, signInShown: true), "a sign-out after it drops it")

        let onSignIn = LivePagesWidgetHost.WaitingTap(workspace: workspace, signedIn: false)
        XCTAssertTrue(onSignIn.stays(workspace: workspace, signInShown: true), "a tap on the sign-in screen waits for it")
        XCTAssertTrue(LivePagesWidgetHost.WaitingTap(workspace: nil, signedIn: false).stays(workspace: other, signInShown: false),
                      "one made before there was a workspace takes the first")
    }

    func testBoundedSingleLineListingAndDuplicates() {
        let page = make(title: String(repeating: "a", count: 140))
        XCTAssertEqual(page.title.count, 120)
        XCTAssertEqual(page.summary, "One two")
        let pages = [page, page] + (1...110).map { make("page-\($0)") }
        let list = LivePagesWidgetSnapshot(workspace: workspace, pages: pages)
        XCTAssertEqual(list.pages.count, 100)
        XCTAssertEqual(list.selection(pin: nil, limit: 2).map(\.slug), ["habits", "page-1"])
    }

    func testTapIsStrictAndContainsNoPageTextOrProfile() {
        let link = LivePagesWidgetLink(page: make())
        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [make()])
        XCTAssertEqual(snapshot.resolve(link, in: workspace), make())
        XCTAssertNil(snapshot.resolve(link, in: nil))
        XCTAssertNil(snapshot.resolve(link, in: WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile)))
        XCTAssertNil(snapshot.resolve(.list, in: workspace))
        let raw = link.url.absoluteString
        XCTAssertFalse(raw.contains("habits"))
        XCTAssertFalse(raw.contains("default"))
        XCTAssertEqual(LivePagesWidgetLink(url: link.url), link)
        XCTAssertEqual(LivePagesWidgetLink(url: LivePagesWidgetLink.list.url), .list)
        for bad in [raw + "?profile=other", raw + "#x", raw + "/", String(raw.dropLast()),
                    raw.replacingOccurrences(of: "widget", with: "user@widget"),
                    "conduit://widget/live-pages/other", "conduit://widget/live-pages/%61ll"] {
            XCTAssertNil(LivePagesWidgetLink(url: URL(string: bad)!))
        }
    }

    func testReplacementClearingAndCorruptData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = LivePagesWidgetSnapshot(workspace: workspace, pages: [make()])
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(first, at: url))
        XCTAssertFalse(try LivePagesWidgetSnapshot.replace(first, at: url))
        XCTAssertEqual(LivePagesWidgetSnapshot.read(from: url), first)
        try Data("invalid".utf8).write(to: url)
        XCTAssertNil(LivePagesWidgetSnapshot.read(from: url))
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(nil, at: url))
        XCTAssertFalse(try LivePagesWidgetSnapshot.replace(nil, at: url))
        XCTAssertNil(LivePagesWidgetSnapshot.read(from: url))
    }
}

extension LivePagesWidgetTests {
    @MainActor
    private func listing(_ ids: String...) -> PagesClient {
        PagesClient(profile: "default") { _, _, _ in
            ["pages": ids.map { ["id": $0, "title": $0] }]
        }
    }

    @MainActor
    func testWidgetKeepsSnapshotWhenOnlyTheOtherStoreAnswers() async {
        let model = PagesListModel()
        let own = PageSource(profile: "default")
        let other = PageSource(profile: "default", dashboardID: UUID())
        let failed = PagesClient(profile: "default") { _, _, _ in
            throw DashboardTicketBridgeError.http(status: 500, detail: "Unavailable")
        }
        let receipt = await model.reloadWithReceipt([own, other]) { $0 == own ? failed : listing("other-page") }
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.rows.map(\.page.id), ["other-page"])
        XCTAssertNil(model.widgetPages(for: "default", after: receipt))
    }

    @MainActor
    func testWidgetAcceptsAuthoritativeEmptyListingAndRejectsAnOldReceipt() async {
        let model = PagesListModel()
        let own = PageSource(profile: "default")
        let old = await model.reloadWithReceipt([own]) { _ in listing("habits") }
        XCTAssertEqual(model.widgetPages(for: "default", after: old)?.map(\.id), ["habits"])
        let empty = await model.reloadWithReceipt([own]) { _ in listing() }
        XCTAssertNil(model.widgetPages(for: "default", after: old))
        XCTAssertEqual(model.widgetPages(for: "default", after: empty)?.map(\.id), [])
    }

    @MainActor
    func testRefreshDoesNotPublishPendingDeleteAndRejectedDeleteRestoresPage() async throws {
        let model = PagesListModel()
        let own = PageSource(profile: "default")
        let original = listing("habits")
        await model.reload([own]) { _ in original }
        let row = try XCTUnwrap(model.rows.first)
        var release: CheckedContinuation<Void, Never>?
        let refusing = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            throw DashboardTicketBridgeError.http(status: 500, detail: "Refused")
        }
        let deletion = Task { await model.delete(row, with: refusing) }
        while release == nil { await Task.yield() }
        let interim = await model.reloadWithReceipt([own]) { _ in original }
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.widgetPages(for: "default", after: interim))
        release?.resume()
        let outcome = await deletion.value
        XCTAssertEqual(outcome, false)
        XCTAssertEqual(model.rows.map(\.page.id), ["habits"])
        XCTAssertEqual(model.widgetPages(for: "default", after: interim)?.map(\.id), ["habits"])
    }

    @MainActor
    func testWidgetReadThatPredatesConfirmedDeleteCannotRestoreThePin() async throws {
        let model = PagesListModel()
        let own = PageSource(profile: "default")
        await model.reload([own]) { _ in listing("habits") }
        let row = try XCTUnwrap(model.rows.first)
        var release: CheckedContinuation<Void, Never>?
        let stale = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["pages": [["id": "habits"]]]
        }
        let reading = Task { await model.reloadWithReceipt([own]) { _ in stale } }
        while release == nil { await Task.yield() }
        let removing = PagesClient(profile: "default") { _, _, _ in ["ok": true] }
        let outcome = await model.delete(row, with: removing)
        XCTAssertEqual(outcome, true)
        release?.resume()
        let receipt = await reading.value
        XCTAssertEqual(model.widgetPages(for: "default", after: receipt)?.map(\.id), [])
    }

    @MainActor
    func testPendingDeleteInAnotherStoreDoesNotBlockWidget() async throws {
        let model = PagesListModel()
        let own = PageSource(profile: "default")
        let other = PageSource(profile: "default", dashboardID: UUID())
        let sameSlug = listing("habits")
        await model.reload([own, other]) { _ in sameSlug }
        let row = try XCTUnwrap(model.rows.first(where: { $0.source == other }))
        var release: CheckedContinuation<Void, Never>?
        let removing = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["ok": true]
        }
        let deletion = Task { await model.delete(row, with: removing) }
        while release == nil { await Task.yield() }
        let receipt = await model.reloadWithReceipt([own, other]) { _ in sameSlug }
        XCTAssertEqual(model.widgetPages(for: "default", after: receipt)?.map(\.id), ["habits"])
        release?.resume()
        _ = await deletion.value
    }
}

extension LivePagesWidgetTests {
    func testDeniedWidgetReadRetriesAndRecoversWithoutChangingTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let page = make()
        let saved = LivePagesWidgetSnapshot(workspace: workspace, pages: [page])
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(saved, at: url))
        let now = Date(timeIntervalSince1970: 42)
        let denied = LivePagesWidgetSnapshot.readResult(from: url) { _ in throw CocoaError(.fileReadNoPermission) }
        XCTAssertNil(denied.snapshot)
        XCTAssertEqual(denied.retryDate(from: now), now.addingTimeInterval(900))
        let posix = LivePagesWidgetSnapshot.readResult(from: url) { _ in throw POSIXError(.EACCES) }
        XCTAssertNotNil(posix.retryDate(from: now))
        let recovered = LivePagesWidgetSnapshot.readResult(from: url)
        XCTAssertEqual(recovered.snapshot?.selection(pin: page.id, limit: 1), [page])
        XCTAssertNil(recovered.retryDate(from: now))
        XCTAssertFalse(try LivePagesWidgetSnapshot.replace(saved, at: url))
    }

    func testMissingInvalidAndEmptyWidgetSnapshotsDoNotRetry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date()
        XCTAssertNil(LivePagesWidgetSnapshot.readResult(from: url).retryDate(from: now))
        try Data("bad JSON".utf8).write(to: url)
        XCTAssertNil(LivePagesWidgetSnapshot.readResult(from: url).retryDate(from: now))
        let empty = LivePagesWidgetSnapshot(workspace: workspace, pages: [])
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(empty, at: url))
        let read = LivePagesWidgetSnapshot.readResult(from: url)
        XCTAssertEqual(read.snapshot, empty)
        XCTAssertNil(read.retryDate(from: now))
    }

    func testListHeaderAlwaysBrowsesIndependentOfPageCount() {
        let first = make()
        let second = make("second")
        for family in ["medium", "large"] {
            let list = LivePagesWidgetPresentation(small: false, list: true, pin: nil)
            XCTAssertTrue(list.showsList, family)
            for pages in [[], [first], [first, second]] {
                XCTAssertEqual(list.destination(for: pages), .list, family)
            }
            XCTAssertNotEqual(list.destination(for: [first]), LivePagesWidgetLink(page: first))
        }
    }

    func testFeaturedWidgetsAndPinsOpenThePageInsteadOfTheList() {
        let page = make()
        for featured in [LivePagesWidgetPresentation(small: true, list: true, pin: nil),
                         LivePagesWidgetPresentation(small: false, list: false, pin: nil),
                         LivePagesWidgetPresentation(small: false, list: true, pin: page.id)] {
            XCTAssertFalse(featured.showsList)
            XCTAssertEqual(featured.destination(for: [page]), LivePagesWidgetLink(page: page))
            XCTAssertEqual(featured.destination(for: []), .list)
        }
    }
}

extension LivePagesWidgetTests {
    func testDecodedWidgetSnapshotPreservesExistingPinsOnRoundTrip() throws {
        let page = make()
        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [page])
        let decoded = try JSONDecoder().decode(LivePagesWidgetSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.selection(pin: page.id, limit: 1), [page])
    }

    func testDecodedWidgetSnapshotRebuildsIdentityAndBoundsStoredRows() throws {
        let page = make()
        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [page])
        let encoded = try JSONEncoder().encode(snapshot)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let rows = try XCTUnwrap(raw["pages"] as? [[String: Any]])
        var first = try XCTUnwrap(rows.first)
        first["id"] = "bad id/?"
        first["title"] = String(repeating: "x", count: 300)
        first["summary"] = "one\n two " + String(repeating: "y", count: 600)
        var duplicate = first
        duplicate["id"] = String(repeating: "f", count: 64)
        var invalid = first
        invalid["slug"] = "../not-a-page"
        raw["pages"] = [invalid, first, duplicate] + (1...115).map { index in
            var entry = first
            entry["slug"] = "page-\(index)"
            return entry
        }

        let decoded = try JSONDecoder().decode(LivePagesWidgetSnapshot.self,
                                                from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded.pages.count, 100)
        XCTAssertEqual(Set(decoded.pages.map(\.id)).count, 100)
        let canonical = try XCTUnwrap(decoded.pages.first)
        XCTAssertEqual(canonical.id, page.id)
        XCTAssertEqual(canonical.slug, page.slug)
        XCTAssertEqual(canonical.title.count, 120)
        XCTAssertEqual(canonical.summary.count, 280)
        XCTAssertTrue(canonical.summary.hasPrefix("one two "))
        let link = LivePagesWidgetLink(page: canonical)
        XCTAssertEqual(LivePagesWidgetLink(url: link.url), link)
    }
}

extension LivePagesWidgetTests {
    func testOverlappingReadsAndConfirmedRemoval() {
        var reads = LivePagesWidgetReads()
        let host = reads.begin()
        let pull = reads.begin()
        XCTAssertTrue(reads.accept(host, for: workspace))
        XCTAssertTrue(reads.accept(pull, for: workspace))
        let slow = reads.begin()
        let fast = reads.begin()
        XCTAssertTrue(reads.accept(fast, for: workspace))
        XCTAssertFalse(reads.accept(slow, for: workspace))
        let stale = reads.begin()
        reads.invalidate(workspace)
        XCTAssertFalse(reads.accept(stale, for: workspace))
        let other = WidgetWorkspaceID(dashboardID: workspace.dashboardID, profile: "second")
        XCTAssertTrue(reads.accept(stale, for: other))
        let fresh = reads.begin()
        XCTAssertTrue(reads.accept(fresh, for: workspace))
    }

    func testAReadWhoseWriteFailedLeavesAnOverlappingReadFreeToPublish() {
        var reads = LivePagesWidgetReads()
        let older = reads.begin()
        let newer = reads.begin()
        // The newer read was admitted, but its snapshot write failed, so it was never accepted.
        XCTAssertTrue(reads.admits(newer, for: workspace))
        XCTAssertTrue(reads.admits(older, for: workspace))
        XCTAssertTrue(reads.accept(older, for: workspace))
        XCTAssertTrue(reads.accept(newer, for: workspace))
        XCTAssertFalse(reads.admits(older, for: workspace))
    }

    func testDeletionUsesOriginalWorkspaceEvenAfterProfileSwitch() {
        let kept = LivePagesWidgetSnapshot(workspace: workspace, pages: [make(), make("other")])
        XCTAssertNil(kept.removing("habits", from: .init(dashboardID: workspace.dashboardID, profile: "second")))
        XCTAssertNil(kept.removing("habits", from: .init(dashboardID: UUID(), profile: workspace.profile)))
        XCTAssertEqual(kept.removing("habits", from: workspace)?.pages.map(\.slug), ["other"])
    }
}
