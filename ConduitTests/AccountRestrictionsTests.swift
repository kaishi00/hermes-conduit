//
//  AccountRestrictionsTests.swift
//  ConduitTests
//
//  Surfaces a Hermes server refuses to a restricted account (issue 5183):
//  which failures mean that, how it is kept per dashboard, and what the
//  app does with it instead of "Update Hermes" and Try Again.
//

import XCTest
@testable import Conduit

@MainActor
final class AccountRestrictionsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "AccountRestrictionsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    // MARK: - What counts as a refusal to this account

    private func refused(_ message: String, asked method: String, code: Int? = -32601, reason: String? = nil) -> RpcError {
        var error = RpcError(code: code, message: message, reason: reason)
        error.method = method
        return error
    }

    /// Something in front of Hermes passes a call this account may not make
    /// on as one nobody has: the -32601 names another method than the one
    /// asked for. A Hermes that predates the call names that call, and stays
    /// "update Hermes".
    func testAMissingMethodNamingAnotherCallIsARefusalAndOneNamingItselfIsNot() {
        XCTAssertTrue(AccountRefusal.matches(refused("unknown method: gateway.refused", asked: "profiles.list")))
        XCTAssertFalse(AccountRefusal.matches(refused("unknown method: profiles.list", asked: "profiles.list")))
        XCTAssertFalse(AccountRefusal.matches(refused("method not found", asked: "profiles.list")))
        XCTAssertFalse(AccountRefusal.matches(RpcError(code: -32601, message: "unknown method: x.y")),
                       "With no method recorded nothing says which call it was")
        XCTAssertFalse(AccountRefusal.matches(refused("unknown method: other", asked: "profiles.list", code: 4000)))
    }

    /// A -32601 that explains itself in words other than a missing method
    /// is a refusal; an empty one says nothing either way.
    func testAMissingMethodCodeWithAnExplanationIsARefusal() {
        XCTAssertTrue(AccountRefusal.matches(refused("This feature is not available in a guest trial.", asked: "profiles.list")))
        XCTAssertFalse(AccountRefusal.matches(refused("Method not found", asked: "profiles.list")))
        XCTAssertFalse(AccountRefusal.matches(refused("no such method", asked: "cron.list")))
        XCTAssertFalse(AccountRefusal.matches(refused("  ", asked: "profiles.list")))
    }

    func testAnExplicitReasonIsARefusalWhateverTheCode() {
        XCTAssertTrue(AccountRefusal.matches(refused("not for you", asked: "cron.list", code: 4003, reason: AccountRefusal.reason)))
        XCTAssertFalse(AccountRefusal.matches(refused("not for you", asked: "cron.list", code: 4003, reason: "SESSION_NOT_OWNED")))
    }

    /// A 403 that reached a screen as `.http` is a signed-in account turned
    /// away; the ones about one chat or one profile aren't about the surface.
    func testASignedIn403IsARefusalExceptForOneChatOrProfile() {
        XCTAssertTrue(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 403, detail: "guest_route_forbidden")))
        XCTAssertTrue(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 403, detail: AccountRefusal.reason)))
        XCTAssertFalse(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 403, detail: "profile_mismatch")))
        XCTAssertFalse(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 403, detail: DashboardTicketBridgeError.signInRefreshedDetail)))
        XCTAssertFalse(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 404, detail: "Not Found")))
        XCTAssertFalse(AccountRefusal.matches(DashboardTicketBridgeError.http(status: 500, detail: "boom")))
        XCTAssertFalse(AccountRefusal.matches(DashboardTicketBridgeError.signInRequired))
        XCTAssertFalse(AccountRefusal.matches(URLError(.notConnectedToInternet)))
    }

    func testTheNamedMethodIsReadOnlyFromAnUnknownMethodMessage() {
        XCTAssertEqual(AccountRefusal.namedMethod("unknown method: cron.list"), "cron.list")
        XCTAssertEqual(AccountRefusal.namedMethod("Unknown method:   a.b "), "a.b")
        XCTAssertNil(AccountRefusal.namedMethod("unknown method: "))
        XCTAssertNil(AccountRefusal.namedMethod("method not found"))
    }

    // MARK: - Kept per dashboard

    func testRestrictionsAreKeptPerDashboardAcrossALaunchAndLeaveWhenTheSurfaceLoads() {
        let guest = UUID()
        let owner = UUID()
        var restrictions = AccountRestrictions(defaults: defaults)
        XCTAssertTrue(restrictions.set(.bots, restricted: true, for: guest))
        XCTAssertFalse(restrictions.set(.bots, restricted: true, for: guest), "Twice changes nothing")
        XCTAssertTrue(restrictions.set(.kanban, restricted: true, for: guest))
        XCTAssertFalse(restrictions.set(.bots, restricted: true, for: nil), "No dashboard, nothing kept")
        defaults.set(restrictions.stored, forKey: AccountRestrictions.key)

        let relaunched = AccountRestrictions(defaults: defaults)
        XCTAssertEqual(relaunched.surfaces(for: guest), [.bots, .kanban])
        XCTAssertEqual(relaunched.surfaces(for: owner), [], "Another dashboard is untouched")

        var opened = relaunched
        XCTAssertTrue(opened.set(.bots, restricted: false, for: guest))
        XCTAssertTrue(opened.set(.kanban, restricted: false, for: guest))
        XCTAssertTrue(opened.byDashboard.isEmpty, "A dashboard with nothing refused keeps no entry")
    }

    func testAStoredSurfaceThisBuildDoesNotKnowIsDropped() {
        let id = UUID()
        defaults.set([id.uuidString: ["bots", "someday"]], forKey: AccountRestrictions.key)
        XCTAssertEqual(AccountRestrictions(defaults: defaults).surfaces(for: id), [.bots])
    }

    // MARK: - Tabs

    func testRefusedSurfacesGreyTheirTabsAndTasksOnlyWhenBothPagesAre() {
        XCTAssertEqual(V2Tab.restricted(by: [.bots]), [.bots])
        XCTAssertEqual(V2Tab.restricted(by: [.kanban]), [], "Scheduled is still there")
        XCTAssertEqual(V2Tab.restricted(by: [.kanban, .scheduledJobs]), [.tasks])
        XCTAssertEqual(V2Tab.restricted(by: [.studio, .profileSettings]), [.studio])
    }

    /// Bots comes first in the standard order: with it refused the app opens
    /// on Sessions, never on a dead end.
    func testConduitNeverOpensOnARefusedTab() {
        let layout = V2TabLayout.standard
        XCTAssertEqual(layout.first, .bots)
        XCTAssertEqual(layout.first(without: V2Tab.restricted(by: [.bots])), .chats)
    }

    // MARK: - Settings rows

    func testOnlyTheProfilesOwnPagesAreGreyedByARefusedConfig() {
        XCTAssertEqual(SettingsDestination.model.restrictedSurface, .profileSettings)
        XCTAssertEqual(SettingsDestination.advanced.restrictedSurface, .profileSettings)
        XCTAssertEqual(SettingsDestination.capabilities.restrictedSurface, .skillsAndTools)
        XCTAssertEqual(SettingsDestination.credentialVault.restrictedSurface, .passwords)
        XCTAssertEqual(SettingsDestination.pulse.restrictedSurface, .pulse)
        XCTAssertNil(SettingsDestination.chat.restrictedSurface, "Chat keeps the phone's own settings")
        XCTAssertNil(SettingsDestination.appearance.restrictedSurface)
        XCTAssertNil(SettingsDestination.voice.restrictedSurface)
    }

    // MARK: - Studio

    func testStudioTellsAHostedHermesFromAnAccountTurnedAway() {
        XCTAssertFalse(StudioWords.refusesAccount(StudioFilmsClient.Failure.refused("This Hermes is hosted, so Studio keeps films on your computer only")))
        XCTAssertFalse(StudioWords.refusesAccount(StudioFilmsClient.Failure.refused(nil)))
        XCTAssertTrue(StudioWords.refusesAccount(StudioFilmsClient.Failure.refused("Conduit Studio answers the dashboard's owner only")))
        XCTAssertEqual(StudioWords.failure(StudioFilmsClient.Failure.refused("guest_route_forbidden")), RestrictedSurfaceText.title)
    }

    // MARK: - AppState

    private func makeAppState(dashboardID: UUID, botRoster: @escaping (HermesClient) async throws -> BotRosterSnapshot) -> AppState {
        let registry = SavedDashboardRegistry(
            activeDashboardID: dashboardID,
            dashboards: [SavedDashboard(id: dashboardID, label: "Guest", normalizedURL: "https://guest.example")]
        )
        let store = ChatResumeStore(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: store),
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(botRoster: botRoster),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://guest.example", ticket: "ticket"),
            profile: "default"
        )
        appState.isConnected = true
        return appState
    }

    /// The guest's first launch: Bots refused, recorded for the next launch,
    /// no Retry scheduled. A roster that loads later gives Bots back.
    func testARefusedRosterRestrictsBotsAndALoadedOneGivesThemBack() async {
        let id = UUID()
        var refuses = true
        let appState = makeAppState(dashboardID: id) { _ in
            if refuses {
                var error = RpcError(code: -32601, message: "unknown method: gateway.refused")
                error.method = "profiles.list"
                throw error
            }
            return BotRosterSnapshot(bots: [], supportsBotProtocol: true)
        }
        XCTAssertEqual(appState.activeDashboardID, id)

        await appState.refreshBotRoster()
        XCTAssertEqual(appState.botModePhase, .gatewayUnsupported)
        XCTAssertTrue(appState.isRestricted(.bots))
        XCTAssertEqual(AccountRestrictions(defaults: defaults).surfaces(for: id), [.bots], "Kept for the next launch")

        refuses = false
        await appState.refreshBotRoster()
        XCTAssertEqual(appState.botModePhase, .available)
        XCTAssertFalse(appState.isRestricted(.bots))
    }

    /// A Hermes that predates Bot Mode still says "Update Hermes", and
    /// nothing is recorded as refused.
    func testAnOlderHermesIsNotARestrictedAccount() async {
        let id = UUID()
        let appState = makeAppState(dashboardID: id) { _ in
            var error = RpcError(code: -32601, message: "unknown method: profiles.list")
            error.method = "profiles.list"
            throw error
        }
        await appState.refreshBotRoster()
        XCTAssertEqual(appState.botModePhase, .gatewayUnsupported)
        XCTAssertFalse(appState.isRestricted(.bots))
    }

    /// A refused scheduled-jobs read never puts its error on the line a
    /// chat's composer shows.
    func testARefusedSurfaceWritesNoErrorLine() {
        let id = UUID()
        let appState = makeAppState(dashboardID: id) { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: true) }
        XCTAssertTrue(appState.noteSurfaceRefusal(.scheduledJobs, DashboardTicketBridgeError.http(status: 403, detail: "guest_route_forbidden"), dashboardID: id))
        XCTAssertFalse(appState.noteSurfaceRefusal(.scheduledJobs, URLError(.timedOut), dashboardID: id))
        XCTAssertTrue(appState.isRestricted(.scheduledJobs))
        XCTAssertNil(appState.errorMessage)
        appState.noteSurfaceOpened(.scheduledJobs, dashboardID: id)
        XCTAssertFalse(appState.isRestricted(.scheduledJobs))
    }
}
