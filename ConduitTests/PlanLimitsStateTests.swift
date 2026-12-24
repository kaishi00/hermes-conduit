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

    /// The ring's read waits for the chat on screen to be read back: Hermes
    /// answers a socket's requests one at a time, and `model.options` sent
    /// as a return reconnected held the chat's resume a second (2026-12-17).
    func testTheRingsReadWaitsUntilTheChatOnScreenIsReadBack() async throws {
        let appState = makeAppState()
        appState.isConnected = true
        appState.turnState = .reconnecting
        let owner = PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile)

        // The chat is read back 0.4 s from now; the ring's read returns only after that.
        let readBack = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            XCTAssertNil(appState.planLimits[owner], "nothing asked while the chat is being read back")
            appState.turnState = .idle
        }
        let started = Date()
        await appState.refreshPlanLimits(maxAge: AppState.planLimitsRingMaxAge, afterChatOnScreen: true)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.4, "the read waited for the chat")
        await readBack.value
        XCTAssertNotNil(appState.planLimits[owner], "asked once the chat was read back")
        XCTAssertGreaterThan(appState.planLimits[owner]?.askedAt ?? .distantPast, started)

        // The sheet, opened to look, asks at once.
        appState.planLimits = [:]
        appState.turnState = .reconnecting
        await appState.refreshPlanLimits(maxAge: AppState.planLimitsSheetMaxAge)
        XCTAssertNotNil(appState.planLimits[owner])
    }

    /// The composer's reasoning menu lists the levels the chat's model takes
    /// on its own dashboard and profile, and the full ladder where nothing
    /// narrower was read.
    func testTheReasoningMenuListsTheLevelsTheChatsModelTakes() {
        let appState = makeAppState()
        appState.updateChatRuntimeState {
            $0.provider = "custom:gufo"
            $0.model = "Qwen4-35B-A3B"
        }
        let answer: [String: Any] = ["providers": [[
            "slug": "gufo", "name": "Gufo", "aliases": ["custom:gufo", "gufo"],
            "capabilities": ["Qwen4-35B-A3B": ["reasoning": true, "reasoning_efforts": ["none", "low", "high"]] as [String: Any]],
        ] as [String: Any]]]
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases)

        let onScreen = PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile)
        appState.noteReasoningLevels(in: answer, for: PlanLimitsOwner(dashboardID: onScreen.dashboardID, profile: onScreen.profile + "-other"))
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases, "another profile's never narrows this one")

        appState.noteReasoningLevels(in: answer, for: onScreen)
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low, .high])
        XCTAssertEqual(ComposerInputs(appState, chat: appState).reasoningLevels, [.off, .low, .high], "the composer redraws when an answer lands")

        appState.updateChatRuntimeState { $0.model = "deepseek-local" }
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases)

        // The declaration taken out of config.yaml gives the ladder back.
        appState.updateChatRuntimeState { $0.model = "Qwen4-35B-A3B" }
        appState.noteReasoningLevels(in: ["providers": [["slug": "gufo"]]], for: onScreen)
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases)
    }

    private func reasoningAnswer(_ efforts: [String]) -> [String: Any] {
        ["providers": [[
            "slug": "gufo", "name": "Gufo",
            "capabilities": ["qwen": ["reasoning": true, "reasoning_efforts": efforts] as [String: Any]],
        ] as [String: Any]]]
    }

    /// A Bot Chat runs in its bot's profile whatever profile is in use, so
    /// its menu follows what that profile's config declares.
    func testABotChatsReasoningMenuFollowsItsBotsProfile() {
        let appState = makeAppState()
        appState.updateChatRuntimeState {
            $0.provider = "gufo"
            $0.model = "qwen"
        }
        let dashboardID = appState.activeDashboardID
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "high"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: appState.activeProfile))
        appState.activeSessionId = "bot-runtime"
        appState.noteBotChatSessionForTesting("bot-runtime", profile: "atlas")
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases, "the profile in use's never narrows its bot's")

        appState.noteReasoningLevels(in: reasoningAnswer(["none", "low"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: "atlas"))
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
        appState.activeSessionId = "another"
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .high])

        // Nor is a voice job's chat always the profile in use's.
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: appState.activeProfile)
        client.noteSessionProfile("atlas", for: ["job"])
        appState.client = client
        appState.activeSessionId = "job"
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
    }

    /// So does a Bot Chat kept in the pane or a window, left with another
    /// profile in use.
    func testAKeptBotChatsReasoningMenuFollowsItsBotsProfile() {
        let appState = makeAppState()
        let dashboardID = UUID()
        let state = ChatState()
        state.followedRuntime.provider = "gufo"
        state.followedRuntime.model = "qwen"
        let kept = BackgroundChat(
            sessionIDs: ["bot-runtime"], durableSessionID: nil, title: "Atlas",
            dashboardID: dashboardID, profile: "default", isBotChat: true,
            botChatCopyOwner: BackgroundChat.BotChatCopyOwner(bot: "atlas", openAs: "bot-runtime"), state: state
        )
        let composer = KeptComposerChat(kept, appState: appState)
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "high"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: "default"))
        XCTAssertEqual(composer.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases)
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "low"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: "atlas"))
        XCTAssertEqual(composer.reasoningLevelsOnScreen, [.off, .low])
    }

    /// And a voice job's chat, by the profile its session was opened for.
    func testAKeptVoiceJobChatsReasoningMenuFollowsItsOwnProfile() {
        let appState = makeAppState()
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        client.noteSessionProfile("atlas", for: ["job"])
        appState.client = client
        let dashboardID = UUID()
        let state = ChatState()
        state.followedRuntime.provider = "gufo"
        state.followedRuntime.model = "qwen"
        let kept = BackgroundChat(
            sessionIDs: ["job", "stored-job"], durableSessionID: "stored-job", title: "Job",
            dashboardID: dashboardID, profile: "default", isBotChat: false, state: state
        )
        XCTAssertEqual(appState.keptChatRunsIn(kept), "atlas")
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "high"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: "default"))
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "low"]), for: PlanLimitsOwner(dashboardID: dashboardID, profile: "atlas"))
        XCTAssertEqual(KeptComposerChat(kept, appState: appState).reasoningLevelsOnScreen, [.off, .low])

        // A client on another profile taking the dashboard's socket names
        // the profile a left chat was on, never over the job's own.
        let plain = BackgroundChat(
            sessionIDs: ["plain"], durableSessionID: "plain", title: "Plain",
            dashboardID: dashboardID, profile: "default", isBotChat: false, state: ChatState()
        )
        appState.backgroundChats = [kept, plain]
        let next = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "work")
        next.inheritSessionProfiles(from: client)
        appState.noteFollowedChatProfiles(of: dashboardID, on: next)
        XCTAssertEqual(next.sessionProfile(for: "job"), "atlas")
        XCTAssertEqual(next.sessionProfile(for: "stored-job"), "atlas", "its other id too, noted or not")
        XCTAssertEqual(next.sessionProfile(for: "plain"), "default")

        // What its box sends there names the job's profile, not the one in
        // use when it was left.
        let sender = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "work")
        appState.noteKeptChatProfile(kept, for: "job", on: sender)
        appState.noteKeptChatProfile(plain, for: "plain", on: sender)
        XCTAssertEqual(sender.sessionProfile(for: "job"), "atlas")
        XCTAssertEqual(sender.sessionProfile(for: "plain"), "default")

        // Known as it was left, it stays the job's once its client is on
        // that profile, which forgets its own, or had another for the id.
        let left = BackgroundChat(
            sessionIDs: ["left"], durableSessionID: "left", title: "Left job",
            dashboardID: dashboardID, profile: "default", runsIn: "atlas", isBotChat: false, state: ChatState()
        )
        let jobs = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "atlas")
        jobs.noteSessionProfile("default", for: ["left"])
        appState.noteKeptChatProfile(left, for: "left", on: jobs)
        XCTAssertNil(jobs.sessionProfile(for: "left"), "its requests name none: the client's own")
        appState.client = jobs
        XCTAssertEqual(appState.keptChatRunsIn(left), "atlas")
        appState.client = client

        // The same for the one open in place there.
        appState.backgroundChats = []
        appState.activeSessionId = "job"
        appState.farChat = FarChatOwner(dashboardID: dashboardID, profile: "default")
        let another = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "work")
        another.inheritSessionProfiles(from: client)
        appState.noteFollowedChatProfiles(of: dashboardID, on: another)
        XCTAssertEqual(another.sessionProfile(for: "job"), "atlas")
    }

    /// A new chat's menu follows the model picked for it, as its chip does,
    /// not the one the last chat ran.
    func testANewChatsReasoningMenuFollowsTheModelPickedForIt() {
        let appState = makeAppState()
        appState.updateChatRuntimeState {
            $0.provider = "openai"
            $0.model = "gpt-6"
        }
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "low"]), for: appState.planLimitsOwnerInScope)
        XCTAssertEqual(appState.reasoningLevelsOnScreen, ReasoningEffortLevel.allCases)

        XCTAssertTrue(appState.stageNewChatModel("qwen", provider: "gufo"))
        XCTAssertEqual(appState.modelRouteOnScreen.model, "qwen")
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
    }

    /// Two reads can be out at once (the ring's and a picker's): the one
    /// asked last is the one that counts, whichever lands last.
    func testAnOlderAnswerLandingLateLeavesTheNewerLevels() {
        let appState = makeAppState()
        appState.updateChatRuntimeState {
            $0.provider = "gufo"
            $0.model = "qwen"
        }
        let owner = appState.planLimitsOwnerInScope
        let older = appState.nextKeptAnswerTurn()
        let newer = appState.nextKeptAnswerTurn()
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "low"]), for: owner, turn: newer)
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "high"]), for: owner, turn: older)
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
        appState.noteReasoningLevels(in: reasoningAnswer(["none", "max"]), for: owner)
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low], "nor does a kept one")
    }

    func testTheSheetReadsSoonerThanTheRing() {
        XCTAssertLessThan(AppState.planLimitsSheetMaxAge, AppState.planLimitsRingMaxAge)
        XCTAssertEqual(AppState.planLimitsRingMaxAge, 300)
    }
}
