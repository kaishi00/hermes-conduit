//
//  V2TasksView.swift
//  Conduit
//
//  Tasks: a glass segmented control over the Kanban board (its lanes as
//  side-by-side columns) and the scheduled jobs (schedule, next run, and an
//  on/off switch). Each scheduled run is its own conversation, listed in
//  Chats under the Scheduled filter.
//

import SwiftUI

/// Mounts Tasks behind `.equatable()`, equal by AppState identity:
/// redrawn by its own changes only, while the shell redraws on every
/// publish. Its own small type with a synthesized `==`, so a new member of
/// the page doesn't recompile the app (Conduit/Services/EquatableWrappers.swift).
struct V2TasksViewGate: View, Equatable {
    @IdentityEquatable var appState: AppState

    var body: some View {
        V2TasksView(appState: appState)
    }
}

/// Tasks, mounted through V2TasksViewGate.
struct V2TasksView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Followed through `updates`, which holds AppState's changes back
    /// while another tab is up: a hidden board redrew on every publish, a
    /// profile switch's dozens included.
    private let appState: AppState
    @StateObject private var updates: V2ShownUpdates
    @Environment(\.v2Shell) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// Board or Scheduled, read through `updates`: an `@AppStorage` view
    /// redraws on every write to the defaults, whatever its key, a chat's
    /// scroll position included, so the hidden tab redrew with it.
    private var segmentRaw: String {
        get { updates.defaults.string(forKey: Self.segmentKey) ?? Segment.board.rawValue }
        nonmutating set { updates.set(newValue, forKey: Self.segmentKey) }
    }
    static let segmentKey = "conduit.v2.tasksSegment"
    /// How far a page slides: the pages' own width.
    @State private var pageWidth: CGFloat = 0
    /// Where an iPhone Duo's fold crosses the page: half open as a book the
    /// control and the Scheduled list stay in the leading half, clear of
    /// the crease (issue 3593).
    @State private var fold: WindowFold?

    /// Half open as a book, the width beyond the leading half: the
    /// control and the Scheduled list stay clear of the crease.
    private var bookTrailingInset: CGFloat {
        fold?.sideBySideHalves(width: pageWidth).map { $0.crease + $0.trailing } ?? 0
    }

    enum Segment: String, Hashable {
        case board
        case scheduled
    }

    init(appState: AppState) {
        self.appState = appState
        // The top bar's Profiles setting too (`V2ProfileStrip`).
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: Self.defaultsKeys))
    }

    /// The saved settings the tab reads through its updates: its pages',
    /// the Board's and the top bar's Profiles setting (`V2ProfileStrip`).
    static let defaultsKeys = [
        segmentKey, V2ScheduledList.pinnedKey, KanbanView.groupRunningByProfileKey,
        V2SessionsBarPreferences.Profiles.key,
    ]

    private var segment: Binding<Segment> {
        Binding(
            get: { Segment(rawValue: segmentRaw) ?? .board },
            set: { segmentRaw = $0.rawValue }
        )
    }

    var body: some View {
        let selected = segment.wrappedValue
        ZStack {
            V2Backdrop()
            // Both pages stay laid out full size, Board left of Scheduled as
            // in the control, and slide side by side: a switch moves two
            // layers instead of building the other page again, and the Board
            // keeps its scroll position. The page out of sight stops loading
            // (`isTabActive`), takes no touches and is hidden from
            // VoiceOver.
            ZStack {
                page(.board, selected: selected) {
                    KanbanView(columnsLayout: true, isPageShown: selected == .board)
                        .environment(\.readsFarTasks, true)
                        .padding(.horizontal, 14)
                }
                page(.scheduled, selected: selected) {
                    // Half open as a book the jobs keep to the leading
                    // half, with the control above them, so no row or
                    // switch spans the crease (issue 3593).
                    V2ScheduledList(isTabShown: shell.isTabActive)
                        .padding(.trailing, bookTrailingInset)
                }
            }
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: selected)
            // The page out of sight ends at the pages' trailing edge, not
            // the screen's: on a Duo the status strip stands beyond it, and
            // the Scheduled page showed there over the strip. Clipped side
            // to side only, so the pages still scroll under the header.
            .mask {
                Rectangle()
                    .padding(.vertical, -2000)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if abs(width - pageWidth) > 0.5 { pageWidth = width }
            }
            .readsWindowFold($fold)
        }
        .onChange(of: shell.isTabActive, initial: true) { _, shown in
            updates.isShown = shown
        }
        // The control rides in the header, so the pages scroll under one
        // soft edge, as a chat does under its header, instead of stopping
        // at a hard line below the control.
        .v2EdgeBar(.top) {
            VStack(spacing: 2) {
                V2TopBar()
                    .showingFarTasksInPlace()
                TasksSegments(
                    selection: segment,
                    marks: appState.tabMarks,
                    // Another dashboard's board in place isn't the one counted.
                    showsWait: appState.tasksScope == nil
                )
                .padding(.horizontal, 16)
                .padding(.trailing, bookTrailingInset)
                .padding(.bottom, 10)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MinimisedLiveVoiceBar()
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationTitle(V2Tab.tasks.title)
        // A task to show (a Pulse card's) is on the Board.
        .onChange(of: appState.kanbanTaskOpenRequest, initial: true) { _, request in
            if request != nil { segmentRaw = Segment.board.rawValue }
        }
        // The pages and the top bar follow the held updates.
        .environmentObject(updates)
    }

    /// Under Reduce Motion the pages only crossfade.
    private func page<Content: View>(
        _ page: Segment,
        selected: Segment,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isShown = page == selected
        // -1 before the shown page, 1 after it; an offset doesn't mirror on
        // its own, so right to left the Board sits on the right.
        let leading: CGFloat = layoutDirection == .rightToLeft ? 1 : -1
        let side: CGFloat = isShown ? 0 : (page == .board ? leading : -leading)
        // Until the width is known the other page hides instead.
        let slides = !reduceMotion && pageWidth > 0
        return content()
            .v2ProfileSwitchContent()
            .transformEnvironment(\.v2Shell) {
                $0.isTabActive = $0.isTabActive && isShown
                // The page out of sight shows no profile switch, as a
                // hidden tab doesn't: shifted along with the one in view,
                // the Scheduled list laid its rows out again on every
                // frame of the slide.
                if !isShown {
                    $0.contentFaded = false
                    $0.contentShift = 0
                    $0.isPickingProfile = false
                }
            }
            .offset(x: slides ? side * pageWidth : 0)
            .opacity(isShown || slides ? 1 : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}

/// Board and Scheduled, Board wearing the tab's own dot while Scheduled
/// shows, so the dot leads to what waits (issue 5543).
private struct TasksSegments: View {
    @Binding var selection: V2TasksView.Segment
    @ObservedObject var marks: TabMarksStore
    let showsWait: Bool

    var body: some View {
        V2SegmentedControl(
            selection: $selection,
            options: [
                (value: V2TasksView.Segment.board, title: AppLocalization.string("Board", table: .tasks)),
                (value: V2TasksView.Segment.scheduled, title: AppLocalization.string("Scheduled"))
            ],
            waiting: showsWait && marks.marks[.tasks] == .needsYou ? .board : nil
        )
    }
}

/// The scheduled jobs: pinned ones first, then active ones, each with its
/// schedule, next run and an on/off switch (Pause / Resume). Tapping a job
/// opens its detail with Run now and its run history; touch and hold or a
/// swipe gives the same actions as a chat row (Pin, Run now, Pause/Resume).
struct V2ScheduledList: View {
    // Bigger text gets the room to say what a job is and when it runs, as a
    // chat's own row does: a name cut to one line is no use at that size.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The tab's updates (`V2ShownUpdates`): the list waits while another
    /// tab is up.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2Shell) private var shell
    @State private var selectedJob: CronJob?
    @State private var jobPendingDeletion: CronJob?
    @State private var editorTarget: CronJobEditorSheet.Target?
    @State private var showingBlueprints = false
    /// A job a blueprint just made, opened once the gallery has closed.
    @State private var createdJob: CronJob?
    /// Whether the Tasks tab itself is up, whichever page shows: a page
    /// left while it stayed up slides back in, a tab shown again doesn't.
    var isTabShown = true
    /// The dashboard, profile and connection the list last read for.
    @State private var readScope: String?
    /// The page was last hidden by the other page sliding in, with the tab
    /// still up, so showing it again slides.
    @State private var hiddenByPageSlide = false
    /// A page's slide into view, until it has settled and the list has
    /// laid out (`ConduitMotion.easeSpring`).
    private static let pageSlideWait: Duration = .seconds(1)
    /// Pinned jobs, per profile: "profile\tjobID" lines. Kept on the phone;
    /// Hermes has no pin for a job.
    /// Read through `updates`, which lists the key (`V2TasksView`), not
    /// `@AppStorage`, which redraws on every write to the defaults.
    private var pinnedRaw: String {
        get { updates.defaults.string(forKey: Self.pinnedKey) ?? "" }
        nonmutating set { updates.set(newValue, forKey: Self.pinnedKey) }
    }
    static let pinnedKey = "conduit.v2.pinnedCronJobs"

    private var jobs: [CronJob] {
        CronJobFilter.visibleJobs(appState.cronJobs, filter: .all, query: "")
    }

    private var readScopeNow: String {
        "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.activeProfile)|\(appState.isConnected)"
    }

    private func pinKey(_ job: CronJob) -> String {
        "\(appState.activeProfile)\t\(job.id)"
    }

    private var pinKeys: [String] {
        pinnedRaw.split(separator: "\n").map(String.init)
    }


    private func togglePin(_ job: CronJob) {
        Haptics.light()
        let key = appState.readingTasksRuntime { pinKey(job) }
        var keys = pinKeys
        if keys.contains(key) {
            keys.removeAll { $0 == key }
        } else {
            keys.append(key)
        }
        pinnedRaw = keys.joined(separator: "\n")
    }

    /// Drawn from the profile Tasks shows: another combined dashboard's,
    /// in place, through its kept connection (`AppState.tasksScope`), or the
    /// one on screen's.
    var body: some View {
        appState.readingTasksRuntime { list }
    }

    /// What a row draws that isn't the job's own, read with the list (a
    /// row's content is laid out later, outside the list's read).
    private struct RowState {
        let busy: Bool
        let canEdit: Bool
        let zoneLabel: String?
        /// The shown dashboard's Edit filters, beside its models.
        let modelVisibility: ModelVisibility
    }

    /// Runs `body` on the profile Tasks shows as it's tapped, or nowhere
    /// if that far profile has left Tasks before it runs: a far job's id
    /// never goes to the dashboard on screen.
    private func onShown(_ body: @escaping @MainActor () async -> Void) {
        appState.onTasksRuntime(openedOn: appState.tasksFarProfileInEffect, body)
    }

    private var list: some View {
        let all = jobs
        // In the order they were pinned.
        var seen = Set<String>()
        let pinned = pinKeys.compactMap { key in
            seen.insert(key).inserted ? all.first { pinKey($0) == key } : nil
        }
        // Parsed once per pass; each row is told whether it is pinned.
        let pins = Set(pinKeys)
        let others = all.filter { !pins.contains(pinKey($0)) }
        // Read once per pass, for the model lines of jobs that pin one.
        let providers = all.contains(where: \.pinsModel) ? appState.keptModelProviders() : []
        let state = RowState(
            busy: appState.cronJobActionID != nil,
            canEdit: appState.dashboardTicketBridge != nil,
            zoneLabel: scheduleZoneLabel,
            modelVisibility: appState.modelVisibility
        )
        return Group {
            if all.isEmpty && !appState.cronJobsLoading {
                let empty = CronJobFilter.emptyState(filter: .all, hasJobs: false, isSearching: false)
                ScrollView {
                    ContentUnavailableView {
                        Label(empty.title, systemImage: "clock")
                    } description: {
                        Text(empty.description)
                    } actions: {
                        createButtons
                    }
                    .padding(.top, 60)
                }
            } else if all.isEmpty {
                // In a scroll view so pull to refresh still works while loading.
                ScrollView {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 140)
                }
            } else {
                List {
                    Section {
                        createButtons
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                    if !pinned.isEmpty {
                        Section {
                            ForEach(pinned) { row($0, pinned: true, providers: providers, state: state) }
                        } header: {
                            sectionHeader(AppLocalization.string("Pinned"))
                        }
                    }
                    // A "Jobs" header only when it separates the jobs from
                    // pins; otherwise the section starts without a gap.
                    // Both shapes carry one identity, but a first pin or last
                    // unpin still swaps the section between them.
                    if pinned.isEmpty || others.isEmpty {
                        Section {
                            ForEach(others) { row($0, pinned: false, providers: providers, state: state) }
                        } footer: {
                            listFooter
                        }
                        .id("jobs")
                    } else {
                        Section {
                            ForEach(others) { row($0, pinned: false, providers: providers, state: state) }
                        } header: {
                            sectionHeader(AppLocalization.string("Jobs"))
                        } footer: {
                            listFooter
                        }
                        .id("jobs")
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: pinnedRaw)
            }
        }
        // A hidden Tasks tab stays mounted; it loads when shown, like Chats.
        // The list is the dashboard's: another one reads its own, as the drawer's does.
        // The tab's own visibility is in the id too, so a tab hidden or shown
        // while this page is out of sight still records how it was hidden.
        .task(id: "\(readScopeNow)|\(shell.isTabActive)|\(isTabShown)") {
            await appState.actingOnTasksRuntime { await readShown() }
        }
        // The capability report can land after this tab's first read, and the
        // notification read returns early until it does
        // (AppState+CronNotifications.swift:33), which would draw a muted job
        // as unmuted. The drawer's Cron tab re-reads on the same signal
        // (SidebarView.swift:2284); this one does too, and only on the
        // transition, so an open that already knew the capability is not read
        // twice.
        .onChange(of: appState.supportsCronNotifications) { _, supported in
            guard supported, shell.isTabActive else { return }
            onShown { await appState.refreshCronNotifications() }
        }
        // Another dashboard's jobs shown in place: its jobs again (its run
        // chats are its own Chats').
        .refreshable {
            if appState.tasksScope != nil {
                await appState.actingOnTasksRuntime { await appState.refreshScheduledContent() }
            } else {
                await appState.refreshCronContent(repairingCatalog: true)
            }
        }
        .sheet(item: $selectedJob) {
            CronJobDetailSheet(job: $0)
                .environment(\.readsFarTasks, true)
                .environmentObject(appState)
        }
        .sheet(item: $editorTarget) {
            CronJobEditorSheet(target: $0)
                .environment(\.readsFarTasks, true)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingBlueprints, onDismiss: {
            if let createdJob {
                self.createdJob = nil
                selectedJob = createdJob
            }
        }) {
            CronBlueprintGallerySheet { createdJob = $0 }
                .environment(\.readsFarTasks, true)
                .environmentObject(appState)
        }
        .alert("Delete scheduled job?", isPresented: Binding(
            get: { jobPendingDeletion != nil },
            set: { if !$0 { jobPendingDeletion = nil } }
        )) {
            Button("Delete", role: .destructive) {
                guard let job = jobPendingDeletion else { return }
                jobPendingDeletion = nil
                let key = appState.readingTasksRuntime { pinKey(job) }
                onShown {
                    let deleted = await appState.deleteCronJob(job)
                    Haptics.mutationCompleted(deleted)
                    if deleted {
                        pinnedRaw = pinKeys.filter { $0 != key }.joined(separator: "\n")
                    }
                }
            }
            Button("Cancel", role: .cancel) { jobPendingDeletion = nil }
        } message: {
            Text(AppLocalization.string("This removes \(jobPendingDeletion?.displayName ?? "") from Hermes, so it won't run again. Chats from its past runs are kept."))
        }
    }

    /// The list's read as it's shown, on the profile Tasks shows.
    private func readShown() async {
        // A reconnect reads at once, like the first show.
        guard appState.isConnected else { readScope = nil; return }
        guard shell.isTabActive else {
            hiddenByPageSlide = isTabShown
            return
        }
        // Slid back in with what it already read: the read waits for the
        // page to settle. Its publishes each redraw the page, and fell
        // in the slide's first frames. The tab shown again doesn't
        // slide, so it reads at once.
        let slidIn = hiddenByPageSlide
        hiddenByPageSlide = false
        let scope = readScopeNow
        if scope == readScope, slidIn {
            do { try await Task.sleep(for: Self.pageSlideWait) } catch { return }
        }
        readScope = scope
        await appState.refreshScheduledContent()
    }

    /// New job and From a blueprint, over the list (or in its empty state):
    /// side by side, or one under the other where a language's names are too
    /// long for that (issue 5186).
    private var createButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                newJobButton
                blueprintButton
            }
            VStack(alignment: .leading, spacing: 2) {
                newJobButton
                blueprintButton
            }
        }
        .disabled(appState.dashboardTicketBridge == nil)
    }

    private var newJobButton: some View {
        Button {
            Haptics.light()
            editorTarget = .create
        } label: {
            Label(AppLocalization.string("New job", table: .tasks), systemImage: "plus")
        }
        .buttonStyle(.settingsPrimary)
    }

    private var blueprintButton: some View {
        Button {
            Haptics.light()
            showingBlueprints = true
        } label: {
            Label(AppLocalization.string("From a blueprint", table: .tasks), systemImage: "square.grid.2x2")
        }
        .buttonStyle(.settings)
    }

    /// Runs are kept out of the All list in Chats, so a job running every
    /// few minutes doesn't bury the conversations; the Scheduled filter
    /// there lists them, one tap away.
    private var listFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppLocalization.string("Each run is saved as its own conversation. Chats lists them under the Scheduled filter. Ask Hermes to add or change a schedule.", table: .tasks))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Button {
                Haptics.light()
                shell.showScheduledRuns()
            } label: {
                Label(AppLocalization.string("Show runs in Chats", table: .tasks), systemImage: "bubble.left.and.bubble.right")
                    .scaledFont(.footnote.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .tint(.conduitAccent)
        }
        .padding(.top, 6)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func actions(_ job: CronJob, pinned: Bool, state: RowState) -> some View {
        Button {
            togglePin(job)
        } label: {
            Label(
                pinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                systemImage: pinned ? "pin.slash" : "pin"
            )
        }
        if !job.isFinished {
            Button {
                Haptics.medium()
                onShown { _ = await appState.performCronAction(.trigger, for: job) }
            } label: {
                Label(AppLocalization.string("Run now"), systemImage: "play.fill")
            }
            .disabled(state.busy)
            Button {
                Haptics.selection()
                onShown { _ = await appState.performCronAction(job.enabled ? .pause : .resume, for: job) }
            } label: {
                Label(
                    job.enabled ? AppLocalization.string("Pause") : AppLocalization.string("Resume"),
                    systemImage: job.enabled ? "pause" : "play"
                )
            }
            .disabled(state.busy)
        }
        Button {
            selectedJob = job
        } label: {
            Label(AppLocalization.string("Details"), systemImage: "info.circle")
        }
        Button {
            editorTarget = .edit(job)
        } label: {
            Label(AppLocalization.string("Edit"), systemImage: "pencil")
        }
        .disabled(!state.canEdit)
        Button(role: .destructive) {
            jobPendingDeletion = job
        } label: {
            Label(AppLocalization.string("Delete"), systemImage: "trash")
        }
        .disabled(state.busy)
    }

    private func row(_ job: CronJob, pinned: Bool, providers: [ProviderInfo], state: RowState) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                Haptics.light()
                selectedJob = job
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if pinned {
                            Image(systemName: "pin.fill")
                                .scaledFont(.caption2.weight(.bold))
                                .foregroundStyle(Color.conduitAccent)
                                .accessibilityLabel(AppLocalization.string("Pinned"))
                        }
                        Text(job.displayName)
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    }
                    Text(CronScheduleText.describe(job, zoneLabel: state.zoneLabel) ?? AppLocalization.string("No schedule"))
                        .scaledFont(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .scaledFont(.caption.weight(.semibold))
                            .conduitFixedGlyph()
                            .accessibilityHidden(true)
                        Text(nextRunLine(job))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    }
                    .scaledFont(.footnote)
                    .foregroundStyle(job.isActive ? Color.conduitScheduled : Color.primary.opacity(0.45))
                    // A job on a model or reasoning of its own says which;
                    // the rest run on the profile's.
                    if job.pinsModel, let model = job.modelSummary(in: providers, hiding: state.modelVisibility) {
                        HStack(spacing: 5) {
                            Image(systemName: "cpu")
                                .scaledFont(.caption.weight(.semibold))
                                .conduitFixedGlyph()
                                .accessibilityHidden(true)
                            Text(model)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        }
                        .scaledFont(.footnote)
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .accessibilityLabel(AppLocalization.string("Model") + ", " + model)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppLocalization.string("Opens the job's details and run history. Touch and hold for more actions.", table: .tasks))

            if !job.isFinished {
                Toggle(isOn: Binding(
                    get: { job.enabled },
                    set: { on in
                        Haptics.selection()
                        onShown { _ = await appState.performCronAction(on ? .resume : .pause, for: job) }
                    }
                )) {
                    Text(job.displayName)
                }
                .labelsHidden()
                .accessibilityLabel(Text(job.displayName))
                .tint(.conduitAccent)
                .disabled(state.busy)
            }
        }
        .padding(.vertical, 4)
        .dynamicTypeSize(...DynamicTypeSize.listRowCap)
        .listRowBackground(Color.primary.opacity(0.06))
        .contextMenu { actions(job, pinned: pinned, state: state) }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                togglePin(job)
            } label: {
                Label(
                    pinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                    systemImage: pinned ? "pin.slash" : "pin"
                )
            }
            .tint(.conduitAccent)
            // On the side away from Run now, so it isn't hit by accident.
            // Not a destructive role: that removes the row before the
            // confirmation is answered.
            Button {
                Haptics.light()
                jobPendingDeletion = job
            } label: {
                Label(AppLocalization.string("Delete"), systemImage: "trash")
            }
            .tint(.red)
            .disabled(state.busy)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !job.isFinished {
                Button {
                    Haptics.medium()
                    onShown { _ = await appState.performCronAction(.trigger, for: job) }
                } label: {
                    Label(AppLocalization.string("Run now"), systemImage: "play.fill")
                }
                .tint(.conduitScheduled)
                .disabled(state.busy)
                Button {
                    Haptics.selection()
                    onShown { _ = await appState.performCronAction(job.enabled ? .pause : .resume, for: job) }
                } label: {
                    Label(
                        job.enabled ? AppLocalization.string("Pause") : AppLocalization.string("Resume"),
                        systemImage: job.enabled ? "pause" : "play"
                    )
                }
                .tint(.orange)
                .disabled(state.busy)
            }
        }
    }

    /// The profile zone Hermes runs schedules in, when it isn't this
    /// iPhone's (a schedule's times are that zone's wall clock).
    private var scheduleZoneLabel: String? {
        ProfileTimeZone.scheduleZoneLabel(profileSetting: appState.activeProfileTimeZoneSetting)
    }

    /// "Next run in 3 hours" or "Next run Monday 8:00 AM", the job's state
    /// when it won't run again.
    private func nextRunLine(_ job: CronJob) -> String {
        guard job.isActive else { return job.statusLabel }
        guard let raw = job.nextRunAt, !raw.isEmpty else { return job.statusLabel }
        guard let date = CronScheduleText.parseDate(raw) else {
            return AppLocalization.string("Next run \(raw)", table: .tasks)
        }
        return AppLocalization.string("Next run \(CronScheduleText.runTimeText(date))", table: .tasks)
    }
}

private struct ReadsFarTasksKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The Tasks tab's Board and its scheduled job sheets: they read and act
    /// on the profile Tasks shows, another combined dashboard's in place
    /// (`AppState.readingTasksRuntime`), rather than the one on screen's.
    /// Off elsewhere (the drawer's), which always shows the one on screen.
    var readsFarTasks: Bool {
        get { self[ReadsFarTasksKey.self] }
        set { self[ReadsFarTasksKey.self] = newValue }
    }
}
