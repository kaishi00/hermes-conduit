//
//  AppState+BesideChat.swift
//  Conduit
//
//  A chat kept beside the one on screen in a wide window (all-live stage 2,
//  slice 3). Open Beside on a chat's row opens that chat and keeps the one
//  that was on screen in a pane beside it: a followed chat
//  (AppState+BackgroundChats.swift) that stays followed with no reply
//  running, so the pane shows its rows and any reply as it streams. The
//  pane only shows: Swap opens its chat in the chat's own column, where it
//  can be written to, and keeps the other beside in its place.
//

import Combine
import Foundation

/// Tells the pane beside the chat that its chat's rows or reply moved. Its
/// own object, as the reply on screen has (`LiveTurnProjection`): a reply
/// streaming in the pane redraws the pane, never every view of AppState.
/// Each kept chat (the pane's and every chat window's) has a notice of its
/// own, so a reply streaming in one redraws that one only (issue 2625).
@MainActor
final class BesideChatLive {
    /// One kept chat's notice.
    final class Chat: ObservableObject {
        @Published private(set) var revision: UInt64 = 0
        func moved() { revision &+= 1 }
    }

    private var chats: [ObjectIdentifier: Chat] = [:]

    /// The notice the views of `chat` follow.
    func notice(for chat: BackgroundChat) -> Chat {
        let key = ObjectIdentifier(chat.state)
        if let notice = chats[key] { return notice }
        let notice = Chat()
        chats[key] = notice
        return notice
    }

    /// `chat`'s rows or reply moved.
    func moved(_ chat: BackgroundChat) { chats[ObjectIdentifier(chat.state)]?.moved() }

    /// Every kept chat may have moved (the socket closed, a pane opened).
    /// Notices of chats no longer followed go.
    func moved(keeping chats: [BackgroundChat]) {
        forget(keeping: chats)
        self.chats.values.forEach { $0.moved() }
    }

    /// Notices of chats no longer followed go, the rest untouched: called
    /// whenever the followed chats change (issue 2655).
    func forget(keeping chats: [BackgroundChat]) {
        guard !self.chats.isEmpty else { return }
        let kept = Set(chats.map { ObjectIdentifier($0.state) })
        if self.chats.keys.contains(where: { !kept.contains($0) }) {
            self.chats = self.chats.filter { kept.contains($0.key) }
        }
    }

    /// How many kept chats have a notice, for tests.
    var noticeCount: Int { chats.count }
}

extension AppState {
    /// The followed chat the pane draws: the one kept beside, on its own
    /// dashboard and profile (the screen's, or another combined dashboard's
    /// opened in place). Nil with no pane.
    var besideChat: BackgroundChat? {
        guard let ids = besideChatIDs else { return nil }
        let ownerDashboard = besideChatOwner?.dashboardID ?? dashboardIDOnScreen
        let ownerProfile = besideChatOwner?.profile ?? runtimeOnScreen.activeProfile
        return backgroundChats.first {
            $0.dashboardID == ownerDashboard && $0.profile == ownerProfile
                && !$0.sessionIDs.isDisjoint(with: ids)
        }
    }

    /// Whether the chat acted on (`act(on:)`) is the one kept beside or in a window.
    var actingOnBesideChat: Bool {
        guard let scope = liveChatScope else { return false }
        return isKeptChat(dashboardID: activeDashboardID, profile: scope.profile, answering: scope.sessionIDs)
    }

