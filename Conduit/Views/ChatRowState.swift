//
//  ChatRowState.swift
//  Conduit
//
//  What the transcript's rows show from AppState, worked out once per
//  publish. The rows used to observe AppState themselves, so every publish
//  (a title, a list load, a status poll) redrew each row on screen: the
//  open chat's biggest cost per update. They read these from the
//  environment now, which redraws a row only when a value it shows changed.
//

import SwiftUI

struct ChatRowState: Equatable {
    var activeProfile = ""
    /// The open conversation's agent: a Bot Chat's bot, else the profile.
    var agentIdentity = ConversationAgentIdentity.workspace(name: "", photoURL: nil)
    var agentGlowTint: Color?
    /// The profile whose pet the working line shows (BotPets): the open
    /// chat's bot.
    var petProfile: String?
    /// The far combined dashboard the open chat is on (its bot's pet is read
    /// there), nil for the dashboard on screen's.
    var petDashboard: UUID?
    var coordinatorRows: [Int: WorkstreamBrief.Receipt] = [:]
    var isBusy = false
    /// The running turn's live thinking row draws at the end of the transcript
    /// (TranscriptModel.LiveTurn.rows): One step at a time folds the settled
    /// cards under it.
    var liveThinking = false
    var isBranchingChat = false
    var isOffline = false
    var canQuoteIntoComposer = false
    /// Reactions can be sent at all; `canReact(to:)` adds the message's
    /// own part.
    var reactionsAvailable = false
    var latestAssistantMessageID: String?
    /// The newest reply, while it answers the last message sent: /retry
    /// sends that message again, so a reply with a message after it (a
    /// stopped or unanswered turn) offers no Retry.
    var retryableReplyID: String?
    var readAloudUnavailable = false
    var displayPreferences = ProfileDisplayPreferences()
    /// A call card finds its call through AppState; this redraws it when
    /// the links change.
    var voiceCallLinksRevision = 0
    /// Each live card's last row: earlier rows with that live name show
    /// that it was updated below.
    var latestLiveRows: [String: String] = [:]
    /// The board whose follow-ups show: the newest one, while nothing has
    /// been sent after it.
    var followUpBoardRowID: String?
    /// A card's send and tap buttons can go: Hermes is free and connected
    /// and the composer is on, as for a board's follow-ups.
    var cardsCanSend = false
    /// The plugin takes card taps (/boards/taps): a report that lands
    /// after a card is drawn redraws its row, showing or hiding tap buttons.
    var cardTaps = false
    /// A chat kept beside: what its own dashboard's plugin takes for its
    /// cards (taps, dropped taps, card state, checklists), so a report that
    /// lands after its cards are drawn redraws them.
    var keptCardReports: [String] = []
    /// The host keeps what each self-improvement review changed
    /// (/review-changes): a report that lands after a review card is drawn
    /// redraws it, so it opens.
    var reviewChanges = false
    /// The open chat's messages that have a Pulse card, by Hermes' message
    /// id (PulseFeed.swift): they show a Pulse mark that opens it.
    var pulseCards: [Int: Int] = [:]
    /// Each reply's speed while Show reply speed is on (ReplySpeeds), by
    /// Hermes' message id, and the newest turn's while its reply isn't saved.
    var replySpeeds: [Int: Double] = [:]
    var unsavedReplySpeed: Double?
    /// Who served each reply while Show provider is on (ReplySpeeds), the
    /// same way.
    var replyProviders: [Int: [String]] = [:]
    var unsavedReplyProviders: [String]?
    /// Replies can be pinned here (#918), and the rows that are.
    var canPinReplies = false
    var pinnedMessageIDs: Set<String> = []
    /// Replies to a teammate's delivery, folded under "Replied to <name>".
    var teammateReplies: [String: String] = [:]
    /// The one other writer of the open chat when it is a gateway direct
    /// message (InboundDMAuthor): its inbound rows are labelled with this
    /// name instead of reading as the operator's. Nil for every other chat.
    var inboundDMAuthor: String?
    /// The bots' names as the chat shows them: a "Messaged" step reads its
    /// teammate's name from the roster, and this redraws it when that loads.
    var botLabels: [String] = []
    /// Names the steps Conduit has no words of its own for.
    var toolCatalog = ToolCatalog()
    /// Finished runs' summaries, by their first tool call.
    var stepSummaries: [String: String] = [:]
    /// Runs Hermes is looking back on now, by their first tool call.
    var stepSummariesAsked: Set<String> = []
    /// A run's menu can ask Hermes to explain it.
    var canExplainStepRuns = false
    /// Replies Hermes wrote on its own, with why (Predictive follow-ups).
    var followUpReasons: [String: String] = [:]
    /// The waiting card the chat draws in its deck under a Duo's crease,
    /// half open as a laptop (ChatFoldDeck): its row in the transcript
    /// says where it went instead of drawing it twice.
    var cardInDeck: String?
    /// Each reply's ::conduit-board lines no conduit_show row drew, and the
    /// boards read for them (LineBoards).
    var lineBoardIDs: [String: [String]] = [:]
    var lineBoards: [String: RichBoard] = [:]
    /// Those the plugin no longer has, or that can't be drawn.
    var lineBoardsGone: Set<String> = []
    /// Each reply's boards drawn where its ::conduit-board lines are, in
    /// the lines' order (issue 3215): one taken from its turn's conduit_show
    /// row (`shownBoards`, and the row in `shownBoardRows`), which then
    /// draws nothing, or one read from the host (`lineBoards`).
    var placedBoardIDs: [String: [String]] = [:]
    var shownBoards: [String: RichBoard] = [:]
    var shownBoardRows: [String: String] = [:]

