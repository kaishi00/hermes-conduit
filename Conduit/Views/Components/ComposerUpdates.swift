import Combine
import Foundation
import Observation

/// Everything ComposerBar's body reads from AppState. The composer redraws
/// when one of these changes, not on every AppState publish: rebuilding it
/// was half of each publish's cost in an open chat.
///
/// A value the body newly reads from AppState must be added here, or the
/// composer shows it only when something else here changes.
struct ComposerInputs: Equatable {
    let activeProfile: String
    let activeSessionId: String?
    let activeDashboardID: UUID?
    let draftKeyOnScreen: ComposerDraftKey
    let scrollSessionIdentity: ChatScrollSessionIdentity
    let turnState: TurnState
    let isBusy: Bool
    let isEnabled: Bool
    let waitsForChat: Bool
    let takesText: Bool
    /// `composerAction(hasText:hasAttachments:)` for each draft shape.
    let actions: [ComposerAction]
    let filesInterrupt: Bool
    let placeholder: String
    let shortPlaceholder: String
    let notice: String?
    let errorMessage: String?
    let isConnected: Bool
    let hasConnection: Bool
    /// The notice says No network connection while the phone has no path.
    let networkPathUsable: Bool
    let lastConnectionFailure: ConnectionFailure?
    let showsConnectionRepair: Bool
    let isCompressing: Bool
    let isCheckingSend: Bool
    let chatTakeover: ChatTakeoverState?
    let activeChatTakeover: ChatTakeoverState?
    let hasRoomSurface: Bool
    /// A Bot Chat on its way covers the chat: Return doesn't send from it.
    let botChatComing: Bool
    let runtime: RuntimeState
    let composerModel: String
    let isWritingReasoningEffort: Bool
    let activeAgents: Int
    let showModelPicker: Bool
    let showContextSheet: Bool
    let showAgentsSheet: Bool
    let colorScheme: ThemePreference
    let slashCommands: [SlashCommand]
    let mentionCandidates: [MentionAutocomplete.Candidate]
    let pendingScreenshot: Attachment?
    let canMoveScreenshotToNewChat: Bool
    let prefillToken: UUID
    let prefillText: String
    let prefillDraftKey: ComposerDraftKey?
    let quoteRequest: ComposerQuoteRequest?
    let dropRequest: AttachmentDropRequest?
    let predictiveRequest: PredictiveComposerRequest?
    let focusRequest: ComposerFocusRequest?
    let restoreRequests: [ComposerRestoreRequest]
    let isVoiceInUse: Bool
    let showsVoiceButton: Bool
    let phoneVoiceUnavailableReason: String?
    let activeVoiceCallSessionID: String?
    let canResumeVoiceCall: Bool
    let isPreparingVoiceResume: Bool
    /// The chat on screen's bot's or profile's, not the profile in use's.
    let chatVoiceButtonOverride: String?
    /// The ring's plan-limits dot and its line (issue 3847).
    let planAlert: PlanAlertShown?
    /// The reasoning menu's levels: the ones the chat's model takes.
    let reasoningLevels: [ReasoningEffortLevel]