    /// A message another device or process sent to the pane's chat, or a
    /// chat window's, shows there as it's sent, ahead of its reply: once,
    /// by Hermes' row id. Hermes also announces the message this device
    /// sent just before the chat was left, whose row is here already
    /// without Hermes' id: the same words with no reply after them yet are
    /// that row. The same words again after a reply are a new message.
    /// Any kept copy (pane, window, Work panel or Studio Room) mirrors the
    /// message even when the chat on screen has its own row (#5082),
    /// and the copy follows the same turn's replies (#5023).
    /// `anchor`, the chat's last row as the message's turn began, puts it
    /// right after that row, ahead of the turn's rows that came since (a
    /// message read from the stored rows after its turn started; with no
    /// anchor, `fromStore` puts it first, as the chat was empty then).
    /// A message read from the store (`fromStore`) is placed as the open
    /// chat's is (`placeMessageOfTurnElsewhere`), so the two can't drift;
    /// false only while it isn't this turn's yet, so the read goes on.
    @discardableResult
    func noteUserMessageInBesideChat(sessionId: String, rowId: Int?, text: String, after anchor: String? = nil, fromStore: Bool = false) -> Bool {
        // Even while the same chat is the one on screen: the copy the screen also shows (Studio's Room, a
        // chat window) needs the user row for the turn whose replies already reach it, and the screen's own
        // transcript keeps its own copy of the row.
        guard let chat = keptChat(answering: sessionId),
              text.contains(where: { !$0.isWhitespace }) else { return true }
        // Its next message from the box goes where this one came.
        noteKeptChatEvent(chat, sessionID: sessionId)
        let rows = chat.state.messages
        var row = ChatMessage(
            id: rowId.map { "user-row-\($0)" } ?? "user-\(UUID().uuidString)",
            role: .user,
            content: text,
            timestamp: Self.localTimestamp(),
            author: nil
        ).showingVoiceRequest()
        row.rowId = rowId
        if fromStore {
            switch Self.placeMessageOfTurnElsewhere(row, in: rows, after: anchor) {
            case .shown:
                return true
            case .notYet:
                return false
            case .adopt(let index):
                chat.state.messages[index].rowId = rowId
            case .insert(let index):
                chat.state.messages.insert(row, at: index)
            }
            besideChatLive.moved(chat)
            return true
        }
        // Already shown: nothing new arrived, so the twin guard stays as it is.
        if let rowId, rows.contains(where: { $0.rowId == rowId }) { return true }
        // A message of its own sent since the last reply: the oldest one
        // still waiting for its echo takes it, since echoes come in the
        // order the messages went (two file-only sends both read as no
        // words). The row shows the words alone; a file send's echo leads
        // with its references (#4006).
        // A named bot's note went with it (`keptChatMentionAnnotated`); the
        // row has the words alone.
        let words = OpenChatSync.wordsOnly(BotMentions.strippingAnnotation(MessageNormalizer.resendText(text)))
        let sinceReply = rows.lastIndex(where: { $0.isAssistantReply }).map { $0 + 1 } ?? rows.startIndex
        if let own = rows[sinceReply...].indices.first(where: { index in
            rows[index].role == .user
                && (rowId == nil || rows[index].rowId == nil)
                && OpenChatSync.wordsOnly(BotMentions.strippingAnnotation(MessageNormalizer.resendText(MessageNormalizer.sentText(rows[index])))) == words
        }) {
            if rows[own].rowId == nil, let rowId {
                chat.state.messages[own].rowId = rowId
                besideChatLive.moved(chat)
            }
            return true
        }
        if let anchor, let index = rows.lastIndex(where: { $0.id == anchor }) {
            chat.state.messages.insert(row, at: index + 1)
        } else {
            chat.state.messages.append(row)
        }
        // The announced message is in: the turn has its boundary (issue 4430).
        chat.state.keptTurnElsewhereMessageMissing = false
        besideChatLive.moved(chat)
        return true
    }

    /// Whether a stored page read for a kept chat's turn is that chat's: a
    /// page echoing a session id must echo the chat's own (its stored id or
    /// one of its ids). A chat known only by its runtime id takes whatever
    /// stored id Hermes resolves it to.
    nonisolated static func keptTurnReadIsTheChats(resolved: String?, knownStoredID: String?, chatIDs: Set<String>) -> Bool {
        guard let knownStoredID, let resolved else { return true }
        return chatIDs.union([knownStoredID]).contains(resolved)
    }

