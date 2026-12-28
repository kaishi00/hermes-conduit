//
//  CarPlayVoiceCoordinator.swift
//  Conduit
//
//  MainActor bridge between the UIKit CarPlay scene (scene delegate +
//  CPInterfaceController) and the process-wide AppState/Voice stack.
//
//  Responsibilities are deliberately narrow — a reference, presentation, and
//  lifecycle seam, NOT a second Voice owner:
//    • makes the CPVoiceControlTemplate the root template on connect, and
//      swaps it with the home's tabs as the root as the driver browses;
//    • observes the shared VoiceConversationController's published state and
//      forwards DEDUPLICATED, mapped states to CarPlay (never mic-level or
//      transcript content);
//    • rotates a connection generation so a stale async readiness completion
//      after disconnect/reconnect can never reopen Voice or touch a dead
//      interface controller — and applies the no-surface release contract
//      when a prepare was in flight across a disconnect;
//    • reports CarPlay surface (de)activation to AppState, which owns the
//      Voice lifecycle policy (PR #161 rules stay authoritative).
//    • keeps the home's tabs (Talk, Chats, Jobs, Voice) current, puts the
//      voice screen away for them at Ready/Error (its Browse button, End),
//      and routes their taps into the same listen/call paths; plays the
//      classic mode's status sounds.
//

import AVFAudio
import Combine
import CarPlay
import Foundation
import OSLog

private let carPlayLogger = Logger(subsystem: "com.milim.relay", category: "CarPlayVoice")

/// Seam over `CPInterfaceController` so coordinator behavior is testable
/// without a vehicle session.
@MainActor
protocol CarPlayInterfacing: AnyObject {
    func setRootTemplate(
        _ rootTemplate: CPTemplate,
        animated: Bool,
        completion: ((Bool, (any Error)?) -> Void)?
    )
    /// Current navigation stack (root first, top last).
    var templates: [CPTemplate] { get }
    /// The car screen's scale, which the voice screen's icons are drawn at.
    var carDisplayScale: CGFloat { get }
    /// The car screen's appearance, which list and grid icons are tinted for.
    var carUserInterfaceStyle: UIUserInterfaceStyle { get }
}

extension CarPlayInterfacing {
    var carDisplayScale: CGFloat { CarPlayVoiceArtwork.defaultScale }
    var carUserInterfaceStyle: UIUserInterfaceStyle { .unspecified }
}

extension CPInterfaceController: CarPlayInterfacing {
    var carDisplayScale: CGFloat { carTraitCollection.displayScale }
    var carUserInterfaceStyle: UIUserInterfaceStyle { carTraitCollection.userInterfaceStyle }
}

/// The Voice mode the profile uses, which decides the controller CarPlay
/// presents and drives. AppState keeps at most one live mode enabled.
enum CarPlayVoiceMode: Equatable {
    case classic
    case geminiLive
    case qwenLive
    case gptLive
    case grokLive
    /// Live > Local (agent mode), and Classic's hands-free option on the
    /// speech server, which runs on the same controller as on the phone.
    case localLive

    /// The mode a saved choice is, as the car's voice list shows it.
    init(_ choice: VoiceModeChoice) {
        switch choice {
        case .classic: self = .classic
        case .gemini: self = .geminiLive
        case .qwen: self = .qwenLive
        case .gpt: self = .gptLive
        case .grok: self = .grokLive
        case .local: self = .localLive
        }
    }

    @MainActor
    static func current(in appState: AppState) -> CarPlayVoiceMode {
        if appState.isGeminiLiveEnabled { return .geminiLive }
        if appState.isQwenLiveEnabled { return .qwenLive }
        if appState.isGPTLiveEnabled { return .gptLive }
        if appState.isGrokLiveEnabled { return .grokLive }
        // A call from Hermes on the hands-free option opens classic voice,
        // which says why Hermes called: the car follows it until it ends,
        // even if agent mode is turned on meanwhile.
        if appState.isLocalLiveEnabled, !appState.voiceConversationController.hasLiveVoiceSession { return .localLive }
        return .classic
    }

    /// The mode as the car's voice list shows it: the hands-free option on
    /// the speech server is listed as Classic, as on the phone.
    @MainActor
    static func listed(in appState: AppState) -> CarPlayVoiceMode {
        let mode = current(in: appState)
        return mode == .localLive && !appState.isLocalLiveAgent ? .classic : mode
    }
}

/// The live modes CarPlay starts itself, after waiting for Hermes.
enum CarPlayLiveVoiceMode: Equatable {
    case geminiLive
    case qwenLive
    case gptLive
    case grokLive
    case localLive

    /// The live mode for a profile's Voice mode; nil for classic.
    init?(_ mode: CarPlayVoiceMode) {
        switch mode {
        case .classic: return nil
        case .geminiLive: self = .geminiLive
        case .qwenLive: self = .qwenLive
        case .gptLive: self = .gptLive
        case .grokLive: self = .grokLive
        case .localLive: self = .localLive
        }
    }

    var voiceMode: CarPlayVoiceMode {
        switch self {
        case .geminiLive: return .geminiLive
        case .qwenLive: return .qwenLive
        case .gptLive: return .gptLive
        case .grokLive: return .grokLive
        case .localLive: return .localLive
        }
    }
}

@MainActor
final class CarPlayVoiceCoordinator {
    static let shared = CarPlayVoiceCoordinator()

    private(set) weak var interfacing: (any CarPlayInterfacing)?
    private(set) var template: CPVoiceControlTemplate?
    /// Monotonic fence: every connect and disconnect rotates the generation;
    /// async completions captured under an older generation are discarded.
    private(set) var connectionGeneration: UInt64 = 0
    private(set) var lastActivatedState: CarPlayVoiceState?
    /// True once the voice template's `setRootTemplate` completion reported
    /// success for the CURRENT generation, until the home is shown instead.
    /// `activateVoiceControlState` is a documented no-op before
    /// presentation, and calling it early would
    /// poison duplicate suppression (the pre-presentation activation is
    /// ignored, then the dedupe never forwards the real transition) — so no
    /// state is forwarded until this flips.
    private(set) var isTemplatePresented = false
    /// Latest desired CarPlay state while the template is not yet presented.
    /// Retained (not activated); consumed exactly once on presentation.
    private(set) var pendingPresentationState: CarPlayVoiceState?
    /// The AppState this coordinator bound to on connect. Disconnect and the
    /// controls converge on THIS instance (never a fresh provider resolve),
    /// so a swapped provider cannot split surface bookkeeping across two
    /// AppStates. Test-only observability; intentionally retained.
    private(set) var lastBoundAppState: AppState?

    var isConnected: Bool { interfacing != nil }

    /// Test seam; production resolves the process-wide registry.
    var appStateProvider: @MainActor () -> AppState = { AppStateRuntimeRegistry.shared.appState }
    /// Production connects always spawn the establish task; tests disable
    /// this and call `establishVoice(generation:)` directly so async Voice
    /// establishment is deterministic.
    var autoEstablishOnConnect = true
    /// Test seam over template state activation (rate-limited by the system
    /// template and a no-op before the template is presented).
    var stateActivator: @MainActor (CPVoiceControlTemplate, CarPlayVoiceState) -> Void = {
        $0.activateVoiceControlState(withIdentifier: $1.identifier)
    }

    /// How long a CarPlay open waits for Hermes to (re)connect before it
    /// settles into the error state. In a car the phone is usually locked,
    /// so the connection is often still being restored or re-established
    /// when CarPlay connects; failing on the first `.deferred` reported
    /// Voice unavailable for a connection that was seconds away.
    var connectionWaitTimeout: Duration = .seconds(20)
    /// Test seam over the connection wait. nil (production) observes the
    /// bound AppState's `isConnected` for up to `connectionWaitTimeout`.
    var connectionWaiter: (@MainActor (AppState) async -> Bool)?
    /// Test seam awaited just before a live call starts, once Hermes is
    /// reached: it stands in for a start slow enough that the driver can
    /// tap Listen and End before the call goes active. nil in production.
    var liveCallStartGate: (@MainActor () async -> Void)?
    /// The in-flight connection wait, cancelled at every connect and
    /// disconnect so a wait for a surface that is gone resolves at once
    /// instead of holding its observation for the rest of the timeout.
    private var connectionWaitTask: Task<Bool, Never>?

    private var stateObservation: AnyCancellable?
    /// Follows the microphone mute of the observed mode's controller.
    private var controlsObservation: AnyCancellable?
    /// Which mode's controller `stateObservation` follows.
    private(set) var observedVoiceMode: CarPlayVoiceMode?
    /// What the template's buttons should offer.
    private(set) var controls: CarPlayVoiceControls = .initial
    /// What the root template on the car was built with. Its states' action
    /// buttons are never changed in place (see `CarPlayVoiceTemplateFactory`),
    /// so new controls install a new template.
    private(set) var templateControls: CarPlayVoiceControls = .initial
    /// The Chats tab waits for the voice screen to be on the car before the
    /// tabs replace it.
    private(set) var isChatPickerPending = false
    /// The voice screen's last install failed, so the Chats tab won't wait
    /// for it.
    private(set) var didTemplateInstallFail = false
    /// A pending state whose sound already played as its replacement
    /// template began, so a failed replacement doesn't play it twice.
    private var soundedPendingState: CarPlayVoiceState?
    /// The home's tabs, which take turns with the voice screen as the root.
    private(set) var home: CarPlayHome?
    /// The Jobs tab, kept current as jobs change.
    private weak var jobsTemplate: CPListTemplate?
    private var jobsObservation: AnyCancellable?
    /// Whether the Jobs tab is being kept current.
    var isObservingJobs: Bool { jobsObservation != nil }
    /// The shortcuts set on the phone, which the Talk tab lists.
    private var shortcutsObservation: AnyCancellable?
    private var tabOrderObservation: AnyCancellable?
    /// What the Talk and Voice tabs show, so an unchanged tab isn't sent to
    /// the car again.
    private var shownTalk: (chat: CarPlayChatRow?, shortcuts: [CarPlayShortcut], sharesBots: Bool)?
    private var shownVoice: (modes: [CarPlayModeRow], agents: [CarPlayOptionRow])?
    /// The Chats tab, kept current as the chats arrive and change: on a
    /// car that launched or woke Conduit the tab is up before the chats
    /// have loaded, and a snapshot taken then showed only New voice chat
    /// for the whole drive (#514).
    private weak var chatsTemplate: CPListTemplate?
    private var chatsObservation: AnyCancellable?
    /// What the chat list on the car shows, so an unchanged list isn't sent
    /// to the car again.
    private var shownChats: CarPlayChatList?
    private var shownChatsPlaceholder: String?
    private var shownAttachedChatID: String?
    /// The chat-list load this coordinator asked for, while it runs. A load
    /// the driver leaves behind still finishes (the phone's list wants the
    /// chats too) but no longer counts.
    private var chatCatalogLoad: UUID?
    /// The chat list on screen already asked for the chats once.
    private var didRequestChatCatalog = false
    /// How long before a far agent's chat read that brought nothing back
    /// is tried again while the car's list shows: 10 s after the first,
    /// then 30 s, then each minute, so a far host that keeps failing over a
    /// long drive is asked at most once a minute (issue 3284). A recovered
    /// host's `sessions.changed` still reads at once.
    static func farChatsRetryDelay(afterFailures failures: Int) -> Duration {
        switch failures {
        case ...1: return .seconds(10)
        case 2: return .seconds(30)
        default: return .seconds(60)
        }
    }
    /// The far agent whose chat reads keep bringing nothing back, and how
    /// many in a row. Starts over on a read that lands, another agent, or
    /// the list closing.
    private(set) var farChatsFailures: (key: String, count: Int, retry: UUID)?
    private var isChatsRefreshScheduled = false
    /// Whether the chat list on screen is being kept current.
    var isObservingChats: Bool { chatsObservation != nil }
    /// Test seam over loading the chat list.
    var chatCatalogLoader: @MainActor (AppState) async -> Void = { await $0.loadSessions() }
    /// Test seam over reading a far agent's chats through its dashboard's
    /// kept connection (or one signed in quietly for the read, where it
    /// isn't kept now), with the phone's scene in the background, as the
    /// car runs.
    var farChatsLoader: @MainActor (AppState, UUID) async -> Void = { appState, far in
        await appState.readFarCallDashboardChats(far)
    }
    /// Test seam over the far read's backoff (`farChatsRetryDelay`).
    var farChatsRetryWait: (Int) -> Duration = { CarPlayVoiceCoordinator.farChatsRetryDelay(afterFailures: $0) }
    /// Test seam over opening a picked chat on the phone.
    var chatOpener: @MainActor (AppState, String) async -> AppState.SessionOpenOutcome = {
        await $0.openSessionOutcome($1)
    }
    /// How long a live call picked from the chat list waits for the phone
    /// to show its chat. The call is attached to the chat whether or not
    /// the phone shows it, and the open can take a resume's 30 s timeout
    /// on a connection that only looks open, all with the car on Ready:
    /// the pick looked like it did nothing (#1362). Past this the call
    /// starts and the phone goes on opening the chat.
    var liveChatOpenWait: Duration = .seconds(3)
    /// The agents the open Voice list offered, in row order: the dashboard
    /// on screen's profiles and every other combined dashboard's.
    private var listedAgents: [CarPlayAgent] = []
    /// Another combined dashboard's agent picked in the Voice list: the
    /// car's calls start on that dashboard's runtime, with no switch
    /// (no-switch stage 2, `onFarCallDashboard`). Nil for the dashboard
    /// on screen's.
    private(set) var farAgent: CarPlayAgent? {
        // The Chats tab lists the agent's own chats, read afresh.
        didSet {
            guard farAgent != oldValue else { return }
            Task { @MainActor [weak self] in self?.restartChatsList() }
        }
    }
    /// Picks a far agent as the Voice list's row does, for tests.
    func pickFarAgentForTesting(_ agent: CarPlayAgent?) { farAgent = agent }
    /// The far start running now: one far start on a dashboard at a time
    /// (`onFarCallDashboard`), so each waits for the one before.
    private var farStartTail: Task<Void, Never>?
    /// Counts the driver's agent picks, so a far start that fell back to a
    /// switch stands down when another agent was picked during it (the
    /// fallback's own `farAgent = nil` isn't one).
    var agentPicks: UInt64 = 0
    /// An agent picked while a profile switch was running, switched to
    /// once it ends.
    private(set) var queuedAgent = V2QueuedProfilePick()
    private var queuedAgentObservation: AnyCancellable?
    /// The chat the driver picked from the chat list. A live call started
    /// from the car's Listen button is attached to it too, not only the
    /// call the pick starts (#378).
    private(set) var chosenChat: CarPlayChatRow? {
        // The Talk tab and the Chats tab mark the chat Listen talks in.
        didSet { if chosenChat != oldValue { scheduleChatsRefresh() } }
    }
    private var isChatTitleRefreshScheduled = false
    /// Follows the chat open on the phone, which the Ready title names.
    private var chatTitleObservation: AnyCancellable?
    /// Rotated by every chat pick, so an earlier pick still opening never
    /// starts a call after a newer one.
    private var chatOpenRequest: UInt64 = 0
    /// Rotated by the End button. A start still waiting for Hermes (or for
    /// its chat to open) when End was tapped never goes on to start (#378).
    private(set) var voiceStartRequest: UInt64 = 0
    /// Bumped by every start the driver asks for (Listen, New Chat, a
    /// picked chat, a replayed job, a shortcut), however it ends: a resume after an interruption that
    /// sees it change leaves the conversation to the driver.
    private(set) var driverStartRequest: UInt64 = 0
    /// `driverStartRequest` when End was last tapped: a driver start after
    /// it owns the conversation (classic or live) an ended start would close.
    private var driverStartRequestAtLastEnd: UInt64 = 0
    /// The failure this coordinator last put on the phone (`showFailureOnPhone`).
    private var shownPhoneFailure: String?
    /// The voice screen is put away and the home's tabs show. A
    /// conversation that starts meanwhile (from the phone, say) brings the
    /// voice screen back (#378).
    private(set) var isBrowsing = false
    /// The home tab Conduit last selected (the driver can pick another).
    private(set) var selectedTab: CarPlayHomeTab?
    /// Test seam; production asks UIKit whether the phone screen is up.
    var phoneScreenProvider: @MainActor () -> Bool = { PhoneScenePresence.isInForeground }