    /// `chat` is the chat it writes to (ComposerChat.swift); the rest is
    /// the app's.
    @MainActor
    init(_ appState: AppState, chat: any ComposerChat) {
        activeProfile = chat.activeProfile
        activeSessionId = chat.activeSessionId
        activeDashboardID = chat.activeDashboardID
        draftKeyOnScreen = chat.composerDraftKeyOnScreen
        scrollSessionIdentity = chat.activeChatScrollSessionIdentity
        turnState = chat.turnState
        isBusy = chat.isBusy
        isEnabled = chat.composerIsEnabled
        waitsForChat = chat.composerWaitsForChat
        takesText = chat.composerTakesText
        actions = [(false, false), (true, false), (false, true), (true, true)].map {
            chat.composerAction(hasText: $0.0, hasAttachments: $0.1)
        }
        filesInterrupt = chat.composerFilesInterrupt
        placeholder = chat.composerPlaceholder
        shortPlaceholder = chat.composerShortPlaceholder
        notice = chat.composerNotice
        errorMessage = appState.errorMessage
        isConnected = chat.chatIsConnected
        hasConnection = appState.connection != nil
        networkPathUsable = appState.networkPathUsable
        lastConnectionFailure = appState.lastConnectionFailure
        showsConnectionRepair = appState.showsConnectionRepair
        isCompressing = chat.isCompressingActiveSession
        isCheckingSend = chat.composerSendIsChecking
        chatTakeover = appState.chatTakeover
        activeChatTakeover = appState.activeChatTakeover
        hasRoomSurface = appState.activeRoomSurface != nil
        botChatComing = appState.botChatComingOverAnother != nil
        runtime = chat.chatRuntimeState
        composerModel = chat === appState
            ? appState.composerModelChoice?.model ?? chat.chatRuntimeState.model : chat.chatRuntimeState.model
        isWritingReasoningEffort = appState.isWritingReasoningEffort
        activeAgents = appState.activeAgents
        showModelPicker = appState.showModelPicker
        showContextSheet = appState.showContextSheet
        showAgentsSheet = appState.showAgentsSheet
        colorScheme = appState.themePreference
        slashCommands = chat.slashCommands
        mentionCandidates = chat.composerMentionCandidates
        pendingScreenshot = appState.pendingScreenshot(forSession: chat.activeSessionId)
        canMoveScreenshotToNewChat = appState.canMoveComposerScreenshotToNewChat
        prefillToken = chat.composerPrefillToken
        prefillText = chat.composerPrefillText
        prefillDraftKey = chat.composerPrefillDraftKey
        quoteRequest = chat.composerQuoteRequest
        dropRequest = chat.composerDropRequest
        predictiveRequest = chat.predictiveComposerRequest
        focusRequest = chat.composerFocusRequest
        restoreRequests = chat.composerRestoreRequests
        isVoiceInUse = appState.isVoiceInUse
        showsVoiceButton = appState.showsComposerVoiceButton
        phoneVoiceUnavailableReason = appState.phoneVoiceUnavailableReason
        activeVoiceCallSessionID = appState.activeVoiceCallSessionID
        canResumeVoiceCall = appState.canResumeVoiceCall
        isPreparingVoiceResume = appState.isPreparingVoiceResume
        chatVoiceButtonOverride = appState.openChatVoiceButtonOverride
        planAlert = chat.planAlertOnScreen
        reasoningLevels = chat.reasoningLevelsOnScreen
    }
}

/// ComposerBar observes this instead of AppState. A change to AppState's
/// own state comes through its publisher (the bot on screen's and the
/// chat's turn edges included), and one to the rest of the chat on
/// screen, which is observed on its own (issue 828), through
/// Observation. Either comes before the change lands, so the check waits for the main queue's next turn (still before
/// the frame draws), once for any number of changes.
@MainActor
final class ComposerUpdates: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    /// Held strongly: AppState never holds this, and the sink below holds
    /// it weakly.
    let appState: AppState
    /// The chat it writes to: AppState for the chat on screen.
    let chat: any ComposerChat
    /// What the composer shows now. Its effects (`onChange`, `task(id:)`)
    /// key on these too, so a value they wait on can't be left out.
    private(set) var inputs: ComposerInputs
    private var checkPending = false
    private var subscription: AnyCancellable?
    /// The chat's own changes, where it has some (`ComposerChat.composerChanges`).
    private var chatSubscription: AnyCancellable?
    /// Observation watches what the last watched read read. It calls once,
    /// so each call is followed by a watched read.
    private var isWatching = false
    /// The watch that counts: a watch set again before the last one called
    /// replaces it, and the replaced one's call is dropped.
    private var watchGeneration = 0

    init(_ appState: AppState, chat: (any ComposerChat)? = nil) {
        self.appState = appState
        self.chat = chat ?? appState
        inputs = ComposerInputs(appState, chat: self.chat)
        // AppState publishes on the main thread; a send from anywhere else
        // hops there first rather than touching this object off it.
        subscription = appState.objectWillChange.sink { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.scheduleCheck() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.scheduleCheck() }
                }
            }
        }
        chatSubscription = self.chat.composerChanges?.sink { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.scheduleCheck() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.scheduleCheck() }
                }
            }
        }
        inputs = watchedInputs()
    }

    /// The inputs, read so that the first change to any observed property
    /// they read (the chat's) schedules a check.
    private func watchedInputs() -> ComposerInputs {
        isWatching = true
        watchGeneration &+= 1
        let generation = watchGeneration
        return withObservationTracking {
            ComposerInputs(appState, chat: chat)
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.watchedChange(generation) }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.watchedChange(generation) }
                }
            }
        }
    }

    private func watchedChange(_ generation: Int) {
        guard generation == watchGeneration else { return }
        isWatching = false
        scheduleCheck()
    }

    private func scheduleCheck() {
        guard !checkPending else { return }
        checkPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func check() {
        checkPending = false
        // A watch already set still stands: an unchanged read needs no
        // other.
        let wasWatching = isWatching
        var next = wasWatching ? ComposerInputs(appState, chat: chat) : watchedInputs()
        guard next != inputs else { return }
        // What it shows changed, and with it maybe what it reads: a new
        // watch replaces the standing one.
        if wasWatching { next = watchedInputs() }
        objectWillChange.send()
        inputs = next
    }
}