    /// A turn began in the pane's chat, or a chat window's, that its
    /// message box didn't send. Hermes announces no message for it (issue
    /// 3553), so it's read from the chat's newest stored rows, as the open
    /// chat reads it (`noteTurnStartedElsewhere(sessionID:)`), and shows as
    /// an announced one would.
    func noteTurnStartedElsewhere(inKeptChat chat: BackgroundChat, sessionID: String) {
        guard let runtime = keptChatRuntime(for: chat) else { return }
        let anchor = chat.state.messages.last?.id
        let knownStoredID = chat.durableSessionID
            ?? conversationIdentityIndex.durableID(forRuntime: sessionID, profile: chat.profile)
        let storedID = knownStoredID ?? sessionID
        let key = ObjectIdentifier(chat.state)
        let read = UUID()
        keptTurnElsewhereReads[key] = read
        chat.state.keptTurnElsewhereMessageMissing = true
        Task { @MainActor [weak self] in
            defer { if self?.keptTurnElsewhereReads[key] == read { self?.keptTurnElsewhereReads[key] = nil } }
            for delay in Self.turnElsewhereMessageReadDelays {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.keptTurnElsewhereReads[key] == read, chat.isRunning, self.isKeptChat(chat) else { return }
                let done: Bool = await self.actAcrossAwaits(onRuntime: runtime) {
                    guard self.isConnected, let client = self.client else { return true }
                    let outcome = await self.foregroundPersistedTailOutcome(
                        sessionId: storedID, profile: chat.profile, using: self.dashboardTicketBridge
                    )
                    guard self.client === client, self.keptTurnElsewhereReads[key] == read,
                          chat.isRunning, self.isKeptChat(chat) else { return true }
                    switch outcome {
                    case .failed:
                        return false
                    case .unavailable, .unsupportedTailContract:
                        return true
                    case .hydrated(let transcript):
                        guard Self.keptTurnReadIsTheChats(
                            resolved: transcript.resolvedSessionId, knownStoredID: knownStoredID, chatIDs: chat.sessionIDs
                        ) else { return true }
                        guard let row = Self.storedMessageStartingTurn(transcript.messages) else { return false }
                        let drawn = self.noteUserMessageInBesideChat(
                            sessionId: sessionID, rowId: row.rowId, text: MessageNormalizer.sentText(row), after: anchor, fromStore: true
                        )
                        if drawn { chat.state.keptTurnElsewhereMessageMissing = false }
                        return drawn
                    }
                }
                if done { return }
            }
        }
    }

    /// Whether the chat on screen can stay beside another: an ordinary
    /// chat, live from Hermes, with rows to show (on screen or on its
    /// kept combined runtime). A Bot Chat, a group room and a saved copy
    /// still opening can't.
    var canKeepChatOnScreenBeside: Bool {
        onChatRuntimeValue(unreachable: false) {
            guard isConnected, activeRoomSurface == nil, offlineChatPresentation == nil,
                  activeBotChatProfile == nil, !messages.isEmpty,
                  let id = activeSessionId, !id.isEmpty else { return false }
            if let farOwner = farChat, farBotChatProfile(in: farOwner.dashboardID) != nil {
                return false
            }
            return botStoreProfile(forSessionIDs: Array(knownSessionIDs(for: id).union([id]))) == nil
        }
    }

    /// Whether a chat's row offers Open Beside: another chat of this
    /// profile or another kept combined dashboard's openable chat, while
    /// the chat on screen can stay beside it.
    func canOpenBeside(_ session: SessionSummary) -> Bool {
        guard canKeepChatOnScreenBeside, !isShowingSavedChatList,
              !isSavedChatRow(session), let active = activeSessionId else { return false }
        if let farDashboard = session.combinedDashboardID, farDashboard != dashboardIDOnScreen {
            guard isInCombinedGroup(farDashboard),
                  let kept = keptDashboardRuntimes[farDashboard], kept.client.isConnected,
                  !isFarBotChat(session, in: farDashboard) else { return false }
            let targetProfile = session.profile ?? "default"
            guard profilesMatch(kept.client.profile ?? "default", targetProfile) || kept.client.canHandOffSocket else {
                return false
            }
            if farChat?.dashboardID == farDashboard,
               profilesMatch(farChat?.profile ?? "default", targetProfile) {
                let open = onChatRuntimeValue(unreachable: Set<String>()) {
                    knownSessionIDs(for: active).union([active])
                }
                return open.isDisjoint(with: session.nestingIDs) && !open.contains(session.id)
            }
            return true
        }
        guard !isOtherProfileRow(session) else { return false }
        if farChat == nil {
            let open = knownSessionIDs(for: active).union([active])
            return open.isDisjoint(with: session.nestingIDs) && !open.contains(session.id)
        }
        return true
    }

