//
//  ChatOpenTrace.swift
//  Conduit
//
//  Where one chat open spent its time: from the tap to the rows landing.
//  The connection timeline times a launch, a return or a reconnect; an
//  ordinary open is the wait people feel most, and a timeline per open
//  would push those launch timelines out of the history.
//
//  Gateway Diagnostics shows the last opens with a Copy button. Like the
//  connection timeline, the lines are English-only diagnostics and never
//  carry hosts, session ids, titles, message text or server error text:
//  people paste them into public issues. A step is a fixed label, a
//  duration and, for rows, a count.
//

import Foundation

struct ChatOpenTrace: Equatable {
    struct Stage: Equatable {
        /// Seconds since the open began.
        let offset: TimeInterval
        let label: String
    }

    static let maximumStages = 24

    private(set) var startedAt: Date
    private(set) var stages: [Stage] = []
    /// Stages dropped after the cap.
    private(set) var droppedStages = 0
    /// Seconds from the tap to the outcome; nil while the open runs.
    private(set) var total: TimeInterval?
    private(set) var outcome: String?

    init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    var isFinished: Bool { outcome != nil }

    /// Records a stage. With `since`, the label gains that step's own
    /// duration. Ignored once the open has finished.
    mutating func note(_ label: String, since stageStartedAt: Date? = nil, at date: Date = Date()) {
        guard !isFinished else { return }
        guard stages.count < Self.maximumStages else {
            droppedStages += 1
            return
        }
        var text = label
        if let stageStartedAt {
            text += " (\(Self.seconds(date.timeIntervalSince(stageStartedAt))))"
        }
        stages.append(Stage(offset: max(0, date.timeIntervalSince(startedAt)), label: text))
    }

    /// Ends the open. A second call keeps the first outcome.
    mutating func finish(_ result: String, at date: Date = Date()) {
        guard !isFinished else { return }
        outcome = result
        total = max(0, date.timeIntervalSince(startedAt))
    }

    /// One header line, then one line per stage with its offset.
    func report(timeZone: TimeZone = .current) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "HH:mm:ss"
        let end = total.map { ", \(outcome ?? "ended") after \(Self.seconds($0))" } ?? ", still running"
        var lines = ["Chat open at \(clock.string(from: startedAt))\(end)"]
        lines += stages.map { "  +\(Self.seconds($0.offset))  \($0.label)" }
        if droppedStages > 0 { lines.append("  \(droppedStages) more steps not listed") }
        return lines.joined(separator: "\n")
    }

    /// "0.4 s", "12 s": tenths under ten seconds, whole seconds above.
    static func seconds(_ interval: TimeInterval) -> String {
        let value = max(0, interval)
        if value < 10 { return String(format: "%.1f s", value) }
        return "\(Int(value.rounded())) s"
    }
}

/// The last few opens, newest last, for Diagnostics & logs.
struct ChatOpenHistory: Equatable {
    static let maximumOpens = 12

    private(set) var opens: [ChatOpenTrace] = []

    /// Keeps a finished open. A running one isn't kept: it would be
    /// listed twice once it ends.
    mutating func keep(_ trace: ChatOpenTrace) {
        guard trace.isFinished else { return }
        opens.append(trace)
        if opens.count > Self.maximumOpens { opens.removeFirst(opens.count - Self.maximumOpens) }
    }

    /// Nil before the first open since launch; newest first so the latest
    /// is at the top of what Copy takes.
    func report(running: ChatOpenTrace? = nil, timeZone: TimeZone = .current) -> String? {
        var traces = opens.reversed().map { $0 }
        if let running, !running.isFinished { traces.insert(running, at: 0) }
        guard !traces.isEmpty else { return nil }
        let header = "Conduit chat opens since launch (newest first, \(traces.count) shown)"
        return ([header] + traces.map { $0.report(timeZone: timeZone) }).joined(separator: "\n\n")
    }
}
