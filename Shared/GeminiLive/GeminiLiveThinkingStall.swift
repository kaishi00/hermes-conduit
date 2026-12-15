//
//  GeminiLiveThinkingStall.swift
//  Conduit and the Conduit Watch app
//
//  Gemini 4 Live with a thinking level can stop calling functions: it
//  says "checking…" again and again (a turnComplete each time while
//  interactionStatus stays IN_PROGRESS) and never sends a toolCall, so
//  nothing reaches Hermes. Google's forum has it on Free Tier keys
//  (discuss.ai.google.dev "gemini-4-live fails to emit toolCall with
//  NON_BLOCKING when thinkingLevel is LOW/MEDIUM/HIGH", 2026-12-10), and
//  issue 4588 saw it on every call while fast mode handed off each time.
//  A session that sees it goes on without thinking, and calls on the same
//  model start without it for a day, so the next one doesn't stall first.
//

import Foundation

enum GeminiLiveThinkingStall {
    /// Fillers in one stretch of background work, without a function
    /// call, that mean thinking stalled. One "let me check" before an
    /// answer is normal; the stall repeats them every 15 to 18 s.
    static let fillers = 2
    /// How long calls on the model start without thinking after a stall.
    static let remembered: TimeInterval = 24 * 60 * 60

    private static let defaultsKey = "geminiLive.thinkingStalledAt"

    /// When thinking last stalled on `model`, by model name.
    @MainActor
    final class Memory {
        static let shared = Memory()

        private let defaults: UserDefaults?
        private var stalls: [String: Date]

        /// nil defaults keep it in memory only (tests).
        init(defaults: UserDefaults? = .standard) {
            self.defaults = defaults
            let stored = defaults?.dictionary(forKey: GeminiLiveThinkingStall.defaultsKey) as? [String: Double] ?? [:]
            stalls = stored.mapValues { Date(timeIntervalSince1970: $0) }
        }

        func stalledRecently(_ model: String, now: Date = Date()) -> Bool {
            guard let at = stalls[Self.key(model)] else { return false }
            return now.timeIntervalSince(at) < GeminiLiveThinkingStall.remembered
        }

        func noteStall(_ model: String, now: Date = Date()) {
            // Stalls past the day are forgotten, so the store keeps no stale models.
            stalls = stalls.filter { now.timeIntervalSince($0.value) < GeminiLiveThinkingStall.remembered }
            stalls[Self.key(model)] = now
            defaults?.set(stalls.mapValues(\.timeIntervalSince1970), forKey: GeminiLiveThinkingStall.defaultsKey)
        }

        /// A stall that wasn't one after all: the model called a function
        /// before the fresh session took over.
        func clear(_ model: String) {
            stalls[Self.key(model)] = nil
            defaults?.set(stalls.mapValues(\.timeIntervalSince1970), forKey: GeminiLiveThinkingStall.defaultsKey)
        }

        /// `models/gemini-4-live` and `gemini-4-live` are one model.
        private static func key(_ model: String) -> String {
            let name = model.lowercased()
            return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
        }
    }
}
