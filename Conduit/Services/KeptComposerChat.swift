import Combine
import Foundation

/// The chat a composer beside the open one writes to: a kept chat (the
/// beside pane, a workstream in the Work panel's place, a chat window),
/// read from its own `ChatState` and sent through the kept chat's send
/// (AppState+KeptChatSend.swift), so a message mid-turn goes by its busy
/// mode and Stop stops its own turn (Eric 2026-12-05, the pane's full
/// composer, stage 3; files since stage 3b; its context ring, read-only,
/// its slash commands and its model, read-only, since stage 3c). What the
/// pane doesn't have (the model picker) the composer leaves out for it; voice opens the chat (4b);
/// dictation and @ mentions since stage 4a, predictive guesses since 4c
/// (`ComposerBar.writesToChatOnScreen`).
@MainActor
final class KeptComposerChat: ComposerChat {
    /// Held weakly: the pane's composer is AppState's, never the reverse.
    private weak var appState: AppState?
    let chat: BackgroundChat

    init(_ chat: BackgroundChat, appState: AppState) {
        self.chat = chat
        self.appState = appState
    }

    private var state: ChatState { chat.state }

    /// Its turn starting and ending, which Observation doesn't see.
    var composerChanges: AnyPublisher<Void, Never>? {
        chat.state.turnStateValues.map { _ in () }.eraseToAnyPublisher()
    }

    // MARK: Which chat, and its draft

    var activeProfile: String { chat.profile }
    var activeSessionId: String? { appState?.keptChatSendTarget(chat) ?? chat.durableSessionID }
    var activeDashboardID: UUID? { chat.dashboardID }
    var activeChatScrollSessionIdentity: ChatScrollSessionIdentity { .none }
    var displayedChatTitle: String { chat.title }

    /// The chat's draft, under its stored id where it has one, so the pane
    /// and the chat's own column share it.
    var composerDraftKeyOnScreen: ComposerDraftKey {
        ComposerBar.composerDraftKey(for: draftSessionID, profile: chat.profile, dashboard: chat.dashboardID)
    }

    var durableComposerDraftKeyOnScreen: ComposerDraftKey { composerDraftKeyOnScreen }

    private var draftSessionID: String? {
        if let durable = chat.durableSessionID { return durable }
        guard let target = activeSessionId else { return nil }
        return appState?.conversationIdentityIndex.durableID(forRuntime: target, profile: chat.profile) ?? target
    }

    func composerDraftKeysAreSameChat(_ lhs: ComposerDraftKey, _ rhs: ComposerDraftKey) -> Bool {
        appState?.composerDraftKeysAreSameChat(lhs, rhs) ?? (lhs == rhs)
    }

    func composerDraftOwner(for key: ComposerDraftKey) -> String? {
        appState?.composerDraftOwner(for: key)
    }

    func composerDraftKey(_ key: ComposerDraftKey, isNotChatOf owner: String) -> Bool {
        appState?.composerDraftKey(key, isNotChatOf: owner) ?? false
    }

    // MARK: Its turn and whether the field takes a message

    var turnState: TurnState { state.turnState }
    var isBusy: Bool { state.turnState.isRunning }
    var chatIsConnected: Bool { appState?.keptChatTakesMessages(chat) ?? false }
    /// Its own context and model, as its events last said.
    var chatRuntimeState: RuntimeState { state.followedRuntime }
    var isCompressingActiveSession: Bool { appState?.isCompressing(chat, target: activeSessionId) ?? false }
    var composerIsEnabled: Bool { chatIsConnected && state.turnState.acceptsComposerActions }
    var composerWaitsForChat: Bool { false }
    var composerWaitsForResync: Bool { false }
    var composerTakesText: Bool { composerIsEnabled }
    /// Its files still going up: "Sending…", as a send checking Hermes.
    var composerSendIsChecking: Bool { state.keptSendStagesFiles }

    var composerFilesInterrupt: Bool { appState?.keptChatFilesInterrupt(chat) ?? false }

    func composerAction(hasText: Bool, hasAttachments: Bool) -> ComposerAction {
        guard chatIsConnected else { return .unavailable }
        // No other message while a send's files go up; Stop only for the
        // turn it went into (one between turns hasn't started yet).
        if state.keptSendStagesFiles {
            guard state.keptSendStagesFilesMidTurn else { return .unavailable }
            return state.turnState.composerAction(
                hasText: false, hasAttachments: false,
                busyInputMode: appState?.keptChatBusyInputMode(chat) ?? .queue
            )
        }
        return state.turnState.composerAction(
            hasText: hasText,
            hasAttachments: hasAttachments,
            busyInputMode: appState?.keptChatBusyInputMode(chat) ?? .queue,
            filesInterrupt: composerFilesInterrupt
        )
    }

