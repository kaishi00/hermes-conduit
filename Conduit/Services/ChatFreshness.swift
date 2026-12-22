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
    /// may be behind Hermes.
    case mayBeOutOfDate

    struct Inputs: Equatable {
        /// The chat has at least one row to show.
        var hasRows: Bool
        /// The offline banner is up: Hermes can't be reached and the saved
        /// copy is the chat. It already says so.
        var offlineBannerShown: Bool
        /// The chat's open failed and its error is up.
        var openFailed: Bool
        /// The live chat is synchronizing or reconnecting, or a reconcile
        /// is in flight.
        var isSynchronizing: Bool
        /// The rows on screen are a saved copy, while Hermes is reachable.
        var savedCopyOnScreen: Bool
        /// `transcriptFreshnessIsStale`: a freshness read failed, or a
        /// resume was too large for the whole transcript.
        var isStale: Bool
        /// When an authoritative read last proved this chat's rows current.
        var confirmedAt: Date?

        init(
            hasRows: Bool,
            offlineBannerShown: Bool = false,
            openFailed: Bool = false,
            isSynchronizing: Bool = false,
            savedCopyOnScreen: Bool = false,
            isStale: Bool = false,
            confirmedAt: Date? = nil
        ) {
            self.hasRows = hasRows
            self.offlineBannerShown = offlineBannerShown
            self.openFailed = openFailed
            self.isSynchronizing = isSynchronizing
            self.savedCopyOnScreen = savedCopyOnScreen
            self.isStale = isStale
            self.confirmedAt = confirmedAt
        }
    }

    /// How long "Up to date" stays after a confirmation.
    static let confirmationLinger: TimeInterval = 4

    static func resolve(_ input: Inputs, now: Date = Date()) -> ChatFreshness {
        // A chat with nothing on screen has its own opening and empty
        // states; a banner or an error already says what's wrong.
        guard input.hasRows, !input.offlineBannerShown, !input.openFailed else { return .hidden }
        if input.isSynchronizing || input.savedCopyOnScreen { return .checking }
        if input.isStale { return .mayBeOutOfDate }
        if let confirmedAt = input.confirmedAt {
            let age = now.timeIntervalSince(confirmedAt)
            // A confirmation stamped in the future is a clock step, not
            // proof; say nothing.
            if age >= 0, age < confirmationLinger { return .upToDate }
        }
        return .hidden
    }
}
