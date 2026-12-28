//
//  AppState+ApprovalNotifications.swift
//  Conduit
//
//  Approve or Reject on an approval's notification (issue 3548), answered
//  in the background through the host's plugin (`POST /waiting/approval`)
//  on the dashboard the push came from, and the notification Conduit posts
//  when the answer didn't go (ApprovalNotifications). A confirmation's
//  (conduit_present, issue 5409) goes the same way, to `POST /present/answer`.
//

import Foundation
import UserNotifications

extension AppState {
    /// Answers the approval `target` names, approving (once) or rejecting:
    /// on the dashboard in use, or another combined dashboard through its
    /// kept connection, never through a switch (Conduit is in the
    /// background). Conduit may be waking, still connecting: it waits up to
    /// `wait` for the connection the answer goes through (the kept one for
    /// another dashboard's push, not the one in use), then gives the request
    /// `timeoutMilliseconds`, which the host spends waiting for Hermes to
    /// take the answer, so the whole fits the time iOS gives a tap.
    func answerApprovalFromNotification(_ target: ApprovalAnswerTarget, approve: Bool, wait: Duration,
                                        timeoutMilliseconds: Int) async -> ApprovalAnswerOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait)
        let quiet = PulseQuietTarget(dashboardID: target.dashboardID, gatewayID: target.gatewayID)
        var bridge: DashboardTicketBridge?
        while !Task.isCancelled {
            // Whose push it is needs the dashboard in use to have loaded.
            if activeDashboardID != nil {
                switch pulseQuietOwnership(quiet) {
                case .route:
                    bridge = dashboardTicketBridge
                case .switchFirst(let id):
                    // Another combined dashboard's, through the connection it keeps.
                    bridge = keptDashboardRuntimes[id]?.bridge
                case .failClosed:
                    // A dashboard this phone no longer has, or a malformed
                    // one: nothing to send it through.
                    return .unavailable
                }
            }
            if bridge != nil || clock.now >= deadline { break }
            try? await Task.sleep(for: .seconds(1))
        }
        guard !Task.isCancelled, let bridge else { return .failed }
        let path = DashboardPath.withProfile(target.answerPath, profile: target.profile ?? "default")
        do {
            let response = try await bridge.requestJSON(path: path, method: "POST",
                                                        body: target.body(approve: approve, installationID: agentSettings.installationID),
                                                        timeoutMilliseconds: timeoutMilliseconds,
                                                        readsOnly: false,
                                                        // Its answer stands though another dashboard is shown since.
                                                        acceptAfterSwitch: true)
            let outcome = ApprovalAnswerOutcome.from(response)
            // Answered or over: its panel goes, without waiting for the next exchange.
            if let id = target.confirmID, outcome == .answered || outcome == .notWaiting {
                presentedScreens.drop(id: id, profile: target.profile ?? "default", far: farDashboard(of: target))
            }
            return outcome
        } catch {
            return .failed
        }
    }

    /// The target's dashboard when it isn't the one in use.
    private func farDashboard(of target: ApprovalAnswerTarget) -> UUID? {
        let owner = target.dashboardID.flatMap(UUID.init(uuidString:))
        return owner == activeDashboardID ? nil : owner
    }

    /// A tap on a confirmation's notification, its Review, or the notice
    /// that its answer didn't go: its panel shows once its dashboard is
    /// exchanged with. A saved dashboard that isn't combined with the one in
    /// use is switched to first, as a chat's push does, never ending a call.
    /// Only a push that verifies picks a dashboard.
    func openPhoneChangesPush(_ push: [AnyHashable: Any]) async {
        if let target = PushNotificationService.shared.confirmTarget(push) {
            releaseLaunchDashboardChoice(for: "a confirmation's notification")
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(20))
            while activeDashboardID == nil, clock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
            let owner = PulseQuietTarget(dashboardID: target.dashboardID, gatewayID: target.gatewayID)
            if case .switchFirst(let id) = pulseQuietOwnership(owner),
               !(isInCombinedGroup(id) && isInCombinedGroup(activeDashboardID)) {
                guard !isCallEndingDashboardSwitch(to: id) else {
                    showCallRefusal(AppLocalization.string("End the call to answer a request in another workspace.", table: .notifications))
                    return
                }
                await switchDashboard(to: id)
            }
            if let id = target.confirmID {
                presentedScreens.show(id: id, profile: target.profile ?? "default", far: farDashboard(of: target))
            }
        }
        await handlePhoneChangesPush(push)
    }
}

extension ApprovalNotifications {
    /// The notification saying an answer from a notification didn't go, and
    /// why; its tap opens the approval's chat as the push's tap would
    /// (`push` is that push's payload), or a confirmation's panel. Nil when
    /// the answer went.
    static func notSentRequest(_ outcome: ApprovalAnswerOutcome, approve: Bool, sessionID: String?,
                               push: [AnyHashable: Any]) -> UNNotificationRequest? {
        guard outcome != .answered else { return nil }
        let content = UNMutableNotificationContent()
        content.title = approve
            ? AppLocalization.string("Not approved", table: .notifications)
            : AppLocalization.string("Not rejected", table: .notifications)
        content.body = AppState.isPhoneChangesPush(push) ? confirmNotSentBody(outcome) : approvalNotSentBody(outcome)
        if let plist = push as? [String: Any], PropertyListSerialization.propertyList(plist, isValidFor: .binary) {
            content.userInfo = [notSentPushKey: plist]
        }
        return UNNotificationRequest(identifier: notSentIdentifier(sessionID: sessionID), content: content, trigger: nil)
    }

    private static func approvalNotSentBody(_ outcome: ApprovalAnswerOutcome) -> String {
        switch outcome {
        case .notWaiting: AppLocalization.string("Hermes wasn't waiting on it any more. Tap to open the chat.", table: .notifications)
        case .changed: AppLocalization.string("Hermes is waiting on another command now. Tap to review it.", table: .notifications)
        case .unavailable: AppLocalization.string("Conduit couldn't answer it from the notification. Tap to answer it in the chat.", table: .notifications)
        case .failed, .answered: AppLocalization.string("Conduit couldn't reach Hermes in time. Tap to answer it in the chat.", table: .notifications)
        }
    }

    /// A confirmation's, whose tap brings its panel back while it waits.
    private static func confirmNotSentBody(_ outcome: ApprovalAnswerOutcome) -> String {
        switch outcome {
        case .notWaiting, .changed: AppLocalization.string("Hermes wasn't waiting on it any more.", table: .notifications)
        case .unavailable: AppLocalization.string("Conduit couldn't answer it from the notification. Tap to try again in Conduit.", table: .notifications)
        case .failed, .answered: AppLocalization.string("Conduit couldn't reach Hermes in time. Tap to try again in Conduit.", table: .notifications)
        }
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