    /// Test seam over what the Error state names as the thing to fix.
    var setupIssueProvider: @MainActor (AppState, CarPlayVoiceMode) -> VoiceSetupIssue? = {
        CarPlayVoiceCoordinator.setupIssue(in: $0, mode: $1)
    }
    /// Test seam; production reads the device's CarPlay settings.
    var preferencesProvider: @MainActor () -> CarPlayPreferences = { CarPlayPreferences.shared }
    /// Test seam over the status sounds.
    var earconPlayer: @MainActor (CarPlayEarcon) -> Void = { earcon in
        CarPlayVoiceCoordinator.sharedEarcons.play(earcon)
    }
    private static let sharedEarcons = CarPlayEarconPlayer()

    /// Test seam: how long after another app gives the audio back a
    /// classic conversation it interrupted listens again.
    var resumeAfterInterruptionDelay: Duration = .milliseconds(800)
    /// Whether an answered Hermes call's own voice runs. Test seam.
    var hermesCallVoiceRunning: @MainActor () -> Bool = { HermesNativeCalls.shared.isCallVoiceRunning }
    private var interruptionObservers: [NSObjectProtocol] = []

    // Bots others share with this device, which CarPlayGuestCoordinator
    // shows in place of the tabs (set by CarPlaySceneRouter).
    var showSharedBots: (@MainActor () -> Void)?
    var hasSharedBots: @MainActor () -> Bool = { false }
    /// Told before this side puts a template on the car: a guest call there ends.
    var takesScreen: (@MainActor () -> Void)?
    /// The shared bots are on the car instead of the tabs.
    var isScreenShared: @MainActor () -> Bool = { false }

    internal init() {}

    // MARK: - Scene lifecycle

    /// `CPTemplateApplicationSceneDelegate` connect. Installs the root
    /// template synchronously (before returning from the scene callback),
    /// binds the shared AppState, and starts async Voice establishment under
    /// the current generation. `establishes` false leaves Voice to the
    /// driver's Listen: a sign-in on the phone put this side on a car
    /// already connected.
    func handleConnect(_ interfacing: any CarPlayInterfacing, establishes: Bool = true) {
        observeAudioInterruptions()
        connectionGeneration &+= 1
        let generation = connectionGeneration
        shownPhoneFailure = nil
        connectionWaitTask?.cancel()
        connectionWaitTask = nil
        // Defensive: never two live sinks, even for an unpaired re-connect.
        stateObservation?.cancel()
        stateObservation = nil
        controlsObservation?.cancel()
        controlsObservation = nil
        observedVoiceMode = nil
        controls = .initial
        templateControls = .initial
        isChatPickerPending = false
        didTemplateInstallFail = false
        stopKeepingHomeCurrent()
        chatTitleObservation?.cancel()
        chatTitleObservation = nil
        queuedAgentObservation?.cancel()
        queuedAgentObservation = nil
        queuedAgent = V2QueuedProfilePick()
        chosenChat = nil
        farAgent = nil
        isBrowsing = false
        self.interfacing = interfacing
        CarPlayBrowseTemplateFactory.carStyle = interfacing.carUserInterfaceStyle
        lastActivatedState = nil
        isTemplatePresented = false
        pendingPresentationState = nil
        soundedPendingState = nil

        // The template install satisfies the scene time budget first; it
        // needs no AppState. Registry resolution (which may construct the
        // AppState and run its cold-launch bootstrap) happens right after.
        // The home's tabs are built, their lists empty until the AppState
        // is bound, and the voice screen goes in as the root: CarPlay opens
        // on voice, as Apple asks voice apps to.
        installHome()
        installVoiceTemplate()

        let appState = appStateProvider()
        lastBoundAppState = appState
        appState.setCarPlayVoiceSurfaceActive(true)
        // The car may have launched Conduit with no phone screen at all.
        if !phoneScreenProvider() {
            appState.handleCarPlayConnectedWithoutPhoneScreen()
        }
        // Re-assert the Voice gate: the phone may be locked/backgrounded with
        // a gate left false by an earlier CarPlay-only disconnect, and the
        // driver's next Listen must be able to re-arm capture.
        appState.handleCarPlayVoiceSurfaceActivated()
        // The agent's picture from the start, so a conversation already
        // going when the car connects shows it, not the orb, before Ready.
        var pictured = controls
        pictured.picture = Self.agentPicture(in: appState, farAgent: nil)
        updateControls(pictured)
        observeCurrentVoiceMode(appState)
        startKeepingHomeCurrent(appState)
        // The phone opening or renaming a chat, or changing the agent's
        // picture, while the car rests at Ready updates the title there.
        // A far agent's picture comes with its dashboard's bots.
        chatTitleObservation = Publishers.Merge4(
            appState.$activeSessionId.map { _ in () }.dropFirst(),
            appState.sessionsValues.map { _ in () }.dropFirst(),
            appState.$profileAvatarURLs.map { _ in () }.dropFirst(),
            appState.$combinedDashboardBots.map { _ in () }.dropFirst()
        )
        .sink { [weak self] _ in self?.scheduleChatTitleRefresh() }

        if autoEstablishOnConnect, establishes {
            Task { @MainActor [weak self] in
                await self?.establishOnConnect(generation: generation)
            }
        }
    }

    /// The car's screen shows Conduit again. A connection lost meanwhile
    /// reconnects now, so the driver's next request finds Hermes (#1060).
    func handleSceneWillEnterForeground() {
        guard isConnected else { return }
        (lastBoundAppState ?? appStateProvider()).handleCarPlaySceneWillEnterForeground()
    }

    /// `CPTemplateApplicationSceneDelegate` disconnect. Rotates the fence so
    /// in-flight establishment becomes stale, unbinds presentation, and hands
    /// the lifecycle decision to the BOUND AppState: an active phone Voice
    /// surface keeps the conversation; a CarPlay-only conversation releases
    /// the runtime exactly like the PR #161 background boundary.
    func handleDisconnect() {
        connectionGeneration &+= 1
        // What the phone shows stays for the driver; the next drive may
        // post the same failure again.
        shownPhoneFailure = nil
        connectionWaitTask?.cancel()
        connectionWaitTask = nil
        interfacing = nil
        template = nil
        home = nil
        selectedTab = nil
        tabBarObserver = nil
        pendingTabReselect = nil
        stateObservation?.cancel()
        stateObservation = nil
        controlsObservation?.cancel()
        controlsObservation = nil
        observedVoiceMode = nil
        controls = .initial
        templateControls = .initial
        isChatPickerPending = false
        didTemplateInstallFail = false
        stopKeepingHomeCurrent()
        chatTitleObservation?.cancel()
        chatTitleObservation = nil
        queuedAgentObservation?.cancel()
        queuedAgentObservation = nil
        queuedAgent = V2QueuedProfilePick()
        chosenChat = nil
        farAgent = nil
        isBrowsing = false
        lastActivatedState = nil
        isTemplatePresented = false
        pendingPresentationState = nil
        soundedPendingState = nil

        let appState = lastBoundAppState ?? appStateProvider()
        appState.setCarPlayVoiceSurfaceActive(false)
        appState.handleCarPlayVoiceSurfaceRemoved()
        appState.releaseCarPlayQwenLive()
        appState.releaseCarPlayGeminiLive()
        appState.releaseCarPlayGPTLive()
        appState.releaseCarPlayGrokLive()
        appState.releaseCarPlayLocalLive()
        // Up to ~30 MB of orb frames at 3x; drawn again on the next connect.
        CarPlayVoiceArtwork.clearCache()
        interruptionObservers.forEach(NotificationCenter.default.removeObserver)
        interruptionObservers = []
    }

    // MARK: - Audio interruptions

