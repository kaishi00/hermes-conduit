//
//  AppState+HermesInbox.swift
//  Conduit
//
//  Coalesced `inbox.list` / `inbox.read` orchestration for Hermes' scheduled-job
//  Inbox (`gateway/session_inbox.py`), scoped to the active dashboard and profile.
//

import Foundation
import os

private let hermesInboxLogger = Logger(subsystem: "com.milim.relay", category: "HermesInbox")

extension AppState {
    /// Current `(dashboard, profile)` scope key for the Hermes Inbox.
    var hermesInboxScopeKey: String {
        HermesInboxState.scopeKey(dashboardID: activeDashboardID, profile: activeProfile)
    }

    /// Drops the previous dashboard's Inbox cache and cancels pending refreshes.
    func resetHermesInboxForDashboardSwitch(targetDashboardID: UUID?) {
        shownRuntime.hermesInboxCoalesceTask?.cancel()
        shownRuntime.hermesInboxCoalesceTask = nil
        shownRuntime.hermesInboxInFlightTask?.cancel()
        shownRuntime.hermesInboxInFlightTask = nil
        shownRuntime.hermesInboxInFlightToken = nil
        shownRuntime.hermesInboxRerunRequested = false
        let nextScope = HermesInboxState.scopeKey(dashboardID: targetDashboardID, profile: activeProfile)
        shownRuntime.hermesInbox.enterScope(nextScope, resetAvailability: true)
    }

    /// Sign-out ends the Inbox too: its rows, pending writes and badge belong
    /// to the signed-out session, and a fetch already out must not fill the
    /// next sign-in's screen (`AppState+Connection.disconnect()`).
    func resetHermesInboxForSignOut() {
        shownRuntime.hermesInboxCoalesceTask?.cancel()
        shownRuntime.hermesInboxCoalesceTask = nil
        shownRuntime.hermesInboxInFlightTask?.cancel()
        shownRuntime.hermesInboxInFlightTask = nil
        shownRuntime.hermesInboxInFlightToken = nil
        shownRuntime.hermesInboxRerunRequested = false
        shownRuntime.hermesInbox.resetForSignOut()
    }

    /// False when an automatic `inbox.list` would only be refused: not
    /// connected, or this scope's server answered `-32601`. Every queued
    /// automatic refresh (the coalesced `sessions.changed` task and its rerun
    /// loop) consults this, so the answer can land while one waits.
    var hermesInboxAutoRefreshAllowed: Bool {
        isConnected && !shownRuntime.hermesInbox.unsupported
    }

