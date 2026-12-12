//
//  VoiceSetupIssueTests.swift
//  Conduit
//
//  Voice failures name what to fix and where: the cause AppState and the
//  live controllers report, the CarPlay Error title built from it (a bare
//  "Voice unavailable" read as CarPlay not working), and the phone's
//  messages.
//

import CarPlay
import XCTest
@testable import Conduit

// An extension of an existing suite rather than a new class: the hosted
// CI plan caps the classes each unit lane runs.
extension CarPlayVoiceCoordinatorTests {
    private static let setupIssueCases: [VoiceSetupIssue] = [
        .notConnected,
        .voiceOff,
        .microphoneDenied,
        .speechRecognitionDenied,
        .speechRecognitionUnsupported(locale: "xx-XX"),
        .noSpeechToText(detail: nil),
        .noTextToSpeech,
        .liveModeNotSetUp(.geminiLive),
        .liveModeNotSetUp(.gptLive),
        .liveModeNotSetUp(.grokLive),
        .liveModeNotSetUp(.localLive),
        .notifierPluginMissing,
        .notifierPluginOff(detail: nil),
        .notifierPluginOff(detail: "Enable conduit_push on Hermes."),
    ]

    // MARK: - Titles and messages

    func testCarPlayTitlesAreShortAndLongestFirst() {
        for issue in Self.setupIssueCases {
            let titles = issue.carPlayTitleVariants
            XCTAssertFalse(titles.isEmpty, "\(issue)")
            for title in titles {
                XCTAssertLessThan(title.count, 40, "\(issue): \(title)")
            }
            XCTAssertEqual(titles, titles.sorted { $0.count > $1.count }, "CarPlay picks the longest that fits")
        }
    }

    func testVoiceOffSaysWhereToTurnItOn() {
        XCTAssertEqual(VoiceSetupIssue.voiceOff.carPlayTitleVariants.first, "Voice is off: Conduit Settings > Voice")
        XCTAssertTrue(VoiceSetupIssue.voiceOff.message.contains("Settings > Voice"))
        XCTAssertTrue(VoiceSetupIssue.noTextToSpeech.message.contains("Settings > Voice"))
        XCTAssertTrue(VoiceSetupIssue.noSpeechToText(detail: nil).message.contains("Settings > Voice"))
        XCTAssertTrue(VoiceSetupIssue.microphoneDenied.message.contains("iPhone Settings > Conduit"))
    }

