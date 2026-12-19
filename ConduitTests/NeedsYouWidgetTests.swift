import SwiftUI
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

    func testAccessibilityAnnouncesLowerBoundsOnlyForCappedCounts() {
        let locale = Locale(identifier: "en")
        let capped = NeedsYouWidgetSnapshot(approvals: 100, questions: 2, workstreams: 0, fetchedAt: Date())
        XCTAssertEqual(capped.accessibilityCount(capped.approvals, language: "en", locale: locale), "At least 99")
        XCTAssertEqual(capped.accessibilityCount(capped.questions, language: "en", locale: locale), "2")
        XCTAssertEqual(capped.accessibilityCount(language: "en", locale: locale), "At least 101")
        let exact = NeedsYouWidgetSnapshot(approvals: 50, questions: 50, workstreams: 0, fetchedAt: Date())
        XCTAssertEqual(exact.accessibilityCount(language: "en", locale: locale), "100")
    }

    /// Issue 4976: the number shown says "+" only where VoiceOver says "At least".
    func testTheNumberShownIsCappedOnlyWhereACountReachedTheCap() {
        let locale = Locale(identifier: "en")
        let exact = NeedsYouWidgetSnapshot(approvals: 50, questions: 49, workstreams: 0, fetchedAt: Date())
        XCTAssertEqual(exact.countText(locale: locale), "99")
        XCTAssertEqual(NeedsYouWidgetSnapshot(approvals: 50, questions: 50, workstreams: 0, fetchedAt: Date()).countText(locale: locale), "100")
        let capped = NeedsYouWidgetSnapshot(approvals: 100, questions: 2, workstreams: 0, fetchedAt: Date())
        XCTAssertEqual(capped.countText(locale: locale), "101+")
        XCTAssertEqual(capped.countText(capped.approvals, locale: locale), "99+")
        XCTAssertEqual(capped.countText(capped.questions, locale: locale), "2")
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

@MainActor
final class NeedsYouWidgetAppStateTests: XCTestCase {
    func testCountsWhatTheListShowsAndSwitchOrSignOutClears() throws {
        let a = SavedDashboard(id: UUID(), label: "First", normalizedURL: "https://first.example")
        let b = SavedDashboard(id: UUID(), label: "Second", normalizedURL: "https://second.example")
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]),
            clearSessionPresentationCache: {}
        )
        let store = NeedsYouWidgetStore(directory: root)
        app.needsYouWidgetStoreOverride = store
        let now = Date()
        let initial = NeedsYouWidgetSnapshot(approvals: 1, questions: 0, workstreams: 0, fetchedAt: now)
        app.showLogin = false
        app.isConnected = true
        let wait = try XCTUnwrap(NeedsYouItem(host: [
            "id": "fixture", "kind": "approval", "session_ids": ["example"]
        ], profile: "default"))
        let other = try XCTUnwrap(NeedsYouItem(host: [
            "id": "other", "kind": "question", "session_ids": ["other"]
        ], profile: "another"))
        app.needsYou.apply([other], profile: "another", dashboardID: a.id) { _ in false }
        app.needsYou.apply([wait], profile: "default", dashboardID: a.id) { _ in false }
        // A pass that started before a reset can't write after it.
        let staleRead = app.needsYouWidgetGeneration
        app.clearNeedsYouWidget()
        app.publishNeedsYouWidget(dashboardID: a.id, generation: staleRead, now: now)
        XCTAssertNil(store.read(at: now))
        // Every profile's waits, as the list shows them, not only the one in use.
        app.publishNeedsYouWidget(dashboardID: a.id, generation: app.needsYouWidgetGeneration, now: now)
        XCTAssertEqual(store.read(at: now)?.approvals, 1)
        XCTAssertEqual(store.read(at: now)?.questions, 1)
        XCTAssertEqual(store.read(at: now)?.total, app.needsYou.everyItem.count)
        // The list is every profile's, so a profile switch keeps the count.
        app.setActiveProfileForTesting("another")
        XCTAssertEqual(store.read(at: now)?.total, 2)
        app.setActiveProfileForTesting("default")
        app.needsYou.apply([], profile: "default", dashboardID: a.id) { _ in false }
        app.publishNeedsYouWidget(dashboardID: a.id, generation: app.needsYouWidgetGeneration, now: now)
        XCTAssertEqual(store.read(at: now)?.total, 1)
        // Exercise the dashboard observer without persisting fixtures in
        // the shared saved-dashboard registry.
        XCTAssertEqual(app.activeDashboardID, a.id)
        let beforeSwitch = app.needsYouWidgetGeneration
        app.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: b.id, dashboards: [a, b])
        XCTAssertEqual(app.activeDashboardID, b.id)
        XCTAssertNil(store.read(at: now))
        // A late pass of the dashboard left behind can't write.
        app.publishNeedsYouWidget(dashboardID: a.id, generation: beforeSwitch, now: now)
        app.publishNeedsYouWidget(dashboardID: a.id, generation: app.needsYouWidgetGeneration, now: now)
        XCTAssertNil(store.read(at: now))
        try store.publish(initial)
        app.showLogin = true
        XCTAssertNil(store.read(at: now))
    }

    func testCountsOtherCombinedDashboardsOnceAsTheListDoes() throws {
        let here = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://here.example")
        let far = SavedDashboard(id: UUID(), label: "Far", normalizedURL: "https://far.example")
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [here, far]),
            clearSessionPresentationCache: {}
        )
        let store = NeedsYouWidgetStore(directory: root)
        app.needsYouWidgetStoreOverride = store
        app.showLogin = false
        app.isConnected = true
        let now = Date()
        let own = try XCTUnwrap(NeedsYouItem(host: [
            "id": "own", "kind": "approval", "session_ids": ["own"]
        ], profile: "default"))
        let farWait = try XCTUnwrap(NeedsYouItem(host: [
            "id": "far", "kind": "workstream", "work": "W1", "session_ids": ["far"]
        ], profile: "default"))
        app.needsYou.apply([own], profile: "default", dashboardID: here.id) { _ in false }
        // The far dashboard lists its own wait and a twin of this one's
        // (one Hermes saved at two addresses): the twin counts once.
        app.needsYou.applyOther([farWait, own], profile: "default", dashboardID: far.id)
        app.publishNeedsYouWidget(dashboardID: here.id, generation: app.needsYouWidgetGeneration, now: now)
        let snapshot = try XCTUnwrap(store.read(at: now))
        XCTAssertEqual(snapshot.total, app.needsYou.everyItem.count)
        XCTAssertEqual(snapshot.approvals, 1)
        XCTAssertEqual(snapshot.workstreams, 1)
        XCTAssertEqual(snapshot.total, 2)
    }

    func testPendingPassPublishesOnlyWithoutAFailedFarRead() throws {
        let here = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://here.example")
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [here]),
            clearSessionPresentationCache: {}
        )
        let store = NeedsYouWidgetStore(directory: root)
        app.needsYouWidgetStoreOverride = store
        app.showLogin = false
        app.isConnected = true
        let wait = try XCTUnwrap(NeedsYouItem(host: [
            "id": "own", "kind": "question", "session_ids": ["own"]
        ], profile: "default"))
        app.needsYou.apply([wait], profile: "default", dashboardID: here.id) { _ in false }

        // A far read failed: the pass renews nothing, and the flag goes with it.
        app.needsYouWidgetFarReadFailed = true
        app.needsYouWidgetPendingPass = (here.id, app.needsYouWidgetGeneration)
        app.publishPendingNeedsYouWidgetPass()
        XCTAssertNil(store.read())
        XCTAssertNil(app.needsYouWidgetPendingPass)
        XCTAssertFalse(app.needsYouWidgetFarReadFailed)

        app.needsYouWidgetPendingPass = (here.id, app.needsYouWidgetGeneration)
        app.publishPendingNeedsYouWidgetPass()
        XCTAssertEqual(store.read()?.questions, 1)
        XCTAssertNil(app.needsYouWidgetPendingPass)
    }

    func testFarWaitsPassThatRunsToEndReplacesAFailureHeld() async throws {
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        // An earlier pass failed; this one ran to its end with nothing kept,
        // so it reads clean.
        app.needsYouWidgetFarReadFailed = true
        await app.readOtherCombinedDashboardsNeedsYou()
        XCTAssertFalse(app.needsYouWidgetFarReadFailed)
    }

    func testPendingPassWaitsForAFarPassStillOut() async throws {
        let here = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://here.example")
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [here]),
            clearSessionPresentationCache: {}
        )
        let store = NeedsYouWidgetStore(directory: root)
        app.needsYouWidgetStoreOverride = store
        app.showLogin = false
        app.isConnected = true
        let wait = try XCTUnwrap(NeedsYouItem(host: [
            "id": "own", "kind": "approval", "session_ids": ["own"]
        ], profile: "default"))
        app.needsYou.apply([wait], profile: "default", dashboardID: here.id) { _ in false }

        // A far pass another refresh owns is still out.
        let (gate, open) = AsyncStream<Void>.makeStream()
        let farPass = Task { @MainActor in
            await app.otherCombinedReads.coalescing {
                for await _ in gate { break }
            }
        }
        while !app.otherCombinedReads.isReading { await Task.yield() }
        app.needsYouWidgetPendingPass = (here.id, app.needsYouWidgetGeneration)
        // A refresh whose ask joined it leaves the pass for its owner.
        app.publishPendingNeedsYouWidgetPass()
        XCTAssertNil(store.read())
        XCTAssertNotNil(app.needsYouWidgetPendingPass)

        open.yield()
        await farPass.value
        XCTAssertFalse(app.otherCombinedReads.isReading)

        // And for a pass of this dashboard's waits still out.
        let (localGate, openLocal) = AsyncStream<Void>.makeStream()
        let localPass = Task { @MainActor in
            await app.needsYou.coalescing {
                for await _ in localGate { break }
            }
        }
        while !app.needsYou.isReading { await Task.yield() }
        app.publishPendingNeedsYouWidgetPass()
        XCTAssertNil(store.read())
        XCTAssertNotNil(app.needsYouWidgetPendingPass)
        openLocal.yield()
        await localPass.value

        app.publishPendingNeedsYouWidgetPass()
        XCTAssertEqual(store.read()?.approvals, 1)
        XCTAssertNil(app.needsYouWidgetPendingPass)
    }

    func testDropWhileOpenKeepsTheRequestForReconnect() throws {
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.showLogin = false
        app.isConnected = true
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        let id = try XCTUnwrap(app.presentedNeedsYouWidgetRequest?.id)
        app.isConnected = false
        XCTAssertNil(app.presentedNeedsYouWidgetRequest)
        XCTAssertEqual(app.needsYouWidgetRequest?.id, id)
        app.isConnected = true
        XCTAssertEqual(app.presentedNeedsYouWidgetRequest?.id, id)
    }

    func testWidgetSheetShieldsAnExistingRequestAcrossSceneChanges() throws {
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.showLogin = false
        app.isConnected = true
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        let id = try XCTUnwrap(app.presentedNeedsYouWidgetRequest?.id)
        func visible(_ phase: ScenePhase, lock: Bool = true, hold: Bool = false) -> Bool {
            NeedsYouWidgetSheet.showsContent(
                requestID: id, presented: app.presentedNeedsYouWidgetRequest, scenePhase: phase,
                requiresBiometricLock: lock, unlockAwaitsActive: hold
            )
        }

        XCTAssertTrue(visible(.active))
        XCTAssertFalse(visible(.inactive))
        XCTAssertFalse(visible(.background))
        XCTAssertTrue(visible(.inactive, hold: true))
        XCTAssertFalse(visible(.background, hold: true))
        XCTAssertTrue(visible(.inactive, lock: false))
        XCTAssertTrue(visible(.active))
        XCTAssertEqual(app.presentedNeedsYouWidgetRequest?.id, id)
        app.showLogin = true
        XCTAssertFalse(visible(.active, lock: false))
    }

    func testSameDashboardWidgetTapClearsCoveringSheetsBeforeShowingWaits() throws {
        let dashboard = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://here.example")
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {}
        )
        app.showLogin = false
        app.isConnected = true
        app.isSettingsSheetPresented = true
        app.showSidebar = true
        app.showModelPicker = true
        let dismissals = app.settingsDismissRequest

        XCTAssertTrue(app.routeWidgetLaunchURL(try XCTUnwrap(URL(string: "conduit://widget/needs-you?approve=1"))))
        XCTAssertEqual(app.settingsDismissRequest, dismissals)
        XCTAssertTrue(app.showModelPicker)
        XCTAssertNil(app.presentedNeedsYouWidgetRequest)

        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        XCTAssertEqual(app.activeDashboardID, dashboard.id)
        XCTAssertNotEqual(app.settingsDismissRequest, dismissals)
        XCTAssertFalse(app.showSidebar)
        XCTAssertFalse(app.showModelPicker)
        XCTAssertNotNil(app.presentedNeedsYouWidgetRequest)
    }

    func testOnlyInertCanonicalWidgetLinkRequestsSheet() throws {
        let suite = "NeedsYouWidget.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.launchAwaitsDashboardChoice = true
        XCTAssertTrue(app.routeWidgetLaunchURL(URL(string: "conduit://widget/needs-you?approve=1")!))
        XCTAssertNil(app.needsYouWidgetRequest)
        XCTAssertTrue(app.launchAwaitsDashboardChoice)
        // A saved sign-in already underway must not be started twice.
        app.isConnecting = true
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        XCTAssertFalse(app.launchAwaitsDashboardChoice)
        app.isConnecting = false
        XCTAssertNotNil(app.needsYouWidgetRequest)
        XCTAssertTrue(app.showLogin)
        let requestID = try XCTUnwrap(app.needsYouWidgetRequest?.id)
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        XCTAssertEqual(app.needsYouWidgetRequest?.id, requestID)
        XCTAssertNil(app.presentedNeedsYouWidgetRequest)
        app.isConnected = true
        XCTAssertNil(app.presentedNeedsYouWidgetRequest)
        app.showLogin = false
        XCTAssertEqual(app.presentedNeedsYouWidgetRequest?.id, requestID)
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        XCTAssertEqual(app.presentedNeedsYouWidgetRequest?.id, requestID)

        // The sheet binding clears the request when the list is dismissed.
        app.needsYouWidgetRequest = nil
        XCTAssertTrue(app.routeWidgetLaunchURL(NeedsYouWidgetSnapshot.openURL))
        XCTAssertNotEqual(try XCTUnwrap(app.presentedNeedsYouWidgetRequest?.id), requestID)
        app.showLogin = true
        XCTAssertNil(app.presentedNeedsYouWidgetRequest)
    }
}