    init() {}

    /// The speed a reply's row shows: its saved row's, else, for the newest
    /// reply once its turn is done, the newest turn's: one still drawn from
    /// the stream, or one whose row id arrived after the turn-end read.
    func replySpeed(for message: ChatMessage) -> Double? {
        if let row = message.rowId, let rate = replySpeeds[row] { return rate }
        guard !isBusy, message.id == latestAssistantMessageID else { return nil }
        return unsavedReplySpeed
    }

    /// Who served a reply, found as its speed is.
    func replyProviders(for message: ChatMessage) -> [String]? {
        if let row = message.rowId, let names = replyProviders[row] { return names }
        guard !isBusy, message.id == latestAssistantMessageID else { return nil }
        return unsavedReplyProviders
    }

    /// The dashboard a chat's bot's pet is read on: none (the one on screen)
    /// for a chat in scope, else the far chat's own.
    static func petDashboard(inScope: Bool, chatDashboard: UUID?) -> UUID? {
        inScope ? nil : chatDashboard
    }

    /// `facts`: the transcript's own (ChatView's TranscriptModel), worked out
    /// once per change of its rows; else from AppState's rows on screen.
    @MainActor
    init(_ appState: AppState, facts: ChatRowFacts? = nil) {
        let profile = appState.activeProfile
        activeProfile = profile
        agentIdentity = appState.conversationAgentIdentity
        agentGlowTint = appState.profileGlowTint(appState.conversationIdentityProfile)
        petProfile = appState.conversationIdentityProfile
        petDashboard = Self.petDashboard(inScope: appState.chatOnScreenIsInScope, chatDashboard: appState.chatOnScreenDashboardID)
        isBusy = appState.chatOnScreenIsBusy
        // The live thinking card at the end of the transcript: not on a saved
        // copy of another chat, and not a background wake's partial reply.
        liveThinking = appState.savedCopyScrollSessionKey == nil
            && appState.offlineChatPresentation?.isBackgroundReply != true
            && appState.liveTurn.reasoningSegment != nil
        // By any id the chat answers to, as its workstream is found: a chat
        // opened again runs under a new one.
        coordinatorRows = appState.activeWorkstream?.item.coordinatorRows ?? [:]
        isBranchingChat = appState.isBranchingChat
        isOffline = appState.offlineChatPresentation != nil
        canQuoteIntoComposer = appState.canQuoteIntoComposer()
        reactionsAvailable = appState.reactionsAvailable
        let facts = facts ?? ChatRowFacts(rows: appState.chatRowsOnScreen, isBusy: isBusy)
        latestAssistantMessageID = facts.latestAssistantMessageID
        retryableReplyID = facts.retryableReplyID
        readAloudUnavailable = appState.readAloudUnavailableReason != nil
        displayPreferences = appState.chatDisplayPreferences
        voiceCallLinksRevision = appState.voiceCallChatLinksRevision
        latestLiveRows = facts.latestLiveRows
        // A tap sends, so the chips show only while a send can go.
        cardsCanSend = !(isOffline || isBusy || !appState.isConnected || !appState.composerIsEnabled)
        followUpBoardRowID = cardsCanSend ? facts.followUpBoardRowID : nil
        cardTaps = appState.notifierPlugin.reports(RichCardActionContext.capability)
        reviewChanges = appState.listsReviewChanges
        pulseCards = appState.pulseCards(forChat: appState.activeSessionId)
        // Not on a saved copy of another chat: the speeds are the live chat's.
        if appState.savedCopyScrollSessionKey == nil, let speeds = appState.replySpeedsOnScreen {
            replySpeeds = speeds.byRow
            unsavedReplySpeed = speeds.unsaved
            replyProviders = speeds.providersByRow
            unsavedReplyProviders = speeds.unsavedProviders
        }
        canPinReplies = appState.canPinReplies
        pinnedMessageIDs = appState.openChatPinnedMessageIDs
        teammateReplies = facts.teammateReplies
        inboundDMAuthor = appState.chatOnScreenInboundDMAuthor
        botLabels = appState.shownBotRoster.map { "\($0.name)=\($0.displayLabel)" }
        toolCatalog = appState.toolCatalog
        let scope = appState.toolCatalogKey
        stepSummaries = appState.stepSummaries[scope] ?? [:]
        stepSummariesAsked = Set(appState.stepSummaryRequested.keys.lazy.filter { $0.scope == scope }.map(\.toolID))
        canExplainStepRuns = appState.client != nil && !(appState.activeSessionId ?? "").isEmpty && !isOffline
        followUpReasons = appState.predictive.followUpReasons
        lineBoardIDs = facts.lineBoardIDs
        placedBoardIDs = facts.boards.placed
        shownBoards = facts.boards.shown
        shownBoardRows = facts.boards.rows
        lineBoards = lineBoardIDs.isEmpty ? [:] : appState.lineBoards
        lineBoardsGone = lineBoardIDs.isEmpty ? [] : appState.lineBoardsGone
        if !lineBoards.isEmpty {
            // A board read for a reply can bring a live card up to date too.
            latestLiveRows = LineBoards.latestLiveRows(latestLiveRows, order: facts.rowOrder, waiting: lineBoardIDs,
                                                       boards: lineBoards)
        }
    }

