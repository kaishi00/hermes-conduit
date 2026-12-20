//
//  CombinedBotActionsTests.swift
//  ConduitTests
//
//  Another combined dashboard's bot in Bots Home: its long-press menu has
//  the same items as this dashboard's bots, and every action goes to the
//  bot's own dashboard (AppState+CombinedBotActions). What can be pinned
//  without a kept connection is here: which menu items a far bot is offered
//  (its own dashboard's kept connection, not the one on screen's), Delete
//  Bot's rule, the notice for a dashboard with no kept connection, and
//  Share with a guest's per-host capability.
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
    func testFarBotGuestsFollowItsOwnDashboardsKeptConnection() async throws {
        let appState = try makeAppState()
        let far = UUID()
        XCTAssertFalse(appState.servesGuests(onFarDashboard: far))
        XCTAssertNil(appState.guestsClient(onFarDashboard: far))
        // Nothing awaits a plugin report for a dashboard this phone keeps no connection to.
        let waiting = await appState.ensureFarPluginReports()
        XCTAssertFalse(waiting)
    }

    /// A far bot's manage items (Pin, Hide, Categories, Edit Bot, Duplicate, Delete) follow its own dashboard's
    /// kept connection and whether its bots were read this run (not a kept copy from an earlier visit), never the
    /// dashboard on screen's connection or bot-mode state.
    func testFarBotManageItemsFollowItsOwnDashboardsKeptConnection() throws {
        let appState = try makeAppState()
        let far = UUID()
        let furina = bot("furina")
        // Its own dashboard's kept connection: connected and read this run offers them.
        XCTAssertTrue(AppState.canManageFarBot(isKeptCopy: false, hostConnected: true))
        XCTAssertFalse(AppState.canManageFarBot(isKeptCopy: false, hostConnected: false))
        // A kept copy (its Hermes not read this run) is never written.
        XCTAssertFalse(AppState.canManageFarBot(isKeptCopy: true, hostConnected: true))
        // No kept connection to that dashboard here: its manage items aren't offered, whatever this one's is.
        XCTAssertFalse(appState.canManageCombinedBot(furina, in: far))
        var kept = furina
        kept.isKeptCopy = true
        XCTAssertFalse(appState.canManageCombinedBot(kept, in: far))
    }

    /// New Group Chat with… in a far bot's Groups submenu needs its own dashboard's kept connection, its Hermes
    /// hosting groups, and two of its own visible bots: the people you've linked and other Hermes' bots are this
    /// Hermes's Links, so they don't make a room on that dashboard.
    func testFarBotNewGroupNeedsItsOwnDashboardsGroupsAndBots() throws {
        let appState = try makeAppState()
        XCTAssertTrue(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: true, isFar: true,
                                                groupsAvailable: true, botHidden: false, visibleBots: 2))
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: true, isFar: true,
                                                 groupsAvailable: true, botHidden: false, visibleBots: 1))
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: true, isFar: true,
                                                 groupsAvailable: false, botHidden: false, visibleBots: 2))
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: false, isFar: true,
                                                 groupsAvailable: true, botHidden: false, visibleBots: 2))
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: true, isFar: true,
                                                 groupsAvailable: true, botHidden: true, visibleBots: 2))
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: true, hostConnected: true, isFar: true,
                                                 groupsAvailable: true, botHidden: false, visibleBots: 2))
        // The dashboard on screen never asks this of itself through the far rule.
        XCTAssertFalse(AppState.canStartFarGroup(isKeptCopy: false, hostConnected: true, isFar: false,
                                                 groupsAvailable: true, botHidden: false, visibleBots: 2))
        XCTAssertFalse(appState.canStartGroupWithCombinedBot(bot("furina"), in: UUID()))
    }

    /// Start a Room with… in a far bot's menu follows the room being started on the dashboard on screen and the
    /// Link that brings the bot, not the bot's own dashboard's groups or bots.
    func testFarBotStartRoomFollowsTheOnScreenRoomAndItsLink() throws {
        XCTAssertTrue(AppState.canStartFarRoom(onScreenCanStartGroups: true, botHidden: false, linkBrings: true))
        XCTAssertFalse(AppState.canStartFarRoom(onScreenCanStartGroups: false, botHidden: false, linkBrings: true))
        XCTAssertFalse(AppState.canStartFarRoom(onScreenCanStartGroups: true, botHidden: true, linkBrings: true))
        XCTAssertFalse(AppState.canStartFarRoom(onScreenCanStartGroups: true, botHidden: false, linkBrings: false))
    }
}
