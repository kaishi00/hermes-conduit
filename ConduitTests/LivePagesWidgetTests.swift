import CryptoKit
import UIKit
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

    func testTapIsStrictAndContainsNoPageTextOrProfile() throws {
        let link = LivePagesWidgetLink(page: make())
        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [make()])
        XCTAssertEqual(snapshot.resolve(link, in: workspace, host: 0), make())
        XCTAssertNil(snapshot.resolve(link, in: nil, host: 0))
        XCTAssertNil(snapshot.resolve(link, in: WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile), host: 0))
        XCTAssertNil(snapshot.resolve(.list, in: workspace, host: 0))
        let url = try XCTUnwrap(link.url)
        let raw = url.absoluteString
        XCTAssertFalse(raw.contains("habits"))
        XCTAssertFalse(raw.contains("default"))
        XCTAssertEqual(LivePagesWidgetLink(url: url), link)
        XCTAssertEqual(LivePagesWidgetLink(url: try XCTUnwrap(LivePagesWidgetLink.list.url)), .list)
        for bad in [raw + "?profile=other", raw + "#x", raw + "/", String(raw.dropLast()),
                    raw.replacingOccurrences(of: "widget", with: "user@widget"),
                    "conduit://widget/live-pages/other", "conduit://widget/live-pages/%61ll"] {
            XCTAssertNil(LivePagesWidgetLink(url: try XCTUnwrap(URL(string: bad), bad)), bad)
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
        XCTAssertEqual(LivePagesWidgetLink(url: try XCTUnwrap(link.url)), link)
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

/// Issue 4964: AppState's publication, reload, refresh and removal, against
/// a snapshot file of the test's own.
extension LivePagesWidgetTests {
    private struct WidgetApp {
        let appState: AppState
        let folder: URL
        let url: URL
        let home: SavedDashboard
        let other: SavedDashboard

        var snapshot: LivePagesWidgetSnapshot? { LivePagesWidgetSnapshot.read(from: url) }
    }

    @MainActor
    private func widgetApp(keychain: InMemoryKeychainBackend = InMemoryKeychainBackend()) throws -> WidgetApp {
        // Dashboard moves and removals persist the registry independently of
        // the defaults suite. The unsigned simulator cannot use the real Keychain.
        let previous = KeychainHelper.backend
        KeychainHelper.useBackendForTesting(keychain)
        addTeardownBlock { KeychainHelper.useBackendForTesting(previous) }

        let suite = "LivePagesWidgetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://home-\(UUID().uuidString.lowercased()).invalid")
        let other = SavedDashboard(id: UUID(), label: "Other", normalizedURL: "https://other-\(UUID().uuidString.lowercased()).invalid")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, other]),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let url = folder.appendingPathComponent("live-pages-v1.json")
        appState.livePagesWidgetURLOverride = url
        appState.livePagesWidgetInstalledOverride = true
        appState.livePagesWidgetInstalled = true
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [PagesClient.capability]))
        appState.isConnected = true
        appState.showLogin = false
        return WidgetApp(appState: appState, folder: folder, url: url, home: home, other: other)
    }

    private func summaries(_ ids: String...) -> [PageSummary] {
        ids.compactMap { PageSummary(["id": $0, "title": $0]) }
    }

    private func setPermissions(_ mode: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    @MainActor
    func testPublishWritesOnlyTheWorkspaceInUse() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        for elsewhere in [WidgetWorkspaceID(dashboardID: app.other.id, profile: home.profile),
                          WidgetWorkspaceID(dashboardID: home.dashboardID, profile: "research")] {
            appState.publishLivePages(summaries("habits"), for: elsewhere, ticket: appState.livePagesReads.begin())
            XCTAssertNil(app.snapshot, "another dashboard's or profile's read writes nothing")
        }
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        XCTAssertEqual(app.snapshot?.workspace, home)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"])

        appState.showLogin = true
        appState.publishLivePages(summaries("latest"), for: home, ticket: appState.livePagesReads.begin())
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"], "nothing is published on the sign-in screen")
    }

    /// From #4963's reviews: a read whose write failed leaves an overlapping
    /// one free to publish, and a file already the same still counts.
    @MainActor
    func testAFailedWriteLeavesAnOverlappingReadFreeAndAnUnchangedFilePublishes() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())

        let older = appState.livePagesReads.begin()
        let unchanged = appState.livePagesReads.begin()
        appState.publishLivePages(summaries("habits"), for: home, ticket: unchanged)
        XCTAssertFalse(appState.livePagesReads.admits(older, for: home), "the unchanged file was published")

        let overlapping = appState.livePagesReads.begin()
        let failing = appState.livePagesReads.begin()
        try setPermissions(0o555, of: app.folder)
        appState.publishLivePages(summaries("latest", "habits"), for: home, ticket: failing)
        try setPermissions(0o755, of: app.folder)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"])
        XCTAssertTrue(appState.livePagesReads.admits(overlapping, for: home))
        appState.publishLivePages(summaries("latest", "habits"), for: home, ticket: overlapping)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["latest", "habits"])
    }

    @MainActor
    func testUnavailableDiscoveryIsRetryableAndDoesNotPublishAnEmptyList() async throws {
        let app = try widgetApp()
        let model = PagesListModel()
        let report = app.appState.notifierPlugin
        app.appState.notifierPlugin = NotifierPluginStatus()
        let pages = listing("habits")
        app.appState.pagesClientOverride = { _ in pages }
        // Connected without an answering status bridge. A refresh must not
        // tell the user the host has no pages or publish an empty snapshot.
        await model.reloadAvailablePages(in: app.appState)
        XCTAssertEqual(model.phase, .failed(AppLocalization.string("Hermes didn’t answer. Pull down or try again.", table: .chat)))
        XCTAssertNil(app.snapshot)
        app.appState.notifierPlugin = report
        await model.reloadAvailablePages(in: app.appState)
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.rows.map(\.page.id), ["habits"])
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"])
    }

    @MainActor
    func testReloadPagesPublishesTheProfileInUseButNotAPendingDeleteOrAnotherProfile() async throws {
        let app = try widgetApp()
        let appState = app.appState
        let model = PagesListModel()
        let own = PageSource(profile: appState.activeProfile)
        let both = listing("habits", "latest")
        appState.pagesClientOverride = { _ in both }
        await model.reloadPages([own], in: appState)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits", "latest"])

        // A delete the host hasn't answered: the reload doesn't publish around it.
        let row = try XCTUnwrap(model.rows.first(where: { $0.page.id == "habits" }))
        var release: CheckedContinuation<Void, Never>?
        let removing = PagesClient(profile: own.profile) { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["ok": true]
        }
        let deletion = Task { await model.delete(row, with: removing) }
        while release == nil { await Task.yield() }
        let host = listing("latest")
        appState.pagesClientOverride = { _ in host }
        await model.reloadPages([own], in: appState)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits", "latest"], "a pending delete is skipped")
        release?.resume()
        _ = await deletion.value

        // A read the profile changed under publishes nothing for it.
        var answer: CheckedContinuation<Void, Never>?
        appState.pagesClientOverride = { source in
            PagesClient(profile: source.profile) { _, _, _ in
                await withCheckedContinuation { answer = $0 }
                return ["pages": [["id": "stale", "title": "Stale"]]]
            }
        }
        let reading = Task { await model.reloadPages([own], in: appState) }
        while answer == nil { await Task.yield() }
        appState.setActiveProfileForTesting("research")
        answer?.resume()
        await reading.value
        XCTAssertFalse(app.snapshot?.pages.map(\.slug).contains("stale") ?? false,
                       "another profile's workspace rejects the read")
    }

    @MainActor
    func testRefreshPublishesAndDropsAnotherDashboardsListing() async throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        let elsewhere = WidgetWorkspaceID(dashboardID: app.other.id, profile: home.profile)
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(
            LivePagesWidgetSnapshot(workspace: elsewhere, pages: [make(in: elsewhere)]), at: app.url))
        let habits = listing("habits")
        appState.pagesClientOverride = { _ in habits }
        await appState.refreshLivePagesWidget()
        XCTAssertEqual(app.snapshot?.workspace, home)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"])

        appState.livePagesWidgetInstalledOverride = false
        await appState.refreshLivePagesWidget()
        XCTAssertNil(app.snapshot, "a widget taken off the Home Screen keeps no listing")
    }

    @MainActor
    func testSwitchAndSignOutRemoveTheSnapshot() async throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        XCTAssertNotNil(app.snapshot)
        await appState.switchDashboard(to: app.other.id)
        XCTAssertNil(app.snapshot, "a switch takes the outgoing dashboard's listing")

        let current = try XCTUnwrap(appState.livePagesWorkspace)
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(
            LivePagesWidgetSnapshot(workspace: current, pages: [make(in: current)]), at: app.url))
        appState.disconnect()
        XCTAssertNil(app.snapshot, "a sign-out takes it too")
    }

    /// A switch or sign-out whose removal failed is retried, so the old
    /// listing can't come back once the file is readable again.
    @MainActor
    func testARemovalThatFailedIsRetriedOnceTheFileAllowsIt() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())

        // Unwritable: the listing stays, and is recorded.
        try setPermissions(0o555, of: app.folder)
        appState.removeLivePagesWidget(dashboardID: home.dashboardID)
        try setPermissions(0o755, of: app.folder)
        XCTAssertNotNil(app.snapshot)
        XCTAssertEqual(appState.livePagesWidgetRevoked, [home.dashboardID])
        appState.reloadReadableLivePagesWidget()
        XCTAssertNil(app.snapshot)
        XCTAssertTrue(appState.livePagesWidgetRevoked.isEmpty)

        // Unreadable: it goes all the same.
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        try setPermissions(0o000, of: app.url)
        appState.removeLivePagesWidget(dashboardID: home.dashboardID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.url.path))

        // Another dashboard's listing written since ends a revocation without touching it.
        let elsewhere = WidgetWorkspaceID(dashboardID: app.other.id, profile: home.profile)
        appState.livePagesWidgetRevoked = [home.dashboardID]
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(
            LivePagesWidgetSnapshot(workspace: elsewhere, pages: [make(in: elsewhere)]), at: app.url))
        appState.retryLivePagesWidgetRevocations()
        XCTAssertEqual(app.snapshot?.workspace, elsewhere)
        XCTAssertTrue(appState.livePagesWidgetRevoked.isEmpty)
    }

    /// From #5014's review: with no App Group container there's no file to
    /// hold a listing, so nothing is revoked and an old record goes.
    @MainActor
    func testWithNoAppGroupContainerNothingIsRevokedOrKept() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.livePagesWidgetURLOverride = .some(nil)
        XCTAssertFalse(appState.replaceLivePagesWidget(nil), "no container answers false")
        appState.removeLivePagesWidget(dashboardID: home.dashboardID)
        XCTAssertTrue(appState.livePagesWidgetRevoked.isEmpty)
        appState.livePagesWidgetRevoked = [home.dashboardID]
        appState.retryLivePagesWidgetRevocations()
        XCTAssertTrue(appState.livePagesWidgetRevoked.isEmpty)
    }

    /// A confirmed delete whose rewrite fails doesn't leave the page listed.
    @MainActor
    func testAConfirmedDeleteWhoseRewriteFailsTakesTheListing() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.publishLivePages(summaries("habits", "latest"), for: home, ticket: appState.livePagesReads.begin())
        let page = try XCTUnwrap(PageSummary(["id": "habits"]))
        let row = PageRow(source: PageSource(profile: home.profile), page: page)

        appState.removeLivePageFromWidget(row)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["latest"], "a rewrite that works keeps the rest")

        appState.publishLivePages(summaries("habits", "latest"), for: home, ticket: appState.livePagesReads.begin())
        try setPermissions(0o000, of: app.url)
        appState.removeLivePageFromWidget(row)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.url.path), "an unreadable listing goes whole")

        appState.publishLivePages(summaries("habits", "latest"), for: home, ticket: appState.livePagesReads.begin())
        try setPermissions(0o555, of: app.folder)
        appState.removeLivePageFromWidget(row)
        try setPermissions(0o755, of: app.folder)
        XCTAssertEqual(appState.livePagesWidgetRevoked, [home.dashboardID], "one that can't be written is revoked")
        appState.reloadReadableLivePagesWidget()
        XCTAssertNil(app.snapshot)
    }
}

