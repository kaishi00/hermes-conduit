//
//  WatchGuestMicrophone.swift
//  Conduit and the Conduit Watch app
//
//  What a guest's Live call sends of what the Watch's microphone heard
//  (WatchGuestCallSound): in batches, and nothing heard before it was last
//  told to forget. The microphone hands each buffer over a moment after it
//  was recorded, so one recorded while muted can arrive once the call is
//  unmuted: when it was recorded decides, not when it came.
//

import Foundation

struct WatchGuestMicrophone {
    let sampleRate: Double
    /// This many samples go at a time.
    let batch: Int
    /// A buffer's time is taken when the microphone hands it over, a little after its last sample. One
    /// that seems to begin this soon after the boundary may have begun before it.
    static let slack: TimeInterval = 0.03

    private var pending: [Int16] = []
    private var from: TimeInterval = -.infinity

    init(sampleRate: Double, batch: Int) {
        self.sampleRate = sampleRate
        self.batch = batch
    }

    /// Muted, unmuted, or on a new link: nothing heard until now goes out.
    mutating func forget(at now: TimeInterval) {
        pending = []
        from = now + Self.slack
    }

    /// The voice is speaking: what waits is dropped.
    mutating func drop() { pending = [] }

    /// The next batch to send, once there is one. A buffer that began before the boundary is dropped whole.
    mutating func heard(_ samples: [Int16], endingAt end: TimeInterval) -> [Int16]? {
        guard end - Double(samples.count) / sampleRate >= from else { return nil }
        pending.append(contentsOf: samples)
        guard pending.count >= batch else { return nil }
        defer { pending = [] }
        return pending
    }
}