    /// The board a reply's line names, as it can be drawn now, and the row
    /// it draws as: its conduit_show row's (a live card's place and the
    /// follow-ups go by that row), or the reply's own for one read from the
    /// host. Nil for one not read yet, or gone.
    func placedBoard(_ id: String, reply: String) -> (board: RichBoard, rowID: String)? {
        if let board = shownBoards[id] { return (board: board, rowID: shownBoardRows[id] ?? reply) }
        return lineBoards[id].map { (board: $0, rowID: reply) }
    }

    /// The boards `reply` draws where its lines are, those that can be
    /// drawn now, in the lines' order.
    func placedBoards(in reply: String) -> [String] {
        (placedBoardIDs[reply] ?? []).filter { placedBoard($0, reply: reply) != nil }
    }

    /// The follow-ups under `reply`: those of the board it placed, when
    /// that board is the one whose follow-ups show (`followUpBoardRowID`).
    func placedFollowUps(in reply: String) -> [String] {
        guard let row = followUpBoardRowID else { return [] }
        for id in placedBoardIDs[reply] ?? [] where shownBoardRows[id] == row {
            return shownBoards[id]?.followUps ?? []
        }
        return []
    }

    /// `AppState.canReact(to:)`, from these values alone.
    func canReact(to message: ChatMessage) -> Bool {
        reactionsAvailable
            && message.content.contains(where: { !$0.isWhitespace })
            && AppState.reactionTarget(
                for: message,
                isBusy: isBusy,
                latestAssistantMessageID: latestAssistantMessageID
            ) != nil
    }
}