    /// Issue 2208: on a Mac the iPad app's settings URLs opened its own
    /// settings window, and the words named iPhone Settings. Each place
    /// to allow something is worded for the device, and a Mac's Open
    /// Settings goes to that pane of System Settings.
    func testPermissionTextsAndSettingsLinksFollowTheDevice() {
        XCTAssertEqual(SystemSettings.worded(iPhone: "phone", iPad: "pad", mac: "mac", on: .iPhone), "phone")
        XCTAssertEqual(SystemSettings.worded(iPhone: "phone", iPad: "pad", mac: "mac", on: .iPad), "pad")
        XCTAssertEqual(SystemSettings.worded(iPhone: "phone", iPad: "pad", mac: "mac", on: .mac), "mac")
        XCTAssertEqual(
            SystemSettings.macURL(for: .notifications, bundleID: "com.milim.relay")?.absoluteString,
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.milim.relay"
        )
        XCTAssertEqual(
            SystemSettings.macURL(for: .microphone, bundleID: "com.milim.relay")?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
        let panes: [SystemSettings.Pane] = [.notifications, .microphone, .speechRecognition, .camera, .location, .contacts]
        XCTAssertEqual(Set(panes.compactMap { SystemSettings.macURL(for: $0, bundleID: nil)?.absoluteString }).count, panes.count)
        // The unit tests run on an iPhone simulator.
        XCTAssertEqual(SystemSettings.notificationsOffText, "Notifications are off for Conduit in iPhone Settings.")
    }

    func testOnlyTheErrorStateTakesTheIssueTitle() {
        XCTAssertEqual(
            CarPlayVoiceState.error.titleVariants(errorIssue: .voiceOff),
            VoiceSetupIssue.voiceOff.carPlayTitleVariants
        )
        XCTAssertEqual(CarPlayVoiceState.error.titleVariants(errorIssue: nil), CarPlayVoiceState.error.titleVariants)
        XCTAssertEqual(CarPlayVoiceState.ready.titleVariants(errorIssue: .voiceOff), ["Ready"])
    }

    func testTemplateErrorStateNamesTheIssue() {
        var controls = CarPlayVoiceControls.initial
        controls.errorIssue = .microphoneDenied
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            controls: controls,
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        let error = template.voiceControlStates.first { $0.identifier == CarPlayVoiceState.error.identifier }
        XCTAssertEqual(error?.titleVariants ?? [], VoiceSetupIssue.microphoneDenied.carPlayTitleVariants)
        let ready = template.voiceControlStates.first { $0.identifier == CarPlayVoiceState.ready.identifier }
        XCTAssertEqual(ready?.titleVariants ?? [], ["Ready"])
    }

    func testLiveHostIssuesFromAvailabilityAndThrownErrors() {
        XCTAssertNil(LiveVoiceHostIssue(GeminiLiveAvailability.available(model: "m")))
        XCTAssertEqual(LiveVoiceHostIssue(GeminiLiveAvailability.pluginMissing), .pluginMissing)
        XCTAssertEqual(LiveVoiceHostIssue(GeminiLiveAvailability.unavailable(reason: "no_api_key")), .notSetUp)
        XCTAssertEqual(LiveVoiceHostIssue(GPTLiveAvailability.unavailable(reason: nil)), .notSetUp)
        XCTAssertEqual(
            LiveVoiceHostIssue(error: GrokLiveClientError.unavailable(.unavailable(reason: "no sign-in"))),
            .notSetUp
        )
        XCTAssertEqual(LiveVoiceHostIssue(error: GeminiLiveTokenError.unavailable(.pluginMissing)), .pluginMissing)
        XCTAssertEqual(
            LiveVoiceHostIssue(error: LocalLiveClientError.unavailable(LocalLiveProtocol.pluginMissingReason)),
            .pluginMissing
        )
        let pluginOffRemedy = "Hermes has the conduit_push plugin turned off."
        XCTAssertEqual(
            LiveVoiceHostIssue(error: LocalLiveClientError.pluginOff(pluginOffRemedy)),
            .pluginOff(pluginOffRemedy)
        )
        XCTAssertEqual(VoiceSetupIssue.notifierPluginOff(detail: pluginOffRemedy).message, pluginOffRemedy)
        XCTAssertEqual(
            VoiceSetupIssue.notifierPluginOff(detail: pluginOffRemedy).carPlayTitleVariants,
            ["Enable Conduit plugin on Hermes", "Conduit plugin is off"]
        )
        XCTAssertNil(LiveVoiceHostIssue(error: GrokLiveClientError.socketUnavailable), "not a setup problem")
    }

    // MARK: - Causes

    func testCausesInPriorityOrder() {
        let harness = makeSetupIssueHarness()
        let appState = harness.appState
        XCTAssertNil(CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .classic, isMicrophoneDenied: false))
        XCTAssertEqual(
            CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .classic, isMicrophoneDenied: true),
            .microphoneDenied
        )

        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: true,
                supportsSpeech: false,
                unavailableReason: nil
            ),
            isVoiceEnabled: true,
            speechOutput: .hermes
        )
        XCTAssertEqual(appState.voiceSetupIssue, .noTextToSpeech)
        // This iPhone's voice needs no Hermes speech provider.
        _ = appState.setVoiceSpeechOutput(.onDevice)
        XCTAssertNil(appState.voiceSetupIssue)

        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: true,
                supportsSpeech: true,
                unavailableReason: nil
            ),
            isVoiceEnabled: false
        )
        XCTAssertEqual(appState.voiceSetupIssue, .voiceOff)
        XCTAssertEqual(appState.voiceUnavailableReason, VoiceSetupIssue.voiceOff.message)
        XCTAssertEqual(
            CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .classic, isMicrophoneDenied: true),
            .voiceOff,
            "Voice off comes first: iOS never asked for the microphone"
        )
        XCTAssertNil(
            CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .geminiLive, isMicrophoneDenied: false),
            "a live mode doesn't need classic Voice turned on"
        )
        XCTAssertEqual(
            CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .geminiLive, isMicrophoneDenied: true),
            .microphoneDenied,
            "with no host issue, a live call names the denied microphone"
        )

        appState.isConnected = false
        XCTAssertEqual(
            CarPlayVoiceCoordinator.setupIssue(in: appState, mode: .classic, isMicrophoneDenied: true),
            .notConnected,
            "no connection explains everything else"
        )
    }

    // MARK: - CarPlay

    /// The App Store review: CarPlay opened with Voice never turned on and
    /// said only "Voice unavailable". It now names the setting.
    func testListenWithVoiceOffShowsWhereToTurnItOn() async throws {
        let harness = makeSetupIssueHarness()
        // The capability refresh reads the saved switch, so turn it off there.
        harness.defaults.set(false, forKey: "conduit.voice.enabled.v1.https://example.com.default")
        let defaults = makeScratchDefaults("VoiceSetupIssueSounds")
        let preferences = CarPlayPreferences(defaults: defaults)
        var played: [CarPlayEarcon] = []
        harness.coordinator.preferencesProvider = { preferences }
        harness.coordinator.earconPlayer = { played.append($0) }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let installsBefore = harness.spy.voiceRootCount

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.coordinator.controls.errorIssue, .voiceOff)
        XCTAssertEqual(harness.spy.voiceRootCount, installsBefore + 1, "the new title came with a new template")
        let template = try XCTUnwrap(harness.spy.voiceRoots.last as? CPVoiceControlTemplate)
        let error = template.voiceControlStates.first { $0.identifier == CarPlayVoiceState.error.identifier }
        XCTAssertEqual(error?.titleVariants?.first, "Voice is off: Conduit Settings > Voice")
        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertEqual(played, [.failed])
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)

        // The same cause again needs no new template.
        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.spy.voiceRootCount, installsBefore + 1)
        XCTAssertEqual(harness.activations.last, .error)
    }

    func testReplacedTemplateStillPlaysTheFailureSound() async throws {
        let harness = makeSetupIssueHarness()
        let defaults = makeScratchDefaults("VoiceSetupIssueSounds")
        let preferences = CarPlayPreferences(defaults: defaults)
        var played: [CarPlayEarcon] = []
        harness.coordinator.preferencesProvider = { preferences }
        harness.coordinator.earconPlayer = { played.append($0) }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(.listening)

        harness.coordinator.setupIssueProvider = { _, _ in .microphoneDenied }
        harness.coordinator.handleControllerState(.failed("mic"))
        XCTAssertEqual(played, [.failed])
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertEqual(played, [.failed], "one sound for one failure")
    }

    func testUnknownFailureKeepsTheGenericTitle() async {
        let harness = makeSetupIssueHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let installsBefore = harness.spy.voiceRootCount

        harness.coordinator.handleControllerState(.failed("socket closed"))

        XCTAssertNil(harness.coordinator.controls.errorIssue)
        XCTAssertEqual(harness.spy.voiceRootCount, installsBefore, "no new template for the generic title")
        XCTAssertEqual(harness.activations.last, .error)
    }

    private func makeSetupIssueHarness() -> CarPlayVoiceCoordinatorTests.Harness {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        return harness
    }
}