extension LivePagesWidgetTests {
    /// Issue 4964: a page or slide deck opened over a sheet is under every
    /// sheet's own cover, so one window above them all shields the scene.
    @MainActor
    func testThePrivacyShieldWindowCoversWhateverIsPresented() throws {
        let shield = ScenePrivacyShieldWindow()
        shield.cover(true, colorScheme: nil)
        XCTAssertFalse(shield.isCovering, "no scene read yet, nothing to cover")
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in this test host")
        }
        shield.scene = scene
        shield.cover(true, colorScheme: .dark)
        defer { shield.cover(false, colorScheme: nil) }
        XCTAssertTrue(shield.isCovering)
        let covering = try XCTUnwrap(scene.windows.first { !$0.isHidden && $0.windowLevel > .alert })
        XCTAssertFalse(covering.isKeyWindow, "the keyboard and focus stay where they were")
        XCTAssertEqual(covering.overrideUserInterfaceStyle, .dark)
        shield.cover(false, colorScheme: nil)
        XCTAssertFalse(shield.isCovering)
        XCTAssertTrue(covering.isHidden)
    }
}

/// Issue 4964: a page's widget id carries the dashboard's host, so a pin
/// made on one Hermes never matches a same-slug page on the Hermes the
/// dashboard moved to, and pins made before hosts were counted keep theirs.
extension LivePagesWidgetTests {
    func testAPinNeverMatchesASameSlugPageOnTheHostTheDashboardMovedTo() throws {
        let pin = make()
        let moved = LivePagesWidgetSnapshot.Page(workspace: workspace, host: 1, slug: pin.slug, title: pin.title,
                                                 summary: pin.summary, version: pin.version, updated: pin.updated)
        XCTAssertNotEqual(moved.id, pin.id)
        let newHost = LivePagesWidgetSnapshot(workspace: workspace, host: 1, pages: [moved])
        XCTAssertTrue(newHost.selection(pin: pin.id, limit: 1).isEmpty, "the old pin matches nothing")
        XCTAssertNil(newHost.resolve(LivePagesWidgetLink(page: pin), in: workspace, host: 1))
        XCTAssertEqual(newHost.resolve(LivePagesWidgetLink(page: moved), in: workspace, host: 1), moved)
        let oldHost = LivePagesWidgetSnapshot(workspace: workspace, pages: [pin])
        XCTAssertNil(oldHost.resolve(LivePagesWidgetLink(page: pin), in: workspace, host: 1),
                     "the old host's listing opens nothing once the dashboard moved")

        let decoded = try JSONDecoder().decode(LivePagesWidgetSnapshot.self, from: JSONEncoder().encode(newHost))
        XCTAssertEqual(decoded.host, 1)
        XCTAssertEqual(decoded, newHost)
    }

