//
//  AppState+YoloAndReasoning.swift
//  Conduit
//
//  A session's YOLO mode and reasoning effort, written to Hermes. Moved
//  out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - YOLO mode and reasoning effort

    func toggleYolo(context: ComposerSubmissionContext? = nil) async {
        let submissionContext = context ?? composerSubmissionContext()
        _ = await setYoloMode(!chatRuntimeState.yolo, context: submissionContext)
    }

    @discardableResult
    func setYoloMode(
        _ enabled: Bool,
        context: ComposerSubmissionContext? = nil
    ) async -> Bool {
        let failure = await setYoloModeReportingFailure(enabled, context: context)
        if let message = failure?.message {
            errorMessage = message
        }
        return failure == nil
    }

    enum ReasoningWriteResult: Equatable {
        case applied
        /// The chat changed while the write was in flight; the current
        /// chat's level is untouched.
        case abandoned
        case failed(String)
    }

    /// Sets the live agent's reasoning effort ("none" turns it off). Hermes
    /// applies it at once, so the composer chip and the Model sheet send it
    /// on tap.
    func setReasoningEffort(_ effort: String) async -> ReasoningWriteResult {
        guard !isWritingReasoningEffort else { return .abandoned }
        // Another combined dashboard's chat on screen: written on its own
        // runtime, through its kept connection (AppState+FarChat.swift).
        if let routed = await onChatRuntime(
            unreachable: ReasoningWriteResult.failed(AppLocalization.string("Not connected to a conversation.")),
            { await setReasoningEffort(effort) }
        ) {
            return routed
        }
        guard let client, let sessionId = activeSessionId else {
            return .failed(AppLocalization.string("Not connected to a conversation."))
        }
        isWritingReasoningEffort = true
        defer { isWritingReasoningEffort = false }
        do {
            try await client.setReasoning(sessionId, effort: effort)
        } catch {
            return .failed(UserFacingError.message(for: error))
        }
        // Another chat's chip must not take this one's level.
        guard activeSessionId == sessionId else { return .abandoned }
        runtime.reasoningEffort = effort == "none" ? "" : effort
        return .applied
    }

    /// Why a session YOLO write did not apply. `message` is nil when the
    /// write was abandoned (stale submission, no session) rather than refused.
    struct YoloWriteFailure: Equatable {
        let message: String?
    }

    /// `setYoloMode` without the composer banner: the caller decides where
    /// the failure is shown (the Model sheet covers the banner).
    func setYoloModeReportingFailure(
        _ enabled: Bool,
        context: ComposerSubmissionContext? = nil
    ) async -> YoloWriteFailure? {
        let submissionContext = context ?? composerSubmissionContext()
        // Another combined dashboard's chat on screen: written on its own
        // runtime, where its context was captured (AppState+FarChat.swift).
        let unreachable = YoloWriteFailure(message: AppLocalization.string("Not connected to a conversation."))
        if let routed = await onChatRuntime(unreachable: Optional(unreachable), {
            await setYoloModeReportingFailure(enabled, context: submissionContext)
        }) {
            return routed
        }
        guard isCurrentComposerSubmission(submissionContext) else { return YoloWriteFailure(message: nil) }
        guard runtime.approvalsMode?.lowercased() != "off" else {
            // Hermes auto-approves globally under approvals.mode == "off"; the
            // per-session write is a server-side no-op, and persisting an
            // override here would silently resurface when the profile mode
            // changes back. Send nothing and keep the effective floor state.
            runtime.yolo = true
            return nil
        }
        guard let client, let sessionId = activeSessionId else { return YoloWriteFailure(message: nil) }
        let persistedSessionID = canonicalSessionID(for: sessionId) ?? sessionId
        // Ownership is captured ONCE, before the await, from the originating
        // submission profile. begin and the deferred cleanup therefore touch
        // the exact same keys even if the active profile/session changes
        // while the RPC is suspended (profile-switch bookkeeping leak).
        let writeKeys = sessionYoloKeys(
            profile: submissionContext.profile,
            sessionIDs: [sessionId, persistedSessionID]
        )
        beginSessionYoloWrite(keys: writeKeys)
        defer { endSessionYoloWrite(keys: writeKeys) }
        do {
            if let setSessionYolo = chatResumeLifecycleOperations.setSessionYolo {
                try await setSessionYolo(client, sessionId, enabled)
            } else {
                try await client.setSessionYolo(sessionId, enabled: enabled)
            }
            // Hermes accepted the setting. Avoid publishing it into a new
            // session if the composer origin was handed off while awaiting.
            guard isCurrentComposerSubmission(submissionContext) else { return nil }
            sessionYoloStore.setOverride(
                enabled,
                for: activeProfile,
                sessionID: persistedSessionID
            )
            recordSessionYoloWrite(for: [sessionId, persistedSessionID])
            lastReportedSessionYolo = enabled
            lastReportedSessionYoloSessionIDs = [sessionId, persistedSessionID]
            runtime.yolo = enabled
            return nil
        } catch {
            guard isCurrentComposerSubmission(submissionContext) else { return YoloWriteFailure(message: nil) }
            return YoloWriteFailure(
                message: AppLocalization.string("Unable to change YOLO mode: \(UserFacingError.message(for: error))")
            )
        }
    }

    /// Mirrors a profile approval mode Hermes took (from Settings or the
    /// Model sheet) at once, and re-resolves the effective indicator through
    /// the same precedence applyRuntime uses, so the floor and the sheet's
    /// lock take effect without waiting for the next session snapshot. The
    /// last server-reported session value carries through when known; when
    /// it isn't, or it came from another chat (one opened before its own
    /// snapshot landed), the new mode decides (runtime.yolo may be the old
    /// Off's forced value, not the session flag).
    func adoptApprovalMode(_ mode: String, order: Int? = nil) {
        if let order {
            approvalModeShownOrder = order
        } else {
            approvalModeOrder += 1
            approvalModeShownOrder = approvalModeOrder
        }
        runtime.approvalsMode = mode
        let requestedSessionID = activeSessionId
        let resolvedCanonicalSessionID = canonicalSessionID(for: requestedSessionID)
        let sessionIDs = [resolvedCanonicalSessionID, requestedSessionID].compactMap { $0 }
        let reportedHere = sessionIDs.contains { lastReportedSessionYoloSessionIDs.contains($0) }
        applyEffectiveYolo(
            sessionIDsForOverride: sessionIDs,
            snapshotYolo: reportedHere ? lastReportedSessionYolo : nil,
            snapshotReportedApprovalsMode: mode
        )
    }

    /// Sets the chat's profile approval mode (`approvals.mode`) from the
    /// Model sheet, on the chat's own session so Hermes writes the profile
    /// the chat runs under (a Bot Chat's included). Hermes answers with the
    /// mode in force, which the chat takes. Returns the failure to show, or
    /// nil when it applied or the chat changed meanwhile.
    func setApprovalModeReportingFailure(_ mode: ApprovalMode) async -> String? {
        // Another combined dashboard's chat on screen: written on its own
        // runtime, through its kept connection (AppState+FarChat.swift).
        let unreachable: String? = AppLocalization.string("Not connected to a conversation.")
        if let routed = await onChatRuntime(unreachable: unreachable, {
            await setApprovalModeReportingFailure(mode)
        }) {
            return routed
        }
        guard let client, let sessionId = activeSessionId else {
            return AppLocalization.string("Not connected to a conversation.")
        }
        do {
            let applied = try await client.setApprovalMode(sessionId, mode: mode.rawValue)
            // Another chat's runtime must not take this one's mode.
            guard client === self.client, activeSessionId == sessionId else { return nil }
            adoptApprovalMode(applied ?? mode.rawValue)
            return nil
        } catch {
            // Hermes may have taken it before the answer was lost: the chat
            // shows the mode in force, not the one it had.
            if let inForce = try? await client.approvalMode(sessionId),
               client === self.client, activeSessionId == sessionId {
                adoptApprovalMode(inForce)
            }
            guard activeSessionId == sessionId else { return nil }
            return AppLocalization.string("Unable to change the approval mode: \(UserFacingError.message(for: error))")
        }
    }

    /// Reads the profile's approval mode back after a typed `/approvals`
    /// set it, and the chat takes it.
    func readApprovalModeAfterCommand(client: HermesClient, sessionID: String) async {
        await readApprovalMode(client: client, sessionID: sessionID, after: "/approvals")
    }

    /// Reads the profile's approval mode (`config.get approvals.mode`) as a
    /// chat on the Webapp's session authority resumes, and the chat takes
    /// it: the authority never puts the mode in a chat's snapshot (the
    /// dashboard's `session.info` does), so without this read the Model
    /// sheet showed the YOLO switch and the chip no mark. A Hermes without
    /// approval modes refuses the read and keeps the YOLO switch.
    func readApprovalModeAfterResume(client: HermesClient, sessionID: String) async {
        await readApprovalMode(client: client, sessionID: sessionID, after: "resume")
    }

    /// Reads it for a chat just created on the authority, whose create
    /// answers no mode either; the kept one may be another profile's.
    func readApprovalModeAfterCreate(client: HermesClient, sessionID: String) async {
        await readApprovalMode(client: client, sessionID: sessionID, after: "create")
    }

    /// The shared read behind all three: the chat takes the mode Hermes names,
    /// if it's still the chat on screen on the same client and nothing
    /// newer landed while it was out: a pick's answer, or a read sent after
    /// it (answers arrive by request id, not send order). A read sent
    /// earlier that lands first never stops this one.
    private func readApprovalMode(client: HermesClient, sessionID: String, after reason: String) async {
        approvalModeOrder += 1
        let order = approvalModeOrder
        let inForce: String?
        do {
            if let read = chatResumeLifecycleOperations.readApprovalMode {
                inForce = try await read(client, sessionID)
            } else {
                inForce = try await client.approvalMode(sessionID)
            }
        } catch {
            // Logged as a failed re-assert is (issue 3850): the chip keeps
            // the mode it showed until the next read (a typed `/approvals`,
            // a pick in the sheet or the chat's next resume) or a dashboard
            // snapshot that names it.
            sessionYoloLog.error(
                "Failed to read the approval mode after \(reason, privacy: .public) for \(sessionID, privacy: .private(mask: .hash)): \(LogRedaction.message(error), privacy: .public)"
            )
            return
        }
        guard let inForce, ApprovalMode(rawValue: inForce) != nil,
              client === self.client, activeSessionId == sessionID else { return }
        guard order > approvalModeShownOrder else {
            sessionYoloLog.info(
                "Dropped the approval mode read after \(reason, privacy: .public) for \(sessionID, privacy: .private(mask: .hash)): a newer mode landed first"
            )
            return
        }
        adoptApprovalMode(inForce, order: order)
    }

    /// Re-assert a persisted per-session YOLO override after a resume.
    ///
    /// The Hermes gateway keeps the per-session YOLO flag in memory only and
    /// never persists it (unlike the CLI), so a gateway restart or rebuilt
    /// agent forgets the flag and reverts to the profile default. Re-sending
    /// `config.set` restores the user's explicit choice so the server keeps
    /// honoring it. No-op when the profile approval mode is already "off" (the
    /// flag is then moot), when there is no stored override, when the snapshot
    /// does not report a session-level yolo (unknown is not a disagreement),
    /// or when the server's reported value already matches the override.
    /// Failure is non-fatal: the local override still governs the indicator
    /// and the next resume retries.
    func reassertSessionYolo(
        for sessionId: String,
        snapshot: SessionRuntimeSnapshot,
        using client: HermesClient
    ) async {
        // Use the same resolved floor source applyRuntime just updated (the
        // snapshot's value when present, else the last-known mode) so the
        // floor decision and the re-assert decision can never diverge when a
        // snapshot omits approvals_mode.
        guard runtime.approvalsMode?.lowercased() != "off" else { return }
        let persistedSessionID = canonicalSessionID(for: sessionId) ?? sessionId
        // A user write awaiting its RPC has not reached the store yet;
        // re-asserting now could read the pre-toggle override and land after
        // the user's write, leaving the server on the stale value. Skip — the
        // user's write settles the server and the next resume reconciles.
        guard !hasInFlightSessionYoloWrite(sessionIDs: [persistedSessionID, sessionId]) else { return }
        guard let override = sessionYoloStore.storedOverride(
            for: activeProfile,
            sessionIDs: [persistedSessionID, sessionId]
        ) else { return }
        // A snapshot that omits the session-level yolo is unknown, not a
        // disagreement; re-asserting on every resume for gateways that omit the
        // field would be pure churn. The gateway's session.info projection
        // reports yolo as a boolean, so a real conflict is always visible.
        guard let reportedYolo = snapshot.yolo, reportedYolo != override else { return }
        do {
            if let setSessionYolo = chatResumeLifecycleOperations.setSessionYolo {
                try await setSessionYolo(client, sessionId, override)
            } else {
                try await client.setSessionYolo(sessionId, enabled: override)
            }
            recordSessionYoloWrite(for: [sessionId, persistedSessionID])
        } catch {
            sessionYoloLog.error(
                "Failed to re-assert session YOLO override \(override, privacy: .public) for \(sessionId, privacy: .private(mask: .hash)): \(LogRedaction.message(error), privacy: .public)"
            )
        }
    }
}
