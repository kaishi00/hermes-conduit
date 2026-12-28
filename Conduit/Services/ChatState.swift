import Foundation
import Combine
import Observation

/// An error a chat put on screen (`ChatState.chatErrorShown`).
struct ChatErrorShown: Equatable {
    let message: String
    /// A failed restore's, which the chat resuming takes down.
    let isRestoreFailure: Bool
    /// One that can pass on another try, over rows that stay on screen: the
    /// reconcile put no line up for it, and the chat's pill says so instead.
    var isQuiet = false
}

/// One chat's own state: its transcript, and the reply streaming into it.
///
/// Stage 1 of the all-live rework moves AppState's chat state here a slice at
/// a time, with no change anyone sees (the plan: "Combining Hermes instances
/// in Conduit", stage 1; the property cut list sorts what moves). There is
/// still one, `AppState.shownChat`, for the chat on screen, and it is never
/// replaced: opening another chat refills it as AppState's own properties
/// were refilled. Stage 2 keeps one per open or running chat, so a chat left
/// mid-reply keeps its stream.
///
/// Views and tests still read the chat on screen through AppState
/// (`messages`, `offlineChatPresentation`, `persistedTranscriptWindow`,
/// `liveTurn` and the rest forward here). It is `@Observable` (issue 828):
/// a view redraws for the chat properties it reads, and a chat change no
/// longer publishes as AppState's, so views that don't read the chat (the
/// Settings pages, the Chats list) leave it alone. The stream's own
/// bookkeeping and tasks aren't observed. What reacts to a change outside the chat (the chat on screen
/// claim, a message waiting to send, the viewport) stays in AppState's
/// forwarding setters. `liveTurn` publishes on its own object, as before.
///
/// Only what belongs to the chat itself moves here. What belongs to the
/// screen showing it (scroll and landing requests, the viewport
/// transition, which chat is open) and what spans chats (sets and
/// dictionaries keyed by session) stay in AppState for stage 2 to place.
@MainActor
@Observable
final class ChatState {

    // MARK: Transcript

    var messages: [ChatMessage] = [] {
        willSet { messagesSends.send(newValue) }
        didSet {
            transcriptRevision &+= 1
            rowsRevision &+= 1
            let pendingClarify = ChatResumeCoordinator.pendingClarifyMessageID(in: messages)
            if pendingClarifyMessageID != pendingClarify {
                pendingClarifyMessageID = pendingClarify
            }
            let kind = pendingClarify.flatMap { id in messages.last { $0.id == id } }
                .map(PendingDecisionKind.init(message:)) ?? .question
            if pendingDecisionKind != kind {
                pendingDecisionKind = kind
            }
        }
    }
    let messagesSends = WillSetValues<[ChatMessage]>()
    /// As `$messages` gave it: the value on subscribing, then each one set.
    var messagesValues: AnyPublisher<[ChatMessage], Never> { messagesSends.publisher { [weak self] in self?.messages ?? [] } }
    /// Bumped on every write to `messages`.
    private(set) var transcriptRevision: UInt64 = 0
    /// Bumped on every write to `messages` or `offlineChatPresentation`, the
    /// two the chat view's rows (`AppState.chatRowsOnScreen`) are read from:
    /// a cheap stand-in for comparing those rows. Observed, so a cache keyed
    /// on it (`AppState.chatRowsOnScreen`) redraws its readers on a hit.
    private(set) var rowsRevision: UInt64 = 0
    /// Cached once per transcript mutation so view updates do not rescan the full history.
    private(set) var pendingClarifyMessageID: String?
    /// What that card is, for the jump button's words.
    private(set) var pendingDecisionKind = PendingDecisionKind.question
    /// Read-only copy of a recently opened conversation, shown while the
    /// server has not answered yet (#99): the chat view draws its rows as
    /// the chat's, provisionally. It never feeds `messages`, `sessions`, or
    /// any resume/selection/routing decision, and while it's up nothing
    /// that needs Hermes' word acts on its rows (approvals, Load earlier,
    /// Retry, Edit, reactions, pins). Written through AppState's
    /// `offlineChatPresentation`, which also follows it with the chat on
    /// screen claim and a message waiting to send.
    /// A turn edge (`edgeChanges`), not observed.
    @ObservationIgnored var offlineChatPresentation: OfflineChatPresentation? {
        willSet { if newValue != offlineChatPresentation { edgeChanges.send() } }
        didSet { rowsRevision &+= 1 }
    }
    /// Persisted-history pagination window of the chat.
    /// Drives the "Load earlier messages" affordance; nil means the current
    /// transcript is either a legacy one-shot hydration or not persisted-
    /// history-backed at all, and no older pages exist to fetch.
    var persistedTranscriptWindow: PersistedTranscriptWindowState?
    /// Row ids POSITIVELY known to originate from validated persisted-
    /// transcript hydration (raw rows carrying a durable `id`/`message_id`)
    /// for the chat, adopted from the latest accepted hydration and cleared
    /// whenever a reconcile begins or fails to adopt a transcript. Consumed
    /// only by the ambiguous-delivery verifier as ordering anchors — never
    /// populated from visible id shape, so local optimistic / streaming /
    /// positional ids can never masquerade as persisted anchors.
    var durablePersistedRowIDs: Set<String> = []

