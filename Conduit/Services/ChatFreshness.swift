//
//  ChatFreshness.swift
//  Conduit
//
//  What the open chat can truthfully say about its rows: still being
//  checked against Hermes, just confirmed current, or possibly behind. A
//  pure decision over facts AppState already tracks, so it is testable
//  without a view and cannot disagree with the rest of the app about
//  whether a chat is "opening".
//
//  It never claims more than Conduit knows. "Up to date" is said only for
//  a moment after an authoritative read proved the rows current; after
//  that the line goes quiet instead of aging into a promise nobody is
//  keeping.
//

import Foundation

enum ChatFreshness: Equatable {
    /// Nothing to add: the chat is settled, empty, offline (its own banner
    /// speaks), or failed (its error speaks).
    case hidden
    /// Rows are on screen, and Hermes hasn't yet confirmed they're the
    /// newest: a saved copy while the chat opens, or a read in flight.
    case checking
    /// An authoritative read just proved the rows current.
    case upToDate
    /// A read that should have settled this failed or was skipped, so rows
    /// may be behind Hermes. The one state that says so in words and offers
    /// a retry.
    case couldNotCheck
    /// Opening the chat failed for now (Hermes was slow or dropped the
    /// read) while its saved rows are on screen. Says so, and offers to
    /// try again, rather than leaving the chat.
    case couldNotRestore

    /// One that stays until something succeeds, with a Retry.
    var isFailure: Bool { self == .couldNotCheck || self == .couldNotRestore }

    struct Inputs: Equatable {
        /// The chat has at least one row to show.
        var hasRows: Bool
        /// The offline banner is up: Hermes can't be reached and the saved
        /// copy is the chat. It already says so.
        var offlineBannerShown: Bool
        /// The chat's open failed and its error is up.
        var openFailed: Bool
        /// That failure can pass on another try (not a chat Hermes no
        /// longer has, a refusal, or a Kanban worker's).
        var openFailedRetryable: Bool
        /// The live chat is synchronizing or reconnecting, or a reconcile
        /// is in flight.
        var isSynchronizing: Bool
        /// The rows on screen are a saved copy, while Hermes is reachable.
        var savedCopyOnScreen: Bool
        /// A turn is running: its own working, thinking and streaming rows
        /// already say Hermes is busy at the end of the transcript.
        var liveTurnRunning: Bool
        /// `transcriptFreshnessIsStale`: a freshness read failed, or a
        /// resume was too large for the whole transcript.
        var isStale: Bool
        /// When an authoritative read last proved this chat's rows current.
        var confirmedAt: Date?

        init(
            hasRows: Bool,
            offlineBannerShown: Bool = false,
            openFailed: Bool = false,
            openFailedRetryable: Bool = false,
            isSynchronizing: Bool = false,
            savedCopyOnScreen: Bool = false,
            liveTurnRunning: Bool = false,
            isStale: Bool = false,
            confirmedAt: Date? = nil
        ) {
            self.hasRows = hasRows
            self.offlineBannerShown = offlineBannerShown
            self.openFailed = openFailed
            self.openFailedRetryable = openFailedRetryable
            self.isSynchronizing = isSynchronizing
            self.savedCopyOnScreen = savedCopyOnScreen
            self.liveTurnRunning = liveTurnRunning
            self.isStale = isStale
            self.confirmedAt = confirmedAt
        }
    }

    /// How long "Up to date" stays after a confirmation.
    static let confirmationLinger: TimeInterval = 3

    /// How much of that is left for a proof made at `confirmedAt`, or nil
    /// when there is none to tell of.
    static func confirmationRemaining(since confirmedAt: Date?, now: Date = Date()) -> TimeInterval? {
        guard let confirmedAt else { return nil }
        let age = now.timeIntervalSince(confirmedAt)
        // A confirmation stamped in the future is a clock step, not proof.
        guard age >= 0, age < confirmationLinger else { return nil }
        return confirmationLinger - age
    }

    /// What rings the jump-to-latest button while the transcript's end is
    /// off screen.
    enum Outline: Equatable {
        case none
        /// The turning arc of a check in flight.
        case arc
        case success
        case failure

        /// How strongly `result`'s colour is drawn: never another's.
        func opacity(of result: Outline, progress: Double) -> Double {
            self == result ? progress : 0
        }
    }

    var outline: Outline {
        switch self {
        case .hidden: .none
        case .checking: .arc
        case .upToDate: .success
        case .couldNotCheck, .couldNotRestore: .failure
        }
    }

    /// The part of the circle the arc covers.
    static let arcLength: Double = 0.28
    /// How long the arc takes to close into the result's full outline.
    static let outlineGrowth: TimeInterval = 0.55

    /// How far along the growth is after `elapsed`, eased out, 0 to 1.
    static func outlineProgress(elapsed: TimeInterval) -> Double {
        let t = min(max(elapsed / outlineGrowth, 0), 1)
        return 1 - (1 - t) * (1 - t)
    }

    /// The part of the circle drawn that far along: the arc's at 0.
    static func outlineLength(progress: Double) -> Double {
        arcLength + (1 - arcLength) * progress
    }

    static func resolve(_ input: Inputs, now: Date = Date()) -> ChatFreshness {
        // A chat with nothing on screen has its own opening and empty
        // states; a banner or an error already says what's wrong, and a
        // running turn draws its own working row at the transcript's end.
        guard input.hasRows, !input.offlineBannerShown, !input.liveTurnRunning else { return .hidden }
        // A failed open with rows to keep says so with a Retry when trying
        // again can help; any other failure has its own error up.
        if input.openFailed { return input.openFailedRetryable ? .couldNotRestore : .hidden }
        if input.isSynchronizing || input.savedCopyOnScreen { return .checking }
        if input.isStale { return .couldNotCheck }
        if confirmationRemaining(since: input.confirmedAt, now: now) != nil { return .upToDate }
        return .hidden
    }
}

/// What the open chat's freshness shows now, after pacing, and whose it is:
/// another chat's never shows on this one, not even for a frame.
struct ChatFreshnessShown: Equatable {
    var conversation = ""
    var state: ChatFreshness = .hidden

    func state(for conversation: String) -> ChatFreshness {
        self.conversation == conversation ? state : .hidden
    }
}