    var composerPlaceholder: String { AppLocalization.string("Message") }
    var composerShortPlaceholder: String { AppLocalization.string("Message") }
    var composerNotice: String? { state.composerNotice }
    var composerNoticeSystemImage: String { state.composerNoticeSystemImage }
    func dismissComposerNotice() { state.composerNotice = nil }

    // MARK: Sending and stopping

    func composerSubmissionContext() -> ComposerSubmissionContext {
        ComposerSubmissionContext(
            profile: chat.profile,
            sessionID: activeSessionId,
            durableSessionID: chat.durableSessionID,
            clientIdentity: nil,
            clientEpoch: Self.epoch,
            viewportTransitionGeneration: 0
        )
    }

    /// One epoch for every kept chat's submissions: only the chat's own
    /// send checks them.
    private static let epoch = UUID()

    /// Its words come back to its own field; the kept send says nothing
    /// when the pane went (the words go to the chat's draft then).
    func composerSubmissionStoppedQuietly(_ context: ComposerSubmissionContext) -> Bool {
        !(appState?.isKeptChat(chat) ?? false)
    }

    /// Words and files (files mid-turn as Queue, as on screen), and slash
    /// commands run on this chat (AppState+KeptChatSlash.swift). Mid-turn
    /// by the busy mode, as the kept send goes; `busyMode` the choice from
    /// Send's menu, when one was made.
    func submitComposer(
        text: String,
        attachments: [Attachment],
        context: ComposerSubmissionContext?,
        onBusy: (() -> Void)?,
        busyMode: BusyInputMode?,
        runsSlashCommands: Bool,
        voiceTurn: Bool = false,
        turnSurface: TurnSurface? = nil
    ) async -> Bool {
        guard let appState else { return false }
        // A send that refuses says why itself (or the failed-send notice
        // does, once the words are back).
        state.composerNotice = nil
        if runsSlashCommands, attachments.isEmpty, AppState.parseSlashCommand(text) != nil {
            return await appState.runKeptChatSlashCommand(chat, text: text)
        }
        let sent = await appState.sendInKeptChat(
            chat, text: text, attachments: attachments, busyMode: busyMode, returnsWordsIfItsPaneWent: false
        )
        // Until the next edit or send, as on screen.
        if sent { state.composerNotice = nil }
        return sent
    }

    /// A kept chat takes a message only while connected: nothing waits.
    func sendWhenConnected(_ text: String, replyReference: ComposerReplyReference?) -> Bool { false }

    /// A stop that didn't go says so in the box: the pane shows no error
    /// line of its own.
    func cancelCurrent(stopsWorkstream: Bool) async -> Bool {
        // A turn that ended before the stop went needed none, as on screen.
        let stopped = await (appState?.stopKeptChatTurn(chat) ?? false) || !chat.isRunning
        if stopped {
            state.composerNotice = nil
        } else {
            state.showFailedStopNotice()
        }
        return stopped
    }

    /// Back in its own field while the pane stands; to the chat's draft,
    /// by AppState, once it went.
    func returnFailedComposerSubmission(
        _ draft: ComposerDraft,
        key: ComposerDraftKey,
        dashboardID: UUID,
        title: String,
        stoppedQuietly: Bool
    ) {
        guard let appState, !appState.isKeptChat(chat) else {
            state.composerRestoreRequests.append(ComposerRestoreRequest(
                dashboardID: dashboardID, key: key, draft: draft, focuses: false, pending: nil
            ))
            if state.composerNotice == nil {
                state.composerNotice = AppLocalization.string(
                    "Couldn't send here. Try again, or open the chat to send from there.", table: .chat
                )
            }
            return
        }
        appState.returnFailedComposerSubmission(
            draft, key: key, dashboardID: dashboardID, title: title, stoppedQuietly: stoppedQuietly
        )
    }

    // MARK: What the field suggests and shows

