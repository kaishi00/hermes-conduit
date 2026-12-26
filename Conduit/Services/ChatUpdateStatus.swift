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
}

extension AppState {
    /// Presentation only. Call at an existing authoritative transcript verdict,
    /// never when a transport or liveness check alone succeeds.
    func noteChatUpdateRead() {
        guard let key = activeChatScrollSessionIdentity.canonicalSessionKey else { return }
        shownChat.chatUpdateRead = .init(dashboard: composerOwnerDashboardID, conversation: key)
    }
}
