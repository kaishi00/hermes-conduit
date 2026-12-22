import XCTest
@testable import Conduit

/// Switching voice mode from a call screen: saved as Settings saves it, and
/// the call starts again in the new mode, in the same chat.
@MainActor
extension AppStateVoiceCapabilityTests {
    private func makeModeSwitchAppState(classicReady: Bool = false) -> AppState {
        let defaults = makeScratchDefaults("VoiceModeSwitch")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: classicReady,
                supportsSpeech: classicReady,
                unavailableReason: classicReady ? nil : "No STT"
            ),
            isVoiceEnabled: classicReady,
            transcriptionMode: .hermes,
            appleSpeechAvailability: .ready(localeIdentifier: "en-US")
        )
        if classicReady {
            appState.voiceCapabilityRequesterForTesting = ImmediateVoiceConfigRequester(mode: .fullSupport)
        }
        return appState
    }

    private func installModeSwitchFakeGPTLive(
        in appState: AppState,
        missingConsent: @escaping @MainActor () -> LiveVoiceModeName? = { nil }
    ) -> (GPTLiveConversationController, FakeGPTLiveSessionControl) {
        let session = FakeGPTLiveSessionControl()
        let client = FakeGPTLiveClient()
        let controller = GPTLiveConversationController(
            makeSession: { _ in session },
            availability: { try await client.availability() },
            missingConsent: missingConsent,
            briefing: { "[rules]" },
            supervisor: appState.voiceBackgroundJobSupervisor,
            requestPermission: { true }
        )
        controller.startsMuted = { [weak appState] in appState?.consumeLiveCallStartsMuted(for: .gptLive) ?? false }
        _ = appState.gptLiveController
        appState.gptLiveController = controller
        return (controller, session)
    }

    @discardableResult
    private func installModeSwitchFakeGeminiLive(
        in appState: AppState,
        provider: DirectLiveProvider = .gemini,
        missingConsent: @escaping @MainActor () -> LiveVoiceModeName? = { nil }
    ) -> FakeGeminiLiveSessionControl {
        let session = FakeGeminiLiveSessionControl()
        let tokens = FakeGeminiLiveTokens()
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            missingConsent: missingConsent,
            tools: GeminiLiveToolBridge(supervisor: appState.voiceBackgroundJobSupervisor),
            input: FakeGeminiLiveInput(),
            output: FakeGeminiLiveOutput(),
            routePolicy: { .fullDuplex }
        )
        let engine: VoiceCallEngine = provider == .qwen ? .qwenLive : .geminiLive
        controller.startsMuted = { [weak appState] in appState?.consumeLiveCallStartsMuted(for: engine) ?? false }
        if provider == .qwen {
            _ = appState.qwenLiveController
            appState.qwenLiveController = controller
        } else {
            _ = appState.geminiLiveController
            appState.geminiLiveController = controller
        }
        return session
    }

    @discardableResult
    private func installModeSwitchFakeGrokLive(
        in appState: AppState,
        missingConsent: @escaping @MainActor () -> LiveVoiceModeName? = { nil }
    ) -> FakeGeminiLiveSessionControl {
        let session = FakeGeminiLiveSessionControl()
        let tokens = FakeGeminiLiveTokens()
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            missingConsent: missingConsent,
            tools: GeminiLiveToolBridge(supervisor: appState.voiceBackgroundJobSupervisor),
            input: FakeGeminiLiveInput(),
            output: FakeGeminiLiveOutput(),
            routePolicy: { .fullDuplex }
        )
        controller.startsMuted = { [weak appState] in appState?.consumeLiveCallStartsMuted(for: .grokLive) ?? false }
        _ = appState.grokLiveController
        appState.grokLiveController = controller
        return session
    }

    @discardableResult
    private func installModeSwitchFakeLocalLive(in appState: AppState) -> FakeGeminiLiveSessionControl {
        let session = FakeGeminiLiveSessionControl()
        let tokens = FakeGeminiLiveTokens()
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { try await tokens.availability() },
            tools: GeminiLiveToolBridge(supervisor: appState.voiceBackgroundJobSupervisor),
            input: FakeGeminiLiveInput(),
            output: FakeGeminiLiveOutput(),
            routePolicy: { .fullDuplex }
        )
        controller.startsMuted = { [weak appState] in appState?.consumeLiveCallStartsMuted(for: .localLive) ?? false }
        _ = appState.localLiveController
        appState.localLiveController = controller
        return session
    }

    /// Runs a live-sheet handoff while simulating SwiftUI's `onDismiss` so
    /// tests don't wait out the 1.5s dismissal ceiling.
    private func performLiveHandoff(
        on appState: AppState,
        dismissing engine: VoiceCallEngine,
        _ action: @escaping @MainActor () async -> Void
    ) async {
        let task = Task { await action() }
        await waitUntil { appState.voiceModeSwitchDismissing == engine }
        appState.liveVoiceSheetDismissed(engine)
        await task.value
    }

    func testVoiceModeChoiceNamesEachEngine() {
        for choice in VoiceModeChoice.allCases {
            XCTAssertEqual(VoiceModeChoice(engine: choice.engine), choice)
        }
        XCTAssertNil(VoiceModeChoice.classic.engine)
        XCTAssertEqual(VoiceModeChoice(engine: .localLive, localAgent: false), .classic,
                       "Local Live outside agent mode is Classic's hands-free option, as Settings lists it")
    }

    func testQwenCanSwitchToGeminiAndClassicWithoutLosingPreferences() {
        let appState = makeModeSwitchAppState()
        appState.setGeminiLiveVoice("Kore")
        appState.setQwenLiveVoice("Tina")
        appState.applyVoiceMode(.qwen)
        XCTAssertEqual(appState.configuredLiveVoiceEngine(profile: appState.activeProfile), .qwenLive)
        XCTAssertFalse(appState.isGeminiLiveEnabled)
        appState.applyVoiceMode(.gemini)
        XCTAssertFalse(appState.isQwenLiveEnabled)
        XCTAssertEqual(appState.geminiLiveVoice, "Kore")
        XCTAssertEqual(appState.qwenLiveVoice, "Tina")
        appState.applyVoiceMode(.qwen)
        appState.applyVoiceMode(.classic)
        XCTAssertFalse(appState.isQwenLiveEnabled)
        XCTAssertNil(appState.configuredLiveVoiceEngine(profile: appState.activeProfile))
    }

    func testQwenPhoneEntryWorksWithClassicDisabledAndHasInstructionsPreview() async {
        let appState = makeModeSwitchAppState()
        _ = await appState.setVoiceEnabled(false)
        appState.setQwenLiveEnabled(true)
        appState.setQwenLiveMemoryEnabled(true)
        appState.setQwenLivePersonalityEnabled(true)
        XCTAssertNotNil(appState.voiceUnavailableReason)
        XCTAssertNil(appState.phoneVoiceUnavailableReason)
        XCTAssertTrue(appState.showsComposerVoiceButton)
        let preview = appState.liveVoiceInstructionsPreview()
        XCTAssertEqual(preview?.mode, "Qwen Live")
        XCTAssertEqual(preview?.instructions.contains("SOUL.md"), true)
        appState.isConnected = false
        XCTAssertNotNil(appState.phoneVoiceUnavailableReason)
    }

    func testReopeningQwenDoesNotLetGeminiTeardownDetachItsChat() async {
        let appState = makeModeSwitchAppState()
        appState.setQwenLiveEnabled(true)
        installModeSwitchFakeGeminiLive(in: appState, provider: .qwen)
        let thread = VoiceThreadTarget(runtimeSessionID: "qwen-runtime", storedSessionID: "qwen-stored", title: "Qwen")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        appState.showQwenLiveSheet = true
        await appState.qwenLiveController.start()
        XCTAssertTrue(appState.qwenLiveController.isActive)
        XCTAssertTrue(appState.openQwenLiveConversation())
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)
        XCTAssertTrue(appState.qwenLiveController.isActive)
        appState.closeQwenLiveConversation()
    }

    func testAHandsFreeLocalCallCanMoveToClassic() {
        let appState = makeModeSwitchAppState()
        appState.setLocalLiveEnabled(true)
        appState.setLocalLiveAgent(false)

        let handsFree = appState.voiceModeSwitch(for: .localLive)
        XCTAssertEqual(handsFree.current, .classic, "listed as Settings lists it")
        XCTAssertTrue(handsFree.moves(to: .classic), "the call isn't classic voice yet")

        let classic = appState.voiceModeSwitch(for: nil)
        XCTAssertFalse(classic.moves(to: .classic), "a classic call stays as it is")
        XCTAssertTrue(classic.moves(to: .gpt))
    }

    func testApplyingAVoiceModeSavesItAsSettingsDoes() {
        let appState = makeModeSwitchAppState()

        appState.applyVoiceMode(.gpt)
        XCTAssertEqual(appState.configuredLiveVoiceEngine(profile: appState.activeProfile), .gptLive)

        appState.applyVoiceMode(.gemini)
        XCTAssertTrue(appState.isGeminiLiveEnabled)
        XCTAssertFalse(appState.isGPTLiveEnabled, "one live mode per profile")

        appState.applyVoiceMode(.local)
        XCTAssertTrue(appState.isLocalLiveEnabled)
        XCTAssertTrue(appState.isLocalLiveAgent, "Local is agent mode, as Settings picks it")
        XCTAssertFalse(appState.isGeminiLiveEnabled)

        appState.applyVoiceMode(.classic)
        XCTAssertNil(appState.configuredLiveVoiceEngine(profile: appState.activeProfile))
    }

    func testASwitchFromALocalLiveCallsOwnChatStartsTheNewModeThere() {
        let own = VoiceThreadTarget(runtimeSessionID: "rt-own", storedSessionID: "st-own", title: "Call", profile: "furina")
        let attached = VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: "st-chat", title: "Build")
        XCTAssertEqual(AppState.voiceModeSwitchThread(classicChat: nil, classicWasOpen: false, liveThread: nil, localLiveOwnChat: own), own,
                       "a Home call, or one whose chat was deleted, keeps the chat it made")
        XCTAssertEqual(AppState.voiceModeSwitchThread(classicChat: nil, classicWasOpen: false, liveThread: attached, localLiveOwnChat: own), attached)
        XCTAssertNil(AppState.voiceModeSwitchThread(classicChat: nil, classicWasOpen: true, liveThread: attached, localLiveOwnChat: own),
                     "Classic works in the open chat only")
        XCTAssertNil(AppState.voiceModeSwitchThread(classicChat: nil, classicWasOpen: false, liveThread: nil, localLiveOwnChat: own,
                                                    isDeleted: { $0 == own }),
                     "an own chat deleted since is never handed to the new mode")
    }

    func testSwitchingACallsModeStartsTheNewModeInTheSameChat() async {
        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState)
        let thread = VoiceThreadTarget(runtimeSessionID: "runtime-1", storedSessionID: "stored-1", title: "Marketing")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()
        XCTAssertTrue(gptController.isActive)
        XCTAssertEqual(appState.voiceModeSwitch(for: .gptLive).current, .gpt)

        await appState.switchVoiceMode(to: .gemini)

        XCTAssertFalse(gptController.isActive, "the GPT-Live call hangs up")
        XCTAssertFalse(appState.showGPTLiveSheet)
        XCTAssertTrue(appState.showGeminiLiveSheet, "the new mode's call screen opens")
        XCTAssertTrue(appState.isGeminiLiveEnabled, "saved as the profile's mode")
        XCTAssertFalse(appState.isGPTLiveEnabled)
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread, "the new call works in the same chat")

        // The old screen's dismissal lands after the new one is up: it
        // must not let go of the new call's chat.
        appState.liveVoiceSheetDismissed(.gptLive)
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)
        XCTAssertTrue(appState.showGeminiLiveSheet)
        XCTAssertNil(appState.minimisedLiveVoice)

        appState.closeGeminiLiveConversation()
    }

    func testSwitchingWhileDisconnectedSavesTheModeAndSaysWhyNothingStarted() async {
        let appState = makeModeSwitchAppState()
        appState.isConnected = false

        await appState.switchVoiceMode(to: .grok)

        XCTAssertTrue(appState.isGrokLiveEnabled, "the pick is still saved")
        XCTAssertFalse(appState.showGrokLiveSheet)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Reconnect to Hermes to start voice."))
    }

    /// Waits until `condition` holds, failing after a few seconds.
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testTheOldScreensDismissalDoesNotTouchANewCallOnTheSameEngine() async {
        // A hands-free Local Live call moving to Local restarts the same
        // engine; GPT-Live stands in for it here, with fakes.
        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        let thread = VoiceThreadTarget(runtimeSessionID: "runtime-2", storedSessionID: "stored-2", title: "Trip")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        let switching = Task { await appState.switchVoiceMode(to: .gpt) }
        await waitUntil { appState.voiceModeSwitchDismissing == .gptLive }
        // The old screen's dismissal lands while the switch waits for it.
        appState.liveVoiceSheetDismissed(.gptLive)
        await switching.value

        XCTAssertNil(appState.voiceModeSwitchDismissing)
        XCTAssertTrue(appState.showGPTLiveSheet, "the new call's screen is up")
        XCTAssertNil(appState.minimisedLiveVoice, "and not minimised by the old one going")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)

        appState.closeGPTLiveConversation()
    }

    /// Issue #5185: starting a Classic voice call, picking Gemini Live from the
    /// mode menu, and tapping "Not Now" on Google's consent sheet keeps the
    /// call open in Classic mode instead of ending the whole call.
    func testDecliningGeminiLiveConsentAfterSwitchingFromClassicReturnsToClassic() async {
        let appState = makeModeSwitchAppState(classicReady: true)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        appState.activeSessionId = "session-classic-1"
        appState.voiceConversationController.beginVoiceTurn(sessionID: "session-classic-1")
        appState.showVoiceSheet = true

        await appState.switchVoiceMode(to: .gemini)
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }

        XCTAssertTrue(appState.showGeminiLiveSheet)
        XCTAssertEqual(appState.voiceModeConsentFallback?.choice, .classic)
        XCTAssertEqual(appState.voiceModeConsentFallback?.awaitingMode, .geminiLive)

        await performLiveHandoff(on: appState, dismissing: .geminiLive) {
            await appState.declineLiveVoiceConsent(for: .geminiLive)
        }

        XCTAssertFalse(appState.showGeminiLiveSheet)
        XCTAssertTrue(appState.showVoiceSheet, "the Classic call reopens instead of closing the whole call")
        XCTAssertEqual(appState.activeSessionId, "session-classic-1")
        XCTAssertFalse(appState.isGeminiLiveEnabled, "saved mode returns to Classic")
        XCTAssertNil(appState.configuredLiveVoiceEngine(profile: appState.activeProfile))
        XCTAssertNil(appState.voiceModeConsentFallback)

        appState.closeVoiceConversation()
    }

    /// Sibling live providers (GPT-Live, Qwen Live, Grok Live): declining
    /// consent after switching from another live call returns to that prior
    /// mode in the same chat.
    func testDecliningConsentForSiblingLiveProvidersReturnsToPreviousLiveMode() async {
        let appState = makeModeSwitchAppState()
        appState.setGeminiLiveEnabled(true)
        let geminiSession = installModeSwitchFakeGeminiLive(in: appState)
        _ = installModeSwitchFakeGPTLive(in: appState, missingConsent: { .gptLive })
        installModeSwitchFakeGeminiLive(in: appState, provider: .qwen, missingConsent: { .qwenLive })
        installModeSwitchFakeGrokLive(in: appState, missingConsent: { .grokLive })
        let thread = VoiceThreadTarget(runtimeSessionID: "rt-live", storedSessionID: "st-live", title: "Standup")

        let targets: [(VoiceModeChoice, LiveVoiceModeName)] = [
            (.gpt, .gptLive),
            (.qwen, .qwenLive),
            (.grok, .grokLive)
        ]

        for (targetChoice, targetMode) in targets {
            appState.applyVoiceMode(.gemini)
            appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
            appState.showGeminiLiveSheet = true
            await appState.geminiLiveController.start()
            geminiSession.becomeReady()

            await performLiveHandoff(on: appState, dismissing: .geminiLive) {
                await appState.switchVoiceMode(to: targetChoice)
            }
            await waitUntil { appState.awaitingConsent(for: targetMode.voiceCallEngine) == targetMode }
            XCTAssertTrue(appState.isLiveVoiceSheetShown(targetMode))

            await performLiveHandoff(on: appState, dismissing: targetMode.voiceCallEngine) {
                await appState.declineLiveVoiceConsent(for: targetMode)
            }

            XCTAssertFalse(appState.isLiveVoiceSheetShown(targetMode))
            XCTAssertTrue(appState.showGeminiLiveSheet, "declining \(targetMode) returns to Gemini Live")
            XCTAssertTrue(appState.isGeminiLiveEnabled, "saved mode returns to Gemini Live after declining \(targetMode)")
            XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)
            XCTAssertNil(appState.voiceModeConsentFallback)

            appState.closeGeminiLiveConversation()
        }
    }

    /// Moving from one unconsented provider's consent screen to another keeps
    /// the original consented call as the fallback instead of bouncing back to
    /// the first unconsented prompt.
    func testChainedUnconsentedSwitchesReturnToOriginalMode() async {
        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        installModeSwitchFakeGeminiLive(in: appState, provider: .qwen, missingConsent: { .qwenLive })
        let thread = VoiceThreadTarget(runtimeSessionID: "rt-chain", storedSessionID: "st-chain", title: "Roadmap")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }

        await performLiveHandoff(on: appState, dismissing: .geminiLive) {
            await appState.switchVoiceMode(to: .qwen)
        }
        await waitUntil { appState.qwenLiveController.awaitingConsent == .qwenLive }
        XCTAssertEqual(appState.voiceModeConsentFallback?.choice, .gpt)
        XCTAssertEqual(appState.voiceModeConsentFallback?.awaitingMode, .qwenLive)

        await performLiveHandoff(on: appState, dismissing: .qwenLive) {
            await appState.declineLiveVoiceConsent(for: .qwenLive)
        }

        XCTAssertFalse(appState.showQwenLiveSheet)
        XCTAssertTrue(appState.showGPTLiveSheet, "returns to the original GPT-Live call")
        XCTAssertTrue(appState.isGPTLiveEnabled)
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)

        appState.closeGPTLiveConversation()
    }

    /// A hands-free Local Live call (listed as Classic in the mode menu)
    /// returns to hands-free Local Live rather than turning Local Live off.
    func testDecliningConsentFromHandsFreeLocalLiveRestoresHandsFreeLocalLive() async {
        let appState = makeModeSwitchAppState()
        appState.setLocalLiveAgent(false)
        appState.setLocalLiveEnabled(true)
        let localSession = installModeSwitchFakeLocalLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        let thread = VoiceThreadTarget(runtimeSessionID: "rt-local", storedSessionID: "st-local", title: "Local")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        appState.showLocalLiveSheet = true
        await appState.localLiveController.start()
        localSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .localLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }
        XCTAssertEqual(appState.voiceModeConsentFallback?.handsFreeLocalLive, true)

        await performLiveHandoff(on: appState, dismissing: .geminiLive) {
            await appState.declineLiveVoiceConsent(for: .geminiLive)
        }

        XCTAssertFalse(appState.showGeminiLiveSheet)
        XCTAssertTrue(appState.showLocalLiveSheet)
        XCTAssertTrue(appState.isLocalLiveEnabled)
        XCTAssertFalse(appState.isLocalLiveAgent, "hands-free Classic Local Live is preserved")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, thread)

        appState.closeLocalLiveConversation()
    }

    /// Declining consent on a fresh call that was not switched from another
    /// mode closes the call sheet as before.
    func testDecliningConsentOnFreshCallClosesTheCall() async {
        let appState = makeModeSwitchAppState()
        appState.setGeminiLiveEnabled(true)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })

        XCTAssertTrue(appState.openGeminiLiveConversation())
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }
        XCTAssertNil(appState.voiceModeConsentFallback)

        await appState.declineLiveVoiceConsent(for: .geminiLive)

        XCTAssertFalse(appState.showGeminiLiveSheet)
        XCTAssertFalse(appState.showVoiceSheet)
        XCTAssertFalse(appState.isVoiceInUse)
    }

    /// Dismissing an unconsented switched call via Close/swipe ends the call
    /// without reopening the prior one, while restoring the saved voice mode
    /// so future calls aren't stranded on an unconsented provider.
    func testDismissingUnconsentedSwitchedCallRestoresSavedModeWithoutReopening() async {
        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }

        appState.liveVoiceSheetDismissed(.geminiLive)

        XCTAssertFalse(appState.showGeminiLiveSheet)
        XCTAssertFalse(appState.showGPTLiveSheet, "explicit Close/swipe does not reopen the prior call")
        XCTAssertTrue(appState.isGPTLiveEnabled, "saved mode is restored instead of left on unconsented Gemini Live")
        XCTAssertFalse(appState.isGeminiLiveEnabled)
        XCTAssertNil(appState.voiceModeConsentFallback)
    }

    /// Granting consent clears the pending fallback and keeps the new mode.
    func testAllowingConsentClearsFallbackAndKeepsNewMode() async {
        let priorConsent = LiveVoiceProviderConsent.isGranted(.geminiLive)
        defer { LiveVoiceProviderConsent.setGranted(priorConsent, for: .geminiLive) }

        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        var missing: LiveVoiceModeName? = .geminiLive
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { missing })
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }
        XCTAssertNotNil(appState.voiceModeConsentFallback)

        missing = nil
        appState.setLiveVoiceConsent(true, for: .geminiLive)

        XCTAssertNil(appState.voiceModeConsentFallback)
        XCTAssertTrue(appState.isGeminiLiveEnabled)

        appState.closeGeminiLiveConversation()
    }

    /// A muted live call that switches to an unconsented provider and taps
    /// "Not Now" reopens with its microphone still muted before capture starts.
    func testDecliningConsentPreservesDepartingCallsMicrophoneMute() async {
        let appState = makeModeSwitchAppState()
        appState.setGeminiLiveEnabled(true)
        let geminiSession = installModeSwitchFakeGeminiLive(in: appState)
        _ = installModeSwitchFakeGPTLive(in: appState, missingConsent: { .gptLive })
        appState.showGeminiLiveSheet = true
        await appState.geminiLiveController.start()
        geminiSession.becomeReady()
        appState.geminiLiveController.setMicrophoneMuted(true)
        XCTAssertTrue(appState.geminiLiveController.isMicrophoneMuted)

        await performLiveHandoff(on: appState, dismissing: .geminiLive) {
            await appState.switchVoiceMode(to: .gpt)
        }
        await waitUntil { appState.gptLiveController.awaitingConsent == .gptLive }
        XCTAssertEqual(appState.voiceModeConsentFallback?.microphoneMuted, true)

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.declineLiveVoiceConsent(for: .gptLive)
        }
        await waitUntil { appState.geminiLiveController.isActive }

        XCTAssertTrue(appState.showGeminiLiveSheet)
        XCTAssertTrue(appState.geminiLiveController.isMicrophoneMuted, "restored call stays muted")
        XCTAssertNil(appState.consentFallbackStartsMutedEngine, "one-shot mute consumed")

        appState.closeGeminiLiveConversation()
    }

    /// Declining consent after a same-dashboard profile mismatch still restores
    /// the departing profile's saved voice mode instead of stranding it on the
    /// unconsented provider.
    func testDecliningConsentAfterProfileMismatchRestoresDepartingProfilesSavedMode() async {
        let appState = makeModeSwitchAppState()
        let departingProfile = appState.activeProfile
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }
        XCTAssertEqual(appState.configuredLiveVoiceEngine(profile: departingProfile), .geminiLive)

        appState.activeProfile = "other-profile"
        await appState.declineLiveVoiceConsent(for: .geminiLive)

        XCTAssertFalse(appState.showGeminiLiveSheet)
        XCTAssertNil(appState.voiceModeConsentFallback)
        XCTAssertEqual(
            appState.configuredLiveVoiceEngine(profile: departingProfile),
            .gptLive,
            "departing profile's saved mode is restored even after a profile mismatch"
        )
    }

    /// A boundary teardown (`stop*LiveConversation`'s early branch when no sheet
    /// is shown) clears a stale fallback without overwriting the saved mode.
    func testBoundaryTeardownClearsConsentFallbackWithoutRestoring() {
        let appState = makeModeSwitchAppState()
        appState.setGeminiLiveEnabled(true)
        appState.voiceModeConsentFallback = VoiceModeConsentFallback(
            choice: .gpt,
            awaitingMode: .geminiLive,
            profile: appState.activeProfile,
            dashboardID: appState.activeDashboardID
        )

        appState.stopGeminiLiveConversation()

        XCTAssertNil(appState.voiceModeConsentFallback)
        XCTAssertTrue(appState.isGeminiLiveEnabled, "early boundary teardown does not restore a non-awaiting mode")
    }

    /// Changing the saved voice mode in Settings while the consent sheet is up
    /// suppresses restoring the old fallback when the sheet closes.
    func testSettingsModeChangeWhileAwaitingConsentSuppressesFallbackRestore() async {
        let appState = makeModeSwitchAppState()
        appState.setGPTLiveEnabled(true)
        let (gptController, gptSession) = installModeSwitchFakeGPTLive(in: appState)
        installModeSwitchFakeGeminiLive(in: appState, missingConsent: { .geminiLive })
        appState.showGPTLiveSheet = true
        await gptController.start()
        gptSession.becomeReady()

        await performLiveHandoff(on: appState, dismissing: .gptLive) {
            await appState.switchVoiceMode(to: .gemini)
        }
        await waitUntil { appState.geminiLiveController.awaitingConsent == .geminiLive }

        // User picks Qwen Live in Settings while Gemini's consent sheet is up:
        // setQwenLiveEnabled saves Qwen and closes Gemini, and must not get
        // overwritten back to GPT-Live.
        appState.setQwenLiveEnabled(true)

        XCTAssertNil(appState.voiceModeConsentFallback)
        XCTAssertTrue(appState.isQwenLiveEnabled)
        XCTAssertFalse(appState.isGPTLiveEnabled)
        XCTAssertFalse(appState.isGeminiLiveEnabled)
    }
}
