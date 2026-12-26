import XCTest
import Combine
@testable import Conduit

/// The one-tap Conduit plugin update (NotifierPluginUpdate.swift) and the
/// plugin's running-version report. An extension, so no new class to plan.
@MainActor
extension GatewayRestartTests {
    // MARK: - Status

    func testPluginVersionsCompareNumerically() {
        XCTAssertTrue(NotifierPluginStatus.isOlder("0.9.1", than: "0.10.0"))
        XCTAssertTrue(NotifierPluginStatus.isOlder("0.23.0", than: "0.24.0"))
        XCTAssertFalse(NotifierPluginStatus.isOlder("0.24.0", than: "0.24.0"))
        XCTAssertFalse(NotifierPluginStatus.isOlder("0.24", than: "0.24.0"))
        XCTAssertFalse(NotifierPluginStatus.isOlder("1.0.0-beta", than: "0.24.0"))
        XCTAssertTrue(NotifierPluginStatus.isOlder(nil, than: "0.24.0"))
        XCTAssertTrue(NotifierPluginStatus.isOlder("junk", than: "0.24.0"))
    }

    func testAnOlderPluginOffersTheUpdateEvenWithEveryFeature() {
        var status = NotifierPluginStatus()
        status.state = .reported(version: "0.23.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        XCTAssertFalse(status.needsUpdate)
        XCTAssertTrue(status.updateAvailable)
        XCTAssertFalse(status.restartPending)
        XCTAssertEqual(status.runningVersion, "0.23.0")
    }

    func testAMissingPluginOffersTheUpdate() {
        var status = NotifierPluginStatus()
        status.state = .predatesCapabilities
        XCTAssertTrue(status.updateAvailable)
        status.state = .unknown
        XCTAssertFalse(status.updateAvailable)
    }

    // MARK: - Update notice

    func testTheNoticeOffersTheInstallForAPluginTheHostDoesntList() {
        var status = NotifierPluginStatus(state: .predatesCapabilities)
        status.hostCopy = .missing
        XCTAssertTrue(status.offersInstall)
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .install)
        // Finish setting up offers Install itself: no second call to action.
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: true), .none)

        // The host couldn't say: as missing, which is what installing fixes.
        status.hostCopy = nil
        XCTAssertTrue(status.offersInstall)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .install)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: true), .none)
    }

    func testTheNoticeOffersTheUpdateForAListedPluginOlderThanCapabilities() {
        var status = NotifierPluginStatus(state: .predatesCapabilities)
        status.hostCopy = .old
        XCTAssertFalse(status.offersInstall)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .update)
        // Finish setting up's plugin row offers the Update itself.
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: true), .none)
    }

    func testANewPluginTheDashboardDoesntServeIsOfferedNoInstallOrUpdate() {
        // Turned off, or installed after the dashboard started: Hermes
        // refuses an install over the copy, and an update doesn't turn it on.
        var status = NotifierPluginStatus(state: .predatesCapabilities)
        status.hostCopy = .notServed
        XCTAssertTrue(status.isNotServed)
        XCTAssertFalse(status.offersInstall)
        XCTAssertFalse(status.updateAvailable)
        XCTAssertFalse(status.restartPending)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: true), .none)
        XCTAssertEqual(NotifierPluginSummary.detail(status, update: .idle), "Installed but not running")
        // Settings and Notifications still point at the plugin's page.
        XCTAssertTrue(status.needsAttention)

        // Every other copy keeps its offer.
        for copy in [NotifierPluginStatus.HostCopy.missing, .old, nil] {
            status.hostCopy = copy
            XCTAssertFalse(status.isNotServed)
            XCTAssertTrue(status.updateAvailable, "\(String(describing: copy))")
            XCTAssertTrue(status.needsAttention)
            XCTAssertEqual(NotifierPluginSummary.detail(status, update: .idle), "Not installed or out of date")
        }
        XCTAssertFalse(NotifierPluginStatus(state: .unknown, hostCopy: .notServed).isNotServed)
    }

    func testARestartOutcomeStaysWhileTheRoutesDontAnswer() {
        // Conduit's own install that couldn't restart the dashboard leaves
        // the copy unserved until someone does.
        let waiting = NotifierPluginUpdateState.needsDashboardRestart(detail: nil)
        var status = NotifierPluginStatus(state: .predatesCapabilities)
        status.hostCopy = .notServed
        XCTAssertFalse(status.settles(waiting))

        let current = NotifierPluginStatus.recommendedVersion
        let served = NotifierPluginStatus(
            state: .reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities)),
            runtime: NotifierPluginStatus.Runtime(loadedVersion: current, restartNeeded: false, bootID: "b")
        )
        XCTAssertTrue(served.settles(waiting))
        XCTAssertTrue(served.settles(.failed(detail: nil)))
        XCTAssertFalse(served.settles(.idle))
        var stillOld = served
        stillOld.runtime = NotifierPluginStatus.Runtime(loadedVersion: "0.30.0", restartNeeded: true, bootID: "b")
        XCTAssertFalse(stillOld.settles(waiting))
        XCTAssertFalse(stillOld.settles(.failed(detail: nil)))
        // A held scan pulled nothing: it settles only once the offered version runs.
        let held = NotifierPluginScanHold(job: ["code": "scan_blocked", "scan_verdict": "caution"]).map { NotifierPluginUpdateState.scanHeld($0) }
        XCTAssertEqual(held.map(served.settles), true)
        XCTAssertEqual(held.map(stillOld.settles), false)
        XCTAssertEqual(held?.endedWithoutUpdating, true)
    }

    func testTheNoticeOffersNothingBeforeTheHostAnswers() {
        let status = NotifierPluginStatus(state: .unknown)
        XCTAssertFalse(status.offersInstall)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: true), .none)
    }

    func testTheNoticeOffersTheRestartOrTheUpdateForAReportingPlugin() {
        let current = NotifierPluginStatus.recommendedVersion
        let all = Set(NotifierPluginStatus.usedCapabilities)
        // New files on disk, the old process still serving them.
        let restart = NotifierPluginStatus(
            state: .reported(version: current, capabilities: all),
            runtime: NotifierPluginStatus.Runtime(loadedVersion: "0.30.0", restartNeeded: true, bootID: "a")
        )
        XCTAssertEqual(restart.noticeOffer(finishSetupOffersPlugin: false), .restart)
        // Finish setting up's plugin row offers Finish Update itself.
        XCTAssertEqual(restart.noticeOffer(finishSetupOffersPlugin: true), .none)

        let old = NotifierPluginStatus(
            state: .reported(version: "0.30.0", capabilities: all),
            runtime: NotifierPluginStatus.Runtime(loadedVersion: "0.30.0", restartNeeded: false, bootID: "a")
        )
        XCTAssertFalse(old.offersInstall)
        XCTAssertEqual(old.noticeOffer(finishSetupOffersPlugin: false), .update)
        XCTAssertEqual(old.noticeOffer(finishSetupOffersPlugin: true), .none)

        let upToDate = NotifierPluginStatus(
            state: .reported(version: current, capabilities: all),
            runtime: NotifierPluginStatus.Runtime(loadedVersion: current, restartNeeded: false, bootID: "a")
        )
        XCTAssertEqual(upToDate.noticeOffer(finishSetupOffersPlugin: false), .none)
    }

    func testThePluginsCopyIsReadFromHermesPluginList() {
        let read = NotifierPluginStatus.hostCopy(inPluginsHub:)
        let old: [String: Any] = ["plugins": [
            ["name": "disk-cleanup", "source": "bundled"],
            ["name": "conduit_push", "version": "0.3.2", "source": "git", "path": "/home/h/.hermes/plugins/conduit_push"],
        ]]
        XCTAssertEqual(read(old), .old)
        // Cloned under the repository's name, without a version.
        let byFolder: [String: Any] = ["plugins": [["name": "notifier", "source": "user", "path": "/p/hermes-conduit-notifier"]]]
        XCTAssertEqual(read(byFolder), .old)
        let current: [String: Any] = ["plugins": [["name": "conduit_push", "version": "0.46.1", "source": "user", "runtime_status": "disabled"]]]
        XCTAssertEqual(read(current), .notServed)
        let others: [String: Any] = ["plugins": [["name": "disk-cleanup", "source": "bundled"], ["name": "kanban-extra", "source": "git"]]]
        XCTAssertEqual(read(others), .missing)
        XCTAssertEqual(read(["plugins": []]), .missing)
        XCTAssertNil(read(["detail": "Unauthorized"]))
    }

    func testANewPluginOnDiskServedByOldCodeNeedsOnlyARestart() {
        // A pre-0.24 dashboard process reads the version from disk and has
        // no running-version report.
        var status = NotifierPluginStatus()
        status.state = .reported(version: NotifierPluginStatus.recommendedVersion, capabilities: ["session-takeover"])
        XCTAssertTrue(status.restartPending)
        XCTAssertFalse(status.updateAvailable)
        XCTAssertNil(status.runningVersion)

        let response: [String: Any] = [
            "ok": true, "version": NotifierPluginStatus.recommendedVersion, "loaded_version": "0.24.0", "restart_needed": true, "boot_id": "a1",
            "capabilities": NotifierPluginStatus.usedCapabilities,
        ]
        status.state = NotifierPluginStatus.state(from: response)
        status.runtime = NotifierPluginStatus.runtime(from: response)
        XCTAssertEqual(status.runtime, NotifierPluginStatus.Runtime(loadedVersion: "0.24.0", restartNeeded: true, bootID: "a1"))
        XCTAssertTrue(status.restartPending)
        XCTAssertFalse(status.updateAvailable)
        XCTAssertEqual(status.runningVersion, "0.24.0")
    }

    func testTheLatestPluginOnGitHubIsOfferedAboveTheBuildsOwn() {
        let floor = NotifierPluginStatus.recommendedVersion
        var status = NotifierPluginStatus()
        status.state = .reported(version: floor, capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: floor, restartNeeded: false, bootID: nil)
        XCTAssertEqual(status.offeredVersion, floor)
        XCTAssertFalse(status.updateAvailable)

        status.latestVersion = "99.0.0"
        XCTAssertEqual(status.offeredVersion, "99.0.0")
        XCTAssertTrue(status.updateAvailable)

        // An older or unreadable latest never lowers the build's own.
        status.latestVersion = "0.1.0"
        XCTAssertEqual(status.offeredVersion, floor)
        XCTAssertFalse(status.updateAvailable)
        status.latestVersion = "junk"
        XCTAssertEqual(status.offeredVersion, floor)
    }

    func testTheStableChannelOnlyAsksUpToTheStableVersion() {
        let floor = NotifierPluginStatus.recommendedVersion
        var status = NotifierPluginStatus()
        status.archivedVersion = nil
        status.state = .reported(version: "1.0.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "1.0.0", restartNeeded: false, bootID: nil)
        status.latestVersion = "1.2.0"
        status.stableVersion = "1.0.0"
        XCTAssertTrue(status.updateRecommended, "every version on main by default")

        status.followsMain = false
        XCTAssertEqual(status.noticeVersion, "1.0.0")
        XCTAssertFalse(status.updateRecommended)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertFalse(status.needsAttention)
        // Settings still offers it, and it brings main.
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(status.offeredVersion, "1.2.0")

        status.stableVersion = "1.1.0"
        XCTAssertTrue(status.updateRecommended)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .update)

        // Never below the build's floor, never above what an update brings.
        status.stableVersion = "0.1.0"
        XCTAssertEqual(status.noticeVersion, floor)
        status.stableVersion = nil
        XCTAssertEqual(status.noticeVersion, floor)
        status.stableVersion = "9.0.0"
        XCTAssertEqual(status.noticeVersion, "1.2.0")

        // A missing feature still asks.
        status.stableVersion = "1.0.0"
        status.state = .reported(version: "1.0.0", capabilities: [])
        XCTAssertTrue(status.updateRecommended)
    }

    func testNeverAsksOnlyToFinishARestart() {
        var status = NotifierPluginStatus()
        status.state = .reported(version: "9.0.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "9.0.0", restartNeeded: false, bootID: nil)
        status.latestVersion = "9.2.0"
        status.stableVersion = "9.1.0"
        status.followsMain = NotifierPluginNoticeChannel.never.followsMain
        status.asksToUpdate = NotifierPluginNoticeChannel.never.asksToUpdate
        // Newer and stable versions ask nothing anywhere.
        XCTAssertFalse(status.updateRecommended)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertFalse(status.needsAttention)
        XCTAssertEqual(FinishSetupStatus.plugin(status, updating: false), .done)
        XCTAssertEqual(FinishSetupStatus.pluginDoneNote(status), .newerVersionWaits)
        // Settings still offers the latest.
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(status.offeredVersion, "9.2.0")

        // Neither does a missing feature; Settings shows it.
        status.state = .reported(version: "9.0.0", capabilities: [])
        XCTAssertTrue(status.needsUpdate)
        XCTAssertFalse(status.updateRecommended)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(FinishSetupStatus.pluginDoneNote(status), .featuresWait)

        // Nor a plugin below this build's floor.
        status.state = .reported(version: "0.1.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "0.1.0", restartNeeded: false, bootID: nil)
        XCTAssertFalse(status.updateRecommended)
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(status.noticeDismissalVersion, status.noticeVersion)

        // An update waiting for its restart is still finished from the
        // notice, and "Not now" on it belongs to the version on disk, so
        // the next update's restart asks again.
        status.state = .reported(version: "9.2.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "9.0.0", restartNeeded: true, bootID: nil)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .restart)
        XCTAssertTrue(status.needsAttention)
        XCTAssertEqual(status.noticeDismissalVersion, "9.2.0")
        status.state = .reported(version: "9.3.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        XCTAssertEqual(status.noticeDismissalVersion, "9.3.0")

        // A plugin too old to report anything isn't asked about either.
        status.state = .predatesCapabilities
        status.runtime = nil
        status.hostCopy = .old
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertFalse(status.needsAttention)

        // Installing isn't updating: a missing plugin is still offered.
        status.hostCopy = .missing
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .install)
        XCTAssertTrue(status.needsAttention)
    }

    func testAManagedHostIsAskedForNoUpdate() {
        var status = NotifierPluginStatus()
        status.state = .reported(version: "9.0.0", capabilities: [])
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "9.0.0", restartNeeded: false, bootID: nil)
        status.latestVersion = "9.2.0"
        XCTAssertTrue(status.updateRecommended)
        status.managedBy = NotifierPluginStatus.managedBy(from: ["ok": true, "managed": true, "managed_by": " Family farm\u{7}\n"])
        XCTAssertEqual(status.managedBy, "Family farm")
        // Nothing asks, Settings offers no update, whatever the channel,
        // even with features missing and a plugin below this build's floor.
        XCTAssertFalse(status.updateRecommended)
        XCTAssertFalse(status.updateAvailable)
        XCTAssertFalse(status.needsAttention)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertEqual(FinishSetupStatus.plugin(status, updating: false), .done)
        XCTAssertEqual(FinishSetupStatus.pluginDoneNote(status), .managed)
        XCTAssertEqual(NotifierPluginStatus.managedText(status.managedBy), "Family farm keeps the plugin up to date.")
        XCTAssertEqual(NotifierPluginSummary.detail(status, update: .idle), "9.0.0 · Managed by the host")
        // Finish Update runs only the restarts there; an install still installs.
        XCTAssertTrue(status.updateRunsOnlyRestarts(install: false))
        XCTAssertFalse(status.updateRunsOnlyRestarts(install: true))
        status.state = .reported(version: "0.1.0", capabilities: [])
        XCTAssertFalse(status.updateRecommended)
        XCTAssertFalse(status.updateAvailable)
        // A restart already waiting on the host is still offered.
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "0.0.9", restartNeeded: true, bootID: nil)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .restart)
        XCTAssertTrue(status.needsAttention)
        // The restart it waits on wins over "managed" in the Settings row.
        XCTAssertEqual(NotifierPluginSummary.detail(status, update: .idle), "0.0.9 · Restart to finish updating")
    }

    func testAManagedHostWhoseRouteGoesMissingIsOfferedNoInstall() {
        // The capabilities route 404s (the plugin off, or not loaded) on a
        // host that said it manages the plugin: it still does.
        XCTAssertEqual(NotifierPluginStatus.managedBy(after: .predatesCapabilities, reported: nil, before: "Family farm"),
                       "Family farm")
        XCTAssertNil(NotifierPluginStatus.managedBy(after: .reported(version: "0.147.1", capabilities: []),
                                                    reported: nil, before: "Family farm"))
        var status = NotifierPluginStatus(state: .predatesCapabilities)
        XCTAssertTrue(status.offersInstall)
        status.managedBy = "Family farm"
        XCTAssertFalse(status.offersInstall)
        XCTAssertFalse(status.updateRecommended)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
        XCTAssertEqual(FinishSetupStatus.plugin(status, updating: false), .notRunning)
        XCTAssertEqual(NotifierPluginSummary.detail(status, update: .idle), "Installed but not running")
        status.hostCopy = .old
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .none)
    }

    func testWhoManagesEachHostIsRememberedAcrossLaunches() throws {
        let suite = "GatewayRestartTests.managedRemembered.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let farm = UUID(), other = UUID()
        typealias Remembered = NotifierPluginStatus.Remembered
        Remembered.remember("Family farm", for: farm, in: defaults)
        Remembered.remember("", for: other, in: defaults)
        XCTAssertEqual(Remembered.managedBy(for: farm, in: defaults), "Family farm")
        XCTAssertEqual(Remembered.managedBy(for: other, in: defaults), "")
        XCTAssertNil(Remembered.managedBy(for: UUID(), in: defaults))
        XCTAssertNil(Remembered.managedBy(for: nil, in: defaults))
        // A report without it forgets it for that host only.
        Remembered.remember(nil, for: farm, in: defaults)
        XCTAssertNil(Remembered.managedBy(for: farm, in: defaults))
        XCTAssertEqual(Remembered.managedBy(for: other, in: defaults), "")
    }

    func testOnlyAHostThatSaysSoIsManaged() {
        XCTAssertFalse(NotifierPluginStatus().updateRunsOnlyRestarts(install: false))
        XCTAssertNil(NotifierPluginStatus.managedBy(from: ["ok": true, "version": "0.140.3"]))
        XCTAssertNil(NotifierPluginStatus.managedBy(from: ["ok": true, "managed": false]))
        XCTAssertNil(NotifierPluginStatus.managedBy(from: ["ok": false, "managed": true]))
        XCTAssertEqual(NotifierPluginStatus.managedBy(from: ["ok": true, "managed": true]), "")
        XCTAssertEqual(NotifierPluginStatus.managedText(""), "This dashboard's host keeps the plugin up to date.")
        XCTAssertEqual(NotifierPluginStatus.managedBy(from: ["ok": true, "managed": true,
                                                             "managed_by": String(repeating: "x", count: 200)])?.count, 80)
    }

    func testNotNowKeepsOtherDashboardsDismissals() throws {
        let suite = "GatewayRestartTests.dismissals.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let other = "\(UUID().uuidString)|0.48.0"
        let this = appState.activeDashboardID?.uuidString ?? ""
        appState.dismissedPluginUpdates = [other, "\(this)|0.1.0"]
        appState.dismissNotifierPluginUpdateNotice()
        // This dashboard's older one goes; the other dashboard's stays.
        let version = appState.notifierPlugin.noticeDismissalVersion
        XCTAssertEqual(appState.dismissedPluginUpdates, [other, "\(this)|\(version)"])
    }

    func testNeverShowsOnlyARestartUntilNotNow() throws {
        let suite = "GatewayRestartTests.neverNotice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.setNotifierPluginNoticeChannel(.never)
        XCTAssertFalse(appState.notifierPlugin.asksToUpdate)
        // Running what's on disk: nothing asks.
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a"))
        XCTAssertFalse(appState.showsNotifierPluginUpdateNotice)
        // An update on disk waits for its restart: the notice asks, until Not now.
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.64.0", boot: "a"))
        XCTAssertTrue(appState.showsNotifierPluginUpdateNotice)
        appState.dismissNotifierPluginUpdateNotice()
        XCTAssertFalse(appState.showsNotifierPluginUpdateNotice)
        // The next update's restart asks again.
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.65.0", boot: "a"))
        XCTAssertTrue(appState.showsNotifierPluginUpdateNotice)
    }

    func testAPluginReportWritesTheStatusOnceAndNotAgainWhenTheSame() throws {
        // Each write of the status redraws whatever reads AppState, and a
        // read after every turn answers the same (#828): one write per new
        // report, none for a repeat.
        let suite = "GatewayRestartTests.oneWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        var writes = 0
        let watch = appState.notifierPluginValues.dropFirst().sink { _ in writes += 1 }
        defer { watch.cancel() }
        let report = Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a")
        appState.applyNotifierPluginReport(report)
        XCTAssertEqual(writes, 1)
        appState.applyNotifierPluginReport(report)
        XCTAssertEqual(writes, 1)
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.64.0", boot: "a"))
        XCTAssertEqual(writes, 2)
    }

    func testAStatusReadWritesTheStatusOnceAndNotAgainWhenTheSame() async throws {
        // The read after each turn (#3377's review): the first answer writes
        // the status once, the same answer again writes nothing.
        let suite = "GatewayRestartTests.oneReadWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        var writes = 0
        let watch = appState.notifierPluginValues.dropFirst().sink { _ in writes += 1 }
        defer { watch.cancel() }
        let report = Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.dashboardTicketBridge = held.bridge

        // Each read goes on to other requests once the status is in; those
        // fail once the capabilities answer is given, so the read ends.
        let first = Task { @MainActor in await appState.refreshNotifierPluginStatus() }
        try await held.answer(report, toPathEnding: "capabilities")
        held.shutdown()
        await first.value
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(appState.notifierPlugin.runtime?.loadedVersion, "0.63.0")

        let again = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { again.shutdown() }
        appState.dashboardTicketBridge = again.bridge
        let second = Task { @MainActor in await appState.refreshNotifierPluginStatus() }
        try await again.answer(report, toPathEnding: "capabilities")
        again.shutdown()
        await second.value
        XCTAssertEqual(writes, 1, "the same answer writes nothing")
    }

    func testFinishSetupPendingHoldsTheNoticeUntilItEnds() throws {
        // Through AppState, as the notice reads it: while Finish setting up
        // is pending for this dashboard under V2, its plugin row is the only
        // offer, for an update and a restart alike; ending it brings the
        // notice back.
        let standard = UserDefaults.standard
        let savedShell = standard.object(forKey: V2ShellPreference.key)
        standard.set(true, forKey: V2ShellPreference.key)
        addTeardownBlock {
            if let savedShell {
                standard.set(savedShell, forKey: V2ShellPreference.key)
            } else {
                standard.removeObject(forKey: V2ShellPreference.key)
            }
        }
        for (channel, report, offer) in [
            (NotifierPluginNoticeChannel.stableOnly, Self.capabilities(loaded: "0.30.0", disk: "0.30.0", boot: "a"), NotifierPluginNoticeOffer.update),
            (NotifierPluginNoticeChannel.never, Self.capabilities(loaded: "0.63.0", disk: "0.64.0", boot: "a"), NotifierPluginNoticeOffer.restart),
        ] {
            let suite = "GatewayRestartTests.finishSetupNotice.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            let dashboard = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example")
            let appState = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
                clearSessionPresentationCache: {},
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            appState.setNotifierPluginNoticeChannel(channel)
            appState.dashboardsFinishingSetup = [dashboard.id]
            appState.applyNotifierPluginReport(report)
            XCTAssertEqual(appState.notifierPlugin.noticeOffer(finishSetupOffersPlugin: false), offer, "\(offer)")
            XCTAssertEqual(appState.notifierPluginNoticeOffer, NotifierPluginNoticeOffer.none, "\(offer)")
            XCTAssertFalse(appState.showsNotifierPluginUpdateNotice, "\(offer)")

            appState.endFinishSetup()
            XCTAssertEqual(appState.notifierPluginNoticeOffer, offer, "\(offer)")
            XCTAssertTrue(appState.showsNotifierPluginUpdateNotice, "\(offer)")
        }
    }

    func testTheDrawerShellKeepsTheNoticeWhileFinishSetupIsPending() throws {
        // The drawer shell has no Finish setting up card, so nothing else
        // would offer the update or the restart: the notice keeps them.
        let standard = UserDefaults.standard
        let savedShell = standard.object(forKey: V2ShellPreference.key)
        standard.set(false, forKey: V2ShellPreference.key)
        addTeardownBlock {
            if let savedShell {
                standard.set(savedShell, forKey: V2ShellPreference.key)
            } else {
                standard.removeObject(forKey: V2ShellPreference.key)
            }
        }
        let suite = "GatewayRestartTests.drawerNotice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.setNotifierPluginNoticeChannel(.never)
        appState.dashboardsFinishingSetup = [dashboard.id]
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.64.0", boot: "a"))
        XCTAssertEqual(appState.notifierPluginNoticeOffer, .restart)
        XCTAssertTrue(appState.showsNotifierPluginUpdateNotice)
    }

    func testEachReportSaysWhetherTheHostManagesThePlugin() throws {
        let suite = "GatewayRestartTests.managed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        var managed = Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a")
        managed["managed"] = true
        managed["managed_by"] = "Family farm"
        addTeardownBlock { PluginUpdateAsk.setActive(managedBy: nil) }
        appState.applyNotifierPluginReport(managed)
        XCTAssertEqual(appState.notifierPlugin.managedBy, "Family farm")
        XCTAssertFalse(appState.notifierPlugin.updateAvailable)
        XCTAssertFalse(appState.showsNotifierPluginUpdateNotice)
        // A screen that would ask for the update for a missing feature says
        // who keeps the plugin up to date instead.
        let ask = "Update the Conduit plugin on your Hermes host to use this."
        XCTAssertEqual(PluginUpdateAsk.text(ask),
                       "The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        XCTAssertEqual(PluginUpdateAsk.title("Plugin update needed"), "Not on this host")
        // What became of the user's action stays.
        XCTAssertEqual(PluginUpdateAsk.text(ask, then: "This one wasn't kept."),
                       "The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date. This one wasn't kept.")
        // A live voice's reason from Shared/ (the Watch's code too) is reworded here.
        let missing = "Install or update the Hermes notifier plugin on your Hermes server."
        XCTAssertEqual(PluginUpdateAsk.reason(missing),
                       "The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        XCTAssertEqual(PluginUpdateAsk.reason("Grok isn't signed in."), "Grok isn't signed in.")
        // Local Live's session words, and a call watch's note for the live model.
        XCTAssertEqual(PluginUpdateAsk.reason(LocalLiveProtocol.pluginMissingReason),
                       "The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        XCTAssertEqual(VoiceCallbackAvailability.unsupported.refusal,
                       "Hermes can't call the user yet: the Conduit plugin on their Hermes host doesn't have this, and Family farm keeps the plugin up to date, so there's nothing for them to update.")
        // The Watch says the same, from the context the iPhone shares.
        let context = WatchPhoneContext(pluginAsk: PluginUpdateAsk.managedAsk)
        XCTAssertEqual(WatchPhoneContext.decode(context.encoded())?.pluginAsk,
                       "The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        // A Watch call keeps the ask of the host it began on: after the
        // iPhone switched dashboards, the new host's keeper isn't this
        // call's (issue 2066).
        let began = WatchPhoneContext(activeDashboardID: "A", pluginAsk: nil)
        let switched = WatchPhoneContext(activeDashboardID: "B", pluginAsk: PluginUpdateAsk.managedAsk)
        XCTAssertNil(WatchPhoneContext.pluginAsk(forCallBegunUnder: began, now: switched))
        let managedLater = WatchPhoneContext(activeDashboardID: "A", pluginAsk: PluginUpdateAsk.managedAsk)
        XCTAssertEqual(WatchPhoneContext.pluginAsk(forCallBegunUnder: began, now: managedLater), PluginUpdateAsk.managedAsk,
                       "the same host's newer word counts")
        XCTAssertEqual(WatchPhoneContext.pluginAsk(forCallBegunUnder: nil, now: switched), PluginUpdateAsk.managedAsk)
        // What else the ask said (sharing paused, the version needed) leads.
        XCTAssertEqual(PluginUpdateAsk.text(ask, lead: "Sharing is paused."),
                       "Sharing is paused. The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        // So does an answer a room's files or reply sources couldn't read, and a Watch broker line keeps what failed.
        XCTAssertEqual(GroupRoomFilesClient.Failure.malformed.errorDescription,
                       "The host's answer couldn't be read. Try again in a moment. Family farm keeps the plugin up to date.")
        XCTAssertEqual(ReplySourcesClient.Failure.malformed.errorDescription,
                       "The host's answer couldn't be read. Try again in a moment. Family farm keeps the plugin up to date.")
        XCTAssertEqual(GPTLiveSession.voiceNote(requested: "marin", applied: nil),
                       "The Conduit plugin on your Hermes server didn't confirm the voice you chose. The Conduit plugin on this host doesn't have this yet. Family farm keeps the plugin up to date.")
        // Location sharing bound to another dashboard is worded with that host's manager.
        XCTAssertEqual(LocationSyncPause.pluginMissing.message(managedBy: nil),
                       "Paused: update the Conduit plugin on this host to share your location.")
        XCTAssertEqual(LocationSyncPause.pluginMissing.message(managedBy: "Barn"),
                       "Sharing is paused. The Conduit plugin on this host doesn't have this yet. Barn keeps the plugin up to date.")
        // Health and phone pauses too, and AppState answers for the bound dashboard.
        XCTAssertEqual(HealthSyncPause.pluginMissing.message(managedBy: "Barn"),
                       "Sharing is paused. The Conduit plugin on this host doesn't have this yet. Barn keeps the plugin up to date.")
        XCTAssertEqual(appState.pluginManagedBy(forDashboard: appState.activeDashboardID), "Family farm")
        let other = UUID()
        XCTAssertNil(appState.pluginManagedBy(forDashboard: other))
        NotifierPluginStatus.Remembered.remember("Barn", for: other, in: defaults)
        XCTAssertEqual(appState.pluginManagedBy(forDashboard: other), "Barn")
        // A takeover's unexpected answer keeps the retry and names who updates the plugin.
        XCTAssertEqual(AppState.chatTakeoverFailureMessage(ChatTakeoverError.malformed),
                       "The Conduit notifier plugin gave an unexpected answer. Try again in a moment. Family farm keeps the plugin up to date.")
        // A report without it: the host no longer manages the plugin.
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a"))
        XCTAssertNil(appState.notifierPlugin.managedBy)
        XCTAssertEqual(PluginUpdateAsk.text(ask), ask)
        XCTAssertEqual(PluginUpdateAsk.text(ask, then: "This one wasn't kept."), ask)
        XCTAssertEqual(PluginUpdateAsk.text(ask, lead: "Sharing is paused."), ask)
        XCTAssertTrue(VoiceCallbackAvailability.unsupported.refusal.contains("needs an update"))
        XCTAssertNil(PluginUpdateAsk.managedAsk)
        XCTAssertEqual(AppState.chatTakeoverFailureMessage(ChatTakeoverError.malformed),
                       "The Conduit notifier plugin gave an unexpected answer. Update it on your Hermes host and try again.")
        XCTAssertEqual(GroupRoomFilesClient.Failure.malformed.errorDescription,
                       "The host's answer couldn't be read. Update the Conduit plugin and try again.")
        XCTAssertEqual(PluginUpdateAsk.title("Plugin update needed"), "Plugin update needed")
    }

    /// From launch, before the host's status is read, screens word the ask
    /// for the manager the active host last reported.
    func testTheRememberedManagerWordsTheAskFromLaunch() throws {
        let suite = "GatewayRestartTests.managedLaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        addTeardownBlock { PluginUpdateAsk.setActive(managedBy: nil) }
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        NotifierPluginStatus.Remembered.remember("Family farm", for: dashboard.id, in: defaults)
        PluginUpdateAsk.setActive(managedBy: nil)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        )
        XCTAssertEqual(appState.notifierPlugin.state, .unknown)
        XCTAssertTrue(PluginUpdateAsk.isManaged)
        XCTAssertEqual(PluginUpdateAsk.title("Plugin update needed"), "Not on this host")
    }

    func testTheSavedNoticeChoiceHoldsFromLaunch() throws {
        let suite = "GatewayRestartTests.noticeChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NotifierPluginNoticeChannel.never.rawValue, forKey: NotifierPluginNoticeChannel.key)
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        // Before any refresh has read where Conduit came from.
        XCTAssertEqual(appState.notifierPluginNoticeChannel, .never)
        XCTAssertFalse(appState.notifierPlugin.asksToUpdate)
        XCTAssertFalse(appState.notifierPlugin.followsMain)
    }

    func testOtherNoticeChoicesKeepTheirFinishSetupText() {
        var status = NotifierPluginStatus()
        status.state = .reported(version: "9.1.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "9.1.0", restartNeeded: false, bootID: nil)
        status.latestVersion = "9.2.0"
        status.stableVersion = "9.1.0"
        status.archivedVersion = nil
        status.followsMain = false
        // Stable versions only: a newer plugin on main waits unasked, and
        // the row still reads as up to date, as before Never.
        XCTAssertTrue(status.updateAvailable)
        XCTAssertEqual(FinishSetupStatus.plugin(status, updating: false), .done)
        XCTAssertEqual(FinishSetupStatus.pluginDoneNote(status), .upToDate)
        XCTAssertEqual(status.noticeDismissalVersion, status.noticeVersion)

        // A restart's "Not now" belongs to the version on disk here too, so
        // a later update's restart asks again.
        status.state = .reported(version: "9.2.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "9.1.0", restartNeeded: true, bootID: nil)
        XCTAssertEqual(status.noticeOffer(finishSetupOffersPlugin: false), .restart)
        XCTAssertEqual(status.noticeDismissalVersion, "9.2.0")
        status.state = .reported(version: "9.3.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        XCTAssertEqual(status.noticeDismissalVersion, "9.3.0")
    }

    func testAnAppStoreBuildAsksUpToThePluginItWasArchivedWith() {
        var status = NotifierPluginStatus()
        status.state = .reported(version: "1.0.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "1.0.0", restartNeeded: false, bootID: nil)
        status.latestVersion = "1.3.0"
        status.followsMain = false
        status.archivedVersion = "1.1.0"
        status.stableVersion = "0.51.6"
        // An old stable line doesn't hold back what the build was cut with.
        XCTAssertEqual(status.noticeVersion, "1.1.0")
        XCTAssertTrue(status.updateRecommended)

        // channels.yaml can raise it between builds.
        status.stableVersion = "1.2.0"
        XCTAssertEqual(status.noticeVersion, "1.2.0")

        // GitHub out of reach: the archived version still stands.
        status.stableVersion = nil
        status.latestVersion = nil
        XCTAssertEqual(status.offeredVersion, "1.1.0")
        XCTAssertEqual(status.noticeVersion, "1.1.0")
        XCTAssertTrue(status.updateRecommended)

        // Up to date with the archive: no notice.
        status.stableVersion = nil
        status.state = .reported(version: "1.1.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.runtime = NotifierPluginStatus.Runtime(loadedVersion: "1.1.0", restartNeeded: false, bootID: nil)
        XCTAssertFalse(status.updateRecommended)
    }

    func testStableVersionsOnlyIsTheDefault() throws {
        let suite = "GatewayRestartTests.defaultChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(NotifierPluginNoticeChannel.load(from: defaults), .stableOnly)
        // Automatic, which asked TestFlight builds for every version, is gone:
        // whoever had it saved hears about stable versions now.
        defaults.set("automatic", forKey: NotifierPluginNoticeChannel.key)
        XCTAssertEqual(NotifierPluginNoticeChannel.load(from: defaults), .stableOnly)
        defaults.set(NotifierPluginNoticeChannel.everyVersion.rawValue, forKey: NotifierPluginNoticeChannel.key)
        XCTAssertEqual(NotifierPluginNoticeChannel.load(from: defaults), .everyVersion)
    }

    func testOnlyEveryNewVersionFollowsMain() {
        XCTAssertTrue(NotifierPluginNoticeChannel.everyVersion.followsMain)
        XCTAssertFalse(NotifierPluginNoticeChannel.stableOnly.followsMain)
        XCTAssertFalse(NotifierPluginNoticeChannel.never.followsMain)
        XCTAssertFalse(NotifierPluginNoticeChannel.never.asksToUpdate)
        XCTAssertTrue(NotifierPluginNoticeChannel.stableOnly.asksToUpdate)
    }

    func testAHostKeepsWhichPluginVersionsItInstalls() {
        typealias Channel = NotifierPluginHostChannel
        func read(_ channel: [String: Any]?) -> Channel? {
            var response: [String: Any] = ["ok": true]
            response["update_channel"] = channel
            return Channel(from: response)
        }
        XCTAssertNil(read(nil), "an older plugin, or a host Hermes updates another way")
        XCTAssertEqual(read(["channel": NSNull(), "version": NSNull()]), .unset)
        XCTAssertEqual(read(["channel": "latest", "version": NSNull()]), .latest)
        XCTAssertEqual(read(["channel": "stable", "version": "0.341.0"]), .stable(version: "0.341.0"))
        XCTAssertNil(read(["channel": "stable"]))
        XCTAssertNil(read(["channel": "beta"]))

        // Nothing chosen there: it gets this iPhone's choice, Never's included.
        XCTAssertEqual(Channel.unset.change(to: .stableOnly, untold: false, stable: "0.341.0"), .stable(version: "0.341.0"))
        XCTAssertEqual(Channel.unset.change(to: .never, untold: false, stable: "0.341.0"), .stable(version: "0.341.0"))
        XCTAssertEqual(Channel.unset.change(to: .everyVersion, untold: false, stable: "0.341.0"), .latest)
        XCTAssertNil(Channel.unset.change(to: .stableOnly, untold: false, stable: nil), "a build that names no stable version")
        // A newer Conduit moves its version forward, an older one never back.
        XCTAssertEqual(Channel.stable(version: "0.340.0").change(to: .stableOnly, untold: false, stable: "0.341.0"), .stable(version: "0.341.0"))
        XCTAssertNil(Channel.stable(version: "0.341.0").change(to: .stableOnly, untold: true, stable: "0.341.0"))
        XCTAssertNil(Channel.stable(version: "0.342.0").change(to: .stableOnly, untold: true, stable: "0.341.0"))
        // Another device's choice stands until one is made here.
        XCTAssertNil(Channel.latest.change(to: .stableOnly, untold: false, stable: "0.341.0"))
        XCTAssertEqual(Channel.latest.change(to: .stableOnly, untold: true, stable: "0.341.0"), .stable(version: "0.341.0"))
        XCTAssertNil(Channel.stable(version: "0.341.0").change(to: .everyVersion, untold: false, stable: "0.341.0"))
        XCTAssertEqual(Channel.stable(version: "0.341.0").change(to: .everyVersion, untold: true, stable: "0.341.0"), .latest)
        XCTAssertNil(Channel.latest.change(to: .everyVersion, untold: true, stable: "0.341.0"))
    }

    func testAHostOnStableIsOfferedOnlyItsStableVersion() {
        var status = NotifierPluginStatus(latestVersion: "0.345.0", stableVersion: "0.341.0", followsMain: false)
        status.archivedVersion = "0.340.0"
        func runs(_ version: String) {
            status.state = .reported(version: version, capabilities: Set(NotifierPluginStatus.usedCapabilities))
            status.runtime = NotifierPluginStatus.Runtime(loadedVersion: version, restartNeeded: false, bootID: nil)
        }
        XCTAssertEqual(status.stableVersionToHold, "0.341.0")
        runs("0.340.0")
        XCTAssertEqual(status.offeredVersion, "0.345.0", "a host that keeps no choice")

        // Not told yet: an update asked for now stops at the stable version too.
        status.hostChannel = .unset
        XCTAssertEqual(status.heldVersion, "0.341.0")
        status.followsMain = true
        XCTAssertNil(status.heldVersion)
        status.followsMain = false

        status.hostChannel = .stable(version: "0.341.0")
        XCTAssertEqual(status.offeredVersion, "0.341.0")
        XCTAssertEqual(status.noticeVersion, "0.341.0")
        XCTAssertTrue(status.updateAvailable)
        XCTAssertTrue(status.updateRecommended)
        XCTAssertEqual(status.shownChannel(for: .everyVersion), .stableOnly)
        XCTAssertEqual(status.shownChannel(for: .never), .never)
        for version in ["0.341.0", "0.345.0"] {
            runs(version)
            XCTAssertFalse(status.updateAvailable, version)
            XCTAssertFalse(status.updateRecommended, version)
        }

        // Another device picked every version for this host.
        status.hostChannel = .latest
        runs("0.341.0")
        XCTAssertEqual(status.noticeVersion, "0.345.0")
        XCTAssertTrue(status.updateRecommended)
        XCTAssertEqual(status.shownChannel(for: .stableOnly), .everyVersion)

        status.archivedVersion = nil
        XCTAssertNil(status.stableVersionToHold)
    }

    func testAPickedChannelReachesEverySavedDashboardOnce() async throws {
        let suite = "GatewayRestartTests.hostChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let here = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example")
        let away = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://home.example")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [here, away]),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        var status = NotifierPluginStatus(latestVersion: "0.345.0")
        status.archivedVersion = "0.341.0"
        status.hostChannel = .unset
        var told: [[String: String]] = []
        func tell(_ dashboard: SavedDashboard, reached: Bool = true) async -> NotifierPluginHostChannel? {
            await appState.tellNotifierPluginChannel(status, dashboardID: dashboard.id) { body in
                guard reached else { throw URLError(.timedOut) }
                told.append(body.compactMapValues { $0 as? String })
                return ["ok": true, "update_channel": body]
            }
        }

        // The default holds a host that has no choice yet, with nothing picked.
        let first = await tell(here)
        XCTAssertEqual(first, .stable(version: "0.341.0"))
        XCTAssertEqual(told, [["channel": "stable", "version": "0.341.0"]])

        status.hostChannel = .stable(version: "0.341.0")
        appState.setNotifierPluginNoticeChannel(.everyVersion)
        XCTAssertEqual(appState.dashboardsUntoldPluginChannel, [here.id, away.id])
        let unreached = await tell(here, reached: false)
        XCTAssertNil(unreached)
        XCTAssertTrue(appState.dashboardsUntoldPluginChannel.contains(here.id), "it's told at the next read")
        let reached = await tell(here)
        XCTAssertEqual(reached, .latest)
        XCTAssertEqual(appState.dashboardsUntoldPluginChannel, [away.id])

        // Another device put this host back on stable: that stands here.
        told = []
        let again = await tell(here)
        XCTAssertNil(again)
        XCTAssertEqual(told, [])
        let other = await tell(away)
        XCTAssertEqual(other, .latest)
        XCTAssertEqual(appState.dashboardsUntoldPluginChannel, [])

        // A managed host updates its own plugin.
        appState.setNotifierPluginNoticeChannel(.stableOnly)
        status.managedBy = ""
        let managed = await tell(here)
        XCTAssertNil(managed)

        // Changed back while the first change was on its way: the host ends
        // on the last choice, though it had that one when both were made.
        status.managedBy = nil
        status.hostChannel = .latest
        appState.setNotifierPluginNoticeChannel(.stableOnly)
        told = []
        let last = await appState.tellNotifierPluginChannel(status, dashboardID: here.id) { body in
            told.append(body.compactMapValues { $0 as? String })
            if told.count == 1 {
                appState.setNotifierPluginNoticeChannel(.everyVersion)
                let meanwhile = await tell(here)
                XCTAssertNil(meanwhile, "one change at a time")
                XCTAssertTrue(appState.dashboardsUntoldPluginChannel.contains(here.id))
            }
            return ["ok": true, "update_channel": body]
        }
        XCTAssertEqual(last, .latest)
        XCTAssertEqual(told, [["channel": "stable", "version": "0.341.0"], ["channel": "latest"]])
        XCTAssertFalse(appState.dashboardsUntoldPluginChannel.contains(here.id))
    }

    func testTheStableVersionIsReadFromChannelsYAML() {
        let read = NotifierPluginLatestVersion.stableVersion(fromChannelsYAML:)
        XCTAssertEqual(read("# comment\nstable: 0.50.1  # raised for 2.1\n"), "0.50.1")
        XCTAssertNil(read("version: 0.50.1\n"))
        XCTAssertNil(read("stable: main\n"))
    }

    func testTheLatestPluginVersionIsReadFromPluginYAML() {
        let read = NotifierPluginLatestVersion.version(fromPluginYAML:)
        XCTAssertEqual(read("name: conduit_push\nmanifest_version: 1\nversion: 0.44.0\n"), "0.44.0")
        XCTAssertEqual(read("version: \"0.44.1\"  # next\n"), "0.44.1")
        XCTAssertEqual(read("  version: 0.44.2\n"), "0.44.2")
        XCTAssertNil(read("manifest_version: 1\n"))
        XCTAssertNil(read("version: main\n"))
    }

    func testTheLatestPluginVersionIsAskedAtMostHourly() async throws {
        let suite = "plugin-latest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var asked = 0
        let fetch: (URL) async throws -> (Data, URLResponse) = { url in
            if url == NotifierPluginLatestVersion.url { asked += 1 }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            let text = url == NotifierPluginLatestVersion.channelsURL ? "stable: 0.48.0\n" : "version: 0.50.0\n"
            return (Data(text.utf8), response)
        }
        let start = Date()
        let first = await NotifierPluginLatestVersion.refresh(defaults: defaults, now: start, fetch: fetch)
        XCTAssertEqual(first, NotifierPluginLatestVersion.Answer(latest: "0.50.0", stable: "0.48.0"))
        XCTAssertEqual(NotifierPluginLatestVersion.cached(in: defaults), "0.50.0")
        XCTAssertEqual(NotifierPluginLatestVersion.cachedStable(in: defaults), "0.48.0")
        let soon = await NotifierPluginLatestVersion.refresh(defaults: defaults, now: start.addingTimeInterval(60), fetch: fetch)
        XCTAssertNil(soon)
        XCTAssertEqual(asked, 1)
        let later = await NotifierPluginLatestVersion.refresh(defaults: defaults, now: start.addingTimeInterval(3_700), fetch: fetch)
        XCTAssertEqual(later?.latest, "0.50.0")
        XCTAssertEqual(asked, 2)

        let missing: (URL) async throws -> (Data, URLResponse) = { url in
            if url == NotifierPluginLatestVersion.url { asked += 1 }
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)))
        }
        let failed = await NotifierPluginLatestVersion.refresh(defaults: defaults, now: start.addingTimeInterval(9_000), fetch: missing)
        XCTAssertEqual(failed, NotifierPluginLatestVersion.Answer(latest: nil, stable: nil))
        XCTAssertEqual(NotifierPluginLatestVersion.cached(in: defaults), "0.50.0")
        XCTAssertEqual(NotifierPluginLatestVersion.cachedStable(in: defaults), "0.48.0")
        // A failed ask waits the interval too.
        _ = await NotifierPluginLatestVersion.refresh(defaults: defaults, now: start.addingTimeInterval(9_060), fetch: missing)
        XCTAssertEqual(asked, 3)
    }

    func testAnOlderPluginReportsNoRuntime() {
        XCTAssertNil(NotifierPluginStatus.runtime(from: ["ok": true, "version": "0.23.0", "capabilities": []]))
    }

    func testARuntimeSaysWhenTheHostKeepsDisbandedRoomsChats() {
        let base: [String: Any] = ["ok": true, "version": "0.165.0", "loaded_version": "0.165.0", "capabilities": []]
        XCTAssertEqual(NotifierPluginStatus.runtime(from: base)?.roomChatsKept, false)
        var kept = base
        kept["room_chats_kept"] = true
        XCTAssertEqual(NotifierPluginStatus.runtime(from: kept)?.roomChatsKept, true)
    }

    /// Plugin 0.193.6: a password sign-in with no signing secret ends at
    /// every dashboard restart. Kept per dashboard across launches, so the
    /// sign-in screen, which asks once the session is gone, can say why.
    func testASignInThatEndsOnRestartIsRememberedAndExplained() throws {
        let base: [String: Any] = ["ok": true, "version": "0.193.6", "loaded_version": "0.193.6", "capabilities": []]
        XCTAssertEqual(NotifierPluginStatus.runtime(from: base)?.signInEndsOnRestart, false)
        var ends = base
        ends["sign_in_ends_on_restart"] = true
        XCTAssertEqual(NotifierPluginStatus.runtime(from: ends)?.signInEndsOnRestart, true)

        let suite = "sign-in-ends-on-restart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dashboard = UUID()
        let other = UUID()
        typealias Remembered = NotifierPluginStatus.Remembered
        Remembered.remember(signInEndsOnRestart: true, for: dashboard, in: defaults)
        XCTAssertTrue(Remembered.signInEndsOnRestart(for: dashboard, in: defaults))
        XCTAssertFalse(Remembered.signInEndsOnRestart(for: other, in: defaults))
        XCTAssertFalse(Remembered.signInEndsOnRestart(for: nil, in: defaults))

        // The expired sign-in says why on that dashboard; other failures stay.
        XCTAssertEqual(AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: true), .signInEndsOnRestart)
        XCTAssertEqual(AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: false), .signInExpired)
        // A native sign-in or session token isn't kept by the password secret.
        XCTAssertEqual(
            AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: true, nativeSignIn: true),
            .signInExpired
        )
        let rateLimited = ConnectionFailurePresentation.presenting(.rateLimited)
        XCTAssertEqual(AppState.signInRequiredPresentation(rateLimited, endsOnRestart: true), rateLimited)
        XCTAssertTrue(ConnectionFailurePresentation.signInEndsOnRestart.asksToSignInAgain)

        // Why (issue 3662): an unusable HERMES_DASHBOARD_BASIC_AUTH_SECRET,
        // which Hermes uses over config.yaml, names the variable instead.
        XCTAssertNil(NotifierPluginStatus.runtime(from: ends)?.signInEndsOnRestartReason, "an older plugin says no reason")
        var fromEnvironment = ends
        fromEnvironment["sign_in_ends_on_restart_reason"] = "env"
        XCTAssertEqual(NotifierPluginStatus.runtime(from: fromEnvironment)?.signInEndsOnRestartReason, "env")
        var reasonOnly = base
        reasonOnly["sign_in_ends_on_restart_reason"] = "env"
        XCTAssertNil(NotifierPluginStatus.runtime(from: reasonOnly)?.signInEndsOnRestartReason, "no reason when sign-ins don't end")
        XCTAssertNil(Remembered.signInEndsOnRestartReason(for: dashboard, in: defaults))
        Remembered.remember(signInEndsOnRestart: true, reason: "env", for: dashboard, in: defaults)
        XCTAssertEqual(Remembered.signInEndsOnRestartReason(for: dashboard, in: defaults), "env")
        XCTAssertNil(Remembered.signInEndsOnRestartReason(for: other, in: defaults))
        XCTAssertEqual(
            AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: true, reason: "env"),
            .signInEndsOnRestartFromEnvironment
        )
        XCTAssertEqual(
            AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: true, reason: "unsaved"),
            .signInEndsOnRestart
        )
        XCTAssertEqual(
            AppState.signInRequiredPresentation(.signInExpired, endsOnRestart: true, reason: "env", nativeSignIn: true),
            .signInExpired
        )
        let environmentNote = ConnectionFailurePresentation.signInEndsOnRestartFromEnvironment.message
        XCTAssertTrue(environmentNote.contains("HERMES_DASHBOARD_BASIC_AUTH_SECRET"), environmentNote)
        XCTAssertFalse(environmentNote.contains("dashboard.basic_auth.secret"), environmentNote)
        XCTAssertTrue(ConnectionFailurePresentation.signInEndsOnRestartFromEnvironment.asksToSignInAgain)
        Remembered.remember(signInEndsOnRestart: true, reason: "unsaved", for: dashboard, in: defaults)
        XCTAssertEqual(Remembered.signInEndsOnRestartReason(for: dashboard, in: defaults), "unsaved")

        // A secret set since: the next report forgets it, and its reason.
        Remembered.remember(signInEndsOnRestart: false, for: dashboard, in: defaults)
        XCTAssertNil(Remembered.signInEndsOnRestartReason(for: dashboard, in: defaults))
        XCTAssertFalse(Remembered.signInEndsOnRestart(for: dashboard, in: defaults))
    }

    func testARuntimeListsWhatThePluginCantDoOnThisHermes() {
        // Notifier issue 834: only the host's log said it before.
        let base: [String: Any] = ["ok": true, "version": "0.177.16", "loaded_version": "0.177.16", "capabilities": []]
        XCTAssertEqual(NotifierPluginStatus.runtime(from: base)?.degraded, [])
        var limited = base
        limited["degraded"] = ["workspace-files", 7, "workstream-recovery", "a-later-one", "workspace-files"]
        let codes = NotifierPluginStatus.runtime(from: limited)?.degraded ?? []
        XCTAssertEqual(codes, ["workspace-files", "workstream-recovery", "a-later-one"])
        let lines = codes.map(NotifierPluginStatus.degradedText)
        XCTAssertEqual(Set(lines).count, 3)
        XCTAssertTrue(lines[2].contains("a-later-one"), "a code this build doesn't know is shown by its code")
        limited["degraded"] = "workspace-files"
        XCTAssertEqual(NotifierPluginStatus.runtime(from: limited)?.degraded, [])
    }

    func testProfilePairingOwner() {
        XCTAssertEqual(PushNotificationService.profilePairing(status: ["paired": false], installationID: "i1"), .unpaired)
        XCTAssertEqual(PushNotificationService.profilePairing(status: ["paired": true, "installation_id": "i1"], installationID: "i1"), .thisDevice)
        XCTAssertEqual(PushNotificationService.profilePairing(status: ["paired": true, "installation_id": "i2"], installationID: "i1"), .otherDevice)
    }

    /// Issue 2758: the status names this device's own pairing, and lists
    /// every device the profile notifies, the main one first.
    func testProfileStatusAsksForThisDevicesPairing() {
        let id = "11111111-1111-4111-8111-111111111111"
        XCTAssertEqual(PushNotificationService.e2eStatusPath(profile: "default", installationID: id),
                       "/api/plugins/conduit_push/e2e?installation_id=\(id)")
        XCTAssertEqual(PushNotificationService.e2eStatusPath(profile: "atlas", installationID: id),
                       "/api/plugins/conduit_push/e2e?profile=atlas&installation_id=\(id)")
        XCTAssertEqual(PushNotificationService.e2eStatusPath(profile: "atlas", installationID: nil),
                       "/api/plugins/conduit_push/e2e?profile=atlas")
        let status: [String: Any] = ["paired": true, "installation_id": id, "devices": [
            ["installation_id": "22222222-2222-4222-8222-222222222222", "device_name": "iPhone", "main": true],
            ["installation_id": id, "device_name": "  ", "main": false, "relay_rejected": true],
            ["device_name": "no id"],
        ]]
        XCTAssertEqual(PushNotificationService.pairedDevices(status: status), [
            .init(installationID: "22222222-2222-4222-8222-222222222222", name: "iPhone", isMain: true, relayRejected: false),
            .init(installationID: id, name: nil, isMain: false, relayRejected: true),
        ])
        XCTAssertEqual(PushNotificationService.profilePairing(status: status, installationID: id), .thisDevice)
        XCTAssertEqual(PushNotificationService.pairedDevices(status: ["paired": false, "devices": status["devices"]!]), [],
                       "an unpaired profile notifies nothing")
        XCTAssertEqual(PushNotificationService.pairedDevices(status: ["paired": true, "installation_id": id]), [],
                       "an older plugin lists none")
        let left = [["installation_id": id, "device_name": "iPad", "main": true]]
        XCTAssertEqual(PushNotificationService.changedDevices(response: ["ok": true, "devices": left]),
                       [.init(installationID: id, name: "iPad", isMain: true, relayRejected: false)])
        XCTAssertEqual(PushNotificationService.changedDevices(response: ["ok": true, "devices": [[String: Any]]()]), [],
                       "removing the last device leaves none")
        XCTAssertNil(PushNotificationService.changedDevices(response: ["ok": false, "error": "not paired"]),
                     "a refusal is never an empty list")
        XCTAssertNil(PushNotificationService.changedDevices(response: ["ok": true]), "a success names what's left")
    }

    // MARK: - Updater

    func testUpdateRestartsTheGatewayThenTheDashboard() async {
        let host = PluginHost()
        host.capabilities = [
            Self.capabilities(loaded: "0.24.0", disk: "0.25.0", boot: "old"),
            Self.capabilities(loaded: "0.25.0", disk: "0.25.0", boot: "new"),
        ]
        var steps: [NotifierPluginUpdateState] = []
        let outcome = await host.updater().run { steps.append($0) }
        XCTAssertEqual(outcome, .updated(version: "0.25.0"))
        XCTAssertEqual(host.calls.filter { $0.hasPrefix("POST") }, [
            "POST \(NotifierPluginUpdater.updatePath)",
            "POST \(GatewayRestarter.restartPath)",
            "POST \(NotifierPluginUpdater.selfRestartPath)",
        ])
        XCTAssertEqual(steps.first, .updating(.downloading))
        XCTAssertTrue(steps.contains(.updating(.restartingDashboard)))
    }

    func testAMissingPluginIsInstalled() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: "Plugin 'conduit_push' was not found under /home/h/.hermes/plugins.")
        host.capabilities = [Self.capabilities(loaded: "0.25.0", disk: "0.25.0", boot: "b")]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.25.0"))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
        XCTAssertEqual(host.installBody?["identifier"] as? String, NotifierPluginStatus.repository)
        XCTAssertEqual(host.installBody?["enable"] as? Bool, true)
        // A first install is mounted as it lands: no dashboard restart.
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testAPluginHermesDidNotCloneIsReinstalledFromItsSource() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: "Plugin 'conduit_push' has no owned Git checkout; reinstall from its source.")
        host.capabilities = [
            Self.capabilities(loaded: "0.24.0", disk: "0.30.0", boot: "old"),
            Self.capabilities(loaded: "0.30.0", disk: "0.30.0", boot: "new"),
        ]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.30.0"))
        XCTAssertEqual(host.installBody?["identifier"] as? String, NotifierPluginStatus.repository)
        XCTAssertEqual(host.installBody?["force"] as? Bool, true)
    }

    func testAFirstInstallIsNotForced() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: "Plugin 'conduit_push' was not found under /home/h/.hermes/plugins.")
        host.capabilities = [Self.capabilities(loaded: "0.30.0", disk: "0.30.0", boot: "b")]
        _ = await host.updater().run { _ in }
        XCTAssertNil(host.installBody?["force"])
    }

    func testTheDashboardRestartSigningOutSignsInAgain() async {
        let host = PluginHost()
        host.restartSignsOut = true
        host.signInAgainWorks = true
        host.capabilities = [
            Self.capabilities(loaded: "0.24.0", disk: "0.25.0", boot: "old"),
            Self.capabilities(loaded: "0.25.0", disk: "0.25.0", boot: "new"),
        ]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.25.0"))
        XCTAssertEqual(host.signInsAgain, 1)
    }

    func testARefusedSignInEndsTheUpdateWithTheSignInError() async {
        let host = PluginHost()
        host.restartSignsOut = true
        host.signInAgainWorks = false
        host.capabilities = [Self.capabilities(loaded: "0.24.0", disk: "0.25.0", boot: "old")]
        let start = host.clock
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, NotifierPluginUpdater.outcome(forRequestError: DashboardTicketBridgeError.signInRequired))
        XCTAssertEqual(host.signInsAgain, 1)
        // Says so at once instead of waiting out the comeback limit.
        XCTAssertLessThan(host.clock.timeIntervalSince(start), NotifierPluginUpdater.comeBackLimit)
    }

    func testRunningChatsAreWaitedOn() async {
        let host = PluginHost()
        host.capabilities = [
            Self.capabilities(loaded: "0.24.0", disk: "0.25.0", boot: "old"),
            Self.capabilities(loaded: "0.25.0", disk: "0.25.0", boot: "new"),
        ]
        host.selfRestartErrors = [DashboardTicketBridgeError.http(status: 409, detail: "2 chat turns still running on this dashboard")]
        var steps: [NotifierPluginUpdateState] = []
        let outcome = await host.updater().run { steps.append($0) }
        XCTAssertEqual(outcome, .updated(version: "0.25.0"))
        XCTAssertTrue(steps.contains(.updating(.waitingForChats(count: 2))))
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfRestartPath)" }.count, 2)
    }

    func testAPluginWithoutTheRestartRouteAsksForAManualRestart() async {
        let host = PluginHost()
        // The old plugin still serves: no running-version report.
        host.capabilities = [["ok": true, "version": "0.24.0", "capabilities": ["session-takeover"]]]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .needsDashboardRestart(detail: nil))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testADesktopBackendRefusesTheRestart() async {
        let host = PluginHost()
        host.capabilities = [Self.capabilities(loaded: "0.24.0", disk: "0.25.0", boot: "old")]
        host.selfRestartErrors = [DashboardTicketBridgeError.http(status: 501, detail: "Restart Hermes Desktop to finish the update")]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .needsDashboardRestart(detail: "Restart Hermes Desktop to finish the update"))
    }

    func testAHermesWithoutPluginRoutesIsUnsupported() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .unsupported)
        XCTAssertFalse(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
    }

    func testARefusedUpdateFailsWithHermesWords() async {
        let host = PluginHost()
        host.updateResponse = ["ok": false, "consent_required": true, "error": "The update widens what the plugin can do."]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .failed(detail: "The update widens what the plugin can do."))
    }

    func testTheUpdateSlotKeepsOnlyItsOwnDashboardsOutcome() {
        var slot = NotifierPluginUpdateSlot()
        let dashboard = UUID()
        let run = slot.start(on: dashboard)
        XCTAssertEqual(slot.state(on: UUID()), .idle)
        slot.finish(.updated(version: "0.25.0"), run: run, activeDashboardID: dashboard)
        XCTAssertEqual(slot.state(on: dashboard), .updated(version: "0.25.0"))
        let next = slot.start(on: dashboard)
        slot.finish(.updated(version: "0.26.0"), run: next, activeDashboardID: UUID())
        XCTAssertEqual(slot.state(on: dashboard), .idle)
    }

    /// A failure the plugin's report contradicts reads as done: the gateway
    /// restart can take the dashboard, and the job it ran, down with it.
    func testASettledOutcomeBecomesTheUpdateButARunningOneStays() {
        let dashboard = UUID()
        var slot = NotifierPluginUpdateSlot()
        let run = slot.start(on: dashboard)
        slot.settle(as: .updated(version: "0.69.0"))
        XCTAssertEqual(slot.state(on: dashboard), .updating(.downloading))
        slot.finish(.failed(detail: "The plugin is updated, but the gateway didn't restart."), run: run, activeDashboardID: dashboard)
        slot.settle(as: .updated(version: "0.69.0"))
        XCTAssertEqual(slot.state(on: dashboard), .updated(version: "0.69.0"))
        slot.dismiss()
        slot.settle(as: .updated(version: "0.69.0"))
        XCTAssertEqual(slot.state(on: dashboard), .idle)
    }

    func testProgressCountsStepsAndTimesTheRun() {
        XCTAssertEqual(NotifierPluginUpdateStep.downloading.number, 1)
        XCTAssertEqual(NotifierPluginUpdateStep.installing.number, 1)
        XCTAssertEqual(NotifierPluginUpdateStep.restartingGateway(nil).number, 2)
        XCTAssertEqual(NotifierPluginUpdateStep.waitingForChats(count: 2).number, 3)
        XCTAssertEqual(NotifierPluginUpdateStep.restartingDashboard.number, 3)
        // Reconnecting after the host finished is the last step.
        XCTAssertEqual(NotifierPluginUpdateStep.reconnecting.number, NotifierPluginUpdateStep.count)
        var slot = NotifierPluginUpdateSlot()
        XCTAssertNil(slot.startedAt)
        let run = slot.start(on: UUID())
        XCTAssertNotNil(slot.startedAt)
        slot.finish(.idle, run: run, activeDashboardID: nil)
        XCTAssertNil(slot.startedAt)
    }

    func testAFailedUpdateOnAnOldPluginAsksForTheOneTimeManualUpdate() {
        var old = NotifierPluginStatus()
        old.state = .reported(version: "0.23.0", capabilities: ["session-takeover"])
        XCTAssertTrue(old.predatesOneTapUpdate)
        let failed = NotifierPluginUpdateStatusView.row(for: .failed(detail: "not a git repository"), plugin: old)
        XCTAssertEqual(failed?.title, "Update the plugin on the host this once")
        XCTAssertTrue(failed?.detail?.contains("0.23.0") == true)
        XCTAssertTrue(failed?.detail?.contains("not a git repository") == true)
        XCTAssertEqual(NotifierPluginUpdateStatusView.row(for: .unsupported, plugin: old)?.title, "Update the plugin on the host this once")

        // A plugin with one-tap updates keeps the plain error.
        var current = old
        current.runtime = NotifierPluginStatus.Runtime(loadedVersion: "0.24.0", restartNeeded: false, bootID: "b")
        XCTAssertFalse(current.predatesOneTapUpdate)
        XCTAssertEqual(NotifierPluginUpdateStatusView.row(for: .failed(detail: nil), plugin: current)?.title, "Couldn't update the Conduit plugin")
        XCTAssertFalse(NotifierPluginStatus().predatesOneTapUpdate)

        // New files on disk served by the old process: only a restart is left.
        var restartOnly = NotifierPluginStatus()
        restartOnly.state = .reported(version: "0.29.0", capabilities: ["session-takeover"])
        XCTAssertFalse(restartOnly.predatesOneTapUpdate)
        var missing = NotifierPluginStatus()
        missing.state = .predatesCapabilities
        XCTAssertTrue(missing.predatesOneTapUpdate)
        XCTAssertTrue(NotifierPluginUpdateStatusView.row(for: .unsupported, plugin: missing)?.detail?.contains("missing") == true)
    }

    func testADashboardLeftToRestartSaysOnlyTheDashboardIsLeft() {
        // Notifier issue 774: "Restarting the gateway…" then "restart needed" read as a stuck update.
        let plugin = NotifierPluginStatus()
        let plain = NotifierPluginUpdateStatusView.row(for: .needsDashboardRestart(detail: nil), plugin: plugin)
        XCTAssertEqual(plain?.title, "Restart the Hermes dashboard to finish")
        XCTAssertEqual(plain?.detail, "The new plugin is on the host, and only the dashboard still runs the old one. Restart the dashboard on the host once.")
        let hosts = NotifierPluginUpdateStatusView.row(for: .needsDashboardRestart(detail: "Restart Hermes Desktop to finish the update"), plugin: plugin)
        XCTAssertEqual(hosts?.detail, "The gateway restarted and runs the new plugin. Only the dashboard still runs the old one. Restart Hermes Desktop to finish the update")
    }

    func testAHostThatRestartedNothingAsksToRestartHermes() {
        // Notifier issue 1397: a plugin host or Hermes Desktop pulls only (notifier #1396), so the
        // gateway didn't restart either, and the row must not say it did.
        let job: [String: Any] = ["step": "failed", "code": "restart_needed", "restarts_skipped": true,
                                  "detail": "Restart Hermes Desktop to finish the update"]
        let outcome = NotifierPluginUpdater.hostOutcome(job)
        XCTAssertEqual(outcome, .needsDashboardRestart(detail: "Restart Hermes Desktop to finish the update", gatewayRestarted: false))
        let row = NotifierPluginUpdateStatusView.row(for: outcome!, plugin: NotifierPluginStatus())
        XCTAssertEqual(row?.title, "Restart Hermes")
        XCTAssertEqual(row?.detail, "The new plugin is on the host. Hermes needs a restart to use it. Restart Hermes Desktop to finish the update")
        XCTAssertFalse(row?.detail?.contains("gateway restarted") == true)
    }

    private static func capabilities(loaded: String, disk: String, boot: String) -> [String: Any] {
        [
            "ok": true, "version": disk, "loaded_version": loaded, "restart_needed": loaded != disk, "boot_id": boot,
            "capabilities": NotifierPluginStatus.usedCapabilities + ["pairing", NotifierPluginUpdater.selfRestartCapability],
        ]
    }
}

