//
//  LiveCallTrace.swift
//  Conduit
//
//  The last Grok Live, Qwen Live or Local Live call's steps: the session setup, the
//  microphone and the turn detection the server applied, when it heard the
//  user start and stop with the microphone's levels (#1418), which functions
//  xAI took, each function call by name and how it was answered, and tool
//  markup cut from a spoken reply. Gateway Diagnostics shows it under the
//  connection timeline and copies it with it.
//  A GPT-Live call's steps are its setup (#1611): what the session request
//  carried, what the host says it applied, session.started, a briefing or
//  opening sent after the start, who spoke first, drops and error codes.
//
//  A Classic conversation's steps are its microphone (whether echo
//  cancelling is on) and, for each reply, whether the microphone stayed open
//  over it and how loud what it heard was (`TalkOverLevels`), so talking over
//  a reply that didn't work says why.
//
//  The last Read Aloud reading has a trace of its own (`readAloud`, issue
//  1641): which voice read it, how its text was split, why each sentence
//  ended, route changes and how playback ended.
//
//  Event kinds, levels and function names only: never what the user or the
//  model said, a call's arguments, or a tool's answer.
//

import Foundation
import OSLog

private let liveCallTraceLogger = Logger(subsystem: "com.milim.relay", category: "LiveCallTrace")

@MainActor
final class LiveCallTrace {
    static let shared = LiveCallTrace()
    /// The last Read Aloud reading (issue 1641). Its steps are taken only
    /// while the reading runs: the iPhone voice and the playback service
    /// it notes from serve Classic and the speech test too.
    static let readAloud = LiveCallTrace(noun: "reading")
    static let maximumSteps = 200
    /// The call's first steps (its setup and microphone) are always kept;
    /// past the cap, the oldest after them make way for the newest, so a
    /// late turn that never ends is still there (#1418).
    static let keptFirstSteps = 20

    private(set) var name: String?
    /// What one run is called in the report ("Last Grok Live call").
    private let noun: String
    /// Steps are taken from `begin` until `end`.
    private(set) var isOpen = false
    /// Which run is open, counted by `begin`: a speech stream keeps the one
    /// it was opened in, so a stream a stopped reading left behind never
    /// notes into the next one.
    private(set) var run = 0
    private var startedAt = Date()
    private(set) var steps: [String] = []
    private var droppedSteps = 0

    init(noun: String = "call") {
        self.noun = noun
    }

    /// A call starts: a new trace.
    func begin(_ name: String, at date: Date = Date(), first label: String? = nil) {
        self.name = name
        startedAt = date
        steps = []
        droppedSteps = 0
        run += 1
        isOpen = true
        note(label ?? "Starting \(noun)", at: date)
    }

    /// The run is over: its last step, and later notes are left out.
    func end(_ label: String, at date: Date = Date()) {
        note(label, at: date)
        isOpen = false
    }

    /// A step of `run` only, when given: nothing once another run began.
    func note(_ label: String, run: Int? = nil, at date: Date = Date()) {
        guard name != nil, isOpen, run == nil || run == self.run else { return }
        if steps.count >= Self.maximumSteps {
            steps.remove(at: Self.keptFirstSteps)
            droppedSteps += 1
        }
        steps.append("+\(String(format: "%.1f", max(0, date.timeIntervalSince(startedAt))))s \(label)")
        liveCallTraceLogger.notice("\(self.name ?? "", privacy: .public) trace: \(label, privacy: .public)")
    }

    /// The copyable report, nil before any call.
    var report: String? {
        guard let name else { return nil }
        var lines = ["Last \(name) \(noun): steps"] + steps
        if droppedSteps > 0 { lines.insert("… \(droppedSteps) steps not kept", at: 1 + Self.keptFirstSteps) }
        return lines.joined(separator: "\n")
    }
}

/// Speech over a reply being counted toward talking over it: loud enough for
/// long enough, one quiet level allowed. The controller's trigger and the
/// trace's levels both use it, so the trace can't say other than the trigger
/// did.
struct TalkOverDetector {
    let threshold: Float
    let duration: TimeInterval
    let dipTolerance: TimeInterval
    private var startedAt: Date?
    /// The last level over the threshold.
    private var lastLoudAt = Date.distantPast
    /// The last level was the one quiet level speech may dip for.
    private var isDipping = false

    init(threshold: Float, duration: TimeInterval, dipTolerance: TimeInterval) {
        self.threshold = threshold
        self.duration = duration
        self.dipTolerance = dipTolerance
    }

    mutating func reset() {
        startedAt = nil
        isDipping = false
    }

    /// Whether the sound has now gone on for `duration`.
    mutating func observe(_ level: Float, at date: Date) -> Bool {
        let sinceLoud = date.timeIntervalSince(lastLoudAt)
        guard level >= threshold else {
            if startedAt != nil, !isDipping, sinceLoud <= dipTolerance {
                // A dip inside a word: the user is still speaking.
                isDipping = true
            } else {
                reset()
            }
            return false
        }
        // Levels stopped coming during the dip: a new sound.
        if isDipping, sinceLoud > dipTolerance * 2 { startedAt = nil }
        let start = startedAt ?? date
        startedAt = start
        lastLoudAt = date
        isDipping = false
        return date.timeIntervalSince(start) >= duration
    }
}

/// What the microphone heard while Classic spoke a reply, for the trace:
/// levels only.
struct TalkOverLevels {
    private static let steps: [Float] = [0.01, 0.015, 0.02, 0.03, 0.04, 0.05, 0.06, 0.075, 0.1, 0.15, 0.2, 0.3]

    private(set) var count = 0
    private(set) var loudest: Float = 0
    /// The loudest while talking over was off, as in a reply's silent gaps.
    private(set) var loudestIgnored: Float = 0
    /// The highest of `steps` that, as the trigger, would have stopped the
    /// reply.
    private(set) var held: Float?
    private var detectors: [TalkOverDetector]

    init(duration: TimeInterval, dipTolerance: TimeInterval) {
        detectors = Self.steps.map { TalkOverDetector(threshold: $0, duration: duration, dipTolerance: dipTolerance) }
    }

    /// The trigger starts counting over: so do these. What was heard stays.
    mutating func startOver() {
        for index in detectors.indices { detectors[index].reset() }
    }

    /// The sound stopped the reply. Speech begun while Hermes still thought
    /// counts for the trigger but came before these levels.
    mutating func talkedOver(at threshold: Float) {
        held = max(held ?? 0, threshold)
    }

    /// `counts`: talking over was possible as this level came.
    mutating func observe(_ level: Float, at date: Date, counts: Bool) {
        count += 1
        guard counts else {
            loudestIgnored = max(loudestIgnored, level)
            startOver()
            return
        }
        loudest = max(loudest, level)
        for index in detectors.indices where detectors[index].observe(level, at: date) {
            held = max(held ?? 0, detectors[index].threshold)
        }
    }

    func summary(needed: Float) -> String {
        guard count > 0 else { return "Reply over: the open microphone sent nothing" }
        func text(_ level: Float) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), level)
        }
        guard loudest > 0 || loudestIgnored == 0 else {
            return "Reply over: the microphone heard sound only while talking over was off, loudest \(text(loudestIgnored)) (\(text(needed)) talks over it)"
        }
        let kept = held.map { "kept up long enough at \(text($0))" } ?? "nothing kept up long enough"
        let gaps = loudestIgnored > 0 ? ", loudest while talking over was off \(text(loudestIgnored))" : ""
        return "Reply over: microphone's loudest \(text(loudest)), \(kept) (\(text(needed)) talks over it)\(gaps)"
    }
}
