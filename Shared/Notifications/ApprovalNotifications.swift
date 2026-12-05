import CryptoKit
import Foundation

/// Approve or Reject on an approval's notification (issue 3548). Shared with
/// the Notification Service Extension, which gives an approval push its
/// category and, for Approve, shows the command; the app registers the
/// categories (NotificationCategories), answers in the background
/// (ConduitAppDelegate) through the host's plugin (`POST /waiting/approval`),
/// and says so when it couldn't.
///
/// Approve needs the command shown first (Eric, 2026-11-30: never approve
/// what wasn't shown): only a verified, end-to-end sealed push carries it,
/// only Full previews shows it, and the answer names it by its sha256, so the
/// host passes it on only while Hermes waits on that exact command. Approve
/// asks for the phone to be unlocked. Every other approval push from a
/// plugin that takes the answer gets Reject and Review only.
enum ApprovalNotifications {
    /// Approve, Reject and Review: the push showed the command.
    static let categoryIdentifier = "HERMES_APPROVAL"
    /// Reject and Review: no command shown (no encryption, `redact on`,
    /// below Full previews, or one too long for the push).
    static let rejectOnlyCategoryIdentifier = "HERMES_APPROVAL_REJECT"
    static let approveActionIdentifier = "HERMES_APPROVAL_APPROVE"
    static let rejectActionIdentifier = "HERMES_APPROVAL_REJECT_ACTION"
    /// Opens the approval's chat at its card, as a tap does.
    static let reviewActionIdentifier = "HERMES_APPROVAL_REVIEW"
    /// The host's route, profile-scoped.
    static let answerPath = "/api/plugins/conduit_push/waiting/approval"
    /// The notification Conduit posts when an answer didn't go: one per
    /// chat, so a second failure there replaces the first.
    static let notSentIdentifierPrefix = "approval-not-sent-"
    /// Where that notification keeps the push it came from, whose tap opens
    /// the approval as the push's own tap would.
    static let notSentPushKey = "conduit_approval_push"
    /// The longest command a push carries (notifier MAX_PUSH_COMMAND_CHARS).
    static let maxCommandCharacters = 600

    static func isAnswerAction(_ identifier: String) -> Bool {
        identifier == approveActionIdentifier || identifier == rejectActionIdentifier
    }

    /// The command an approval's decision carries for Approve, when it is
    /// the one its sha256 names; nil for any other push.
    static func shownCommand(_ decision: [String: Any]?) -> (command: String, sha: String)? {
        guard let decision, (decision["kind"] as? String) == "approval",
              let command = decision["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.count <= maxCommandCharacters,
              let sha = (decision["command_sha"] as? String)?.lowercased(),
              sha == commandSHA(command) else { return nil }
        return (command, sha)
    }

    /// Whether the push's plugin takes an answer from its notification.
    static func takesAnswers(_ decision: [String: Any]?) -> Bool {
        guard let decision, (decision["kind"] as? String) == "approval" else { return false }
        return decision["push_answers"] as? Bool == true
    }

    /// The category an approval push gets: Approve too only when it's sealed
    /// (`verified`), carries the command and Full previews shows it. Nil for
    /// any other push, and for a plugin that takes no answer from it.
    static func category(type: String?, decision: [String: Any]?, verified: Bool, showsPreviews: Bool) -> String? {
        guard type == "approval.needed", takesAnswers(decision) else { return nil }
        if verified, showsPreviews, shownCommand(decision) != nil { return categoryIdentifier }
        return rejectOnlyCategoryIdentifier
    }

    /// The notification's text with the command Approve runs under it.
    static func body(description: String, command: String) -> String {
        let shown = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return shown.isEmpty ? command : "\(shown)\n\n\(command)"
    }

    static func commandSHA(_ command: String) -> String {
        SHA256.hash(data: Data(command.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// What an approval notification's Approve or Reject answers: the chat and
/// profile it came from, on which dashboard and relay gateway, and the
/// command it showed (nil for Reject on one that showed none).
struct ApprovalAnswerTarget: Equatable {
    let dashboardID: String?
    let gatewayID: String?
    let profile: String?
    let sessionID: String
    let commandSHA: String?

    /// The route's body for `approve` (once) or reject (deny).
    func body(approve: Bool) -> [String: Any] {
        var body: [String: Any] = ["session_id": sessionID, "choice": approve ? "once" : "deny"]
        if let commandSHA { body["command_sha"] = commandSHA }
        return body
    }
}

/// How an answer from a notification went, from the host's answer.
enum ApprovalAnswerOutcome: Equatable {
    /// Hermes took it.
    case answered
    /// Hermes no longer waits on it (answered elsewhere, timed out, the turn moved on).
    case notWaiting
    /// Hermes waits on another command in that chat now.
    case changed
    /// The host couldn't be reached, didn't take it in time, or refused it.
    case failed
    /// It never left the phone: the push no longer verifies or was answered
    /// already, or its dashboard is gone from this phone.
    case unavailable

    /// `POST /waiting/approval`'s answer.
    static func from(_ response: [String: Any]) -> ApprovalAnswerOutcome {
        switch response["status"] as? String {
        case "answered": return .answered
        case "not_waiting", "too_late": return .notWaiting
        case "changed": return .changed
        default: return .failed
        }
    }
}
