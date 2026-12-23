//
//  AppState+ChatOpenTrace.swift
//  Conduit
//
//  Records where one chat open spends its time (ChatOpenTrace) and when an
//  authoritative read last proved the chat on screen current, for the
//  chat's freshness line (ChatFreshness).
//

import Foundation
import OSLog

private let chatOpenLogger = Logger(subsystem: "com.milim.relay", category: "ChatOpen")

extension AppState {
    // MARK: - Chat open trace

    /// Starts the trace for an open. One still running belongs to an open
    /// a newer one replaced: it ends as superseded, so it is listed once
    /// and never grows stages that belong to this open.
    func beginChatOpenTrace() {
        finishChatOpenTrace("superseded")
        chatOpenTrace = ChatOpenTrace()
        ResponsivenessSignposts.signposter.emitEvent("Chat open begins")
    }

    /// One stage of the open in progress; nothing when none is.
    func noteChatOpenStage(_ label: String, since startedAt: Date? = nil) {
        guard chatOpenTrace?.isFinished == false else { return }
        chatOpenTrace?.note(label, since: startedAt)
        ResponsivenessSignposts.signposter.emitEvent(
            "Chat open stage", "\(label, privacy: .public)"
        )
    }

    /// Ends the open in progress and keeps it in the history.
    func finishChatOpenTrace(_ outcome: String) {
        guard var trace = chatOpenTrace, !trace.isFinished else { return }
        trace.finish(outcome)
        chatOpenTrace = trace
        chatOpenHistory.keep(trace)
        let took = ChatOpenTrace.seconds(trace.total ?? 0)
        chatOpenLogger.notice(
            "Chat open \(outcome, privacy: .public) after \(took, privacy: .public), \(trace.stages.count) steps"
        )
    }

    /// A step the connection timeline times (the resume, the history page,
    /// "Chat ready") lands in the open in progress too, so the two never
    /// need keeping in step. The label is already safe to paste publicly.
    func forwardConnectionStepToChatOpenTrace(_ label: String, since startedAt: Date?, error: Error?) {
        guard chatOpenTrace?.isFinished == false else { return }
        if let error {
            noteChatOpenStage("\(label) failed: \(ConnectionTimeline.summary(of: error))", since: startedAt)
        } else {
            noteChatOpenStage(label, since: startedAt)
        }
    }

    static func chatOpenTraceOutcome(_ outcome: SessionOpenOutcome) -> String {
        switch outcome {
        case .opened: "opened"
        case .restoreFailed: "restore failed"
        case .superseded: "superseded"
        case .failed: "failed"
        }
    }

    /// The report Gateway Diagnostics shows and Copy takes; nil before the
    /// first open since launch.
    var chatOpenReport: String? {
        chatOpenHistory.report(running: chatOpenTrace)
    }

    // MARK: - Freshness

    /// An authoritative read just proved the chat on screen's rows current.
    func noteChatTranscriptConfirmed(at date: Date = Date()) {
        chatTranscriptConfirmedAt = date
    }
}
