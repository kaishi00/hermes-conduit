//
//  HermesInboxAppStateTests.swift
//  ConduitTests
//
//  The automatic-refresh gate the queued Inbox reads use, once a server has
//  answered -32601 (HermesInbox.swift, AppState+HermesInbox.swift).
//

import XCTest
@testable import Conduit

@MainActor
final class HermesInboxAppStateTests: XCTestCase {
    func testAutomaticInboxRefreshStopsAfterAnUnsupportedAnswer() {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to create test UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.isConnected = true

        // Before the first answer, an automatic read is still worth making.
        XCTAssertTrue(appState.hermesInboxAutoRefreshAllowed)

        // The coalesced task and the rerun loop both consult this gate after
        // their waits, so the -32601 answer stops them even when it lands late.
        appState.hermesInbox.enterScope(appState.hermesInboxScopeKey)
        appState.hermesInbox.applyUnsupported(inScope: appState.hermesInboxScopeKey)
        XCTAssertFalse(appState.hermesInboxAutoRefreshAllowed)
        XCTAssertTrue(appState.isHermesInboxUnsupported)

        // A live scope on another server is asked about again.
        appState.hermesInbox.enterScope(
            HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default"),
            resetAvailability: true
        )
        XCTAssertTrue(appState.hermesInboxAutoRefreshAllowed)

        // And a dropped connection stops it too.
        appState.isConnected = false
        XCTAssertFalse(appState.hermesInboxAutoRefreshAllowed)
    }

    /// Tapping a row (or Open in its menu) brings the run's chat forward:
    /// the shell pushes it once the list stops covering it (issue 4361).
    func testOpeningAnItemUncoversTheChat() {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to create test UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.showSidebar = true

        appState.openHermesInboxItem(HermesInboxItem(
            sessionID: "cron_run_1",
            jobID: "job1",
            jobName: "Morning check",
            deliveredAt: Date(),
            preview: "All clear",
            unread: false,
            running: false
        ))

        XCTAssertFalse(appState.showSidebar)
    }
}
