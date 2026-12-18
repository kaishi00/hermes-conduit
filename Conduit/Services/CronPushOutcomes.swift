import Foundation

/// What a scheduled run's notification came to, as the host's notifier
/// plugin records it (capability `cron-push-outcomes`, notifier issue 1490):
/// delivered to a device, held back on purpose, failed, uncertain, or still
/// sending. The Run history shows it on each run's row.
struct CronPushOutcome: Equatable {
    enum Kind: String {
        case delivered, muted, failed, uncertain, pending
    }

    var kind: Kind
    /// The plugin's reason word (`job_muted`, `relay_refused:429`...), or nil.
    var reason: String?

    static let capability = "cron-push-outcomes"
    static let path = "/api/plugins/conduit_push/cron/push-outcomes"

    /// The route for one job's runs, the profile named as other cron routes name it.
    static func path(jobID: String, profile: String) -> String {
        let job = DashboardPath.encodedQueryComponent(jobID) ?? jobID
        return DashboardPath.withProfile("\(path)?job_id=\(job)&limit=100", profile: profile)
    }

    /// One answer row: the run it names (by execution id, else session id) and its outcome.
    struct Row: Equatable {
        var executionID: String?
        var sessionID: String?
        var outcome: CronPushOutcome
    }

    /// The route's rows; a row with no run to name, or an outcome this app
    /// doesn't know, is left out.
    static func rows(from response: [String: Any]) -> [Row] {
        guard response["ok"] as? Bool == true, let runs = response["runs"] as? [[String: Any]] else { return [] }
        func text(_ value: Any?) -> String? {
            (value as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        return runs.compactMap { row in
            guard let kind = (row["outcome"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
            let execution = text(row["execution_id"]), session = text(row["session_id"])
            guard execution != nil || session != nil else { return nil }
            return Row(executionID: execution, sessionID: session, outcome: CronPushOutcome(kind: kind, reason: text(row["reason"])))
        }
    }

    /// Each run with its outcome: matched by execution id, else by its
    /// session (its row's id). The route lists newest first, so the first
    /// row for a run is kept.
    static func merged(_ runs: [CronRun], with rows: [Row]) -> [CronRun] {
        guard !rows.isEmpty else { return runs }
        var byExecution: [String: CronPushOutcome] = [:]
        var bySession: [String: CronPushOutcome] = [:]
        for row in rows {
            if let execution = row.executionID, byExecution[execution] == nil { byExecution[execution] = row.outcome }
            if let session = row.sessionID, bySession[session] == nil { bySession[session] = row.outcome }
        }
        return runs.map { run in
            var run = run
            run.pushOutcome = run.executionID.flatMap { byExecution[$0] } ?? bySession[run.id]
            return run
        }
    }

    var symbol: String {
        switch kind {
        case .delivered: return "bell"
        case .muted: return "bell.slash"
        case .failed: return "exclamationmark.triangle"
        case .uncertain: return "questionmark.circle"
        case .pending: return "ellipsis"
        }
    }

    /// The row's line: the outcome, then why when there's a word for it.
    var label: String {
        let outcome: String
        switch kind {
        case .delivered: outcome = AppLocalization.string("Notified", table: .chat)
        case .muted: outcome = AppLocalization.string("Not notified", table: .chat)
        case .failed: outcome = AppLocalization.string("Notification failed", table: .chat)
        case .uncertain: outcome = AppLocalization.string("May not have notified", table: .chat)
        case .pending: outcome = AppLocalization.string("Notifying…", table: .chat)
        }
        guard let why = reasonLabel else { return outcome }
        return "\(outcome) · \(why)"
    }

    /// The reason in words, for the reasons a person can act on or would
    /// want to know; the rest show the outcome alone.
    var reasonLabel: String? {
        guard let reason else { return nil }
        let word = reason.split(separator: ":").first.map(String.init) ?? reason
        switch word {
        case "job_muted", "warnings_off": return AppLocalization.string("Notifications off", table: .chat)
        case "nothing_to_report": return AppLocalization.string("Nothing to report", table: .chat)
        case "chat_muted": return AppLocalization.string("Chat muted", table: .chat)
        case "on_screen": return AppLocalization.string("Chat on screen", table: .chat)
        case "device_preferences": return AppLocalization.string("Device settings", table: .chat)
        case "unreachable", "certificate": return AppLocalization.string("Relay unreachable", table: .chat)
        case "relay_refused", "relay_forgot_host", "blocked_before_relay", "clock_ahead", "paused_after_refusal":
            return AppLocalization.string("Relay refused", table: .chat)
        case "unpaired", "paired_again": return AppLocalization.string("No paired device", table: .chat)
        case "bot_chat", "bot_chat_turn": return AppLocalization.string("Sent from the Bot Chat", table: .chat)
        case "call": return AppLocalization.string("A call rang instead", table: .chat)
        default: return nil
        }
    }
}