    // MARK: Stream

    /// The running turn's live reply text and thinking card. They publish on
    /// their own object, never on AppState: while a turn streams they change
    /// 20 to 30 times a second, and an AppState publish re-renders every view
    /// that observes it, so any open sheet re-rendered at that rate and lagged.
    let liveTurn = LiveTurnProjection()
    @ObservationIgnored var activeAssistantMessageId: String?
    @ObservationIgnored var activeReasoningMessageId: String?
    @ObservationIgnored var receivedReasoningForCurrentTurn = false
    /// Authoritative merged reasoning for the live thinking card. Raw deltas
    /// merge into this buffer immediately; the published transcript is only
    /// republished at a coalesced cadence so an expanded ThinkingCard cannot
    /// monopolize main-actor layout work during a live reasoning stream.
    @ObservationIgnored var reasoningBuffer = ""
    @ObservationIgnored var reasoningPublishTask: Task<Void, Never>?
    @ObservationIgnored var hasScheduledReasoningPublish = false
    @ObservationIgnored var streamingBuffer = ""
    /// The last row a `message.interim` sealed in the running turn.
    @ObservationIgnored var interimRowID: String?
    /// Every row `message.interim` sealed while the current turn runs: its
    /// progress notes, which a call's chat seed leaves out (#1991). A
    /// finished reply can keep an interim row's id, so the id alone doesn't
    /// tell.
    @ObservationIgnored var runningTurnNoteIDs: Set<String> = []
    /// Gateway deltas can arrive much faster than SwiftUI can lay out a chat
    /// transcript. Keep the authoritative buffer intact, but publish at a
    /// display-friendly cadence so an active response cannot monopolize the
    /// main actor (and make sheets or session rows feel untappable).
    @ObservationIgnored var streamingPublishTask: Task<Void, Never>?
    /// A fast gateway can emit its final delta and completion inside one
    /// publish interval. Keep that final projection alive briefly so the UI's
    /// character reveal can drain instead of jumping straight to the result.
    @ObservationIgnored var streamingCompletionTask: Task<Void, Never>?
    @ObservationIgnored var pendingStreamingCompletion: AppState.PendingStreamingCompletion?
    @ObservationIgnored var hasScheduledStreamingPublish = false
    @ObservationIgnored var lastStreamingPublishBurst = 0
    @ObservationIgnored var lastStreamingPublishDate: Date?

    // MARK: Turn and reconcile