/// A scripted dashboard for the plugin updater.
@MainActor
private final class PluginHost {
    var calls: [String] = []
    var clock = Date(timeIntervalSince1970: 0)
    var updateError: Error?
    var updateResponse: [String: Any] = ["ok": true, "name": "conduit_push", "output": "Updated", "unchanged": false]
    var installBody: [String: Any]?
    var selfRestartErrors: [Error] = []
    /// Answers to the capabilities route in order; the last one repeats.
    var capabilities: [[String: Any]] = []
    /// The host-run update (plugin 0.63+): the job answers in order, the
    /// last one repeating, or the error the start answers with.
    var selfUpdateJobs: [[String: Any]] = []
    var selfUpdateStartError: Error?
    var selfUpdatePaths: [String] = []
    /// The follow's job reads so far, and the ones (counted from 1) that fail
    /// as while the dashboard restarts.
    var selfUpdateReads = 0
    var failingSelfUpdateReads: Set<Int> = []
    /// The dashboard restart signs everyone out, like a host without a
    /// fixed sign-in secret.
    var restartSignsOut = false
    /// The next capabilities read finds the sign-in expired.
    var statusReadSignsOut = false
    /// The dashboard's restart loads the Hermes updated under it: the update pulls again.
    var restartClearsUpdateError = false
    /// Whether signing in again with the saved password works; nil leaves
    /// the updater without a way to sign in again.
    var signInAgainWorks: Bool?
    var signInsAgain = 0
    private var signedIn = true
    private var gatewayPolls = 0

