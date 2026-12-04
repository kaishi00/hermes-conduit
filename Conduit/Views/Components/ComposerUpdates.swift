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
    let placeholder: String
    let shortPlaceholder: String
    let notice: String?
    let errorMessage: String?
    let isConnected: Bool
    let hasConnection: Bool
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
    let dictationRequest: ComposerDictationRequest?
    let restoreRequests: [ComposerRestoreRequest]
    let isVoiceInUse: Bool
    let showsVoiceButton: Bool
    let phoneVoiceUnavailableReason: String?
    let activeVoiceCallSessionID: String?
    let canResumeVoiceCall: Bool
    let isPreparingVoiceResume: Bool
    let chatVoiceButtonOverride: String?
    /// The ring's plan-limits dot and its line (issue 3847).
    let planAlert: PlanAlertShown?

    @MainActor
    init(_ appState: AppState) {
        activeProfile = appState.activeProfile
        activeSessionId = appState.activeSessionId
        activeDashboardID = appState.activeDashboardID
        draftKeyOnScreen = appState.composerDraftKeyOnScreen
        scrollSessionIdentity = appState.activeChatScrollSessionIdentity
        turnState = appState.turnState
        isBusy = appState.isBusy
        isEnabled = appState.composerIsEnabled
        waitsForChat = appState.composerWaitsForChat
        takesText = appState.composerTakesText
        actions = [(false, false), (true, false), (false, true), (true, true)].map {
            appState.composerAction(hasText: $0.0, hasAttachments: $0.1)
        }
        placeholder = appState.composerPlaceholder
        shortPlaceholder = appState.composerShortPlaceholder
        notice = appState.composerNotice
        errorMessage = appState.errorMessage
        isConnected = appState.chatIsConnected
        hasConnection = appState.connection != nil
        lastConnectionFailure = appState.lastConnectionFailure
        showsConnectionRepair = appState.showsConnectionRepair
        isCompressing = appState.isCompressingActiveSession
        isCheckingSend = appState.composerSendIsChecking
        chatTakeover = appState.chatTakeover
        activeChatTakeover = appState.activeChatTakeover
        hasRoomSurface = appState.activeRoomSurface != nil
        botChatComing = appState.botChatComingOverAnother != nil
        runtime = appState.chatRuntimeState
        isWritingReasoningEffort = appState.isWritingReasoningEffort
        activeAgents = appState.activeAgents
        showModelPicker = appState.showModelPicker
        showContextSheet = appState.showContextSheet
        showAgentsSheet = appState.showAgentsSheet
        colorScheme = appState.themePreference
        slashCommands = appState.slashCommands
        mentionCandidates = appState.composerMentionCandidates
        pendingScreenshot = appState.pendingScreenshot(forSession: appState.activeSessionId)
        canMoveScreenshotToNewChat = appState.canMoveComposerScreenshotToNewChat
        prefillToken = appState.composerPrefillToken
        prefillText = appState.composerPrefillText
        prefillDraftKey = appState.composerPrefillDraftKey
        quoteRequest = appState.composerQuoteRequest
        dropRequest = appState.composerDropRequest
        predictiveRequest = appState.predictiveComposerRequest
        focusRequest = appState.composerFocusRequest
        dictationRequest = appState.composerDictationRequest
        restoreRequests = appState.composerRestoreRequests
        isVoiceInUse = appState.isVoiceInUse
        showsVoiceButton = appState.showsComposerVoiceButton
        phoneVoiceUnavailableReason = appState.phoneVoiceUnavailableReason
        activeVoiceCallSessionID = appState.activeVoiceCallSessionID
        canResumeVoiceCall = appState.canResumeVoiceCall
        isPreparingVoiceResume = appState.isPreparingVoiceResume
        chatVoiceButtonOverride = appState.chatVoiceButtonOverride
        planAlert = appState.planAlertOnScreen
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
    /// What the composer shows now. Its effects (`onChange`, `task(id:)`)
    /// key on these too, so a value they wait on can't be left out.
    private(set) var inputs: ComposerInputs
    private var checkPending = false
    private var subscription: AnyCancellable?
    /// Observation watches what the last watched read read. It calls once,
    /// so each call is followed by a watched read.
    private var isWatching = false
    /// The watch that counts: a watch set again before the last one called
    /// replaces it, and the replaced one's call is dropped.
    private var watchGeneration = 0

    init(_ appState: AppState) {
        self.appState = appState
        inputs = ComposerInputs(appState)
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
        inputs = watchedInputs()
    }

    /// The inputs, read so that the first change to any observed property
    /// they read (the chat's) schedules a check.
    private func watchedInputs() -> ComposerInputs {
        isWatching = true
        watchGeneration &+= 1
        let generation = watchGeneration
        return withObservationTracking {
            ComposerInputs(appState)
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
        var next = wasWatching ? ComposerInputs(appState) : watchedInputs()
        guard next != inputs else { return }
        // What it shows changed, and with it maybe what it reads: a new
        // watch replaces the standing one.
        if wasWatching { next = watchedInputs() }
        objectWillChange.send()
        inputs = next
    }
}