    /// Written through AppState's `turnState`, which also follows a change
    /// with the message waiting to send, the backdrop and the chat on screen
    /// claim.
    /// A turn edge (`edgeChanges`), not observed.
    @ObservationIgnored var turnState: TurnState = .idle {
        willSet {
            turnStateSends.send(newValue)
            if newValue != turnState {
                edgeChanges.send()
                // A stop that didn't go says so for the turn it was asked to
                // end: once that turn ends (from here or anywhere else) the
                // box offers the stop again rather than the old failure.
                if !newValue.isRunning, composerNoticeReportsFailedStop { composerNotice = nil }
            }
        }
    }
    let turnStateSends = WillSetValues<TurnState>()
    /// As `$turnState` gave it: the value on subscribing, then each one set.
    var turnStateValues: AnyPublisher<TurnState, Never> { turnStateSends.publisher { [weak self] in self?.turnState ?? .idle } }
    /// Whether `turnState` may have missed server-side turn edges. Set at
    /// lifecycle boundaries where the socket can die or the gateway can change
    /// state unobserved (scene dips, reconnects, ambiguous submissions);
    /// cleared only when an authoritative source (the `session.active_list`
    /// probe, a resume snapshot, or a typed prompt outcome) re-confirms the
    /// state. A stale idle state must not route the next input as a new-turn
    /// `prompt.submit` — Hermes would apply its busy policy to it and the
    /// message would silently join a turn the user never saw start.
    /// A turn edge (`edgeChanges`), not observed: the chat list's Working
    /// marker reads it.
    @ObservationIgnored var turnStateIsStale = false {
        willSet { if newValue != turnStateIsStale { edgeChanges.send() } }
    }
    /// The turn's edges and the saved copy shown (`turnState`,
    /// `turnStateIsStale`, `offlineChatPresentation`) publish here, before
    /// they change, and AppState passes them on as its own changes. They
    /// change a few times a turn, and the held screens read them (the Chats
    /// list's New Chat and Working markers, a project page's New
    /// conversation): Observation would reach those screens past their
    /// hold (`V2ShownUpdates`), so these stay AppState publishes, which the
    /// hold covers. The reply streaming in is observed (issue 828).
    let edgeChanges = PassthroughSubject<Void, Never>()
    var turnLifecycleEvidence = AppState.TurnLifecycleEvidence(revision: 0, running: false)
    /// Whether the visible persisted transcript may be MISSING rows —
    /// conceptually disjoint from `turnStateIsStale`, which answers "do I
    /// know whether Hermes is currently busy?". Set when a bounded
    /// foreground freshness read failed transiently on a real background
    /// return, and when a resume Hermes refused as too long for the whole
    /// transcript kept the rows on screen while its history read failed for
    /// now (issue 2025); a liveness answer (the registry probe) can never
    /// clear it.
    /// Cleared only when an authoritative transcript source proves
    /// convergence: an unchanged bounded verdict, an advancement merge, or a
    /// resume/reconcile hydration (`applyChatResume`).
    var transcriptFreshnessIsStale = false {
        didSet {
            guard !transcriptFreshnessIsStale else { return }
            chatUpdatesRead += 1
            if chatUpdateFailed { chatUpdateFailed = false }
        }
    }
    /// How many reads have made this chat's rows current, so an older read
    /// that fails late says nothing about them.
    @ObservationIgnored private(set) var chatUpdatesRead = 0
    /// A read of this chat's messages failed and none has worked since: the
    /// chat says so, with a Retry. Not every stale transcript is that (a
    /// compaction under a running turn marks one too, with no read made).
    var chatUpdateFailed = false
    /// The reads of this chat's messages running now, for its mark.
    var chatUpdateChecks: [UUID: ChatUpdateCheck] = [:]
    var pendingLocalOrderingDebt: AppState.PendingLocalOrderingDebt?
    var locallyOwnedInFlightTurn: AppState.LocallyOwnedInFlightTurn?
    var persistedOrderingFrontier = AppState.PersistedOrderingFrontier()
    var reconciliationToken = UUID()
    /// The open (by its reconcile's token) whose unread chat hasn't landed
    /// at its reply yet (`landAtOwedReplyStart`).
    @ObservationIgnored var replyStartLandingOwed: UUID?
    /// Set by the resume admission gate when it rejects a contradictory or
    /// foreign-owned identity. Automatic-return recovery treats ordinary
    /// resume failures as retryable; a rejected identity is deterministic,
    /// so reconnect scheduling skips it instead of looping on the same
    /// contradiction. Main-actor state, valid for the current reconcile only.
    var reconciliationWasIdentityRejected = false
    /// The open chat's resume beside the chat list got an answer only the
    /// fresh list can judge, and the list read failed: nothing was taken.
    var reconciliationAwaitsTheList = false
    /// Set only when the currently owned resume RPC definitively reports
    /// that its requested session no longer exists. Callers use this to
    /// retire a saved automatic-return target instead of retrying it forever.
    var reconciliationSessionWasNotFound = false
    /// Set with `reconciliationSessionWasNotFound` when the session
    /// authority said so (`not_found`): it also answers that while it hands
    /// a chat over, so on its own it isn't proof the chat was deleted.
    var reconciliationNotFoundMayPass = false
    /// Whether a chat the list still has is gone all the same: refused for
    /// good (4007, a Kanban worker). The authority's `not_found` about a
    /// listed chat is tried again instead (issue 5227).
    var reconciliationListedSessionIsGone: Bool {
        reconciliationSessionWasNotFound && !reconciliationNotFoundMayPass
    }
    /// Set when the resume RPC refused a Kanban worker's transcript (4132).
    /// Hermes never reopens one as a chat, so it also counts as not found:
    /// a saved automatic-return target is retired and a notification isn't
    /// retried. This flag keeps its own message from being reworded.
    var reconciliationWasKanbanWorker = false
    /// Set when the resume failed because Hermes couldn't be reached (the
    /// socket down, no answer in time), not because Hermes refused the
    /// chat: its saved copy stays up, for the reconnect to replace.
    var reconciliationCouldNotReachHermes = false
    var reconciliation: AppState.Reconciliation?
    /// Side-agent answers that came in while a reconciliation was open.
    /// Hermes keeps no copy of them, so unlike the buffered stream they
    /// can't come back with a later transcript: they show once the boundary
    /// closes, whether its reconcile committed or was dropped.
    var heldSideAgentCompletions: [StreamEvent] = []

