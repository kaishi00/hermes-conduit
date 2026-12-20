//
//  CombinedBotActionsTests.swift
//  ConduitTests
//
//  Another combined dashboard's bot in Bots Home: its long-press menu has
//  the same items as this dashboard's bots, and every action goes to the
//  bot's own dashboard (AppState+CombinedBotActions). What can be pinned
//  without a kept connection is here: Delete Bot's rule, the notice for a
//  dashboard with no kept connection, and Share with a guest's per-host
//  capability.
//

import XCTest
@testable import Conduit

@MainActor
final class CombinedBotActionsTests: XCTestCase {
    private func bot(_ name: String) -> BotProfile {
        BotProfile(
            name: name, botTitle: nil, displayName: name, profileDescription: "", model: nil, provider: nil,
            hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: nil, lastActive: nil
        )
    }

    private func makeAppState() throws -> AppState {
        let suite = "CombinedBotActionsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppState(defaults: defaults, loadSavedConnection: false)
    }

    /// Delete Bot on another combined dashboard's bot follows the rule its own screen does: never the dashboard's
    /// primary profile, never the profile that dashboard is working in (as this phone remembers it), and never a
    /// bot only kept on the phone (its Hermes not read this run).
    func testADeletableFarBotSkipsItsDashboardsPrimaryAndWorkingProfiles() throws {
        let appState = try makeAppState()
        let far = UUID()
        XCTAssertTrue(appState.canDeleteCombinedBot(bot("furina"), in: far))
        appState.rememberActiveProfile("mira", for: far)
        XCTAssertFalse(appState.canDeleteCombinedBot(bot("mira"), in: far))
        XCTAssertTrue(appState.canDeleteCombinedBot(bot("furina"), in: far))
        var primary = bot("default")
        primary.isDefault = true
        XCTAssertFalse(appState.canDeleteCombinedBot(primary, in: far))
        var kept = bot("furina")
        kept.isKeptCopy = true
        XCTAssertFalse(appState.canDeleteCombinedBot(kept, in: far))
    }

    /// A bot whose dashboard has no kept connection answers with the one notice a bot action gives here, without
    /// asking any other dashboard; the primary profile is refused before that.
    func testFarBotActionsWithoutItsDashboardsConnectionSayConnectToHermes() async throws {
        let appState = try makeAppState()
        let far = UUID()
        let furina = bot("furina")
        let connect = AppLocalization.string("Connect to Hermes to manage bots.")
        let pinned = await appState.setCombinedBotPinned(furina, in: far, pinned: true)
        XCTAssertEqual(pinned, connect)
        let hidden = await appState.setCombinedBotHidden(furina, in: far, hidden: true)
        XCTAssertEqual(hidden, connect)
        let duplicated = await appState.duplicateCombinedBot(furina, in: far)
        XCTAssertEqual(duplicated, connect)
        let deleted = await appState.deleteCombinedBot(furina, in: far)
        XCTAssertEqual(deleted, connect)
        var primary = bot("default")
        primary.isDefault = true
        let refused = await appState.deleteCombinedBot(primary, in: far)
        XCTAssertEqual(refused, AppLocalization.string("This profile can't be deleted from here."))
    }

    /// Share with a guest and the guests client follow the bot's own host through its kept connection: neither
    /// exists for a dashboard that isn't kept connected.
    func testFarBotGuestsFollowItsOwnDashboardsKeptConnection() throws {
        let appState = try makeAppState()
        let far = UUID()
        XCTAssertFalse(appState.servesGuests(onFarDashboard: far))
        XCTAssertNil(appState.guestsClient(onFarDashboard: far))
        // Nothing awaits a plugin report for a dashboard this phone keeps no connection to.
        XCTAssertFalse(appState.awaitsFarPluginReport(far))
        XCTAssertFalse(appState.ensureFarPluginReports())
    }
}