    /// Coalesces rapid `sessions.changed` notifications (a finishing cron run moves
    /// `state.db` several times in a row) into a single `inbox.list` read after 1.5 s.
    func scheduleHermesInboxRefresh() {
        guard isSceneActive, hermesInboxAutoRefreshAllowed else { return }
        guard shownRuntime.hermesInboxCoalesceTask == nil else { return }
        let runtime = shownRuntime
        runtime.hermesInboxCoalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, self.shownRuntime === runtime else { return }
            runtime.hermesInboxCoalesceTask = nil
            // The answer can land while this waits: no doomed list after it.
            guard self.hermesInboxAutoRefreshAllowed else { return }
            await self.refreshHermesInbox()
        }
    }

    /// Fetches `inbox.list` for the active dashboard and profile.
    /// Coalesced: calls while a fetch is already in flight collapse into at most
    /// one follow-up fetch, mirroring Hermes Desktop's `refreshInbox()`.
    func refreshHermesInbox() async {
        let runtime = shownRuntime
        let scope = hermesInboxScopeKey
        if runtime.hermesInbox.scope != scope {
            runtime.hermesInbox.enterScope(scope, resetAvailability: false)
        }
        guard isConnected, client != nil else { return }

        if let existing = runtime.hermesInboxInFlightTask {
            runtime.hermesInboxRerunRequested = true
            await existing.value
            return
        }

        let token = UUID()
        runtime.hermesInboxInFlightToken = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // A cancelled refresh unwinding after a switch must not clear
                // the slot of the refresh that replaced it: only the owner
                // clears its own handle.
                if runtime.hermesInboxInFlightToken == token {
                    runtime.hermesInboxInFlightTask = nil
                    runtime.hermesInboxInFlightToken = nil
                }
            }
            repeat {
                runtime.hermesInboxRerunRequested = false
                await self.fetchHermesInboxOnce(runtime: runtime)
            } while runtime.hermesInboxRerunRequested
                && self.hermesInboxAutoRefreshAllowed
                && !Task.isCancelled
                && self.shownRuntime === runtime
        }
        runtime.hermesInboxInFlightTask = task
        await task.value
    }

    private func fetchHermesInboxOnce(runtime: DashboardRuntime) async {
        let scope = hermesInboxScopeKey
        if runtime.hermesInbox.scope != scope {
            runtime.hermesInbox.enterScope(scope, resetAvailability: false)
        }
        guard isConnected, let client else { return }

        do {
            // A write that settles while this list is out makes the snapshot
            // older than the read state it would repaint: drop it and read
            // again (the refresh loop coalesces one follow-up).
            let fetchedAtEpoch = runtime.hermesInbox.readStateEpoch
            let response = try await client.inboxList(limit: HermesInboxListResponse.defaultLimit)
            guard !Task.isCancelled, shownRuntime === runtime, hermesInboxScopeKey == scope else { return }
            if !runtime.hermesInbox.applyList(response, inScope: scope, fetchedAtEpoch: fetchedAtEpoch),
               runtime.hermesInbox.scope == scope {
                runtime.hermesInboxRerunRequested = true
            }
        } catch {
            guard !Task.isCancelled, shownRuntime === runtime, hermesInboxScopeKey == scope else { return }
            if HermesClient.isMissingRPCMethod(error) {
                runtime.hermesInbox.applyUnsupported(inScope: scope)
            } else {
                hermesInboxLogger.warning("inbox.list failed: \(LogRedaction.message(error), privacy: .public)")
                runtime.hermesInbox.applyError(
                    AppLocalization.string("Could not load Inbox."),
                    inScope: scope
                )
            }
        }
    }

    /// What a read/unread action did, so a caller reports a failure only when
    /// something actually failed: an already-desired or vanished row is not.
    enum HermesInboxReadOutcome: Equatable {
        case changed
        case unchanged
        case failed
    }

    /// Marks one Inbox item read (`read == true`) or unread (`read == false`).
    /// Optimistically updates UI state immediately and rolls back if the RPC fails.
    @discardableResult
    func markHermesInboxItemRead(_ sessionID: String, read: Bool = true) async -> HermesInboxReadOutcome {
        let runtime = shownRuntime
        let scope = hermesInboxScopeKey
        guard let token = runtime.hermesInbox.beginOptimisticRead(sessionID: sessionID, read: read, inScope: scope) else {
            // Already in the desired state, or no longer in the list: nothing
            // to send and nothing failed.
            return .unchanged
        }
        guard let client, isConnected else {
            runtime.hermesInbox.rollbackOptimisticRead(sessionID: sessionID, read: read, token: token, inScope: scope)
            return .failed
        }
        do {
            let serverUnread = try await client.inboxMarkRead(sessionID: sessionID, read: read)
            // A switch mid-flight left the old state behind: the answer can't
            // confirm anything for the scope now showing, and nothing failed.
            guard shownRuntime === runtime, hermesInboxScopeKey == scope else { return .unchanged }
            runtime.hermesInbox.confirmOptimisticRead(sessionID: sessionID, unread: serverUnread, token: token, inScope: scope)
            return .changed
        } catch {
            hermesInboxLogger.warning("inbox.read failed for \(sessionID, privacy: .private(mask: .hash)): \(LogRedaction.message(error), privacy: .public)")
            guard shownRuntime === runtime, hermesInboxScopeKey == scope else { return .unchanged }
            runtime.hermesInbox.rollbackOptimisticRead(sessionID: sessionID, read: read, token: token, inScope: scope)
            return .failed
        }
    }

    /// Opens an Inbox item's run session and marks it read if it was unread.
    /// The chat's screen comes forward as a list row's does: the shell
    /// pushes it when the list stops covering it (`showSidebar`), and an
    /// open alone leaves the Inbox page standing over it (issue 4361).
    func openHermesInboxItem(_ item: HermesInboxItem) {
        dismissSidebarDrawer(opening: true)
        requestOpenSession(item.sessionID)
        if item.unread {
            Task { @MainActor [weak self] in
                await self?.markHermesInboxItemRead(item.sessionID, read: true)
            }
        }
    }
}
