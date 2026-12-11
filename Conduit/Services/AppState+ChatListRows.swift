import Foundation

/// What the Chats list holds and what it leaves out, worked out here so the
/// list (V2ChatsView) and the app icon's number (AppState+AppIconBadge)
/// read the same rows: the number counts only what the list's Unread
/// shows (issue 4295).
extension AppState {
    /// The listed chats and cron runs before a filter: the profile in use's,
    /// or in All every included profile's and the other combined
    /// dashboards' chats.
    var chatListRows: (sessions: [SessionSummary], cron: [SessionSummary]) {
        // Pulse's own chat stays behind the Pulse screen, in All too.
        let sessions = chatListSessions
        let chats = pulseHomeChat == nil ? sessions : sessions.filter { !isPulseHomeChat($0) }
        // The other combined dashboards' chats (all-live stage 4b), only
        // in All: one profile's list holds that profile's chats alone
        // (Eric, 2026-11-16). Merged in by activity.
        let others = chatListCombinedChats(excluding: Set(chats.map(\.id)))
        return (others.isEmpty ? chats : V2FilterSelection.mergedByRecency(chats, others), chatListCronSessions)
    }

    /// The dashboards Filter ▸ Dashboards offers, in Saved Dashboards
    /// order (issue 3899): every combined dashboard, once All shows their
    /// chats together.
    var chatListDashboardChoices: [UUID] {
        guard isAllProfilesChatsOn, isInCombinedGroup(activeDashboardID) else { return [] }
        return savedDashboardRegistry.dashboards.map(\.id).filter { isInCombinedGroup($0) }
    }

    /// Whether the Chats list offers Filter ▸ Dashboards: two or more
    /// dashboards' chats in one list.
    var isShowingChatListDashboards: Bool { chatListDashboardChoices.count > 1 }

    /// Whether Filter ▸ Projects is offered: All lists every project's chats.
    var chatListFiltersProjects: Bool {
        supportsProjects && !isAllProfilesChatsOn
    }

    /// The projects Filter ▸ Projects lists: Home's chats are the ones in
    /// no project, so it stands for those.
    var chatListFilterProjects: [ProjectSummary] {
        projects.filter { !$0.isHome }
    }

    /// The projects Filter ▸ Projects leaves out, for the profile in use.
    /// Only the ones listed now count: a deleted project's leftover id
    /// hides nothing, and until the projects load every chat would look
    /// like one in no project, so nothing is hidden yet.
    func chatListHiddenProjects(in defaults: UserDefaults) -> Set<String> {
        let projects = chatListFilterProjects
        guard chatListFiltersProjects, !projects.isEmpty else { return [] }
        let stored = HiddenChatProjects.ids(
            in: defaults.object(forKey: HiddenChatProjects.key),
            dashboard: Self.dashboardPreferenceBucket(activeDashboardID),
            profile: activeProfile
        )
        guard !stored.isEmpty else { return [] }
        return stored.intersection(Set(projects.map(\.id)).union([HiddenChatProjects.noProject]))
    }

    /// What the list leaves out (Filter ▸ Projects, Filter ▸ Sources ▸
    /// Show in Chats), read once for a pass over its rows.
    struct ChatListHiding {
        let projects: Set<String>
        let sources: HiddenChatSources.Choice
        let dashboard: String
        let allProfiles: Bool

        var hidesNothing: Bool { projects.isEmpty && sources.isEmpty }
    }

    func chatListHiding(in defaults: UserDefaults) -> ChatListHiding {
        ChatListHiding(
            projects: chatListHiddenProjects(in: defaults),
            sources: HiddenChatSources.Choice(defaults.object(forKey: HiddenChatSources.key)),
            dashboard: Self.dashboardPreferenceBucket(activeDashboardID),
            allProfiles: isAllProfilesChatsOn
        )
    }

    /// Whether the list leaves `session` out. `listedWait` is a wait for
    /// approval while Needs approval is on, which lists every wait, as the
    /// amber dot counts them; a source the filter chose (`chosenSources`)
    /// lists its chats.
    func chatListHides(
        _ session: SessionSummary,
        _ hiding: ChatListHiding,
        listedWait: Bool = false,
        chosenSources: Set<SessionSource> = [],
        category: (SessionSummary) -> SessionSource,
        hasVoiceCalls: (SessionSummary) -> Bool
    ) -> Bool {
        let pinned = isSessionPinned(session)
        if !hiding.projects.isEmpty, HiddenChatProjects.hides(
            projectID: knownProjectID(for: session),
            pinned: pinned,
            listedWait: listedWait,
            hidden: hiding.projects
        ) {
            return true
        }
        guard !hiding.sources.isEmpty else { return false }
        let source = category(session)
        return HiddenChatSources.hides(
            source: source,
            pinned: pinned,
            listedWait: listedWait,
            // Voice lists a chat a call was kept with whatever its source.
            chosen: chosenSources.contains(source) || (chosenSources.contains(.voice) && hasVoiceCalls(session)),
            hidden: hiding.sources.hidden(
                dashboard: session.combinedDashboardID.map { Self.dashboardPreferenceBucket($0) } ?? hiding.dashboard,
                // Another dashboard's row names its own profile; this
                // one's is matched to the listed profile's name.
                profile: session.combinedDashboardID != nil
                    ? (session.profile ?? activeProfile)
                    : hiding.allProfiles ? rowProfile(session) : activeProfile
            )
        )
    }

    /// The chats the list's Unread lists, with no other filter on: the
    /// unread rows it holds, less what Filter ▸ Projects and Filter ▸
    /// Sources leave out. The app icon's number counts these.
    func chatListUnreadRows(in defaults: UserDefaults = .standard) -> [SessionSummary] {
        let listed = chatListRows
        let voiceCalls = voiceCallChatFilter()
        let category = { (session: SessionSummary) in self.sessionCategory(for: session) }
        let unread = V2FilterSelection(filters: [.unread]).rows(
            everything: SidebarSourceRows.rows(
                sessions: listed.sessions,
                cronSessions: listed.cron,
                source: nil,
                category: category,
                isPinned: isSessionPinned,
                hasVoiceCalls: voiceCalls
            ),
            sessions: listed.sessions,
            cronSessions: listed.cron,
            category: category,
            hasVoiceCalls: voiceCalls,
            hasStatus: { filter, session in filter == .unread && self.isSessionUnread(session) }
        )
        let hiding = chatListHiding(in: defaults)
        guard !hiding.hidesNothing else { return unread }
        return unread.filter { !chatListHides($0, hiding, category: category, hasVoiceCalls: voiceCalls) }
    }
}
