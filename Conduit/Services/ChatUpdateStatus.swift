import Foundation
import Observation

/// What the open chat says about reading its newest messages. A chat that
/// is up to date says nothing, and neither does a read that lands quickly.
enum ChatUpdateStatus: Equatable {
    case hidden, checking, failed
}

/// What is true of the chat on screen right now.
struct ChatUpdateFacts: Equatable {
    struct Chat: Equatable {
        let dashboard: UUID?
        let conversation: ChatScrollSessionKey
    }

    /// Nil while something else on screen already speaks for the chat (a
    /// running turn, no connection, a restore that failed, another chat on
    /// its way in), or while the chat isn't what the user is looking at.
    var chat: Chat?
    var checking = false
    var failed = false
}

/// Turns the facts into what shows, so that only a slow read is seen.
struct ChatUpdateGate {
    /// How long a read runs before it's shown.
    static let delay: Duration = .milliseconds(800)
    /// A check can take several reads: a pause this short between two
    /// neither hides the mark nor starts the wait over.
    static let bridge: Duration = .milliseconds(200)

    private(set) var status = ChatUpdateStatus.hidden
    private(set) var chat: ChatUpdateFacts.Chat?
    private var checkingSince: ContinuousClock.Instant?
    private var endedAt: ContinuousClock.Instant?

    /// Takes the facts as they are at `now`. Answers how long until the same
    /// facts would show something else, or nil when they won't.
    mutating func step(_ facts: ChatUpdateFacts, now: ContinuousClock.Instant) -> Duration? {
        if facts.chat != chat {
            self = ChatUpdateGate()
            chat = facts.chat
        }
        guard chat != nil else { return nil }
        // A warning stays through its own retry, which it shows itself.
        if status == .failed, facts.failed { return nil }
        if status == .failed { status = .hidden }
        if facts.checking {
            // The timer that ends a check can run late: past its pause, this
            // is the next one, with a wait of its own.
            if let endedAt, now - endedAt >= Self.bridge {
                checkingSince = nil
                status = .hidden
            }
            endedAt = nil
            let since = checkingSince ?? now
            checkingSince = since
            let left = Self.delay - (now - since)
            guard left <= .zero else { return left }
            status = .checking
            return nil
        }
        guard facts.failed || checkingSince != nil else { return nil }
        let ended = endedAt ?? now
        endedAt = ended
        let left = Self.bridge - (now - ended)
        guard left <= .zero else { return left }
        checkingSince = nil
        endedAt = nil
        status = facts.failed ? .failed : .hidden
        return nil
    }
}

/// The gate on the clock, for the views that draw what it says.
@MainActor
@Observable
final class ChatUpdateDisplay {
    private var status = ChatUpdateStatus.hidden
    private var chat: ChatUpdateFacts.Chat?
    @ObservationIgnored private var gate = ChatUpdateGate()

    /// Never what was said for another chat, even in the frame that moves to
    /// this one.
    func status(for facts: ChatUpdateFacts) -> ChatUpdateStatus {
        facts.chat != nil && facts.chat == chat ? status : .hidden
    }

    /// Follows these facts until they change, which cancels the task.
    func follow(_ facts: ChatUpdateFacts) async {
        while !Task.isCancelled {
            let wait = gate.step(facts, now: ContinuousClock.now)
            if chat != gate.chat { chat = gate.chat }
            if status != gate.status { status = gate.status }
            guard let wait else { return }
            try? await Task.sleep(for: wait, tolerance: .zero)
        }
    }
}

/// One read of the open chat's messages while it runs.
struct ChatUpdateCheck {
    let chat: ChatUpdateFacts.Chat
    let viewportGeneration: UInt64
    let clientEpoch: UUID
    let reconciliationToken: UUID?
}

extension AppState {
    /// Whether the chat drawn is being read now. A connection coming back
    /// isn't that: the header says Reconnecting, and the read after it counts.
    func chatUpdateIsChecking(conversation: ChatScrollSessionKey?) -> Bool {
        // A far chat's reads carry its own dashboard's connection.
        onChatRuntimeValue(unreachable: false) { isCheckingChatOnScreen(conversation: conversation) }
    }

