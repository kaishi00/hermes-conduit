//
//  V2ProjectPage.swift
//  Conduit
//
//  A project's page, pushed from Chats › Projects with the tab bar still up.
//  Its sessions are drawn as a tree: each lane (a folder Hermes groups the
//  project's sessions by) as a collapsible folder row, its sessions under it
//  on a thread line. New chat here starts in the project's folder.
//

import Combine
import SwiftUI

struct V2ProjectPage: View {
    /// AppState's publishes, held as the Chats list holds them
    /// (`V2ShownUpdates`): skipped while a chat covers the page, drawn
    /// once a pop has slid, coalesced beside a chat.
    @StateObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    /// Read through `updates`, not `@AppStorage`, which would redraw the
    /// covered page on every write to the defaults.
    private var mainButtonNewChat: Bool {
        updates.defaults.object(forKey: V2MainButtonPreference.key) as? Bool ?? V2MainButtonPreference.defaultValue
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2Shell) private var shell
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.scenePhase) private var scenePhase
    let project: ProjectSummary
    @State private var detail: ProjectSessionDetail?
    /// The 20 s reads stopped while the page was out of sight.
    @State private var missedReads = false
    @State private var isLoading = true
    /// Pull-to-refresh and the page's own load can overlap; only the
    /// newest one writes back.
    @State private var reloadGeneration = 0
    /// Bumped by a pull or the page's own 20 s read: the Pinned section reads its board again.
    @State private var pinsRefresh = 0
    @State private var pinActivity = ProjectPinActivity()
    private var pinBoard: ProjectPinActivity.Board? {
        guard appState.supportsProjectPins, let folder = ProjectPinsClient.folder(of: project) else { return nil }
        return .init(dashboard: appState.activeDashboardID, folder: folder, profile: pageProfile)
    }
    @State private var collapsedLanes: Set<String> = []
    /// The list scrolling, the last lane toggle, and the list's rebuilds,
    /// as the Chats list's sections keep them (issue 1583).
    @State private var listMoving = false
    @State private var toggleClock = ChatListSectionToggleClock()
    @State private var listGeneration = 0
    /// The profile the page opened in: its project is the page's, and a
    /// tap on another profile's chat switches away from it.
    @State private var owner: String?
    /// The same folder's project in the other profiles, and their chats
    /// (issue 1761).
    @State private var otherProfiles: ProjectOtherProfilesRead?
    @State private var otherProfilesReadAt: Date?
    /// The profile picked above the lanes; nil shows every profile.
    @State private var profileFilter: String?
    @State private var sessionPendingDeletion: SessionSummary?
    @State private var sessionPendingRename: SessionSummary?

    init(project: ProjectSummary, appState: AppState) {
        self.project = project
        // Under All, a project only another profile has opens in that one.
        _owner = State(initialValue: project.listedProfile)
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: [V2MainButtonPreference.key]))
    }

    /// What shows the page: its tab, and no chat pushed over it.
    private var visibility: V2ListVisibility { Self.visibility(in: shell) }

    /// Covered while its column shows no chat rows: a chat pushed over it,
    /// not one beside it on a wide window.
    static func visibility(in shell: V2ShellContext) -> V2ListVisibility {
        V2ListVisibility(tabActive: shell.isTabActive, covered: !shell.showsChatRows, split: shell.isSplit)
    }

    private var newConversationPath: String? {
        guard let path = project.primaryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return path
    }

    /// Home (chats in no project) has no folder: its new chat is a plain
    /// one, which lands in Home. Other folderless projects offer none,
    /// since the chat wouldn't show up in them.
    /// On screen: its tab shows, nothing is pushed over it (beside it, on
    /// a wide window, is still on screen) and the app isn't in the background.
    private var pageShows: Bool {
        shell.isTabActive && shell.showsChatRows && scenePhase != .background
    }

    private var startsPlainChat: Bool { newConversationPath == nil && project.isHome }

    private var canStartConversation: Bool { newConversationPath != nil || startsPlainChat }

    private var pageProfile: String { owner ?? appState.activeProfile }

    /// The profiles New conversation can start in: the page's, then each
    /// other profile with this project, in All's order.
    private var newConversationProfiles: [String] {
        guard let read = otherProfiles else { return [pageProfile] }
        let others = appState.projectPageProfiles(besides: pageProfile).filter { profile in
            (read.matches[profile] ?? nil) != nil
                // A profile whose read failed keeps its rows, and its project.
                || read.parts.contains { AppState.profilesMatch($0.profile, profile) }
        }
        return [pageProfile] + others
    }

    private var newConversationDisabled: Bool {
        if startsPlainChat { return !appState.canTapNewChat }
        return appState.turnState == .synchronizing || appState.offlineChatPresentation != nil
    }

    private var newConversationLabel: String {
        startsPlainChat ? AppLocalization.string("New Chat") : AppLocalization.string("New conversation in \(project.title)")
    }

    private var allSessions: [SessionSummary] {
        lanes.flatMap(\.sessions)
    }

    /// Hermes' lanes, with the chat just started here on top of its folder's
    /// until Hermes lists it: Hermes stores a chat with its first message,
    /// and the page beside the open chat would miss it (issue 1454). Only
    /// while the page's profile is in use: a chat started after a switch
    /// is another profile's, and shows in its part (profileParts).
    private var ownLanes: [ProjectSessionLane] {
        let lanes = detail?.lanes ?? []
        guard AppState.profilesMatch(pageProfile, appState.activeProfile),
              let created = appState.newChatAwaitingListing(in: project) else { return lanes }
        return created.awaiting.lanes(lanes, with: created.row, newLaneID: "\(project.id)-new")
    }

    /// The page's profile, then every other profile's chats in this folder.
    /// A chat just started in another profile (after a switch to it) shows
    /// in that profile's part until its read lists it.
    private var profileParts: [ProjectProfileLanes] {
        var parts = [ProjectProfileLanes(profile: pageProfile, lanes: ownLanes)] + (otherProfiles?.parts ?? [])
        let active = appState.activeProfile
        guard !AppState.profilesMatch(pageProfile, active),
              let created = appState.newChatAwaitingListing(in: project) else { return parts }
        var row = created.row
        if row.profile == nil { row.profile = active }
        let newLaneID = "\(project.id)-\(active)-new"
        if let index = parts.firstIndex(where: { AppState.profilesMatch($0.profile, active) }) {
            parts[index].lanes = created.awaiting.lanes(parts[index].lanes, with: row, newLaneID: newLaneID)
        } else if appState.projectPageProfiles(besides: pageProfile).contains(where: { AppState.profilesMatch($0, active) }) {
            parts.append(ProjectProfileLanes(profile: active, lanes: created.awaiting.lanes([], with: row, newLaneID: newLaneID)))
        }
        return parts
    }

    /// The profiles with chats here, when there are two or more.
    private var mixedProfiles: [String] {
        let profiles = ProjectAcrossProfiles.profilesWithChats(profileParts)
        return profiles.count > 1 ? profiles : []
    }

    /// The picked profile, while it still has chats here.
    private var shownFilter: String? {
        guard let profileFilter, mixedProfiles.contains(profileFilter) else { return nil }
        return profileFilter
    }

    /// Whose chats the header names: the picked profile, or the one profile
    /// with chats here; none while the page mixes them (the row above the
    /// lanes says who, and each row carries its picture).
    private var headerProfile: String? {
        if let shownFilter { return shownFilter }
        guard mixedProfiles.isEmpty else { return nil }
        return ProjectAcrossProfiles.profilesWithChats(profileParts).first ?? pageProfile
    }

    private var lanes: [ProjectSessionLane] {
        ProjectAcrossProfiles.lanes(profileParts, filter: shownFilter)
    }

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            List {
                header
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 12, trailing: 16))

                if !mixedProfiles.isEmpty {
                    profileFilterRow
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
                }

                // The project's pinboard, which every new chat in its folder
                // starts with (FEATURE_MAP "Project pinboard").
                if let pinBoard {
                    V2ProjectPins(appState: appState, board: pinBoard, activity: pinActivity, refresh: $pinsRefresh)
                        .id(pinBoard)
                }

                if isLoading && detail == nil && lanes.isEmpty {
                    ProgressView("Loading conversations…")
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if detail != nil, lanes.allSatisfy({ $0.sessions.isEmpty }) {
                    ContentUnavailableView {
                        Label("No Conversations", systemImage: "tray")
                    } description: {
                        Text("This project does not have any conversations yet.")
                    } actions: {
                        if canStartConversation {
                            emptyNewConversationButton
                                .buttonStyle(.borderedProminent)
                                .disabled(newConversationDisabled)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else if detail != nil || !lanes.isEmpty {
                    // Another profile's chats show though this one's read failed.
                    ForEach(lanes) { lane in
                        laneRows(lane)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Conversations unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Couldn't load this project's conversations.")
                    } actions: {
                        Button("Try Again") { Task { await reload(force: true) } }
                            .buttonStyle(.borderedProminent)
                            // Offline it couldn't run; reconnecting reloads.
                            .disabled(!appState.isConnected)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 1)
            // A chat with a new message glides up, as in Chats, and lands at
            // once while the page's rows keep changing (issue 4081).
            .modifier(V2ReorderSettleHold(
                order: lanes.map { [$0.id] + $0.sessions.map(\.id) },
                reduceMotion: reduceMotion,
                holds: listMoving
            ))
            .modifier(V2SoftTopScrollEdge(isOn: true))
            .modifier(V2SectionListRecovery(moving: $listMoving, generation: $listGeneration))
            .id(listGeneration)
            .refreshable {
                pinsRefresh += 1
                await reload(force: true)
            }
        }
        .onDisappear { pinActivity.invalidate() }
        .onChange(of: pinBoard) { _, _ in
            pinActivity.invalidate()
            pinActivity.beginFile()
            pinsRefresh += 1
        }
        // Scroll recovery rebuilds the List, not the board. Keep its upload queue.
        // V2ShownUpdates can fold a quick drop and reconnect into one draw.
        .onReceive(appState.isConnectedValues.removeDuplicates().dropFirst()) { connected in
            if connected { pinsRefresh += 1 } else { pinActivity.invalidate() }
        }
        .onChange(of: pageShows) { _, shown in
            if !shown { pinActivity.invalidate() }
        }
        .navigationTitle(project.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if mainButtonNewChat {
                // The gold button beside the tabs makes this project's new
                // chats instead (Settings > Appearance): voice sits here,
                // unless a chat beside the list shows its own.
                if !shell.hasChatVoiceBeside {
                    ToolbarItem(placement: .topBarTrailing) {
                        V2VoiceButton(context: .project(project), style: .toolbar)
                    }
                }
            } else if canStartConversation {
                ToolbarItem(placement: .topBarTrailing) {
                    newConversationButton
                        .disabled(newConversationDisabled)
                        .macTooltip(newConversationLabel)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
        .environmentObject(updates)
        .onChange(of: visibility, initial: true) { was, now in
            updates.follow(now, from: was)
        }
        .onChange(of: shell.hasChatBeside, initial: true) { _, beside in
            updates.coalesces = beside
        }
        // Read again when the chats list's catalog changes: beside the open
        // chat on a wide window the page stays on screen (issue 1454).
        .task(id: "\(project.id)|\(appState.chatListCatalogGeneration)") { await reload() }
        // Another profile's changes move nothing here: read them every 20 s
        // while the page shows, as All's poll does. Its tab hidden, a chat
        // over it or the app in the background stops the reads (#1827);
        // showing it again reads at once.
        .task(id: "\(project.id)|\(pageShows)") {
            guard pageShows else {
                missedReads = true
                return
            }
            if missedReads {
                missedReads = false
                pinsRefresh += 1
                await reload()
            }
            while true {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                pinsRefresh += 1
                await reload()
            }
        }
        // The other profiles' rows read their own registries, with the
        // Chats list's poll, while the page shows; profiles that load (or
        // change) while it's open are asked for too.
        .task(id: "\(pageShows)|\(appState.allProfilesIncluded)") {
            guard pageShows else { return }
            let liveStatus = appState.askLiveStatus("project", profiles: appState.allProfilesIncluded)
            defer { appState.endLiveStatusAsk("project", token: liveStatus) }
            while true {
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
        }
        .onChange(of: appState.isConnected) { _, isConnected in
            guard isConnected else { return }
            Task { await reload(force: true) }
        }
        .alert("Delete conversation?", isPresented: Binding(
            get: { sessionPendingDeletion != nil },
            set: { if !$0 { sessionPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let session = sessionPendingDeletion else { return }
                sessionPendingDeletion = nil
                Task {
                    if await appState.deleteSession(session) { await reload(force: true) }
                }
            }
            Button("Cancel", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("This permanently deletes the conversation and cannot be undone.")
        }
        .sheet(item: $sessionPendingRename) { session in
            RenameSheet.conversation(session) { title in
                Task {
                    if await appState.renameSession(session, to: title) { await reload(force: true) }
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        let runningCount = allSessions.filter { appState.sessionLiveStatus($0) == .working }.count
        let count = detail != nil || !allSessions.isEmpty ? allSessions.count : project.sessionCount
        return HStack(alignment: .center, spacing: 16) {
            V2ProjectTile(project: project, size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.title)
                    .scaledFont(.title.weight(.bold))
                    .lineLimit(2)
                if let path = newConversationPath {
                    Text(path)
                        .scaledFont(.footnote.monospaced())
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack(spacing: 4) {
                    // Whose chats these are: the page lists one profile's
                    // (issue 1761).
                    if ProjectProfileLabel.shows(in: appState), let headerProfile {
                        ProjectProfileLabel(profile: headerProfile)
                        Text(verbatim: "·")
                    }
                    Text("\(count) conversations")
                    if runningCount > 0 {
                        Text(verbatim: "·")
                        Text("\(runningCount) running")
                    }
                }
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Lanes

    @ViewBuilder
    private func laneRows(_ lane: ProjectSessionLane) -> some View {
        let isCollapsed = collapsedLanes.contains(lane.id)
        Button {
            Haptics.light()
            // Slides only on a list at rest, for a short lane, once the
            // last slide is over, as the Chats list's sections (issue 1583).
            let animates = toggleClock.animates(listMoving: listMoving, rows: lane.sessions.count)
            withListToggle(animates: animates, reduceMotion: reduceMotion) {
                if isCollapsed { collapsedLanes.remove(lane.id) } else { collapsedLanes.insert(lane.id) }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.bold))
                    .conduitFixedGlyph()
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .frame(width: 12)
                Image(systemName: "folder")
                    .scaledFont(.subheadline)
                    .foregroundStyle(V2ProjectTile.color(for: project))
                Text(lane.title)
                    .scaledFont(.callout.weight(.semibold))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let path = lanePath(lane) {
                    Text(path)
                        .scaledFont(.caption.monospaced())
                        .foregroundStyle(Color.primary.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 6)
                Text(String(lane.sessions.count))
                    .scaledFont(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
        .accessibilityLabel(Text([lane.title, lanePath(lane)].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityValue(Text(AppLocalization.string(isCollapsed ? "Collapsed" : "Expanded")))
        .accessibilityHint(Text(AppLocalization.string("\(lane.sessions.count) sessions")))
        .accessibilityAddTraits(.isHeader)
        .v2ListRow(divider: isCollapsed, dividerInset: 16)

        if !isCollapsed {
            // Two profiles' chats can share an id: each row is its profile's.
            ForEach(Array(lane.sessions.enumerated()), id: \.element.projectPageRowID) { index, session in
                V2ProjectSessionRow(
                    session: session,
                    projectID: project.id,
                    isLast: index == lane.sessions.count - 1,
                    profileBadge: profileBadge(for: session),
                    onRename: { sessionPendingRename = $0 },
                    onDelete: { sessionPendingDeletion = $0 },
                    onChanged: { Task { await reload(force: true) } }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// The lane's folder, relative to the project's when it sits inside it
    /// (".worktrees/voice-v2"), else as Hermes reports it.
    private func lanePath(_ lane: ProjectSessionLane) -> String? {
        guard let raw = lane.path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let root = newConversationPath {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if raw.hasPrefix(prefix) { return String(raw.dropFirst(prefix.count)) }
        }
        return raw
    }

    /// Each row's profile picture while the page shows two or more
    /// profiles' chats together.
    private func profileBadge(for session: SessionSummary) -> V2ProfileBadge? {
        guard !mixedProfiles.isEmpty, shownFilter == nil else { return nil }
        let profile = appState.rowProfile(session)
        return V2ProfileBadge(
            profile: profile,
            name: appState.profileDisplayName(profile),
            url: appState.profileAvatarURL(for: profile)
        )
    }

    // MARK: - Profiles

    /// All, then each profile with chats here: a pick shows only its chats.
    private var profileFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(profile: nil)
                ForEach(mixedProfiles, id: \.self) { profile in
                    filterChip(profile: profile)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
    }

    private func filterChip(profile: String?) -> some View {
        let isSelected = shownFilter == profile
        let name = profile.map { appState.profileDisplayName($0) }
        return Button {
            Haptics.selection()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { profileFilter = profile }
        } label: {
            HStack(spacing: 6) {
                if let profile, let name {
                    ProfileAvatarView(
                        profile: profile,
                        displayName: name,
                        url: appState.profileAvatarURL(for: profile),
                        size: 22
                    )
                    .accessibilityHidden(true)
                    Text(verbatim: name)
                } else {
                    Text("All")
                }
            }
            .scaledFont(.subheadline.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .lineLimit(1)
            .padding(.leading, profile == nil ? 12 : 4)
            .padding(.trailing, 12)
            .padding(.vertical, 4)
            .frame(minHeight: 32)
            .background {
                if isSelected {
                    Color.clear.conduitGlassControl(cornerRadius: 16, interactive: false)
                } else {
                    Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name.map { AppLocalization.string("\($0) profile", table: .chat) } ?? AppLocalization.string("All"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The empty page's New conversation: asks which profile as the
    /// toolbar's does.
    @ViewBuilder
    private var emptyNewConversationButton: some View {
        let choices = newConversationProfiles
        if shownFilter == nil, choices.count > 1 {
            Menu("New conversation") {
                ForEach(choices, id: \.self) { profile in
                    Button {
                        startNewConversation(in: profile)
                    } label: {
                        Text(verbatim: appState.profileDisplayName(profile))
                    }
                }
            }
        } else {
            Button("New conversation") { startNewConversation() }
        }
    }

    /// New conversation: in the picked profile, else a menu of the
    /// profiles with this project when there are two or more.
    @ViewBuilder
    private var newConversationButton: some View {
        let choices = newConversationProfiles
        if shownFilter == nil, choices.count > 1 {
            Menu {
                ForEach(choices, id: \.self) { profile in
                    Button {
                        startNewConversation(in: profile)
                    } label: {
                        Text(verbatim: appState.profileDisplayName(profile))
                    }
                }
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel(newConversationLabel)
        } else {
            Button { startNewConversation() } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel(newConversationLabel)
        }
    }

    // MARK: - Actions

    /// Whether a reload reads the other profiles now: forced reads always do,
    /// as do reads while another profile is the active one (its catalog change
    /// or a return from chatting in it belongs to `otherProfiles`, not
    /// `pageProfile`, issue 3910). Otherwise the other profiles are read at
    /// most every 20 s, as All's poll does.
    static func shouldReadOtherProfiles(
        force: Bool,
        pageProfile: String,
        activeProfile: String,
        lastReadAt: Date?,
        now: Date = Date(),
        interval: TimeInterval = 20
    ) -> Bool {
        if force || !AppState.profilesMatch(pageProfile, activeProfile) { return true }
        guard let lastReadAt else { return true }
        return now.timeIntervalSince(lastReadAt) >= interval || now < lastReadAt
    }

    /// Whether a read, or a chat started in another profile, clears the
    /// other profiles' throttle first so they are read at once: a forced read
    /// and a read while another profile is the one in use are owed now, not
    /// at the end of the 20 s poll (issue 3910). `profileInUse` is the
    /// profile the read or the chat belongs to: the app's active profile for
    /// a reload, the profile a new chat starts in for the other caller.
    static func shouldClearOtherProfilesThrottle(
        force: Bool = false,
        pageProfile: String,
        profileInUse: String
    ) -> Bool {
        force || !AppState.profilesMatch(pageProfile, profileInUse)
    }

    /// A page opened from the saved Chats list before Hermes answered says
    /// it's loading until Hermes is connected, then loads. The other
    /// profiles are read again at most every 20 s, as All's poll does,
    /// unless asked (a pull, Try Again, a reconnect) or while another profile
    /// is the active one (issue 3910).
    private func reload(force: Bool = false) async {
        guard appState.isConnected else { return }
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let pageProfile = owner ?? appState.activeProfile
        owner = pageProfile
        // A forced read or an active-profile read a newer one supersedes is
        // still owed: the next read takes the other profiles too.
        if Self.shouldClearOtherProfilesThrottle(
            force: force, pageProfile: pageProfile, profileInUse: appState.activeProfile
        ) {
            otherProfilesReadAt = nil
        }
        isLoading = true
        let loaded = await appState.loadProjectSessions(project, inProfile: pageProfile)
        guard !Task.isCancelled, generation == reloadGeneration else { return }
        if let loaded { detail = loaded }
        isLoading = false

        let others = appState.projectPageProfiles(besides: pageProfile)
        // The page draws every gathered profile's rows, All on or off, so it
        // reads their Done marks too (each at most every 15 s).
        appState.refreshChatDoneMarks(profiles: [pageProfile] + others)
        guard !others.isEmpty else {
            otherProfiles = nil
            return
        }
        guard Self.shouldReadOtherProfiles(
            force: force,
            pageProfile: pageProfile,
            activeProfile: appState.activeProfile,
            lastReadAt: otherProfilesReadAt
        ) else { return }
        let read = await appState.loadProject(project, inProfiles: others, known: otherProfiles?.matches ?? [:])
        guard !Task.isCancelled, generation == reloadGeneration, var read else { return }
        // A profile whose read failed keeps what the page showed of it.
        for part in otherProfiles?.parts ?? [] where read.failed.contains(part.profile)
            && !read.parts.contains(where: { $0.profile == part.profile }) {
            read.parts.append(part)
        }
        otherProfiles = read
        otherProfilesReadAt = Date()
    }

    /// Starts a session in the project's folder; the conversation pushes
    /// over this page, so Back returns here.
    private func startNewConversation() {
        startNewConversation(in: shownFilter ?? pageProfile)
    }

    private func startNewConversation(in profile: String) {
        if Self.shouldClearOtherProfilesThrottle(pageProfile: pageProfile, profileInUse: profile) {
            // Returning after creating a chat in another profile must read
            // that profile's lanes right away instead of waiting out the 20 s
            // poll window (issue 3910).
            otherProfilesReadAt = nil
        }
        if startsPlainChat {
            Haptics.medium()
            appState.startNewChat(inProfile: profile)
            return
        }
        guard let path = newConversationPath else { return }
        Haptics.medium()
        appState.dismissSidebarDrawer(opening: true)
        appState.createNewSession(cwd: path, inProfile: profile)
    }
}

private extension SessionSummary {
    /// A project page's row: its profile and id, as two profiles' chats can
    /// share an id.
    var projectPageRowID: String { "\(profile ?? "")\u{1F}\(id)" }
}

/// Whose chats a project page shows while they are one profile's (the only
/// one with chats here, or the one picked above the lanes): its picture and
/// name beside the count (issue 1761). Shown with two or more profiles, as
/// the All chip is.
struct ProjectProfileLabel: View {
    @EnvironmentObject private var appState: AppState
    @ScaledMetric(relativeTo: .subheadline) private var avatarSize: CGFloat = 18
    /// Nil names the profile in use.
    let profile: String?

    init(profile: String? = nil) {
        self.profile = profile
    }

    static func shows(in appState: AppState) -> Bool {
        AllProfilesChats.isAvailable(profiles: appState.profiles)
    }

    var body: some View {
        let profile = self.profile ?? appState.activeProfile
        let name = appState.profileDisplayName(profile)
        HStack(spacing: 5) {
            ProfileAvatarView(
                profile: profile,
                displayName: name,
                url: appState.profileAvatarURL(for: profile),
                size: avatarSize
            )
            .accessibilityHidden(true)
            Text(verbatim: name)
                .lineLimit(1)
        }
    }
}

/// A chat's row on a project's page: its list traits and actions around
/// its content, which compares on what it shows (the Chats list's rows,
/// `V2ChatsRow`, are built the same way). The page re-runs its body as a
/// chat is pushed over it or popped off it, with new closures each time;
/// inside an `EquatableView` the traits never reached the List, so they
/// stay out here.
struct V2ProjectSessionRow: View {
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    let session: SessionSummary
    let projectID: String
    let isLast: Bool
    let profileBadge: V2ProfileBadge?
    let onRename: (SessionSummary) -> Void
    let onDelete: (SessionSummary) -> Void
    let onChanged: () -> Void

    init(
        session: SessionSummary,
        projectID: String,
        isLast: Bool,
        profileBadge: V2ProfileBadge?,
        onRename: @escaping (SessionSummary) -> Void,
        onDelete: @escaping (SessionSummary) -> Void,
        onChanged: @escaping () -> Void
    ) {
        self.session = session
        self.projectID = projectID
        self.isLast = isLast
        self.profileBadge = profileBadge
        self.onRename = onRename
        self.onDelete = onDelete
        self.onChanged = onChanged
    }

    var body: some View {
        V2ProjectSessionRowContent(session: session, profileBadge: profileBadge)
            .equatable()
            .v2ListRow(divider: isLast, dividerInset: 16)
            .sessionActions(
                appState: appState,
                session: session,
                nest: nil,
                excludingProjectID: projectID,
                onRename: { onRename(session) },
                onDelete: { onDelete(session) },
                onChanged: onChanged
            )
    }
}

/// What a project page's row shows. Compared on its chat and badge, it
/// redraws for those or a draw of the page's updates, which it observes
/// itself, never because the page re-ran.
struct V2ProjectSessionRowContent: View, Equatable {
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside
    let session: SessionSummary
    let profileBadge: V2ProfileBadge?

    init(session: SessionSummary, profileBadge: V2ProfileBadge?) {
        self.session = session
        self.profileBadge = profileBadge
    }

    nonisolated static func == (lhs: V2ProjectSessionRowContent, rhs: V2ProjectSessionRowContent) -> Bool {
        lhs.session == rhs.session && lhs.profileBadge == rhs.profileBadge
    }

    var body: some View {
        let _ = TranscriptPerf.note(.chatsListRowBody)
        Button {
            Haptics.light()
            appState.dismissSidebarDrawer(opening: true)
            if appState.isOtherProfileRow(session) {
                // The switch to its profile, then the chat, as All opens it.
                appState.openListedSession(session)
            } else {
                appState.requestOpenSession(session.id)
            }
        } label: {
            HStack(spacing: 0) {
                Rectangle()
                    .fill(Color.primary.opacity(0.16))
                    .frame(width: 1.5)
                    .padding(.leading, 21)
                    .padding(.trailing, 4)
                V2SessionRow(
                    title: session.title,
                    time: session.updatedLabel,
                    preview: appState.v2RowPreview(for: session),
                    status: appState.v2RowStatus(for: session),
                    isUnread: appState.isSessionUnread(session),
                    isPinned: appState.isSessionPinned(session),
                    isStarred: appState.isSessionStarred(session),
                    isDone: appState.isSessionDone(session),
                    selection: .chat(isActive: appState.isOpenChatRow(session), beside: openBeside),
                    leadingGlyph: true,
                    profileBadge: profileBadge
                )
            }
        }
        .buttonStyle(.plain)
        // Its saved copy comes into memory as it shows (issue 1725).
        .onAppear { appState.warmSavedCopy(of: session) }
        .accessibilityHint(AppLocalization.string("Swipe or touch and hold for conversation actions."))
        .v2SelectedTrait(.chat(isActive: appState.isOpenChatRow(session), beside: openBeside))
    }
}
