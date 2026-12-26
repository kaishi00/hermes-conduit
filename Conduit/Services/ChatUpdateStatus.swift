import Foundation

enum ChatUpdateStatus: Equatable {
    case hidden, checking, confirmed, failed, restoreFailed, offline

    /// The existing restore pill and offline banner already explain those failures.
    var showsGlyph: Bool { self == .checking || self == .confirmed || self == .failed }

    static func resolve(
        reportedFailure: Self? = nil,
        hasOtherStatus: Bool = false,
        checking: Bool = false,
        stale: Bool = false,
        confirmedUntil: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) -> Self {
        if let reportedFailure { return reportedFailure }
        if hasOtherStatus { return .hidden }
        if checking { return .checking }
        if stale { return .failed }
        if let confirmedUntil, now < confirmedUntil { return .confirmed }
        return .hidden
    }

    struct Read {
        let dashboard: UUID?
        let conversation: ChatScrollSessionKey
        private let expiresAt: ContinuousClock.Instant

        init(dashboard: UUID?, conversation: ChatScrollSessionKey, now: ContinuousClock.Instant = ContinuousClock.now) {
            self.dashboard = dashboard
            self.conversation = conversation
            expiresAt = now + .seconds(3)
        }

        func deadline(dashboard: UUID?, conversation: ChatScrollSessionKey) -> ContinuousClock.Instant? {
            guard self.dashboard == dashboard, self.conversation == conversation else { return nil }
            return expiresAt
        }
    }

    struct TailCheck {
        let dashboard: UUID?
        let conversation: ChatScrollSessionKey
        let viewportGeneration: UInt64
        let clientEpoch: UUID
        let reconciliationToken: UUID?
    }
}

extension AppState {
    func chatUpdateIsChecking(conversation: ChatScrollSessionKey?) -> Bool {
        guard let conversation,
              conversation == (savedCopyScrollSessionKey ?? activeChatScrollSessionIdentity.canonicalSessionKey) else { return false }
        let copy = showsOfflineChatCopy ? offlineChatPresentation : nil
        if let copy, copy.dashboardID != composerOwnerDashboardID { return false }
        if chatIsRecoveringConnection, copy != nil || turnState == .reconnecting { return true }
        let hasMatchingTailCheck = chatOnScreen.chatUpdateTailChecks.values.contains { check in
            check.dashboard == composerOwnerDashboardID && check.conversation == conversation
                && check.viewportGeneration == chatViewportTransitionGeneration && check.clientEpoch == activeClientEpoch
                && (check.reconciliationToken == nil || check.reconciliationToken == reconciliation?.token)
        }
        if hasMatchingTailCheck { return true }

        // An any-session boundary also buffers events for an observation-only
        // runtime probe. Only reconcile's addressed resume reads the transcript.
        guard let reconciliation, !reconciliation.acceptsAnySession,
              reconciliation.token == chatOnScreen.reconciliationToken else { return false }
        let requested = reconciliation.requestedSessionId
        if let copy { return copy.chatSessionIDs.contains(requested) }
        guard let activeSessionId else { return false }
        return activeSessionId == requested || chatOwnSessionIDs(for: activeSessionId).contains(requested)
    }

    /// Show activity only for the bounded read, not for its caller's entire
    /// submit or foreground transaction. Overlapping reads each own a mark.
    func readChatUpdateTail(
        sessionId: String,
        profile: String,
        using bridge: DashboardTicketBridge?,
        reconciliationToken: UUID? = nil
    ) async -> ForegroundPersistedTailOutcome {
        let chat = shownChat
        guard chat === chatOnScreen, !Task.isCancelled,
              bridge != nil || chatResumeLifecycleOperations.persistedTranscript != nil,
              let conversation = activeChatScrollSessionIdentity.canonicalSessionKey else {
            return await foregroundPersistedTailOutcome(sessionId: sessionId, profile: profile, using: bridge)
        }
        let id = UUID()
        chat.chatUpdateTailChecks[id] = .init(
            dashboard: composerOwnerDashboardID, conversation: conversation,
            viewportGeneration: chatViewportTransitionGeneration, clientEpoch: activeClientEpoch,
            reconciliationToken: reconciliationToken
        )
        let clear: @MainActor @Sendable () -> Void = {
            if chat.chatUpdateTailChecks[id] != nil { chat.chatUpdateTailChecks.removeValue(forKey: id) }
        }
        defer { clear() }
        return await withTaskCancellationHandler {
            await foregroundPersistedTailOutcome(sessionId: sessionId, profile: profile, using: bridge)
        } onCancel: {
            Task { @MainActor in clear() }
        }
    }

    /// Presentation only. Call at an existing authoritative transcript verdict,
    /// never when a transport or liveness check alone succeeds.
    func noteChatUpdateRead() {
        guard let key = activeChatScrollSessionIdentity.canonicalSessionKey else { return }
        shownChat.chatUpdateRead = .init(dashboard: composerOwnerDashboardID, conversation: key)
    }
}