    /// A phone call, Siri or another app's audio ends the classic
    /// conversation ("Audio was interrupted"); in the car it listens again
    /// once the audio comes back, rather than waiting on a tap.
    private func observeAudioInterruptions() {
        guard interruptionObservers.isEmpty else { return }
        let ended = NotificationCenter.default.addObserver(
            forName: .audioSessionInterruption, object: nil, queue: .main
        ) { [weak self] notification in
            // Only when the system says to: an interruption that ends
            // without shouldResume (the other app still wants the audio, or
            // the driver declined) leaves the microphone off.
            guard AudioSessionInterruption(notification) == .ended(shouldResume: true) else { return }
            MainActor.assumeIsolated { self?.audioInterruptionEnded() }
        }
        // In a call from Hermes CallKit gives the audio back instead, and
        // the system's interruption end isn't promised (#1145).
        let callAudio = NotificationCenter.default.addObserver(
            forName: .hermesCallAudioActivated, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Only the call's own voice: one from before the call would
                // take its place.
                guard let self, self.hermesCallVoiceRunning() else { return }
                self.audioInterruptionEnded()
            }
        }
        interruptionObservers = [ended, callAudio]
    }

    /// The audio came back: a classic conversation the interruption ended
    /// listens again, after a moment for the other app to let go.
    func audioInterruptionEnded() {
        // In the car: a conversation the phone's screen is showing is the
        // phone's to restart, with a tap, as before.
        guard isConnected, !phoneScreenProvider(), !isScreenShared() else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        guard CarPlayVoiceMode.current(in: appState) == .classic else { return }
        let controller = appState.voiceConversationController
        guard Self.resumesAfterInterruption(controller) else { return }
        let generation = connectionGeneration
        let startRequest = voiceStartRequest
        let driverRequest = driverStartRequest
        let delay = resumeAfterInterruptionDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            // Still the same drive and conversation, and nothing the driver
            // did meanwhile (End, Listen, another voice mode) moved it on: a
            // resume never starts a live call, nor a second listen beside
            // the driver's.
            guard let self, self.isCurrent(generation), self.isConnected, self.voiceStartRequest == startRequest,
                  !self.phoneScreenProvider(), self.driverStartRequest == driverRequest,
                  CarPlayVoiceMode.current(in: appState) == .classic,
                  appState.voiceConversationController === controller,
                  Self.resumesAfterInterruption(controller) else { return }
            await self.performStartListeningTurn(generation: generation)
        }
    }

    private static func resumesAfterInterruption(_ controller: VoiceConversationController) -> Bool {
        guard controller.failedForAudioInterruption, case .failed = controller.state else { return false }
        return true
    }

    /// Stop: Hermes' spoken reply stops and the car listens. On the car's
    /// route the microphone is closed while Hermes speaks, so this is the
    /// classic sheet's Interrupt; Gemini, Qwen and Grok Live stop their
    /// speech, and Local Live also tells the speech server to stop.
    func stopReply() {
        guard isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic:
            let controller = appState.voiceConversationController
            let generation = connectionGeneration
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(generation), self.isConnected else { return }
                await controller.stopAssistantReply()
            }
        case .geminiLive: appState.geminiLiveController.interruptSpeaking()
        case .qwenLive: appState.qwenLiveController.interruptSpeaking()
        case .grokLive: appState.grokLiveController.interruptSpeaking()
        case .localLive: appState.localLiveController.interruptSpeaking()
        case .gptLive: break
        }
    }

    // MARK: - Template

    /// The home's tabs, kept for the connection's life. The voice screen
    /// and the tabs take turns as the root template: a presented template
    /// would get the car's ✕, and every new voice template (Mute, Unmute)
    /// would flash the tabs between its dismissal and presentation.
    private func installHome() {
        guard interfacing != nil else { return }
        let home = CarPlayBrowseTemplateFactory.homeTemplate(chatsFirst: preferencesProvider().choosesChatFirst)
        self.home = home
        selectedTab = nil
        chatsTemplate = home.chats
        jobsTemplate = home.jobs
        let observer = CarPlayTabBarObserver { [weak self] selected in
            self?.driverSelected(selected)
        }
        tabBarObserver = observer
        home.tabBar.delegate = observer
    }

    /// The tab CarPlay opens the tabs on: Chats with Choose a chat first
    /// on, Talk otherwise.
    var firstHomeTab: CarPlayHomeTab {
        preferencesProvider().choosesChatFirst ? .chats : .talk
    }

    /// The tab bar's delegate (held here: the tab bar holds it weakly).
    private var tabBarObserver: CarPlayTabBarObserver?
    /// The tab to select once the tabs settle, until then.
    private var pendingTabReselect: CarPlayHomeTab?

    /// A tab shown on the car. CarPlay opening the tabs on the first tab
    /// (`firstHomeTab`) while another waits to be selected is not the
    /// driver's pick; any other tab is, and the waiting selection gives way
    /// to it.
    func driverSelected(_ selected: CPTemplate) {
        guard let home,
              let tab = CarPlayHomeTab.allCases.first(where: { home.list(for: $0) === selected })
        else { return }
        if pendingTabReselect != nil, tab == firstHomeTab { return }
        pendingTabReselect = nil
        selectedTab = tab
    }

    /// Makes a voice template built for the current controls, opening on
    /// `initialState`, the root template. Used on connect, when the voice
    /// screen comes back from the home, and whenever the controls change
    /// (a template's buttons are never replaced on the car).
    private func installVoiceTemplate(
        presenting initialState: CarPlayVoiceState = .ready,
        replacing previous: PresentedTemplate? = nil
    ) {
        guard let interfacing else { return }
        takesScreen?()
        let generation = connectionGeneration
        let builtControls = controls
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            controls: builtControls,
            presenting: initialState,
            scale: interfacing.carDisplayScale,
            handlers: makeHandlers()
        )
        self.template = template
        templateControls = builtControls
        isTemplatePresented = false
        didTemplateInstallFail = false
        interfacing.setRootTemplate(template, animated: false) { [weak self] success, error in
            // MainActor Task hop (never a trapping assumeIsolated): the
            // completion is expected on the main queue, but a wrong-queue
            // delivery must degrade to a hop, not crash the process in a car.
            Task { @MainActor [weak self] in
                self?.voiceTemplatePresented(
                    template, success: success, error: error, interfacing: interfacing,
                    generation: generation, builtControls: builtControls,
                    initialState: initialState, previous: previous
                )
            }
        }
    }

    /// The voice template's presentation finished.
    private func voiceTemplatePresented(
        _ template: CPVoiceControlTemplate,
        success: Bool,
        error: (any Error)?,
        interfacing: any CarPlayInterfacing,
        generation: UInt64,
        builtControls: CarPlayVoiceControls,
        initialState: CarPlayVoiceState,
        previous: PresentedTemplate?
    ) {
        let isReplacement = previous != nil
        // A completion from a superseded connection, or for a template
        // already replaced, must never mark the current template presented.
        guard isCurrent(generation), self.interfacing === interfacing, self.template === template else {
            carPlayLogger.notice("stale voice template presentation ignored")
            return
        }
        guard success, error == nil else {
            carPlayLogger.error("voice template presentation failed: \(LogRedaction.describing(error), privacy: .public)")
            // A replacement that failed goes back to the template it
            // replaced, so the car keeps one to be driven through; the next
            // change of controls tries again.
            if let previous {
                restore(previous)
                return
            }
            didTemplateInstallFail = true
            showHomeInsteadOfVoiceScreen()
            // A chat list waiting on this screen would never show, so Voice
            // starts as it did before the list existed (`showChatPicker`
            // does the same for a later request).
            if isChatPickerPending {
                isChatPickerPending = false
                Task { @MainActor [weak self] in
                    await self?.establishVoice(generation: generation)
                }
            }
            return
        }
        isTemplatePresented = true
        // The template presents its FIRST state (`initialState`) by itself;
        // activate a retained pending state exactly once when it differs,
        // then resume normal dedupe against it.
        let pending = pendingPresentationState ?? initialState
        pendingPresentationState = nil
        soundedPendingState = nil
        lastActivatedState = pending
        // The home was asked for while the voice screen was on its way.
        if isBrowsing {
            putVoiceScreenAway()
            return
        }
        // The first template is installed before the AppState resolves, so
        // it was built for the classic mode; the controls may also have
        // changed while it was on its way. Either way the car gets a
        // template built for them.
        if controls != builtControls {
            reinstallVoiceTemplate()
            return
        }
        // A replacement template is also told its state outright, Ready
        // included, rather than relying only on it opening on its first
        // one. The first install keeps presenting Ready by itself.
        if pending != initialState || isReplacement {
            stateActivator(template, pending)
        }
        if pending == .ready { scheduleChatTitleRefresh() }
        if isChatPickerPending {
            isChatPickerPending = false
            // Never over a conversation that started meanwhile.
            let appState = lastBoundAppState ?? appStateProvider()
            if !Self.hasRunningConversation(in: appState) {
                showChats()
            }
        }
    }

    /// A first voice screen the car refused leaves the tabs up instead, so
    /// the car has a template to be driven through; a row picked there
    /// tries the voice screen again. Tabs refused too are not retried here,
    /// so two failing installs never loop.
    private func showHomeInsteadOfVoiceScreen() {
        guard let home, let interfacing, !isBrowsing else { return }
        isBrowsing = true
        selectedTab = firstHomeTab
        let generation = connectionGeneration
        interfacing.setRootTemplate(home.tabBar, animated: false) { [weak self] success, error in
            guard success, error == nil else {
                carPlayLogger.error("home fallback install failed: \(LogRedaction.describing(error), privacy: .public)")
                return
            }
            Task { @MainActor [weak self] in
                self?.homeShown(generation: generation, success: true, error: nil)
            }
        }
    }

    /// The voice template on the car, kept while its replacement installs.
    struct PresentedTemplate {
        let template: CPVoiceControlTemplate
        let controls: CarPlayVoiceControls
        let shownState: CarPlayVoiceState
    }

    /// Replaces the voice template for new controls, opening on the state
    /// the car is showing.
    private func reinstallVoiceTemplate() {
        let shown = shownState ?? .ready
        let previous = template.map { PresentedTemplate(template: $0, controls: templateControls, shownState: shown) }
        // Kept as the state the car shows while the replacement is on its
        // way, so a Browse queued meanwhile still sees a running turn. The
        // new template opens on it, so it isn't activated twice.
        pendingPresentationState = shown
        lastActivatedState = nil
        installVoiceTemplate(presenting: shown, replacing: previous)
    }

    /// Puts back the template a failed replacement was to take over from,
    /// and shows it the state that arrived meanwhile.
    private func restore(_ previous: PresentedTemplate) {
        // A list still waiting is not opened from a failed replacement.
        isChatPickerPending = false
        template = previous.template
        templateControls = previous.controls
        isTemplatePresented = true
        lastActivatedState = previous.shownState
        let pending = pendingPresentationState
        pendingPresentationState = nil
        interfacing?.setRootTemplate(previous.template, animated: false) { success, error in
            guard !success || error != nil else { return }
            carPlayLogger.error("voice template restore failed: \(LogRedaction.describing(error), privacy: .public)")
        }
        // New controls this replacement carried (buttons, or the Error
        // title's cause) wait for the next controls change: retrying here
        // would loop while installs keep failing.
        // The failure sound already played when the replacement began.
        let sounded = soundedPendingState
        soundedPendingState = nil
        if let pending { forward(pending, playsEarcon: pending != sounded) }
        // A Browse that arrived while the replacement was on its way.
        if isBrowsing { putVoiceScreenAway() }
    }

    /// The buttons' handlers, fenced to the connection whose template they
    /// are on: a tap queued across a reconnect never acts on the new
    /// connection's conversation. Internal so the stale-tap test can hold
    /// an earlier connection's handlers.
    func makeHandlers() -> CarPlayVoiceActionHandlers {
        let generation = connectionGeneration
        func fenced(_ action: @escaping (CarPlayVoiceCoordinator) -> Void) -> () -> Void {
            { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                action(self)
            }
        }
        return CarPlayVoiceActionHandlers(
            startListening: fenced { $0.startListeningTurn() },
            showHome: fenced { $0.showHome() },
            toggleMicrophone: fenced { coordinator in coordinator.onCallDashboard { coordinator.toggleMicrophone() } },
            endConversation: fenced { coordinator in coordinator.onCallDashboard { coordinator.endTapped() } },
            stopReply: fenced { coordinator in coordinator.onCallDashboard { coordinator.stopReply() } }
        )
    }

    /// New buttons when the mode or the microphone changes, as a new
    /// template (#361). The buttons carry no state of their own (Mute and
    /// Unmute both toggle the live value), so a label that lags never sends
    /// the wrong action.
    func updateControls(_ newControls: CarPlayVoiceControls) {
        guard newControls != controls else { return }
        controls = newControls
        // Before presentation the install completion compares the controls
        // and reinstalls itself.
        guard isConnected, template != nil, isTemplatePresented, !isBrowsing,
              templateControls != newControls else { return }
        reinstallVoiceTemplate()
    }

    /// Follows the controller for the profile's current Voice mode. The
    /// live mode settings can change while CarPlay is connected, so the
    /// controls re-check them and AppState reports the change.
    private func observeCurrentVoiceMode(_ appState: AppState) {
        let mode = CarPlayVoiceMode.current(in: appState)
        guard observedVoiceMode != mode else { return }
        observedVoiceMode = mode
        switch mode {
        case .classic: beginObservingController(appState.voiceConversationController)
        case .geminiLive: beginObservingGeminiLive(appState.geminiLiveController)
        case .qwenLive: beginObservingGeminiLive(appState.qwenLiveController)
        case .gptLive: beginObservingGPTLive(appState.gptLiveController)
        // Grok Live runs on Gemini Live's controller, so its phases map the same.
        case .grokLive: beginObservingGeminiLive(appState.grokLiveController)
        // So does Local Live.
        case .localLive: beginObservingGeminiLive(appState.localLiveController)
        }
        let muted: AnyPublisher<Bool, Never>
        // Classic voice with its output muted says nothing aloud: there is
        // no spoken reply for Stop to stop, so the car keeps Mute.
        var silent: AnyPublisher<Bool, Never> = Just(false).eraseToAnyPublisher()
        switch mode {
        case .classic:
            muted = appState.voiceConversationController.$isMicrophonePaused.eraseToAnyPublisher()
            silent = appState.voiceConversationController.$isOutputMuted.eraseToAnyPublisher()
        case .geminiLive: muted = appState.geminiLiveController.$isMicrophoneMuted.eraseToAnyPublisher()
        case .qwenLive: muted = appState.qwenLiveController.$isMicrophoneMuted.eraseToAnyPublisher()
        case .gptLive: muted = appState.gptLiveController.$isMicrophoneMuted.eraseToAnyPublisher()
        case .grokLive: muted = appState.grokLiveController.$isMicrophoneMuted.eraseToAnyPublisher()
        case .localLive: muted = appState.localLiveController.$isMicrophoneMuted.eraseToAnyPublisher()
        }
        controlsObservation?.cancel()
        controlsObservation = muted
            .combineLatest(silent)
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] isMuted, isSilent in
                guard let self else { return }
                var updated = self.controls
                updated.isClassic = mode == .classic
                updated.isMicrophoneMuted = isMuted
                updated.canStopReply = mode != .gptLive && !isSilent
                self.updateControls(updated)
            }
    }

    /// A live mode setting changed: show the controller now in use.
    func voiceModeChanged(in appState: AppState) {
        guard isConnected, lastBoundAppState === appState else { return }
        // A call to another combined dashboard's agent stays followed.
        onCallDashboard { observeCurrentVoiceMode(appState) }
        refreshVoiceTab()
    }

    private func beginObservingController(_ controller: VoiceConversationController) {
        stateObservation?.cancel()
        stateObservation = controller.$state
            .sink { [weak self] state in
                self?.handleControllerState(state)
                // Once the change has landed (the publisher fires before it).
                Task { @MainActor [weak self] in self?.followProfileModeAfterClassic() }
            }
    }

    /// A call from Hermes on Classic's hands-free option ran on classic
    /// voice; once it ends, the car goes back to the profile's mode.
    private func followProfileModeAfterClassic() {
        guard isConnected, observedVoiceMode == .classic, let appState = lastBoundAppState else { return }
        onCallDashboard {
            guard CarPlayVoiceMode.current(in: appState) != .classic else { return }
            observeCurrentVoiceMode(appState)
        }
    }

    /// Gemini Live and Grok Live mode: CarPlay shows the conversation's phase
    /// instead of the classic controller's state.
    private func beginObservingGeminiLive(_ controller: GeminiLiveConversationController) {
        stateObservation?.cancel()
        stateObservation = controller.$phase
            .sink { [weak self] phase in
                var failure: String?
                if case .failed(let message) = phase { failure = message }
                self?.forward(CarPlayVoiceState.map(geminiLive: phase), failure: failure)
            }
    }

    /// GPT-Live mode: CarPlay shows the GPT-Live call's phase.
    private func beginObservingGPTLive(_ controller: GPTLiveConversationController) {
        stateObservation?.cancel()
        stateObservation = controller.$phase
            .sink { [weak self] phase in
                var failure: String?
                if case .failed(let message) = phase { failure = message }
                self?.forward(CarPlayVoiceState.map(gptLive: phase), failure: failure)
            }
    }

    /// The single forwarding path from controller state to CarPlay. Internal
    /// so the duplicate-suppression policy is deterministically testable.
    func handleControllerState(_ state: VoiceConversationState) {
        var failure: String?
        // An interrupted conversation resumes on its own (a Siri prompt, a
        // phone call): nothing for the phone to say.
        if case .failed(let message) = state,
           !(lastBoundAppState ?? appStateProvider()).voiceConversationController.failedForAudioInterruption {
            failure = message
        }
        forward(CarPlayVoiceState.map(state), failure: failure)
    }

    /// `failure` is the controller's own message for an Error: when nothing
    /// in the setup explains it, the car says "See your iPhone", so the
    /// phone shows it.
    private func forward(_ target: CarPlayVoiceState, playsEarcon: Bool = true, failure: String? = nil) {
        guard isConnected, template != nil else { return }
        var replacedFrom: CarPlayVoiceState?
        if target == .error {
            // The Error title names what to fix. A different one than the
            // car's template was built with means a new template, opening
            // on the state the car shows; Error then follows it.
            let shownBefore = shownState
            let wasPresented = isTemplatePresented
            noteErrorIssue()
            // A named fix, or a failure with nothing to say, replaces an
            // earlier unnamed failure on the phone.
            if controls.errorIssue == nil, let failure = usableFailure(failure) {
                showFailureOnPhone(failure)
            } else {
                clearFailureOnPhone()
            }
            if wasPresented, !isTemplatePresented { replacedFrom = shownBefore }
        } else {
            clearFailureOnPhone()
        }
        guard let template else { return }
        guard isTemplatePresented else {
            // Pre-presentation: activateVoiceControlState has no effect, so
            // only RETAIN the latest desired state. Recording it as
            // activated would suppress the real post-presentation activation
            // and freeze the surface on the template's default state.
            let retained = pendingPresentationState
            pendingPresentationState = target
            if isBrowsing {
                // The home shows: the voice screen's sounds still play.
                if playsEarcon, retained != target { playEarcon(from: retained, to: target) }
                // A conversation is listening or talking (one started on
                // the phone, say): the voice screen comes back to show it,
                // rather than leave the driver on a tab. Thinking alone
                // doesn't count: a call that is ending passes through it.
                if target == .listening || target == .responding { returnToVoiceScreen() }
                return
            }
            // The failure sound is not held back by the new template.
            // A restore replaying an Error that already sounded stays quiet
            // even when the Error's cause changed and starts another
            // replacement.
            if let replacedFrom {
                if playsEarcon { playEarcon(from: replacedFrom, to: target) }
                soundedPendingState = target
            }
            return
        }
        guard let activated = CarPlayVoiceStateActivation.activationTarget(
            lastActivated: lastActivatedState,
            newState: target
        ) else { return }
        let previous = lastActivatedState
        lastActivatedState = activated
        stateActivator(template, activated)
        if playsEarcon { playEarcon(from: previous, to: activated) }
        if activated == .ready { scheduleChatTitleRefresh() }
    }

    /// A failure the car can only call "Something went wrong. See your
    /// iPhone." A call started in the car has no call screen on the phone,
    /// so without this the phone showed nothing.
    private func showFailureOnPhone(_ message: String) {
        guard message != shownPhoneFailure else { return }
        (lastBoundAppState ?? appStateProvider()).showCarPlayFailure(message, phoneOnScreen: phoneScreenProvider())
        shownPhoneFailure = message
    }

    private func usableFailure(_ message: String?) -> String? {
        guard let message = message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else { return nil }
        return message
    }

    /// The car moved on from the failure (a new call, Ready again): the
    /// phone stops showing it, unless something else replaced it meanwhile.
    private func clearFailureOnPhone() {
        guard let shown = shownPhoneFailure else { return }
        shownPhoneFailure = nil
        (lastBoundAppState ?? appStateProvider()).clearCarPlayFailure(shown)
    }

    /// Records what the Error state should name as the thing to fix.
    private func noteErrorIssue() {
        let appState = lastBoundAppState ?? appStateProvider()
        var updated = controls
        // The mode whose controller reported the failure, even if the
        // setting changed a moment ago.
        updated.errorIssue = setupIssueProvider(appState, observedVoiceMode ?? CarPlayVoiceMode.current(in: appState))
        updateControls(updated)
    }

    /// What stops Voice in `mode`, as far as the app can tell: no Hermes
    /// connection, then for classic Voice its switch, a denied microphone
    /// and its speech providers; for a live mode its host, then a denied
    /// microphone. nil
    /// when nothing in the setup explains the failure.
    /// Whether the app has no signed-in Hermes dashboard to connect to (not
    /// merely offline or mid-restore).
    static func isSignedOut(in appState: AppState) -> Bool {
        guard !appState.isConnected, !appState.isConnecting, !appState.isRestoringSavedCredentials else { return false }
        return appState.connection == nil || appState.showLogin
    }

    static func setupIssue(
        in appState: AppState,
        mode: CarPlayVoiceMode,
        isMicrophoneDenied: Bool = VoiceSetupIssue.isMicrophoneDenied
    ) -> VoiceSetupIssue? {
        if Self.isSignedOut(in: appState) { return .notSignedIn }
        if !appState.isConnected { return .notConnected }
        // Voice never turned on is the first thing to fix: until it is,
        // iOS never asked for the microphone.
        if mode == .classic, !appState.isVoiceEnabled { return .voiceOff }
        switch mode {
        case .classic:
            if isMicrophoneDenied { return .microphoneDenied }
            return appState.voiceSetupIssue
        // The controllers keep a host issue only while the call is failed
        // on it. Not gated on `phase` here: this runs inside the `$phase`
        // sink, where the property still reads the phase being replaced.
        // The host is checked before the microphone is asked for, so a
        // host issue is what stopped this call even with the mic denied.
        // Consent is asked before the host is checked (#827): only the
        // phone can give it.
        case .geminiLive:
            return consentIssue(appState.geminiLiveController.awaitingConsent)
                ?? liveIssue(appState.geminiLiveController.hostIssue, .geminiLive)
                ?? (isMicrophoneDenied ? .microphoneDenied : nil)
        case .qwenLive:
            return consentIssue(appState.qwenLiveController.awaitingConsent)
                ?? liveIssue(appState.qwenLiveController.hostIssue, .qwenLive)
                ?? (isMicrophoneDenied ? .microphoneDenied : nil)
        case .gptLive:
            return consentIssue(appState.gptLiveController.awaitingConsent)
                ?? liveIssue(appState.gptLiveController.hostIssue, .gptLive)
                ?? (isMicrophoneDenied ? .microphoneDenied : nil)
        case .grokLive:
            return consentIssue(appState.grokLiveController.awaitingConsent)
                ?? liveIssue(appState.grokLiveController.hostIssue, .grokLive)
                ?? (isMicrophoneDenied ? .microphoneDenied : nil)
        // Local Live never asks for consent: the speech server is the user's own.
        case .localLive:
            return liveIssue(appState.localLiveController.hostIssue, .localLive)
                ?? (isMicrophoneDenied ? .microphoneDenied : nil)
        }
    }

    private static func consentIssue(_ mode: LiveVoiceModeName?) -> VoiceSetupIssue? {
        mode.map { .providerConsentNeeded($0) }
    }

    private static func liveIssue(_ hostIssue: LiveVoiceHostIssue?, _ mode: LiveVoiceModeName) -> VoiceSetupIssue? {
        switch hostIssue {
        case .pluginMissing: return .notifierPluginMissing
        case .pluginOff(let remedy): return .notifierPluginOff(detail: remedy)
        case .notSetUp: return .liveModeNotSetUp(mode)
        case nil: return nil
        }
    }

    /// Status sounds, classic mode only (see `CarPlayEarcon`).
    private func playEarcon(from previous: CarPlayVoiceState?, to state: CarPlayVoiceState) {
        guard observedVoiceMode == .classic,
              preferencesProvider().playsSounds,
              let earcon = CarPlayEarcon.forTransition(from: previous, to: state) else { return }
        earconPlayer(earcon)
    }

    // MARK: - Home

    /// The home's row handlers, fenced like the voice buttons to the
    /// connection the home was built for.
    func makeBrowseHandlers() -> CarPlayBrowseHandlers {
        let generation = connectionGeneration
        func fenced<Value>(_ action: @escaping (CarPlayVoiceCoordinator, Value) -> Void) -> (Value) -> Void {
            { [weak self] value in
                guard let self, self.isCurrent(generation) else { return }
                action(self, value)
            }
        }
        func fencedAction(_ action: @escaping (CarPlayVoiceCoordinator) -> Void) -> () -> Void {
            { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                action(self)
            }
        }
        return CarPlayBrowseHandlers(
            openChat: fenced { $0.openChat($1) },
            newVoiceChat: fencedAction { $0.startNewVoiceChat() },
            replayJob: fenced { $0.replayJob($1) },
            runShortcut: fenced { $0.runShortcut($1) },
            selectMode: fenced { $0.selectVoiceMode($1) },
            selectAgent: fenced { $0.selectAgent(at: $1) },
            openSharedBots: fencedAction { $0.openSharedBots() }
        )
    }

    /// The voice screen's Browse and End buttons, and "Choose a chat first":
    /// the tabs replace the voice screen, on `tab` when one is named and on
    /// the first tab (`firstHomeTab`) otherwise. Only at Ready or Error, since Apple requires the
    /// voice screen while Voice runs; a conversation that starts brings it
    /// back.
    func showHome(tab: CarPlayHomeTab? = nil) {
        guard isConnected, let home else { return }
        // A tab the driver opens wins over a chat list still waiting for
        // the voice screen.
        isChatPickerPending = false
        if isBrowsing {
            if let tab {
                selectedTab = tab
                tabSelector(home.tabBar, home.list(for: tab))
            }
            return
        }
        // A Browse queued before a turn started moves nothing.
        if let shown = shownState, shown != .ready, shown != .error { return }
        selectedTab = tab ?? firstHomeTab
        isBrowsing = true
        putVoiceScreenAway()
    }

    /// How long after the tabs become the root template the tab asked for
    /// is selected. CarPlay opens a tab bar made root on its first tab and
    /// ignores a selection made before then or in the completion; one made
    /// after the tabs have settled sticks (on device, iOS 27.3). Tests
    /// shorten it.
    var homeTabReselectDelay: Duration = .milliseconds(600)
    /// Waits out that delay; tests end each wait themselves.
    var homeTabReselectWait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Selects a tab on the car; tests record the selections.
    var tabSelector: (CPTabBarTemplate, CPTemplate) -> Void = { $0.select($1) }

    /// Makes the tabs the root template once the voice screen is on the car
    /// (one still on its way is put away when it lands). States that
    /// arrive meanwhile are retained for the next voice template, which
    /// opens on them.
    private func putVoiceScreenAway() {
        guard isTemplatePresented, let home, let interfacing else { return }
        pendingPresentationState = lastActivatedState
        lastActivatedState = nil
        isTemplatePresented = false
        let generation = connectionGeneration
        interfacing.setRootTemplate(home.tabBar, animated: false) { [weak self] success, error in
            Task { @MainActor [weak self] in
                self?.homeShown(generation: generation, success: success, error: error)
            }
        }
    }

    /// The tabs are the root template: the tab asked for is selected once
    /// they settle. Tabs that failed to show bring the voice screen back,
    /// so the car always has a template to be driven through.
    private func homeShown(generation: UInt64, success: Bool, error: (any Error)?) {
        guard isCurrent(generation), isBrowsing, let home else { return }
        guard success, error == nil else {
            carPlayLogger.error("home install failed: \(LogRedaction.describing(error), privacy: .public)")
            returnToVoiceScreen()
            return
        }
        guard let tab = selectedTab, tab != firstHomeTab else { return }
        pendingTabReselect = tab
        let delay = homeTabReselectDelay
        let wait = homeTabReselectWait
        Task { @MainActor [weak self] in
            await wait(delay)
            // A task from an earlier connection never touches this one's.
            guard let self, self.isCurrent(generation), self.pendingTabReselect == tab else { return }
            self.pendingTabReselect = nil
            guard self.isBrowsing,
                  self.selectedTab == tab, self.home?.tabBar === home.tabBar else { return }
            self.tabSelector(home.tabBar, home.list(for: tab))
        }
    }

    /// Back to the voice screen, before Voice starts: a fresh template,
    /// built for the controls now and opening on the state it missed.
    private func returnToVoiceScreen() {
        guard isBrowsing else { return }
        isBrowsing = false
        pendingTabReselect = nil
        guard isConnected, template != nil else { return }
        // The agent picked on the tabs may be another one: its picture goes
        // in now, since a turn that starts first would keep the last one's.
        controls.picture = Self.agentPicture(in: lastBoundAppState ?? appStateProvider(), farAgent: farAgent)
        installVoiceTemplate(presenting: pendingPresentationState ?? .ready)
    }

    /// The voice screen is on the car.
    func handleTemplateDidAppear(_ appeared: CPTemplate) {
        guard let template, appeared === template, isTemplatePresented else { return }
        // A chat picked or renamed while the home showed is in the title.
        scheduleChatTitleRefresh()
    }

    /// When CarPlay removes the active voice template from the stack (as
    /// distinct from switching to Apple Maps or CarPlay Home/Dashboard, where
    /// the template stays on `templates`), end any running conversation or
    /// in-flight connection wait.
    func handleTemplateDidDisappear(_ disappeared: CPTemplate) {
        guard isConnected, !isBrowsing,
              let template, disappeared === template else { return }
        // Switching to Apple Maps or CarPlay Home/Dashboard fires
        // templateDidDisappear while keeping the voice template on the stack;
        // only removal from `templates` ends the call.
        guard !(interfacing?.templates.contains { $0 === template } ?? false) else { return }
        isTemplatePresented = false
        isBrowsing = true
        lastActivatedState = nil
        pendingPresentationState = nil
        soundedPendingState = nil
        voiceStartRequest &+= 1
        driverStartRequestAtLastEnd = driverStartRequest
        connectionWaitTask?.cancel()
        connectionWaitTask = nil
        endConversation()
    }

    /// The tab lists live as long as the connection, filled from the bound
    /// app state and kept current: chats, jobs, the shortcuts, the voice
    /// modes and agents.
    private func startKeepingHomeCurrent(_ appState: AppState) {
        guard home != nil else { return }
        startKeepingChatsCurrent(appState)
        startKeepingJobsCurrent(appState)
        shortcutsObservation = preferencesProvider().$shortcuts
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleChatsRefresh() }
        // Choose a chat first turned on or off mid-drive reorders the tabs.
        tabOrderObservation = preferencesProvider().$choosesChatFirst
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] chatsFirst in
                guard let home = self?.home else { return }
                home.tabBar.updateTemplates(home.templates(chatsFirst: chatsFirst))
            }
        refreshTalkTab(in: appState)
        refreshVoiceTab()
    }

    private func stopKeepingHomeCurrent() {
        jobsObservation?.cancel()
        jobsObservation = nil
        jobsTemplate = nil
        shortcutsObservation?.cancel()
        shortcutsObservation = nil
        tabOrderObservation?.cancel()
        tabOrderObservation = nil
        shownTalk = nil
        shownVoice = nil
        stopKeepingChatsCurrent()
    }

    /// Talk: New voice chat, the chat Listen continues, the shortcuts.
    private func refreshTalkTab(in appState: AppState) {
        guard let talk = home?.talk else { return }
        let attached = attachedChatID(in: appState)
        let listed = (shownChats?.pinned ?? []) + (shownChats?.recent ?? [])
        let chat = chosenChat ?? listed.first { $0.matches(attached) }
        let shortcuts = preferencesProvider().shortcuts
        let sharesBots = hasSharedBots()
        if let shownTalk, shownTalk.chat == chat, shownTalk.shortcuts == shortcuts, shownTalk.sharesBots == sharesBots { return }
        shownTalk = (chat, shortcuts, sharesBots)
        talk.updateSections(CarPlayBrowseTemplateFactory.talkSections(
            continuing: chat,
            shortcuts: shortcuts,
            sharesBots: sharesBots,
            handlers: makeBrowseHandlers()
        ))
    }

    /// Bots shared with this device came or went.
    func sharedBotsChanged() {
        guard isConnected, home != nil else { return }
        refreshTalkTab(in: lastBoundAppState ?? appStateProvider())
    }

    /// Talk's Shared with you. Only from the tabs, and never over a conversation.
    private func openSharedBots() {
        guard isConnected, isBrowsing else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        if Self.hasRunningConversation(in: appState) || appState.isCallHoldingAudio {
            // One that failed or rests at Ready is over for the driver, but would still hold a guest's call off.
            if let shown = shownState, shown != .ready, shown != .error { return }
            endConversation()
        }
        // A pick still opening its chat doesn't start a call over the shared bots.
        voiceStartRequest &+= 1
        chatOpenRequest &+= 1
        driverStartRequestAtLastEnd = driverStartRequest
        showSharedBots?()
    }

    /// Back from the shared bots: the tabs again, where they were left.
    func showHomeAfterSharedBots() {
        guard isConnected, isBrowsing, let home, let interfacing else { return }
        let generation = connectionGeneration
        interfacing.setRootTemplate(home.tabBar, animated: false) { [weak self] success, error in
            Task { @MainActor [weak self] in
                self?.homeShown(generation: generation, success: success, error: error)
            }
        }
    }

    /// Voice: the voice modes, with the one in use marked, and the agents.
    private func refreshVoiceTab() {
        guard isConnected, let voice = home?.voice else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        forgetStaleFarAgent(appState)
        let agents = Self.agents(in: appState)
        listedAgents = agents.count > 1 ? agents : []
        let modes = CarPlayBrowse.modeRows(current: listedVoiceMode(in: appState))
        let agentRows = CarPlayBrowse.agentRows(
            agents: agents,
            active: appState.activeProfile,
            picked: farAgent,
            displayName: { Self.agentTitle($0, in: appState) },
            picture: { Self.agentPicture(of: $0, in: appState) }
        )
        if let shownVoice, shownVoice.modes == modes, shownVoice.agents == agentRows { return }
        shownVoice = (modes, agentRows)
        voice.updateSections(CarPlayBrowseTemplateFactory.voiceSections(
            modes: modes,
            agents: agentRows,
            handlers: makeBrowseHandlers()
        ))
    }

    /// Jobs: each Voice Job's status, with the tab's badge on while one is
    /// waiting for the driver.
    private func startKeepingJobsCurrent(_ appState: AppState) {
        let supervisor = appState.voiceBackgroundJobSupervisor
        let handlers = makeBrowseHandlers()
        showJobRows(supervisor.jobs, handlers: handlers)
        // `@Published` sends the new value before storing it, so the
        // jobs come from the change itself.
        jobsObservation = supervisor.$jobs
            .dropFirst()
            .sink { [weak self] jobs in self?.showJobRows(jobs, handlers: handlers) }
    }

    private func showJobRows(_ jobs: [VoiceBackgroundJob], handlers: CarPlayBrowseHandlers) {
        guard let list = jobsTemplate else { return }
        list.updateSections(CarPlayBrowseTemplateFactory.jobSections(
            rows: CarPlayBrowse.jobRows(from: jobs),
            handlers: handlers
        ))
        list.showsTabBadge = jobs.contains { !$0.isThreadTurn && $0.status == .needsInput }
    }

    // MARK: - Ready title

    /// The chat the Ready title names: the one picked in the car, else for
    /// the classic mode the listed chat open on the phone, which Listen
    /// continues. A live call's Listen starts a new chat unless one was
    /// picked, so it names none.
    static func listenChatTitle(
        in appState: AppState,
        mode: CarPlayVoiceMode,
        chosenChat: CarPlayChatRow?
    ) -> String? {
        if let chosenChat { return chosenChat.title }
        guard mode == .classic, let session = openListedChat(in: appState) else { return nil }
        return CarPlayBrowse.recentChats(from: [session]).first?.title
    }

    /// The listed chat open on the phone, matched by any of its ids.
    static func openListedChat(in appState: AppState) -> SessionSummary? {
        guard let activeSessionId = appState.activeSessionId else { return nil }
        return appState.activeProfileSessions.first {
            $0.id == activeSessionId || $0.storedSessionId == activeSessionId
                || $0.alternateIds.contains(activeSessionId)
        }
    }

    private func scheduleChatTitleRefresh() {
        guard isConnected, !isChatTitleRefreshScheduled else { return }
        isChatTitleRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isChatTitleRefreshScheduled = false
            self.refreshChatTitle()
            // The Voice tab's rows wear the agents' pictures too.
            self.refreshVoiceTab()
        }
    }

    /// Brings the Ready title and the agent's picture up to date. Only while the car rests on the
    /// voice screen at Ready, where the title shows: the new template it
    /// takes would pop a list pushed over it, and isn't worth a swap
    /// mid-turn. Reaching Ready again, or the voice screen coming back,
    /// tries again.
    private func refreshChatTitle() {
        guard isConnected, template != nil, isTemplatePresented, !isBrowsing,
              shownState == .ready else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        let title = Self.listenChatTitle(
            in: appState,
            mode: observedVoiceMode ?? CarPlayVoiceMode.current(in: appState),
            chosenChat: chosenChat
        )
        let picture = Self.agentPicture(in: appState, farAgent: farAgent)
        guard title != controls.chatTitle || picture != controls.picture else { return }
        var updated = controls
        updated.chatTitle = title
        updated.picture = picture
        updateControls(updated)
    }

    /// The picture of the agent Voice talks to: a far agent's as its own
    /// dashboard knows it, else the profile on screen's. Nil without one,
    /// and the voice screen shows the orb.
    static func agentPicture(in appState: AppState, farAgent: CarPlayAgent?) -> CarPlayVoicePicture? {
        if let farAgent, farAgent.dashboardID != nil {
            return agentPicture(of: farAgent, in: appState)
        }
        return .at(appState.profileAvatarURL(for: appState.activeProfile))
    }

    /// A listed agent's picture: its own dashboard's for another
    /// dashboard's agent, the profile's picture otherwise.
    static func agentPicture(of agent: CarPlayAgent, in appState: AppState) -> CarPlayVoicePicture? {
        if let dashboardID = agent.dashboardID {
            return .at(appState.farAvatarURL(for: agent.profile, on: dashboardID))
        }
        return .at(appState.profileAvatarURL(for: agent.profile))
    }

    /// A conversation is starting on the phone (its Voice button, a live
    /// call, a wake phrase, Siri) while the car is connected. The voice
    /// screen goes up now, before the microphone opens, as it does for
    /// every start from the car. CarPlay lets a voice app record only
    /// alongside its voice control template, and a phone start used to open
    /// the microphone under the chat list and bring the voice screen back
    /// only once it was listening: the car didn't hear the driver.
    func conversationStartingOnPhone(in appState: AppState) {
        guard isConnected, lastBoundAppState === appState else { return }
        // The phone may have opened another voice than the profile's mode
        // (classic voice for a call from Hermes on the hands-free option).
        observeCurrentVoiceMode(appState)
        // A chat list still waiting for the voice screen stays closed.
        isChatPickerPending = false
        guard isBrowsing else { return }
        returnToVoiceScreen()
    }

    /// The Chats tab starts over for another agent: its chats, and their
    /// load, are that agent's.
    private func restartChatsList() {
        guard isConnected, home != nil else { return }
        startKeepingChatsCurrent(lastBoundAppState ?? appStateProvider())
        refreshVoiceTab()
    }

    /// The tabs replace the voice screen, on Chats, at Ready or Error.
    func showChats() {
        showHome(tab: .chats)
    }

    /// The Chats tab: New voice chat, then pinned chats, then recent ones.
    /// It follows the chats for the whole connection, and loads them when
    /// there are none yet (#514).
    private func startKeepingChatsCurrent(_ appState: AppState) {
        // A fresh list starts from clean state, whatever the last one left.
        stopKeepingChatsCurrent()
        guard let list = home?.chats else { return }
        let chats = shownChatList(in: appState)
        let placeholder = chatsPlaceholder(for: chats, in: appState)
        let attached = attachedChatID(in: appState)
        list.updateSections(CarPlayBrowseTemplateFactory.chatSections(
            chats: chats,
            placeholder: placeholder,
            attachedChatID: attached,
            handlers: makeBrowseHandlers()
        ))
        chatsTemplate = list
        shownChats = chats
        shownChatsPlaceholder = placeholder
        shownAttachedChatID = attached
        // `@Published` sends before the value is stored, so the list is
        // rebuilt once the change has landed, from AppState itself. The
        // open chat moves the marker on the chat Listen talks in.
        chatsObservation = Publishers.MergeMany(
            appState.sessionsValues.map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.$pinnedSessionIDs.map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.$pinnedChatOrder.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.isConnectedValues.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.isConnectingValues.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.$showLogin.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.$isRestoringSavedCredentials.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.$activeSessionId.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            // Which chats are this agent's, and which are bots'.
            appState.activeProfileValues.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            appState.botRosterValues.map { _ in () }.dropFirst().eraseToAnyPublisher(),
            // Which chat is Pulse's, left out (the feed names it).
            appState.pulseHomeChatIDValues.removeDuplicates().map { _ in () }.dropFirst().eraseToAnyPublisher(),
            // Another combined dashboard's agent's chats, from its kept read.
            appState.$combinedDashboardChats.map { _ in () }.dropFirst().eraseToAnyPublisher()
        )
        .sink { [weak self] _ in self?.scheduleChatsRefresh() }
        loadChatsIfMissing(appState)
    }

    /// The chat Listen talks in, which the list marks: the one picked in
    /// the car, else for the classic mode the chat open on the phone.
    private func attachedChatID(in appState: AppState) -> String? {
        if let chosenChat { return chosenChat.sessionID }
        let mode = observedVoiceMode ?? CarPlayVoiceMode.current(in: appState)
        // The row's own id, whichever of its ids the phone has open, so
        // the marker and the Ready title always agree.
        return mode == .classic ? Self.openListedChat(in: appState)?.id : nil
    }

    /// The picked far agent stops being one once its dashboard is the one
    /// on screen (its profiles are the screen's now) or leaves the group.
    private func forgetStaleFarAgent(_ appState: AppState) {
        guard let id = farAgent?.dashboardID else { return }
        if id == appState.activeDashboardID || !appState.isInCombinedGroup(id) { farAgent = nil }
    }

    private func shownChatList(in appState: AppState) -> CarPlayChatList {
        forgetStaleFarAgent(appState)
        if let far = farAgent, let id = far.dashboardID {
            return Self.farChatList(far.profile, in: id, appState: appState)
        }
        return Self.chatList(in: appState)
    }

    /// Another combined dashboard's agent's chats, as its kept read lists
    /// them: its Pulse chat and Bot Chats left out, as the list on screen
    /// leaves out its own; pins are this dashboard's, so none are pinned.
    static func farChatList(_ profile: String, in dashboardID: UUID, appState: AppState) -> CarPlayChatList {
        let pulse = appState.farPulseHomes(in: dashboardID)
        let rows = (appState.combinedDashboardChats[dashboardID]?.sessions ?? []).filter { row in
            appState.profilesMatch(row.profile ?? "default", profile)
                && Set(SessionContentSearch.identities(of: row)).isDisjoint(with: pulse)
                && !appState.isFarBotChat(row, in: dashboardID)
        }
        return CarPlayBrowse.chatList(from: rows, isPinned: { _ in false })
    }

    private static func chatList(in appState: AppState) -> CarPlayChatList {
        // Pulse's chat stays behind the Pulse screen, as in Chats.
        CarPlayBrowse.chatList(
            from: appState.activeProfileSessions.filter { !appState.isPulseHomeChat($0) },
            isPinned: { appState.isSessionPinned($0) },
            arrangePinned: { appState.arrangePinned($0, session: { $0 }) }
        )
    }

    /// What stands in for the chats while there are none to show yet.
    private func chatsPlaceholder(for chats: CarPlayChatList, in appState: AppState) -> String? {
        guard chats.pinned.isEmpty, chats.recent.isEmpty else { return nil }
        // A far agent's list stands on its own dashboard's kept connection,
        // not the screen's, and stays loading until a read of it has landed
        // (a failed one is tried again, `loadChatsIfMissing`) (issue 3077).
        // One that isn't kept now is signed in quietly for the read where
        // it can be (`readFarCallDashboardChats`): loading, not connecting.
        if let far = farAgent?.dashboardID {
            if chatCatalogLoad != nil || !didRequestChatCatalog || !farChatsRead(far, in: appState) {
                let reachable = appState.farDashboardKeptForCalls(far) || appState.watchCanReachFarDashboard(far)
                return AppLocalization.string(reachable ? "Loading chats…" : "Connecting…")
            }
            return nil
        }
        if Self.isSignedOut(in: appState) {
            return AppLocalization.string("Sign in to Conduit on your iPhone", table: .voice)
        }
        if !appState.isConnected { return AppLocalization.string("Connecting…") }
        if chatCatalogLoad != nil || !didRequestChatCatalog { return AppLocalization.string("Loading chats…") }
        return nil
    }

    /// Whether a read of the far agent's own profile has landed: its
    /// dashboard has a kept read and the agent's profile isn't among those
    /// whose read failed (another profile answering isn't enough). A
    /// profile the kept read didn't list (its roster read failed) wasn't
    /// read either (#3143).
    private func farChatsRead(_ far: UUID, in appState: AppState) -> Bool {
        guard let chats = appState.combinedDashboardChats[far] else { return false }
        guard let profile = farAgent?.profile else { return true }
        return chats.profiles.contains { AppState.profilesMatch($0, profile) }
            && !chats.unreadProfiles.contains { AppState.profilesMatch($0, profile) }
    }

    /// Asks for the chats once while the list shows none and Hermes is
    /// connected. The car can open the list before anything loaded them.
    private func loadChatsIfMissing(_ appState: AppState) {
        guard chatsTemplate != nil, !didRequestChatCatalog, chatCatalogLoad == nil,
              appState.isConnected || farAgent?.dashboardID != nil else { return }
        // A far agent's are read through its own kept connection. One whose
        // dashboard isn't kept now shows the list last kept, read again
        // once per open (signed in quietly for it) rather than left stale.
        let chats = shownChatList(in: appState)
        let farUnkept = farAgent?.dashboardID.map { !appState.farDashboardKeptForCalls($0) } ?? false
        guard (chats.pinned.isEmpty && chats.recent.isEmpty) || farUnkept else { return }
        didRequestChatCatalog = true
        let load = UUID()
        chatCatalogLoad = load
        // Another combined dashboard's agent's chats come from its kept
        // read, never the screen's catalog.
        let far = farAgent?.dashboardID
        Task { @MainActor [weak self, loader = chatCatalogLoader, farLoader = farChatsLoader] in
            if let far {
                await farLoader(appState, far)
            } else {
                await loader(appState)
            }
            guard let self, self.chatCatalogLoad == load else { return }
            self.chatCatalogLoad = nil
            // A far read that brought nothing back is tried again while the
            // list shows, rather than leave a bare list until it's reopened.
            if let far, !self.farChatsRead(far, in: appState) {
                let key = "\(far.uuidString)|\(self.farAgent?.profile.lowercased() ?? "")"
                let failures = self.farChatsFailures?.key == key ? (self.farChatsFailures?.count ?? 0) + 1 : 1
                let retry = UUID()
                self.farChatsFailures = (key, failures, retry)
                try? await Task.sleep(for: self.farChatsRetryWait(failures))
                // The list that scheduled it: one closed and opened again
                // meanwhile keeps its own schedule.
                guard self.chatCatalogLoad == nil, self.farAgent?.dashboardID == far,
                      self.farChatsFailures?.retry == retry else { return }
                self.didRequestChatCatalog = false
            } else {
                self.farChatsFailures = nil
            }
            self.scheduleChatsRefresh()
        }
    }

    private func scheduleChatsRefresh() {
        guard chatsTemplate != nil, !isChatsRefreshScheduled else { return }
        isChatsRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isChatsRefreshScheduled = false
            self.refreshChats()
        }
    }

    private func refreshChats() {
        // A list CarPlay already released ends its own observation.
        guard isConnected, let list = chatsTemplate else {
            stopKeepingChatsCurrent()
            return
        }
        let appState = lastBoundAppState ?? appStateProvider()
        // The Talk tab names the chat Listen continues, and the Voice tab
        // the agent and mode in use, which the same changes move.
        defer {
            refreshTalkTab(in: appState)
            refreshVoiceTab()
        }
        // A load that came back empty may have failed with the connection;
        // the next connection asks once more.
        // A far agent's list reads through its own kept connection, whatever
        // the screen's connection does: once per open, and again below when
        // its list isn't read (#3362).
        if !appState.isConnected, chatCatalogLoad == nil, farAgent?.dashboardID == nil { didRequestChatCatalog = false }
        // A far read that landed meanwhile (the phone's poll, a
        // sessions.changed) ends the backoff: a later failed car read
        // starts over from the shortest wait (#3323's review).
        if farChatsFailures != nil, let far = farAgent?.dashboardID, farChatsRead(far, in: appState) { farChatsFailures = nil }
        // With no backoff armed and no read on its way, a far list that
        // isn't read (its roster read failed after one landed, say) is
        // asked for again: the sleeping retry that would have re-armed the
        // ask is gone (#3346's reviews).
        if farChatsFailures == nil, chatCatalogLoad == nil, let far = farAgent?.dashboardID, !farChatsRead(far, in: appState) {
            didRequestChatCatalog = false
        }
        loadChatsIfMissing(appState)
        let chats = shownChatList(in: appState)
        let placeholder = chatsPlaceholder(for: chats, in: appState)
        let attached = attachedChatID(in: appState)
        guard chats != shownChats || placeholder != shownChatsPlaceholder
                || attached != shownAttachedChatID else { return }
        shownChats = chats
        shownChatsPlaceholder = placeholder
        shownAttachedChatID = attached
        list.updateSections(CarPlayBrowseTemplateFactory.chatSections(
            chats: chats,
            placeholder: placeholder,
            attachedChatID: attached,
            handlers: makeBrowseHandlers()
        ))
    }

    private func stopKeepingChatsCurrent() {
        chatsObservation?.cancel()
        chatsObservation = nil
        chatsTemplate = nil
        shownChats = nil
        shownChatsPlaceholder = nil
        shownAttachedChatID = nil
        chatCatalogLoad = nil
        didRequestChatCatalog = false
        farChatsFailures = nil
        isChatsRefreshScheduled = false
    }

    /// Shows the Chats tab once the voice screen is on the car.
    func showChatPicker() {
        guard isConnected else { return }
        guard !didTemplateInstallFail else {
            let generation = connectionGeneration
            Task { @MainActor [weak self] in
                await self?.establishVoice(generation: generation)
            }
            return
        }
        guard isTemplatePresented, templateControls == controls else {
            isChatPickerPending = true
            return
        }
        showChats()
    }

    /// New voice chat, from the chat list: Voice starts in a new chat, the
    /// one tap the car used to open with.
    func startNewVoiceChat() {
        returnToVoiceScreen()
        chosenChat = nil
        startNewChat()
    }

    /// A chat from the list: Voice continues in that chat. A live call is
    /// attached to it, as a call started from that chat on the phone is.
    func openChat(_ row: CarPlayChatRow) {
        returnToVoiceScreen()
        driverStartRequest &+= 1
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            await self?.onAgentDashboard(generation: generation) { [weak self] in
                await self?.performOpenChat(row, generation: generation)
            }
        }
    }

    /// Voice starts as soon as the chat is picked, with no Listen tap
    /// (#378). Hermes may still be reconnecting (the phone is usually locked
    /// in a car), so the open waits for it rather than failing at once.
    func performOpenChat(_ row: CarPlayChatRow, generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        chosenChat = row
        chatOpenRequest &+= 1
        let request = chatOpenRequest
        let startRequest = voiceStartRequest
        // A newer pick, an End tap or a lost car ends this one.
        func isWanted() -> Bool {
            isCurrent(generation) && isConnected
                && chatOpenRequest == request && voiceStartRequest == startRequest
        }
        let appState = lastBoundAppState ?? appStateProvider()
        observeCurrentVoiceMode(appState)
        let mode = CarPlayVoiceMode.current(in: appState)
        if let liveMode = CarPlayLiveVoiceMode(mode) {
            endConversation()
            guard await waitForHermes(appState: appState, generation: generation), isWanted() else { return }
            // The car shows the pick is under way while the phone opens it.
            forward(.processing)
            // The phone shows the chat the call is attached to, as when the
            // call starts from that chat there, unless it's slow to (#1362).
            // Another dashboard's chat isn't opened on the phone: the screen
            // stays on its own dashboard, and the call attaches to the chat.
            var opened: AppState.SessionOpenOutcome? = .opened
            if farAgent == nil {
                opened = await openChatOnPhone(row.sessionID, in: appState, within: liveChatOpenWait)
            }
            guard isWanted() else { return }
            if opened != .opened {
                // The phone not showing it doesn't change which chat the
                // driver picked: the call is still attached to it, so its
                // requests land there and not in new chats (#378).
                carPlayLogger.notice("picked chat not open on the phone yet; the call still attaches to it")
            }
            await establishLiveVoice(liveMode, appState: appState, generation: generation, attachingTo: row.thread)
            return
        }
        if appState.voiceConversationController.hasLiveVoiceSession {
            appState.closeVoiceConversation()
        }
        guard await waitForHermes(appState: appState, generation: generation), isWanted() else { return }
        // Classic Voice talks in the open chat, so it waits for the open,
        // with the car showing the pick is under way (#1362).
        forward(.processing)
        var opened = await chatOpener(appState, row.sessionID)
        // Something on the phone (the automatic resume after reconnecting)
        // can take the chat view from the pick; the driver's pick wins.
        if opened == .superseded, isWanted() {
            opened = await chatOpener(appState, row.sessionID)
        }
        guard isWanted() else { return }
        guard opened == .opened else {
            settleUnopenedChat(opened)
            return
        }
        guard let outcome = await prepareWaitingForConnection(appState: appState, generation: generation) else { return }
        guard voiceStartRequest == startRequest else {
            closeStartEndedMeanwhile(outcome)
            return
        }
        await completeListenTurn(generation: generation, outcome: outcome)
    }

    /// A chat open that did not land: only a failed one shows Error. A
    /// superseded one (another chat was opened meanwhile) is navigation, and
    /// the navigation that won publishes the car's next state, so nothing is
    /// shown over it, though the car leaves the open's Thinking for Ready
    /// when no conversation came of it.
    private func settleUnopenedChat(_ outcome: AppState.SessionOpenOutcome) {
        switch outcome {
        case .failed, .restoreFailed:
            handleControllerState(.failed(""))
        case .superseded:
            if shownState == .processing, !hasOpenConversation(in: lastBoundAppState ?? appStateProvider()) {
                forward(.ready)
            }
        case .opened:
            break
        }
    }

    /// Opens a chat on the phone, waiting at most `limit` for it: nil when
    /// the open is still going, which it goes on doing.
    private func openChatOnPhone(
        _ sessionID: String,
        in appState: AppState,
        within limit: Duration
    ) async -> AppState.SessionOpenOutcome? {
        let opener = chatOpener
        let race = FirstAnswer<AppState.SessionOpenOutcome?>()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            race.timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                race.answer(nil)
            }
            Task { @MainActor in
                race.answer(await opener(appState, sessionID))
            }
        }
    }

    /// A settled Voice Job: its outcome is spoken again in the conversation
    /// this starts (or the one already open).
    func replayJob(_ jobID: UUID) {
        returnToVoiceScreen()
        driverStartRequest &+= 1
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(generation), self.isConnected else { return }
            // On the picked agent's dashboard, as every start from the car.
            await self.onAgentDashboard(generation: generation) { [weak self] in
                guard let self else { return }
                let appState = self.lastBoundAppState ?? self.appStateProvider()
                // The conversation opens first, so the replayed notice meets
                // a session that can speak it (a live call takes it once
                // ready).
                await self.performStartListeningTurn(generation: generation)
                // A conversation that did not open shows its error; the
                // outcome is not queued for whichever chat Voice opens next.
                guard self.isCurrent(generation), self.isConnected,
                      self.hasOpenConversation(in: appState),
                      let shown = self.shownState, shown != .error else { return }
                appState.voiceBackgroundJobSupervisor.replayOutcome(jobID: jobID)
            }
        }
    }

    /// A shortcut: its prompt starts as a Voice Job, and the conversation
    /// this opens speaks the result when the job is done.
    func runShortcut(_ shortcut: CarPlayShortcut) {
        returnToVoiceScreen()
        driverStartRequest &+= 1
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            // On the picked agent's dashboard: its job and the call that
            // speaks it, as every start from the car.
            await self?.onAgentDashboard(generation: generation) { [weak self] in
                await self?.performRunShortcut(shortcut, generation: generation)
            }
        }
    }

    func performRunShortcut(_ shortcut: CarPlayShortcut, generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        // A refused job (too many running), or one taken back while it was
        // starting, has no outcome to wait for, so the car shows Error
        // instead of opening a conversation.
        let created = CreatedJobBox()
        let startRequest = voiceStartRequest
        let driverRequest = driverStartRequest
        _ = await appState.voiceBackgroundJobSupervisor.startJob(
            instructions: shortcut.prompt,
            onJobCreated: { created.id = $0 }
        )
        // After End, or a newer start, the car is no longer this one's.
        guard isCurrent(generation), isConnected, voiceStartRequest == startRequest,
              driverStartRequest == driverRequest else { return }
        let takenBack = appState.voiceBackgroundJobSupervisor.jobs.contains { $0.id == created.id && $0.status == .cancelled }
        guard created.id != nil, !takenBack else {
            handleControllerState(.failed(""))
            return
        }
        await performStartListeningTurn(generation: generation)
    }

    /// Switches the profile's voice mode from the car. The running
    /// conversation ends first, as switching on the phone does.
    func selectVoiceMode(_ mode: CarPlayVoiceMode) {
        // A tap from a list left behind by a disconnect never changes the
        // saved mode.
        guard isConnected else { return }
        // The Voice tab stays up, its mark moved to the mode picked.
        defer { refreshVoiceTab() }
        let appState = lastBoundAppState ?? appStateProvider()
        guard mode != listedVoiceMode(in: appState) else { return }
        endConversation()
        guard let far = farAgent, let dashboardID = far.dashboardID else {
            // Saved as Settings > Voice > Voice mode saves it.
            appState.applyVoiceMode(mode.choice)
            observeCurrentVoiceMode(appState)
            return
        }
        // Another combined dashboard's agent: saved there, as its Settings
        // keep it (Settings stay per instance). Classic talks through the
        // chat on screen, so its agent is then switched to.
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Not a start: an End meanwhile doesn't call it off (issue 3077).
            await self.onAgentDashboard(generation: generation, endCallsOff: false) { [weak self] in
                guard let self else { return }
                (self.lastBoundAppState ?? self.appStateProvider()).applyVoiceMode(mode.choice)
            }
            guard self.isCurrent(generation), self.isConnected, self.farAgent == far else { return }
            let appState = self.lastBoundAppState ?? self.appStateProvider()
            if appState.canStartLiveCallOnFarDashboard(dashboardID, profile: far.profile, reaching: true) { return }
            self.farAgent = nil
            self.chosenChat = nil
            _ = await self.switchToAgent(far.profile, on: dashboardID, appState: appState, generation: generation)
        }
    }

    /// The mode the voice list marks: another combined dashboard's agent's
    /// as set there (Classic when it's set to Classic there, issue 3077),
    /// else the dashboard on screen's.
    private func listedVoiceMode(in appState: AppState) -> CarPlayVoiceMode {
        guard let far = farAgent, let dashboardID = far.dashboardID,
              appState.farDashboardKeptForCalls(dashboardID)
                || appState.canStartLiveCallOnFarDashboard(dashboardID, profile: far.profile, reaching: true) else {
            return CarPlayVoiceMode.listed(in: appState)
        }
        return appState.voiceModeOnFarDashboard(dashboardID, profile: far.profile, reaching: true).map { CarPlayVoiceMode($0) } ?? .classic
    }

    /// Switches the agent (Hermes profile) from the car.
    /// Every agent of a combined group, as Chats' profile strip lists them
    /// (one per Hermes, in the group's one order); outside a group, the
    /// dashboard on screen's profiles.
    static func agents(in appState: AppState) -> [CarPlayAgent] {
        appState.combinedProfileStrip(own: appState.profiles).map {
            CarPlayAgent(dashboardID: $0.isOther ? $0.dashboardID : nil, profile: $0.profile)
        }
    }

    /// Another combined dashboard's agent is named with its dashboard, as
    /// its chip's badge on Chats' strip tells it apart.
    static func agentTitle(_ agent: CarPlayAgent, in appState: AppState) -> String {
        guard let dashboardID = agent.dashboardID else { return appState.profileDisplayName(agent.profile) }
        let dashboard = appState.combinedDashboardBadge(dashboardID)?.name ?? ""
        return dashboard.isEmpty ? agent.profile : "\(agent.profile) · \(dashboard)"
    }

    func selectAgent(at index: Int) {
        // A tap from a list left behind by a disconnect never ends the
        // conversation or switches the agent.
        guard isConnected else { return }
        // The Voice tab stays up, its mark moved to the agent picked.
        defer { refreshVoiceTab() }
        guard listedAgents.indices.contains(index) else { return }
        let agent = listedAgents[index]
        agentPicks &+= 1
        let appState = lastBoundAppState ?? appStateProvider()
        if let dashboardID = agent.dashboardID {
            queuedAgentObservation = nil
            queuedAgent = V2QueuedProfilePick()
            guard agent != farAgent else { return }
            // Kept connected, or able to sign in quietly for the call with
            // the iPhone in the pocket, and set to a live mode there: the
            // car calls it in place, with no switch. Otherwise (Classic
            // voice talks through the chat on screen) the phone switches.
            guard appState.canStartLiveCallOnFarDashboard(dashboardID, profile: agent.profile, reaching: true) else {
                farAgent = nil
                switchAgent(to: agent.profile, on: dashboardID, appState: appState)
                return
            }
            // A call to another agent ends first, as a switch would end it.
            endConversation()
            farAgent = agent
            // The picked chat belongs to the agent left behind.
            chosenChat = nil
            return
        }
        // Back to an agent of the dashboard on screen.
        if farAgent != nil {
            endConversation()
            farAgent = nil
            chosenChat = nil
        }
        let profile = agent.profile
        // A switch already under way would refuse this one, so the pick
        // is kept and goes once that switch ends, as a chip tapped on the
        // phone during a switch does (#1435). The last pick wins.
        if appState.isProfileSwitching {
            queueAgent(profile, appState: appState)
            return
        }
        queuedAgentObservation = nil
        queuedAgent = V2QueuedProfilePick()
        guard profile != appState.activeProfile else { return }
        switchAgent(to: profile, appState: appState)
    }

    private func queueAgent(_ profile: String, appState: AppState) {
        queuedAgent.tap(profile, dashboardID: appState.activeDashboardID)
        guard queuedAgentObservation == nil else { return }
        let generation = connectionGeneration
        queuedAgentObservation = appState.$isProfileSwitching
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isCurrent(generation), self.isConnected else { return }
                    self.queuedAgentObservation = nil
                    // Nothing to do when the switch landed where the pick
                    // asked.
                    guard let queued = self.queuedAgent.take(
                        landedOn: appState.activeProfile,
                        dashboardID: appState.activeDashboardID
                    ) else { return }
                    self.switchAgent(to: queued, appState: appState)
                }
            }
    }

    private func switchAgent(to profile: String, appState: AppState) {
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(generation), self.isConnected else { return }
            // A switch the phone started meanwhile would refuse this one:
            // it waits behind it instead.
            if appState.isProfileSwitching {
                self.queueAgent(profile, appState: appState)
                return
            }
            // A profile change replaces the voice gateway, so the
            // conversation ends first, as switching on the phone does.
            self.endConversation()
            await appState.switchProfile(to: profile)
            guard self.isCurrent(generation), self.isConnected else { return }
            // A switch that failed (and rolled back) shows Error rather
            // than a closed conversation with no explanation.
            guard appState.activeProfile == profile else {
                self.handleControllerState(.failed(""))
                return
            }
            // The picked chat belongs to the agent left behind.
            self.chosenChat = nil
            self.observeCurrentVoiceMode(appState)
        }
    }

    /// Another combined dashboard's agent: the phone switches there and to
    /// that profile, as its chip on Chats' strip does. A profile change
    /// replaces the voice gateway, so the conversation ends first, as an
    /// agent of this dashboard's does; with it ended, the car's idle voice
    /// screen holds no call for the switch to refuse over.
    private func switchAgent(to profile: String, on dashboardID: UUID, appState: AppState) {
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The picked chat belongs to the agent left behind.
            if await self.switchToAgent(profile, on: dashboardID, appState: appState, generation: generation) {
                self.chosenChat = nil
            }
        }
    }

    /// The switch to another dashboard's agent; true once the phone is on
    /// that dashboard and profile, Error shown when the switch failed.
    private func switchToAgent(_ profile: String, on dashboardID: UUID, appState: AppState, generation: UInt64) async -> Bool {
        guard isCurrent(generation), isConnected else { return false }
        endConversation()
        let switched = await appState.switchForCombinedProfile(in: dashboardID, profile: profile, endingTheCall: true)
        guard isCurrent(generation), isConnected else { return false }
        // Picked by the name its own list gives, as the strip's chip does.
        if switched, !appState.profilesMatch(appState.activeProfile, profile),
           let listed = appState.profiles.first(where: { appState.profilesMatch($0, profile) }) {
            await appState.switchProfile(to: listed)
            guard isCurrent(generation), isConnected else { return false }
        }
        guard switched, appState.activeDashboardID == dashboardID,
              appState.profilesMatch(appState.activeProfile, profile) else {
            handleControllerState(.failed(""))
            return false
        }
        observeCurrentVoiceMode(appState)
        return true
    }

    /// Runs a control's tap (Mute, End, Stop) reading the call's own
    /// dashboard, as the call itself does, while the car calls another
    /// dashboard's agent: its voice mode is that dashboard's.
    func onCallDashboard(_ body: () -> Void) {
        guard farAgent != nil else { return body() }
        (lastBoundAppState ?? appStateProvider()).onCallRuntime(body)
    }

    /// Runs a tap's start on the picked agent's dashboard: in place on
    /// another combined dashboard's runtime when the car calls one there
    /// (`onFarCallDashboard`, so the start reads that dashboard's voice
    /// mode, settings and connection, and the call holds that dashboard;
    /// one not kept now is signed in quietly first,
    /// `onFarCallDashboardReaching`), else as it is. One far start at a time, each after the one before.
    /// A dashboard that can no longer carry the call (let go, signed out,
    /// on screen now) falls back to the switch, then the tap goes on.
    /// `endCallsOff`: an End tapped while it waits calls it off, as it does
    /// a conversation start; a voice mode change goes ahead regardless.
    func onAgentDashboard(generation: UInt64, endCallsOff: Bool = true,
                          _ body: @escaping @MainActor () async -> Void) async {
        guard let far = farAgent, let dashboardID = far.dashboardID else {
            await body()
            return
        }
        let previous = farStartTail
        // End calls off a start still queued behind another; one asked
        // after End goes ahead.
        let request = voiceStartRequest
        let picks = agentPicks
        let start = Task { @MainActor [weak self] in
            await previous?.value
            // Asked again after each wait: an End or another agent while
            // the start waited (a quiet sign-in included) calls it off.
            let stillWanted = { [weak self] () -> Bool in
                guard let self else { return false }
                return self.isCurrent(generation) && self.isConnected && self.farAgent == far
                    && (!endCallsOff || self.voiceStartRequest == request)
            }
            guard let self, stillWanted() else { return }
            let appState = self.lastBoundAppState ?? self.appStateProvider()
            self.forgetStaleFarAgent(appState)
            // On screen now: the start goes on as one on screen.
            guard self.farAgent == far else {
                await body()
                return
            }
            // Still reachable and set to a live mode there (a change to
            // Classic on the phone meanwhile switches, as the pick would
            // have). One let go meanwhile signs in quietly first
            // (`onFarCallDashboardReaching`), as a Watch call does.
            if appState.canStartLiveCallOnFarDashboard(dashboardID, profile: far.profile, reaching: true),
               await appState.onFarCallDashboardReaching(dashboardID, profile: far.profile, {
                   guard stillWanted() else { return }
                   await body()
               }) != nil { return }
            guard stillWanted() else { return }
            self.farAgent = nil
            // Another agent picked while it switched: that pick is the one wanted.
            guard await self.switchToAgent(far.profile, on: dashboardID, appState: appState, generation: generation),
                  self.isCurrent(generation), self.agentPicks == picks,
                  !endCallsOff || self.voiceStartRequest == request else { return }
            await body()
        }
        farStartTail = start
        await start.value
    }

    // MARK: - Controls

    /// Listen button (Ready/Error states). Reuses the shared prepare/attach
    /// path — never forces Continuous Conversation on and never creates a
    /// parallel session decision.
    func startListeningTurn() {
        driverStartRequest &+= 1
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            await self?.onAgentDashboard(generation: generation) { [weak self] in
                await self?.performStartListeningTurn(generation: generation)
            }
        }
    }

    func performStartListeningTurn(generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        observeCurrentVoiceMode(appState)
        // A live call started here belongs to the chat the driver picked, as
        // the call the pick started did (#378).
        let thread = chosenChat?.thread
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic:
            break
        case .geminiLive:
            let gemini = appState.geminiLiveController
            switch CarPlayGeminiLiveListenAction.forPhase(gemini.phase) {
            case .start: await establishLiveVoice(.geminiLive, appState: appState, generation: generation, attachingTo: thread)
            case .interrupt: gemini.interruptSpeaking()
            case .nothing: break
            }
            return
        case .qwenLive:
            let qwen = appState.qwenLiveController
            switch CarPlayGeminiLiveListenAction.forPhase(qwen.phase) {
            case .start: await establishLiveVoice(.qwenLive, appState: appState, generation: generation, attachingTo: thread)
            case .interrupt: qwen.interruptSpeaking()
            case .nothing: break
            }
            return
        case .gptLive:
            let gpt = appState.gptLiveController
            switch CarPlayGPTLiveListenAction.forPhase(gpt.phase) {
            case .start: await establishLiveVoice(.gptLive, appState: appState, generation: generation, attachingTo: thread)
            case .nothing: break
            }
            return
        case .grokLive:
            let grok = appState.grokLiveController
            switch CarPlayGeminiLiveListenAction.forPhase(grok.phase) {
            case .start: await establishLiveVoice(.grokLive, appState: appState, generation: generation, attachingTo: thread)
            case .interrupt: grok.interruptSpeaking()
            case .nothing: break
            }
            return
        case .localLive:
            let local = appState.localLiveController
            switch CarPlayGeminiLiveListenAction.forPhase(local.phase) {
            case .start: await establishLiveVoice(.localLive, appState: appState, generation: generation, attachingTo: thread)
            case .interrupt: local.interruptSpeaking()
            case .nothing: break
            }
            return
        }
        let startRequest = voiceStartRequest
        let controller = appState.voiceConversationController
        var outcome = AppState.VoiceConversationPrepareOutcome.handled
        if controller.hasLiveVoiceSession {
            // Attach (re-arm the gateway if the runtime was suspended); a
            // failed attach settles the surface into the error state instead
            // of a silent no-op listen.
            guard appState.attachToLiveVoiceConversation() else {
                handleControllerState(.failed(""))
                return
            }
            // A microphone the driver paused stays paused through a new
            // listening window, so Listen reopens it, as the phone's
            // microphone button does.
            if controller.isMicrophonePaused {
                await controller.resumeMicrophone()
                // A mode switch during the resume leaves the car to the new
                // mode's controller; End tapped meanwhile already closed it.
                guard isCurrent(generation), isConnected, voiceStartRequest == startRequest,
                      CarPlayVoiceMode.current(in: appState) == .classic else { return }
                // A resume that failed or was refused leaves the microphone
                // paused, and listening would run with it closed, so the car
                // shows the error instead. Otherwise the reopened listening
                // window is shown again (the car may show an Error the
                // controller never had), or a controller that did not reach
                // listening starts a listening turn.
                guard !controller.isMicrophonePaused else {
                    handleControllerState(.failed(""))
                    return
                }
                if controller.state == .listening {
                    handleControllerState(.listening)
                    return
                }
            }
        } else {
            guard let prepared = await prepareWaitingForConnection(appState: appState, generation: generation) else { return }
            outcome = prepared
            guard voiceStartRequest == startRequest else {
                closeStartEndedMeanwhile(outcome)
                return
            }
        }
        await completeListenTurn(generation: generation, outcome: outcome)
    }

    /// New Chat button (classic mode, Ready/Error states): the current chat's
    /// conversation closes and listening starts in a new chat, the same
    /// fresh prepare a wake phrase uses. A live mode has no chat to continue,
    /// so the button falls back to Listen there.
    func startNewChat() {
        driverStartRequest &+= 1
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            await self?.onAgentDashboard(generation: generation) { [weak self] in
                await self?.performStartNewChat(generation: generation)
            }
        }
    }

    func performStartNewChat(generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        observeCurrentVoiceMode(appState)
        guard CarPlayVoiceMode.current(in: appState) == .classic else {
            await performStartListeningTurn(generation: generation)
            return
        }
        if appState.voiceConversationController.hasLiveVoiceSession {
            appState.closeVoiceConversation()
        }
        // A new chat is no longer the one picked from the list.
        chosenChat = nil
        let startRequest = voiceStartRequest
        guard let outcome = await prepareWaitingForConnection(
            appState: appState,
            generation: generation,
            startsFreshConversation: true
        ) else { return }
        guard voiceStartRequest == startRequest else {
            closeStartEndedMeanwhile(outcome)
            return
        }
        await completeListenTurn(generation: generation, outcome: outcome)
    }

    /// Mute/Unmute button. Toggles the same microphone mute the phone's
    /// controls use (the classic mode's microphone pause).
    func toggleMicrophone() {
        guard isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic:
            let controller = appState.voiceConversationController
            if controller.isMicrophonePaused {
                // A failed resume settles the controller into .failed, which
                // the state observation forwards to the car.
                let generation = connectionGeneration
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(generation), self.isConnected else { return }
                    await controller.resumeMicrophone()
                }
            } else {
                controller.pauseMicrophone()
            }
        case .geminiLive:
            let gemini = appState.geminiLiveController
            gemini.setMicrophoneMuted(!gemini.isMicrophoneMuted)
        case .qwenLive:
            let qwen = appState.qwenLiveController
            qwen.setMicrophoneMuted(!qwen.isMicrophoneMuted)
        case .gptLive:
            let gpt = appState.gptLiveController
            gpt.setMicrophoneMuted(!gpt.isMicrophoneMuted)
        case .grokLive:
            let grok = appState.grokLiveController
            grok.setMicrophoneMuted(!grok.isMicrophoneMuted)
        case .localLive:
            let local = appState.localLiveController
            local.setMicrophoneMuted(!local.isMicrophoneMuted)
        }
    }

    /// The state the car shows, or will show once the template is up.
    private var shownState: CarPlayVoiceState? {
        isTemplatePresented ? lastActivatedState : pendingPresentationState
    }

    /// Whether the current mode's conversation is open (or connecting), so
    /// it can take a notice.
    private func hasOpenConversation(in appState: AppState) -> Bool {
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic:
            return appState.voiceConversationController.hasLiveVoiceSession
        case .geminiLive:
            return Self.canTakeNotice(appState.geminiLiveController.phase)
        case .qwenLive:
            return Self.canTakeNotice(appState.qwenLiveController.phase)
        case .gptLive:
            switch appState.gptLiveController.phase {
            case .connecting, .reconnecting, .listening, .speaking, .paused: return true
            case .idle, .failed, .ending: return false
            }
        case .grokLive:
            return Self.canTakeNotice(appState.grokLiveController.phase)
        case .localLive:
            return Self.canTakeNotice(appState.localLiveController.phase)
        }
    }

    /// A call that is ending never speaks a notice, so it is not open.
    private static func canTakeNotice(_ phase: GeminiLiveConversationController.Phase) -> Bool {
        switch phase {
        case .connecting, .reconnecting, .listening, .speaking, .paused: return true
        case .idle, .failed, .ending: return false
        }
    }

    /// End button. Converges on the authoritative Close teardown — no
    /// parallel CarPlay teardown exists.
    func endConversation() {
        // A tap delivered across a disconnect never closes a conversation
        // the phone kept.
        guard isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        // A call to another combined dashboard's agent is closed in its
        // own mode there, whichever path ends it (End, a pick, a switch).
        onCallDashboard {
            switch CarPlayVoiceMode.current(in: appState) {
            case .classic: appState.closeVoiceConversation()
            case .geminiLive: appState.closeGeminiLiveConversation()
            case .qwenLive: appState.closeQwenLiveConversation()
            case .gptLive: appState.closeGPTLiveConversation()
            case .grokLive: appState.closeGrokLiveConversation()
            case .localLive: appState.closeLocalLiveConversation()
            }
        }
    }

    /// The End button. The conversation closes, and so does any start still
    /// waiting for Hermes or for its chat to open: before, a live call
    /// waiting to connect could not be ended from the car (#378). The voice
    /// screen then goes away for the home's tabs, on Chats with "Choose a
    /// chat first" on so the driver can go on in another chat. The picked
    /// chat is kept on purpose: Listen after End continues in it, as the
    /// driver picked it.
    func endTapped() {
        guard isConnected else { return }
        voiceStartRequest &+= 1
        driverStartRequestAtLastEnd = driverStartRequest
        connectionWaitTask?.cancel()
        connectionWaitTask = nil
        endConversation()
        // A start that was only waiting leaves no controller state behind
        // to bring the car back to Ready.
        forward(.ready)
        // The voice screen goes away for the home, on Chats when the driver
        // picks a chat first, so they can go on in another one.
        showHome(tab: preferencesProvider().choosesChatFirst ? .chats : nil)
    }

    /// A classic start whose prepare finished after End was tapped: a
    /// conversation it opened is closed again rather than left open, unless
    /// a driver start (Listen, a picked chat, New Chat) came after the
    /// latest End: there is one classic conversation, and it is that
    /// start's now. A driver start that a later End ended protects nothing.
    private func closeStartEndedMeanwhile(_ outcome: AppState.VoiceConversationPrepareOutcome) {
        guard isConnected, outcome == .handled,
              driverStartRequest == driverStartRequestAtLastEnd else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        guard CarPlayVoiceMode.current(in: appState) == .classic else { return }
        appState.closeVoiceConversation()
    }

    // MARK: - Voice establishment

    /// What CarPlay opening does. A conversation already running on the
    /// phone is shown as before; otherwise, with "Choose a chat first" on,
    /// the driver picks the chat Voice opens in (#361) instead of Voice
    /// starting straight away.
    func establishOnConnect(generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        if preferencesProvider().choosesChatFirst, !Self.hasRunningConversation(in: appState) {
            showChatPicker()
            return
        }
        await establishVoice(generation: generation)
    }

    /// Whether the profile's Voice mode has a conversation going, which
    /// CarPlay shows rather than asking for a chat.
    static func hasRunningConversation(in appState: AppState) -> Bool {
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic: return appState.voiceConversationController.hasLiveVoiceSession
        case .geminiLive: return appState.geminiLiveController.isActive
        case .qwenLive: return appState.qwenLiveController.isActive
        case .gptLive: return appState.gptLiveController.isActive
        case .grokLive: return appState.grokLiveController.isActive
        case .localLive: return appState.isLocalLiveActive
        }
    }

    /// Connect-time Voice establishment. A live conversation is attached
    /// display-only (no restart, no new session, no listen start — the phone
    /// may be mid-turn); otherwise the shared prepare path runs and, on
    /// success, listening starts: the CarPlay launcher tap is the listen
    /// intent, and Continuous Conversation governs only turn-to-turn
    /// continuation.
    func establishVoice(generation: UInt64) async {
        guard isCurrent(generation), isConnected else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        observeCurrentVoiceMode(appState)
        switch CarPlayVoiceMode.current(in: appState) {
        case .classic:
            break
        case .geminiLive:
            // A conversation already running (started on the phone) is
            // just shown; otherwise the CarPlay launch starts one.
            let gemini = appState.geminiLiveController
            guard !gemini.isActive else {
                // Unmuted for the driver as with GPT-Live.
                gemini.setMicrophoneMuted(false)
                return
            }
            await establishLiveVoice(.geminiLive, appState: appState, generation: generation)
            return
        case .qwenLive:
            // A conversation already running (started on the phone) is
            // just shown; otherwise the CarPlay launch starts one.
            let qwen = appState.qwenLiveController
            guard !qwen.isActive else {
                // Unmuted for the driver as with GPT-Live.
                qwen.setMicrophoneMuted(false)
                return
            }
            await establishLiveVoice(.qwenLive, appState: appState, generation: generation)
            return
        case .gptLive:
            let gpt = appState.gptLiveController
            guard !gpt.isActive else {
                // A call running on the phone is shown, not restarted. A
                // call muted on the phone is opened up for the driver, who
                // just got in and expects to be heard.
                gpt.setMicrophoneMuted(false)
                return
            }
            await establishLiveVoice(.gptLive, appState: appState, generation: generation)
            return
        case .grokLive:
            let grok = appState.grokLiveController
            guard !grok.isActive else {
                // Shown, not restarted, and unmuted for the driver as with GPT-Live.
                grok.setMicrophoneMuted(false)
                return
            }
            await establishLiveVoice(.grokLive, appState: appState, generation: generation)
            return
        case .localLive:
            let local = appState.localLiveController
            guard !local.isActive else {
                // Shown, not restarted, and unmuted for the driver as with GPT-Live.
                local.setMicrophoneMuted(false)
                return
            }
            await establishLiveVoice(.localLive, appState: appState, generation: generation)
            return
        }
        let controller = appState.voiceConversationController
        if controller.hasLiveVoiceSession {
            guard appState.attachToLiveVoiceConversation() else {
                handleControllerState(.failed(""))
                return
            }
            return
        }
        let startRequest = voiceStartRequest
        guard let outcome = await prepareWaitingForConnection(appState: appState, generation: generation) else { return }
        guard voiceStartRequest == startRequest else {
            closeStartEndedMeanwhile(outcome)
            return
        }
        await completeVoiceEstablishment(generation: generation, outcome: outcome)
    }

    /// Starts a live mode (Gemini, Qwen, GPT-Live, Grok or Local Live) for this CarPlay surface
    /// once Hermes is connected (both start through the host), waiting the
    /// same bounded time as the classic prepare path.
    func establishLiveVoice(
        _ mode: CarPlayLiveVoiceMode,
        appState: AppState,
        generation: UInt64,
        attachingTo thread: VoiceThreadTarget? = nil
    ) async {
        let startRequest = voiceStartRequest
        guard await waitForHermes(appState: appState, generation: generation) else { return }
        // The setting may have changed while Hermes was being reached; the
        // controls start whichever mode is current on the next tap. End
        // tapped meanwhile starts nothing.
        guard isCurrent(generation), isConnected, voiceStartRequest == startRequest,
              CarPlayVoiceMode.current(in: appState) == mode.voiceMode else { return }
        appState.keepVoiceFromHermesCallCleanup()
        if let liveCallStartGate { await liveCallStartGate() }
        // A long chat's call runs its requests in a side chat (notifier issue 1247).
        let attached = await appState.liveCallAttachment(from: thread, source: .composer)
        // The start attaches it before its first wait, or never (a start
        // that ends early, or a call already running): no later call takes it.
        defer { appState.voiceBackgroundJobSupervisor.pendingSideChat = nil }
        // The mode may have changed while the chat's length was read.
        guard isCurrent(generation), isConnected, voiceStartRequest == startRequest,
              CarPlayVoiceMode.current(in: appState) == mode.voiceMode else { return }
        switch mode {
        case .geminiLive:
            await appState.startGeminiLiveForCarPlay(attachingTo: attached)
            // The surface went away while connecting: nothing presents it now.
            if !isCurrent(generation) || !isConnected {
                appState.releaseCarPlayGeminiLive()
            }
        case .qwenLive:
            await appState.startQwenLiveForCarPlay(attachingTo: attached)
            // The surface went away while connecting: nothing presents it now.
            if !isCurrent(generation) || !isConnected {
                appState.releaseCarPlayQwenLive()
            }
        case .gptLive:
            await appState.startGPTLiveForCarPlay(attachingTo: attached)
            if !isCurrent(generation) || !isConnected {
                appState.releaseCarPlayGPTLive()
            }
        case .grokLive:
            await appState.startGrokLiveForCarPlay(attachingTo: attached)
            if !isCurrent(generation) || !isConnected {
                appState.releaseCarPlayGrokLive()
            }
        case .localLive:
            await appState.startLocalLiveForCarPlay(attachingTo: attached)
            if !isCurrent(generation) || !isConnected {
                appState.releaseCarPlayLocalLive()
            }
        }
        // A start that never began (Hermes dropped just before it) leaves
        // the car on the Thinking shown while it waited.
        if isCurrent(generation), isConnected, voiceStartRequest == startRequest,
           CarPlayVoiceMode.current(in: appState) == mode.voiceMode,
           Self.liveCallIsIdle(mode, in: appState) {
            forward(appState.isConnected ? .ready : .error)
        }
        // End tapped while the call was starting: the call it closed may
        // not have been running yet, so close whatever started after it,
        // unless a driver start (Listen, a picked chat) came after the
        // latest End: that start owns the call now. A driver start that a
        // later End ended protects nothing, as with classic Voice.
        if isCurrent(generation), isConnected, voiceStartRequest != startRequest,
           driverStartRequest == driverStartRequestAtLastEnd {
            endConversation()
            forward(.ready)
        }
    }

    /// The live mode's call is neither running nor failed: nothing started.
    private static func liveCallIsIdle(_ mode: CarPlayLiveVoiceMode, in appState: AppState) -> Bool {
        switch mode {
        case .geminiLive: return appState.geminiLiveController.phase == .idle
        case .qwenLive: return appState.qwenLiveController.phase == .idle
        case .gptLive: return appState.gptLiveController.phase == .idle
        case .grokLive: return appState.grokLiveController.phase == .idle
        case .localLive: return appState.localLiveController.phase == .idle
        }
    }

    /// Runs the shared prepare path; when it defers because Hermes is not
    /// connected yet, waits (bounded) for the connection and prepares once
    /// more. A connection that never arrives keeps `.deferred`, which the
    /// callers settle into the error state. A wait cancelled by End, a
    /// disconnect, a newer start or a switch to a live mode returns nil
    /// without settling a terminal
    /// state (the car may still show the Thinking state set before the
    /// wait): whatever cancelled the wait owns the car's next state.
    func prepareWaitingForConnection(
        appState: AppState,
        generation: UInt64,
        startsFreshConversation: Bool = false
    ) async -> AppState.VoiceConversationPrepareOutcome? {
        // This prepares classic Voice. A switch to a live mode meanwhile
        // leaves the car to that mode, started on the next tap as in
        // establishLiveVoice: the old start must not stop the new mode's
        // call, or carry on into a classic listening turn.
        func stillClassic() -> Bool { CarPlayVoiceMode.current(in: appState) == .classic }
        // A prepare that armed classic Voice before the switch landed
        // closes what it armed, as an End meanwhile does; one that only
        // attached to a conversation already open leaves it. Unlike
        // closeStartEndedMeanwhile it needs no driver-start check: it runs
        // only once the mode left classic, so no newer classic start can
        // own the conversation it closes.
        func standDown(_ outcome: AppState.VoiceConversationPrepareOutcome, hadConversation: Bool) -> AppState.VoiceConversationPrepareOutcome? {
            if outcome == .handled, !hadConversation { appState.closeVoiceConversation() }
            return nil
        }
        guard stillClassic() else { return nil }
        appState.keepVoiceFromHermesCallCleanup()
        let hadConversation = appState.voiceConversationController.hasLiveVoiceSession
        let outcome = await appState.prepareVoiceConversation(
            profile: nil,
            startsFreshConversation: startsFreshConversation
        )
        guard stillClassic() else { return standDown(outcome, hadConversation: hadConversation) }
        guard outcome == .deferred else { return outcome }
        carPlayLogger.notice("voice prepare deferred: waiting for Hermes to connect")
        // A lost transport is re-established by the CarPlay surface itself
        // while the phone is locked; make sure a cycle is armed.
        appState.recoverTransportForCarPlayIfNeeded()
        // Show that Hermes is being reached instead of sitting on Ready.
        handleControllerState(.thinking)
        guard let connected = await awaitConnectionCancellably(appState) else { return nil }
        guard connected, isCurrent(generation), isConnected else {
            return .deferred
        }
        guard stillClassic() else { return nil }
        let hadConversationAfterWait = appState.voiceConversationController.hasLiveVoiceSession
        let prepared = await appState.prepareVoiceConversation(
            profile: nil,
            startsFreshConversation: startsFreshConversation
        )
        return stillClassic() ? prepared : standDown(prepared, hadConversation: hadConversationAfterWait)
    }

    /// Waits (bounded) for Hermes when it isn't connected, showing Thinking
    /// meanwhile. False when it never connected: the car then shows Error,
    /// unless the car went away, End was tapped, or a newer start took the
    /// wait over.
    private func waitForHermes(appState: AppState, generation: UInt64) async -> Bool {
        guard !appState.isConnected else { return true }
        if Self.isSignedOut(in: appState) {
            forward(.error)
            return false
        }
        let startRequest = voiceStartRequest
        appState.recoverTransportForCarPlayIfNeeded()
        forward(.processing)
        guard let connected = await awaitConnectionCancellably(appState) else { return false }
        guard connected else {
            if isCurrent(generation), isConnected, voiceStartRequest == startRequest { forward(.error) }
            return false
        }
        return true
    }

    /// The connection wait, held where the next connect, disconnect, End
    /// tap or newer wait can cancel it. nil when one did.
    private func awaitConnectionCancellably(_ appState: AppState) async -> Bool? {
        let waiter = connectionWaiter
        let timeout = connectionWaitTimeout
        connectionWaitTask?.cancel()
        let waitTask = Task { @MainActor () -> Bool in
            if let waiter { return await waiter(appState) }
            return await Self.awaitConnection(of: appState, timeout: timeout)
        }
        connectionWaitTask = waitTask
        let connected = await waitTask.value
        // Clear the slot only if it still holds THIS wait: an overlapping
        // prepare on the same generation (connect-time establishment plus a
        // Listen tap) may have replaced it, and that newer wait must stay
        // cancellable by the next connect or disconnect.
        if connectionWaitTask == waitTask { connectionWaitTask = nil }
        if waitTask.isCancelled { return nil }
        return connected
    }

    /// Resolves true as soon as `appState.isConnected` is true, or false once
    /// `timeout` elapses first. Whenever the app is neither connected nor
    /// connecting during the wait (an in-flight restore failed), it hands off
    /// to CarPlay's own backoff recovery instead of leaving nothing armed for
    /// the rest of the wait.
    static func awaitConnection(of appState: AppState, timeout: Duration) async -> Bool {
        if appState.isConnected { return true }
        if isSignedOut(in: appState) { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                let stream = AsyncStream<Void> { continuation in
                    let cancellable = Publishers.CombineLatest4(
                        appState.isConnectedValues,
                        appState.isConnectingValues,
                        appState.$showLogin,
                        appState.$isRestoringSavedCredentials
                    )
                    .sink { _ in
                        continuation.yield(())
                    }
                    continuation.onTermination = { _ in
                        cancellable.cancel()
                    }
                }
                for await _ in stream {
                    if appState.isConnected { return true }
                    if isSignedOut(in: appState) { return false }
                    // Neither connected nor connecting — including on the
                    // first emission, so a restore that failed before this
                    // watcher subscribed is not missed. The recovery guard
                    // and planReconnect never double-arm an armed cycle.
                    if !appState.isConnecting, !appState.isRestoringSavedCredentials {
                        appState.recoverTransportForCarPlayIfNeeded()
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let connected = await group.next() ?? false
            group.cancelAll()
            return connected
        }
    }

    /// Post-prepare continuation of connect-time establishment, split out so
    /// the stale-completion fence is deterministically testable without
    /// racing a real in-flight prepare.
    func completeVoiceEstablishment(
        generation: UInt64,
        outcome: AppState.VoiceConversationPrepareOutcome
    ) async {
        guard fence(generation) else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        let controller = appState.voiceConversationController
        guard outcome == .handled, controller.hasLiveVoiceSession else {
            handleControllerState(.failed(""))
            return
        }
        await controller.startListening()
    }

    /// Post-prepare continuation of the Listen button, split out for the same
    /// deterministic fence coverage.
    func completeListenTurn(
        generation: UInt64,
        outcome: AppState.VoiceConversationPrepareOutcome
    ) async {
        guard fence(generation) else { return }
        let appState = lastBoundAppState ?? appStateProvider()
        let controller = appState.voiceConversationController
        guard outcome == .handled, controller.hasLiveVoiceSession else {
            handleControllerState(.failed(""))
            return
        }
        await controller.startListening()
    }

    /// The stale-completion fence. A prepare that was in flight across a
    /// disconnect may have armed a live conversation (session acquisition +
    /// gateway + beginVoiceTurn) AFTER the surface disappeared; apply the
    /// no-surface release contract so a stale completion can never orphan a
    /// live session with nothing presenting it.
    private func fence(_ generation: UInt64) -> Bool {
        guard isCurrent(generation), isConnected else {
            let appState = lastBoundAppState ?? appStateProvider()
            if !appState.hasActiveVoiceSurface {
                appState.handleCarPlayVoiceSurfaceRemoved()
            }
            return false
        }
        return true
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        connectionGeneration == generation
    }
}

/// Resumes a continuation with the first of several answers.
@MainActor
private final class FirstAnswer<Value> {
    var continuation: CheckedContinuation<Value, Never>?
    var timer: Task<Void, Never>?

    func answer(_ value: Value) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(returning: value)
    }
}

/// The id of the Voice Job a shortcut started, set when the supervisor
/// creates it.
@MainActor
private final class CreatedJobBox {
    var id: UUID?
}