    // MARK: Composer and sending

    var composerPrefillText = ""
    var composerPrefillToken = UUID()
    /// The draft the prefill is for, until ComposerBar puts it in. A new
    /// chat's draft load can land in the same update as the prefill, so
    /// the composer waits until this draft is the one loaded. Set only by
    /// `prefillComposer`, with the text and then the token.
    var composerPrefillDraftKey: ComposerDraftKey?
    /// A quote waiting for the composer (#385). ComposerBar, which owns the
    /// draft, applies it and then consumes it.
    var composerQuoteRequest: ComposerQuoteRequest?
    /// A "Replying to" card's tap (issue 1420): the chat or room on screen
    /// scrolls to the reply it quoted, then clears it.
    var pendingQuotedReplyJump: QuotedReplyJump?
    /// Files dropped on the open chat (#1408), waiting for its composer to
    /// stage them, and the same for the open room's composer.
    var composerDropRequest: AttachmentDropRequest?
    /// Asks the composer to take focus (a screenshot chat opened with the
    /// keyboard). ComposerBar focuses and then consumes it.
    var composerFocusRequest: ComposerFocusRequest?
    /// Words the composer puts back: a waiting message taken back to edit,
    /// or one its chat never took. ComposerBar applies each, then consumes it.
    var composerRestoreRequests: [ComposerRestoreRequest] = []
    /// A composer send still checking Hermes before its message shows: the
    /// composer says it's sending meanwhile (#1401).
    var composerSendChecks: [ComposerSendCheck] = []
    /// A kept chat's send whose files are still going up (the pane's
    /// composer, #4006): its box says it's sending and takes no other
    /// message until the prompt goes, since Hermes hands a chat's staged
    /// images to the next message sent there.
    var keptSendStagesFiles = false
    /// That send went into a running turn: Stop stays offered for it. A
    /// send between turns starts none until its prompt goes, so its box
    /// offers nothing to stop meanwhile.
    var keptSendStagesFilesMidTurn = false
    /// A followed chat's own context and model, as Hermes last told this
    /// phone (its resume, then its context events): the pane's composer
    /// ring reads it. The chat on screen reads the runtime's instead.
    var followedRuntime = RuntimeState()
    /// A kept chat (the pane, a chat window): a turn another device began
    /// whose message isn't drawn here yet. Set as the turn starts, cleared
    /// once the message is drawn (stored or announced) or the kept composer
    /// sends between turns (a mid-turn send keeps it), so a
    /// completion never takes the turn before's rows for its own (issue
    /// 4430; the chat on screen's is `AppState.turnElsewhereMessageMissingIn`).
    var keptTurnElsewhereMessageMissing = false
    /// Sends whose chat was left while their reply was lost: Hermes may
    /// have them, so their words come back without an "unsent" notice.
    var composerSubmissionsOfUnknownDelivery: [ComposerSubmissionContext] = []
    /// Why a waiting message went back to a draft, until it's dismissed or
    /// the composer is used.
    var composerNotice: String? {
        didSet {
            // Each notice says what it is; a new one starts as a waiting
            // message's until its writer says otherwise.
            if composerNotice != oldValue {
                composerNoticeSystemImage = AppState.composerReturnNoticeSystemImage
                composerNoticeReportsFailedStop = false
            }
        }
    }
    /// The box's notice is a stop that didn't go, so the turn's own end
    /// clears it (`showFailedStopNotice`).
    @ObservationIgnored private(set) var composerNoticeReportsFailedStop = false
    /// A stop that didn't go speaks only for the turn it was asked to end.
    func showFailedStopNotice() {
        composerNotice = AppLocalization.string("Couldn't stop it. Try again.", table: .chat)
        composerNoticeReportsFailedStop = true
    }
    /// The symbol beside the notice: a message that came back, or a draft
    /// shared from another app (AppState+ShareDraft.swift).
    var composerNoticeSystemImage = AppState.composerReturnNoticeSystemImage
    /// The reply a kept send settled into its rows, waiting for its own
    /// completion: a later completion with no words of its own finalizes it
    /// instead of erasing it (#4122 review).
    @ObservationIgnored var settledReplyAwaitingCompletion: String?
    /// A reasoning write is in flight, from the composer chip or the Model
    /// sheet; both wait for it so picks land in order.
    var isWritingReasoningEffort = false
    /// The failed send's error under the composer, which leaving its chat
    /// clears: the composer shows `errorMessage` unlocked too.
    var sendFailureShown: String?
    /// Counts the failed sends shown, so a send that went through clears
    /// only the line it set out under, never a newer one in the same words
    /// (issue 2115).
    var sendFailureGeneration: UInt64 = 0
    /// Latch for `noteComposerUserEdit()`: set once an edit has invalidated
    /// the current generation's automatic-return intent, cleared when the
    /// next generation begins. Every automatic generation mints its token
    /// here (a cancelled token is stale, so a new one is always minted), so
    /// clearing at entry re-arms the composer for each new window.
    var composerEditClaimedAutomaticWork = false

