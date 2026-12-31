//
//  SidebarView.swift
//  Conduit
//
//  Full-screen slide-in sidebar with Sessions / Cron / Kanban tabs.
//

import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var appState: AppState
    let onRequestSettings: () -> Void
    /// Drawer mode keeps the current modal-sheet behavior; persistent mode
    /// renders the same content as a fixed root-layout column with no close
    /// control and no dismissal.
    var presentation: SidebarPresentation = .drawer
    @AppStorage("conduit.sidebarTab") private var selectedTabRaw = SidebarTab.sessions.rawValue

    private var selectedTab: SidebarTab {
        get { SidebarTab.migrated(rawValue: selectedTabRaw) }
        set { selectedTabRaw = newValue.rawValue }
    }
    @State private var showProfilePicker = false

    var body: some View {
        NavigationStack {
            ZStack {
                // The drawer is a sheet over the drifting chat; only the
                // persistent column is a main surface of its own.
                ConduitBackdrop(drifts: presentation == .persistent)

                VStack(spacing: 16) {
                    ConduitGlassGroup(spacing: 12) {
                        SidebarHeaderRow(
                            showProfilePicker: $showProfilePicker,
                            onRequestSettings: onRequestSettings,
                            presentation: presentation
                        )
                    }
                    .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
                    // As V2's top bars: the header row clear of what iOS
                    // stands in the window's top corners (iPadOS's window
                    // controls beside the persistent column, a Duo's
                    // clock). Read inside the column's 14 pt, so only a
                    // corner reaching past it pads the row.
                    .cornerClearingHorizontalPadding(0)

                    ConduitGlassGroup(spacing: 8) {
                        SidebarTabRow(selectedTabRaw: $selectedTabRaw)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)

                    Group {
                        switch selectedTab {
                        case .sessions:
                            SessionList()
                        case .bots:
                            BotRosterHost(appState: appState)
                        case .cron:
                            CronList()
                        case .kanban:
                            SidebarKanbanView(appState: appState)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
            }
            // The persistent column sits on the window's leading side: the
            // trailing safe area isn't its own (#1765).
            .modifier(PersistentColumnContent(isPersistent: presentation == .persistent))
            .toolbar(.hidden, for: .navigationBar)
        }
        .sheet(isPresented: $showProfilePicker) {
            ProfilePickerSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .onAppear {
            // Explicitly migrate removed raw values such as Capabilities.
            selectedTabRaw = SidebarTab.migrated(rawValue: selectedTabRaw).rawValue
        }
    }
}

/// The sidebar header's row, as the one named type inside its glass group,
/// so the container's `Content` is this struct and not the inline stack
/// (issue 4539).
private struct SidebarHeaderRow: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Binding var showProfilePicker: Bool
    let onRequestSettings: () -> Void
    let presentation: SidebarPresentation

    var body: some View {
        HStack(spacing: 10) {
            Button {
                Haptics.selection()
                showProfilePicker = true
            } label: {
                HStack(spacing: 7) {
                    ProfileAvatarView(
                        profile: appState.activeProfile,
                        displayName: appState.profileDisplayName(appState.activeProfile),
                        url: appState.profileAvatarURL(for: appState.activeProfile),
                        size: 28
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Workspace")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                        Text(appState.profileDisplayName(appState.activeProfile))
                            .scaledFont(.subheadline.weight(.semibold))
                            .lineLimit(2)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(minHeight: 48)
            }
            .disabled(appState.isProfileSwitching)
            .conduitGlassControl(cornerRadius: 18, tint: .conduitAccent.opacity(0.08))
            .accessibilityIdentifier("sidebar.workspace")

            Spacer(minLength: 0)

            Button {
                Haptics.selection()
                onRequestSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .conduitGlassControl(cornerRadius: 18)
            .accessibilityLabel("Settings")

            if presentation == .drawer {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .conduitGlassControl(cornerRadius: 18)
                .accessibilityLabel("Close sessions")
            }
        }
    }
}

/// The sidebar's tab bar with its glass surface, as the one named type
/// inside its glass group (issue 4539).
private struct SidebarTabRow: View {
    @Binding var selectedTabRaw: String

    private var selectedTab: SidebarTab {
        SidebarTab.migrated(rawValue: selectedTabRaw)
    }

    private func tabBar(iconOnly: Bool) -> some View {
        EqualWidthHStack(spacing: 6) {
            ForEach(SidebarTab.allCases, id: \.self) { tab in
                Button {
                    withAnimation(ConduitMotion.response) {
                        Haptics.selection()
                        selectedTabRaw = tab.rawValue
                    }
                } label: {
                    Group {
                        if iconOnly {
                            Label(tab.displayName, systemImage: tab.icon)
                                .labelStyle(.iconOnly)
                                .conduitFixedGlyph()
                        } else {
                            Label(tab.displayName, systemImage: tab.icon)
                                .lineLimit(1)
                        }
                    }
                    .scaledFont(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 40)
                    .foregroundStyle(selectedTab == tab ? .primary : .secondary)
                    .background(
                        selectedTab == tab ? Color.conduitAccent.opacity(0.16) : .clear,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityShowsLargeContentViewer {
                    Label(tab.displayName, systemImage: tab.icon)
                }
                .accessibilityLabel(tab.displayName)
            }
        }
    }

    var body: some View {
        // Every tab drops to its icon together once the
        // names no longer fit their quarters (large text).
        ViewThatFits(in: .horizontal) {
            tabBar(iconOnly: false)
            tabBar(iconOnly: true)
        }
        .padding(4)
        .conduitGlassSurface(cornerRadius: 20, tint: .conduitAccent.opacity(0.05))
    }
}

/// The drawer's board takes each AppState change as it comes: it shows only
/// while its tab is picked, so nothing holds the changes back.
struct SidebarKanbanView: View {
    @StateObject private var updates: V2ShownUpdates

    init(appState: AppState) {
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: Self.defaultsKeys))
    }

    /// The Board's saved setting, read through these updates.
    static let defaultsKeys = [KanbanView.groupRunningByProfileKey]

    var body: some View {
        KanbanView()
            .environmentObject(updates)
    }
}

// MARK: - Session List

struct SessionList: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var searchText = ""
    @State private var showFilterOrder = false
    /// Reorder pinned chats, from a pinned row's menu (issue 1354).
    @State private var pinnedOrderTarget: PinnedChatsOrderTarget?
    @State private var showArchivedSessions = false
    /// Every pinned reply of the profile (#918).
    @State private var showPinnedReplies = false
    /// Every profile's chats waiting on the user (issue 1705).
    @State private var showNeedsYou = false
    @State private var showProjectCreator = false
    @State private var sessionPendingDeletion: SessionSummary?
    @State private var sessionPendingRename: SessionSummary?
    /// Usage Details, presented from this view: the drawer is a sheet, so
    /// the root view can't present another over it.
    @State private var sessionPendingUsage: SessionSummary?
    @State private var selectedProject: ProjectSummary?
    @State private var projectPendingRename: ProjectSummary?
    @State private var projectPendingDeletion: ProjectSummary?
    /// Parents the user expanded in the nested list (#556). Not persisted:
    /// every nest starts collapsed. Entries for rows that left the list
    /// are kept for the profile's lifetime, so a row that returns keeps
    /// its expansion.
    @State private var expandedNestIDs: Set<String> = []
    /// The list scrolling, the last nest toggle and the list's rebuilds,
    /// as V2's Chats list keeps them (issue 1583).
    @State private var listMoving = false
    @State private var toggleClock = ChatListSectionToggleClock()
    @State private var listGeneration = 0
    /// The last activation the reveal served and the ancestor path it
    /// revealed (NestRevealLatch).
    @State private var revealLatch = NestRevealLatch()
    /// One render's catalog walks, kept for that render (audit 1723): the
    /// chips, the status counts and the list each read a source's rows,
    /// which walked the whole catalog every time.
    @State private var renderMemo = V2ChatsRenderMemo()
    @AppStorage("conduit.sessionSourceFilter") private var selectedSourceRaw: String = "all"
    @AppStorage("conduit.sessionPresentation") private var sessionPresentationRaw = "sessions"
    /// Quick status filter (#454), layered on top of the source filter.
    @AppStorage("conduit.sessionStatusFilter") private var statusFilterRaw = ""
    /// A live filter saved while the gateway can't report live status reads
    /// as no filter, so the list doesn't empty out behind a hidden chip.
    private var statusFilter: SessionStatusFilter? {
        guard let filter = SessionStatusFilter(rawValue: statusFilterRaw) else { return nil }
        return visibleStatusFilters.contains(filter) ? filter : nil
    }

    private var visibleStatusFilters: [SessionStatusFilter] {
        SessionStatusFilter.allCases.filter { !$0.isLive || appState.liveSessionStatusAvailable }
    }

    private enum SessionPresentation: String {
        case sessions
        case projects
    }

    private var sessionPresentation: SessionPresentation {
        SessionPresentation(rawValue: sessionPresentationRaw) ?? .sessions
    }

    private var showingProjects: Bool {
        sessionPresentation == .projects
    }
    private var selectedSource: SessionSource? {
        get { selectedSourceRaw == "all" ? nil : SessionSource(rawValue: selectedSourceRaw) }
    }
    private func setSelectedSource(_ source: SessionSource?) {
        selectedSourceRaw = source?.rawValue ?? "all"
    }

    var body: some View {
        let _ = renderMemo.reset()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    Haptics.medium()
                    appState.startNewChat()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("New Chat")
                            .scaledFont(.subheadline.weight(.semibold))
                            .lineLimit(2)
                    }
                    .foregroundStyle(Color.conduitBackgroundColor)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.conduitAccent, in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .disabled(!appState.canTapNewChat)
                .opacity(appState.canTapNewChat ? 1 : 0.6)

                // A call of its own, not tied to the open chat: its work
                // runs as jobs on the Voice Jobs model.
                if appState.showsComposerVoiceButton {
                    Button {
                        Haptics.medium()
                        appState.dismissSidebarDrawer()
                        Task {
                            _ = await appState.openVoiceConversation(
                                PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: true, source: .newCall)
                            )
                        }
                    } label: {
                        Image(systemName: "waveform")
                            .scaledFont(.title3.weight(.semibold))
                            .conduitFixedGlyph()
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .conduitGlassControl(cornerRadius: 14)
                    .disabled(!appState.canStartPhoneVoiceConversation || appState.isVoiceInUse)
                    .accessibilityShowsLargeContentViewer {
                        Label(AppLocalization.string("New voice call"), systemImage: "waveform")
                    }
                    .accessibilityLabel(AppLocalization.string("New voice call"))
                    .accessibilityHint(appState.phoneVoiceUnavailableReason ?? AppLocalization.string("Starts a voice call that isn't tied to a chat", table: .chat))
                }

                Menu {
                    NeedsYouMenuEntry(store: appState.needsYou) { showNeedsYou = true }
                    Button {
                        Haptics.selection()
                        showFilterOrder = true
                    } label: {
                        Label(AppLocalization.string("Reorder filters", table: .chat), systemImage: "arrow.left.arrow.right")
                    }

                    Button {
                        Haptics.selection()
                        showArchivedSessions = true
                    } label: {
                        Label(AppLocalization.string("Archived conversations", table: .chat), systemImage: "archivebox")
                    }
                    Button {
                        Haptics.selection()
                        showPinnedReplies = true
                    } label: {
                        Label(AppLocalization.string("Pinned replies", table: .chat), systemImage: "pin")
                    }

                    Button {
                        Haptics.light()
                        appState.markAllSessionsRead()
                    } label: {
                        Label(AppLocalization.string("Mark all as read"), systemImage: "envelope.open")
                    }
                    // The saved rows aren't the live list it marks.
                    .disabled(appState.isShowingSavedChatList || !sourceRows(nil).contains { appState.isSessionUnread($0) })

                    Button {
                        Haptics.selection()
                        sessionPresentationRaw = SessionPresentation.projects.rawValue
                        showProjectCreator = true
                    } label: {
                        Label(AppLocalization.string("New project"), systemImage: "folder.badge.plus")
                    }
                    .disabled(!appState.supportsProjects || appState.projectsSeededFromSavedList)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .conduitGlassControl(cornerRadius: 14)
                .accessibilityLabel("Manage sessions")

                if showingProjects {
                    Button {
                        Haptics.selection()
                        showProjectCreator = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .conduitGlassControl(cornerRadius: 14)
                    .disabled(!appState.supportsProjects || appState.projectsSeededFromSavedList)
                    .accessibilityLabel("New project")
                }

                Button {
                    Haptics.selection()
                    withAnimation(ConduitMotion.response) {
                        sessionPresentationRaw = showingProjects ? SessionPresentation.sessions.rawValue : SessionPresentation.projects.rawValue
                    }
                } label: {
                    Image(systemName: showingProjects ? "list.bullet" : "folder")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .conduitGlassControl(cornerRadius: 14, tint: showingProjects ? .conduitAccent.opacity(0.14) : .clear)
                .accessibilityLabel(showingProjects ? AppLocalization.string("Show sessions") : AppLocalization.string("Browse projects", table: .chat))
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
            if !showingProjects {
                sourceFilters
                    .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
            }
            let layout = SidebarOfflineLayout.visibility(
                showingProjects: showingProjects,
                displayedSessionsEmpty: displayedSessions.isEmpty,
                isLoadingList: appState.isLoadingChatList
            )
            List {
                if showingProjects {
                    // Pinned chats from every project stay one tap away
                    // without leaving the folder view (#338).
                    let pinned = projectsViewPinnedSessions
                    if !pinned.isEmpty {
                        Section {
                            ForEach(pinned) { session in
                                sessionRow(session)
                            }
                        } header: {
                            pinnedHeader(count: pinned.count)
                        }
                    }
                    projectContent(hasPinnedSessions: !pinned.isEmpty)
                }
                if layout.loadingState {
                    ProgressView(AppLocalization.string("Loading chats…"))
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if layout.emptyState {
                    SessionListPlaceholderView(
                        placeholder: SessionListPlaceholder.resolve(
                            hasRows: false,
                            hasOfflineCopy: false,
                            catalogPhase: appState.sessionCatalogPhase,
                            isRefreshing: appState.isRefreshingSessionCatalog,
                            filteredOutRows: !appState.listedSessions.isEmpty || !appState.listedCronSessions.isEmpty
                        ),
                        emptyTitle: statusFilter?.emptyTitle
                            ?? (selectedSource == nil ? AppLocalization.string("No Sessions", table: .chat) : AppLocalization.string("No \(selectedSource!.label) Sessions", table: .chat)),
                        emptyDescription: searchText.isEmpty
                            ? statusFilter?.emptyDescription ?? AppLocalization.string("Sessions will appear here once created.", table: .chat)
                            : AppLocalization.string("Try a different search.", table: .chat),
                        emptySystemImage: statusFilter?.emptySystemImage ?? "tray",
                        retry: { Task { await appState.refreshSessionCatalog() } }
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                let sections = nestedSessionSections
                if layout.liveSections && !sections.pinned.isEmpty {
                    Section {
                        ForEach(sections.pinned) { node in
                            sessionNestRow(node, depth: 0)
                        }
                    } header: {
                        pinnedHeader(count: sections.pinned.count)
                    }
                }

                if layout.liveSections && !sections.recent.isEmpty {
                    Section(sections.pinned.isEmpty ? AppLocalization.string("Sessions") : AppLocalization.string("Recent")) {
                        ForEach(sections.recent) { node in
                            sessionNestRow(node, depth: 0)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: showingProjects ? AppLocalization.string("Search projects and pinned chats", table: .chat) : AppLocalization.string("Search sessions", table: .chat))
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
            .modifier(V2SectionListRecovery(moving: $listMoving, generation: $listGeneration))
            .id(listGeneration)
            .refreshable {
                await appState.refreshSessionCatalog()
            }
            // Rows that may be out of date say they're being read again
            // (issue 2706), as V2's Chats list does.
            .overlay { ChatListUpdatingPill(isUpdating: appState.showsChatListUpdating(overProjects: showingProjects)) }
            .onAppear { revealActiveNestAncestors() }
            .onChange(of: appState.activeSessionId) { _, _ in revealActiveNestAncestors() }
            // The row list covers a parent arriving, leaving, or changing
            // shape; a stored id backfilled into it can parent a row
            // without changing any id.
            .onChange(of: displayedSessions) { _, _ in revealActiveNestAncestors() }
            // Pinning a row moves it out of the nest it sat in.
            .onChange(of: appState.pinnedSessionIDs) { _, _ in revealActiveNestAncestors() }
            // Tags and call-chat links can parent a row without changing
            // the row list, so the reveal re-runs when they land too.
            .onChange(of: appState.voiceSessionTagsByKey) { _, _ in revealActiveNestAncestors() }
            .onChange(of: appState.voiceCallChatLinksRevision) { _, _ in revealActiveNestAncestors() }
            // Nest keys are ids, which another profile can reuse.
            .onChange(of: appState.activeProfile) { _, _ in
                expandedNestIDs = []
                revealLatch = NestRevealLatch()
                revealActiveNestAncestors()
            }
        }
        .sheet(isPresented: $showFilterOrder) {
            SessionFilterOrderSheet()
                .foldAwareDetents([.medium])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(item: $pinnedOrderTarget) { target in
            PinnedChatsOrderSheet(target: target)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showArchivedSessions) {
            ArchivedSessionsSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showPinnedReplies) {
            PinnedRepliesSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showNeedsYou) {
            NeedsYouSheet(store: appState.needsYou)
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(item: $selectedProject) { project in
            ProjectSessionsSheet(project: project)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showProjectCreator) {
            ProjectCreateSheet()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .task(id: appState.activeProfile) {
            await appState.refreshProjects()
        }
        // The list's first read once the connection is up, when the
        // connect's own catalog sync settled without publishing one.
        .task(id: "\(appState.activeProfile)|\(appState.isConnected)|\(appState.turnState == .synchronizing)") {
            await appState.loadSessionCatalogIfNeeded()
        }
        // Working / Needs input (#454) follow the gateway's live registry
        // while the list is on screen, and only while the app is: the loop
        // ends in the background instead of ticking to no effect.
        .task(id: "\(appState.activeProfile)|\(scenePhase == .background)") {
            guard scenePhase != .background else { return }
            await appState.runChatListPolling()
        }
        // Back in the app over the list: an old read is read again.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { appState.chatListBecameActive() }
        }
        .sheet(item: $projectPendingRename) { project in
            RenameSheet(
                title: AppLocalization.string("Rename project", table: .chat),
                placeholder: AppLocalization.string("Project name", table: .chat),
                initialText: project.title,
                normalize: { SessionRenameOperation.normalizedTitle($0, currentTitle: project.title) }
            ) { name in
                Task { Haptics.mutationCompleted(await appState.renameProject(project, to: name)) }
            }
        }
        .alert("Delete project?", isPresented: Binding(
            get: { projectPendingDeletion != nil },
            set: { if !$0 { projectPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let project = projectPendingDeletion else { return }
                projectPendingDeletion = nil
                Task { Haptics.mutationCompleted(await appState.deleteProject(project)) }
            }
            Button("Cancel", role: .cancel) { projectPendingDeletion = nil }
        } message: {
            Text(AppLocalization.string("This removes \(projectPendingDeletion?.title ?? "") from Hermes. Its folders, files and conversations are kept.", table: .chat))
        }
        .alert("Delete conversation?", isPresented: Binding(
            get: { sessionPendingDeletion != nil },
            set: { if !$0 { sessionPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = sessionPendingDeletion else { return }
                sessionPendingDeletion = nil
                Task { await appState.deleteSession(session) }
            }
            Button("Cancel", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
        .sheet(item: $sessionPendingRename) { session in
            RenameSheet.conversation(session) { title in
                Task { await appState.renameSession(session, to: title) }
            }
        }
        .sheet(item: $sessionPendingUsage) { session in
            SessionUsageSheet(session: session)
                .foldAwareDetents([.medium])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }

    }

    private var allSessions: [SessionSummary] {
        var listed = sourceRows(selectedSource)
        if let statusFilter {
            listed = listed.filter { matches($0, statusFilter) }
        }
        return listed
    }

    private func matches(_ session: SessionSummary, _ filter: SessionStatusFilter) -> Bool {
        switch filter {
        case .needsInput: return appState.sessionLiveStatus(session) == .needsInput
        case .working: return appState.sessionLiveStatus(session) == .working
        case .unread: return appState.isSessionUnread(session)
        }
    }

    /// Counted within the selected source, matching what the chip shows:
    /// every status in one walk, once a render.
    private func statusCount(_ filter: SessionStatusFilter) -> Int {
        renderMemo.statusCounts(selectedSource?.rawValue ?? "all") {
            var counts: [SessionStatusFilter: Int] = [:]
            let filters = visibleStatusFilters
            for session in sourceRows(selectedSource) {
                for filter in filters where matches(session, filter) {
                    counts[filter, default: 0] += 1
                }
            }
            return counts
        }[filter] ?? 0
    }

    /// The rows a source filter lists: cron runs only under Cron, plus the
    /// pinned ones in All (#485). Until this profile's live list lands, the
    /// rows it showed last time.
    private func sourceRows(_ source: SessionSource?) -> [SessionSummary] {
        renderMemo.sourceRows(source) {
            let listed = renderMemo.listed { (appState.listedSessions, appState.listedCronSessions) }
            return SidebarSourceRows.rows(
                sessions: listed.sessions,
                cronSessions: listed.cron,
                source: source,
                category: appState.sessionCategory,
                isPinned: appState.isSessionPinned,
                hasVoiceCalls: renderMemo.voiceCallChats { appState.voiceCallChatFilter() }
            )
        }
    }

    private var displayedSessions: [SessionSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allSessions }
        let rows = allSessions
        return SessionContentSearch.exactRows(rows, query: query) ?? rows.filter { sessionMatches($0, query: query) }
    }

    private func sessionMatches(_ session: SessionSummary, query: String) -> Bool {
        [session.title, session.model, session.id, appState.sessionCategory(for: session).label]
            .contains { $0.matchesChatSearch(query) }
    }

    /// The Projects view hides the source filters, so its Pinned section
    /// ignores them and lists pinned chats from every project.
    private var projectsViewPinnedSessions: [SessionSummary] {
        appState.arrangePinned(SidebarPinnedSessions.forProjectsView(
            sourceRows(nil),
            query: searchText,
            isPinned: appState.isSessionPinned,
            matches: sessionMatches
        ), session: { $0 })
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The Pinned header, whose touch-and-hold menu reorders the profile in
    /// use's pinned chats (issue 1354).
    private func pinnedHeader(count: Int) -> some View {
        Text(AppLocalization.string("Pinned"))
            .reorderPinnedChatsMenu(isOn: count > 1) {
                pinnedOrderTarget = PinnedChatsOrderTarget(profile: appState.activeProfile)
            }
    }

    /// A search that only matches pinned chats shows them without a "No
    /// Matching Projects" state under them.
    @ViewBuilder
    private func projectContent(hasPinnedSessions: Bool) -> some View {
        let unreadProjects = appState.projectsWithUnread()
        if appState.projectsLoading && displayedProjects.isEmpty {
            ProgressView("Loading projects…")
                .frame(maxWidth: .infinity, minHeight: 140)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        } else if displayedProjects.isEmpty && hasPinnedSessions && isSearching {
            EmptyView()
        } else if displayedProjects.isEmpty {
            ContentUnavailableView(
                isSearching ? AppLocalization.string("No Matching Projects", table: .chat) : AppLocalization.string("No Projects", table: .chat),
                systemImage: "folder",
                description: Text(!isSearching
                    ? AppLocalization.string("Projects you make here or in Hermes Desktop show here.", table: .chat)
                    : AppLocalization.string("Try a different search.", table: .chat))
            )
        } else {
            Section("Projects") {
                ForEach(displayedProjects) { project in
                    Button {
                        Haptics.light()
                        selectedProject = project
                    } label: {
                        ProjectRow(project: project, chatCount: appState.shownChatCount(of: project), isUnread: unreadProjects.contains(project.listID))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(unreadProjects.contains(project.listID) ? AppLocalization.string("Unread") : "")
                    .accessibilityHint(appState.isProjectEditable(project)
                        ? AppLocalization.string("Opens the conversations in this project. Swipe or touch and hold to rename or delete it.", table: .chat)
                        : AppLocalization.string("Opens the conversations in this project.", table: .chat))
                    .projectActionsMenu(isEnabled: appState.isProjectEditable(project)) {
                        Button {
                            Haptics.selection()
                            DispatchQueue.main.async { projectPendingRename = project }
                        } label: {
                            Label(AppLocalization.string("Rename…"), systemImage: "pencil")
                        }
                        .disabled(appState.isProjectMutationInFlight)
                        Button(role: .destructive) {
                            Haptics.warning()
                            projectPendingDeletion = project
                        } label: {
                            Label(AppLocalization.string("Delete"), systemImage: "trash")
                        }
                        .disabled(appState.isProjectMutationInFlight)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if appState.isProjectEditable(project) {
                            // Not a destructive role: that removes the row before the
                            // confirmation is answered, and on a Mac it can blank the list (#1364).
                            Button {
                                Haptics.warning()
                                projectPendingDeletion = project
                            } label: {
                                Label(AppLocalization.string("Delete"), systemImage: "trash")
                            }
                            .tint(.red)
                            .disabled(appState.isProjectMutationInFlight)
                            Button {
                                Haptics.selection()
                                DispatchQueue.main.async { projectPendingRename = project }
                            } label: {
                                Label(AppLocalization.string("Rename…"), systemImage: "pencil")
                            }
                            .tint(.conduitAccent)
                            .disabled(appState.isProjectMutationInFlight)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                }
            }
        }
    }

    private var displayedProjects: [ProjectSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // In the order the V2 Projects heading picks (ProjectOrder).
        let projects = appState.arrangedProjects(appState.projects)
        guard !query.isEmpty else { return projects }
        return projects.filter { project in
            project.title.matchesChatSearch(query)
                || appState.shownPreviews(of: project).contains { $0.title.matchesChatSearch(query) }
        }
    }

    /// One walk for every chat source (`sourcesWithRows`), rather than
    /// listing each source's rows to see whether it has any.
    private var availableSources: [SessionSource] {
        let listed = renderMemo.listed { (appState.listedSessions, appState.listedCronSessions) }
        let withRows = SidebarSourceRows.sourcesWithRows(
            sessions: listed.sessions,
            category: appState.sessionCategory,
            hasVoiceCalls: renderMemo.voiceCallChats { appState.voiceCallChatFilter() }
        )
        let hasRuns = listed.cron.contains { !$0.isArchived }
        return appState.sessionFilterOrder.filter { $0 == .cron ? hasRuns : withRows.contains($0) }
    }

    /// The Pinned and Recent rows, voice-spawned sessions nested under the
    /// session that started them (#556), a pinned chat's included (#606).
    /// A search or a status filter is a lookup, not a browse: it flattens
    /// the list to the matching rows.
    private var nestedSessionSections: (pinned: [SessionNesting.Node], recent: [SessionNesting.Node]) {
        let sections = SessionNesting.sections(
            displayedSessions,
            query: searchText,
            statusFilterActive: statusFilter != nil,
            isPinned: appState.isSessionPinned,
            parentKeyOf: appState.sessionNestingParentKey
        )
        return (appState.arrangePinnedNodes(sections.pinned), sections.recent)
    }

    private var sourceFilters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                statusFilterMenu
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1, height: 18)
                    .accessibilityHidden(true)
                sourceFilter(title: AppLocalization.string("All"), count: sourceRows(nil).count, source: nil)
                ForEach(availableSources, id: \.self) { source in
                    sourceFilter(title: source.label, count: sourceRows(source).count, source: source)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
        }
    }

    /// One chip for Needs input, Working and Unread, so they don't crowd the
    /// source filters. Picking a status narrows whichever source filter is
    /// selected ("Unread" inside "Telegram"); picking it again clears it.
    private var statusFilterMenu: some View {
        let selected = statusFilter
        let waiting = visibleStatusFilters.filter { $0 != selected && statusCount($0) > 0 }
        return Menu {
            ForEach(visibleStatusFilters) { filter in
                Button {
                    withAnimation(ConduitMotion.response) {
                        Haptics.selection()
                        statusFilterRaw = selected == filter ? "" : filter.rawValue
                    }
                } label: {
                    if selected == filter {
                        Label("\(filter.title) \(String(statusCount(filter)))", systemImage: "checkmark")
                    } else {
                        Text("\(filter.title) \(String(statusCount(filter)))")
                    }
                }
                .accessibilityHint(filter.accessibilityHint)
            }
        } label: {
            HStack(spacing: 5) {
                if let selected {
                    Circle()
                        .fill(Color.conduitBackgroundColor)
                        .frame(width: 6, height: 6)
                    Text("\(selected.title) \(String(statusCount(selected)))")
                } else {
                    // A dot per status with something in it, so a chat
                    // waiting on you shows without opening the menu.
                    ForEach(waiting) { filter in
                        Circle().fill(filter.color).frame(width: 6, height: 6)
                    }
                    Text(AppLocalization.string("Status"))
                }
                Image(systemName: "chevron.down")
                    .scaledFont(.caption2.weight(.bold))
            }
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(selected == nil ? Color.secondary : Color.conduitBackgroundColor)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(selected?.color ?? Color.primary.opacity(0.07), in: Capsule())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        // The idle dots say which statuses have chats; VoiceOver hears them too.
        .accessibilityLabel(([AppLocalization.string("Status")]
            + (selected.map { [$0] } ?? waiting).map { "\($0.title) \(String(statusCount($0)))" })
            .joined(separator: ", "))
        .accessibilityAddTraits(selected == nil ? [] : .isSelected)
    }

    private func sourceFilter(title: String, count: Int, source: SessionSource?) -> some View {
        Button { withAnimation(ConduitMotion.response) { Haptics.selection()
                setSelectedSource(source) } } label: {
            Text("\(title) \(String(count))")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(selectedSource == source ? Color.conduitBackgroundColor : .secondary)
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(selectedSource == source ? Color.conduitAccent : Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Haptics.selection()
                showFilterOrder = true
            } label: {
                Label(AppLocalization.string("Reorder filters", table: .chat), systemImage: "arrow.left.arrow.right")
            }
        }
    }

    private func sessionRow(_ session: SessionSummary) -> some View {
        sessionRowChrome(sessionRowButton(session, nest: nil), session: session, nest: nil)
    }

    /// A row of the nested list's presentation (#556): the aggregate of
    /// its own and its children's signals, so a collapsed nest never hides
    /// a child's activity, and whether a parent's expander replaces the
    /// row's own chevron — a leaf keeps it. The unread dot is a summary,
    /// and a parent's "Mark as read" clears it honestly: the toggle marks
    /// the whole nest read (AppState.markSessionNestRead).
    private struct SessionNestPresentation {
        var isUnread: Bool
        var liveStatus: SessionLiveStatus?
        var showsDisclosureIndicator: Bool
    }

    /// Row chrome metrics: each nested generation indents by this much.
    private enum SessionNestMetrics {
        static let indent: CGFloat = 26
    }

    /// The stable identity a nest's expansion is keyed on (see
    /// SessionNesting.nestKey).
    private func nestKey(_ session: SessionSummary) -> String {
        SessionNesting.nestKey(of: session)
    }

    /// The row's tap target: the card button itself. `nestParentTitle`
    /// names the row above for VoiceOver on a nested row whose own second
    /// line doesn't.
    private func sessionRowButton(_ session: SessionSummary, nest: SessionNestPresentation?, nestParentTitle: String? = nil) -> some View {
        Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            appState.openListedSession(session)
        } label: {
            SessionRow(
                session: session,
                isSelected: appState.isOpenChatRow(session),
                isPinned: appState.isSessionPinned(session),
                isUnread: nest?.isUnread ?? appState.isSessionUnread(session),
                liveStatus: nest?.liveStatus ?? appState.sessionLiveStatus(session),
                isVoiceJob: appState.isVoiceJobSession(session),
                category: appState.sessionCategory(for: session),
                detail: appState.guestStarterDetail(for: session),
                showsDisclosureIndicator: nest?.showsDisclosureIndicator ?? true
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(nestParentTitle.map { AppLocalization.string("From \($0)") } ?? ""))
        .accessibilityHint("Swipe or touch and hold for conversation actions.")
    }

    /// What every row of the sessions list carries — the touch-and-hold
    /// menu, the swipes, the row chrome — applied at the row's root,
    /// whether that root is the card alone or the card with its expander
    /// beside it. `nest` comes from the nested list, where a parent
    /// displays its children's activity and its "Mark as read" clears
    /// the nest. The saved list's rows (up while Conduit connects) take
    /// no actions: they would act on a list Hermes hasn't sent yet.
    private func sessionRowChrome<V: View>(
        _ content: V,
        session: SessionSummary,
        nest: NestReadToggle?
    ) -> some View {
        let isSavedRow = appState.isSavedChatRow(session)
        return content
            .conduitContextMenu(when: !isSavedRow) {
                SessionActionMenuItems(
                    session: session,
                    nest: nest,
                    onRename: { sessionPendingRename = session },
                    onDelete: { sessionPendingDeletion = session },
                    onReorderPinned: {
                        // Another combined dashboard's row reorders its own pins, as the V2 list's does.
                        if let far = appState.combinedChatDashboard(session) {
                            pinnedOrderTarget = PinnedChatsOrderTarget(scope: .farProfile(dashboardID: far, profile: session.profile ?? "default"))
                        } else {
                            pinnedOrderTarget = PinnedChatsOrderTarget(profile: appState.rowProfile(session))
                        }
                    },
                    onUsageDetails: { sessionPendingUsage = session }
                )
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if !isSavedRow {
                    Button {
                        Haptics.light()
                        appState.toggleSessionPinned(session)
                    } label: {
                        Label(appState.isSessionPinned(session) ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"), systemImage: appState.isSessionPinned(session) ? "pin.slash" : "pin")
                    }
                    .tint(.conduitAccent)

                    ReadStateToggleButton(session: session, nest: nest, inSwipe: true)
                        .tint(.blue)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !isSavedRow {
                    Button {
                        Task {
                            Haptics.mutationCompleted(await appState.archiveSession(session))
                        }
                    } label: {
                        Label(AppLocalization.string("Archive"), systemImage: "archivebox")
                    }
                    .tint(.orange)
                    .disabled(appState.isSessionMutationInFlight)

                    // Not a destructive role: that removes the row before the
                    // confirmation is answered, and on a Mac it can blank the list (#1364).
                    Button {
                        Haptics.warning()
                        sessionPendingDeletion = session
                    } label: {
                        Label(AppLocalization.string("Delete"), systemImage: "trash")
                    }
                    .tint(.red)
                    .disabled(appState.isSessionMutationInFlight)
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
    }

    /// One row of the nested list: the row itself plus, for a parent, its
    /// expander beside it, and its children once expanded (#556). The
    /// expander sits outside the row's own button so both keep clean hit
    /// targets. A nested row's VoiceOver value names the row above it —
    /// unless its own second line already does (a job's "From ‹call›").
    private func sessionNestRow(_ node: SessionNesting.Node, depth: Int, parentTitle: String? = nil) -> some View {
        let isExpanded = expandedNestIDs.contains(nestKey(node.session))
        let signals = SessionNesting.signals(
            node,
            isUnread: appState.isSessionUnread,
            liveStatus: appState.sessionLiveStatus
        )
        let nestParentTitle = SessionNesting.parentAccessibilityValueTitle(
            detail: appState.voiceSessionDetail(for: node.session),
            parentTitle: depth > 0 ? parentTitle : nil
        )
        let readToggle = SessionNesting.readToggleInputs(for: node, aggregateIsUnread: signals.isUnread)
        return Group {
            sessionRowChrome(
                HStack(spacing: 6) {
                    sessionRowButton(
                        node.session,
                        nest: SessionNestPresentation(
                            isUnread: signals.isUnread,
                            liveStatus: signals.liveStatus,
                            showsDisclosureIndicator: node.children.isEmpty
                        ),
                        nestParentTitle: nestParentTitle
                    )
                    if !node.children.isEmpty {
                        nestExpander(node: node, isExpanded: isExpanded)
                    }
                }
                // Today's chains stop at chat → call → job; the cap keeps
                // any future deeper shape from indenting off the screen.
                .padding(.leading, CGFloat(min(depth, 3)) * SessionNestMetrics.indent),
                session: node.session,
                nest: readToggle
            )
            if isExpanded {
                ForEach(node.children) { child in
                    // AnyView breaks the recursion: a nest row's opaque
                    // type can't be defined in terms of itself.
                    AnyView(sessionNestRow(child, depth: depth + 1, parentTitle: node.session.title))
                }
            }
        }
    }

    /// Expands the parents and grandparents of the open conversation, so a
    /// chat the drawer would otherwise hide reveals itself — even when the
    /// rows or the links that parent them land after the list first
    /// appeared. A collapse the user chose stands while they stay inside
    /// the nest and behind background triggers, but never hides the row
    /// they just opened; a path that grows under them — a late-landing
    /// parent link — still reveals, since the alternative is hiding the
    /// open row (NestRevealLatch). A runtime-id rebind of the same
    /// conversation counts as a new activation and reveals too.
    private func revealActiveNestAncestors() {
        let nest = activeNestAncestors
        guard let toExpand = revealLatch.reveal(
            active: appState.activeSessionId,
            ancestors: nest.keys,
            listHasRows: !displayedSessions.isEmpty,
            rowIsListed: nest.rowIsListed,
            hiddenAncestors: nest.keys.subtracting(expandedNestIDs)
        ) else { return }
        // A reveal isn't a tap on the expander: it lands at once (issue 1583).
        withNestToggle(rows: .max) {
            expandedNestIDs.formUnion(toExpand)
        }
    }

    /// A nest's rows slide only on a list at rest, for a short nest, once
    /// the last slide is over; otherwise they land at once, as V2's Chats
    /// list sections do (issue 1583).
    private func withNestToggle(rows: Int, _ change: () -> Void) {
        withListToggle(
            animates: toggleClock.animates(listMoving: listMoving, rows: rows),
            reduceMotion: reduceMotion,
            change
        )
    }

    /// The ancestors of the open conversation within the nested list, and
    /// whether its row is listed at all, ranked like the grouping itself
    /// (SessionNesting.ancestorKeys).
    private var activeNestAncestors: (keys: Set<String>, rowIsListed: Bool) {
        let sections = nestedSessionSections
        return SessionNesting.ancestorKeys(of: appState.activeSessionId ?? "", in: sections.pinned + sections.recent)
    }

    /// The expander's hint names the tap's effect (#556): hiding an
    /// expanded nest, showing a collapsed one.
    static func nestExpanderHint(isExpanded: Bool) -> String {
        AppLocalization.string(isExpanded ? "Hide sessions" : "Show sessions")
    }

    /// The parent's expand control: a count of everything it hides while
    /// collapsed, and a chevron that turns with the nest. Names the row
    /// it expands for VoiceOver.
    private func nestExpander(node: SessionNesting.Node, isExpanded: Bool) -> some View {
        Button {
            Haptics.light()
            // At most every descendant opens or closes.
            withNestToggle(rows: node.sessionsInNest.count - 1) {
                if isExpanded {
                    expandedNestIDs.remove(nestKey(node.session))
                } else {
                    expandedNestIDs.insert(nestKey(node.session))
                }
            }
        } label: {
            HStack(spacing: 4) {
                // The count keeps its slot while expanded, so the chevron
                // doesn't jump sideways on the toggle.
                Text(String(node.descendantCount))
                    .scaledFont(.caption2.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.listRowCap)
                    .foregroundStyle(Color.conduitAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.conduitAccent.opacity(0.15), in: Capsule())
                    .opacity(isExpanded ? 0 : 1)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.bold))
                    .conduitFixedGlyph()
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            // The target keeps its HIG minimum and grows with an
            // accessibility-size count.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(node.session.title) + Text(verbatim: ", ") + Text("\(node.descendantCount) sessions"))
        .accessibilityHint(Self.nestExpanderHint(isExpanded: isExpanded))
        .accessibilityValue(Text(AppLocalization.string(isExpanded ? "Expanded" : "Collapsed")))
    }
}

private struct SessionFilterOrderSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .active

    var body: some View {
        NavigationStack {
            ConduitList {
                Section {
                    ForEach(appState.sessionFilterOrder, id: \.self) { source in
                        Label(source.label, systemImage: source.iconName)
                            .foregroundStyle(source.color)
                    }
                    .onMove { from, to in
                        appState.moveSessionFilters(fromOffsets: from, toOffset: to)
                    }
                } footer: {
                    Text("Drag categories into the order you prefer. All remains first in the session drawer.")
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Session filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct ArchivedSessionsSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var sessionPendingDeletion: SessionSummary?

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                List {
                    if isLoading {
                        ProgressView("Loading archived conversations…")
                            .frame(maxWidth: .infinity, minHeight: 140)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else if displayedSessions.isEmpty {
                        ContentUnavailableView(
                            searchText.isEmpty ? AppLocalization.string("Nothing archived", table: .chat) : AppLocalization.string("No matching conversations", table: .chat),
                            systemImage: "archivebox",
                            description: Text("Archived conversations stay here until you restore or permanently delete them.")
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(displayedSessions) { session in
                            HStack(spacing: 10) {
                                SessionRow(
                                    session: session,
                                    isVoiceJob: appState.isVoiceJobSession(session),
                                    category: appState.sessionCategory(for: session),
                                    detail: appState.guestStarterDetail(for: session),
                                    showsDisclosureIndicator: false
                                )

                                VStack(spacing: 6) {
                                    Button {
                                        Task {
                                            Haptics.mutationCompleted(await appState.restoreArchivedSession(session))
                                        }
                                    } label: {
                                        Image(systemName: "arrow.uturn.backward")
                                            .scaledFont(.caption.weight(.bold))
                                            .frame(width: 34, height: 34)
                                    }
                                    .buttonStyle(.plain)
                                    .conduitGlassControl(cornerRadius: 12, tint: .conduitAccent.opacity(0.12))
                                    .accessibilityLabel("Restore \(session.title)")

                                    Button(role: .destructive) {
                                        Haptics.warning()
                                        sessionPendingDeletion = session
                                    } label: {
                                        Image(systemName: "trash")
                                            .scaledFont(.caption.weight(.bold))
                                            .frame(width: 34, height: 34)
                                    }
                                    .buttonStyle(.plain)
                                    .conduitGlassControl(cornerRadius: 12, tint: .red.opacity(0.12))
                                    .accessibilityLabel("Delete \(session.title)")
                                }
                                .disabled(appState.isSessionMutationInFlight)
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        }
                    }
                }
                .searchable(text: $searchText, prompt: AppLocalization.string("Search archived conversations", table: .chat))
                .scrollContentBackground(.hidden)
                .listStyle(.plain)
                .refreshable { await refresh() }
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                ConduitSheetHeader(title: AppLocalization.string("Archived conversations", table: .chat), close: { dismiss() })
            }
        }
        .task { await refresh() }
        .alert("Delete conversation?", isPresented: Binding(
            get: { sessionPendingDeletion != nil },
            set: { if !$0 { sessionPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = sessionPendingDeletion else { return }
                sessionPendingDeletion = nil
                Task { await appState.deleteSession(session) }
            }
            Button("Cancel", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
    }

    private var displayedSessions: [SessionSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let archived = appState.shownArchivedSessions
        guard !query.isEmpty else { return archived }
        return archived.filter { session in
            [session.title, session.model, session.id, appState.sessionCategory(for: session).label]
                .contains { $0.matchesChatSearch(query) }
        }
    }

    private func refresh() async {
        isLoading = true
        await appState.loadArchivedSessions()
        isLoading = false
    }
}

struct SessionRow: View {
    let session: SessionSummary
    var isSelected = false
    var isPinned = false
    /// Has activity the user hasn't seen (#454).
    var isUnread = false
    /// A turn is running, or it waits on the user (#454).
    var liveStatus: SessionLiveStatus? = nil
    /// Started as a Voice background job (issue #163).
    var isVoiceJob = false
    /// The filter the row is filed under (a voice tag's, else its source).
    var category: SessionSource? = nil
    /// Replaces the model on the second line (a saved call's engine, the
    /// call a voice job came from).
    var detail: String? = nil
    var showsDisclosureIndicator = true

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var icon: SessionSource { category ?? session.source }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon.iconName)
                .scaledFont(.caption.weight(.semibold))
                .conduitFixedGlyph()
                .foregroundStyle(icon.color)
                .frame(width: 30, height: 30)
                .background(icon.color.opacity(0.13), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(session.title)
                    .scaledFont(.subheadline.weight(isUnread ? .semibold : .medium))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                // Stacked at large text so the model doesn't truncate the time.
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        Text(detail ?? session.model)
                            .lineLimit(1)
                        Text(session.updatedLabel)
                    } else {
                        HStack(spacing: 5) {
                            Text(detail ?? session.model)
                            Text("•")
                            Text(session.updatedLabel)
                        }
                    }
                }
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
            switch liveStatus {
            case .needsInput?:
                Image(systemName: "exclamationmark.bubble.fill")
                    .scaledFont(.caption.weight(.bold))
                    .foregroundStyle(SessionStatusFilter.needsInput.color)
                    .accessibilityLabel(SessionStatusFilter.needsInput.title)
            case .working?:
                ProgressView()
                    .controlSize(.mini)
                    .tint(SessionStatusFilter.working.color)
                    .accessibilityLabel(SessionStatusFilter.working.title)
            case nil:
                EmptyView()
            }
            if isUnread {
                Circle()
                    .fill(SessionStatusFilter.unread.color)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel(SessionStatusFilter.unread.title)
            }
            if isVoiceJob, icon != .voiceJob {
                Image(systemName: "waveform")
                    .scaledFont(.caption2.weight(.bold))
                    .foregroundStyle(Color.conduitAura)
                    .accessibilityLabel("Started from voice")
            }
            if isPinned {
                Image(systemName: "pin.fill")
                    .scaledFont(.caption2.weight(.bold))
                    .foregroundStyle(.conduitAccent)
            }
            if showsDisclosureIndicator {
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.bold))
                    .foregroundStyle(isSelected ? Color.conduitAccent : Color.secondary.opacity(0.45))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isSelected ? Color.conduitAccent.opacity(0.15) : Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(isSelected ? Color.conduitAccent.opacity(0.34) : Color.white.opacity(0.08), lineWidth: 1)
        }
        .animation(ConduitMotion.response, value: isSelected)
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
    }
}

private extension View {
    /// Attaches a context menu only when there is something in it, so a
    /// row with no actions (Home, auto-discovered repos) gets no empty
    /// long-press preview.
    @ViewBuilder
    func projectActionsMenu<MenuItems: View>(
        isEnabled: Bool,
        @ViewBuilder menuItems: () -> MenuItems
    ) -> some View {
        if isEnabled {
            contextMenu(menuItems: menuItems)
        } else {
            self
        }
    }
}

/// A conversation's touch-and-hold actions, shared by the main session list,
/// a project's conversation list and the open chat's title, so all three
/// offer the same menu. Rename and Delete need a host-owned sheet or alert,
/// so the host supplies those two actions.
struct SessionActionMenuItems: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary
    var excludingProjectID: String? = nil
    /// What the row's read toggle addresses (#556 follow-up): nil = the
    /// row's own state (the chat title and project sheets), or the whole
    /// nest for a drawer parent whose dot is lit.
    var nest: NestReadToggle? = nil
    let onRename: () -> Void
    let onDelete: () -> Void
    /// Runs after a mutation that changes which list the row belongs in.
    var onChanged: () -> Void = {}
    /// Opens Reorder pinned chats for a pinned row (issue 1354); nil where
    /// the row isn't in a Pinned section (a chat's title, a project page).
    var onReorderPinned: (() -> Void)? = nil
    /// Opens Usage Details; nil opens it from the root view
    /// (`sessionUsageTarget`). A list inside a sheet (the drawer, a project)
    /// presents it itself, since the root can't present over that sheet.
    var onUsageDetails: (() -> Void)? = nil

    var body: some View {
        // Another combined dashboard's chat on screen (its row from that
        // dashboard's list): Rename, Pin/Unpin, Star, Done, Category, Read,
        // Mute, Archive and Delete, which run there or keep that dashboard's
        // own state; Move to Project stays on its own dashboard (desktop#1427).
        if session.combinedDashboardID != nil {
            renameButton
            Button {
                Haptics.light()
                appState.toggleSessionPinned(session)
            } label: {
                Label(
                    appState.isSessionPinned(session) ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                    systemImage: appState.isSessionPinned(session) ? "pin.slash" : "pin"
                )
            }
            if let onReorderPinned, appState.isSessionPinned(session) {
                Button {
                    Haptics.selection()
                    DispatchQueue.main.async { onReorderPinned() }
                } label: {
                    Label(AppLocalization.string("Reorder pinned chats", table: .chat), systemImage: "arrow.up.arrow.down")
                }
            }
            if V2ShellPreference.isOn {
                starButton
            }
            if appState.canMarkSessionDone(session) {
                DoneToggleButton(session: session)
            }
            // Filed on its own dashboard, under the headings All shows (issue 3899).
            if V2ShellPreference.isOn && appState.canFileChat(session) {
                ChatCategoryMenu(session: session)
            }
            ReadStateToggleButton(session: session, nest: nest)
            if appState.canMuteSession(session) {
                ChatMuteMenu(session: session)
            }
            archiveButton
            exportButton
            copyMenu
            deleteButton
        } else {
            allItems
        }
    }

    private var renameButton: some View {
        Button {
            Haptics.selection()
            // Next turn, once the menu has started closing: the rename sheet
            // isn't presented in the same update as the menu's dismissal.
            DispatchQueue.main.async { onRename() }
        } label: {
            Label(AppLocalization.string("Rename…"), systemImage: "pencil")
        }
        .disabled(appState.isSessionMutationInFlight)
    }

    private var starButton: some View {
        Button {
            Haptics.light()
            appState.toggleSessionStarred(session)
        } label: {
            Label(appState.isSessionStarred(session) ? AppLocalization.string("Unstar", table: .chat) : AppLocalization.string("Star", table: .chat), systemImage: appState.isSessionStarred(session) ? "star.slash" : "star")
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            Haptics.warning()
            onDelete()
        } label: {
            Label(AppLocalization.string("Delete"), systemImage: "trash")
        }
        .disabled(appState.isSessionMutationInFlight)
    }

    @ViewBuilder
    private var allItems: some View {
        renameButton

        Button {
            Haptics.light()
            appState.toggleSessionPinned(session)
        } label: {
            Label(appState.isSessionPinned(session) ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"), systemImage: appState.isSessionPinned(session) ? "pin.slash" : "pin")
        }

        if let onReorderPinned, appState.isSessionPinned(session) {
            Button {
                Haptics.selection()
                // Next turn, as Rename: the sheet waits for the menu to close.
                DispatchQueue.main.async { onReorderPinned() }
            } label: {
                Label(AppLocalization.string("Reorder pinned chats", table: .chat), systemImage: "arrow.up.arrow.down")
            }
        }

        // Only V2's Chats list has the Starred filter that lists them (#757).
        if V2ShellPreference.isOn {
            starButton
        }

        // Done chats: kept on the host, so every Conduit shows the mark.
        if appState.canMarkSessionDone(session) {
            DoneToggleButton(session: session)
        }

        // Chat categories (issue 3658): V2's Chats list draws the headings.
        if V2ShellPreference.isOn && appState.canFileChat(session) {
            ChatCategoryMenu(session: session)
        }

        ReadStateToggleButton(session: session, nest: nest)

        // Muted chats: kept on the host, which skips the pushes (ChatMutes).
        if appState.canMuteSession(session) {
            ChatMuteMenu(session: session)
        }

        // The chat's tokens and cost (issue 2699).
        Button {
            Haptics.selection()
            // Next turn, as Rename: the sheet waits for the menu to close.
            DispatchQueue.main.async {
                if let onUsageDetails { onUsageDetails() } else { appState.sessionUsageTarget = session }
            }
        } label: {
            Label(AppLocalization.string("Usage Details"), systemImage: "dollarsign.circle")
        }

        // A cron run keeps the job's workspace (#485). Another profile's
        // chat in All would land in this profile's projects.
        if session.source != .cron && !appState.isOtherProfileRow(session) {
            MoveToProjectMenu(session: session, excludingProjectID: excludingProjectID, onMoved: onChanged)
        }

        archiveButton

        exportButton

        copyMenu

        deleteButton
    }

    /// Copy Session ID and Copy Session Reference (desktop#1195): the
    /// chat's id, or the `@session:` reference Hermes resolves.
    private var copyMenu: some View {
        Menu {
            Button {
                copy(session.durableKey)
            } label: {
                Label(AppLocalization.string("Copy Session ID", table: .chat), systemImage: "number")
            }
            Button {
                copy(appState.sessionReference(session))
            } label: {
                Label(AppLocalization.string("Copy Session Reference", table: .chat), systemImage: "at")
            }
        } label: {
            Label(AppLocalization.string("Copy"), systemImage: "doc.on.doc")
        }
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        Haptics.success()
        UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Copied"))
    }

    /// Export Chat… (desktop issue 1069): Hermes' export of the chat, in the share sheet.
    private var exportButton: some View {
        Button {
            Haptics.selection()
            // Next turn, as Rename: the share sheet waits for the menu to close.
            DispatchQueue.main.async {
                Task { await appState.exportSession(session) }
            }
        } label: {
            Label(AppLocalization.string("Export Chat…", table: .chat), systemImage: "square.and.arrow.up")
        }
        .disabled(appState.isSessionMutationInFlight)
    }

    private var archiveButton: some View {
        Button {
            Task {
                let archived = await appState.archiveSession(session)
                Haptics.mutationCompleted(archived)
                if archived { onChanged() }
            }
        } label: {
            Label(AppLocalization.string("Archive"), systemImage: "archivebox")
        }
        .disabled(appState.isSessionMutationInFlight)
    }
}

/// A chat's Category submenu (issue 3658): the categories its chats are
/// in, New Category… and, for a filed chat, Remove from Category, as a
/// bot's on Bots Home.
struct ChatCategoryMenu: View {
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary

    var body: some View {
        BotCategoryMenu(
            current: appState.chatCategory(session),
            names: appState.listedChatCategories.names,
            onFile: { name in
                Haptics.selection()
                appState.fileChat(session, under: name)
            },
            onNew: {
                Haptics.selection()
                // Next turn, as Rename: the prompt waits for the menu to close.
                DispatchQueue.main.async { appState.chatCategoryPrompt = .new(session) }
            },
            onManage: {
                Haptics.selection()
                DispatchQueue.main.async { appState.chatCategoryPrompt = .manage }
            }
        )
    }
}

/// Mute Notifications (for 15 minutes, an hour, 3 hours, 8 hours, a day or
/// until unmuted) or Unmute Notifications for one conversation (ChatMutes).
struct ChatMuteMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary

    var body: some View {
        if let mute = appState.sessionMute(session) {
            Button {
                Haptics.light()
                appState.setSessionMute(session, duration: nil)
            } label: {
                Label(unmuteTitle(mute), systemImage: "bell")
            }
        } else {
            Menu {
                ForEach(ChatMutes.Duration.allCases) { duration in
                    Button(title(duration)) {
                        Haptics.light()
                        appState.setSessionMute(session, duration: duration)
                    }
                }
            } label: {
                Label(AppLocalization.string("Mute Notifications", table: .chat), systemImage: "bell.slash")
            }
        }
    }

    /// Says until when, for a timed mute.
    private func unmuteTitle(_ mute: ChatMutes.Mute) -> String {
        guard let until = mute.until else { return AppLocalization.string("Unmute Notifications", table: .chat) }
        let time = until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .shortened)
        return AppLocalization.string("Unmute (Muted Until \(time))", table: .chat)
    }

    private func title(_ duration: ChatMutes.Duration) -> String {
        switch duration {
        case .fifteenMinutes: AppLocalization.string("For 15 Minutes", table: .chat)
        case .oneHour: AppLocalization.string("For 1 Hour", table: .chat)
        case .threeHours: AppLocalization.string("For 3 Hours", table: .chat)
        case .eightHours: AppLocalization.string("For 8 Hours", table: .chat)
        case .oneDay: AppLocalization.string("For 1 Day", table: .chat)
        case .untilUnmuted: AppLocalization.string("Until I Unmute", table: .chat)
        }
    }
}

/// Mark as Done / Mark as Not Done for one conversation (Done chats).
struct DoneToggleButton: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary
    /// A row swipe's short label (see `ReadStateToggleButton.inSwipe`).
    var inSwipe = false

    var body: some View {
        let done = appState.isSessionDone(session)
        Button {
            Haptics.light()
            appState.setSessionDone(session, done: !done)
        } label: {
            Label(
                title(done: done),
                systemImage: done ? "arrow.uturn.backward.circle" : "checkmark.circle"
            )
        }
    }

    private func title(done: Bool) -> String {
        if inSwipe {
            return done ? AppLocalization.string("Mark Not Done", table: .chat) : AppLocalization.string("Mark Done", table: .chat)
        }
        return done ? AppLocalization.string("Mark as Not Done", table: .chat) : AppLocalization.string("Mark as Done", table: .chat)
    }
}

/// Mark as read / Mark as unread for one conversation (#454). Writes Hermes'
/// shared read flag too, so Hermes Desktop follows.
struct ReadStateToggleButton: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary
    /// What the toggle addresses (#556): a parent displays its children's
    /// activity, and its "Mark as read" clears the whole nest — non-nil
    /// IS the lit dot. Nil reads the row's own state, as every flat row.
    var nest: NestReadToggle? = nil
    /// A row swipe's short label (Mark Read, Mark Unread): iOS lays a swipe's
    /// buttons out at their labels' full width and never wraps or shrinks
    /// them, so "Mark as …" in Russian or German pushed the last buttons
    /// off the screen. The touch-and-hold menu keeps the full wording.
    var inSwipe = false

    var body: some View {
        // A nest rides along only with its lit dot: non-nil is the
        // displayed-unread state itself.
        let isUnread = nest != nil || appState.isSessionUnread(session)
        let button = Button {
            Haptics.light()
            if isUnread {
                if let nest {
                    appState.markSessionNestRead(nest.sessions)
                } else {
                    appState.markSessionRead(session)
                }
            } else {
                appState.markSessionUnread(session)
            }
        } label: {
            Label(
                title(isUnread: isUnread),
                systemImage: isUnread ? "envelope.open" : "envelope.badge"
            )
        }
        if nest != nil {
            // A parent's read toggle speaks its wider scope: this clears
            // the whole nest, not just the row.
            button.accessibilityHint(AppLocalization.string("Marks this conversation and its sessions as read", table: .chat))
        } else {
            button
        }
    }

    private func title(isUnread: Bool) -> String {
        if inSwipe {
            return isUnread ? AppLocalization.string("Mark Read", table: .chat) : AppLocalization.string("Mark Unread", table: .chat)
        }
        return isUnread ? AppLocalization.string("Mark as read", table: .chat) : AppLocalization.string("Mark as unread", table: .chat)
    }
}

/// Quick status filters in the session list (#454).
enum SessionStatusFilter: String, CaseIterable, Identifiable {
    case needsInput
    case working
    case unread

    var id: String { rawValue }

    /// Filled from the gateway's `session.active_list`, not from local state.
    var isLive: Bool { self != .unread }

    var title: String {
        switch self {
        case .needsInput: return AppLocalization.string("Needs input", table: .chat)
        case .working: return AppLocalization.string("Working")
        case .unread: return AppLocalization.string("Unread")
        }
    }

    var color: Color {
        switch self {
        case .needsInput: return .orange
        case .working: return .green
        case .unread: return .blue
        }
    }

    var accessibilityHint: String {
        switch self {
        case .needsInput: return AppLocalization.string("Shows only chats waiting on your answer or approval", table: .chat)
        case .working: return AppLocalization.string("Shows only chats where Hermes is working", table: .chat)
        case .unread: return AppLocalization.string("Shows only chats with replies you haven't seen", table: .chat)
        }
    }

    var emptyTitle: String {
        switch self {
        case .needsInput: return AppLocalization.string("Nothing Needs You", table: .chat)
        case .working: return AppLocalization.string("Nothing Running", table: .chat)
        case .unread: return AppLocalization.string("No Unread Chats", table: .chat)
        }
    }

    var emptyDescription: String {
        switch self {
        case .needsInput: return AppLocalization.string("No chat is waiting on your answer.", table: .chat)
        case .working: return AppLocalization.string("No chat has a reply in progress.", table: .chat)
        case .unread: return AppLocalization.string("You're all caught up.", table: .chat)
        }
    }

    var emptySystemImage: String {
        switch self {
        case .needsInput: return "checkmark.bubble"
        case .working: return "moon.zzz"
        case .unread: return "envelope.open"
        }
    }
}

/// The session row's "Move to Project" submenu. Hidden when the gateway has
/// no projects capability or no project with a folder to move into.
struct MoveToProjectMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let session: SessionSummary
    var excludingProjectID: String? = nil
    var onMoved: () -> Void = {}

    var body: some View {
        let currentProjectID = excludingProjectID ?? appState.knownProjectID(for: session)
        let targets = appState.projectMoveTargets.filter { $0.id != currentProjectID }
        if !targets.isEmpty {
            Menu {
                ForEach(targets) { project in
                    Button(project.title) {
                        Haptics.selection()
                        Task {
                            let moved = await appState.moveSession(session, to: project)
                            Haptics.mutationCompleted(moved)
                            if moved { onMoved() }
                        }
                    }
                }
            } label: {
                Label(AppLocalization.string("Move to Project", table: .chat), systemImage: "folder")
            }
            // `moveSession` refuses while ANY conversation mutation runs.
            .disabled(appState.isSessionMutationInFlight)
        }
    }
}

private struct ProjectRow: View {
    let project: ProjectSummary
    /// Nil where it would count a Private guest's chats.
    let chatCount: Int?
    /// A chat in the project has a reply the user hasn't seen (issue 1496).
    var isUnread = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: project.isHome ? "house.fill" : "folder.fill")
                .scaledFont(.caption.weight(.semibold))
                .conduitFixedGlyph()
                .foregroundStyle(project.isHome ? Color.conduitAccent : .orange)
                .frame(width: 30, height: 30)
                .background((project.isHome ? Color.conduitAccent : .orange).opacity(0.13), in: Circle())
                .overlay(alignment: .topTrailing) {
                    if isUnread {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 9, height: 9)
                            .offset(x: 1, y: -1)
                    }
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(project.title)
                    .scaledFont(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let chatCount {
                    Text("\(chatCount) conversations")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .scaledFont(.caption2.weight(.bold))
                .foregroundStyle(Color.secondary.opacity(0.45))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        }
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
    }
}

private struct ProjectSessionsSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let project: ProjectSummary
    @State private var detail: ProjectSessionDetail?
    /// The profile the chats shown were read through: a switch while the
    /// sheet is open (CarPlay, a widget) doesn't rename them.
    @State private var detailProfile: String?
    @State private var isLoading = true
    /// A read that failed with nothing to keep: the sheet says so and offers a
    /// retry, rather than drawing an empty list. A failed re-read keeps what
    /// the sheet already lists and leaves this alone.
    @State private var loadFailed = false
    @State private var sessionPendingDeletion: SessionSummary?
    @State private var sessionPendingRename: SessionSummary?
    /// Usage Details, presented from this view: the drawer is a sheet, so
    /// the root view can't present another over it.
    @State private var sessionPendingUsage: SessionSummary?

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                List {
                    // Whose chats these are: the sheet lists one profile's
                    // (issue 1761), once a read has listed them.
                    if detail != nil, ProjectProfileLabel.shows(in: appState) {
                        ProjectProfileLabel(profile: detailProfile)
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    if isLoading {
                        ProgressView(AppLocalization.string("Loading conversations…"))
                            .frame(maxWidth: .infinity, minHeight: 140)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else if loadFailed, detail == nil {
                        ContentUnavailableView {
                            Label(AppLocalization.string("Conversations unavailable"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(AppLocalization.string("Couldn't load this project's conversations."))
                        } actions: {
                            Button(AppLocalization.string("Try Again")) {
                                Task { await load() }
                            }
                            // Offline it couldn't run; reconnecting reloads.
                            .disabled(!appState.isConnected)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else if let detail, detail.lanes.isEmpty {
                        ContentUnavailableView {
                            Label(AppLocalization.string("No Conversations"), systemImage: "tray")
                        } description: {
                            Text(AppLocalization.string("This project does not have any conversations yet."))
                        } actions: {
                            if newConversationPath != nil {
                                Button(AppLocalization.string("New conversation"), action: startNewConversation)
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else if let detail {
                        ForEach(detail.lanes) { lane in
                            Section(lane.title) {
                                ForEach(lane.sessions) { session in
                                    Button {
                                        appState.dismissSidebarDrawer(opening: true)
                                        dismiss()
                                        appState.requestOpenSession(session.id)
                                    } label: {
                                        SessionRow(
                                            session: session,
                                            isSelected: appState.isOpenChatRow(session),
                                            isPinned: appState.isSessionPinned(session),
                                            isUnread: appState.isSessionUnread(session),
                                            liveStatus: appState.sessionLiveStatus(session),
                                            isVoiceJob: appState.isVoiceJobSession(session),
                                            category: appState.sessionCategory(for: session),
                                            detail: appState.guestStarterDetail(for: session)
                                        )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityHint(AppLocalization.string("Swipe or touch and hold for conversation actions."))
                                    .contextMenu {
                                        SessionActionMenuItems(
                                            session: session,
                                            excludingProjectID: project.id,
                                            onRename: { sessionPendingRename = session },
                                            onDelete: { sessionPendingDeletion = session },
                                            onChanged: reloadDetail,
                                            onUsageDetails: { sessionPendingUsage = session }
                                        )
                                    }
                                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                        Button {
                                            Haptics.light()
                                            appState.toggleSessionPinned(session)
                                        } label: {
                                            Label(appState.isSessionPinned(session) ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"), systemImage: appState.isSessionPinned(session) ? "pin.slash" : "pin")
                                        }
                                        .tint(.conduitAccent)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button {
                                            Task {
                                                let archived = await appState.archiveSession(session)
                                                Haptics.mutationCompleted(archived)
                                                if archived { reloadDetail() }
                                            }
                                        } label: {
                                            Label(AppLocalization.string("Archive"), systemImage: "archivebox")
                                        }
                                        .tint(.orange)
                                        .disabled(appState.isSessionMutationInFlight)

                                        // Not a destructive role: that removes the row before the
                                        // confirmation is answered, and on a Mac it can blank the list (#1364).
                                        Button {
                                            Haptics.warning()
                                            sessionPendingDeletion = session
                                        } label: {
                                            Label(AppLocalization.string("Delete"), systemImage: "trash")
                                        }
                                        .tint(.red)
                                        .disabled(appState.isSessionMutationInFlight)
                                    }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                                }
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .listStyle(.plain)
            }
            .navigationTitle(project.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if newConversationPath != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: startNewConversation) {
                            Image(systemName: "plus.bubble")
                        }
                        .accessibilityLabel("New conversation in \(project.title)")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: project.id) { await load() }
        .onChange(of: appState.isConnected) { _, isConnected in
            guard isConnected, detail == nil else { return }
            Task { await load() }
        }
        .alert("Delete conversation?", isPresented: Binding(
            get: { sessionPendingDeletion != nil },
            set: { if !$0 { sessionPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = sessionPendingDeletion else { return }
                sessionPendingDeletion = nil
                Task {
                    if await appState.deleteSession(session) { reloadDetail() }
                }
            }
            Button("Cancel", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
        .sheet(item: $sessionPendingRename) { session in
            RenameSheet.conversation(session) { title in
                Task {
                    if await appState.renameSession(session, to: title) { reloadDetail() }
                }
            }
        }
        .sheet(item: $sessionPendingUsage) { session in
            SessionUsageSheet(session: session)
                .foldAwareDetents([.medium])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
    }

    /// A page opened from the saved Chats list before Hermes answered says
    /// it's loading until Hermes is connected, then loads.
    private func load() async {
        guard appState.isConnected else { return }
        isLoading = true
        loadFailed = false
        await loadDetail()
        // Nothing listed and nothing read: say so, and offer the retry. A read
        // that failed after an earlier one listed the project keeps those rows
        // (loadDetail leaves them) and isn't a failure to show.
        loadFailed = detail == nil
        isLoading = false
    }

    private func reloadDetail() {
        Task { await loadDetail() }
    }

    /// Read through the profile in use, and named by it.
    private func loadDetail() async {
        let profile = appState.activeProfile
        // A failed re-read (the profile changed under the sheet) keeps
        // what it listed rather than blanking it.
        guard let read = await appState.loadProjectSessions(project) else { return }
        detail = read
        detailProfile = profile
    }

    private var newConversationPath: String? {
        guard let path = project.primaryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return path
    }

    private func startNewConversation() {
        guard let path = newConversationPath else { return }
        appState.dismissSidebarDrawer(opening: true)
        dismiss()
        Task { await appState.createNewSession(cwd: path) }
    }
}

struct ProjectCreateSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folders: [String] = []
    @State private var idea = ""
    @State private var showFolderPicker = false
    @State private var isCreating = false
    @State private var validationMessage: String?
    /// The project this sheet made when its idea couldn't be saved: the
    /// sheet then only saves the idea, and the project is no clash.
    @State private var madeProjectID: String?
    /// The first folder that project was made with: Save Idea writes there.
    @State private var madeProjectFolder: String?
    /// The profile it was made in: Save Idea writes through that one.
    @State private var madeProjectProfile: String?
    /// And the Hermes it was made on, which Save Idea writes to or not at all.
    @State private var madeProjectDashboard: UUID?
    /// The dashboard and profile this sheet opened on: Create makes the
    /// project there or not at all (`AppState.ProjectCreateScope`).
    @State private var openedOn: AppState.ProjectCreateScope?

    /// A name or folder another project already has (issue 1661).
    private var clash: String? {
        madeProjectID == nil ? appState.projectCreationProblem(name: name, folders: folders) : nil
    }

    private var canCreate: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !folders.isEmpty && !isCreating && clash == nil
    }

    var body: some View {
        NavigationStack {
            // Settings' own page, as Edit Bot (Eric 2026-11-05).
            SettingsDetailContainer {
                ConduitSettingsSection(title: AppLocalization.string("Name"), symbol: "folder.badge.plus", tint: .conduitAccent) {
                    TextField("e.g. Skunkworks", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.words)
                        .disabled(madeProjectID != nil || isCreating)
                    Text("Name a workspace and add one or more folders.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    // Projects belong to a profile: the new one goes to the
                    // profile whose projects the list shows, so it shows
                    // there at once (issue 1661).
                    LabeledContent(AppLocalization.string("Profile"), value: appState.profileDisplayName(madeProjectProfile ?? openedOn?.profile ?? appState.activeProfile))
                    Text(AppLocalization.string("New projects go to the profile named above, on the dashboard this form opened on. To make one in another profile, switch to it, then open New Project.", table: .chat))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }

                ConduitSettingsSection(title: AppLocalization.string("Folders", table: .chat), symbol: "folder", tint: .blue) {
                    if folders.isEmpty {
                        Text("No folders added yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { folder in
                        HStack {
                            Label(folder, systemImage: "folder.fill")
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            // Once the project is made, Save Idea writes to
                            // the folder it was made with.
                            if madeProjectID == nil {
                                Button {
                                    folders.removeAll { $0 == folder }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isCreating)
                                .accessibilityLabel(Text(AppLocalization.string("Remove \(folder)")))
                            }
                        }
                    }
                    Button {
                        validationMessage = nil
                        showFolderPicker = true
                    } label: {
                        Label(AppLocalization.string("Add folder", table: .chat), systemImage: "plus")
                    }
                    .buttonStyle(.settings)
                    .disabled(madeProjectID != nil || isCreating)
                }

                ConduitSettingsSection(title: AppLocalization.string("Idea (optional)", table: .chat), symbol: "lightbulb", tint: .yellow) {
                    TextField("", text: $idea, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(5...12)
                        .accessibilityLabel(Text(AppLocalization.string("Idea (optional)", table: .chat)))
                    Text(AppLocalization.string("Saved as IDEA.md in the first folder, as in Hermes Desktop, unless the folder already has one.", table: .chat))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let message = clash ?? validationMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 16)
                }
            }
            // A failed create's message goes once the name or folders
            // change, so it never stands in for the current problem.
            .onChange(of: name) { _, _ in clearStaleMessage() }
            .onChange(of: folders) { _, _ in clearStaleMessage() }
            .onAppear { if openedOn == nil { openedOn = appState.projectCreateScope } }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await createProject() }
                    } label: {
                        if isCreating {
                            ProgressView()
                        } else if madeProjectID != nil {
                            Text(AppLocalization.string("Save Idea", table: .chat))
                        } else {
                            Text("Create")
                        }
                    }
                    .disabled(!canCreate)
                }
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            ProjectFolderPickerSheet(rootPath: appState.projectFolderPickerRoot) { folder in
                if !folders.contains(folder) { folders.append(folder) }
            }
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environmentObject(appState)
        }
    }

    private func clearStaleMessage() {
        if madeProjectID == nil { validationMessage = nil }
    }

    /// The sheet closes only when the project was made with all it was
    /// given: a message stays on screen with the idea still in its field.
    private func createProject() async {
        isCreating = true
        if madeProjectID != nil, let folder = madeProjectFolder {
            let saved = await appState.saveProjectIdea(idea, in: folder,
                                                       profile: madeProjectProfile ?? appState.activeProfile,
                                                       dashboard: madeProjectDashboard)
            isCreating = false
            if saved { dismiss() }
            return
        }
        validationMessage = nil
        let firstFolder = folders.first
        let scope = openedOn ?? appState.projectCreateScope
        let profile = scope.profile
        let dashboard = scope.dashboard
        let outcome = await appState.createProject(name: name, folders: folders, idea: idea, openedOn: scope)
        isCreating = false
        switch outcome {
        case .created:
            dismiss()
        case .ideaUnsaved(let projectID, let message):
            madeProjectID = projectID
            madeProjectFolder = firstFolder
            madeProjectProfile = profile
            madeProjectDashboard = dashboard
            validationMessage = message
        case .failed(let message):
            validationMessage = message ?? AppLocalization.string("Hermes could not create this project.", table: .chat)
        }
    }
}

/// Hermes' folders, from where the chat works (or Home's): into a folder,
/// out to the one holding it, and a new folder with the plugin (issue 1661).
/// The folders are the Hermes host's, so it browses them rather than the
/// device's own. The Folder's Open Folder… uses it too, for the open
/// chat's profile (issue 1438).
struct ProjectFolderPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let rootPath: String
    /// Whose folders: the profile in use when nil.
    var profile: String? = nil
    /// Another combined dashboard's chat open in place: its own dashboard's
    /// folders, through that dashboard's kept connection.
    var far: FarChatOwner? = nil
    let onChoose: (String) -> Void
    @State private var currentPath = ""
    @State private var entries: [WorkspaceEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var asksFolderName = false
    @State private var newFolderName = ""
    @State private var asksFolderPath = false
    @State private var typedPath = ""
    /// Counts the folders opened: a listing that comes back after a later
    /// one was asked for is dropped, so the picker never moves back to a
    /// folder the user left.
    @State private var opened = 0

    private var parentPath: String? {
        currentPath.isEmpty ? nil : AppState.parentWorkspacePath(currentPath)
    }

    /// No folder yet, or the host's home folder whose path Hermes hasn't
    /// named (an empty one): nothing to choose or make a folder in.
    private var unsettled: Bool {
        !AppState.isSettledPickerFolder(currentPath)
    }

    /// The host's home folder listed, and empty: Hermes named no path in
    /// it, so nothing here can be chosen. A typed path goes on from there.
    private var homeListsEmpty: Bool {
        AppState.pickerSaysHomeEmpty(at: currentPath, loading: isLoading, failed: errorMessage != nil)
    }

    /// Still at the empty home folder, a typed path that failed included:
    /// Type a Folder Path stays, so a mistyped path can be corrected.
    private var atEmptyHome: Bool {
        AppState.pickerOffersTypedPath(at: currentPath, loading: isLoading)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                List {
                    Section {
                        Text(currentPath)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if isLoading {
                        ProgressView("Loading folders…")
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else {
                        if let errorMessage {
                            if currentPath.isEmpty {
                                ContentUnavailableView(
                                    "Folder unavailable",
                                    systemImage: "folder.badge.questionmark",
                                    description: Text(errorMessage)
                                )
                            } else {
                                // A folder that couldn't open (outside what
                                // Hermes shows, or not writable) leaves the
                                // picker where it was.
                                Label(errorMessage, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                            }
                        }
                        if let parentPath {
                            Button {
                                Task { await open(parentPath) }
                            } label: {
                                Label(AppLocalization.string("Enclosing Folder", table: .chat), systemImage: "arrow.turn.left.up")
                            }
                            .foregroundStyle(.primary)
                        }
                        ForEach(entries.filter(\.isDirectory)) { entry in
                            Button {
                                Task { await open(entry.path) }
                            } label: {
                                Label(entry.name, systemImage: "folder.fill")
                            }
                            .foregroundStyle(.primary)
                        }
                        if appState.supportsWorkspaceFiles(far: far), !unsettled {
                            Button {
                                newFolderName = ""
                                asksFolderName = true
                            } label: {
                                Label(AppLocalization.string("New Folder", table: .chat), systemImage: "folder.badge.plus")
                            }
                        }
                        if homeListsEmpty {
                            Text(AppLocalization.string("Your Hermes host's home folder has no folders. Type a folder's path instead.", table: .chat))
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if atEmptyHome {
                            Button {
                                typedPath = ""
                                asksFolderPath = true
                            } label: {
                                Label(AppLocalization.string("Type a Folder Path", table: .chat), systemImage: "character.cursor.ibeam")
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Choose Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Choose") {
                        onChoose(currentPath)
                        dismiss()
                    }
                    .disabled(unsettled || isLoading)
                    .accessibilityHint(homeListsEmpty
                        ? Text(AppLocalization.string("Your Hermes host's home folder has no folders. Type a folder's path instead.", table: .chat))
                        : Text(verbatim: ""))
                }
            }
            .alert(AppLocalization.string("New Folder", table: .chat), isPresented: $asksFolderName) {
                TextField(AppLocalization.string("Name"), text: $newFolderName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(AppLocalization.string("Create")) {
                    Task { await makeFolder(newFolderName) }
                }
                .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            }
            .alert(AppLocalization.string("Type a Folder Path", table: .chat), isPresented: $asksFolderPath) {
                TextField(AppLocalization.string("Folder path", table: .chat), text: $typedPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(AppLocalization.string("Open")) {
                    let path = typedPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await open(path) }
                }
                .disabled(typedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            }
        }
        .task {
            await open(rootPath)
        }
    }

    /// On a failure the picker stays on the folder it showed.
    private func open(_ path: String) async {
        opened += 1
        let mine = opened
        isLoading = true
        errorMessage = nil
        do {
            let listed = if let profile {
                try await appState.workspaceDirectoryEntries(at: path, profile: profile, far: far)
            } else {
                try await appState.workspaceDirectoryEntries(at: path)
            }
            guard mine == opened else { return }
            currentPath = AppState.listedFolder(asked: path, entries: listed)
            entries = listed
        } catch {
            guard mine == opened else { return }
            if currentPath.isEmpty { entries = [] }
            errorMessage = UserFacingError.message(for: error)
        }
        isLoading = false
    }

    /// What a failed New Folder does to the picker. The host stopped
    /// waiting (504) and the folder may still be made: the folder it was
    /// made in is listed again, so a made one shows rather than being asked
    /// for twice (notifier issue 834). Neither that nor the error reaches a
    /// picker that has moved to another folder since.
    /// A folder opened since New Folder was asked for (`openedSince`)
    /// counts as moved on even while its listing is still out, since the
    /// folder shown changes only once that listing is in.
    static func afterFailedNewFolder(_ error: Error, in folder: String, showing: String,
                                     openedSince: Int = 0) -> (relists: Bool, saysSo: Bool) {
        guard showing == folder, openedSince == 0 else { return (false, false) }
        if case DashboardTicketBridgeError.http(status: 504, _) = error { return (true, true) }
        return (false, true)
    }

    /// Made inside the folder shown, then opened, ready to choose.
    private func makeFolder(_ name: String) async {
        let folder = currentPath
        let asked = opened
        do {
            if let made = try await appState.makeProjectFolder(named: name, in: folder, profile: profile, far: far) {
                await open(made)
            }
        } catch {
            let after = Self.afterFailedNewFolder(error, in: folder, showing: currentPath, openedSince: opened - asked)
            if after.relists { await open(folder) }
            // Asked again after the listing (the one open this made set
            // aside): the user may have moved on during it.
            let since = opened - asked - (after.relists ? 1 : 0)
            if Self.afterFailedNewFolder(error, in: folder, showing: currentPath, openedSince: since).saysSo {
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }
}

// MARK: - Cron List

struct CronList: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject var appState: AppState
    @State private var searchText = ""
    @State private var selectedJob: CronJob?
    /// The Jobs list shows a few rows until expanded (#485), so the runs
    /// below it stay in reach.
    @AppStorage("conduit.cronJobsShowAll") private var showAllJobs = false
    @AppStorage("conduit.cronJobsFilter") private var jobFilterRaw = CronJobFilter.all.rawValue

    private var jobFilter: Binding<CronJobFilter> {
        Binding(
            get: { CronJobFilter(rawValue: jobFilterRaw) ?? .all },
            set: { jobFilterRaw = $0.rawValue }
        )
    }

    var body: some View {
        let jobs = CronJobFilter.visibleJobs(appState.cronJobs, filter: jobFilter.wrappedValue, query: searchText)
        List {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scheduled jobs").scaledFont(.headline)
                    if appState.cronJobs.isEmpty {
                        Text("\(appState.cronJobs.count) configured").scaledFont(.caption).foregroundStyle(.secondary)
                    } else {
                        // Two counts, so two plurals: each agrees with its own number.
                        Text(verbatim: AppLocalization.string("\(activeJobCount) active", table: .chat) + " · " + AppLocalization.string("\(inactiveJobCount) inactive", table: .chat))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if appState.cronJobsLoading { ProgressView().controlSize(.small) }
            }
            .padding(.vertical, 4)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if !appState.cronJobs.isEmpty {
                Picker("Show jobs", selection: jobFilter) {
                    ForEach(CronJobFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if jobs.isEmpty && !appState.cronJobsLoading {
                let empty = CronJobFilter.emptyState(
                    filter: jobFilter.wrappedValue,
                    hasJobs: !appState.cronJobs.isEmpty,
                    isSearching: isSearching
                )
                ContentUnavailableView(empty.title, systemImage: "clock", description: Text(empty.description))
            }

            if !jobs.isEmpty {
                let shown = CronJobFilter.shownJobs(jobs, showAll: showAllJobs, isSearching: isSearching)
                let zoneLabel = ProfileTimeZone.scheduleZoneLabel(profileSetting: appState.activeProfileTimeZoneSetting)
                // Read once, for the model lines of jobs that pin one.
                let providers = shown.contains(where: \.pinsModel) ? appState.keptModelProviders() : []
                let modelVisibility = appState.modelVisibility
                HStack {
                    Text("Jobs").scaledFont(.headline)
                    Spacer()
                    Text("\(jobs.count)")
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                ForEach(shown) { job in
                    Button { selectedJob = job } label: { CronJobRow(job: job, notifies: appState.cronJobNotifies(job), zoneLabel: zoneLabel, model: job.pinsModel ? job.modelSummary(in: providers, hiding: modelVisibility) : nil) }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if !isSearching && jobs.count > CronJobFilter.collapsedRowCount {
                    Button {
                        Haptics.selection()
                        withAnimation(ConduitMotion.response) { showAllJobs.toggle() }
                    } label: {
                        Label(
                            showAllJobs
                                ? AppLocalization.string("Show fewer")
                                : AppLocalization.string("Show \(jobs.count - shown.count) more"),
                            systemImage: showAllJobs ? "chevron.up" : "chevron.down"
                        )
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(Color.conduitAccent)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            if !appState.activeProfileCronSessions.isEmpty {
                Section("Recent runs") {
                    ForEach(appState.activeProfileCronSessions.prefix(20)) { session in
                        let isPinned = appState.isSessionPinned(session)
                        Button {
                            appState.dismissSidebarDrawer(opening: true)
                            appState.requestOpenSession(session.id)
                        } label: {
                            SessionRow(session: session, isSelected: appState.isOpenChatRow(session), isPinned: isPinned).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Swipe or touch and hold for conversation actions.")
                        // A pinned run sits at the top of the Sessions list (#485).
                        .contextMenu {
                            pinButton(session, isPinned: isPinned)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            pinButton(session, isPinned: isPinned)
                                .tint(.conduitAccent)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: AppLocalization.string("Search scheduled jobs", table: .chat))
        .scrollContentBackground(.hidden)
        .listStyle(.plain)
        // A reconnect reads the jobs again: the id carries the connection, so
        // a socket that dropped and came back refills a list it left unread.
        // Only while connected, so a drop doesn't read against a dead socket
        // and put its failure in the banner. The Sessions list's first read
        // keys on the connection for the same reason.
        .task(id: "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.activeProfile)|\(appState.isConnected)") {
            guard appState.isConnected else { return }
            await appState.refreshCronContent()
        }
        // The plugin's capability report can land after the tab opened.
        .task(id: appState.supportsCronNotifications) {
            if appState.supportsCronNotifications { await appState.refreshCronNotifications() }
        }
        .refreshable { await appState.refreshCronContent(repairingCatalog: true) }
        .sheet(item: $selectedJob) {
            CronJobDetailSheet(job: $0)
                .environmentObject(appState)
        }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func pinButton(_ session: SessionSummary, isPinned: Bool) -> some View {
        Button {
            Haptics.light()
            appState.toggleSessionPinned(session)
        } label: {
            Label(isPinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"), systemImage: isPinned ? "pin.slash" : "pin")
        }
    }

    private var activeJobCount: Int {
        appState.cronJobs.filter(\.isActive).count
    }

    private var inactiveJobCount: Int {
        appState.cronJobs.count - activeJobCount
    }
}

/// The Cron tab's Active / Inactive / All filter (#392). A job is active
/// while it will run on its own (`CronJob.isActive`); paused jobs and
/// finished one-shot jobs are inactive. Every filter lists active jobs
/// first, then by name, so the running ones are never buried under a long
/// tail of paused ones.
enum CronJobFilter: String, CaseIterable, Identifiable {
    case active
    case inactive
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .active: AppLocalization.string("Active")
        case .inactive: AppLocalization.string("Inactive", table: .chat)
        case .all: AppLocalization.string("All")
        }
    }

    func includes(_ job: CronJob) -> Bool {
        switch self {
        case .active: job.isActive
        case .inactive: !job.isActive
        case .all: true
        }
    }

    /// The jobs the Cron list shows: the ones this filter keeps that match
    /// the search field, active first, then by name.
    static func visibleJobs(_ jobs: [CronJob], filter: CronJobFilter, query: String) -> [CronJob] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return jobs
            .filter { filter.includes($0) && (query.isEmpty || matches($0, query: query)) }
            .sorted(by: listOrder)
    }

    /// Rows the collapsed Jobs list shows (#485).
    static let collapsedRowCount = 3

    /// A search shows every match; otherwise the list stays collapsed to
    /// its first rows until expanded.
    static func shownJobs(_ jobs: [CronJob], showAll: Bool, isSearching: Bool) -> [CronJob] {
        showAll || isSearching ? jobs : Array(jobs.prefix(collapsedRowCount))
    }

    static func matches(_ job: CronJob, query: String) -> Bool {
        [job.displayName, job.prompt ?? "", job.scheduleDisplay ?? job.schedule?.display ?? "", CronScheduleText.describe(job, zoneLabel: nil) ?? "", job.deliver ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func listOrder(_ lhs: CronJob, _ rhs: CronJob) -> Bool {
        if lhs.isActive != rhs.isActive { return lhs.isActive }
        switch lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return lhs.id < rhs.id
        }
    }

    /// What the list says when nothing is left to show: no jobs at all, no
    /// search match, or nothing under the chosen filter.
    static func emptyState(filter: CronJobFilter, hasJobs: Bool, isSearching: Bool) -> (title: String, description: String) {
        if hasJobs && isSearching {
            let hint = filter == .all
                ? AppLocalization.string("Try a different search.", table: .chat)
                : AppLocalization.string("Try a different search or filter.", table: .chat)
            return (AppLocalization.string("No Matching Jobs", table: .chat), hint)
        }
        switch filter {
        case .active where hasJobs:
            return (AppLocalization.string("No Active Jobs", table: .chat), AppLocalization.string("Every scheduled job is paused or finished.", table: .chat))
        case .inactive where hasJobs:
            return (AppLocalization.string("No Inactive Jobs", table: .chat), AppLocalization.string("Every scheduled job is active.", table: .chat))
        default:
            // No jobs at all. All with jobs and no search always lists them.
            return (AppLocalization.string("No Scheduled Jobs", table: .chat), AppLocalization.string("Scheduled jobs from Hermes appear here.", table: .chat))
        }
    }
}

private struct CronJobRow: View {
    // Bigger text gets the room to say what a job is and when it runs, as the
    // V2 list's rows do: a name cut to one line is no use at that size.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let job: CronJob
    /// Whether the job's runs notify (the host's per-job setting).
    var notifies = true
    /// The profile zone the schedule's times are in, when not this iPhone's.
    var zoneLabel: String? = nil
    /// The model and reasoning of a job that pins its own.
    var model: String? = nil
    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "clock")
                .conduitFixedGlyph()
                .foregroundStyle(job.isActive ? .green : .secondary)
                .frame(width: 30, height: 30).background((job.isActive ? Color.green : .secondary).opacity(0.13), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(job.displayName).scaledFont(.subheadline.weight(.medium))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                Text(CronScheduleText.describe(job, zoneLabel: zoneLabel) ?? AppLocalization.string("No schedule"))
                    .scaledFont(.caption).foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                if let model {
                    Label(model, systemImage: "cpu")
                        .labelStyle(.titleAndIcon)
                        .scaledFont(.caption).foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .accessibilityLabel(AppLocalization.string("Model") + ", " + model)
                }
            }
            Spacer()
            if !notifies {
                Image(systemName: "bell.slash")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalization.string("Notifications off", table: .chat))
            }
            Text(job.statusLabel).scaledFont(.caption2.weight(.semibold)).foregroundStyle(job.isActive ? .green : .secondary)
            Image(systemName: "chevron.right").scaledFont(.caption2.weight(.bold)).foregroundStyle(.conduitTertiary)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
    }
}

struct CronJobDetailSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// Opened from V2's Tasks: the job is the profile's Tasks shows, maybe
    /// another combined dashboard's in place (`AppState.tasksScope`).
    @Environment(\.readsFarTasks) private var readsFarTasks
    /// The job as it was tapped; `job` follows the live list so Pause and
    /// Resume flip the sheet as soon as Hermes answers.
    let selectedJob: CronJob
    @State private var confirmingDelete = false
    @State private var editing = false
    /// The far profile it opened on, if any: Pause, Run now and Delete go
    /// there or nowhere, and the sheet closes when it ends.
    @State private var openedOn: ChatsFarProfileFocus?

    init(job: CronJob) {
        selectedJob = job
    }

    private var job: CronJob {
        appState.cronJobs.first { $0.id == selectedJob.id } ?? selectedJob
    }

    /// A run time as a date and time on this iPhone's clock; Hermes' raw
    /// value when it isn't one Conduit can read.
    private func runTime(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "—" }
        return CronScheduleText.parseDate(raw).map { CronScheduleText.absoluteDateText($0) } ?? raw
    }

    var body: some View {
        appState.readingTasksRuntime(if: readsFarTasks) { detail }
            .closesWhenTasksFarProfileEnds($openedOn)
    }

    /// Runs `body` on the dashboard and profile the job is on, never on
    /// the one on screen once a far one has left Tasks.
    private func onJobsDashboard(_ body: @escaping @MainActor () async -> Void) {
        appState.onTasksRuntime(openedOn: openedOn, body)
    }

    private var detail: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ConduitSettingsSection(title: job.displayName, symbol: "clock.fill", tint: .conduitAccent) {
                            SettingsMetricRow(label: AppLocalization.string("Status"), value: job.statusLabel)
                            SettingsMetricRow(label: AppLocalization.string("Schedule"), value: CronScheduleText.describe(job, zoneLabel: ProfileTimeZone.scheduleZoneLabel(profileSetting: appState.activeProfileTimeZoneSetting)) ?? "—")
                            SettingsMetricRow(label: AppLocalization.string("Next run", table: .chat), value: job.isFinished ? "—" : runTime(job.nextRunAt))
                            SettingsMetricRow(label: AppLocalization.string("Last run", table: .chat), value: runTime(job.lastRunAt))
                            SettingsMetricRow(label: AppLocalization.string("Delivery"), value: CronDeliveryTarget.title(deliver: job.deliver))
                            if let model = job.modelSummary(in: appState.keptModelProviders(), withProvider: true, hiding: appState.modelVisibility) {
                                SettingsMetricRow(label: AppLocalization.string("Model"), value: model)
                            }
                        }
                        if appState.supportsCronNotifications {
                            ConduitSettingsSection(title: AppLocalization.string("Notifications"), symbol: "bell.fill", tint: .conduitAura) {
                                Toggle(isOn: Binding(
                                    get: { appState.readingTasksRuntime(if: readsFarTasks) { appState.cronJobNotifies(job) } },
                                    set: { notify in onJobsDashboard { _ = await appState.setCronJobNotifies(notify, for: job) } }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(AppLocalization.string("Notify me when it runs", table: .chat)).scaledFont(.subheadline.weight(.medium))
                                        Text(AppLocalization.string("Runs that answer [SILENT] never notify.", table: .chat)).scaledFont(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .tint(.conduitAccent)
                                .disabled(appState.cronNotificationsChangingJobID != nil)
                                .padding(.vertical, 2)
                            }
                        }
                        AdaptiveStack(spacing: 10) {
                            // A finished one-shot job has nothing left to pause
                            // or resume.
                            if !job.isFinished {
                                Button { onJobsDashboard { _ = await appState.performCronAction(job.enabled ? .pause : .resume, for: job) } } label: {
                                    Label(job.enabled ? AppLocalization.string("Pause") : AppLocalization.string("Resume"), systemImage: job.enabled ? "pause.fill" : "play.fill").frame(maxWidth: .infinity)
                                }
                                .disabled(appState.cronJobActionID != nil)
                                .frame(minHeight: 48)
                                .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.18))
                            }
                            Button { onJobsDashboard {
                                _ = await appState.performCronAction(.trigger, for: job)
                                // Not if the sheet closed and another job's opened meanwhile.
                                if appState.cronRunsJobID == job.id { await appState.loadCronRuns(for: job) }
                            } } label: {
                                Label(appState.cronJobActionID == job.id ? AppLocalization.string("Working…") : AppLocalization.string("Run now"), systemImage: "play.fill")
                                    .frame(maxWidth: .infinity)
                                    .foregroundStyle(Color.white)
                            }
                            .disabled(appState.cronJobActionID != nil)
                            .frame(minHeight: 48)
                            .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent, prominent: true)
                        }
                        .scaledFont(.subheadline.weight(.semibold))
                        Button { editing = true } label: {
                            Label(AppLocalization.string("Edit job", table: .chat), systemImage: "pencil").frame(maxWidth: .infinity)
                        }
                        .disabled(appState.cronJobActionID != nil || appState.dashboardTicketBridge == nil)
                        .frame(minHeight: 48)
                        .conduitGlassControl(cornerRadius: 16)
                        .scaledFont(.subheadline.weight(.semibold))
                        Button(role: .destructive) { confirmingDelete = true } label: {
                            Label(AppLocalization.string("Delete job", table: .chat), systemImage: "trash").frame(maxWidth: .infinity)
                        }
                        .foregroundStyle(.red)
                        .disabled(appState.cronJobActionID != nil)
                        .frame(minHeight: 48)
                        .conduitGlassControl(cornerRadius: 16, tint: .red.opacity(0.14))
                        .scaledFont(.subheadline.weight(.semibold))
                        if let prompt = job.prompt, !prompt.isEmpty {
                            ConduitSettingsSection(title: AppLocalization.string("Prompt"), symbol: "text.quote", tint: .conduitAura) { Text(prompt).textSelection(.enabled).scaledFont(.callout) }
                        }
                        ConduitSettingsSection(title: AppLocalization.string("Run history", table: .chat), symbol: "clock.arrow.circlepath", tint: .conduitAura) {
                            if appState.cronRunsJobID == job.id, let failure = appState.cronRunsFailure {
                                Text(failure).scaledFont(.footnote).foregroundStyle(.secondary)
                            } else if !appState.cronRunsLoaded || appState.cronRunsJobID != job.id {
                                ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityLabel(AppLocalization.string("Loading \(AppLocalization.string("Run history", table: .chat))…"))
                            } else if appState.cronRuns.isEmpty {
                                Text("This job has not run yet.").scaledFont(.footnote).foregroundStyle(.secondary)
                            }
                            ForEach(appState.cronRunsJobID == job.id ? appState.cronRuns : []) { run in
                                if run.opensChat {
                                    Button { appState.dismissSidebarDrawer(opening: true); dismiss(); openRun(run.id) } label: {
                                        HStack { VStack(alignment: .leading) { Text(run.displayName).lineLimit(1); Text(run.model ?? "Hermes").scaledFont(.caption).foregroundStyle(.secondary); CronRunPushOutcomeLine(run: run) }; Spacer(); Text(run.timeLabel()).scaledFont(.caption2).foregroundStyle(.conduitTertiary) }
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    CronRunOutputRow(run: run)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                ConduitSheetHeader(title: AppLocalization.string("Scheduled job"), close: { dismiss() })
            }
        }
        .sheet(isPresented: $editing) {
            CronJobEditorSheet(target: .edit(job))
                .environment(\.readsFarTasks, readsFarTasks)
                .environmentObject(appState)
        }
        .alert("Delete scheduled job?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                onJobsDashboard {
                    let deleted = await appState.deleteCronJob(job)
                    Haptics.mutationCompleted(deleted)
                    if deleted { dismiss() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppLocalization.string("This removes \(job.displayName) from Hermes, so it won't run again. Chats from its past runs are kept."))
        }
        .task {
            await appState.actingOnTasksRuntime(if: readsFarTasks) {
                async let runs: Void = appState.loadCronRuns(for: job)
                async let notifications: Void = appState.refreshCronNotifications()
                _ = await (runs, notifications)
            }
        }
        // The job is the dashboard's it was opened on: on another one its
        // actions and its runs' chats would go to a Hermes that has neither
        // (issue 4268). It is its profile's too: after a profile change its
        // actions would name the new profile with this job's id.
        .onChange(of: appState.activeDashboardID) { _, _ in dismiss() }
        .onChange(of: appState.activeProfile) { _, _ in dismiss() }
    }

    /// A run's chat: another dashboard's opens in place there.
    private func openRun(_ id: String) {
        if readsFarTasks { appState.openScheduledRunChat(id) } else { appState.requestOpenSession(id) }
    }
}

/// A Run history row with no chat behind it (issue 3455): a script job's
/// fire, which Hermes records only as an output document. Opening its id
/// would fail with "session not found", so it shows the output instead:
/// two lines of it, and all of it on a tap.
struct CronRunOutputRow: View {
    let run: CronRun
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var output: String? {
        let text = run.preview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// Its title, never its output: the output shows below, once. An
    /// untitled run is "Output" (a noun in every language; "Run" is the verb).
    private var name: String {
        let title = run.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? AppLocalization.string("Output") : title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Collapsed, the whole row is the tap; open, the header closes it
            // and the output below can be selected.
            Button { withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { expanded.toggle() } } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(name).lineLimit(1)
                        Spacer()
                        Text(run.timeLabel()).scaledFont(.caption2).foregroundStyle(.conduitTertiary)
                        if output != nil {
                            Image(systemName: "chevron.down")
                                .scaledFont(.caption2.weight(.semibold))
                                .foregroundStyle(.conduitTertiary)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                                .accessibilityHidden(true)
                        }
                    }
                    if !expanded {
                        outputText.lineLimit(2)
                    }
                    CronRunPushOutcomeLine(run: run)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(output == nil)
            // Named by its title and time: the output is read as its own
            // text once open, not as the toggle's name. With none, the value
            // says so, since the label hides the row's own line.
            .accessibilityLabel([name, run.timeLabel(), run.pushOutcome?.label ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityHint(output == nil ? "" : expanded ? AppLocalization.string("Shows less") : AppLocalization.string("Shows this run's output. It has no chat.", table: .chat))
            .accessibilityValue(output == nil ? AppLocalization.string("No output recorded.", table: .chat) : expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
            if expanded {
                outputText.textSelection(.enabled)
            }
        }
    }

    private var outputText: some View {
        Text(output ?? AppLocalization.string("No output recorded.", table: .chat))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A Run history row's line for what its notification came to (notifier
/// issue 1490): delivered, held back and why, failed and why, or uncertain.
/// Nothing when the host's plugin has no record of the run.
struct CronRunPushOutcomeLine: View {
    let run: CronRun

    var body: some View {
        if let outcome = run.pushOutcome {
            Label(outcome.label, systemImage: outcome.symbol)
                .labelStyle(.titleAndIcon)
                .lineLimit(2)
                .scaledFont(.caption2)
                .foregroundStyle(outcome.kind == .failed ? AnyShapeStyle(Color.orange) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
        }
    }
}

/// Which rows a Sessions source filter lists (#485). Cron runs stay out of
/// All and the other filters, like Hermes Desktop's main list: Cron lists
/// every run, and a pinned run joins All at the top so it works like any
/// pinned chat.
enum SidebarSourceRows {
    static func rows(
        sessions: [SessionSummary],
        cronSessions: [SessionSummary],
        source: SessionSource?,
        category: (SessionSummary) -> SessionSource,
        isPinned: (SessionSummary) -> Bool,
        hasVoiceCalls: (SessionSummary) -> Bool = { _ in false }
    ) -> [SessionSummary] {
        let chats = sessions.filter { !$0.isArchived }
        let runs = cronSessions.filter { !$0.isArchived }
        switch source {
        case nil:
            // One row per chat: a run and a chat row can be the same session
            // listed twice, and two rows with one id draw as one row
            // (issue 4081).
            return oneRowPerChat(runs.filter(isPinned) + chats)
        case .cron?:
            return runs
        case .voice?:
            // A chat a call was kept with, or started from, is under Voice
            // too, so every call is listed there.
            return chats.filter { category($0) == .voice || hasVoiceCalls($0) }
        case let source?:
            return chats.filter { category($0) == source }
        }
    }

    /// The rows of a combined list, one per chat: the first row of each
    /// (profile, id) stays, as `uniqueSessions` keeps the first of a pair.
    static func oneRowPerChat(_ rows: [SessionSummary]) -> [SessionSummary] {
        var seen = Set<String>()
        return rows.filter { row in
            seen.insert(AllProfilesChats.rowIdentity(row, fallback: "")).inserted
        }
    }

    /// The chat sources (not Cron) whose filter lists any row: `rows` for
    /// each is not empty. One walk, for the filter menu, which otherwise
    /// listed every source's rows to see which had any.
    static func sourcesWithRows(
        sessions: [SessionSummary],
        category: (SessionSummary) -> SessionSource,
        hasVoiceCalls: (SessionSummary) -> Bool = { _ in false }
    ) -> Set<SessionSource> {
        var sources: Set<SessionSource> = []
        for chat in sessions where !chat.isArchived {
            sources.insert(category(chat))
            if hasVoiceCalls(chat) { sources.insert(.voice) }
        }
        return sources
    }
}

/// The Projects view's Pinned section (#338): every non-archived pinned chat
/// in the profile, pinned cron runs included (#485), whatever its project or
/// source, narrowed by the search field like the project list below it.
enum SidebarPinnedSessions {
    static func forProjectsView(
        _ sessions: [SessionSummary],
        query: String,
        isPinned: (SessionSummary) -> Bool,
        matches: (SessionSummary, String) -> Bool
    ) -> [SessionSummary] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sessions.filter { session in
            // The Projects view keeps the dashboard on screen's own chats: a
            // combined dashboard's row is a Chats-list row, not a project here.
            session.combinedDashboardID == nil
                && !session.isArchived && isPinned(session) && (query.isEmpty || matches(session, query))
        }
    }
}

/// Which session-list parts the sidebar shows before the live list lands.
/// The rows saved last time draw through the live sections themselves, so
/// there is no separate saved section; with nothing saved and the list on
/// its way, a loading state stands in for "no chats".
enum SidebarOfflineLayout {
    struct Visibility: Equatable {
        let liveSections: Bool
        let emptyState: Bool
        let loadingState: Bool
    }

    static func visibility(
        showingProjects: Bool,
        displayedSessionsEmpty: Bool,
        isLoadingList: Bool
    ) -> Visibility {
        let empty = !showingProjects && displayedSessionsEmpty
        return Visibility(
            liveSections: !showingProjects,
            emptyState: empty && !isLoadingList,
            loadingState: empty && isLoadingList
        )
    }
}

/// The Chats list without rows: loading until the catalog arrives, the
/// failure with Try Again when the read failed, and the empty state only once
/// Hermes answered an empty catalog (SessionListPlaceholder).
struct SessionListPlaceholderView: View {
    let placeholder: SessionListPlaceholder
    let emptyTitle: String
    let emptyDescription: String
    var emptySystemImage = "tray"
    let retry: () -> Void

    var body: some View {
        switch placeholder {
        case .none:
            EmptyView()
        case .loading:
            ProgressView(AppLocalization.string("Loading chats…"))
                .frame(maxWidth: .infinity, minHeight: 140)
        case .failed(let message):
            ContentUnavailableView {
                Label(AppLocalization.string("Couldn’t Load Chats", table: .chat), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(AppLocalization.string("Try Again"), action: retry)
            }
        case .empty:
            ContentUnavailableView(
                emptyTitle,
                systemImage: emptySystemImage,
                description: Text(emptyDescription)
            )
        }
    }
}

/// Renaming a conversation or project. A sheet rather than an alert with a
/// text field: an alert presented from a row's touch-and-hold menu inside
/// the sessions drawer could leave its field unable to take typing, then
/// hang the app (TestFlight 0.1.16 build 174). The draft is this sheet's own
/// state, so each keystroke redraws only the sheet, never the session list
/// behind it.
struct RenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let placeholder: String
    /// Returns the name to commit, or nil while the draft can't be saved
    /// (empty, or unchanged).
    let normalize: @MainActor (String) -> String?
    let onRename: @MainActor (String) -> Void
    private let initialText: String
    @State private var draft: String
    @State private var isCommitting = false
    @FocusState private var fieldFocused: Bool

    init(
        title: String,
        placeholder: String,
        initialText: String,
        normalize: @escaping @MainActor (String) -> String?,
        onRename: @escaping @MainActor (String) -> Void
    ) {
        self.title = title
        self.placeholder = placeholder
        self.normalize = normalize
        self.onRename = onRename
        self.initialText = initialText
        _draft = State(initialValue: initialText)
    }

    static func conversation(_ session: SessionSummary, onRename: @escaping @MainActor (String) -> Void) -> RenameSheet {
        RenameSheet(
            title: AppLocalization.string("Rename"),
            placeholder: AppLocalization.string("Conversation title", table: .chat),
            initialText: session.title,
            normalize: { SessionRenameOperation.normalizedTitle($0, for: session) },
            onRename: onRename
        )
    }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    TextField(placeholder, text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .submitLabel(.done)
                        .onSubmit(commit)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename", action: commit)
                        .disabled(isCommitting || normalize(draft) == nil)
                }
            }
        }
        // Medium, not a fixed height: at accessibility text sizes the field
        // and toolbar must stay reachable (half open as a laptop, the half
        // under the crease, which can grow to large: FoldSheetDetents).
        .foldAwareDetents([.medium])
        .presentationDragIndicator(.visible)
        .task {
            // A focus request made while the sheet is still sliding in (over
            // the drawer sheet) can be dropped; ask again once it settles.
            fieldFocused = true
            try? await Task.sleep(for: .milliseconds(400))
            // Only while unfocused and untouched: once the user has typed,
            // focus is theirs.
            guard !Task.isCancelled, !fieldFocused, draft == initialText else { return }
            fieldFocused = true
        }
    }

    private func commit() {
        // Return and the button can both land while the sheet slides out.
        guard !isCommitting, let name = normalize(draft) else { return }
        isCommitting = true
        dismiss()
        onRename(name)
    }
}

/// The persistent sidebar's screen keeps to its column (`leadingColumnContent`);
/// the drawer, which can span a phone's width, keeps the window's insets.
private struct PersistentColumnContent: ViewModifier {
    let isPersistent: Bool

    func body(content: Content) -> some View {
        if isPersistent {
            content.leadingColumnContent()
        } else {
            content
        }
    }
}
