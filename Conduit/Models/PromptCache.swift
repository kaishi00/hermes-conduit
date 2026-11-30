//
//  PromptCache.swift
//  Conduit
//
//  Whether the open chat's prompt cache is live or cold, after Hermes' own
//  status bar (hermes-agent#161103): while it's live the next message reuses
//  the provider's cached prompt, so it costs less and starts faster; cold,
//  the whole prompt is processed again. Hermes sends the deadline (epoch
//  seconds) and each viewer judges it on its own clock: on every
//  `session.usage` frame (each model call, and each idle keep-alive, which
//  moves it on), and in a resume's or `session.info`'s `usage`. A model
//  switch, compaction or `/new` sends 0, cold at once. Only hosts on the
//  Hermes gateway newer than v0.23.5 send it; elsewhere the window is
//  unknown and the Context sheet says nothing.
//

import Foundation

/// A usage tick's context window: how full it is.
struct ContextReading: Equatable {
    let percent: Double
    let used: Int
    let max: Int
}

/// What a frame says about the deadline: a new one, unknown now, or nothing.
enum PromptCacheReading: Equatable {
    case until(Double)
    case unknown
    case unchanged

    /// Reads a `session.usage` payload, or a snapshot's (pass its `usage`
    /// as the frame's). Hermes sends the deadline only while the window is
    /// known, so a complete usage view (one with `calls`, as every builder
    /// sends) without it means the window is unknown now; a partial frame
    /// changes nothing. Same rule as Hermes' `mergeUsage`.
    init(frame: [String: AnyCodable]?) {
        if let at = frame?["prompt_cache_warm_until"]?.doubleValue, at.isFinite {
            self = .until(max(0, at))
            return
        }
        guard let usage = frame?["usage"]?.objectValue else {
            self = .unchanged
            return
        }
        if let at = usage["cache_warm_until"]?.doubleValue, at.isFinite {
            self = .until(max(0, at))
        } else {
            self = usage["calls"] != nil ? .unknown : .unchanged
        }
    }

    /// The chat's deadline after this reading: nil while unknown.
    func applied(to previous: Double?) -> Double? {
        switch self {
        case .until(let at): return at
        case .unknown: return nil
        case .unchanged: return previous
        }
    }
}

enum PromptCacheState {
    /// True while the cache is live at `now`, false at or after its deadline
    /// (0 included), nil while unknown.
    static func isLive(_ warmUntil: Double?, now: Date = Date()) -> Bool? {
        guard let warmUntil, warmUntil.isFinite else { return nil }
        return now.timeIntervalSince1970 < warmUntil
    }

    /// Whole minutes left ("4 min", "1 hr, 5 min"), and "<1 min" in the last
    /// one: Hermes' rule, in the App Language.
    static func timeLeft(_ warmUntil: Double, now: Date = Date()) -> String {
        // Clamped as a Double: Int() traps on a huge value.
        let remaining = Int(min(max(0, warmUntil - now.timeIntervalSince1970), 365 * 86_400))
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        var calendar = Calendar.current
        calendar.locale = AppLocalization.formattingLocale
        formatter.calendar = calendar
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = [.hour, .minute]
        guard remaining >= 60 else { return "<" + (formatter.string(from: 60) ?? "1m") }
        return formatter.string(from: TimeInterval(remaining / 60 * 60)) ?? formatter.string(from: 60) ?? "1m"
    }

    /// The clock time it goes cold, in the App Language.
    static func clock(_ warmUntil: Double) -> String {
        Date(timeIntervalSince1970: warmUntil)
            .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.formattingLocale))
    }
}