    // MARK: Sending while connecting

    /// A message sent before its chat was ready (#417): it shows in that
    /// chat as "Sends when connected" and goes once the chat is ready. Its
    /// file beside the dashboard's saved chats brings it back as a draft
    /// if Conduit stops first.
    var pendingComposerSend: PendingComposerSend?
    /// The chat Conduit last created, while it's the one open: it takes the
    /// New Chat draft and a message that waited for it.
    var newChatOpenedSessionID: String? {
        didSet {
            if newChatOpenedSessionID == nil {
                newChatOpenedDurableSessionID = nil
                newChatModelChoice = nil
            }
        }
    }
    var newChatOpenedDurableSessionID: String?
    // If Hermes loses this empty chat, recreate it with its own choice,
    // not the draft of a later composer or another workspace.
    var newChatModelChoice: AppState.NewChatModelDraft?
    /// The ids of an empty chat Hermes lost and of the fresh chat Conduit
    /// opened in its place (replaceLostEmptyNewChat): a draft typed in the
    /// lost one is the fresh one's, as the New Chat draft is its chat's.
    var lostChatReplacement: (lost: Set<String>, fresh: Set<String>)?
    var pendingComposerSendCheckScheduled = false
    /// A waiting message whose chat is ready but still settling is looked
    /// at again shortly: not all of that settling is published.
    @ObservationIgnored var pendingComposerSendRecheckTask: Task<Void, Never>?
    /// Waiting messages handed to the normal send and not back yet. Their
    /// files stay until it goes, so a switch back to their dashboard
    /// mustn't restore them meanwhile.
    var deliveringPendingComposerSendIDs: Set<UUID> = []

