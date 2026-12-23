import XCTest
@testable import Conduit

/// The other combined dashboards' plugins on Settings > Conduit plugin
/// (AppState+OtherDashboardsPlugin.swift): each one's version and update,
/// with no switch (Eric, 2026-11-28). An extension, so no new class to plan.
@MainActor
extension GatewayRestartTests {
    private struct OtherDashboards {
        let appState: AppState
        let screen: SavedDashboard
        let far: SavedDashboard
        let solo: SavedDashboard
    }

    /// Three saved dashboards: the one on screen and `far` combined, `solo` not.
    private func otherDashboards() throws -> OtherDashboards {
        let suite = "GatewayRestartTests.OtherDashboards.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let screen = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "http://127.0.0.2:1", combined: true)
        let far = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "http://127.0.0.1:1", combined: true)
        let solo = SavedDashboard(id: UUID(), label: "Solo", normalizedURL: "http://127.0.0.3:1")
        let registry = SavedDashboardRegistry(activeDashboardID: screen.id, dashboards: [screen, far, solo])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        return OtherDashboards(appState: appState, screen: screen, far: far, solo: solo)
    }

    /// Keeps `far` connected beside the screen, its requests held.
    private func keepFar(_ setup: OtherDashboards) -> HeldDashboardRequests {
        let held = HeldDashboardRequests(baseURL: setup.far.normalizedURL, dashboardID: setup.far.id)
        addTeardownBlock { @MainActor in held.shutdown() }
        let connection = HermesConnection(baseUrl: setup.far.normalizedURL, ticket: "t")
        setup.appState.keep(KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: held.bridge,
            connection: connection,
            keptAt: Date()
        ), for: setup.far.id)
        return held
    }

    private func report(_ version: String, restartNeeded: Bool = false) -> [String: Any] {
        [
            "ok": true,
            "version": version,
            "loaded_version": restartNeeded ? "0.1.0" : version,
            "restart_needed": restartNeeded,
            "capabilities": NotifierPluginStatus.usedCapabilities + [NotifierPluginUpdater.selfUpdateCapability],
        ]
    }

    func testThePluginPageListsTheOtherCombinedDashboardsOnly() throws {
        let setup = try otherDashboards()
        XCTAssertEqual(setup.appState.otherCombinedDashboards.map(\.id), [setup.far.id], "not the one on screen, nor one outside the group")
    }

    /// Told a channel while its status was being read: the older answer
    /// doesn't bring back the channel it had before.
    func testAReadUnderWayWhenAnotherDashboardWasToldAChannelKeepsWhatItWasTold() async throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        _ = keepFar(setup)
        var earlier = report("9.0.0")
        earlier["update_channel"] = ["channel": "latest"]
        var toldMeanwhile = false
        appState.keptDashboardJSONReader = { [far = setup.far.id] _, path in
            if path == NotifierPluginStatus.path, toldMeanwhile {
                appState.otherDashboardPlugins[far]?.hostChannel = .stable(version: "9.0.0")
                appState.otherDashboardPlugins[far]?.channelsTold += 1
            }
            return earlier
        }

        await appState.readOtherDashboardPlugin(setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.hostChannel, .latest)

        toldMeanwhile = true
        await appState.readOtherDashboardPlugin(setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.hostChannel, .stable(version: "9.0.0"))
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.checking, false)
    }

    func testAnotherDashboardsPluginIsOfferedTheVersionTheScreenKnows() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        let status = appState.otherDashboardPluginStatus(setup.far.id)
        XCTAssertEqual(status.runningVersion, "1.0.0")
        XCTAssertEqual(status.offeredVersion, "9.0.0", "one plugin release for every dashboard")
        XCTAssertTrue(appState.otherDashboardPluginNeedsUpdate(setup.far.id))

        appState.takeOtherDashboardPluginReport(report("9.0.0"), for: setup.far.id)
        XCTAssertFalse(appState.otherDashboardPluginNeedsUpdate(setup.far.id))
        // A restart waiting on the host is still offered.
        appState.takeOtherDashboardPluginReport(report("9.0.0", restartNeeded: true), for: setup.far.id)
        XCTAssertTrue(appState.otherDashboardPluginNeedsUpdate(setup.far.id))
        // A report that says nothing keeps what it said before.
        appState.takeOtherDashboardPluginReport(["ok": false], for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPluginStatus(setup.far.id).version, "9.0.0")
    }

    func testUpdateAllTakesOnlyAConnectedDashboardThatNeedsIt() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardsDueForPluginUpdate, [], "not connected: nothing to update it through")
        XCTAssertNotNil(appState.otherDashboardPluginUpdateBlocker(setup.far.id))
        _ = keepFar(setup)
        XCTAssertNil(appState.otherDashboardPluginUpdateBlocker(setup.far.id))
        XCTAssertEqual(appState.otherDashboardsDueForPluginUpdate, [setup.far.id])
    }

    func testAnotherDashboardsUpdateGoesToItsHostThroughItsOwnConnection() async throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        let held = keepFar(setup)
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)

        appState.updateOtherDashboardPlugin(setup.far.id)
        try await held.waitForRequests(1)
        XCTAssertEqual(held.sent.first?.method, "POST")
        XCTAssertEqual(held.sent.first?.path, NotifierPluginUpdater.selfUpdatePath)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .updating(.downloading))
        XCTAssertEqual(appState.activeNotifierPluginUpdate, .idle, "the dashboard on screen's update is its own")
        XCTAssertFalse(appState.canUpdateOtherDashboardPlugin(setup.far.id), "one run at a time")

        appState.cancelOtherDashboardPluginUpdate(setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .idle)
        XCTAssertNil(appState.otherDashboardPluginTasks[setup.far.id])
    }

    func testLeavingTheGroupForgetsADashboardsPluginRow() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        XCTAssertNotNil(appState.otherDashboardPlugins[setup.far.id])
        appState.setDashboardCombined(setup.far.id, false)
        XCTAssertNil(appState.otherDashboardPlugins[setup.far.id])
        XCTAssertEqual(appState.otherCombinedDashboards, [])
        // A read that lands after it left leaves no row behind.
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        XCTAssertNil(appState.otherDashboardPlugins[setup.far.id])
    }

    func testARunStartedBeforeASwitchKeepsItsRowOnScreen() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        XCTAssertEqual(appState.otherDashboardPluginRows.map(\.id), [setup.far.id])
        var slot = NotifierPluginUpdateSlot()
        _ = slot.start(on: setup.screen.id, first: .downloading)
        appState.otherDashboardPlugins[setup.screen.id] = OtherDashboardPlugin(update: slot)
        XCTAssertEqual(appState.otherDashboardPluginRows.map(\.id), [setup.screen.id, setup.far.id], "its run goes on in view")
        XCTAssertFalse(appState.canUpdateNotifierPlugin, "no second run beside it")
    }

    func testSigningOutOfADashboardForgetsItsPluginRow() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        appState.letGoCombinedDashboard(setup.far.id)
        XCTAssertNil(appState.otherDashboardPlugins[setup.far.id], "its last read no longer stands")
    }

    func testUpdateAllPromisesANotificationOnlyWhenEveryHostRunsIt() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        _ = keepFar(setup)
        appState.takeOtherDashboardPluginReport(report("1.0.0"), for: setup.far.id)
        XCTAssertTrue(appState.allDueForPluginUpdateRunOnHost)
        var older = report("1.0.0")
        older["capabilities"] = []
        appState.takeOtherDashboardPluginReport(older, for: setup.far.id)
        XCTAssertFalse(appState.allDueForPluginUpdateRunOnHost, "its steps run from this phone, which sends no push")
    }

    /// A far row whose run ended `outcome`, as the update flow leaves it.
    private func finishedFarRun(_ setup: OtherDashboards, _ outcome: NotifierPluginUpdateState) {
        var slot = NotifierPluginUpdateSlot()
        let run = slot.start(on: setup.far.id)
        slot.finish(outcome, run: run, activeDashboardID: setup.far.id)
        setup.appState.otherDashboardPlugins[setup.far.id] = OtherDashboardPlugin(update: slot)
    }

    func testAFarRestartSettlesOnceTheReportShowsItDone() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        finishedFarRun(setup, .needsDashboardRestart(detail: nil))
        appState.takeOtherDashboardPluginReport(report("9.0.0", restartNeeded: true), for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .needsDashboardRestart(detail: nil), "still waiting on it")
        appState.takeOtherDashboardPluginReport(report("9.0.0"), for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .updated(version: "9.0.0"), "as the screen's notice settles")
    }

    func testAFarHostRunStaysUntilTheHostServesTheNewPlugin() throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        finishedFarRun(setup, .runningOnHost)
        // A managed host offers nothing to update while it still serves the old plugin.
        var midRun = report("9.0.0")
        midRun["loaded_version"] = "1.0.0"
        appState.takeOtherDashboardPluginReport(midRun, for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .runningOnHost, "the host is still at it")
        appState.takeOtherDashboardPluginReport(report("9.0.0"), for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .updated(version: "9.0.0"))
    }

    func testAFarFailureSettlesOnceItsGatewayServes() async throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        appState.runtimeOnScreen.notifierPlugin.latestVersion = "9.0.0"
        let held = keepFar(setup)
        finishedFarRun(setup, .failed(detail: nil))
        appState.takeOtherDashboardPluginReport(report("9.0.0"), for: setup.far.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .failed(detail: nil), "not until its gateway serves")
        try await held.waitForRequests(1)
        XCTAssertEqual(held.sent.first?.path, GatewayRestarter.statusPath)
        try await held.answer([String: Any]())
        for _ in 0..<500 where appState.otherDashboardPlugins[setup.far.id]?.update.state != .updated(version: "9.0.0") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appState.otherDashboardPlugins[setup.far.id]?.update.state, .updated(version: "9.0.0"), "the report contradicts the failure")
    }

    func testABroughtHomeRowThatEndsUpdatedGoes() async throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        var slot = NotifierPluginUpdateSlot()
        let run = slot.start(on: setup.screen.id)
        slot.finish(.updated(version: "9.0.0"), run: run, activeDashboardID: setup.screen.id)
        appState.otherDashboardPlugins[setup.screen.id] = OtherDashboardPlugin(update: slot)
        XCTAssertEqual(appState.otherDashboardPluginRows.map(\.id), [setup.screen.id, setup.far.id])
        await appState.settleBroughtHomeOtherDashboardPluginRow(setup.screen.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.screen.id]?.update.state, .idle, "the screen's section shows the version running")
        XCTAssertEqual(appState.otherDashboardPluginRows.map(\.id), [setup.far.id])
    }

    func testABroughtHomeRowThatFailedStaysUntilSettled() async throws {
        let setup = try otherDashboards()
        let appState = setup.appState
        var slot = NotifierPluginUpdateSlot()
        let run = slot.start(on: setup.screen.id)
        slot.finish(.failed(detail: nil), run: run, activeDashboardID: setup.screen.id)
        appState.otherDashboardPlugins[setup.screen.id] = OtherDashboardPlugin(update: slot)
        await appState.settleBroughtHomeOtherDashboardPluginRow(setup.screen.id)
        XCTAssertEqual(appState.otherDashboardPlugins[setup.screen.id]?.update.state, .failed(detail: nil), "a failure stays in view")
    }
}
