import Foundation
import WidgetKit

extension AppState {
    var widgetStore: WidgetSnapshotStore? {
        widgetSnapshotStoreOverride ?? WidgetSnapshotStore.production
    }

    private var widgetReload: (_ botsChanged: Bool) -> Void {
        if let widgetSnapshotReloadOverride {
            return { _ in widgetSnapshotReloadOverride() }
        }
        let debouncer: WidgetReloadDebouncer
        if let existing = widgetReloadDebouncer {
            debouncer = existing
        } else {
            let store = widgetStore
            let created = WidgetReloadDebouncer { botsChanged in
                WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.native)
                WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.character)
                if botsChanged {
                    WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.bots)
                }
                // Spotlight and Siri know the same chats the widget offers.
                ConduitChatSpotlight.refresh(from: store)
            }
            widgetReloadDebouncer = created
            debouncer = created
        }
        return { botsChanged in
            debouncer.schedule(botsChanged: botsChanged)
        }
    }

    private var canPublishWidgetSnapshot: Bool {
        guard widgetSnapshotPublicationSuppressionDepth == 0,
              widgetStore != nil,
              let dashboardID = activeDashboardID,
              savedDashboardRegistry.dashboard(with: dashboardID) != nil,
              widgetSettledCatalogOwner == WidgetWorkspaceID(dashboardID: dashboardID, profile: activeProfile)
        else { return false }
        return WidgetWorkspaceID(dashboardID: dashboardID, profile: activeProfile).isValid
    }

    func publishWidgetSnapshot() {
        guard widgetSnapshotPublicationSuppressionDepth == 0,
              let store = widgetStore,
              let dashboardID = activeDashboardID,
              let dashboard = savedDashboardRegistry.dashboard(with: dashboardID),
              widgetSettledCatalogOwner == WidgetWorkspaceID(dashboardID: dashboardID, profile: activeProfile)
        else { return }

        let workspaceID = WidgetWorkspaceID(dashboardID: dashboardID, profile: activeProfile)
        guard workspaceID.isValid else { return }
        let lastReference = chatResumeWidgetReference(for: activeProfile).flatMap { reference in
            let value = Self.widgetReference(from: reference)
            // A bot hidden since is neither the last chat nor a choice.
            // Nor is a Private guest's chat (design: Private guests).
            let isPrivate = guestPrivateSessions[dashboardID]?.contains(value.sessionID) ?? false
            return Self.isWidgetSafe(value) && !isPrivate
                && Self.offersLastChat(botName: reference.botName, hiddenBots: Self.hiddenBotNames(botRoster)) ? reference : nil
        }
        var choices = activeProfileSessions.compactMap { session -> WidgetConversationChoice? in
            guard !session.isArchived,
                  session.source != .cron else { return nil }
            let durableID = session.storedSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sessionID = (durableID?.isEmpty == false ? durableID : nil) ?? session.id
            let reference = SessionReference.dashboard(
                profile: activeProfile,
                sessionID: sessionID,
                isUnverified: !widgetBotEvidenceIsAvailable
            )
            let widgetReference = Self.widgetReference(from: reference)
            guard Self.isWidgetSafe(widgetReference) else { return nil }
            return WidgetConversationChoice(
                reference: widgetReference,
                title: session.title,
                isPinned: isSessionPinned(session),
                recency: session.lastActivityAt ?? 0,
                isUntitled: session.isUntitled
            )
        }

        for bot in orderedBots(botRoster) where !bot.isHiddenByMeta {
            guard let canonical = bot.canonicalSession,
                  !canonical.id.isEmpty else { continue }
            let reference = SessionReference.bot(botName: bot.name, label: bot.displayLabel, sessionID: canonical.id)
            let widgetReference = Self.widgetReference(from: reference)
            guard Self.isWidgetSafe(widgetReference) else { continue }
            choices.append(WidgetConversationChoice(
                reference: widgetReference,
                title: bot.displayLabel,
                isPinned: bot.isPinned,
                recency: canonical.lastActive ?? 0
            ))
        }
        if let lastReference,
           lastReference.kind == .bot,
           // By chat, not label: a label saved earlier (the main bot's
           // "Default" before #1457) mustn't list the same chat twice.
           !choices.contains(where: {
               $0.reference.kind == .bot && $0.reference.sessionID == lastReference.sessionID
                   && $0.reference.botName == lastReference.botName
           }) {
            // Labelled as titled, so a label saved earlier (the main bot's
            // "Default") reads as the bot does now.
            let title = Self.botConversationTitle(for: lastReference, mainName: profileDisplayName("default"))
            let saved = Self.widgetReference(from: lastReference)
            let labelled = WidgetConversationReference(
                kind: saved.kind, scopeProfile: saved.scopeProfile, botName: saved.botName,
                botLabel: title, sessionID: saved.sessionID, isUnverified: saved.isUnverified
            )
            choices.append(WidgetConversationChoice(
                reference: labelled,
                title: title,
                isPinned: false,
                recency: 0
            ))
        }

        let snapshot = WidgetWorkspaceSnapshot(
            id: workspaceID,
            dashboardLabel: dashboard.label,
            profileLabel: profileDisplayName(activeProfile),
            lastConversation: lastReference.map(Self.widgetReference(from:)),
            choices: choices,
            recency: choices.map(\.recency).max() ?? 0
        )
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do {
            try publisher.publish(snapshot, current: workspaceID, language: AppLanguageStore.shared.selection.rawValue)
        } catch {
            // Widget data is a best-effort cache. A failed atomic write leaves
            // the previous valid snapshot available to the extension.
        }
    }

    /// The other combined dashboards' chats and Bot Chats in the widgets'
    /// snapshot, a workspace per profile, from the reads through their kept
    /// connections: Siri, Spotlight, Send to Hermes and the launcher
    /// widget's picker know them as they know the dashboard on screen's,
    /// rather than as they were on its last visit (no-switch plan stage 2).
    /// The current workspace stays the one on screen.
    func publishCombinedWidgetWorkspaces() {
        // Siri's profile phrases know their profiles from the same reads.
        persistSiriCombinedProfiles()
        guard widgetSnapshotPublicationSuppressionDepth == 0, let store = widgetStore,
              isInCombinedGroup(activeDashboardID) else { return }
        let stored = store.read()
        let previous = Dictionary((stored?.workspaces ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var workspaces: [WidgetWorkspaceSnapshot] = []
        for dashboard in savedDashboardRegistry.dashboards where dashboard.id != activeDashboardID {
            guard isInCombinedGroup(dashboard.id), let chats = combinedDashboardChats[dashboard.id] else { continue }
            workspaces += Self.combinedWidgetWorkspaces(
                dashboardID: dashboard.id,
                dashboardLabel: dashboard.label,
                profiles: chats.profiles,
                sessions: chats.sessions.filter { !GuestsClient.isPrivate($0, in: guestPrivateSessions[dashboard.id] ?? []) },
                bots: combinedDashboardBots[dashboard.id]?.bots,
                hiddenBots: combinedDashboardBots[dashboard.id]?.hiddenBots ?? [],
                workstreamIDs: knownWorkstreams(on: dashboard.id),
                botsProfile: rememberedActiveProfile(for: dashboard.id) ?? "default",
                privateSessions: guestPrivateSessions[dashboard.id] ?? [],
                unreadProfiles: chats.unreadProfiles,
                previous: previous
            )
        }
        guard !workspaces.isEmpty else { return }
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do { try publisher.publish(others: workspaces, over: stored, language: AppLanguageStore.shared.selection.rawValue) }
        catch { /* Widget data is a best-effort cache; the last valid one stays. */ }
    }

    /// Another combined dashboard's workspaces, one per profile it was read
    /// for: each profile's chats (no cron runs, Bot Chats or its bots'
    /// workstreams as far as their work was read, as on screen),
    /// and its Bot Chats in `botsProfile`'s, the profile a switch there
    /// resumes on, as the dashboard on screen lists its bots in the profile
    /// in use. Until its roster is read, its chats are unverified, as on
    /// screen before the roster's evidence. A chat's pin is Hermes' flag,
    /// else what the snapshot last said; the label and last chat are the
    /// snapshot's, since only a visit there knows them, except the Bot Chat
    /// of a bot hidden there since (`hiddenBots`, which `bots` leaves out),
    /// which is neither the last chat nor a choice, its own or its profile's.
    static func combinedWidgetWorkspaces(
        dashboardID: UUID,
        dashboardLabel: String,
        profiles: [String],
        sessions: [SessionSummary],
        bots: [BotProfile]?,
        hiddenBots: [BotProfile] = [],
        workstreamIDs: Set<String> = [],
        botsProfile: String,
        privateSessions: Set<String> = [],
        unreadProfiles: Set<String> = [],
        previous: [WidgetWorkspaceID: WidgetWorkspaceSnapshot]
    ) -> [WidgetWorkspaceSnapshot] {
        let roster = bots ?? []
        let hiddenNames = hiddenBotNames(hiddenBots)
        // What the snapshot stored before the roster came holds a Bot Chat as
        // a plain chat: its ids, trimmed as the hygiene rule trims them, or
        // its title in its bot's profile, tell it apart.
        let hiddenChats = Set(hiddenBots.flatMap { [$0.canonicalSession?.id, $0.canonicalSession?.resolvedID] }
            .compactMap { ChatScrollIdentityNormalization.sessionID($0) })
        func offers(_ reference: WidgetConversationReference, title: String? = nil) -> Bool {
            guard offersLastChat(botName: reference.botName, hiddenBots: hiddenNames) else { return false }
            if let id = ChatScrollIdentityNormalization.sessionID(reference.sessionID), hiddenChats.contains(id) { return false }
            // A Private guest's chat: theirs, even as one stored before it was known.
            if privateSessions.contains(reference.sessionID) { return false }
            if title?.trimmingCharacters(in: .whitespacesAndNewlines) == BotMode.canonicalChatTitle,
               hiddenNames.contains(reference.scopeProfile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                return false
            }
            return true
        }
        // An untitled chat's shown title is its first message, which can say anything.
        func ownTitle(_ choice: WidgetConversationChoice) -> String? { choice.isUntitled == true ? nil : choice.title }
        var botsHome = profiles.first { profilesMatch($0, botsProfile) } ?? profiles.first
        if roster.isEmpty { botsHome = nil }
        return profiles.compactMap { profile -> WidgetWorkspaceSnapshot? in
            let id = WidgetWorkspaceID(dashboardID: dashboardID, profile: profile)
            guard id.isValid else { return nil }
            let before = previous[id]
            // The last chat carries no title: the stored choice for it does.
            let lastConversation = before?.lastConversation.flatMap { last in
                let title = ChatScrollIdentityNormalization.sessionID(last.sessionID).flatMap { id in
                    before?.choices.first { ChatScrollIdentityNormalization.sessionID($0.reference.sessionID) == id }.flatMap(ownTitle)
                }
                return offers(last, title: title) ? last : nil
            }
            // Its chats couldn't be read and none were before: what the
            // widgets stored stands, rather than an empty list over it,
            // less a bot hidden there since.
            if unreadProfiles.contains(profile), let before {
                let choices = before.choices.filter { offers($0.reference, title: ownTitle($0)) }
                guard lastConversation != before.lastConversation || choices.count != before.choices.count else { return before }
                return WidgetWorkspaceSnapshot(
                    id: id, dashboardLabel: before.dashboardLabel, profileLabel: before.profileLabel,
                    lastConversation: lastConversation, choices: choices, recency: choices.map(\.recency).max() ?? 0
                )
            }
            let pinnedBefore = Set((before?.choices ?? []).filter(\.isPinned).map(\.reference.sessionID))
            var choices = sessions.compactMap { session -> WidgetConversationChoice? in
                guard profilesMatch(session.profile ?? "", profile), !session.isArchived, session.source != .cron,
                      !BotChatHygiene.isCanonicalBotChatRow(session, roster: roster + hiddenBots),
                      workstreamIDs.isDisjoint(with: SessionContentSearch.identities(of: session)) else { return nil }
                let durableID = session.storedSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sessionID = (durableID?.isEmpty == false ? durableID : nil) ?? session.id
                let reference = widgetReference(from: .dashboard(profile: profile, sessionID: sessionID, isUnverified: bots == nil))
                guard isWidgetSafe(reference) else { return nil }
                return WidgetConversationChoice(
                    reference: reference,
                    title: session.title,
                    isPinned: session.isPinned ?? pinnedBefore.contains(sessionID),
                    recency: session.lastActivityAt ?? 0,
                    isUntitled: session.isUntitled
                )
            }
            if profile == botsHome {
                for bot in roster where !bot.isHiddenByMeta {
                    guard let canonical = bot.canonicalSession, !canonical.id.isEmpty else { continue }
                    let reference = widgetReference(from: .bot(botName: bot.name, label: bot.displayLabel, sessionID: canonical.id))
                    guard isWidgetSafe(reference) else { continue }
                    choices.append(WidgetConversationChoice(
                        reference: reference,
                        title: bot.displayLabel,
                        isPinned: bot.isPinned,
                        recency: canonical.lastActive ?? 0
                    ))
                }
            }
            let named = roster.first { profilesMatch($0.name, profile) }?.displayLabel
            let profileLabel = before?.profileLabel ?? named
                ?? (BotManagement.isDefaultProfile(profile) ? ProfileAppearanceStore.defaultName
                    : String(profile.prefix(1)).uppercased() + String(profile.dropFirst()))
            return WidgetWorkspaceSnapshot(
                id: id,
                dashboardLabel: dashboardLabel,
                profileLabel: profileLabel,
                lastConversation: lastConversation,
                choices: choices,
                recency: choices.map(\.recency).max() ?? 0
            )
        }
    }

    func publishWidgetLanguage() {
        // Live Pages reads the language from the shared file, so it reloads only after the write.
        defer { WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.livePages) }
        guard let store = widgetStore else { return }
        if canPublishWidgetSnapshot {
            // Single write and reload carrying both the new language and
            // any localized workspace labels.
            publishWidgetSnapshot()
        } else {
            let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
            do { try publisher.updateLanguage(AppLanguageStore.shared.selection.rawValue) }
            catch { /* Retain the last valid snapshot if the cache cannot be written. */ }
        }
        // The Pulse, Plan limits, Inbox and Needs you widgets word what they show in the app's language.
        reloadPulseWidget()
        reloadUsageWidget()
        reloadInboxWidget()
        reloadNeedsYouWidget()
    }

    func publishWidgetCurrentWorkspace(dashboardID: UUID?, profile: String) {
        guard let store = widgetStore else { return }
        let current = dashboardID.map { WidgetWorkspaceID(dashboardID: $0, profile: profile) }
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do { try publisher.updateCurrentWorkspace(current, language: AppLanguageStore.shared.selection.rawValue) }
        catch { /* Keep the prior valid cache if atomic replacement fails. */ }
    }

    /// The widgets' and Siri's copy of a dashboard's name, after a rename.
    func relabelWidgetSnapshot(dashboardID: UUID) {
        guard let store = widgetStore, let label = savedDashboardRegistry.dashboard(with: dashboardID)?.label else { return }
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do { try publisher.relabel(dashboardID: dashboardID, label: label) }
        catch { /* Keep the previous valid cache if atomic replacement fails. */ }
    }

    func removeWidgetSnapshot(dashboardID: UUID) {
        // The Live Pages listing has a file of its own, gone or revoked
        // whatever becomes of this one.
        removeLivePagesWidget(dashboardID: dashboardID)
        guard let store = widgetStore else { return }
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do { try publisher.remove(dashboardID: dashboardID) }
        catch { /* Keep the previous valid cache if atomic replacement fails. */ }
        removePulseWidget(dashboardID: dashboardID)
        removeUsageWidget(dashboardID: dashboardID)
        removeInboxWidget(dashboardID: dashboardID)
    }

    func retainWidgetProfiles(_ profiles: Set<String>, dashboardID: UUID) {
        guard let store = widgetStore else { return }
        let publisher = WidgetSnapshotPublisher(store: store, reloadWithBots: widgetReload)
        do { try publisher.retainProfiles(profiles, dashboardID: dashboardID) }
        catch { /* Keep the previous valid cache if atomic replacement fails. */ }
    }

    /// The last chat is offered unless it's the Bot Chat of a bot hidden
    /// since, as the roster's own choices skip a hidden bot. `hiddenBots`
    /// is `hiddenBotNames`, folded as profiles are.
    static func offersLastChat(botName: String?, hiddenBots: Set<String>) -> Bool {
        guard let botName else { return true }
        return !hiddenBots.contains(botName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The names of a roster's hidden bots, folded for `offersLastChat`.
    static func hiddenBotNames(_ roster: [BotProfile]) -> Set<String> {
        Set(roster.filter(\.isHiddenByMeta).map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    }

    func chatResumeWidgetReference(for profile: String) -> SessionReference? {
        chatResumeLastSessionReference(for: profile)
    }

    static func widgetReference(from reference: SessionReference) -> WidgetConversationReference {
        WidgetConversationReference(
            kind: reference.kind == .bot ? .bot : .dashboard,
            scopeProfile: reference.scopeProfile,
            botName: reference.botName,
            botLabel: reference.botLabel,
            sessionID: reference.sessionID,
            isUnverified: reference.isUnverified
        )
    }

    static func sessionReference(from reference: WidgetConversationReference) -> SessionReference {
        SessionReference(
            kind: reference.kind == .bot ? .bot : .dashboard,
            scopeProfile: reference.scopeProfile,
            botName: reference.botName,
            botLabel: reference.botLabel,
            sessionID: reference.sessionID,
            isUnverified: reference.isUnverified
        )
    }

    private static func isWidgetSafe(_ reference: WidgetConversationReference) -> Bool {
        guard !reference.scopeProfile.isEmpty, reference.scopeProfile.count <= 512,
              !reference.sessionID.isEmpty, reference.sessionID.count <= 512 else { return false }
        switch reference.kind {
        case .dashboard: return reference.botName == nil
        case .bot: return reference.botName == reference.scopeProfile
        }
    }
}