    // MARK: Queue, suggestions and step summaries

    /// Read through AppState's forwarders (`predictive`, `authorityQueue`,
    /// `sessionControl`, `stepSummaryRequested`, `predictiveComposerRequest`);
    /// the rest is AppState's own working state for the chat on screen.
    /// Summary questions Hermes accepted, by btw task id, to their run.
    var stepSummaryTasks: [String: ChatStepSummaries.Run] = [:]
    /// Summary questions sent whose task id hasn't come back yet.
    var stepSummaryUnclaimed = 0
    /// Answers that came before their question's task id did; cleared
    /// once no question is waiting for its id.
    var stepSummaryEarlyAnswers: [String: String] = [:]
    /// Runs asked about and not answered yet, with when they were asked.
    var stepSummaryRequested: [ChatStepSummaries.Run: Date] = [:]
    /// The suggestion row's guesses (AppState+Predictive.swift).
    let predictive = PredictiveStore()
    /// The open chat's queue on the session authority: messages waiting
    /// their turn and turns a restart cut off (AppState+AuthorityQueue.swift).
    let authorityQueue = AuthorityQueueStore()
    /// The open chat's standing goal, loop and heartbeat, for the dock above
    /// the composer (AppState+SessionControl.swift).
    let sessionControl = SessionControlStore()
    /// The user's own messages the authority queued, by their admission id
    /// (the receipt's, which their queue row and their turn's start name):
    /// their bubble waits in the dock above the composer and comes back to
    /// the transcript when their turn starts. The newest few are kept.
    var queuedSendRows: [String: ChatMessage] = [:]
    var queuedSendOrder: [String] = []
    /// When each send `hermes dashboard` forwarded to the gateway's queue was
    /// held: a live-work read asked before then can't know it yet.
    var forwardedSendTimes: [String: Date] = [:]
    /// The chat each forwarded send waits in: a read of another chat
    /// never settles it.
    var forwardedSendChats: [String: String] = [:]
    /// Forwarded sends a live-work read saw start before their unnamed
    /// `message.start` came: that start is theirs, not the next held one's.
    var readStartedAdmissions: [String] = []
    /// Another app's queued messages whose unnamed `message.start` came
    /// while a held send waited behind them (#3420): a read bringing their
    /// words in later doesn't wait for that start again.
    var otherAppStartsSeen: [String] = []
    /// The user's sends the authority took (`noteOwnSend`), by admission id,
    /// with their bubble's id: one Hermes then lists as waiting behind
    /// another client's turn moves to the dock too. Cleared when it starts.
    var ownSendRowIDs: [String: String] = [:]
    /// Admissions whose turn this socket saw start, so a reply that comes
    /// after its start never holds that bubble back.
    var startedAdmissionIDs: Set<String> = []
    /// For a started admission whose bubble wasn't held yet: the row its
    /// turn began after (nil, an empty transcript), so a late bubble goes
    /// above its reply.
    var startedAdmissionAnchors: [String: String?] = [:]
    /// The bubble each started admission's turn brought back (or kept) in
    /// the chat, by admission: a later message Hermes runs in that same
    /// turn joins it (`joinBatchedQueuedSends`, Hermes 1.0.7).
    var startedAdmissionRowIDs: [String: String] = [:]
    /// The admission the running turn's `message.start` named: the turn a
    /// batch's later messages run in.
    var turnAdmissionID: String?
    /// A batched turn's later messages whose bubble wasn't here when the
    /// queue listed them started (an Edit's receipt still on its way): the
    /// turn's first admission, and whether they join its bubble.
    var batchFollowerHeads: [String: BatchFollowerHead] = [:]
    /// A batched turn's later messages placed on their own because the
    /// turn's first bubble wasn't here yet (an Edit's receipt still on its
    /// way), by that first admission: they join its bubble when it comes.
    var batchFollowersAwaitingHead: [String: Set<String>] = [:]
    /// Where Hermes ran each batched message placed on its own, by its row:
    /// a late one goes in among them at its place, not after them.
    var batchFollowerSequences: [String: Int] = [:]
    /// The words a batched turn's first bubble holds, by that bubble's row:
    /// its own, then each later message's at its place in the queue Hermes
    /// ran, so one whose receipt comes early doesn't go ahead of the rest.
    var batchJoinedParts: [String: [BatchJoinedPart]] = [:]
    /// What the row asks the composer to do: send, edit or insert a guess.
    var predictiveComposerRequest: PredictiveComposerRequest?
    /// The reply suggested replies were last asked for (asked once each).
    var predictiveRepliesAsked: PredictiveStore.Anchor?
    /// The draft last asked about, and the wait for the next pause.
    var predictiveDraftAsked: (sessionID: String, draft: String)?
    @ObservationIgnored var predictivePauseTask: Task<Void, Never>?
    /// The follow-up checks for the reply on screen, and the next one.
    var predictiveFollowUp = PredictiveFollowUpState()
    @ObservationIgnored var predictiveFollowUpTask: Task<Void, Never>?
    /// The hidden turn sent for Hermes to follow up, until it settles.
    /// `after` is the chat's last row when it was sent: only a reply
    /// after it is the follow-up's.
    var predictiveFollowUpTurn: (sessionID: String, why: String, after: String?)?
    /// Advanced by forgetPredictiveState: an answer asked before it is
    /// dropped, whatever is on screen when it comes.
    var predictiveGeneration = 0
    /// The hidden turn was queued behind a turn already running (another
    /// client's): the next turn to end is that one, not the follow-up.
    var predictiveFollowUpQueued = false
    /// The hidden prompt is on its way and Hermes hasn't said how it took
    /// it: a turn ending meanwhile is the one ahead, not the follow-up.
    var predictiveFollowUpSending = false
    /// A turn ended while the hidden prompt was on its way: when it comes
    /// back queued, it was queued behind that one.
    var predictiveFollowUpAheadEnded = false
    /// Turns of messages sent before the hidden prompt was queued that
    /// ran ahead of it, so a reply Conduit never sees end is stopped
    /// waiting for.
    var predictiveFollowUpTurnsAhead = 0
    /// When the hidden prompt was sent, if Hermes queued it: only a message
    /// sent before then can run ahead of it.
    var predictiveFollowUpQueuedAt: Date?
    /// Row ids of messages other clients sent while the follow-up waits;
    /// a reply ending before one is read can't be told apart.
    var predictiveFollowUpUnreadMessages: Set<Int> = []
    /// Bumped by each follow-up sent and each stop: a send that returns
    /// after either leaves the follow-up waiting now as it is.
    var predictiveFollowUpSend = 0
    /// When the last reply settled here, so a follow-up check can say how
    /// long ago without reading timestamps.
    var predictiveReplyEnded: (anchor: PredictiveStore.Anchor, at: Date)?

