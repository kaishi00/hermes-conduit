//
//  AppState+HermesInbox.swift
//  Conduit
//
//  Coalesced `inbox.list` / `inbox.read` orchestration for Hermes' scheduled-job
//  Inbox (`gateway/session_inbox.py`), scoped to the active dashboard and the
//  profile in use, with All's other profiles while All profiles is on.
//

import Foundation
import os

private let hermesInboxLogger = Logger(subsystem: "com.milim.relay", category: "HermesInbox")

extension AppState {
    /// Current `(dashboard, profiles)` scope key for the Hermes Inbox.
    var hermesInboxScopeKey: String {
        HermesInboxState.scopeKey(dashboardID: activeDashboardID, profiles: hermesInboxProfiles)
    }

    /// The profiles whose scheduled-job runs the Inbox lists: the one in use,
    /// and All's others while All profiles is on, as the Chats list and the
    /// Inbox's feeds read them (issue 4615).
    var hermesInboxProfiles: [String] {
        guard isAllProfilesChatsOn else { return [activeProfile] }
        var profiles = [activeProfile]
        for profile in allProfilesIncluded where !profiles.contains(where: { Self.profilesMatch($0, profile) }) {
            profiles.append(profile)
        }
        return profiles
    }

    /// The profile name a run from another profile shows on its row, with
    /// All profiles on, as All's rows in Chats do (issue 4615); nil for the
    /// profile in use.
    func hermesInboxProfileLabel(_ item: HermesInboxItem) -> String? {
        if let far = item.dashboardID {
            // Another combined dashboard's: its bot and that dashboard, as
            // its rows in Chats are badged.
            let profile = item.profile ?? "default"
            let bot = farBotRoster(in: far).first { Self.profilesMatch($0.name, profile) }?.displayName ?? profile
            let dashboard = combinedDashboardBadge(far)?.name ?? ""
            return dashboard.isEmpty ? bot : "\(bot) · \(dashboard)"
        }
        guard let profile = item.profile, !Self.profilesMatch(profile, activeProfile) else { return nil }
        return profileDisplayName(profile)
    }

    /// The other combined dashboards whose runs the Inbox lists beside the
    /// screen's: with All on, as the Chats list shows their chats, each one
    /// kept connected, under the profiles its listed chats name.
    var hermesInboxFarDashboards: [(dashboard: UUID, profiles: [String])] {
        guard isAllProfilesChatsOn, isInCombinedGroup(dashboardIDOnScreen) else { return [] }
        return savedDashboardRegistry.dashboards.compactMap { dashboard in
            guard dashboard.id != dashboardIDOnScreen, isInCombinedGroup(dashboard.id),
                  let kept = keptDashboardRuntimes[dashboard.id], kept.client.isConnected else { return nil }
            let listed = combinedDashboardChats[dashboard.id]?.profiles ?? []
            let profiles = listed.isEmpty ? [kept.runtime.activeProfile] : listed
            return (dashboard.id, profiles)
        }
    }

    /// Each other combined dashboard's runs, read through its kept
    /// connection by profile. A dashboard that can't be read now keeps the
    /// runs it showed last (`kept`), so it never fails the screen's read.
    private func listFarHermesInboxes(previous: [HermesInboxItem]) async
        -> (lists: [(dashboard: UUID, profile: String, response: HermesInboxListResponse)], kept: [HermesInboxItem]) {
        var lists: [(dashboard: UUID, profile: String, response: HermesInboxListResponse)] = []
        var kept: [HermesInboxItem] = []
        for far in hermesInboxFarDashboards {
            guard let client = keptDashboardRuntimes[far.dashboard]?.client else { continue }
            var answered: [(dashboard: UUID, profile: String, response: HermesInboxListResponse)] = []
            do {
                for profile in far.profiles {
                    answered.append((far.dashboard, profile,
                                     try await client.inboxList(limit: HermesInboxListResponse.defaultLimit, profile: profile)))
                }
                lists += answered
            } catch {
                kept += previous.filter { $0.dashboardID == far.dashboard }
            }
        }
        return (lists, kept)
    }

    /// The `profile` an Inbox RPC on `client` names for a run listed from
    /// `profile`: none for the client's own (its scope), that one for another's.
    nonisolated static func hermesInboxRPCProfile(_ profile: String?, client: String?) -> String? {
        guard let profile else { return nil }
        let own = client?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return profilesMatch(profile, own.isEmpty ? "default" : own) ? nil : profile
    }