/// What the rows show that comes from the whole transcript: which reply is
/// the latest, offers Retry or folds under a teammate's delivery, and each
/// live card's last row. Worked out from the rows drawn, the saved copy's
/// while they stand in, so those fold and hide as Hermes' will and nothing
/// moves when Hermes' land.
struct ChatRowFacts: Equatable {
    var latestAssistantMessageID: String?
    var retryableReplyID: String?
    var latestLiveRows: [String: String] = [:]
    var followUpBoardRowID: String?
    var teammateReplies: [String: String] = [:]
    /// Each reply's ::conduit-board lines no conduit_show row drew (LineBoards).
    var lineBoardIDs: [String: [String]] = [:]
    /// Where the chat's boards go: at their conduit_show row, or where a
    /// reply's line puts them (LineBoards.placement).
    var boards = LineBoards.Placement()
    /// Where those replies and each live card's last row are in the chat,
    /// to tell which of them brought a live card up to date last.
    var rowOrder: [String: Int] = [:]

    init() {}

    /// `isBusy`: a turn runs in the chat drawn, so its reply still streaming
    /// stays open.
    @MainActor
    init(rows: [ChatMessage], isBusy: Bool) {
        latestAssistantMessageID = rows.last(where: { $0.role == .assistant })?.id
        retryableReplyID = AppState.retryableReplyID(in: rows)
        latestLiveRows = RichCard.latestLiveRows(rows)
        followUpBoardRowID = RichBoard.followUpRow(in: rows)
        teammateReplies = BotTeammateMessages.teammateReplies(
            in: rows,
            streamingMessageID: isBusy ? BotTeammateMessages.runningReplyID(in: rows) : nil
        )
        boards = LineBoards.placement(in: rows)
        lineBoardIDs = boards.waiting
        if !lineBoardIDs.isEmpty {
            let placed = Set(lineBoardIDs.keys).union(latestLiveRows.values)
            for (index, row) in rows.enumerated() where placed.contains(row.id) { rowOrder[row.id] = index }
        }
    }
}

/// The AppState the rows act on (send a reaction, answer a card), held
/// without observing it.
struct ChatRowActions: Equatable {
    /// Compared by instance.
    @IdentityEquatable var appState: AppState
}

private struct ChatRowStateKey: EnvironmentKey {
    /// Outside `chatRows()` a row draws these blanks (actions crash instead).
    static let defaultValue = ChatRowState()
}

private struct ChatRowActionsKey: EnvironmentKey {
    static let defaultValue: ChatRowActions? = nil
}

extension EnvironmentValues {
    var chatRowState: ChatRowState {
        get { self[ChatRowStateKey.self] }
        set { self[ChatRowStateKey.self] = newValue }
    }

    var chatRowActions: ChatRowActions? {
        get { self[ChatRowActionsKey.self] }
        set { self[ChatRowActionsKey.self] = newValue }
    }
}

extension Optional where Wrapped == ChatRowActions {
    /// The rows only draw under `chatRows()`: missing it is a programming
    /// error, like a missing `environmentObject`, which crashes the same way.
    var required: AppState {
        guard let actions = self else { preconditionFailure("Chat rows draw under .chatRows()") }
        return actions.appState
    }
}

extension View {
    /// Hands the transcript's rows their state and actions. On every view
    /// that draws chat rows (the chat, an offline copy, a group room).
    /// `facts`: the transcript's, from the chat's TranscriptModel; nil works
    /// them out from AppState's rows on screen on each publish (a card on
    /// its own, as on the Classic voice screen).
    func chatRows(facts: ChatRowFacts? = nil) -> some View {
        modifier(ChatRowsEnvironment(facts: facts))
    }

    /// Hands the rows of the chat kept beside the one on screen
    /// (V2BesideChatPane) their state: its own profile's name and picture,
    /// and nothing that acts on a chat, as a saved copy's rows have none.
    /// `isBusy`: a reply runs in that chat. `boards`: where its rows' boards
    /// go (LineBoards.placement), so a reply draws the board its line places
    /// as it does in the chat opened.
    /// `chat`: the kept chat itself, whose cards act on it (Eric,
    /// 2026-12-23); nil draws its cards with open and copy only.
    func chatRowsBeside(profile: String, isBusy: Bool, boards: LineBoards.Placement = .init(),
                        chat: BackgroundChat? = nil) -> some View {
        modifier(BesideChatRowsEnvironment(profile: profile, isBusy: isBusy, boards: boards, chat: chat))
    }
}