    /// The migration: ids, and files, from before hosts were counted are the first host's.
    func testPinsMadeBeforeHostsWereCountedKeepTheirPage() throws {
        let page = make()
        let key = "\(workspace.dashboardID.uuidString)/\(workspace.profile)/\(page.slug)"
        let legacyID = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(page.id, legacyID, "the first host's ids are the ones pins were made with")

        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [page])
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        raw.removeValue(forKey: "host")
        let legacy = try JSONDecoder().decode(LivePagesWidgetSnapshot.self,
                                              from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(legacy.host, 0)
        XCTAssertEqual(legacy.selection(pin: legacyID, limit: 1), [page])
        XCTAssertEqual(legacy.resolve(LivePagesWidgetLink(page: page), in: workspace, host: 0), page)
    }

    @MainActor
    func testAMoveToAnotherHermesGivesItsPagesNewIdsAndTheSameHermesKeepsThem() throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        let pin = try XCTUnwrap(app.snapshot?.pages.first?.id)
        // Signed in to wherever the dashboard went, with Live Pages there.
        func connected() {
            appState.notifierPlugin = NotifierPluginStatus(state: .reported(
                version: NotifierPluginStatus.recommendedVersion, capabilities: [PagesClient.capability]))
            appState.isConnected = true
            appState.showLogin = false
        }

