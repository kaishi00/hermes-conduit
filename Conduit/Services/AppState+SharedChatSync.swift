//
//  AppState+SharedChatSync.swift
//  Conduit
//
//  Schedules and runs the sync of composer drafts and starred chats with
//  the notifier plugin's chat-sync route (SharedChatSync). Only the
//  dashboard on screen and the active profile share; other dashboards'
//  copies stay local until they are on screen. A failed request leaves
//  every local draft and star alone and retries on the next trigger.
//

import Foundation

extension AppState {
    /// Debounces local star and draft changes before sharing them, so a
    /// burst of typing uploads one copy.
    func scheduleSharedChatSync() {
        guard syncedPreferences.isEnabled else { return }
        sharedChatSyncTask?.cancel()
        let delay = sharedChatSyncDebounce
        sharedChatSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.sharedChatSyncTask = nil
            await self.syncSharedChats()
        }
    }

    /// Reads the host's snapshot, uploads local records newer than it (or
    /// missing there), then applies the merged snapshot. Quiet when sync
    /// is off or the plugin doesn't report `chat-sync`.
    func syncSharedChats() async {
        if sharedChatSyncRunning {
            sharedChatSyncAgain = true
            return
        }
        sharedChatSyncRunning = true
        defer {
            sharedChatSyncRunning = false
            if sharedChatSyncAgain {
                sharedChatSyncAgain = false
                Task { @MainActor [weak self] in await self?.syncSharedChats() }
            }
        }
        guard syncedPreferences.isEnabled,
              notifierPlugin.reports(SharedChatSync.capability),
              connection != nil,
              let dashboardID = dashboardIDOnScreen,
              let bridge = dashboardTicketBridge else { return }
        let profile = activeProfile
        let path = DashboardPath.withProfile(SharedChatSync.path, profile: profile)
        let isCurrent = { [weak self] in
            guard let self else { return false }
            return self.dashboardTicketBridge === bridge
                && self.dashboardIDOnScreen == dashboardID
                && self.activeProfile == profile
                && self.syncedPreferences.isEnabled
        }
        do {
            let response = try await bridge.requestJSON(path: path)
            guard isCurrent(), let host = SharedChatSync.snapshot(from: response) else { return }
            let localDrafts = composerDraftStore.sharedChatDraftRecords(
                dashboardID: dashboardID, profile: profile
            )
            var starAliases: [String: String] = [:]
            for session in sessions where AppState.profilesMatch(session.profile ?? "default", profile) {
                let root = SessionPinSync.pinID(for: session)
                for id in SessionPinSync.pinIDs(for: session) where id != root {
                    starAliases[id] = root
                }
            }
            let localStars = sessionStars.resolvedStarAliases(starAliases, profile: profile)
                .sharedChatStarRecords(for: profile)
            let upload = SharedChatSync.uploads(
                localDrafts: localDrafts, hostDrafts: host.drafts,
                localStars: localStars, hostStars: host.stars
            )
            let snapshot: SharedChatSync.Snapshot
            if upload.isEmpty {
                snapshot = host
            } else {
                let body = SharedChatSync.requestBody(
                    installationID: agentSettings.installationID,
                    device: SyncedPreferencesController.deviceName,
                    drafts: upload.drafts,
                    stars: upload.stars
                )
                let postedResponse = try await bridge.requestJSON(
                    path: path, method: "POST", body: body
                )
                guard isCurrent(),
                      let posted = SharedChatSync.snapshot(from: postedResponse) else { return }
                snapshot = posted
            }
            guard isCurrent() else { return }
            // Drafts first, then stars: both apply only newer host records.
            composerDraftStore.applySharedChatDraftRecords(
                snapshot.drafts, dashboardID: dashboardID, profile: profile
            )
            composerDraftStore.pruneSharedChatDraftTombstones(
                hostRecords: snapshot.drafts, dashboardID: dashboardID, profile: profile
            )
            var stars = sessionStars.resolvedStarAliases(starAliases, profile: profile)
            stars.applySharedChatStarRecords(snapshot.stars, profile: profile, aliases: starAliases)
            stars.pruneSharedChatStarTombstones(hostRecords: snapshot.stars, profile: profile)
            if !stars.hasSameRecords(as: sessionStars) {
                sessionStars = stars
                stars.save(to: defaults, scope: Self.dashboardPreferenceBucket(dashboardID))
            }
        } catch {
            // Offline, a timeout or a host refusal: keep local edits; the
            // next star/draft change, connect or foreground retries.
        }
    }
}