    // MARK: The chat's own activity

    /// The open chat's plan card (AppState+ChatCards). Its own observable:
    /// the card changing redraws the card alone.
    let chatCards = ChatCardsModel()
    var activeSessionTitle = AppLocalization.string("New conversation")
    var isChatRefreshing = false
    /// A message sent into the chat after its restore failed, while that
    /// read was still finishing: its end starts one read for it.
    var waitingSendOwedRead = false
    var isBranchingChat = false
    /// An Edit and resend, /undo or /retry reading the chat's turns, taking
    /// them back and reopening the chat. Another rewind is refused and the
    /// composer and sends wait meanwhile: they would change the history its
    /// count was read from (`hermes dashboard`'s `/undo N` has no fence to
    /// refuse a stale count), or land in the transcript the reopen replaces.
    var isRewindingTurns = false
    /// The chat a slash command's prompt or prefill was refused in while a
    /// rewind ran, by its durable id (else its runtime id): the rewind in
    /// that chat says so once it is done, after its reopen has replaced the
    /// transcript a note added sooner would be in. A rewind in another chat
    /// never reports it (issue 2396).
    var slashPromptRefusedDuringRewindIn: String?
    /// Counts rewinds started: a rewind clears the flags above only while
    /// no later one has started.
    var rewindGeneration = 0
    var activeAgents = 0
    var delegateAgents: [DelegateAgentActivity] = []
    /// When each delegate agent last sent an event. An event that changes
    /// nothing its card shows renews this without publishing the cards, and
    /// the roster check counts it as the card's latest news.
    var delegateAgentSeenAt: [String: Date] = [:]
    /// The error on screen that the open chat itself put there: its failed
    /// resume's restore error, or Hermes' own error for it (a model that
    /// can't start, a turn that failed). Leaving the chat takes it down
    /// (issue 2801); a later resume of the chat that works takes down a
    /// restore error (issue 2025).
    var chatErrorShown: ChatErrorShown?
    /// Another device is getting the reply of a turn in the open chat; its
    /// working line says so.
    var activeChatRepliesElsewhere = false
    /// Latest in-flight tapback per message id, so an older reply to a
    /// quick re-tap can't overwrite the newer one. Generations come from one
    /// counter that only grows, so a settled entry can be dropped without a
    /// later tap reusing a number an older request still holds.
    var reactionRequestGenerations: [String: Int] = [:]
    var lastReactionRequestGeneration = 0
    @ObservationIgnored var inlineImageRowFetches: [String: Task<AppState.InlineImageRowFetch, Never>] = [:]
    var inlineImageRowsUnavailable: Set<String> = []
}

/// One message's words in a batched turn's first bubble.
struct BatchJoinedPart: Equatable {
    /// Its place in the queue Hermes ran; the first bubble's own words are first.
    let sequence: Int
    let content: String
    let rawContent: String?
    /// The admission whose words these are (nil for the first bubble's own),
    /// so a receipt come again for it is known as joined.
    var admissionID: String? = nil
}

/// The turn a batched message ran in (Hermes 1.0.7): its first admission,
/// and whether the message joins that one's bubble.
struct BatchFollowerHead: Equatable {
    let admissionID: String
    let joins: Bool
    /// The later message's own place in the queue Hermes ran.
    var sequence: Int = 0
}