extension ChatRowState {
    /// What the rows of the chat kept beside the one on screen show. The
    /// chat on screen's own facts (its latest reply, its pins, its Pulse
    /// cards, whether a send can go) aren't that chat's, so none carry over.
    @MainActor
    static func beside(_ appState: AppState, profile: String, isBusy: Bool,
                       boards: LineBoards.Placement = .init(), chat: BackgroundChat? = nil) -> ChatRowState {
        var state = ChatRowState()
        // Only the boards its own rows hold: nothing is read from the host
        // for a chat kept beside.
        state.placedBoardIDs = boards.placed.compactMapValues { ids in
            let held = ids.filter { boards.shown[$0] != nil }
            return held.isEmpty ? nil : held
        }
        state.shownBoards = boards.shown
        state.shownBoardRows = boards.rows
        state.activeProfile = profile
        state.agentIdentity = ConversationAgentIdentity.workspace(
            name: appState.profileDisplayName(profile),
            photoURL: appState.profileAvatarURL(for: profile),
            profile: profile
        )
        state.agentGlowTint = appState.profileGlowTint(profile)
        state.isBusy = isBusy
        state.isOffline = true
        state.readAloudUnavailable = true
        // A chat kept beside isn't the far chat on screen: it keeps this
        // dashboard's settings, as before.
        state.displayPreferences = appState.displayPreferences
        state.botLabels = appState.shownBotRoster.map { "\($0.name)=\($0.displayLabel)" }
        state.toolCatalog = appState.toolCatalog
        // Its cards act on it (Eric, 2026-12-23): what they can do now
        // redraws them as it changes.
        if let chat {
            state.coordinatorRows = appState.keptChatCoordinatorRows(chat)
            state.cardsCanSend = appState.canSendInKeptChat(chat) && !chat.isRunning
            state.keptCardReports = appState.keptChatCardReports(chat)
            state.cardTaps = state.keptCardReports.contains(RichCardActionContext.capability)
        }
        return state
    }
}

private struct BesideChatRowsEnvironment: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @State private var last = LastChatRowState()
    let profile: String
    let isBusy: Bool
    let boards: LineBoards.Placement
    let chat: BackgroundChat?

    func body(content: Content) -> some View {
        content
            .environment(\.chatRowState, last.keeping(ChatRowState.beside(appState, profile: profile, isBusy: isBusy,
                                                                          boards: boards, chat: chat)))
            .environment(\.chatRowActions, ChatRowActions(appState: appState))
            .environment(\.chatRowsKeptChat, chat)
            // A quote card jumps in the open chat: here it only reads.
            .environment(\.quotedReplyJump, nil)
    }
}

private struct ChatRowsEnvironment: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @State private var last = LastChatRowState()
    let facts: ChatRowFacts?

    init(facts: ChatRowFacts?) {
        self.facts = facts
    }

    func body(content: Content) -> some View {
        content
            .environment(\.chatRowState, last.keeping(ChatRowState(appState, facts: facts)))
            .environment(\.chatRowActions, ChatRowActions(appState: appState))
    }
}

/// The last state handed down, kept while equal: the same instance, URL
/// and color storage included, compares unchanged however SwiftUI checks.
@MainActor
private final class LastChatRowState {
    private var value: ChatRowState?

    func keeping(_ next: ChatRowState) -> ChatRowState {
        if let value, value == next { return value }
        value = next
        return next
    }
}

private struct ChatRowsKeptChatKey: EnvironmentKey {
    static let defaultValue: BackgroundChat? = nil
}

extension EnvironmentValues {
    /// The chat kept beside (or in a window of its own) whose rows these
    /// are: its cards act on it, not on the chat on screen, and nothing
    /// else in its rows takes a tap (A chat beside the open one). Nil in
    /// every other chat's rows.
    var chatRowsKeptChat: BackgroundChat? {
        get { self[ChatRowsKeptChatKey.self] }
        set { self[ChatRowsKeptChatKey.self] = newValue }
    }
}