    private func isCheckingChatOnScreen(conversation: ChatScrollSessionKey?) -> Bool {
        guard let conversation,
              conversation == (savedCopyScrollSessionKey ?? activeChatScrollSessionIdentity.canonicalSessionKey) else { return false }
        let copy = showsOfflineChatCopy ? offlineChatPresentation : nil
        if let copy, copy.dashboardID != composerOwnerDashboardID { return false }
        let hasMatchingCheck = chatOnScreen.chatUpdateChecks.values.contains { check in
            check.chat.dashboard == composerOwnerDashboardID && check.chat.conversation == conversation
                && check.viewportGeneration == chatViewportTransitionGeneration && check.clientEpoch == activeClientEpoch
                && (check.reconciliationToken == nil || check.reconciliationToken == reconciliation?.token)
        }
        if hasMatchingCheck { return true }

        // An any-session boundary also buffers events for an observation-only
        // runtime probe. Only reconcile's addressed resume reads the transcript.
        guard let reconciliation, !reconciliation.acceptsAnySession,
              reconciliation.token == chatOnScreen.reconciliationToken else { return false }
        let requested = reconciliation.requestedSessionId
        if let copy { return copy.chatSessionIDs.contains(requested) }
        guard let activeSessionId else { return false }
        return activeSessionId == requested || chatOwnSessionIDs(for: activeSessionId).contains(requested)
    }

    /// Notes a read of the open chat, for its mark. Overlapping reads each
    /// have their own. Answers what ends it; ending it twice does nothing.
    func beginChatUpdateCheck(reconciliationToken: UUID? = nil) -> @MainActor @Sendable () -> Void {
        let chat = shownChat
        guard chat === chatOnScreen, !Task.isCancelled,
              let conversation = activeChatScrollSessionIdentity.canonicalSessionKey else { return {} }
        let id = UUID()
        chat.chatUpdateChecks[id] = ChatUpdateCheck(
            chat: .init(dashboard: composerOwnerDashboardID, conversation: conversation),
            viewportGeneration: chatViewportTransitionGeneration, clientEpoch: activeClientEpoch,
            reconciliationToken: reconciliationToken
        )
        return {
            if chat.chatUpdateChecks[id] != nil { chat.chatUpdateChecks.removeValue(forKey: id) }
        }
    }

    /// The bounded read of the open chat's newest rows, with its mark. Only
    /// the read: not its caller's whole submit or foreground transaction.
    func readChatUpdateTail(
        sessionId: String,
        profile: String,
        using bridge: DashboardTicketBridge?,
        reconciliationToken: UUID? = nil
    ) async -> ForegroundPersistedTailOutcome {
        guard bridge != nil || chatResumeLifecycleOperations.persistedTranscript != nil else {
            return await foregroundPersistedTailOutcome(sessionId: sessionId, profile: profile, using: bridge)
        }
        let end = beginChatUpdateCheck(reconciliationToken: reconciliationToken)
        defer { end() }
        return await withTaskCancellationHandler {
            await foregroundPersistedTailOutcome(sessionId: sessionId, profile: profile, using: bridge)
        } onCancel: {
            Task { @MainActor in end() }
        }
    }

    /// Retry on "Couldn't check for new messages". It only reads: the newest
    /// rows first, and the whole chat again where those can't tell and Hermes
    /// says nothing runs in it. Nothing is sent, and a draft or a waiting
    /// message stays as it is.
    func retryChatUpdateCheck() {
        guard let sessionID = activeSessionId, !sessionID.isEmpty,
              !chatOnScreenIsBusy, !activeChatRepliesElsewhere else { return }
        // A far chat is read whole, on its own dashboard's runtime, as its
        // Refresh does; not over a turn begun elsewhere, whose stream the
        // resume would take.
        guard chatOnScreenIsInScope, turnState == .idle else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if await self.onChatRuntime(unreachable: (), { await self.refreshIfIdleOnServer(sessionID) }) == nil {
                    await self.refreshIfIdleOnServer(sessionID)
                }
            }
            return
        }
        guard openChatSyncRead == nil, reconciliation == nil, !isChatRefreshing else { return }
        readOpenChatAgain(sessionID: sessionID)
    }

    func refreshIfIdleOnServer(_ sessionID: String) async {
        guard await openChatIsIdleOnServer(sessionID) else { return }
        await refreshActiveSession()
    }

    /// Whether the chat drawn is being refreshed or resumed, whatever for.
    var chatOnScreenIsBeingRead: Bool {
        onChatRuntimeValue(unreachable: false) { isChatRefreshing || reconciliation != nil }
    }
}