    func updater() -> NotifierPluginUpdater {
        var updater = NotifierPluginUpdater(request: { [unowned self] path, method, body in
            try self.respond(path: path, method: method, body: body)
        })
        if let works = signInAgainWorks {
            updater.renewSignIn = { [unowned self] in
                self.signInsAgain += 1
                if works { self.signedIn = true }
                return works
            }
        }
        updater.sleep = { [unowned self] _ in self.clock += 2 }
        updater.now = { [unowned self] in self.clock }
        return updater
    }

    private func respond(path: String, method: String, body: [String: Any]?) throws -> [String: Any] {
        calls.append("\(method) \(path.split(separator: "?").first.map(String.init) ?? path)")
        if statusReadSignsOut, path == NotifierPluginStatus.path {
            statusReadSignsOut = false
            signedIn = false
        }
        guard signedIn else { throw DashboardTicketBridgeError.signInRequired }
        if path.hasPrefix(NotifierPluginUpdater.selfUpdatePath) {
            selfUpdatePaths.append(path)
            if method == "POST", let selfUpdateStartError { throw selfUpdateStartError }
            if method == "GET" {
                selfUpdateReads += 1
                if failingSelfUpdateReads.contains(selfUpdateReads) {
                    throw DashboardTicketBridgeError.http(status: 0, detail: "")
                }
            }
            guard let first = selfUpdateJobs.first else { throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found") }
            if selfUpdateJobs.count > 1 { selfUpdateJobs.removeFirst() }
            return ["ok": true, "job": first]
        }
        switch path {
        case NotifierPluginUpdater.updatePath:
            if let updateError { throw updateError }
            return updateResponse
        case NotifierPluginUpdater.installPath:
            installBody = body
            return ["ok": true, "name": "conduit_push"]
        case GatewayRestarter.restartPath:
            return ["ok": true, "pid": 99, "name": "gateway-restart"]
        case GatewayRestarter.actionStatusPath:
            return ["running": false, "exit_code": 0, "lines": []]
        case GatewayRestarter.statusPath:
            gatewayPolls += 1
            return ["gateway_running": true, "gateway_state": "running"]
        case NotifierPluginUpdater.selfRestartPath:
            if !selfRestartErrors.isEmpty { throw selfRestartErrors.removeFirst() }
            if restartSignsOut { signedIn = false }
            if restartClearsUpdateError { updateError = nil }
            return ["ok": true, "restarting": true]
        case NotifierPluginStatus.path:
            guard let first = capabilities.first else {
                throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
            }
            if capabilities.count > 1 { capabilities.removeFirst() }
            return first
        default:
            XCTFail("unexpected request \(method) \(path)")
            throw DashboardTicketBridgeError.http(status: 404, detail: "")
        }
    }
}

/// What each plugin version brings (NotifierPluginChangelog.swift) and the
/// update the host runs on its own (plugin 0.63+).
@MainActor
extension GatewayRestartTests {
    private static let changelog = """
    # Conduit plugin changelog

    - `## <version> (<YYYY-MM-DD>)`: the version.
      ### Fixes is not a heading here.

    ## 0.63.0 (2026-10-23)

    ### New and improved
    - The host runs the whole update,
      and notifies.

    ## 0.62.0 (2026-10-22)

    ### Security
    - Room turns stay out of memory.

    ## 0.61.3 (2026-10-22)

    ### Fixes
    - Pulse reads keys in scope.

    ### New and improved
    - Something new.
    """