    /// Drops the previous dashboard's Inbox cache and cancels pending refreshes.
    func resetHermesInboxForDashboardSwitch(targetDashboardID: UUID?) {
        shownRuntime.hermesInboxCoalesceTask?.cancel()
        shownRuntime.hermesInboxCoalesceTask = nil
        shownRuntime.hermesInboxInFlightTask?.cancel()
        shownRuntime.hermesInboxInFlightTask = nil
        shownRuntime.hermesInboxInFlightToken = nil
        shownRuntime.hermesInboxRerunRequested = false
        let nextScope = HermesInboxState.scopeKey(dashboardID: targetDashboardID, profiles: hermesInboxProfiles)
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
            let own = try await listHermesInbox(client: client, profiles: hermesInboxProfiles)
            let far = await listFarHermesInboxes(previous: runtime.hermesInbox.items)
            let response = own.addingFar(far.lists, kept: far.kept)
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
                // Another profile's failure logs its own cause beside the wrapper's words.
                let cause = (error as? HermesInboxOtherProfileFailure).map { "\($0): \(LogRedaction.message($0.underlying))" }
                    ?? LogRedaction.message(error)
                hermesInboxLogger.warning("inbox.list failed: \(cause, privacy: .public)")
                runtime.hermesInbox.applyError(
                    AppLocalization.string("Could not load Inbox."),
                    inScope: scope
                )
            }
        }
    }

    /// One profile's list as before; several profiles' lists merged, newest
    /// first, each run tagged with its profile and the unread counts added.
    /// The profile in use answering `-32601` is the whole answer; another
    /// that can't be read fails the read, so cached rows stay and the page
    /// says the refresh failed.
    private func listHermesInbox(client: HermesClient, profiles: [String]) async throws -> HermesInboxListResponse {
        guard profiles.count > 1 else {
            return try await client.inboxList(limit: HermesInboxListResponse.defaultLimit)
        }
        // Named before the read: a switch while it's out must not tag these
        // runs with the profile switched to.
        let ownProfile = profiles[0]
        let own = try await client.inboxList(limit: HermesInboxListResponse.defaultLimit)
        var lists: [(profile: String, response: HermesInboxListResponse)] = [(ownProfile, own)]
        try await withThrowingTaskGroup(of: (String, HermesInboxListResponse).self) { group in
            for profile in profiles.dropFirst() {
                group.addTask { @MainActor in
                    do {
                        return (profile, try await client.inboxList(limit: HermesInboxListResponse.defaultLimit, profile: profile))
                    } catch {
                        // Only the profile in use answering -32601 hides the Inbox (DeepSeek on #4738).
                        throw HermesInboxOtherProfileFailure(underlying: error)
                    }
                }
            }
            for try await answer in group { lists.append((profile: answer.0, response: answer.1)) }
        }
        return HermesInboxListResponse.merging(lists)
    }

    /// Another profile's list that couldn't be read: the refresh fails, the
    /// Inbox stays (never `-32601`'s unsupported, which is the profile in use's).
    struct HermesInboxOtherProfileFailure: Error, CustomStringConvertible {
        let underlying: Error
        /// For the log only, and never the underlying error's words, so the
        /// missing-method check can't read its `-32601` through them.
        var description: String { "inbox.list failed for another profile" }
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
        let listed = runtime.hermesInbox.items.first { $0.sessionID == sessionID }
        let listedFrom = listed?.profile
        // Another combined dashboard's run: its read goes there, through
        // its kept connection, as its profile there.
        let farClient = listed?.dashboardID.flatMap { keptDashboardRuntimes[$0]?.client }
        guard let token = runtime.hermesInbox.beginOptimisticRead(sessionID: sessionID, read: read, inScope: scope) else {
            // Already in the desired state, or no longer in the list: nothing
            // to send and nothing failed.
            return .unchanged
        }
        guard listed?.dashboardID == nil || farClient?.isConnected == true,
              let client = farClient ?? self.client, isConnected else {
            runtime.hermesInbox.rollbackOptimisticRead(sessionID: sessionID, read: read, token: token, inScope: scope)
            return .failed
        }
        do {
            let profile = Self.hermesInboxRPCProfile(listedFrom, client: client.profile)
            let serverUnread = try await client.inboxMarkRead(sessionID: sessionID, read: read, profile: profile)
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

    /// Deletes a finished run's conversation, with any replies in it, as
    /// Delete does on its row in Chats: in the profile, and on the combined
    /// dashboard, that listed it. The job and its other reports stay (issue
    /// 5336). The row goes once Hermes has deleted it; a refusal says why
    /// and keeps it.
    @discardableResult
    func deleteHermesInboxItem(_ item: HermesInboxItem) async -> Bool {
        // Hermes is still writing a run that runs, whatever the row said
        // when its menu opened.
        guard !item.running, !shownRuntime.hermesInbox.items.contains(where: { $0.id == item.id && $0.running }) else {
            showSessionMutationNotice(AppLocalization.string("This scheduled run is still in progress. You can delete it once it finishes."))
            return false
        }
        let runtime = shownRuntime
        let scope = hermesInboxScopeKey
        guard await deleteSession(item.sessionRow) else { return false }
        runtime.hermesInbox.forget(item, inScope: scope)
        return true
    }

    /// Opens an Inbox item's run session and marks it read if it was unread.
    /// The chat's screen comes forward as a list row's does: the shell
    /// pushes it when the list stops covering it (`showSidebar`), and an
    /// open alone leaves the Inbox page standing over it (issue 4361).
    /// Another profile's run (All profiles, issue 4615) opens as All's row
    /// of it does, with a switch to its profile; an unread one's read is
    /// answered first, on the connection that listed it, since the switch's
    /// socket hand-off would fail it in flight and roll the row back
    /// (DeepSeek on #4738).
    func openHermesInboxItem(_ item: HermesInboxItem) {
        // Another combined dashboard's run opens in place there, as its
        // chat link does (through a switch only when it isn't kept now),
        // its read answered first on that dashboard's connection.
        if let far = item.dashboardID {
            dismissSidebarDrawer(opening: true)
            let target = ConduitNotificationTarget(
                profile: item.profile ?? "default", sessionId: item.sessionID, dashboardID: far,
                type: nil, isChatLink: true
            )
            let dashboardID = activeDashboardID
            let generation = dashboardSwitchGeneration
            let navigation = chatNavigationGeneration
            Task { @MainActor [weak self] in
                if item.unread { await self?.markHermesInboxItemRead(item.sessionID, read: true) }
                // A dashboard switch while the read was out, even one back
                // again: the tap was on the page that's gone, so it opens
                // nothing (Greptile and CodeRabbit on #4844).
                guard let self, self.activeDashboardID == dashboardID,
                      self.dashboardSwitchGeneration == generation,
                      // Nor another chat opened meanwhile (CodeRabbit on #4844).
                      self.chatNavigationGeneration == navigation else { return }
                _ = await self.openNotificationTarget(target)
            }
            return
        }
        let otherProfile = item.profile.flatMap { Self.profilesMatch($0, activeProfile) ? nil : $0 }
        dismissSidebarDrawer(opening: true)
        if let otherProfile {
            guard item.unread else {
                openOtherProfileChat(item.sessionID, inProfile: otherProfile)
                return
            }
            let dashboardID = activeDashboardID
            Task { @MainActor [weak self] in
                await self?.markHermesInboxItemRead(item.sessionID, read: true)
                // A dashboard switch while the read was out: the run isn't this dashboard's (CodeRabbit on #4738).
                guard let self, self.activeDashboardID == dashboardID else { return }
                self.openOtherProfileChat(item.sessionID, inProfile: otherProfile)
            }
            return
        }
        if item.unread {
            Task { @MainActor [weak self] in
                await self?.markHermesInboxItemRead(item.sessionID, read: true)
            }
        }
        requestOpenSession(item.sessionID)
    }
}

extension HermesInboxItem {
    /// The run as a row of Chats, for what acts on a chat's row (Delete).
    var sessionRow: SessionSummary {
        SessionSummary(
            id: sessionID,
            alternateIds: [],
            title: displayName,
            model: "",
            updatedLabel: "",
            profile: profile,
            source: .cron,
            isActive: false,
            isArchived: false,
            combinedDashboardID: dashboardID
        )
    }
}