    /// Opens `session` and keeps the chat on screen beside it. Where that
    /// chat can't stay beside, the row opens as a tap opens it.
    func openBeside(_ session: SessionSummary) {
        let previous = besideChatIDs
        let previousOwner = besideChatOwner
        guard canOpenBeside(session), keepChatOnScreenBeside() else {
            openListedSession(session)
            return
        }
        let kept = besideChatIDs
        let keptOwner = besideChatOwner
        // The chat that was beside until now gives up its place, unless
        // it's the exact chat opening on that dashboard.
        let previousDashboard = previousOwner?.dashboardID ?? dashboardIDOnScreen
        let openingDashboard = session.combinedDashboardID ?? dashboardIDOnScreen
        if let previous,
           previousDashboard != openingDashboard
            || (previousOwner?.profile ?? runtimeOnScreen.activeProfile) != (session.profile ?? "default")
            || (previous.isDisjoint(with: session.nestingIDs) && !previous.contains(session.id)) {
            letGoOfIdleFollowedChat(
                answering: previous,
                dashboardID: previousDashboard,
                profile: previousOwner?.profile ?? runtimeOnScreen.activeProfile
            )
        }
        if let farDashboard = session.combinedDashboardID, farDashboard != dashboardIDOnScreen {
            guard startFarChatOpen(session, in: farDashboard, onFailure: { [weak self] _ in
                self?.besideChatOpenFailed(kept: kept, owner: keptOwner)
            }) != nil else {
                besideChatOpenFailed(kept: kept, owner: keptOwner)
                openListedSession(session)
                return
            }
            ensureKeptPluginReport(for: farDashboard)
            return
        }
        requestOpenSession(session.id) { [weak self] _ in
            self?.besideChatOpenFailed(kept: kept, owner: keptOwner)
        }
    }

    /// Opens the pane's chat in the chat's own column, and keeps the chat
    /// that was there beside it. A chat that can't stay beside (a Bot
    /// Chat, a group room) gives way: the pane's chat opens and the pane
    /// closes.
    func swapBesideChat() {
        guard let beside = besideChat,
              let target = beside.durableSessionID ?? beside.sessionIDs.sorted().first else { return }
        let targetOwner = besideChatOwner
        if let targetOwner, keptDashboardRuntimes[targetOwner.dashboardID]?.client.isConnected != true { return }
        guard keepChatOnScreenBeside() else {
            // Landing on it lets go of the followed copy, and the pane.
            _ = openKeptChatInMainColumn(target: target, owner: targetOwner, onFailure: nil)
            return
        }
        let kept = besideChatIDs
        let keptOwner = besideChatOwner
        if !openKeptChatInMainColumn(target: target, owner: targetOwner, onFailure: { [weak self] _ in
            self?.besideChatOpenFailed(kept: kept, owner: keptOwner)
        }) {
            besideChatOpenFailed(kept: kept, owner: keptOwner)
        }
    }

    /// Opens a kept chat (beside pane or chat window) in the main column on
    /// its own dashboard runtime. Returns `false` when a far dashboard's
    /// kept runtime cannot open it.
    func openKeptChatInMainColumn(
        target: String,
        owner: FarChatOwner?,
        onFailure: (@MainActor (_ sessionWasNotFound: Bool) -> Void)?
    ) -> Bool {
        if let owner {
            guard let runtime = keptRuntime(owner.dashboardID, on: owner.profile) else { return false }
            seedFarChatList(runtime, from: owner.dashboardID)
            ensureKeptPluginReport(for: owner.dashboardID)
            widgetLaunchCoordinator.supersede()
            act(onRuntime: runtime) {
                _ = requestOpenSession(target, onFailure: onFailure)
            }
            return true
        }
        _ = requestOpenSession(target, onFailure: onFailure)
        return true
    }

    /// Closes the pane. Its chat goes on being followed only while a reply
    /// still runs in it, as any chat left mid-reply.
    func closeBesideChat() {
        guard let ids = besideChatIDs else { return }
        let owner = besideChatOwner
        besideChatIDs = nil
        besideChatOwner = nil
        letGoOfIdleFollowedChat(
            answering: ids,
            dashboardID: owner?.dashboardID ?? dashboardIDOnScreen,
            profile: owner?.profile ?? runtimeOnScreen.activeProfile
        )
    }

