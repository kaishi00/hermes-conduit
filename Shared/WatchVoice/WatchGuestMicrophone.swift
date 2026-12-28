//
//  WatchGuestMicrophone.swift
//  Conduit and the Conduit Watch app
//
//  What a guest's Live call sends of what the Watch's microphone heard
//  (WatchGuestCallSound): in batches, and nothing heard before it was last
//  told to forget. The microphone can hand a buffer over well after it was
//  recorded, so one recorded while muted can arrive once the call is
//  unmuted: when it was recorded decides. A buffer whose age isn't known
//  never goes out on its hand-over time alone; a fresh tap on the
//  microphone settles it, since nothing it hands over is older than it.
//

import Foundation

struct WatchGuestMicrophone {
    /// What's known of when a buffer was recorded.
    struct Recorded: Equatable {
        /// Its first sample, by the microphone's own clock. Nil without one.
        var start: TimeInterval?
        var handedOver: TimeInterval
        /// Nothing from the tap it came through was recorded before this.
        var tapSince: TimeInterval

        /// The earliest it can have begun.
        fileprivate var noEarlierThan: TimeInterval { max(knownStart ?? -.infinity, tapSince) }
        /// A start after the hand-over is no start.
        fileprivate var knownStart: TimeInterval? { start.flatMap { $0 <= handedOver ? $0 : nil } }
    }

    enum Heard: Equatable {
        /// Kept until there's a batch.
        case waits
        case sends([Int16])
        /// `freshTap`: what comes through this tap may never be known to be new, so the next needs another.
        case dropped(freshTap: Bool)
    }

    /// This many samples go at a time.
    let batch: Int
    /// The clocks agree only so far: one that seems to begin this soon after the boundary may have begun before it.
    static let slack: TimeInterval = 0.03
    /// Buffers with a time still too old this long after the boundary: late ones, or a clock that's wrong.
    static let patience: TimeInterval = 0.5

    private var pending: [Int16] = []
    private var from: TimeInterval = -.infinity

    init(batch: Int) { self.batch = batch }

    /// Muted, unmuted, or on a new link: nothing heard until now goes out.
    mutating func forget(at now: TimeInterval) {
        pending = []
        from = now + Self.slack
    }

    /// The voice is speaking: what waits is dropped.
    mutating func drop() { pending = [] }

    /// `tapWouldBeSince`: what `tapSince` would be for a tap made now.
    mutating func heard(_ samples: [Int16], _ recorded: Recorded, tapWouldBeSince: TimeInterval) -> Heard {
        // One that began before the boundary, or may have, is dropped whole.
        guard recorded.noEarlierThan >= from else {
            let settled = recorded.knownStart != nil && recorded.handedOver < from + Self.patience
            return .dropped(freshTap: !settled && tapWouldBeSince >= from)
        }
        pending.append(contentsOf: samples)
        guard pending.count >= batch else { return .waits }
        defer { pending = [] }
        return .sends(pending)
    }
}