    func testTheChangelogIsReadWithWrappedLines() throws {
        let log = try XCTUnwrap(NotifierPluginChangelog(markdown: Self.changelog))
        XCTAssertEqual(log.entries.map(\.version), ["0.63.0", "0.62.0", "0.61.3"])
        XCTAssertEqual(log.entries[0].changes.map(\.text), ["The host runs the whole update, and notifies."])
        XCTAssertEqual(log.entries[2].changes.map(\.kind), [.fixes, .new])
        let day = try XCTUnwrap(log.released("0.62.0"))
        XCTAssertEqual(day, Date(timeIntervalSince1970: 1_792_627_200))
        XCTAssertNil(NotifierPluginChangelog(markdown: "version: 0.50.0\n"))
    }

    func testAnUpdateShowsSecurityFixesFirstFromAfterTheInstalledVersion() throws {
        let log = try XCTUnwrap(NotifierPluginChangelog(markdown: Self.changelog))
        let changes = log.updateChanges(after: "0.61.3", through: "0.63.0")
        XCTAssertEqual(changes.map(\.version), ["0.62.0", "0.63.0"])
        XCTAssertEqual(changes.first?.kind, .security)
        XCTAssertEqual(log.updateChanges(after: nil, through: "0.62.0").map(\.kind), [.security, .fixes, .new])
        XCTAssertTrue(log.updateChanges(after: "0.63.0", through: "0.63.0").isEmpty)

        var status = NotifierPluginStatus()
        status.state = .reported(version: "0.61.3", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        status.latestVersion = "0.63.0"
        let notes = try XCTUnwrap(NotifierPluginReleaseNotes(changelog: log, status: status))
        XCTAssertEqual(notes.version, "0.63.0")
        XCTAssertTrue(notes.hasSecurityFixes)
        XCTAssertNotNil(notes.released)
        XCTAssertNil(NotifierPluginReleaseNotes(changelog: nil, status: status))
    }

    func testTheHostRunsTheUpdateAndConduitFollowsIt() async {
        let host = PluginHost()
        host.selfUpdateJobs = [
            ["id": "j1", "step": "downloading"],
            ["id": "j1", "step": "waiting_for_chats", "running_chats": 2],
            ["id": "j1", "step": "restarting_dashboard"],
            ["id": "j1", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.capabilities = [Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new")]
        var updater = host.updater()
        updater.onHost = true
        updater.profile = "coder"
        var reports: [[String: Any]] = []
        updater.report = { reports.append($0) }
        var steps: [NotifierPluginUpdateState] = []
        let outcome = await updater.run { steps.append($0) }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertTrue(steps.contains(.updating(.waitingForChats(count: 2))))
        XCTAssertTrue(steps.contains(.updating(.restartingDashboard)))
        // Nothing run from here: the host did it.
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
        XCTAssertTrue(host.selfUpdatePaths.allSatisfy { $0.contains("profile=coder") })
        XCTAssertGreaterThan(host.selfUpdatePaths.count, 1)
        XCTAssertEqual(reports.count, 1)
    }

    func testAnotherProfilesUpdateStaysInTheDashboardOnAPluginThatTakesItThere() async {
        // A ?profile= naming another profile runs in that profile's plugin host, which restarts
        // nothing: the dashboard kept the old plugin (Attila, Hermes 1.0.4). A plugin that reports
        // update-dashboard-profiles is asked with ?conduit_profile=, the polls too.
        var status = NotifierPluginStatus()
        status.state = .reported(version: "0.282.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
        XCTAssertEqual(status.updateProfileParameter, "profile")
        status.state = .reported(version: "0.282.0", capabilities: Set(NotifierPluginStatus.usedCapabilities
            + [DashboardPath.updateDashboardProfilesCapability]))
        XCTAssertEqual(status.updateProfileParameter, DashboardPath.conduitProfileParameter)

        let host = PluginHost()
        host.selfUpdateJobs = [
            ["id": "j1", "step": "downloading"],
            ["id": "j1", "step": "restarting_dashboard"],
            ["id": "j1", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.capabilities = [Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new")]
        var updater = host.updater()
        updater.onHost = true
        updater.profile = "coder"
        updater.profileParameter = status.updateProfileParameter
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertGreaterThan(host.selfUpdatePaths.count, 1)
        XCTAssertTrue(host.selfUpdatePaths.allSatisfy { $0.contains("?conduit_profile=coder") && !$0.contains("?profile=") })
        // The default profile is the dashboard's own: named by neither.
        XCTAssertEqual(NotifierPluginUpdater.selfUpdateRequestPath(profile: "default", acceptScan: false,
                                                                   parameter: DashboardPath.conduitProfileParameter),
                       NotifierPluginUpdater.selfUpdatePath)
    }

    func testARunThatGoesQuietEndsWithWhereTheHostStands() {
        // The download is the step that hung (Eric, 2026-11-21); the restarts have their own waits.
        XCTAssertEqual(NotifierPluginUpdater.stallLimit(for: .updating(.downloading)), 360)
        XCTAssertEqual(NotifierPluginUpdater.stallLimit(for: .updating(.installing)), 360)
        XCTAssertEqual(NotifierPluginUpdater.stallLimit(for: .updating(.restartingDashboard)), 1_800)
        XCTAssertNil(NotifierPluginUpdater.stallLimit(for: .failed(detail: nil)))
        XCTAssertNil(NotifierPluginUpdater.stallLimit(for: .idle))

        let runStarted = Date(timeIntervalSince1970: 1_000_000)
        let current = NotifierPluginStatus.recommendedVersion
        let reported = NotifierPluginStatus.State.reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities))
        let upToDate = NotifierPluginStatus(state: reported, runtime: .init(loadedVersion: current, restartNeeded: false, bootID: nil))
        let old = NotifierPluginStatus(state: .reported(version: "0.10.0", capabilities: Set(NotifierPluginStatus.usedCapabilities)),
                                       runtime: .init(loadedVersion: "0.10.0", restartNeeded: false, bootID: nil))
        // Nothing started on the host and the old plugin still runs: it never got going.
        guard case .failed(let detail) = NotifierPluginUpdater.outcomeAfterStall(job: nil, plugin: old, runStarted: runStarted) else {
            return XCTFail("a quiet run with nothing on the host must fail")
        }
        XCTAssertTrue(detail?.contains("Try again") == true)
        // An earlier update's finished job says nothing about this run.
        let yesterday: [String: Any] = ["id": "old", "step": "done", "loaded_version": "0.10.0", "started_at": 900_000.0]
        if case .failed = NotifierPluginUpdater.outcomeAfterStall(job: yesterday, plugin: old, runStarted: runStarted) {} else {
            XCTFail("yesterday's job was read as this run's")
        }
        // A job still running is left to the host's notification.
        let running: [String: Any] = ["id": "j", "step": "downloading", "started_at": 1_000_010.0]
        XCTAssertEqual(NotifierPluginUpdater.outcomeAfterStall(job: running, plugin: old, runStarted: runStarted), .runningOnHost)
        // One this run started that ended says how.
        let ended: [String: Any] = ["id": "j", "step": "failed", "detail": "no route", "started_at": 1_000_010.0]
        XCTAssertEqual(NotifierPluginUpdater.outcomeAfterStall(job: ended, plugin: old, runStarted: runStarted), .failed(detail: "no route"))
        // The new version runs (the update landed some other way): updated.
        XCTAssertEqual(NotifierPluginUpdater.outcomeAfterStall(job: nil, plugin: upToDate, runStarted: runStarted), .updated(version: current))
        // A host that manages its plugin offers no update, but the old one still running isn't updated.
        var managedOld = old
        managedOld.managedBy = "nix"
        if case .updated = NotifierPluginUpdater.outcomeAfterStall(job: nil, plugin: managedOld, runStarted: runStarted) {
            XCTFail("a managed host still running the old plugin was read as updated")
        }

        var slot = NotifierPluginUpdateSlot()
        let run = slot.start(on: nil)
        XCTAssertTrue(slot.isRun(run))
        XCTAssertFalse(slot.isRun(UUID()))
    }

    func testAFollowedJobsReadsThatFailAreNoWordFromTheHost() async {
        let host = PluginHost()
        host.selfUpdateJobs = [
            ["id": "j1", "step": "downloading"],
            ["id": "j1", "step": "downloading"],
            ["id": "j1", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.failingSelfUpdateReads = [1, 2, 3, 4, 5]
        host.capabilities = [Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new")]
        var updater = host.updater()
        updater.onHost = true
        var followed: [String] = []
        updater.followedJob = { followed.append($0) }
        // The read each step came after: none after a read that failed, so the watchdog can end such a run.
        var heardAfter: [Int] = []
        let outcome = await updater.run { _ in heardAfter.append(host.selfUpdateReads) }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertEqual(followed, ["j1"])
        XCTAssertTrue(heardAfter.allSatisfy { !(1...5).contains($0) }, "progress after a failed read: \(heardAfter)")
        // The answer after the failures is progress again.
        XCTAssertTrue(heardAfter.contains(6))
    }

    func testAQuietRunReadsTheJobItFollowedAndWaitsForTheGateway() async {
        let runStarted = Date(timeIntervalSince1970: 1_000_000)
        let old = NotifierPluginStatus(state: .reported(version: "0.10.0", capabilities: Set(NotifierPluginStatus.usedCapabilities)),
                                       runtime: .init(loadedVersion: "0.10.0", restartNeeded: false, bootID: nil))
        // The host's clock runs a minute behind: the job this run followed is still its own.
        let skewed: [String: Any] = ["id": "j1", "step": "failed", "detail": "no route", "started_at": 999_940.0]
        XCTAssertEqual(NotifierPluginUpdater.outcomeAfterStall(job: skewed, plugin: old, runStarted: runStarted, followedJobID: "j1"),
                       .failed(detail: "no route"))
        // Another job, however recent, isn't.
        var other = skewed
        other["id"] = "j0"
        other["started_at"] = 1_000_010.0
        XCTAssertNotEqual(NotifierPluginUpdater.outcomeAfterStall(job: other, plugin: old, runStarted: runStarted, followedJobID: "j1"),
                          .failed(detail: "no route"))

        // An update is ready only once the gateway is back.
        let current = NotifierPluginStatus.recommendedVersion
        let upToDate = NotifierPluginStatus(state: .reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities)),
                                            runtime: .init(loadedVersion: current, restartNeeded: false, bootID: nil))
        var asked = 0
        let back = await NotifierPluginUpdater.settleStall(job: nil, plugin: upToDate, runStarted: runStarted, followedJobID: nil) {
            asked += 1
            return true
        }
        XCTAssertEqual(back, .updated(version: current))
        let notBack = await NotifierPluginUpdater.settleStall(job: nil, plugin: upToDate, runStarted: runStarted, followedJobID: nil) {
            asked += 1
            return false
        }
        guard case .failed(let detail) = notBack else { return XCTFail("\(notBack)") }
        XCTAssertTrue(detail?.contains("gateway didn't come back") == true)
        // A run that didn't update doesn't wait on the gateway.
        _ = await NotifierPluginUpdater.settleStall(job: skewed, plugin: old, runStarted: runStarted, followedJobID: "j1") {
            asked += 1
            return true
        }
        XCTAssertEqual(asked, 2)
    }

    func testAScanTheHostHeldIsShownAndUpdateAnywayRetriesWithForce() async throws {
        let held: [String: Any] = [
            "id": "j1", "step": "failed", "failed_step": "downloading", "code": "scan_blocked",
            "scan_verdict": "caution", "scan_finding_count": 9, "detail": "BLOCKED: caution verdict",
            "scan_findings": [["severity": "high", "category": "exec", "file": "tests/x.py", "line": 7, "description": "subprocess"]],
        ]
        let host = PluginHost()
        host.selfUpdateJobs = [held]
        var updater = host.updater()
        updater.onHost = true
        updater.profile = "coder"
        let outcome = await updater.run { _ in }
        guard case .scanHeld(let hold) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(hold.findingCount, 9)
        XCTAssertEqual(hold.findingLines, ["high · exec · tests/x.py:7: subprocess"])
        XCTAssertFalse(host.selfUpdatePaths.contains { $0.contains("force=") })
        let row = try XCTUnwrap(NotifierPluginUpdateStatusView.row(for: outcome, plugin: NotifierPluginStatus()))
        XCTAssertTrue(row.detail?.contains("• high · exec · tests/x.py:7: subprocess") == true)

        // Update Anyway: the same job route, with force.
        let again = PluginHost()
        again.selfUpdateJobs = [["id": "j2", "step": "done", "loaded_version": "0.192.0"]]
        var accepting = again.updater()
        accepting.onHost = true
        accepting.profile = "coder"
        accepting.acceptScan = true
        _ = await accepting.run { _ in }
        XCTAssertEqual(again.selfUpdatePaths.first.map { $0.contains("profile=coder") && $0.hasSuffix("&force=true") }, true)

        // A start whose answer was lost finds the held job by asking.
        let lost = PluginHost()
        lost.selfUpdateStartError = DashboardTicketBridgeError.http(status: 0, detail: "")
        lost.selfUpdateJobs = [held]
        var asking = lost.updater()
        asking.onHost = true
        let lostOutcome = await asking.run { _ in }
        if case .scanHeld = lostOutcome {} else { XCTFail("a lost start lost the held scan: \(lostOutcome)") }
        XCTAssertFalse(lost.calls.contains("POST \(NotifierPluginUpdater.updatePath)"), "no second update after a lost start")

        // A finding's description with a newline stays on one line.
        var multiline = held
        multiline["scan_findings"] = [["severity": "high", "category": "exec", "file": "tests/x.py", "line": 7, "description": "runs a\nsubprocess"]]
        XCTAssertEqual(NotifierPluginScanHold(job: multiline)?.findingLines, ["high · exec · tests/x.py:7: runs a subprocess"])

        // A dangerous verdict can't be accepted: a plain failure.
        var dangerous = held
        dangerous["scan_verdict"] = "dangerous"
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(dangerous), .failed(detail: "BLOCKED: caution verdict"))
        XCTAssertEqual(NotifierPluginUpdater.selfUpdateRequestPath(profile: nil, acceptScan: false, version: "0.341.0"),
                       "/api/plugins/conduit_push/self/update?version=0.341.0")
        XCTAssertEqual(NotifierPluginUpdater.selfUpdateRequestPath(profile: "home", acceptScan: true, version: "0.341.0"),
                       "/api/plugins/conduit_push/self/update?profile=home&force=true&version=0.341.0")
        XCTAssertEqual(NotifierPluginUpdater.selfUpdateRequestPath(profile: nil, acceptScan: true),
                       NotifierPluginUpdater.selfUpdatePath + "?force=true")
    }

    func testAHostThatCantRunTheUpdateLeavesTheStepsToConduit() async {
        let host = PluginHost()
        host.selfUpdateStartError = DashboardTicketBridgeError.http(status: 501, detail: "This Hermes can't run the plugin update on its own")
        host.capabilities = [
            // Asked first who manages the plugin (issue 2061): nobody does.
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
    }

    func testAManagedHostsRefusalNeverFallsBackToHermesPull() async {
        let refusal = "The host manages the Conduit plugin, so it updates with the host, not from Conduit"
        let host = PluginHost()
        host.selfUpdateStartError = DashboardTicketBridgeError.http(status: 409, detail: refusal)
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .failed(detail: refusal))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
    }

    func testALostStartOnAHostNowManagedNeverFallsBackToHermesPull() async {
        // The status this ran from predates the host's CONDUIT_PUSH_MANAGED,
        // and the start's answer was lost with nothing running there: a
        // timeout, or the bridge's fetch failure (HTTP status 0).
        let lost: [Error] = [URLError(.timedOut), DashboardTicketBridgeError.http(status: 0, detail: "Failed to fetch")]
        for error in lost {
            let host = PluginHost()
            host.selfUpdateStartError = error
            var managed = Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a")
            managed["managed"] = true
            managed["managed_by"] = "Family farm"
            host.capabilities = [managed]
            var updater = host.updater()
            updater.onHost = true
            let outcome = await updater.run { _ in }
            XCTAssertEqual(outcome, .failed(detail: "Family farm keeps the plugin up to date."), "\(error)")
            XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
            XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
        }
    }

    /// Issue 2061: an answered start that started nothing (a proxy's 502
    /// while the host restarts) is no license for Hermes' own pull either.
    func testAnAnsweredFailedStartOnAHostNowManagedNeverFallsBackToHermesPull() async {
        for status in [500, 502, 503, 404] {
            let host = PluginHost()
            host.selfUpdateStartError = DashboardTicketBridgeError.http(status: status, detail: "Bad Gateway")
            var managed = Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "a")
            managed["managed"] = true
            managed["managed_by"] = "Family farm"
            host.capabilities = [managed]
            var updater = host.updater()
            updater.onHost = true
            let outcome = await updater.run { _ in }
            XCTAssertEqual(outcome, .failed(detail: "Family farm keeps the plugin up to date."), "\(status)")
            XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"), "\(status)")
            XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"), "\(status)")
        }
        let host = PluginHost()
        host.selfUpdateStartError = DashboardTicketBridgeError.http(status: 502, detail: "Bad Gateway")
        host.capabilities = []
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        guard case .failed = outcome else { return XCTFail("a host that can't say gets no pull, got \(outcome)") }
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
    }

    func testALostStartOnAHostThatCantSayWhoManagesItNeverFallsBackToHermesPull() async {
        // The start's answer was lost, nothing runs there, and the
        // capabilities read fails too: it may be a host that manages the plugin.
        let host = PluginHost()
        host.selfUpdateStartError = URLError(.timedOut)
        host.capabilities = []
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        guard case .failed = outcome else { return XCTFail("expected a failure, got \(outcome)") }
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
    }

    func testAManagedHostsOwnJobRunsItsWaitingRestarts() async {
        // Plugin 0.147.2+: the host's job runs only the restarts (its
        // gateway drain and root-unit fallback), never Hermes' pull here.
        let host = PluginHost()
        host.selfUpdateJobs = [
            ["id": "j1", "step": "downloading"],
            ["id": "j1", "step": "restarting_gateway"],
            ["id": "j1", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        updater.restartOnly = true
        var steps: [NotifierPluginUpdateState] = []
        let outcome = await updater.run { steps.append($0) }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        // Nothing downloads, so the progress never says it does.
        XCTAssertFalse(steps.contains(.updating(.downloading)))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.selfUpdatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
    }

    func testAManagedHostThatRefusesItsJobGetsTheRestartsFromHere() async {
        // Plugin 0.146.0-0.147.1 refuses every job on a managed host.
        let host = PluginHost()
        host.selfUpdateStartError = DashboardTicketBridgeError.http(status: 409, detail: "The host manages the Conduit plugin")
        host.capabilities = [
            // Read before the run, after the refusal (the copy still waits),
            // before the restarts, then before the dashboard's.
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        updater.restartOnly = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertTrue(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testAManagedHostsRefusalWithNothingWaitingRestartsNothing() async {
        // Plugin 0.147.2+ answers 409 once nothing waits: another phone
        // finished the restart between this run's first read and its start.
        let host = PluginHost()
        host.selfUpdateStartError = DashboardTicketBridgeError.http(status: 409, detail: "The host manages the Conduit plugin")
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        updater.restartOnly = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertFalse(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
    }

    func testSelfRestartManagedHost409FailsImmediatelyWithoutPolling() async {
        // Notifier #1474: a 409 from POST /self/restart that is not about
        // running chat turns (such as a managed host refusing restarts) must
        // fail immediately rather than polling for 10 minutes as waitingForChats.
        let detail = "The host manages the Conduit plugin, so it updates with the host, not from Conduit"
        let host = PluginHost()
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
        ]
        host.selfRestartErrors = [DashboardTicketBridgeError.http(status: 409, detail: detail)]
        var updater = host.updater()
        updater.restartOnly = true
        let start = host.clock
        var steps: [NotifierPluginUpdateState] = []

        let outcome = await updater.run { steps.append($0) }

        XCTAssertEqual(outcome, .failed(detail: detail))
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfRestartPath)" }.count, 1)
        XCTAssertFalse(steps.contains {
            if case .updating(.waitingForChats) = $0 { return true }
            return false
        }, "managed-host 409 must not enter waitingForChats")
        XCTAssertLessThan(host.clock.timeIntervalSince(start), 10, "must fail immediately without polling for 10 minutes")
    }

    func testRunningChatsCountDistinguishesRunningChatsFromManagedHostRefusals() {
        XCTAssertEqual(NotifierPluginUpdater.runningChatsCount(in: "2 chat turns still running on this dashboard"), 2)
        XCTAssertEqual(NotifierPluginUpdater.runningChatsCount(in: "1 chat turn still running on this dashboard"), 1)
        XCTAssertEqual(NotifierPluginUpdater.runningChatsCount(in: "3 active chats"), 3)
        XCTAssertEqual(NotifierPluginUpdater.runningChatsCount(in: "A chat turn is still running"), 1)
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: "409 Conflict"))
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: "Self-restart is turned off by host"))
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: "2 restarts turned away by host"))
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: "The host manages the Conduit plugin, so it updates with the host, not from Conduit"))
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: ""))
        XCTAssertNil(NotifierPluginUpdater.runningChatsCount(in: nil))
    }

