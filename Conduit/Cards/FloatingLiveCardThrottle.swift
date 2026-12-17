//
//  FloatingLiveCardThrottle.swift
//  Conduit
//
//  Rate-limits Picture in Picture pixel-buffer renders for a floating live
//  card (hermes-conduit#4702), following the same pure, time-injected pattern
//  as LiveActivityUpdateThrottle so rapid agent updates coalesce cleanly
//  without draining battery and tests need no AVKit or timers.
//

import Foundation

struct FloatingLiveCardThrottle {
    /// Minimum time between routine PiP frame renders.
    static let defaultInterval: TimeInterval = 1.0

    enum Decision: Equatable {
        /// Render and enqueue the frame immediately.
        case now
        /// Coalesce until this date, then render the newest held card.
        case at(Date)
    }

    let interval: TimeInterval
    private var lastRenderedAt: Date?
    private var hasPending = false

    init(interval: TimeInterval = Self.defaultInterval) {
        self.interval = max(0, interval)
    }

    /// Offers a new live card update at `now`. Urgent transitions (such as a
    /// status finishing or hitting a problem, or resuming from pause) render
    /// immediately; rapid intermediate updates coalesce until `interval` passes.
    mutating func offer(at now: Date, urgent: Bool = false) -> Decision {
        guard let last = lastRenderedAt else {
            lastRenderedAt = now
            hasPending = false
            return .now
        }
        let next = last.addingTimeInterval(interval)
        if urgent || now >= next {
            lastRenderedAt = now
            hasPending = false
            return .now
        }
        hasPending = true
        return .at(next)
    }

    /// Returns true when a held update is ready to render at `now`, advancing
    /// the throttle window.
    mutating func consumeDue(at now: Date) -> Bool {
        guard hasPending else { return false }
        if let last = lastRenderedAt, now < last.addingTimeInterval(interval) {
            return false
        }
        lastRenderedAt = now
        hasPending = false
        return true
    }

    /// Marks a held update rendered after a monotonic sleep elapsed, so a
    /// backward wall-clock adjustment cannot strand the latest frame.
    mutating func markRendered(at now: Date) {
        lastRenderedAt = now
        hasPending = false
    }

    var holdsPending: Bool { hasPending }

    mutating func reset() {
        lastRenderedAt = nil
        hasPending = false
    }

    /// Whether a live card transition should bypass throttling (e.g. a status
    /// reaching done or problem).
    static func isUrgent(from previous: RichCard?, to next: RichCard) -> Bool {
        guard let previous else { return true }
        if let nextPhase = next.status?.phase, nextPhase != previous.status?.phase {
            return nextPhase == .done || nextPhase == .problem
        }
        return false
    }
}
