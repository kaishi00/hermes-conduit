import Combine
import Foundation

/// The chat a composer writes to: what ComposerBar reads of it and asks
/// of it, apart from what is the app's (voice, sheets, the connection's
/// repair, the theme). The chat on screen is AppState itself, so its
/// composer behaves as before; a chat that isn't on screen (the beside
/// pane, a workstream in the Work panel, a chat window) brings its own
/// (Eric 2026-12-05, the pane's full composer, stage 2). Names are
/// AppState's: for another chat, "active" and "on screen" mean that chat.
@MainActor
protocol ComposerChat: AnyObject, Sendable {
    /// Changes to the chat that neither AppState's publish nor Observation
    /// brings (a kept chat's turn edges); nil for the chat on screen.
    var composerChanges: AnyPublisher<Void, Never>? { get }

    // Which chat, and its draft.
    var activeProfile: String { get }
    var activeSessionId: String? { get }
    var activeDashboardID: UUID? { get }
    var activeChatScrollSessionIdentity: ChatScrollSessionIdentity { get }
    var displayedChatTitle: String { get }
    var composerDraftKeyOnScreen: ComposerDraftKey { get }
    var durableComposerDraftKeyOnScreen: ComposerDraftKey { get }
    func composerDraftKeysAreSameChat(_ lhs: ComposerDraftKey, _ rhs: ComposerDraftKey) -> Bool
    func composerDraftOwner(for key: ComposerDraftKey) -> String?
    func composerDraftKey(_ key: ComposerDraftKey, isNotChatOf owner: String) -> Bool

    // Its turn and whether the field takes a message.
    var turnState: TurnState { get }
    var isBusy: Bool { get }
    var chatIsConnected: Bool { get }
    var chatRuntimeState: RuntimeState { get }
    var isCompressingActiveSession: Bool { get }
    var composerIsEnabled: Bool { get }
    var composerWaitsForChat: Bool { get }
    var composerWaitsForResync: Bool { get }
    var composerTakesText: Bool { get }
    var composerSendIsChecking: Bool { get }
    /// Its Hermes lets a message with files stop the reply, not only wait.
    var composerFilesInterrupt: Bool { get }
    func composerAction(hasText: Bool, hasAttachments: Bool) -> ComposerAction
    var composerPlaceholder: String { get }
    var composerShortPlaceholder: String { get }
    var composerNotice: String? { get }
    var composerNoticeSystemImage: String { get }
    func dismissComposerNotice()

    // Sending and stopping.
    func composerSubmissionContext() -> ComposerSubmissionContext
    func composerSubmissionStoppedQuietly(_ context: ComposerSubmissionContext) -> Bool
    func submitComposer(
        text: String,
        attachments: [Attachment],
        context: ComposerSubmissionContext?,
        onBusy: (() -> Void)?,
        busyMode: BusyInputMode?,
        runsSlashCommands: Bool,
        voiceTurn: Bool,
        turnSurface: TurnSurface?
    ) async -> Bool
    @discardableResult
    func sendWhenConnected(_ text: String, replyReference: ComposerReplyReference?) -> Bool
    @discardableResult
    func cancelCurrent(stopsWorkstream: Bool) async -> Bool
    /// A send that didn't go: its words go back to its chat's draft.
    func returnFailedComposerSubmission(
        _ draft: ComposerDraft,
        key: ComposerDraftKey,
        dashboardID: UUID,
        title: String,
        stoppedQuietly: Bool
    )

    // What the field suggests and shows.
    var slashCommands: [SlashCommand] { get }
    var slashSubcommands: [String: [String]] { get }
    var composerMentionCandidates: [MentionAutocomplete.Candidate] { get }
    var planAlertOnScreen: PlanAlertShown? { get }
    /// The reasoning levels its model takes.
    var reasoningLevelsOnScreen: [ReasoningEffortLevel] { get }
    @discardableResult
    func refreshContextUsage() async -> ContextBreakdown?
    func noteComposerUserEdit()
    /// The chat's Predictive guesses, which its composer's draft and staged files feed.
    var predictive: PredictiveStore { get }
    func predictiveDraftChanged(_ text: String)

    // Dictation: transcribed by the chat's own Hermes and profile, its
    // kept recordings offered and their retried words returned there.
    func makeDictationGateway() -> HermesVoiceGateway?
    var dictationClipsOnTheirWay: Set<UUID> { get }
    func restoreRetriedDictation(_ words: String, clipID: UUID, dashboardID: UUID, key: ComposerDraftKey)

    // Requests for the composer from elsewhere in the chat, each taken once.
    var composerPrefillToken: UUID { get }
    var composerPrefillText: String { get }
    var composerPrefillDraftKey: ComposerDraftKey? { get }
    func consumeComposerPrefill(_ token: UUID)
    var composerQuoteRequest: ComposerQuoteRequest? { get }
    func consumeComposerQuoteRequest(_ id: UUID)
    var composerDropRequest: AttachmentDropRequest? { get }
    func consumeComposerDropRequest(_ id: UUID) -> Bool
    var composerFocusRequest: ComposerFocusRequest? { get }
    func consumeComposerFocusRequest(_ id: UUID)
    var composerRestoreRequests: [ComposerRestoreRequest] { get }
    func consumeComposerRestoreRequest(_ id: UUID)
    var predictiveComposerRequest: PredictiveComposerRequest? { get }
    func consumePredictiveComposerRequest(_ id: UUID)
}

/// The chat on screen: AppState's own members, unchanged. Its changes
/// come through AppState's publish and Observation.
extension AppState: ComposerChat {
    var composerChanges: AnyPublisher<Void, Never>? { nil }
    func makeDictationGateway() -> HermesVoiceGateway? { makeOpenChatMicGateway() }
}