    func testRunOnHostRefusalStatusesFailImmediatelyWithoutLegacyFallback() async {
        // Notifier 0.255.0 (#1479): 403 (_owner_only), 429, 400, 423 from
        // POST /self/update must fail immediately and never fall back to the
        // legacy client-side update or restart flow.
        let cases: [(Int, String)] = [
            (403, "Only the host owner may update the Conduit plugin."),
            (429, "Too many update requests; wait a moment."),
            (400, "Invalid update request."),
            (423, "Updates are locked on this host."),
        ]
        for (status, detail) in cases {
            for restartOnly in [false, true] {
                let host = PluginHost()
                host.capabilities = [Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old")]
                host.selfUpdateStartError = DashboardTicketBridgeError.http(status: status, detail: detail)
                var updater = host.updater()
                updater.onHost = true
                updater.restartOnly = restartOnly

                let outcome = await updater.run { _ in }

                XCTAssertEqual(
                    outcome,
                    .failed(detail: UserFacingError.message(for: DashboardTicketBridgeError.http(status: status, detail: detail))),
                    "status \(status) restartOnly=\(restartOnly)"
                )
                XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"), "status \(status) must not fall back to legacy update")
                XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"), "status \(status) must not fall back to legacy install")
                XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"), "status \(status) must not fall back to legacy restart")
            }
        }

        // Unmanaged host returning 404 or 405 still falls back to legacy flow.
        for fallbackStatus in [404, 405] {
            let host = PluginHost()
            host.capabilities = [
                Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old"),
                Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
                Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
            ]
            host.selfUpdateStartError = DashboardTicketBridgeError.http(status: fallbackStatus, detail: "Not Found")
            var updater = host.updater()
            updater.onHost = true

            let outcome = await updater.run { _ in }

            XCTAssertEqual(outcome, .updated(version: "0.63.0"), "status \(fallbackStatus) should fall back on unmanaged host")
            XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"), "status \(fallbackStatus)")
        }
    }

    func testAManagedHostsWaitingRestartRunsOnlyTheRestarts() async {
        let host = PluginHost()
        host.capabilities = [
            // Read before the restarts (still waiting), then before the dashboard's.
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        // A plugin without the host-run update: the restarts run from here.
        var updater = host.updater()
        updater.restartOnly = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        // No pull of any kind: the host put the plugin there.
        XCTAssertTrue(host.selfUpdatePaths.isEmpty)
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
        XCTAssertTrue(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testAManagedHostsRestartAlreadyDoneRestartsNothing() async {
        // The offer came from a stale status: the host already runs the new plugin.
        let host = PluginHost()
        host.capabilities = [Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new")]
        var updater = host.updater()
        updater.restartOnly = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertFalse(host.calls.contains("POST \(GatewayRestarter.restartPath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testAHostThatCantPullThisPluginLeavesTheReinstallToConduit() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "downloading",
                                "detail": "Plugin 'conduit_push' has no owned Git checkout; reinstall from its source."]]
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: "Plugin 'conduit_push' has no owned Git checkout; reinstall from its source.")
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertTrue(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
    }

    /// Notifier issues 1379 and 1514: a plugin host or Hermes Desktop pulls
    /// only, and Hermes' own update there can't be followed, so a failed pull
    /// ends with the job's words instead of running Hermes' update from here.
    func testAPullOnlyHostsFailedPullShowsTheJobsWords() async {
        let host = PluginHost()
        let detail = "Plugin 'conduit_push' was not found under /root/.hermes/profiles/gamer/plugins."
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "downloading", "pull_only": true,
                                "detail": detail]]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .failed(detail: detail))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
    }

    func testConduitStopsFollowingALongHostUpdateWithoutCallingItFailed() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "waiting_for_chats", "running_chats": 1]]
        var updater = host.updater()
        updater.onHost = true
        updater.sleep = { [unowned host] _ in host.clock += 120 }
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .runningOnHost)
    }

    func testAStartWhoseAnswerIsLostFollowsTheJobInsteadOfUpdatingTwice() async {
        let host = PluginHost()
        host.selfUpdateStartError = URLError(.timedOut)
        host.selfUpdateJobs = [
            ["id": "j1", "step": "restarting_gateway"],
            ["id": "j1", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.capabilities = [Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new")]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
    }

    /// #299: the new plugin's report replaces the status at once, and a
    /// status read already asked of the old plugin lands under it.
    func testTheUpdatedPluginsReportWinsOverAStatusReadInFlight() {
        let suite = "PluginUpdate.AppState.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        // A read of the old plugin starts.
        appState.notifierPluginStatusGeneration += 1
        let inFlight = appState.notifierPluginStatusGeneration
        appState.applyNotifierPluginReport(Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"))
        XCTAssertEqual(appState.notifierPlugin.runningVersion, "0.63.0")
        XCTAssertFalse(appState.notifierPlugin.restartPending)
        // refreshNotifierPluginStatus drops an answer whose generation isn't newer.
        XCTAssertLessThanOrEqual(inFlight, appState.notifierPluginStatusAcceptedGeneration)
    }

    func testAHostJobThatFailsAfterThePullDoesntRunTheStepsAgain() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "restarting_gateway",
                                "detail": "Gateway restart: unit not found"]]
        host.capabilities = [Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "old")]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .failed(detail: "Gateway restart: unit not found"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.installPath)"))
    }

    private static let mixedHermesDetail =
        "Plugin 'conduit_push' update was not published: 'PythonDeclaration' object has no attribute 'installs_packages'"

    /// Issue 1889: Hermes updated under a running dashboard fails the pull; the
    /// dashboard's restart loads the new Hermes and the update runs again.
    func testAPullThatMeetsMixedHermesRestartsTheDashboardAndUpdatesAgain() async {
        let host = PluginHost()
        host.selfUpdateJobs = [
            ["id": "j1", "step": "failed", "failed_step": "downloading", "detail": Self.mixedHermesDetail],
            ["id": "j2", "step": "downloading"],
            ["id": "j2", "step": "done", "loaded_version": "0.63.0"],
        ]
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "fresh"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        var updater = host.updater()
        updater.onHost = true
        var steps: [NotifierPluginUpdateState] = []
        let outcome = await updater.run { steps.append($0) }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfRestartPath)" }.count, 1)
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfUpdatePath)" }.count, 2)
        XCTAssertTrue(steps.contains(.updating(.restartingDashboard)))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.updatePath)"))
    }

    func testMixedHermesAfterTheRestartFailsOnceAndSaysWhatToDo() async {
        let host = PluginHost()
        let retryDetail = Self.mixedHermesDetail + " (retry)"
        host.selfUpdateJobs = [
            ["id": "j1", "step": "failed", "failed_step": "downloading", "detail": Self.mixedHermesDetail],
            ["id": "j2", "step": "downloading"],
            ["id": "j2", "step": "failed", "failed_step": "downloading", "detail": retryDetail],
        ]
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "fresh"),
        ]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, .failed(detail: NotifierPluginUpdater.explainingMixedHermes(retryDetail)))
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfRestartPath)" }.count, 1)
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfUpdatePath)" }.count, 2)
    }

    func testASignInThatCantBeRenewedDuringTheRestartSaysToSignIn() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "downloading", "detail": Self.mixedHermesDetail]]
        host.capabilities = [Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old")]
        host.restartSignsOut = true
        host.signInAgainWorks = false
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, NotifierPluginUpdater.outcome(forRequestError: DashboardTicketBridgeError.signInRequired))
    }

    func testASignInThatCantBeRenewedBeforeTheRestartSaysToSignIn() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "downloading", "detail": Self.mixedHermesDetail]]
        host.capabilities = [Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old")]
        host.statusReadSignsOut = true
        host.signInAgainWorks = false
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        XCTAssertEqual(outcome, NotifierPluginUpdater.outcome(forRequestError: DashboardTicketBridgeError.signInRequired))
        XCTAssertFalse(host.calls.contains("POST \(NotifierPluginUpdater.selfRestartPath)"))
    }

    func testThePhoneRunStepsRestartADashboardRunningMixedHermesAndUpdateAgain() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: Self.mixedHermesDetail)
        host.restartClearsUpdateError = true
        host.capabilities = [
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old"),
            Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "fresh"),
            Self.capabilities(loaded: "0.62.0", disk: "0.63.0", boot: "fresh"),
            Self.capabilities(loaded: "0.63.0", disk: "0.63.0", boot: "new"),
        ]
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .updated(version: "0.63.0"))
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.updatePath)" }.count, 2)
        XCTAssertEqual(host.calls.filter { $0 == "POST \(NotifierPluginUpdater.selfRestartPath)" }.count, 2)
    }

    func testThePhoneRunStepsSayToRestartADashboardRunningMixedHermes() async {
        let host = PluginHost()
        host.updateError = DashboardTicketBridgeError.http(status: 400, detail: Self.mixedHermesDetail)
        let outcome = await host.updater().run { _ in }
        XCTAssertEqual(outcome, .failed(detail: NotifierPluginUpdater.explainingMixedHermes(Self.mixedHermesDetail)))
        guard case .failed(let detail?) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(detail.hasSuffix(Self.mixedHermesDetail))
    }

    func testMixedHermesWithoutTheRestartRouteSaysToRestartTheDashboard() async {
        let host = PluginHost()
        host.selfUpdateJobs = [["id": "j1", "step": "failed", "failed_step": "downloading", "detail": Self.mixedHermesDetail]]
        host.selfRestartErrors = [DashboardTicketBridgeError.http(status: 501, detail: "Restart Hermes Desktop")]
        host.capabilities = [Self.capabilities(loaded: "0.62.0", disk: "0.62.0", boot: "old")]
        var updater = host.updater()
        updater.onHost = true
        let outcome = await updater.run { _ in }
        guard case .failed(let detail?) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(detail.hasSuffix(Self.mixedHermesDetail))
        XCTAssertTrue(detail.contains("Restart the Hermes dashboard"))
        XCTAssertEqual(NotifierPluginUpdater.explainingMixedHermes("Plugin not found"), "Plugin not found")
        XCTAssertTrue(NotifierPluginUpdater.ranMixedHermes("cannot import name 'x' from 'pm.workspace'"))
    }

    /// After an update that restarted the gateway but not the dashboard,
    /// the restart texts name the dashboard (notifier issue 778); a restart
    /// left by anything else still says Hermes.
    @MainActor
    func testOnlyADashboardLeftToRestartIsNamedAsTheDashboard() throws {
        let suite = "PluginUpdateOnlyDashboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let current = NotifierPluginStatus.recommendedVersion
        appState.notifierPlugin = NotifierPluginStatus(
            state: .reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities)),
            runtime: NotifierPluginStatus.Runtime(loadedVersion: "0.30.0", restartNeeded: true, bootID: "b")
        )
        XCTAssertTrue(appState.notifierPlugin.restartPending)
        XCTAssertFalse(appState.notifierPluginOnlyDashboardLeft, "no update ran here: Hermes needs the restart")

        let run = appState.notifierPluginUpdate.start(on: appState.activeDashboardID)
        appState.notifierPluginUpdate.update(.needsDashboardRestart(detail: nil), run: run)
        XCTAssertTrue(appState.notifierPluginOnlyDashboardLeft)

        let skipped = appState.notifierPluginUpdate.start(on: appState.activeDashboardID)
        appState.notifierPluginUpdate.update(.needsDashboardRestart(detail: nil, gatewayRestarted: false), run: skipped)
        XCTAssertFalse(appState.notifierPluginOnlyDashboardLeft, "a host that restarted nothing needs Hermes restarted (notifier issue 1397)")
        appState.notifierPluginUpdate.update(.needsDashboardRestart(detail: nil), run: skipped)
        XCTAssertTrue(appState.notifierPluginOnlyDashboardLeft)

        let otherRun = appState.notifierPluginUpdate.start(on: UUID())
        appState.notifierPluginUpdate.update(.needsDashboardRestart(detail: nil), run: otherRun)
        XCTAssertFalse(appState.notifierPluginOnlyDashboardLeft, "another dashboard's update says nothing here")

        let again = appState.notifierPluginUpdate.start(on: appState.activeDashboardID)
        appState.notifierPluginUpdate.update(.needsDashboardRestart(detail: nil), run: again)
        appState.notifierPlugin.runtime = NotifierPluginStatus.Runtime(loadedVersion: current, restartNeeded: false, bootID: "c")
        XCTAssertFalse(appState.notifierPluginOnlyDashboardLeft, "once the dashboard runs it, nothing is left")
    }

    func testHostJobOutcomes() {
        XCTAssertNil(NotifierPluginUpdater.hostOutcome(["step": "restarting_gateway"]))
        XCTAssertEqual(NotifierPluginUpdater.hostStep(["step": "restarting_gateway"]), .restartingGateway(nil))
        XCTAssertEqual(NotifierPluginUpdater.hostStep(["step": "restarting_gateway", "gateway_stage": "waiting", "running_chats": 2]),
                       .restartingGateway(.draining))
        XCTAssertEqual(NotifierPluginUpdater.hostStep(["step": "restarting_gateway", "gateway_stage": "draining"]),
                       .restartingGateway(.draining))
        XCTAssertEqual(NotifierPluginUpdater.hostStep(["step": "restarting_gateway", "gateway_stage": "later"]),
                       .restartingGateway(nil))
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(["step": "failed", "detail": "no"]), .failed(detail: "no"))
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(["step": "failed", "code": "restart_needed", "detail": "Restart it"]),
                       .needsDashboardRestart(detail: "Restart it"))
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(["step": "done", "version": "0.63.0"]), .updated(version: "0.63.0"))
    }

    /// Notifier issue 1628: a pull that stashed the plugin's own edits says so in the status too,
    /// a finished update's row and a failure's words alike.
    func testAnUpdateThatStashedLocalEditsSaysSo() throws {
        let note = NotifierPluginUpdater.stashedEditsNote
        let done = try XCTUnwrap(NotifierPluginUpdater.hostOutcome(["step": "done", "version": "0.300.0", "local_edits_stashed": true]))
        XCTAssertEqual(done, .updated(version: "0.300.0", stashedEdits: true))
        let row = NotifierPluginUpdateStatusView.row(for: done, plugin: NotifierPluginStatus())
        XCTAssertEqual(row?.detail, note)
        XCTAssertNil(NotifierPluginUpdateStatusView.row(for: .updated(version: "0.300.0"), plugin: NotifierPluginStatus())?.detail)
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(["step": "failed", "detail": "no", "local_edits_stashed": true]),
                       .failed(detail: "no " + note))
        XCTAssertEqual(NotifierPluginUpdater.hostOutcome(["step": "failed", "code": "restart_needed", "local_edits_stashed": true]),
                       .needsDashboardRestart(detail: note))
        // A later outcome for the same update keeps saying so (Greptile on #4735).
        XCTAssertTrue(NotifierPluginUpdateState.failed(detail: "no " + note).stashedEdits)
        XCTAssertTrue(NotifierPluginUpdateState.needsDashboardRestart(detail: note).stashedEdits)
        XCTAssertFalse(NotifierPluginUpdateState.failed(detail: "no").stashedEdits)
        XCTAssertEqual(NotifierPluginUpdateState.detail("Gone.", stashedEdits: true), "Gone. " + note)
        XCTAssertEqual(NotifierPluginUpdateState.detail("Gone. " + note, stashedEdits: true), "Gone. " + note)
        XCTAssertEqual(NotifierPluginUpdateState.detail("Gone.", stashedEdits: false), "Gone.")
    }

    /// A quiet run whose host job stashed edits keeps the note when the gateway doesn't come back (DeepSeek on #4735).
    func testAQuietRunThatStashedEditsKeepsTheNoteWhenTheGatewayStaysDown() async {
        let current = NotifierPluginStatus.recommendedVersion
        let upToDate = NotifierPluginStatus(state: .reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities)),
                                            runtime: .init(loadedVersion: current, restartNeeded: false, bootID: nil))
        let job: [String: Any] = ["id": "j1", "step": "done", "version": current, "local_edits_stashed": true]
        let notBack = await NotifierPluginUpdater.settleStall(job: job, plugin: upToDate, runStarted: Date(),
                                                              followedJobID: "j1") { false }
        guard case .failed(let detail) = notBack else { return XCTFail("\(notBack)") }
        XCTAssertTrue(detail?.contains("gateway didn't come back") == true)
        XCTAssertTrue(notBack.stashedEdits)
        let back = await NotifierPluginUpdater.settleStall(job: job, plugin: upToDate, runStarted: Date(),
                                                           followedJobID: "j1") { true }
        XCTAssertEqual(back, .updated(version: current, stashedEdits: true))
    }

    // MARK: - What a restart waits on (GatewayWork.swift)

    func testTheWorkARestartWaitsOnIsNamed() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let work = try XCTUnwrap(GatewayWork(json: [
            "units": [
                ["kind": "chat", "profile": "rei", "bot": "Rei", "title": "New mail arrived", "session_id": "20260815_115050_45f123", "elapsed_s": 1560],
                ["kind": "chat", "profile": "default", "platform": "telegram", "session_id": NSNull()],
                ["kind": "cron", "job_id": "dc18", "title": "Morning brief"],
                ["kind": "managed"],
            ],
            "count": 4, "draining": true, "restarts_by": 1_800_000_600,
        ], now: now))
        XCTAssertTrue(work.draining)
        XCTAssertEqual(work.restartsBy, Date(timeIntervalSince1970: 1_800_000_600))
        XCTAssertEqual(work.units.map(\.canStop), [true, false, false, false])
        let lines = work.lines(now: now)
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].hasPrefix("Rei: New mail arrived, running 26"), lines[0])
        XCTAssertEqual(lines[1], "Hermes: a chat")
        XCTAssertEqual(lines[2], "Scheduled job Morning brief")
        XCTAssertEqual(lines[3], "A background task")
    }

    func testAnOlderGatewaysBareCountSaysItIsntNamed() throws {
        let work = try XCTUnwrap(GatewayWork(json: ["units": [], "count": 2, "draining": false]))
        XCTAssertEqual(work.count, 2)
        XCTAssertNil(work.restartsBy)
        XCTAssertEqual(work.lines(now: Date()), ["Hermes doesn't say what's running."])
        XCTAssertNil(GatewayWork(json: ["count": 1]))
    }

    /// Restart now's steps, scripted: which calls go out, in what order.
    private func restartNowSteps(
        reads: [GatewayWork?], endWait: String? = nil, force: String? = nil, log: GatewayRestartNowLog
    ) -> GatewayRestartNow {
        GatewayRestartNow(
            endWait: { log.calls.append("endWait"); return endWait },
            readWork: {
                log.calls.append("read")
                let index = min(log.reads, reads.count - 1)
                log.reads += 1
                return reads[index]
            },
            // Stops run at once, off this actor: the log is kept on it.
            stop: { unit in
                await MainActor.run { log.calls.append("stop \(unit.sessionID ?? "?") \(unit.profile ?? "-")") }
            },
            force: { log.calls.append("force"); return force },
            pause: {}
        )
    }

    private static let draining = GatewayWork(units: [
        .init(kind: "chat", profile: "rei", bot: "Rei", title: "Mail", sessionID: "s1"),
        .init(kind: "cron", jobID: "j1"),
    ], count: 2, draining: true)

    func testRestartNowStopsTheChatsAndSkipsTheForceOnceNothingRuns() async {
        let log = GatewayRestartNowLog()
        let idle = GatewayWork(units: [], count: 0, draining: true)
        let failure = await restartNowSteps(reads: [Self.draining, Self.draining, idle], log: log).run()
        XCTAssertNil(failure)
        XCTAssertEqual(log.calls, ["endWait", "read", "stop s1 rei", "read", "read"])
    }

    func testRestartNowForcesWhenWorkStillRunsAndCountsAFailedReadAsRunning() async {
        let log = GatewayRestartNowLog()
        let failure = await restartNowSteps(reads: [Self.draining, nil, nil, nil, nil, nil], log: log).run()
        XCTAssertNil(failure)
        XCTAssertEqual(log.calls.first, "endWait")
        XCTAssertEqual(log.calls.filter { $0 == "read" }.count, 6)
        XCTAssertEqual(log.calls.last, "force")
    }

    func testRestartNowStopsAtARefusedWaitAndReportsAFailedForce() async {
        let refused = GatewayRestartNowLog()
        let endFailure = await restartNowSteps(reads: [Self.draining], endWait: "refused", log: refused).run()
        XCTAssertEqual(endFailure, "refused")
        XCTAssertEqual(refused.calls, ["endWait"])

        let failedForce = GatewayRestartNowLog()
        let forceFailure = await restartNowSteps(reads: [Self.draining], force: "not on systemd", log: failedForce).run()
        XCTAssertEqual(forceFailure, "not on systemd")
        XCTAssertEqual(failedForce.calls.last, "force")
    }

    func testARestartNowFailureShowsOnlyOnItsDashboardForAWhile() {
        let dashboard = UUID()
        let at = Date()
        let failure = GatewayRestartNow.Failure(message: "x", dashboardID: dashboard, at: at)
        XCTAssertTrue(failure.shows(on: dashboard, now: at.addingTimeInterval(60)))
        XCTAssertFalse(failure.shows(on: UUID(), now: at))
        XCTAssertFalse(failure.shows(on: dashboard, now: at.addingTimeInterval(16 * 60)))
    }
}

private final class GatewayRestartNowLog {
    var calls: [String] = []
    var reads = 0
}
