//
//  AppState+ApprovalNotifications.swift
//  Conduit
//
//  Approve or Reject on an approval's notification (issue 3548), answered
//  in the background through the host's plugin (`POST /waiting/approval`)
//  on the dashboard the push came from, and the notification Conduit posts
//  when the answer didn't go (ApprovalNotifications).
//

import Foundation
import UserNotifications

extension AppState {
    /// Answers the approval `target` names, approving (once) or rejecting:
    /// on the dashboard in use, or another combined dashboard through its
    /// kept connection, never through a switch (Conduit is in the
    /// background). Conduit may be waking, still connecting: it waits up to
    /// `wait` for a connection, then gives the request
    /// `timeoutMilliseconds`, which the host spends waiting for Hermes to
    /// take the answer, so the whole fits the time iOS gives a tap.
    func answerApprovalFromNotification(_ target: ApprovalAnswerTarget, approve: Bool, wait: Duration,
                                        timeoutMilliseconds: Int = 15_000) async -> ApprovalAnswerOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait)
        while dashboardTicketBridge == nil || activeDashboardID == nil, clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
        }
        guard !Task.isCancelled else { return .failed }
        let quiet = PulseQuietTarget(dashboardID: target.dashboardID, gatewayID: target.gatewayID)
        let bridge: DashboardTicketBridge?
        switch pulseQuietOwnership(quiet) {
        case .route:
            bridge = dashboardTicketBridge
        case .switchFirst(let id):
            // Another combined dashboard's, through the connection it keeps.
            bridge = keptDashboardRuntimes[id]?.bridge
        case .failClosed:
            bridge = nil
        }
        guard let bridge else { return .failed }
        let path = DashboardPath.withProfile(ApprovalNotifications.answerPath, profile: target.profile ?? "default")
        do {
            let response = try await bridge.requestJSON(path: path, method: "POST", body: target.body(approve: approve),
                                                        timeoutMilliseconds: timeoutMilliseconds)
            return ApprovalAnswerOutcome.from(response)
        } catch {
            return .failed
        }
    }
}

extension ApprovalNotifications {
    /// The notification saying an answer from a notification didn't go, and
    /// why; its tap opens the approval's chat as the push's tap would
    /// (`push` is that push's payload). Nil when the answer went.
    static func notSentRequest(_ outcome: ApprovalAnswerOutcome, approve: Bool, sessionID: String?,
                               push: [AnyHashable: Any]) -> UNNotificationRequest? {
        guard outcome != .answered else { return nil }
        let content = UNMutableNotificationContent()
        content.title = approve
            ? AppLocalization.string("Not approved", table: .notifications)
            : AppLocalization.string("Not rejected", table: .notifications)
        content.body = switch outcome {
        case .notWaiting: AppLocalization.string("Hermes wasn't waiting on it any more. Tap to open the chat.", table: .notifications)
        case .changed: AppLocalization.string("Hermes is waiting on another command now. Tap to review it.", table: .notifications)
        case .failed, .answered: AppLocalization.string("Conduit couldn't reach Hermes in time. Tap to answer it in the chat.", table: .notifications)
        }
        if let plist = push as? [String: Any], PropertyListSerialization.propertyList(plist, isValidFor: .binary) {
            content.userInfo = [notSentPushKey: plist]
        }
        return UNNotificationRequest(identifier: notSentIdentifier(sessionID: sessionID), content: content, trigger: nil)
    }

    /// One per chat: a second failure there replaces the first.
    static func notSentIdentifier(sessionID: String?) -> String {
        notSentIdentifierPrefix + String(commandSHA(sessionID ?? "").prefix(16))
    }

    /// The push a not-sent notification came from, to open as its tap would.
    static func notSentPush(_ userInfo: [AnyHashable: Any]) -> [AnyHashable: Any]? {
        guard let push = userInfo[notSentPushKey] as? [String: Any] else { return nil }
        return push
    }
}