        // The same Hermes on its other scheme: the pin keeps its page.
        let plain = app.home.normalizedURL.replacingOccurrences(of: "https://", with: "http://")
        appState.stageDashboardMove(app.home.id, toNormalizedURL: plain)
        appState.settlePendingDashboardMove(app.home.id)
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.home.id), 0)
        connected()
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        XCTAssertEqual(app.snapshot?.selection(pin: pin, limit: 1).map(\.slug), ["habits"])

        // Another Hermes: the listing goes, and its own same-slug page is another page.
        appState.stageDashboardMove(app.home.id, toNormalizedURL: "https://elsewhere-\(UUID().uuidString.lowercased()).invalid")
        appState.settlePendingDashboardMove(app.home.id)
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.home.id), 1)
        XCTAssertNil(app.snapshot, "the old host's listing goes with the move")
        connected()
        appState.publishLivePages(summaries("habits"), for: home, ticket: appState.livePagesReads.begin())
        XCTAssertEqual(app.snapshot?.host, 1)
        XCTAssertEqual(app.snapshot?.pages.map(\.slug), ["habits"])
        XCTAssertEqual(app.snapshot?.selection(pin: pin, limit: 1), [], "the old pin matches nothing on the new host")
    }

    /// From #5014's review: a removed dashboard's host count goes with it.
    @MainActor
    func testARemovedDashboardsHostCountGoesWithIt() throws {
        let keychain = InMemoryKeychainBackend()
        let app = try widgetApp(keychain: keychain)
        let appState = app.appState
        XCTAssertTrue(SavedDashboardRegistryStore.save(appState.savedDashboardRegistry))
        appState.noteLivePagesWidgetHostMoved(dashboardID: app.other.id)
        appState.noteLivePagesWidgetHostMoved(dashboardID: app.home.id)
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.other.id), 1)

        // A refused save must not retire a pin's host identity. Exercise the
        // same removal again when the registry can actually be written.
        keychain.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        XCTAssertFalse(appState.removeDashboard(app.other.id))
        XCTAssertTrue(appState.savedDashboardsUnsaved)
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: app.other.id))
        XCTAssertNotNil(SavedDashboardRegistryStore.load()?.dashboard(with: app.other.id))
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.other.id), 1)
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.home.id), 1)

        keychain.failingAccounts = []
        XCTAssertTrue(appState.removeDashboard(app.other.id))
        XCTAssertFalse(appState.savedDashboardsUnsaved)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [app.home.id])
        let saved = try XCTUnwrap(SavedDashboardRegistryStore.load())
        XCTAssertEqual(saved.dashboards.map(\.id), [app.home.id])
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.other.id), 0)
        XCTAssertEqual(appState.livePagesWidgetHost(for: app.home.id), 1, "another dashboard's count stays")
        XCTAssertNil(appState.defaults.dictionary(forKey: AppState.livePagesWidgetHostsKey)?[app.other.id.uuidString])
    }

    /// An earlier host's listing left in the file (its removal failed) is
    /// dropped by the next refresh and never rewritten by a delete.
    @MainActor
    func testAnEarlierHostsListingIsDroppedNotRewritten() async throws {
        let app = try widgetApp()
        let appState = app.appState
        let home = try XCTUnwrap(appState.livePagesWorkspace)
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(
            LivePagesWidgetSnapshot(workspace: home, pages: [make(in: home), make("latest", in: home)]), at: app.url))
        appState.noteLivePagesWidgetHostMoved(dashboardID: home.dashboardID)

        let page = try XCTUnwrap(PageSummary(["id": "latest"]))
        appState.removeLivePageFromWidget(PageRow(source: PageSource(profile: home.profile), page: page))
        XCTAssertNil(app.snapshot, "a delete takes the earlier host's listing whole")

        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(
            LivePagesWidgetSnapshot(workspace: home, pages: [make(in: home)]), at: app.url))
        appState.livePagesWidgetInstalledOverride = false
        await appState.refreshLivePagesWidget()
        XCTAssertNil(app.snapshot, "a refresh drops it too")
    }
}
