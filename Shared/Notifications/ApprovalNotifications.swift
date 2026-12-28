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
/// plugin that takes the answer gets Reject and Review only. A confirmation
/// (conduit_present, issue 5409) gets the same buttons by the same rule, on
/// the iPhone and on the copy its Watch shows (`POST /present/answer`).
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
    /// The host's route for a confirmation's answer.
    static let confirmAnswerPath = "/api/plugins/conduit_push/present/answer"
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

    /// What a confirmation's push (conduit_present, issue 5409) carries for
    /// its buttons: the prompt's id, and its title and whole preview when the
    /// plugin could send all of it (at most `maxCommandCharacters`), which is
    /// what Approve covers. Nil for any other push, and for one whose plugin
    /// takes no answer from it.
    static func confirm(type: String?, content: [String: Any]) -> ConfirmPush? {
        func text(_ key: String, in confirm: [String: Any]) -> String? {
            guard let value = confirm[key] as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        guard type == "phone.changes", let confirm = content["confirm"] as? [String: Any],
              let id = text("id", in: confirm) else { return nil }
        guard let title = text("title", in: confirm), let preview = text("text", in: confirm),
              preview.count <= maxCommandCharacters else { return ConfirmPush(id: id, shown: nil) }
        return ConfirmPush(id: id, shown: .init(title: title, text: preview))
    }

    /// A confirmation's category, by an approval's rule: Approve only when
    /// Full previews shows all of it. Only a sealed push carries one.
    static func category(confirm: ConfirmPush, showsPreviews: Bool) -> String {
        showsPreviews && confirm.shown != nil ? categoryIdentifier : rejectOnlyCategoryIdentifier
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

/// What a confirmation's push carries for its buttons (issue 5409).
struct ConfirmPush: Equatable {
    struct Shown: Equatable {
        let title: String
        let text: String
    }
    let id: String
    /// All of what Approve covers; nil when the push couldn't carry it.
    let shown: Shown?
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
    /// The confirmation it answers instead (issue 5409), with `sessionID` its id too.
    var confirmID: String?

    /// The host's route for the answer, profile-scoped.
    var answerPath: String {
        confirmID == nil ? ApprovalNotifications.answerPath : ApprovalNotifications.confirmAnswerPath
    }

    /// The route's body for `approve` (once) or reject (deny).
    /// `installationID` is this Conduit's, which a confirmation's answer names.
    func body(approve: Bool, installationID: String = "") -> [String: Any] {
        if let confirmID {
            return ["installation_id": installationID, "id": confirmID, "outcome": approve ? "confirmed" : "declined"]
        }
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

    /// `POST /waiting/approval`'s answer, or `POST /present/answer`'s.
    static func from(_ response: [String: Any]) -> ApprovalAnswerOutcome {
        switch response["status"] as? String {
        case "answered": return .answered
        case "not_waiting", "too_late": return .notWaiting
        case "changed": return .changed
        default: return .failed
        }
    }
}