    /// The pane closes once its chat is followed no longer: opened in the
    /// chat's own column, deleted, or on a dashboard or profile left.
    func closeBesideChatWithoutItsChat() {
        if besideChatIDs != nil, besideChat == nil {
            besideChatIDs = nil
            besideChatOwner = nil
        }
        // The Work panel's workstream goes back to the list the same way.
        if let workBeside, !workBeside.isOpening, workBesideChat == nil {
            self.workBeside = nil
        }
        // So does the film chat in Studio's Room: the Room offers it again.
        if let studioRoom, !studioRoom.isOpening, studioRoomChat == nil {
            self.studioRoom = nil
        }
        closeChatWindowsWithoutTheirChats()
    }

    /// Follows the chat on screen as the one kept beside, from now: what
    /// comes for it reaches the copy too, and leaving it takes a fresh one.
    /// False when it can't be followed, with the pane as it was.
    func keepChatOnScreenBeside() -> Bool {
        guard canKeepChatOnScreenBeside, let id = activeSessionId,
              let targetRuntime = farChat != nil ? chatOnScreenRuntime : runtimeOnScreen else { return false }
        let ids = act(onRuntime: targetRuntime) { followedSessionIDs(forChatOpenAs: id) }
        let previous = besideChatIDs
        let previousOwner = besideChatOwner
        let owner = farChat
        besideChatIDs = ids
        besideChatOwner = owner
        act(onRuntime: targetRuntime) {
            followChatOnScreen(answering: ids, openAs: id, turnRunning: turnState == .running, staysBeside: true)
        }
        guard besideChat != nil else {
            besideChatIDs = previous
            besideChatOwner = previousOwner
            return false
        }
        return true
    }

    /// The open beside a kept chat failed and left that chat on screen:
    /// it isn't also beside itself.
    private func besideChatOpenFailed(kept: Set<String>?, owner: FarChatOwner?) {
        guard let kept, besideChatIDs == kept, besideChatOwner == owner,
              let active = activeSessionId, farChat == owner else { return }
        let matchesKept = onChatRuntimeValue(unreachable: false) {
            kept.contains(active) || followedSessionIDs(forChatOpenAs: active) == kept
        }
        guard matchesKept else { return }
        let ownerDashboard = owner?.dashboardID ?? dashboardIDOnScreen
        let ownerProfile = owner?.profile ?? runtimeOnScreen.activeProfile
        besideChatIDs = nil
        besideChatOwner = nil
        backgroundChats.removeAll {
            $0.dashboardID == ownerDashboard && $0.profile == ownerProfile && !$0.sessionIDs.isDisjoint(with: kept)
                && !isWorkBesideChat($0)
                && !isStudioRoomChat(dashboardID: $0.dashboardID, profile: $0.profile, answering: $0.sessionIDs)
        }
    }

    /// Lets go of the copy answering `ids` once no reply runs in it. A copy
    /// the Work panel adopted stays followed: a chat window or the pane that
    /// held it closing doesn't take it from the panel, which would otherwise
    /// sit on its opening spinner (Yelan audit, issue 3815). Closing the
    /// panel lets it go (`closeWorkBeside` clears `workBeside` first). The
    /// film chat in Studio's Room stays the same way (`closeStudioRoomChat`).
    func letGoOfIdleFollowedChat(answering ids: Set<String>, dashboardID: UUID? = nil, profile: String? = nil) {
        let targetDashboard = dashboardID ?? activeDashboardID
        func goes(_ chat: BackgroundChat) -> Bool {
            chat.dashboardID == targetDashboard
                && (profile == nil || chat.profile == profile)
                && !chat.sessionIDs.isDisjoint(with: ids)
                && !chat.isRunning
                && !isWorkBesideChat(chat)
                && !isStudioRoomChat(dashboardID: chat.dashboardID, profile: chat.profile, answering: chat.sessionIDs)
        }
        // Words a failed send put back in the pane's composer that it hadn't
        // taken yet go to the chat's draft, as when the pane went mid-send.
        for chat in backgroundChats where goes(chat) && !chat.state.composerRestoreRequests.isEmpty {
            composerRestoreRequests.append(contentsOf: chat.state.composerRestoreRequests)
            chat.state.composerRestoreRequests.removeAll()
        }
        backgroundChats.removeAll(where: goes)
    }

    private func isWorkBesideChat(_ chat: BackgroundChat) -> Bool {
        isWorkBesideChat(dashboardID: chat.dashboardID, profile: chat.profile, answering: chat.sessionIDs)
    }
}
