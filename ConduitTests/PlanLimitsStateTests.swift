import XCTest
@testable import Conduit

/// Issue 3847: the context ring's dot and the Context sheet's Plan limits
/// show only the quota read for the chat on screen's dashboard and profile,
/// as the Plan limits widget keeps its read for the one it was made for.
@MainActor
final class PlanLimitsStateTests: XCTestCase {
    private func makeAppState() -> AppState {
        AppState(
            defaults: makeScratchDefaults("PlanLimitsStateTests"),
            loadSavedConnection: false,
            chatResumeLifecycleOperations: .live
        )
    }

    private let quotas = ProviderQuota.list(from: ["providers": [
        ["slug": "openai-codex", "name": "OpenAI Codex", "usage": ["windows": [["label": "Session", "used_percent": 28] as [String: Any]]]] as [String: Any],
        ["slug": "anthropic", "name": "Anthropic", "usage": ["windows": [["label": "Session", "used_percent": 84] as [String: Any]]]] as [String: Any],
    ] as [[String: Any]]])

    func testTheRingAndTheSheetShowOnlyTheReadForTheChatsDashboardAndProfile() {
        let appState = makeAppState()
        appState.updateChatRuntimeState { $0.provider = "anthropic" }
        appState.planLimits = [PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile): PlanLimitsRead(quotas: quotas, askedAt: Date())]

        XCTAssertEqual(appState.planLimitsOnScreen.inUse?.slug, "anthropic")
        XCTAssertEqual(appState.planLimitsOnScreen.others.map(\.slug), ["openai-codex"])
        XCTAssertEqual(appState.planAlertOnScreen?.alert, .low)
        XCTAssertTrue(appState.planAlertOnScreen?.text.hasPrefix("Anthropic: ") == true)
        XCTAssertEqual(ComposerInputs(appState, chat: appState).planAlert, appState.planAlertOnScreen, "the composer redraws when the dot changes")
        XCTAssertTrue(ComposerUpdates(appState).chat === appState, "the chat on screen's composer writes to AppState itself")

        // Another profile's read never shows under this one.
        appState.planLimits = [PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile + "-other"): PlanLimitsRead(quotas: quotas, askedAt: Date())]
        XCTAssertNil(appState.planLimitsOnScreen.inUse)
        XCTAssertTrue(appState.planLimitsOnScreen.others.isEmpty)
        XCTAssertNil(appState.planAlertOnScreen)

        // Nor another dashboard's.
        appState.planLimits = [PlanLimitsOwner(dashboardID: UUID(), profile: appState.activeProfile): PlanLimitsRead(quotas: quotas, askedAt: Date())]
        XCTAssertNil(appState.planAlertOnScreen)
    }

    func testAnAnswerForAnotherProfileDoesntReplaceTheOneShown() {
        let appState = makeAppState()
        appState.updateChatRuntimeState { $0.provider = "anthropic" }
        appState.notePlanLimitsAnswer(quotas, dashboardID: appState.activeDashboardID, profile: appState.activeProfile)
        XCTAssertEqual(appState.planLimitsOnScreen.inUse?.slug, "anthropic")

        appState.notePlanLimitsAnswer([], dashboardID: appState.activeDashboardID, profile: appState.activeProfile + "-other")
        XCTAssertEqual(appState.planLimitsOnScreen.inUse?.slug, "anthropic", "a read that lands after a profile switch is dropped")
    }

    func testAChatOpenedInPlaceShowsItsOwnDashboardsReadAndKeepsItBesideTheOneOnScreen() {
        let appState = makeAppState()
        let onScreen = PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile)
        let far = PlanLimitsOwner(dashboardID: UUID(), profile: "work")
        appState.planLimits = [onScreen: PlanLimitsRead(quotas: quotas, askedAt: Date())]
        appState.farChat = FarChatOwner(dashboardID: far.dashboardID!, profile: far.profile)

        XCTAssertEqual(appState.planLimitsOwnerOnScreen, far)
        XCTAssertTrue(appState.planLimitsOnScreen.others.isEmpty, "the dashboard on screen's quota never shows over the far chat's")

        appState.planLimits[far] = PlanLimitsRead(quotas: Array(quotas.prefix(1)), askedAt: Date())
        XCTAssertEqual(appState.planLimitsOnScreen.others.map(\.slug), ["openai-codex"])

        // A Settings > Usage read on screen lands beside it, not over it.
        appState.notePlanLimitsAnswer([], dashboardID: onScreen.dashboardID, profile: onScreen.profile)
        XCTAssertEqual(appState.planLimitsOnScreen.others.map(\.slug), ["openai-codex"])

        appState.farChat = nil
        XCTAssertEqual(appState.planLimitsOwnerOnScreen, onScreen)
        XCTAssertTrue(appState.planLimitsOnScreen.others.isEmpty)
    }

    func testAnotherProviderWithNoQuotaLineIsntListed() {
        let appState = makeAppState()
        appState.updateChatRuntimeState { $0.provider = "openrouter" }
        let unreported = ProviderQuota.list(from: ["providers": [
            // Signed out of its only account: a quota, but no line to draw.
            ["slug": "gemini", "name": "Gemini", "usage": ["accounts": [["id": "a", "state": "unavailable"] as [String: Any]]]] as [String: Any],
        ] as [[String: Any]]])
        XCTAssertEqual(unreported.count, 1)
        XCTAssertNil(unreported.first?.summary)
        appState.planLimits = [PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile): PlanLimitsRead(quotas: unreported + quotas, askedAt: Date())]
        XCTAssertNil(appState.planLimitsOnScreen.inUse)
        XCTAssertEqual(appState.planLimitsOnScreen.others.map(\.slug), ["openai-codex", "anthropic"], "the card never lists a provider with no line")
    }

    func testTheSheetReadsSoonerThanTheRing() {
        XCTAssertLessThan(AppState.planLimitsSheetMaxAge, AppState.planLimitsRingMaxAge)
        XCTAssertEqual(AppState.planLimitsRingMaxAge, 300)
    }
}