    /// Its own dashboard's commands.
    var slashCommands: [SlashCommand] { appState?.keptChatSlashCommands(chat) ?? [] }
    var slashSubcommands: [String: [String]] { [:] }
    /// Its own dashboard's bots, less its own (Eric 2026-12-05, stage 4).
    var composerMentionCandidates: [MentionAutocomplete.Candidate] {
        appState?.keptChatMentionCandidates(chat) ?? []
    }
    var planAlertOnScreen: PlanAlertShown? {
        appState?.planAlert(dashboardID: chat.dashboardID, profile: chat.profile, provider: state.followedRuntime.provider)
    }
    /// Its model's levels, as its own dashboard's catalog was last read.
    var reasoningLevelsOnScreen: [ReasoningEffortLevel] {
        guard let appState, appState.narrowsReasoning else { return ReasoningEffortLevel.allCases }
        return appState.reasoningLevels(
            dashboardID: chat.dashboardID,
            profile: appState.keptChatRunsIn(chat),
            provider: state.followedRuntime.provider,
            model: state.followedRuntime.model
        )
    }
    func refreshContextUsage() async -> ContextBreakdown? { nil }
    /// Typing clears the box's notice, as on screen.
    func noteComposerUserEdit() {
        if state.composerNotice != nil { state.composerNotice = nil }
    }
    /// Its own guesses (stage 4c): typing folds its row and a pause asks.
    var predictive: PredictiveStore { state.predictive }
    func predictiveDraftChanged(_ text: String) {
        appState?.keptChatPredictiveDraftChanged(chat, text: text)
    }

    // MARK: Dictation, by its own Hermes and the profile it runs in

    func makeDictationGateway() -> HermesVoiceGateway? {
        guard let appState, appState.keptChatTakesMessages(chat) else { return nil }
        // Its bot's or its session's, as the open chat's mic (issue 5623).
        let profile = appState.keptChatRunsIn(chat)
        return appState.readingKeptChatRuntime(chat) { appState.makeVoiceGateway(profile: profile) }
    }

    var dictationClipsOnTheirWay: Set<UUID> {
        // Every composer's, its own included (AppState's reads each kept chat's).
        appState?.dictationClipsOnTheirWay ?? Set(state.composerRestoreRequests.compactMap(\.dictationClipID))
    }

    /// Into its own field while the pane stands; else to the chat's draft,
    /// by AppState, as a failed send's words go.
    func restoreRetriedDictation(_ words: String, clipID: UUID, dashboardID: UUID, key: ComposerDraftKey) {
        guard let appState, !appState.isKeptChat(chat) else {
            state.composerRestoreRequests.append(ComposerRestoreRequest(
                dashboardID: dashboardID,
                key: key,
                draft: ComposerDraft(text: words, attachments: []),
                focuses: false,
                pending: nil,
                dictationClipID: clipID
            ))
            return
        }
        appState.restoreRetriedDictation(words, clipID: clipID, dashboardID: dashboardID, key: key)
    }

    // MARK: Requests for the composer, from the chat's own state

    var composerPrefillToken: UUID { state.composerPrefillToken }
    var composerPrefillText: String { state.composerPrefillText }
    var composerPrefillDraftKey: ComposerDraftKey? { state.composerPrefillDraftKey }

    func consumeComposerPrefill(_ token: UUID) {
        guard state.composerPrefillToken == token else { return }
        state.composerPrefillDraftKey = nil
    }

    var composerQuoteRequest: ComposerQuoteRequest? { state.composerQuoteRequest }
    func consumeComposerQuoteRequest(_ id: UUID) {
        if state.composerQuoteRequest?.id == id { state.composerQuoteRequest = nil }
    }

    var composerDropRequest: AttachmentDropRequest? { state.composerDropRequest }
    func consumeComposerDropRequest(_ id: UUID) -> Bool {
        guard let request = state.composerDropRequest, request.id == id else { return false }
        state.composerDropRequest = nil
        // Staged here when it was dropped on this chat, as on screen.
        guard let owner = request.owner.base as? ComposerDraftKey, let appState else { return false }
        return appState.composerDraftKeysAreSameChat(owner, composerDraftKeyOnScreen)
    }

    var composerFocusRequest: ComposerFocusRequest? { state.composerFocusRequest }
    func consumeComposerFocusRequest(_ id: UUID) {
        if state.composerFocusRequest?.id == id { state.composerFocusRequest = nil }
    }

    var composerRestoreRequests: [ComposerRestoreRequest] { state.composerRestoreRequests }
    func consumeComposerRestoreRequest(_ id: UUID) {
        guard let index = state.composerRestoreRequests.firstIndex(where: { $0.id == id }) else { return }
        let request = state.composerRestoreRequests.remove(at: index)
        // A retried recording goes once its words are in, as on screen.
        if let clipID = request.dictationClipID { DictationClipInbox.shared.delivered(clipID) }
    }

    var predictiveComposerRequest: PredictiveComposerRequest? { state.predictiveComposerRequest }
    func consumePredictiveComposerRequest(_ id: UUID) {
        if state.predictiveComposerRequest?.id == id { state.predictiveComposerRequest = nil }
    }
}
