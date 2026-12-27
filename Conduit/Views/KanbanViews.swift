import SwiftUI

enum KanbanPollingPolicy {
    static let boardIntervalNanoseconds = nanoseconds(PollCadence.kanbanBoard)
    static let detailIntervalNanoseconds = nanoseconds(PollCadence.kanbanTaskDetail)

    /// The board's poll: 8 s, or 60 s while the live event stream is
    /// connected and says when to read; stretched in Low Power and Low Data
    /// Mode. Without the stream, a board that stays the same read after read
    /// is read less often (`withoutStream`).
    static func boardInterval(streaming: Bool, unchangedReads: Int = 0, conditions: DeviceConditions) -> UInt64 {
        nanoseconds(PollCadence.stretched(
            streaming ? PollCadence.kanbanWhileStreaming : withoutStream(PollCadence.kanbanBoard, unchangedReads: unchangedReads),
            by: conditions
        ))
    }

    /// The open task's poll: 4 s, or 60 s while the stream is connected (a
    /// batch touching the task reads it at once), and less often without the
    /// stream while it stays the same (`withoutStream`).
    static func detailInterval(streaming: Bool, unchangedReads: Int = 0, conditions: DeviceConditions) -> UInt64 {
        nanoseconds(PollCadence.stretched(
            streaming ? PollCadence.kanbanWhileStreaming : withoutStream(PollCadence.kanbanTaskDetail, unchangedReads: unchangedReads),
            by: conditions
        ))
    }

    /// A poll standing in for the live stream (a network that refuses the
    /// socket): its usual interval, then 15 s after 15 reads that found
    /// nothing new, 30 s after 45, and its usual interval again once a read
    /// finds a change (issue 1728).
    static func withoutStream(_ interval: TimeInterval, unchangedReads: Int) -> TimeInterval {
        let steps: [TimeInterval] = [interval, 15, 15, 30]
        return max(interval, steps[min(max(unchangedReads, 0) / 15, steps.count - 1)])
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(seconds * 1_000_000_000)
    }
}

/// Pure draft-reconciliation rules for the task detail surface, extracted so
/// polling behavior is deterministically testable without UI timing.
enum KanbanDetailDraftPolicy {
    static func isDirty(
        draftTitle: String,
        draftBody: String,
        draftStatus: String,
        baselineTitle: String,
        baselineBodyText: String,
        baselineStatus: String
    ) -> Bool {
        draftTitle != baselineTitle
            || draftBody != baselineBodyText
            || draftStatus != baselineStatus
    }

    static func serverMovedIndependently(
        serverTitle: String,
        serverBodyText: String,
        serverStatus: String,
        baselineTitle: String,
        baselineBodyText: String,
        baselineStatus: String
    ) -> Bool {
        serverTitle != baselineTitle
            || serverBodyText != baselineBodyText
            || serverStatus != baselineStatus
    }
}

/// A staged destructive delete request: the task captured BY VALUE plus the
/// loaded board/server context (KanbanBoardContextStamp) that staged it.
/// The task id alone is deliberately NOT the ownership token — ids can
/// collide across independent boards/servers.
struct PendingCardDelete: Equatable {
    let task: KanbanTask
    let stamp: KanbanBoardContextStamp

    var taskID: String { task.id }
}

/// Permanent deletion from CARDS is a two-step action (Kanban V2
/// correctness). Card entry points — the ellipsis menu AND the context menu —
/// only STAGE a confirmation request BOUND to the board/server context that
/// staged it; the destructive DELETE is issued solely by an explicit
/// confirmation that still owns that exact context. Lane moves and Archive
/// stay immediate and non-destructive.
enum KanbanCardDeletePolicy {
    enum Request: Equatable {
        case none
        case confirm(PendingCardDelete)
        case perform(KanbanTask)
    }

    /// What a card's Delete… entry resolves to: NEVER the destructive
    /// mutation by itself — always a context-stamped confirmation.
    static func cardRequestedDelete(for task: KanbanTask, stamp: KanbanBoardContextStamp) -> Request {
        .confirm(PendingCardDelete(task: task, stamp: stamp))
    }

    /// Cancellation stages nothing.
    static func cancelled() -> Request {
        .none
    }

    /// FAIL-CLOSED ownership validation at the destructive boundary: the
    /// staged confirmation may resolve to a DELETE only while the store's
    /// currently loaded context is EXACTLY the context that staged it (same
    /// board slug AND same configuration generation) and the visible
    /// snapshot is still the actionable one. After a board switch, a server
    /// reconfigure, or during in-flight board navigation, the stale request
    /// is discarded without sending anything.
    static func confirmed(
        staged: PendingCardDelete?,
        currentStamp: KanbanBoardContextStamp?,
        isSnapshotActionable: Bool
    ) -> Request {
        guard isSnapshotActionable,
              let staged,
              let currentStamp,
              staged.stamp == currentStamp else { return .none }
        return .perform(staged.task)
    }
}

/// Issue #98 (Kanban selection chrome on narrow iPhones): pure presentation
/// policy for the V3C multi-select header and the bottom bulk-action bar.
/// Extracted so the responsive decisions — which chrome variant renders,
/// what each bulk action shows, and how counts pluralize — stay
/// deterministic and regression-testable without dragging the whole board
/// screen into a test harness.
enum KanbanSelectionChromePolicy {
    /// Which top-row chrome is visible. Selection mode REPLACES the ordinary
    /// interactive board controls instead of sharing their row: at iPhone
    /// widths "Cancel" plus "N tasks selected" cannot coexist with the board
    /// picker / overflow / refresh / add buttons without wrapping into
    /// character fragments (issue #98).
    enum HeaderVariant: Equatable {
        case standardBoardControls
        case compactSelection
    }

    static func headerVariant(isSelectionActive: Bool) -> HeaderVariant {
        isSelectionActive ? .compactSelection : .standardBoardControls
    }

    /// Exiting selection mode is an idle-time action only: while a bulk
    /// operation is in flight (`bulkBusy`) Cancel stays inert so an exit can
    /// never race the in-flight mutation's frozen-context bookkeeping.
    static func allowsCancelExit(bulkBusy: Bool) -> Bool {
        !bulkBusy
    }

    /// ONE logical single-line label — never a vertical letter column.
    static func selectedCountLabel(count: Int) -> String {
        AppLocalization.string("\(count) tasks selected", table: .tasks)
    }

    /// One bulk-action control in the bottom bar. `title == nil` renders it
    /// icon-only (the compact width variant).
    struct BulkActionDescriptor: Equatable, Identifiable {
        enum Kind: Equatable {
            case move
            case assign
            case more
        }

        let kind: Kind
        /// Visible text; nil means icon-only.
        let title: String?
        let systemImage: String

        var id: Kind { kind }

        /// Stable automation identifier shared by BOTH variants so tests (and
        /// UI automation) see identical semantics for full and compact bars.
        var accessibilityIdentifier: String {
            switch kind {
            case .move: return "kanban.bulk.move"
            case .assign: return "kanban.bulk.assign"
            case .more: return "kanban.bulk.more"
            }
        }
    }

    /// Roomy variant: icon + title per action.
    static var fullBulkActions: [BulkActionDescriptor] { [
        BulkActionDescriptor(kind: .move, title: AppLocalization.string("Move"), systemImage: "arrow.left.arrow.right"),
        BulkActionDescriptor(kind: .assign, title: AppLocalization.string("Assign", table: .tasks), systemImage: "person.fill.badge.plus"),
        BulkActionDescriptor(kind: .more, title: AppLocalization.string("More"), systemImage: "ellipsis.circle"),
    ]
    }

    /// Compact variant (narrow widths): the SAME actions, icon-only.
    static let compactBulkActions: [BulkActionDescriptor] = [
        BulkActionDescriptor(kind: .move, title: nil, systemImage: "arrow.left.arrow.right"),
        BulkActionDescriptor(kind: .assign, title: nil, systemImage: "person.fill.badge.plus"),
        BulkActionDescriptor(kind: .more, title: nil, systemImage: "ellipsis.circle"),
    ]

    /// VoiceOver text — deliberately IDENTICAL for both variants: the labels,
    /// not visual titles, carry the meaning when icons stand alone. The noun
    /// is singular for exactly one selected task, plural otherwise.
    static func bulkAccessibilityLabel(_ kind: BulkActionDescriptor.Kind, selectedCount: Int) -> String {
        // The catalog's plural variations own both grammars; the code never
        // assembles an English plural.
        switch kind {
        case .move:
            return AppLocalization.string("Move \(selectedCount) selected task", table: .tasks)
        case .assign:
            return AppLocalization.string("Assign \(selectedCount) selected task", table: .tasks)
        case .more:
            return AppLocalization.string("More actions for \(selectedCount) selected task", table: .tasks)
        }
    }
}

/// Issue #98: one bulk-action control SHARED by both responsive variants of
/// the bottom bar (labeled when roomy, icon-only when narrow). Accessibility
/// semantics are variant-independent by construction.
struct KanbanBulkBarButtonItem: View {
    let descriptor: KanbanSelectionChromePolicy.BulkActionDescriptor
    let selectedCount: Int

    var body: some View {
        Group {
            if let title = descriptor.title {
                Label(title, systemImage: descriptor.systemImage)
            } else {
                Image(systemName: descriptor.systemImage)
                    // Icon-only still needs a comfortable tap target even
                    // though it draws less ink; 36pt keeps the compact row
                    // single-line at phone widths while honoring most of the
                    // HIG touch-target guidance.
                    .padding(.horizontal, 4)
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityIdentifier(descriptor.accessibilityIdentifier)
        .accessibilityLabel(
            KanbanSelectionChromePolicy.bulkAccessibilityLabel(descriptor.kind, selectedCount: selectedCount)
        )
    }
}

/// Issue #98: the DEDICATED compact selection-mode header row. It REPLACES
/// the ordinary board header entirely while selection is active, so the row
/// never re-contests its width against the board picker / overflow /
/// refresh / add controls. Cancel stays an idle-only action (`bulkBusy`
/// keeps it disabled); the count remains ONE logical label.
struct KanbanSelectionHeaderBar: View {
    let selectedCount: Int
    let bulkBusy: Bool
    let onCancel: () -> Void

    private var countLabel: String {
        KanbanSelectionChromePolicy.selectedCountLabel(count: selectedCount)
    }

    var body: some View {
        // Review-gate refinement: the WHOLE row shares one glass capsule,
        // mirroring the legacy selection pill and the search/filter bar
        // idiom, instead of glassing the Cancel button alone.
        HStack(spacing: 8) {
            Button {
                // Belt-and-suspenders alongside .disabled(bulkBusy) below:
                // the idle-only contract is pinned independently by
                // testCancelExitIsIdleOnlyAndStaysBlockedWhileBulkBusy.
                if KanbanSelectionChromePolicy.allowsCancelExit(bulkBusy: bulkBusy) {
                    onCancel()
                }
            } label: {
                Text("Cancel")
                    .scaledFont(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
            }
            .disabled(bulkBusy)
            .accessibilityIdentifier("kanban.selection.cancel")
            .accessibilityLabel("Exit selection mode")

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text(countLabel)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityLabel(countLabel)
                if bulkBusy {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .conduitGlassControl(cornerRadius: 14)
        .accessibilityIdentifier("kanban.selection.header")
    }
}

/// Issue #98: the responsive bulk-action group from the bottom bar —
/// labeled actions when horizontal space allows, icon-only otherwise
/// (`ViewThatFits` instead of wrapping every title into fragments). Both
/// candidates carry THE SAME Move / Assign / More semantics with identical
/// accessibility labels and identifiers; the caller keeps ownership of
/// staging payloads and of the overflow menu content.
struct KanbanBulkActionsCluster<MoreMenu: View>: View {
    let selectedCount: Int
    /// Resolved by the caller; equivalent to the pre-#98 per-control
    /// predicate (a control is enabled exactly when "!canRunBulk || bulkBusy"
    /// is false).
    let controlsEnabled: Bool
    let onMove: () -> Void
    let onAssign: () -> Void
    let moreMenuContent: MoreMenu

    init(
        selectedCount: Int,
        controlsEnabled: Bool,
        onMove: @escaping () -> Void,
        onAssign: @escaping () -> Void,
        @ViewBuilder moreMenuContent: () -> MoreMenu
    ) {
        self.selectedCount = selectedCount
        self.controlsEnabled = controlsEnabled
        self.onMove = onMove
        self.onAssign = onAssign
        self.moreMenuContent = moreMenuContent()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                ForEach(KanbanSelectionChromePolicy.fullBulkActions) { action in
                    control(action)
                }
            }
            // Fallback spacing is kept EQUAL (not wider) than the primary
            // candidate: under extreme width pressure ViewThatFits falls
            // back to the LAST candidate, so the fallback must never be the
            // wider one. Bare icons keep separation via their own padding.
            HStack(spacing: 12) {
                ForEach(KanbanSelectionChromePolicy.compactBulkActions) { action in
                    control(action)
                }
            }
        }
    }

    /// ONE shared control factory for both responsive variants: identical
    /// gating and accessibility semantics whether labeled or icon-only.
    @ViewBuilder
    private func control(_ action: KanbanSelectionChromePolicy.BulkActionDescriptor) -> some View {
        switch action.kind {
        case .move:
            Button(action: onMove) {
                KanbanBulkBarButtonItem(descriptor: action, selectedCount: selectedCount)
            }
            .disabled(!controlsEnabled)
        case .assign:
            Button(action: onAssign) {
                KanbanBulkBarButtonItem(descriptor: action, selectedCount: selectedCount)
            }
            .disabled(!controlsEnabled)
        case .more:
            Menu {
                moreMenuContent
            } label: {
                KanbanBulkBarButtonItem(descriptor: action, selectedCount: selectedCount)
            }
            .disabled(!controlsEnabled)
        }
    }
}

struct KanbanView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// V2's Tasks › Board: every lane as a column, side by side in a
    /// horizontal scroll, instead of one lane behind the chip selector.
    var columnsLayout = false
    /// Whether Tasks shows the Board rather than Scheduled: switching away
    /// folds the opened lanes, as leaving the tab does (foldOpenedLanes).
    var isPageShown = true

    init(columnsLayout: Bool = false, isPageShown: Bool = true) {
        self.columnsLayout = columnsLayout
        self.isPageShown = isPageShown
        _store = State(initialValue: KanbanStore())
    }

    /// Tests host the real board over a store whose service they supply.
    init(columnsLayout: Bool, store: KanbanStore) {
        self.columnsLayout = columnsLayout
        _store = State(initialValue: store)
    }

    /// AppState's changes as the board's screen passes them on
    /// (`V2ShownUpdates`): V2's Tasks holds them back while another tab is
    /// up; the drawer's board takes each (`SidebarKanbanView`).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    /// V2's Tasks: the board is the dashboard's Tasks shows, another
    /// combined one's in place through its kept connection
    /// (`AppState.tasksScope`); the drawer's is always the one on screen's.
    @Environment(\.readsFarTasks) private var readsFarTasks
    @State private var store: KanbanStore
    /// The dashboard (`serverIdentityKey`) the store was last pointed at.
    /// The board shows only once it matches, so nothing the store held
    /// before (or its empty state) is drawn: it's pointed before the first
    /// frame, and on a switch before the next one (#1533).
    @State private var configuredServerKey: String?
    @State private var selectedTask: KanbanTask?
    /// The board the open task was opened on: a change of loaded board
    /// closes it, since its id may name another task on the new board.
    @State private var selectedTaskBoard: String?
    /// The task request being opened (AppState.kanbanTaskOpenRequest).
    @State private var openingRequest: UUID?
    @State private var showNewTask = false
    @State private var newTaskStatus = "todo"
    @State private var newTaskContext: KanbanBoardContextStamp?
    @State private var includeArchived = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2Shell) private var shell
    /// Control Center or a Face ID sheet only dips the scene to inactive:
    /// the stream and the poll stop in the background, not on a dip.
    @Environment(\.scenePhase) private var scenePhase
    /// iPhone-native interaction: one selected lane rendered as a vertical
    /// card list behind a horizontally scrolling chip selector.
    @State private var selectedLane: String?
    /// V2 columns: the lane the sideways board is scrolled to (its leading
    /// column), which the jump bar marks and sets.
    @State private var scrolledColumn: String?
    /// Where an iPhone Duo's fold crosses the board, and the board's width:
    /// the columns fit the inner screen, and half open as a book keep off
    /// the crease (issue 3593, KanbanFoldBoardLayout).
    @State private var boardFold: WindowFold?
    @State private var boardWidth: CGFloat = 0
    /// The lane whose chip was tapped last: half open as a book the board
    /// scrolls to its page, and the chip stays marked while that page shows.
    @State private var tappedColumn: String?
    /// Bumped by a fold change and a chip tap: the scroll a fold change
    /// puts off until its new scroll view is up lands only if neither came
    /// after it.
    @State private var foldScrollToken = 0
    /// Empty lanes whose chip was tapped: drawn as columns although empty.
    /// The rest stay folded into the jump bar until a card lands in them
    /// (KanbanCalmBoardPolicy.fold). An open empty lane's fold button puts
    /// it back, and leaving the board folds them all (foldOpenedLanes), as
    /// on the desktop.
    @State private var openedLanes: Set<String> = []
    /// Done shows its last week until Show all.
    @State private var showAllDone = false
    /// Permanent deletion from a card is a TWO-STEP action (V2): BOTH card
    /// entry points (ellipsis menu and context menu) stage the task here
    /// TOGETHER WITH the loaded board/server context that staged it, and
    /// only an explicit confirmation that still owns that context issues the
    /// destructive DELETE. Archive and lane moves stay immediate.
    @State private var pendingDelete: PendingCardDelete?
    /// V3A board-level administration: orchestration settings sheet,
    /// profile routing descriptions, and the manual dispatcher nudge.
    @State private var showOrchestrationSettings = false
    @State private var showProfileRouting = false
    /// Unobtrusive post-nudge feedback ("Dispatcher nudged"); transient only.
    /// Token-guarded so a rapid second nudge OR a board switch invalidates an
    /// older auto-hide timer (a stale timer must never clear a newer notice).
    @State private var nudgeNoticeState = KanbanNudgeNoticeState()
    /// V3B board administration: editor sheets + staged archive confirmation.
    @State private var showBoardSettings = false
    @State private var showNewBoard = false
    @State private var pendingBoardArchive: PendingBoardArchive?
    /// V3B filters. Assignee/tenant are TRANSIENT view state (never persisted
    /// across servers); Show Archived keeps its existing semantics; Group
    /// Running by Profile is a persisted UI preference (desktop parity).
    @State private var showFilters = false
    @State private var assigneeFilter: String?
    @State private var tenantFilter: String?
    /// Read through the Tasks tab's updates, which list the key
    /// (`V2TasksView.defaultsKeys`): an `@AppStorage` view redraws on every
    /// write to the defaults, whatever its key, so the hidden board did.
    private var groupRunningByProfile: Bool {
        get { updates.defaults.bool(forKey: Self.groupRunningByProfileKey) }
        nonmutating set { updates.set(newValue, forKey: Self.groupRunningByProfileKey) }
    }
    static let groupRunningByProfileKey = "conduit.kanbanGroupRunningByProfile"
    /// V3C multi-select + bulk operations. Selection belongs to ONE exact
    /// board/server context captured when selection mode begins; the selected
    /// IDs alone are never ownership.
    @State private var selectionContext: KanbanBoardContextStamp?
    @State private var selectedTaskIDs: Set<String> = []
    @State private var bulkBusy = false
    @State private var bulkLiveness = KanbanEditorLiveness()
    @State private var pendingBulkOperation: PendingBulkOperation?
    @State private var pendingBulkDelete: PendingBulkDelete?
    @State private var showBulkMove = false
    @State private var showBulkAssign = false
    @State private var showBulkPriority = false
    @State private var showBulkFailures = false
    @State private var lastBulkOutcome: KanbanBulkOperationOutcome?
    @State private var bulkNoticeState = KanbanBulkNoticeState()
    @State private var bulkPriorityValue = 0

    /// Read on the dashboard the board shows (`readsFarTasks`).
    private func onBoardDashboard<T>(_ body: () -> T) -> T {
        readsFarTasks ? appState.readingTasksRuntime(body) : body()
    }

    /// The bridge to the dashboard the board shows.
    private var boardBridge: DashboardTicketBridge? { onBoardDashboard { appState.dashboardTicketBridge } }
    /// The dashboard the board shows.
    private var boardDashboardID: UUID? { onBoardDashboard { appState.activeDashboardID } }

    private var bridgeIdentity: ObjectIdentifier? {
        boardBridge.map { ObjectIdentifier($0) }
    }

    // MARK: - V3C selection state

    private var isSelectionActive: Bool {
        selectionContext != nil
    }

    /// The selection is usable only while its captured stamp still equals the
    /// current actionable loaded context.
    private var isSelectionOwned: Bool {
        KanbanBulkSelectionPolicy.isOwned(
            selectionContext: selectionContext,
            currentStamp: store.loadedContextStamp,
            isSnapshotActionable: store.isSelectedSnapshotLoaded
        )
    }

    private var sortedSelectedIDs: [String] {
        selectedTaskIDs.sorted()
    }

    private func exitSelectionMode() {
        selectionContext = nil
        selectedTaskIDs = []
        pendingBulkOperation = nil
        pendingBulkDelete = nil
        bulkStagedSelection = nil
        showBulkMove = false
        showBulkAssign = false
        showBulkPriority = false
        lastBulkOutcome = nil
        bulkNoticeState.clear()
        showBulkFailures = false
    }

    /// Opens the task a request names, on whichever board holds it, once
    /// a board has loaded and shows; says so when no board has it. A load
    /// that fails while the request waits drops it, so it never opens
    /// later (an error left from before doesn't), and so do leaving Tasks
    /// and a switch to another dashboard. A newer request wins: an
    /// older lookup that finishes later changes nothing.
    private func openRequestedTask() {
        guard shell.isTabActive, let request = appState.kanbanTaskOpenRequest, openingRequest != request.id else { return }
        guard request.dashboardID == boardDashboardID else {
            appState.kanbanTaskOpenRequest = nil
            return
        }
        // Waits out a load in flight too: an earlier request's board switch
        // landing later would leave this task's sheet reading the wrong board.
        guard store.loadedBoardSlug != nil, !store.isLoading else { return }
        openingRequest = request.id
        Task {
            defer {
                if appState.kanbanTaskOpenRequest?.id == request.id { appState.kanbanTaskOpenRequest = nil }
            }
            // Still the request, on its dashboard, with Tasks showing: one left behind opens nothing.
            let current = {
                appState.kanbanTaskOpenRequest?.id == request.id && boardDashboardID == request.dashboardID
                    && shell.isTabActive
            }
            do {
                let found = try await store.findTask(id: request.taskID, onBoard: request.board)
                guard current() else { return }
                guard let found else {
                    store.showMutationError(KanbanServiceError.invalidResponse(
                        AppLocalization.string("Couldn't find Kanban task \(request.taskID) on your boards.", table: .tasks)))
                    return
                }
                if found.board != store.loadedBoardSlug {
                    // Checked again after the lookup: a newer request mustn't have its board switched under it.
                    guard current() else { return }
                    await store.selectBoard(slug: found.board, includeArchived: includeArchived)
                    // The switch failed: its own error shows, and the old board's sheet would read the wrong board.
                    guard current(), store.loadedBoardSlug == found.board else { return }
                }
                openTask(found.task)
            } catch is CancellationError {
                return
            } catch {
                if current() { store.showMutationError(error) }
            }
        }
    }

    /// Opens a task's sheet, noting the board it belongs to.
    private func openTask(_ task: KanbanTask) {
        selectedTaskBoard = store.openTaskBoardSlug
        selectedTask = task
    }

    /// Prune selected IDs against the authoritative loaded board (polling
    /// keeps running during selection mode). Tasks that disappeared from the
    /// board are dropped; lane switches never prune.
    private func pruneSelectionAgainstBoard() {
        guard let board = store.board, !selectedTaskIDs.isEmpty else { return }
        let alive = Set(board.columns.flatMap { $0.tasks.map(\.id) })
        let pruned = KanbanBulkSelectionPolicy.prune(selected: selectedTaskIDs, aliveTaskIDs: alive)
        if pruned != selectedTaskIDs {
            selectedTaskIDs = pruned
            if pruned.isEmpty { exitSelectionMode() }
        }
    }

    /// Configuration/polling key. Deliberately EXCLUDES appState.activeProfile:
    /// Hermes Kanban is a shared cross-profile board anchored at the Hermes
    /// root, so Conduit's UI profile switch does not change Kanban data. It
    /// names the open dashboard, so a switch with no bridge shows the new
    /// dashboard's kept board.
    private var pollingKey: String {
        "\(serverIdentityKey)|archived=\(includeArchived)"
    }

    /// V3D: the live /events stream identity. ANY component change (server,
    /// generation, concrete loaded board) retires the current socket; the new
    /// context starts from its own authoritative watermark.
    private var liveEventsKey: String {
        KanbanLiveUpdateSupport.streamKey(
            bridgeIdentity: bridgeIdentity,
            baseURL: boardBridge?.baseURL ?? "",
            configurationGeneration: store.currentConfigurationGeneration,
            loadedBoardSlug: store.loadedBoardSlug,
            includeArchived: includeArchived
        )
    }

    /// Foreground live invalidation stream. REST stays canonical: frames are
    /// coalesced into batches, and each batch drives ONE authoritative store
    /// refresh plus a touched-detail publication. Socket failures are silent
    /// here by design - the ordinary poll keeps Kanban usable.
    private func runLiveEventStream() async {
        guard let bridge = boardBridge,
              let stamp = store.loadedContextStamp,
              store.isSelectedSnapshotLoaded,
              let watermark = KanbanLiveUpdateSupport.initialWatermark(from: store.board) else {
            // Not actionable yet / malformed watermark: polling alone until
            // the key changes (a completed load updates loadedBoardSlug).
            return
        }
        let coordinator = KanbanEventStreamCoordinator(
            configuration: .init(
                stamp: stamp,
                boardSlug: stamp.boardSlug,
                initialCursor: watermark,
                baseURL: bridge.baseURL
            ),
            socketFactory: { [authorizer = bridge.requestAuthorizer] url in
                try await URLSessionKanbanEventSocket.open(url: url, authorizer: authorizer)
            },
            ticketMinter: { try await bridge.mintTicket() },
            sleeper: { nanoseconds in try await Task.sleep(nanoseconds: nanoseconds) },
            onConnectionChange: { [store] connected in store.setLiveStreamConnected(connected) },
            onBatch: { [includeArchived] invalidation in
                let disposition = await store.refreshFromEvent(
                    expectedContext: invalidation.context,
                    includeArchived: includeArchived
                )
                // A retired generation (owning task cancelled mid-refresh)
                // publishes nothing and reports discard.
                if disposition == .refreshed, Task.isCancelled {
                    return .discard
                }
                switch disposition {
                case .refreshed:
                    store.publishLiveInvalidation(invalidation)
                    return .completed
                case .deferred:
                    return .retrySoon
                case .stale:
                    return .discard
                }
            }
        )
        await coordinator.run()
    }

    /// Server identity only (bridge + URL). When THIS changes, administrator
    /// sheets (orchestration settings / profiles) owned by the old server
    /// must not remain open over the new one: a settings editor seeded from
    /// A would otherwise sit on top of B. Board selection within the same
    /// server does NOT dismiss them (their data is server-global), and
    /// ordinary board polling never changes this key.
    /// Another board or server: no lane carries over, and a fold's scroll
    /// still waiting (foldScrollToken) doesn't land on it.
    private func clearLanes() {
        scrolledColumn = nil
        tappedColumn = nil
        foldScrollToken += 1
        // Another board starts folded, Done at its last week.
        openedLanes = []
        showAllDone = false
    }

    /// Leaving the board (another tab, or Tasks switched to Scheduled) folds the
    /// empty lanes opened from the jump bar and puts Done back at its last
    /// week, so the board comes back calm, as the desktop's does.
    private func foldOpenedLanes() {
        // A chip's scroll still waiting (foldScrollToken) mustn't land on a
        // lane this just folded.
        foldScrollToken += 1
        openedLanes = []
        showAllDone = false
    }

    /// The lanes the column board draws: those with cards, and empty ones
    /// opened from the jump bar.
    private var shownColumns: [KanbanColumn] {
        KanbanCalmBoardPolicy.fold(visibleColumns, opened: openedLanes).shown
    }

    private var serverIdentityKey: String {
        "\(String(describing: bridgeIdentity))|\(boardBridge?.baseURL ?? "")|\(boardDashboardID?.uuidString ?? "")"
    }

    /// Points the store at the open dashboard, and shows what the board
    /// showed last time there (#1533), before the first frame and offline
    /// too.
    private func configureStore() {
        let bridge = boardBridge
        let dashboardID = boardDashboardID
        let dashboardURL = dashboardID.flatMap { appState.savedDashboardRegistry.dashboard(with: $0)?.normalizedURL }
        // The Tasks tab's dot follows the board at once.
        store.onBoardsRead = { [weak appState = self.appState] boards in
            appState?.noteKanbanBoards(boards, dashboardID: dashboardID)
        }
        store.configure(
            requester: bridge,
            serverIdentity: bridge?.baseURL ?? dashboardURL ?? "",
            // Kept under the dashboard it shows, as Pulse's far task store keeps them.
            answers: onBoardDashboard { appState.screenAnswers(profile: AppState.KeptRoute.everyProfile) }
        )
        configuredServerKey = serverIdentityKey
    }

    private var visibleColumns: [KanbanColumn] {
        guard let board = store.board else { return [] }
        return KanbanBoardFilterPolicy.visibleColumns(
            board: board,
            search: searchText,
            assignee: assigneeFilter,
            tenant: tenantFilter
        )
    }

    var body: some View {
        VStack(spacing: 12) {
            header

            if configuredServerKey != serverIdentityKey || (store.isLoading && store.board == nil) {
                Spacer()
                ProgressView("Loading board…")
                    .tint(.conduitAccent)
                Spacer()
            } else if let errorMessage = store.errorMessage, store.board == nil {
                // The poll reads again on its own; Try Again doesn't wait
                // for it (issue 2719).
                ContentUnavailableView {
                    Label("Kanban Unavailable", systemImage: "rectangle.3.group")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Try Again") {
                        Task { await store.refresh(includeArchived: includeArchived) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isLoading)
                    .accessibilityIdentifier("kanban.unavailable.retry")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.board != nil {
                if visibleColumns.isEmpty {
                    ContentUnavailableView("No Columns", systemImage: "rectangle.3.group")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    laneBoard
                        .overlay(alignment: .topTrailing) {
                            VStack(alignment: .trailing, spacing: 6) {
                                if let nudgeNotice = nudgeNoticeState.notice {
                                    Label(nudgeNotice, systemImage: "checkmark.circle")
                                        .scaledFont(.caption)
                                        .foregroundStyle(.green)
                                        .padding(8)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .transition(.opacity)
                                }
                                if let bulkNotice = bulkNoticeState.text {
                                    Label(bulkNotice, systemImage: bulkNoticeState.kind == .success ? "checkmark.circle" : "exclamationmark.triangle.fill")
                                        .scaledFont(.caption)
                                        .foregroundStyle(bulkNoticeState.kind == .success ? Color.green : Color.orange)
                                        .padding(8)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .transition(.opacity)
                                }
                                if let mutationError = store.mutationErrorMessage {
                                    HStack(spacing: 6) {
                                        Text(mutationError)
                                    Button { store.clearMutationError() } label: {
                                        Image(systemName: "xmark.circle.fill")
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Dismiss Kanban error")
                                    }
                                    .scaledFont(.caption)
                                    .foregroundStyle(.red)
                                    .padding(8)
                                    .background(.ultraThinMaterial, in: Capsule())
                                } else if let refreshError = store.errorMessage {
                                    Text("Refresh failed: \(refreshError)")
                                        .scaledFont(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(8)
                                        .background(.ultraThinMaterial, in: Capsule())
                                }
                            }
                            .padding(.top, 4)
                        }
                }
            } else {
                ContentUnavailableView("No Board", systemImage: "rectangle.3.group")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The drawer owns the backdrop and the side gutters, as it does for
        // the Sessions and Cron tabs; a second backdrop here painted an
        // inset rectangle over the drawer's own.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .readsWindowFold($boardFold)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if abs(width - boardWidth) > 0.5 { boardWidth = width }
        }
        .sheet(item: $selectedTask) { task in
            KanbanTaskDetailView(task: task)
                .environment(store)
                .environment(\.readsFarTasks, readsFarTasks)
                .environmentObject(appState)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showNewTask) {
            KanbanTaskComposerView(initialStatus: newTaskStatus, expectedContext: newTaskContext)
                .environment(store)
                .environment(\.readsFarTasks, readsFarTasks)
                .environmentObject(appState)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showOrchestrationSettings) {
            KanbanOrchestrationSettingsSheet()
                .environment(store)
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showProfileRouting) {
            KanbanProfileRoutingScreen()
                .environment(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showBoardSettings) {
            // Board Settings is tied to the CONCRETE loaded board (never a
            // re-read of the mutable selection); the button is disabled while
            // no loaded metadata exists.
            if let board = loadedBoardMetadata {
                KanbanBoardEditorView(mode: .settings(board: board), includeArchived: includeArchived)
                    .environment(store)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $showNewBoard) {
            KanbanBoardEditorView(mode: .create, includeArchived: includeArchived)
                .environment(store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showFilters) {
            KanbanBoardFilterSheet(
                includeArchived: $includeArchived,
                assigneeFilter: $assigneeFilter,
                tenantFilter: $tenantFilter,
                groupRunningByProfile: Binding(get: { groupRunningByProfile }, set: { groupRunningByProfile = $0 })
            )
            .environment(store)
            .foldAwareDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        // V3C: bulk action sheets all consume the FROZEN staged selection;
        // composition can never re-read the live selection or context.
        .sheet(isPresented: $showBulkMove, onDismiss: { bulkStagedSelection = nil }) {
            bulkMoveSheet
        }
        .sheet(isPresented: $showBulkAssign, onDismiss: { bulkStagedSelection = nil }) {
            bulkAssignSheet
        }
        .sheet(isPresented: $showBulkPriority, onDismiss: { bulkStagedSelection = nil }) {
            bulkPrioritySheet
        }
        .sheet(isPresented: $showBulkFailures) {
            bulkFailuresSheet
        }
        .confirmationDialog(
            "Archive Board?",
            isPresented: Binding(
                get: { pendingBoardArchive != nil },
                set: { if !$0 { pendingBoardArchive = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingBoardArchive
        ) { staged in
            Button("Archive", role: .destructive) { confirmBoardArchive(staged) }
            Button("Cancel", role: .cancel) { pendingBoardArchive = nil }
        } message: { staged in
            Text("Archive “\(staged.displayName)”?\nThe board will be removed from the active board list. Its tasks are not being permanently deleted.")
        }
        // Permanent deletion from cards is CONFIRMED before the DELETE is
        // issued; the wording matches the detail screen's delete alert. The
        // staged request (task + staging context) is passed BY VALUE through
        // the alert's presenting binding, so the destructive action never
        // depends on reading mutable state that alert dismissal may already
        // have cleared — and confirmCardDelete re-validates context
        // ownership before anything is sent.
        .alert(
            "Delete this task?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { staged in
            Button("Delete", role: .destructive) { confirmCardDelete(staged) }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("This permanently removes the task from the selected Hermes board.")
        }
        // V3C: bulk destructive confirmations operate on the STAGED immutable
        // values (frozen ids + context), never on the live selection.
        .confirmationDialog(
            bulkArchiveTitle,
            isPresented: Binding(
                get: { pendingBulkOperation != nil && pendingBulkOperation?.action == .archive },
                set: { if !$0 { pendingBulkOperation = nil; bulkStagedSelection = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingBulkOperation
        ) { staged in
            Button(bulkArchiveActionTitle(count: staged.ids.count), role: .destructive) {
                // Consumed: the stage must not survive into a later action.
                pendingBulkOperation = nil
                bulkStagedSelection = nil
                runBulk(PendingBulkOperation(ids: staged.ids, context: staged.context, action: .archive))
            }
            Button("Cancel", role: .cancel) { pendingBulkOperation = nil; bulkStagedSelection = nil }
        } message: { staged in
            Text("They will be moved out of the active board view. Tasks are not being permanently deleted.")
        }
        .confirmationDialog(
            bulkDeleteTitle,
            isPresented: Binding(
                get: { pendingBulkDelete != nil },
                set: { if !$0 { pendingBulkDelete = nil; bulkStagedSelection = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingBulkDelete
        ) { staged in
            Button(bulkDeleteActionTitle(count: staged.taskIDs.count), role: .destructive) {
                confirmBulkDelete(staged)
            }
            Button("Cancel", role: .cancel) { cancelBulkDelete() }
        } message: { _ in
            Text("This will permanently delete the selected tasks. This action cannot be undone.")
        }
        // Proactive disarm: when the loaded board identity changes, any
        // staged destructive confirmation is now foreign. (The confirm-time
        // ownership check below remains the hard boundary.)
        .onChange(of: store.loadedBoardSlug) { _, _ in
            // The open task belongs to the board it was opened on: its edits
            // would land on a same-id task of the new board.
            if selectedTask != nil,
               !KanbanDetailLoadPolicy.sheetStaysOpen(openedOnBoard: selectedTaskBoard, nowOnBoard: store.openTaskBoardSlug) {
                selectedTask = nil
            }
            pendingDelete = nil
            // V3A merge pass: a board switch drops any visible nudge feedback
            // IMMEDIATELY (the alpha success capsule must never linger on
            // beta) and bumps the token so the old auto-hide timer can never
            // mutate a later notice.
            nudgeNoticeState.invalidateOnContextChange()
            // V3B: a staged archive, the board-settings/new-board editors and
            // the filter sheet (board-scoped rosters) belong to the PREVIOUS
            // board - disarm/dismiss them, and clear transient filters so no
            // stale roster value lingers in the UI state.
            pendingBoardArchive = nil
            showBoardSettings = false
            showNewBoard = false
            showFilters = false
            // So is a New Task draft (its lane and workspace default).
            showNewTask = false
            assigneeFilter = nil
            tenantFilter = nil
            // V3C: a board switch invalidates every selected ID - selection
            // is owned by the previous board/server context.
            exitSelectionMode()
        }
        .onChange(of: serverIdentityKey) { _, _ in
            // Server changed: the admin sheets belonged to the old server.
            showOrchestrationSettings = false
            showProfileRouting = false
            showBoardSettings = false
            showNewBoard = false
            showFilters = false
            showNewTask = false
            pendingBoardArchive = nil
            nudgeNoticeState.invalidateOnContextChange()
            exitSelectionMode()
            clearLanes()
            // The new one's kept board, before the next frame.
            configureStore()
        }
        // Another board: no lane carries over. Here, not on the board
        // itself, which isn't up while the next board loads.
        .onChange(of: store.resolvedSelectedBoardSlug) { _, _ in
            clearLanes()
        }
        // V3C: the authoritative board keeps polling during selection mode;
        // prune ghost selections against it (never transfer by index).
        .onChange(of: store.board) { _, _ in
            pruneSelectionAgainstBoard()
        }
        // A task to show (a Pulse card's), once the board is up and showing.
        .onChange(of: appState.kanbanTaskOpenRequest, initial: true) { _, _ in openRequestedTask() }
        .onChange(of: store.loadedBoardSlug) { _, _ in openRequestedTask() }
        .onChange(of: isPageShown) { _, shown in
            if !shown { foldOpenedLanes() }
        }
        .onChange(of: shell.isTabActive) { _, isActive in
            if !isActive { foldOpenedLanes() }
            // Leaving Tasks before the task could open drops the request, so it never opens unasked later.
            if !isActive, let request = appState.kanbanTaskOpenRequest, openingRequest != request.id {
                appState.kanbanTaskOpenRequest = nil
            }
            openRequestedTask()
        }
        .onChange(of: store.isLoading) { wasLoading, isLoading in
            // A load that just failed with no board to show: the request can't open.
            if wasLoading, !isLoading, store.loadedBoardSlug == nil, store.errorMessage != nil,
               appState.kanbanTaskOpenRequest != nil, openingRequest != appState.kanbanTaskOpenRequest?.id {
                appState.kanbanTaskOpenRequest = nil
            }
            openRequestedTask()
        }
        // V2 keeps a visited Tasks tab mounted behind the selected one: the
        // board listens and polls only while it shows and the app is on
        // screen, and catches up when it comes back. Outside V2 the board is
        // always active while the app is.
        .task(id: "\(liveEventsKey)|\(shell.isTabActive)|\(scenePhase == .background)") {
            guard shell.isTabActive, scenePhase != .background else { return }
            await runLiveEventStream()
            store.setLiveStreamConnected(false)
        }
        .onAppear(perform: configureStore)
        .task(id: pollingKey) {
            selectedTask = nil
            configureStore()
            await store.reload(includeArchived: includeArchived)
        }
        // The stream connecting or dropping restarts the poll: a dropped
        // stream may have missed events, so the board reads at once.
        .task(id: "\(pollingKey)|\(shell.isTabActive)|\(scenePhase == .background)|\(store.liveStreamConnected)") {
            guard shell.isTabActive, scenePhase != .background else { return }
            // Back on the tab, or the stream gone: refresh what changed
            // meanwhile. The first load is the configure task's own, and a
            // stream that just connected has nothing to catch up on.
            if store.loadedBoardSlug != nil, !store.liveStreamConnected {
                await store.poll(includeArchived: includeArchived)
            }
            // Without the stream, reads that find nothing new space
            // themselves out.
            var unchangedReads = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: KanbanPollingPolicy.boardInterval(
                        streaming: store.liveStreamConnected,
                        unchangedReads: unchangedReads,
                        conditions: DeviceConditionsMonitor.shared.current
                    ))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                // poll skips a read under a write or another load: that tick
                // isn't a read, so it doesn't count.
                guard !store.isMutating, !store.isLoading else { continue }
                let before = store.board
                await store.poll(includeArchived: includeArchived)
                // A failed read keeps the base pace, so a recovery shows soon.
                unchangedReads = store.errorMessage == nil && store.board == before ? unchangedReads + 1 : 0
            }
        }
    }

    /// Manual dispatcher nudge (V3A §5): a lightweight board action with
    /// unobtrusive feedback. The board/server stamp is captured
    /// SYNCHRONOUSLY by nudgeTapped() before any Task; the store revalidates
    /// it at its mutation boundary. No diagnostics are fabricated from the
    /// backend response (the desktop renders none either).
    private func nudgeTapped() {
        guard !store.isMutating, store.isSelectedSnapshotLoaded,
              let stamp = store.loadedContextStamp else { return }
        Task { await nudgeDispatcher(context: stamp) }
    }

    private func nudgeDispatcher(context: KanbanBoardContextStamp) async {
        do {
            try await store.nudgeDispatcher(expectedContext: context, includeArchived: includeArchived)
            // V3A final pass: a /dispatch that succeeded on the OLD server
            // after the UI moved elsewhere is UI-inert - its success must
            // never surface as feedback on the new context.
            guard KanbanNudgePolicy.shouldShowNotice(
                capturedStamp: context,
                currentStamp: store.loadedContextStamp,
                isSnapshotActionable: store.isSelectedSnapshotLoaded
            ) else { return }
            var token = 0
            withAnimation(.easeOut(duration: 0.15)) {
                token = nudgeNoticeState.show(AppLocalization.string("Dispatcher nudged", table: .tasks))
            }
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return // cancelled (view dismissed / task replaced): leave as-is
            }
            guard !Task.isCancelled else { return }
            // Only the notice instance whose token is still current may clear
            // itself (a newer nudge or a board switch already invalidated it).
            withAnimation(.easeOut(duration: 0.3)) { nudgeNoticeState.hideIfCurrent(token) }
        } catch {
            // Store-owned mutation error presentation (current generation only).
        }
    }

    // MARK: - V3B board administration helpers

    /// The metadata of the CONCRETE board currently loaded (nil while
    /// loading/navigation keeps a stale snapshot visible).
    private var loadedBoardMetadata: KanbanBoardMetadata? {
        guard let slug = store.loadedBoardSlug else { return nil }
        return store.boards.first { $0.slug == slug }
    }

    /// Archive targets the concrete LOADED board and is refused for the
    /// backend-immortal default board (remove_board raises; surfaced as 400).
    private var canArchiveSelectedBoard: Bool {
        guard let slug = store.loadedBoardSlug,
              store.isSelectedSnapshotLoaded,
              !store.isMutating else { return false }
        return slug != "default"
    }

    /// Stage the archive BY VALUE (slug + name + board/server stamp) at the
    /// menu tap; only an explicit confirmation that still owns the stamp may
    /// archive, and the store revalidates the stamp at its mutation boundary.
    private func stageBoardArchive() {
        guard let slug = store.loadedBoardSlug,
              let stamp = store.loadedContextStamp,
              store.isSelectedSnapshotLoaded else { return }
        let name = loadedBoardMetadata?.name ?? slug
        pendingBoardArchive = PendingBoardArchive(slug: slug, displayName: name, stamp: stamp)
    }

    private func confirmBoardArchive(_ staged: PendingBoardArchive) {
        pendingBoardArchive = nil
        Task {
            try? await store.archiveBoard(
                slug: staged.slug,
                expectedContext: staged.stamp,
                includeArchived: includeArchived
            )
        }
    }

    // MARK: - Lane-based iPhone board

    /// Native mobile interaction: horizontally scrolling lane chips over one
    /// vertically scrolling card list for the selected lane. Locked/system
    /// lanes stay visible with their counts but are marked and never offer
    /// creation, matching upstream LOCKED_COLUMNS semantics.
    private var laneBoard: some View {
        laneLayout
            // Scrolling the board puts the search keyboard away.
            .scrollDismissesKeyboard(.immediately)
    }

    @ViewBuilder
    private var laneLayout: some View {
        if columnsLayout {
            columnBoard
        } else {
            chipLaneBoard
                .refreshable { await store.refresh(includeArchived: includeArchived) }
        }
    }

    /// V2: each lane is a column of cards with its status symbol, name and
    /// count; the board scrolls sideways, a column at a time, and the jump
    /// bar above lists every lane the server reported (Blocked and Done
    /// included) with its count, so each is one tap away.
    ///
    /// Pull to refresh belongs to each column's own list. On the sideways
    /// board it made the board scroll vertically too (a refresh control
    /// turns on vertical bounce), so a swipe that wasn't perfectly level
    /// dragged the board up and down instead of on to the next lanes.
    private var columnBoard: some View {
        let columns = shownColumns
        let layout = foldLayout
        return VStack(spacing: 8) {
            columnJumpBar(visibleColumns, shown: columns)
                .padding(.trailing, bookTrailingInset)
            if let layout, let book = layout.book {
                // Half open as a book: a page at a time, each page's columns
                // either side of the crease, so at rest none spans it.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        // Each page is known by its first lane, as the
                        // ForEach's identity: scrollPosition reads that, so
                        // a swipe to a page updates scrolledColumn.
                        ForEach(layout.pages(columns).map(KanbanBookPage.init)) { page in
                            bookPage(page, book: book)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.bottom, 14)
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $scrolledColumn, anchor: .leading)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    // Eager: eight-odd lanes, every one laid out and in the
                    // accessibility tree, not only those on screen.
                    HStack(alignment: .top, spacing: KanbanFoldBoardLayout.spacing) {
                        ForEach(columns) { column in
                            boardColumn(column, width: layout?.columnWidth)
                                .id(column.name)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, layout == nil ? 2 : 0)
                    .padding(.bottom, 14)
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $scrolledColumn, anchor: .leading)
                // Sideways only, whatever a column holds.
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            }
        }
        // Folding to a book or opening flat keeps the lane in view: as a
        // book the board scrolls by pages, known by their first lane.
        .onChange(of: layout?.book?.perPage) { old, _ in
            // The board's scroll view is a new one after the change, which
            // starts at its leading edge: scroll it to the lane once it's up.
            guard let target = KanbanFoldBoardLayout.laneAfterFold(
                tapped: tappedColumn, scrolled: scrolledColumn, oldPerPage: old,
                new: layout, in: columns.map(\.name)
            ) else { return }
            foldScrollToken += 1
            let token = foldScrollToken
            scrolledColumn = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                guard token == foldScrollToken else { return }
                scrolledColumn = target
            }
        }
        // A lane that left the board, or another board, starts the board at
        // its leading edge rather than at a lane id that isn't there.
        .onChange(of: columns.map(\.name)) { _, names in
            guard let scrolled = scrolledColumn else { return }
            if !names.contains(scrolled) {
                scrolledColumn = nil
            } else if let anchor = layout?.anchor(for: scrolled, in: names), anchor != scrolled {
                // As a book a lane coming or going ahead of the page moves
                // the pages' first lanes: keep the one that holds this lane.
                scrolledColumn = anchor
            }
        }
        .overlay(alignment: .top) {
            if !store.isSelectedSnapshotLoaded, store.errorMessage == nil {
                Label("Loading \(store.selectedBoardMetadata?.name ?? store.resolvedSelectedBoardSlug)…", systemImage: "hourglass")
                    .scaledFont(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelectionActive {
                bulkActionBar
            }
        }
    }

    /// Every lane as a chip with its count; tapping one brings its column
    /// into view. The lanes with cards come first; the empty ones, folded
    /// out of the board, follow under Empty, and a tap opens one.
    private func columnJumpBar(_ columns: [KanbanColumn], shown: [KanbanColumn]) -> some View {
        let marked = KanbanFoldBoardLayout.markedLane(
            tapped: tappedColumn, scrolled: scrolledColumn, perPage: foldLayout?.book?.perPage, in: shown.map(\.name)
        )
        let current = KanbanColumnBoardPolicy.currentColumn(scrolledTo: marked, in: shown)
        let shownNames = Set(shown.map(\.name))
        let summaries = KanbanColumnBoardPolicy.summaries(for: columns)
        let folded = summaries.filter { !shownNames.contains($0.status) }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(summaries.filter { shownNames.contains($0.status) }) { summary in
                        columnJumpChip(summary, isCurrent: summary.status == current)
                            .id(summary.status)
                    }
                    if !folded.isEmpty {
                        Text(AppLocalization.string("Empty", table: .tasks))
                            .scaledFont(.caption2.weight(.semibold))
                            .textCase(.uppercase)
                            .foregroundStyle(.conduitTertiary)
                            .padding(.leading, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(folded) { summary in
                            columnJumpChip(summary, isCurrent: false)
                                .id(summary.status)
                                .opacity(0.7)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 1)
            }
            .frame(minHeight: 34)
            .onChange(of: current) { _, status in
                guard let status else { return }
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(status, anchor: .center)
                }
            }
        }
    }

    private func columnJumpChip(_ summary: KanbanBoardColumnSummary, isCurrent: Bool) -> some View {
        let tint = KanbanStatusPresentation.forStatus(summary.status).tint
        return Button {
            tappedColumn = summary.status
            foldScrollToken += 1
            guard shownColumns.contains(where: { $0.name == summary.status }) else {
                // A folded lane: open it as a column, then scroll to it once it's laid out.
                openedLanes.insert(summary.status)
                let token = foldScrollToken
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    guard token == foldScrollToken else { return }
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                        scrolledColumn = foldLayout?.anchor(for: summary.status, in: shownColumns.map(\.name)) ?? summary.status
                    }
                }
                return
            }
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                scrolledColumn = foldLayout?.anchor(for: summary.status, in: shownColumns.map(\.name)) ?? summary.status
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: summary.systemImage)
                    .scaledFont(.caption2)
                Text(summary.title)
                    .scaledFont(.caption.weight(isCurrent ? .bold : .semibold))
                Text(String(summary.count))
                    .scaledFont(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if summary.isLocked {
                    Image(systemName: "lock.fill")
                        .scaledFont(.caption2)
                        .imageScale(.small)
                        .foregroundStyle(.conduitTertiary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6).frame(minHeight: 30)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isCurrent ? .primary : .secondary)
        .conduitGlassControl(cornerRadius: 15, tint: isCurrent ? tint.opacity(0.16) : .clear)
        .accessibilityLabel(summary.title + ", " + AppLocalization.string("\(summary.count) tasks", table: .tasks))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// A lane's rows in the order it draws them: by profile, headers
    /// included, while Running is grouped, so a card moving between groups
    /// glides too.
    private func laneOrder(_ column: KanbanColumn) -> [String] {
        guard KanbanRunningGroupPolicy.shouldApply(lane: column.name, enabled: groupRunningByProfile) else {
            return KanbanCalmBoardPolicy.drawnTasks(column, showAllDone: showAllDone, searching: isSearching).map(\.id)
        }
        return KanbanRunningGroupPolicy.flatOrder(for: column.tasks)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A lane's cards, as both boards draw them: Running by profile while
    /// grouped, Blocked by why it waits, Done its last week with Show all,
    /// the rest in the board's order.
    @ViewBuilder
    private func laneRows(_ column: KanbanColumn) -> some View {
        if KanbanRunningGroupPolicy.shouldApply(lane: column.name, enabled: groupRunningByProfile) {
            ForEach(KanbanRunningGroupPolicy.group(column.tasks)) { group in
                runningGroupHeader(group)
                ForEach(group.tasks) { task in
                    taskCard(task)
                }
            }
        } else if column.name == "blocked", let groups = KanbanCalmBoardPolicy.blockedGroups(column.tasks) {
            ForEach(groups) { group in
                laneGroupHeader(group.group.title, count: group.tasks.count)
                ForEach(group.tasks) { task in
                    taskCard(task)
                }
            }
        } else if column.name == "done", !isSearching {
            let recent = KanbanCalmBoardPolicy.recentDone(column.tasks)
            let shown = showAllDone ? column.tasks : recent
            if !column.tasks.isEmpty {
                laneGroupHeader(
                    showAllDone
                        ? AppLocalization.string("All done", table: .tasks)
                        : AppLocalization.string("Last \(String(KanbanCalmBoardPolicy.doneWindowDays)) days", table: .tasks),
                    count: nil
                )
            }
            ForEach(shown) { task in
                taskCard(task)
            }
            if shown.isEmpty, !column.tasks.isEmpty {
                Text(AppLocalization.string("Nothing finished in the last \(String(KanbanCalmBoardPolicy.doneWindowDays)) days.", table: .tasks))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            if recent.count < column.tasks.count {
                Button {
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { showAllDone.toggle() }
                } label: {
                    Text(showAllDone
                        ? AppLocalization.string("Show the last \(String(KanbanCalmBoardPolicy.doneWindowDays)) days", table: .tasks)
                        : AppLocalization.string("Show all \(column.tasks.count)", table: .tasks))
                        .scaledFont(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
            }
        } else {
            ForEach(column.tasks) { task in
                taskCard(task)
            }
        }
    }

    /// The board's layout on an iPhone Duo's inner screen; nil anywhere
    /// else, and on the iPhone's lane chips.
    private var foldLayout: KanbanFoldBoardLayout? {
        guard columnsLayout else { return nil }
        return KanbanFoldBoardLayout.make(boardWidth: boardWidth, fold: boardFold, columnCount: shownColumns.count)
    }

    /// Half open as a book, the controls above the board stay in the
    /// leading half, clear of the crease: the width they leave.
    private var bookTrailingInset: CGFloat {
        guard let book = foldLayout?.book else { return 0 }
        return book.crease + book.trailingWidth
    }

    /// One page of the board half open as a book: its leading columns, the
    /// crease, its trailing columns.
    private func bookPage(_ page: KanbanBookPage, book: KanbanFoldBoardLayout.Book) -> some View {
        HStack(alignment: .top, spacing: 0) {
            HStack(alignment: .top, spacing: KanbanFoldBoardLayout.spacing) {
                ForEach(page.leading) { column in
                    boardColumn(column, width: book.leadingColumnWidth)
                }
            }
            .frame(width: book.leadingWidth, alignment: .leading)
            Color.clear
                .frame(width: book.crease)
                .accessibilityHidden(true)
            HStack(alignment: .top, spacing: KanbanFoldBoardLayout.spacing) {
                ForEach(page.trailing) { column in
                    boardColumn(column, width: book.trailingColumnWidth)
                }
            }
            .frame(width: book.trailingWidth, alignment: .leading)
        }
        .frame(width: boardWidth, alignment: .leading)
    }

    /// A lane's column; `width` is its width with padding (a Duo's fitted
    /// columns), nil for the board's usual 270.
    private func boardColumn(_ column: KanbanColumn, width: CGFloat? = nil) -> some View {
        let presentation = KanbanStatusPresentation.forStatus(column.name)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: presentation.systemImage)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(presentation.tint)
                Text(presentation.displayName)
                    .scaledFont(.subheadline.weight(.semibold))
                Text(String(column.tasks.count))
                    .scaledFont(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if presentation.isBackendControlled {
                    Image(systemName: "lock.fill")
                        .scaledFont(.caption2)
                        .imageScale(.small)
                        .foregroundStyle(.conduitTertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel(presentation.displayName + ", " + AppLocalization.string("\(column.tasks.count) tasks", table: .tasks))
            // An empty lane is only drawn once opened from the jump bar: its
            // fold button puts it back under Empty (the desktop's lane head
            // has the same button, back into its EMPTY strip).
            .overlay(alignment: .trailing) {
                if KanbanCalmBoardPolicy.canFold(column) {
                    Button {
                        foldScrollToken += 1
                        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                            openedLanes = KanbanCalmBoardPolicy.folding(column.name, opened: openedLanes)
                        }
                    } label: {
                        // 36 pt to tap, as the bulk bar's icon buttons; the
                        // negative padding keeps the header its height.
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .padding(.vertical, -8)
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppLocalization.string("Fold into Empty", table: .tasks) + ", " + presentation.displayName)
                    .help(AppLocalization.string("Fold into Empty", table: .tasks))
                }
            }

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 9) {
                    laneRows(column)
                }
                // A card moving into this lane eases in, one leaving eases out, and the rest glide.
                .reorderMotion(laneOrder(column), reduceMotion: reduceMotion)
                .padding(.bottom, 8)
            }
            .refreshable { await store.refresh(includeArchived: includeArchived) }
        }
        .frame(width: width.map { $0 - KanbanFoldBoardLayout.columnPadding * 2 } ?? 250)
        .padding(KanbanFoldBoardLayout.columnPadding)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder
    private var chipLaneBoard: some View {
        let columns = visibleColumns
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(columns) { column in
                        laneChip(column)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 1)
            }
            .frame(minHeight: 34)

            if let column = resolvedLaneColumn(in: columns) {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 9) {
                        // V3B: Running grouped by profile - AFTER all
                        // filters (the column above is already filtered).
                        laneRows(column)
                    }
                    .reorderMotion(laneOrder(column), reduceMotion: reduceMotion)
                    .padding(.horizontal, 1)
                    .padding(.bottom, 14)
                }
                // NOTE: bottom action bar is applied as an overlay on the
                // whole lane board (see laneBoard modifiers).
                .overlay(alignment: .top) {
                    if !store.isSelectedSnapshotLoaded, store.errorMessage == nil {
                        Label("Loading \(store.selectedBoardMetadata?.name ?? store.resolvedSelectedBoardSlug)…", systemImage: "hourglass")
                            .scaledFont(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
            } else {
                Spacer()
            }
        }
        // V3C: bottom action bar while selection is active (compact height,
        // above the home indicator; safe-area-inset aware).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelectionActive {
                bulkActionBar
            }
        }
    }

    // MARK: - V3C card interactions

    /// Navigation invariant: while the selected board is still loading,
    /// the cards on screen are another board's, or the kept ones the board
    /// opened on (#1533). They stay read-only - no taps, menus, moves, or
    /// deletes - until the snapshot lands; the board still scrolls.
    private func taskCard(_ task: KanbanTask) -> some View {
        taskCardContent(task)
            .disabled(!store.isSelectedSnapshotLoaded)
    }

    @ViewBuilder
    private func taskCardContent(_ task: KanbanTask) -> some View {
        let isSelected = selectedTaskIDs.contains(task.id)
        let actionsInert = isSelectionActive || bulkBusy
        if isSelectionActive {
            // Selection-mode a11y: announce selection state per card; the
            // base combined "Open task" accessibility behavior stays intact
            // outside selection mode (review M5).
            cardCore(task: task, isSelected: isSelected, actionsInert: actionsInert)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityLabel(selectionA11yLabel(task: task, isSelected: isSelected))
        } else {
            cardCore(task: task, isSelected: isSelected, actionsInert: actionsInert)
        }
    }

    /// Selection-mode VoiceOver label: status/lane context retained + the
    /// selection state (review: never color-only, never strictly ID-only).
    private func selectionA11yLabel(task: KanbanTask, isSelected: Bool) -> Text {
        let lane = KanbanStatusPresentation.forStatus(task.status).displayName
        let body = task.latestSummary ?? task.title
        return Text((isSelected ? AppLocalization.string("Task \(task.id), selected", table: .tasks) : AppLocalization.string("Task \(task.id), not selected", table: .tasks)) + ", " + lane + ": " + body)
    }

    private func cardCore(task: KanbanTask, isSelected: Bool, actionsInert: Bool) -> some View {
        let inertMove: (String) -> Void = { _ in }
        let inertTap: () -> Void = {}
        return KanbanCardView(
            task: task,
            hasDispatcherFallback: !(store.orchestration?.resolvedDefaultAssignee ?? "").isEmpty,
            isMenusDisabled: actionsInert,
            onOpen: {
                // Selection mode: normal card tap TOGGLES selection and must
                // never open the detail sheet.
                if isSelectionActive {
                    toggleSelection(task.id)
                } else {
                    openTask(task)
                }
            },
            onMove: actionsInert ? inertMove : { status in Task { await move(task, to: status) } },
            onArchive: actionsInert ? inertTap : { Task { await archive(task) } },
            onDelete: actionsInert ? inertTap : { stageCardDelete(task) }
        )
        .overlay(alignment: .topTrailing) {
            if isSelectionActive {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.6))
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        // No long-press gesture: the card's native context menu owns the
        // hold (review M6); "Select tasks" is the reliable entry point.
        .scaleEffect(isSelected && isSelectionActive ? 0.985 : 1)
        .animation(.easeOut(duration: 0.12), value: isSelected)
    }

    private func enterSelectionMode() {
        guard !isSelectionActive, let stamp = store.loadedContextStamp, store.isSelectedSnapshotLoaded else { return }
        selectionContext = stamp
        selectedTaskIDs = []
        bulkNoticeState.clear()
        lastBulkOutcome = nil
    }

    private func toggleSelection(_ id: String) {
        guard isSelectionOwned, !bulkBusy else { return }
        if selectedTaskIDs.contains(id) {
            selectedTaskIDs.remove(id)
        } else {
            selectedTaskIDs.insert(id)
        }
        if selectedTaskIDs.isEmpty {
            exitSelectionMode()
        }
    }

    // MARK: - V3C bulk action bar

    private var bulkActionBar: some View {
        HStack(spacing: 10) {
            Text(selectedCountLabel)
                .scaledFont(.subheadline.weight(.semibold))
                .lineLimit(1)
                .accessibilityLabel(selectedCountLabel)
            Spacer()
            if bulkBusy {
                ProgressView().controlSize(.small)
            }
            // Issue #98: adapt to available horizontal width instead of
            // wrapping every action label into character fragments. Roomy:
            // icon + title; narrow: icon-only — SAME actions, SAME staging,
            // SAME accessibility labels in both variants.
            KanbanBulkActionsCluster(
                selectedCount: selectedTaskIDs.count,
                // Equivalent to the pre-#98 per-control predicate:
                // "enabled" ⇔ canRunBulk && !bulkBusy (i.e. disabled unless
                // the staged selection is owned, non-empty, and no bulk op
                // is in flight).
                controlsEnabled: canRunBulk && !bulkBusy,
                onMove: {
                    // Placeholder payload: the Move sheet composes the real
                    // destination from the FROZEN staged selection.
                    stageBulk(.move(""))
                },
                onAssign: {
                    // Placeholder payload: the Assign sheet composes the choice.
                    stageBulk(.assign(nil))
                },
                moreMenuContent: {
                    bulkOverflowMenuContent
                }
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 2)
    }

    /// Overflow actions behind "More" (Priority / Archive / Delete). Staging
    /// paths preserved verbatim from the pre-#98 implementation.
    @ViewBuilder
    private var bulkOverflowMenuContent: some View {
        Button {
            // BLOCKER fix: Priority MUST route through the same
            // staging path as every other action - the sheet then
            // composes from the frozen stage and can never reuse a
            // stale stage from an earlier Archive/Delete flow. The
            // payload value is a placeholder (Apply re-freezes it).
            stageBulk(.priority(0))
        } label: {
            Label("Set Priority…", systemImage: "number")
        }
        .disabled(!canRunBulk || bulkBusy)
        Button {
            stageBulk(.archive)
        } label: {
            Label("Archive…", systemImage: "archivebox")
        }
        .disabled(!canRunBulk || bulkBusy)
        Button(role: .destructive) {
            stageBulk(.delete)
        } label: {
            Label("Delete…", systemImage: "trash")
        }
        .disabled(!canRunBulk || bulkBusy)
    }

    private var selectedCountLabel: String {
        KanbanSelectionChromePolicy.selectedCountLabel(count: selectedTaskIDs.count)
    }

    private var canRunBulk: Bool {
        isSelectionOwned && !selectedTaskIDs.isEmpty && !bulkBusy
    }

    private var bulkArchiveTitle: String {
        let count = pendingBulkOperation?.ids.count ?? selectedTaskIDs.count
        return AppLocalization.string("Archive \(count) Tasks?", table: .tasks)
    }

    private func bulkArchiveActionTitle(count: Int) -> String {
        AppLocalization.string("Archive \(count)", table: .tasks)
    }

    private var bulkDeleteTitle: String {
        let count = pendingBulkDelete?.taskIDs.count ?? selectedTaskIDs.count
        return AppLocalization.string("Delete \(count) Tasks?", table: .tasks)
    }

    private func bulkDeleteActionTitle(count: Int) -> String {
        AppLocalization.string("Delete \(count)", table: .tasks)
    }

    // MARK: - V3C bulk sheets

    private var bulkMoveSheet: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    ForEach(KanbanBulkDestinationPolicy.moveDestinations(), id: \.id) { presentation in
                        Button {
                            commitBulkFromStage { staged in
                                PendingBulkOperation(ids: staged.ids, context: staged.context, action: .move(presentation.rawValue))
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: presentation.systemImage)
                                    .foregroundStyle(presentation.tint)
                                Text(presentation.displayName)
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(moveSheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { commitBulkFromStage(nil) }
                }
            }
        }
        .foldAwareDetents([.medium])
    }

    private var moveSheetTitle: String {
        let count = bulkStagedSelection?.ids.count ?? 0
        return AppLocalization.string("Move \(count) Tasks", table: .tasks)
    }

    private var bulkAssignSheet: some View {
        NavigationStack {
            SettingsDetailContainer {
                ConduitSettingsSection(title: AppLocalization.string("Profiles"), symbol: "person.2", tint: .conduitAccent) {
                    if store.profiles.isEmpty {
                        Text("No profiles on this server yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.profiles) { profile in
                        Button {
                            commitBulkFromStage { staged in
                                PendingBulkOperation(ids: staged.ids, context: staged.context, action: .assign(profile.name))
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Text(profile.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                SettingsCard {
                    Button("Unassign") {
                        commitBulkFromStage { staged in
                            PendingBulkOperation(ids: staged.ids, context: staged.context, action: .assign(nil))
                        }
                    }
                    .buttonStyle(.settings)
                }
            }
            .navigationTitle(assignSheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { commitBulkFromStage(nil) }
                }
            }
        }
        .foldAwareDetents([.medium])
    }

    private var assignSheetTitle: String {
        let count = bulkStagedSelection?.ids.count ?? 0
        return AppLocalization.string("Assign \(count) Tasks", table: .tasks)
    }

    private var prioritySheetTitle: String {
        let count = bulkStagedSelection?.ids.count ?? 0
        return count == 1 ? AppLocalization.string("Set Priority", table: .tasks) : AppLocalization.string("Set Priority (\(count) tasks)", table: .tasks)
    }

    private var bulkPrioritySheet: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    HStack(spacing: 12) {
                        Button {
                            // Clamped at Int bounds: the numeric field can
                            // hold Int.max/Int.min pasted values; an
                            // unclamped +/- would trap on overflow.
                            if bulkPriorityValue > Int.min { bulkPriorityValue -= 1 }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .disabled(bulkStagedSelection == nil || bulkPriorityValue == Int.min)
                        .accessibilityLabel("Decrease priority")
                        TextField("Priority", value: $bulkPriorityValue, format: .number)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.center)
                            .scaledFont(.title3.bold())
                            .monospacedDigit()
                            .accessibilityLabel("Priority value")
                        Button {
                            if bulkPriorityValue < Int.max { bulkPriorityValue += 1 }
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        .buttonStyle(.plain)
                        .disabled(bulkStagedSelection == nil || bulkPriorityValue == Int.max)
                        .accessibilityLabel("Increase priority")
                    }
                    .padding(.vertical, 4)
                    // Audited contract: upstream applies the verbatim
                    // integer (direct SQL) - NO bounds exist; this control
                    // validates only that the value parses as Int.
                    Text("Any integer is valid; Hermes stores it verbatim (no bounds upstream).")
                        .settingsCaption()
                }
            }
            .navigationTitle(prioritySheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { commitBulkFromStage(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply to \(bulkStagedSelection?.ids.count ?? 0)") {
                        // Freeze the numeric value synchronously at Apply; the
                        // operation composes from the FROZEN stage ONLY (never
                        // a stale stage from an earlier flow), and the value
                        // never persists across batches.
                        let value = bulkPriorityValue
                        bulkPriorityValue = 0
                        commitBulkFromStage { staged in
                            KanbanBulkStagePolicy.priorityOperation(
                                staged: staged,
                                value: value,
                                currentStamp: store.loadedContextStamp,
                                isSnapshotActionable: store.isSelectedSnapshotLoaded
                            )
                        }
                    }
                    .disabled(bulkStagedSelection == nil)
                }
            }
        }
        .foldAwareDetents([.medium])
    }

    private var bulkFailuresSheet: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let outcome = lastBulkOutcome {
                    SettingsCard {
                        ForEach(KanbanBulkResultPolicy.failures(from: outcome), id: \.id) { failure in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Task \(failure.id)")
                                    .scaledFont(.subheadline.weight(.semibold))
                                Text(failure.reason)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Failed Tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showBulkFailures = false }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
    }

    /// Consume the frozen staged selection: build the operation if requested
    /// (and it is still owned), run it, and close the sheet. Sheets are
    /// always dismissed through this path - Cancel is a real control.
    private func commitBulkFromStage(_ build: ((BulkStagedSelection) -> PendingBulkOperation?)?) {
        guard let staged = bulkStagedSelection else { return }
        bulkStagedSelection = nil
        showBulkMove = false
        showBulkAssign = false
        showBulkPriority = false
        guard let build, let operation = build(staged) else { return }
        guard operation.context == store.loadedContextStamp, store.isSelectedSnapshotLoaded else { return }
        runBulk(operation)
    }

    // MARK: - V3C staging + execution

    /// Freeze the selected IDs + context SYNCHRONOUSLY at the tap. The frozen
    /// (ids, context) tuple rides through every sheet/menu/confirmation; the
    /// async body operates only on the immutable PendingBulkOperation.
    @State private var bulkStagedSelection: BulkStagedSelection?

    private func stageBulk(_ action: KanbanBulkAction) {
        guard canRunBulk, let context = selectionContext, let stamp = store.loadedContextStamp, context == stamp else { return }
        // A new operation begins: drop any previous result notice/failure
        // presentation so stale feedback never lingers next to a new flow.
        bulkNoticeState.clear()
        lastBulkOutcome = nil
        showBulkFailures = false
        let frozen = BulkStagedSelection(ids: sortedSelectedIDs, context: stamp)
        bulkStagedSelection = frozen
        switch action {
        case .delete:
            pendingBulkDelete = PendingBulkDelete(taskIDs: frozen.ids, context: frozen.context)
        case .archive:
            pendingBulkOperation = PendingBulkOperation(ids: frozen.ids, context: frozen.context, action: .archive)
        case .move:
            showBulkMove = true
        case .assign:
            showBulkAssign = true
        case .priority:
            showBulkPriority = true
        }
    }

    private func runBulk(_ operation: PendingBulkOperation) {
        let token = bulkLiveness.begin()
        bulkBusy = true
        // A new operation begins: clear any previous result notice - a
        // top-level transport failure must never sit next to a stale
        // "2 updated, 1 failed" banner.
        bulkNoticeState.clear()
        lastBulkOutcome = nil
        showBulkFailures = false
        // Snapshot the operation AND the Show-Archived state synchronously;
        // the async body can never re-read the live selection, context, or
        // visibility preference.
        let archived = includeArchived
        Task {
            await performBulk(operation, token: token, includeArchived: archived)
        }
    }

    private func performBulk(_ operation: PendingBulkOperation, token: Int, includeArchived: Bool) async {
        defer {
            if bulkLiveness.owns(token) { bulkBusy = false }
        }
        let ids = operation.ids
        let context = operation.context
        let outcome: KanbanBulkOperationOutcome
        do {
            switch operation.action {
            case .move(let status):
                outcome = try await store.bulkUpdateTasks(
                    ids: ids,
                    patch: KanbanBulkTaskRequest(ids: ids, status: status),
                    expectedContext: context,
                    includeArchived: includeArchived
                )
            case .assign(let profile):
                outcome = try await store.bulkUpdateTasks(
                    ids: ids,
                    patch: KanbanBulkTaskRequest(ids: ids, assignee: profile ?? "", reclaimFirst: true),
                    expectedContext: context,
                    includeArchived: includeArchived
                )
            case .priority(let value):
                outcome = try await store.bulkUpdateTasks(
                    ids: ids,
                    patch: KanbanBulkTaskRequest(ids: ids, priority: value),
                    expectedContext: context,
                    includeArchived: includeArchived
                )
            case .archive:
                outcome = try await store.bulkUpdateTasks(
                    ids: ids,
                    patch: KanbanBulkTaskRequest(ids: ids, archive: true),
                    expectedContext: context,
                    includeArchived: includeArchived
                )
            case .delete:
                outcome = try await store.bulkDeleteTasks(
                    ids: ids,
                    expectedContext: context,
                    includeArchived: includeArchived
                )
            }
        } catch {
            // Top-level failure: per-ID success cannot be proven - every
            // originally selected ID stays selected; the store has already
            // recorded the mutation error and superseding reload as needed.
            if bulkLiveness.owns(token) { bulkBusy = false }
            return
        }
        guard bulkLiveness.owns(token) else { return }
        guard store.isCurrentConfiguration(operation.context.configurationGeneration) else { return }
        // Partial-failure semantics (Desktop parity): successful IDs leave
        // the selection; failed IDs remain for retry.
        apply(outcome: outcome, to: Set(ids))
    }

    private func apply(outcome: KanbanBulkOperationOutcome, to original: Set<String>) {
        let summary = KanbanBulkResultPolicy.summary(outcome: outcome)
        let keep = KanbanBulkResultPolicy.selectionAfterApplying(outcome: outcome, originalSelection: original)
        let hasFailures = !outcome.failures.isEmpty
        if keep.isEmpty {
            // Full success: exit first, then publish the notice so
            // exitSelectionMode() cannot clear it in the same run (F2).
            exitSelectionMode()
        } else {
            selectedTaskIDs = keep
            lastBulkOutcome = outcome
            if hasFailures {
                showBulkFailures = true
            }
        }
        // Partial failure is AMBER feedback ("N updated, M failed"); full
        // success is green. Token-guarded auto-hide (Nudge pattern).
        var token = 0
        withAnimation(.easeOut(duration: 0.25)) {
            token = bulkNoticeState.show(summary, kind: hasFailures ? .warning : .success)
        }
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            bulkNoticeState.hideIfCurrent(token)
        }
    }

    private func confirmBulkDelete(_ staged: PendingBulkDelete) {
        pendingBulkDelete = nil
        bulkStagedSelection = nil
        runBulk(PendingBulkOperation(ids: staged.taskIDs, context: staged.context, action: .delete))
    }

    private func cancelBulkDelete() {
        pendingBulkDelete = nil
        bulkStagedSelection = nil
    }

    private func laneChip(_ column: KanbanColumn) -> some View {
        let presentation = KanbanStatusPresentation.forStatus(column.name)
        let isSelected = resolvedLaneName(columns: visibleColumns) == column.name
        return Button {
            selectedLane = column.name
        } label: {
            HStack(spacing: 6) {
                Image(systemName: presentation.systemImage)
                    .scaledFont(.caption2)
                Text(presentation.displayName)
                    .scaledFont(.caption.weight(isSelected ? .bold : .semibold))
                Text(String(column.tasks.count))
                    .scaledFont(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if presentation.isBackendControlled {
                    Image(systemName: "lock.fill")
                        .scaledFont(.caption2)
                        .imageScale(.small)
                        .foregroundStyle(.conduitTertiary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6).frame(minHeight: 30)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? .primary : .secondary)
        .conduitGlassControl(cornerRadius: 15, tint: isSelected ? presentation.tint.opacity(0.16) : .clear)
        .accessibilityLabel(presentation.displayName + ", " + AppLocalization.string("\(column.tasks.count) tasks", table: .tasks))
        .disabled(bulkBusy)
    }

    /// THE canonical visible-lane answer. Every consumer — the chip
    /// highlight, the card list, and the New Task button's initial status —
    /// must ask KanbanLanePolicy instead of reading raw `selectedLane`, which
    /// stays nil until the user explicitly taps a chip even though a lane IS
    /// resolved for display (first unlocked lane).
    private func resolvedLaneName(columns: [KanbanColumn]) -> String? {
        KanbanLanePolicy.effectiveSelectedLane(selected: selectedLane, columns: columns)
    }

    private func resolvedLaneColumn(in columns: [KanbanColumn]) -> KanbanColumn? {
        guard let name = resolvedLaneName(columns: columns) else { return nil }
        return columns.first(where: { $0.name == name })
    }

    @ViewBuilder
    private var header: some View {
        // Issue #98: selection mode REPLACES the ordinary interactive board
        // chrome instead of coexisting inside one row. The old layout kept
        // picker / overflow / refresh / add controls alongside "Cancel" +
        // "N tasks selected", which on iPhone widths wrapped into unreadable
        // character fragments.
        switch KanbanSelectionChromePolicy.headerVariant(isSelectionActive: isSelectionActive) {
        case .compactSelection:
            KanbanSelectionHeaderBar(
                selectedCount: selectedTaskIDs.count,
                bulkBusy: bulkBusy,
                onCancel: { exitSelectionMode() }
            )
        case .standardBoardControls:
            standardBoardHeader
        }

        if !isSelectionActive {
            searchAndFilterBar
                .padding(.trailing, bookTrailingInset)
        }
    }

    /// A board's name in the picker, with how many of its tasks are blocked.
    private func boardTitle(_ board: KanbanBoardMetadata) -> String {
        let name = board.name ?? board.slug
        guard board.blockedCount > 0 else { return name }
        let blocked = AppLocalization.string("\(board.blockedCount) blocked")
        return "\(name) · \(blocked)"
    }

    private var anotherBoardIsBlocked: Bool {
        store.boards.contains { $0.blockedCount > 0 && $0.slug != store.resolvedSelectedBoardSlug }
    }

    /// The ordinary interactive header (normal mode). Visually unchanged by
    /// the issue #98 fix.
    private var standardBoardHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Kanban")
                    .scaledFont(.title3.weight(.bold))
                Text(store.selectedBoardMetadata?.name ?? store.selectedBoardMetadata?.slug ?? AppLocalization.string("Board", table: .tasks))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Menu {
                Button {
                    Task { await store.selectBoard(slug: "", includeArchived: includeArchived) }
                } label: {
                    Label(AppLocalization.string("Server current (\(store.currentServerBoardSlug))", table: .tasks), systemImage: "server.rack")
                }
                ForEach(store.boards) { metadata in
                    Button {
                        Task { await store.selectBoard(slug: metadata.slug, includeArchived: includeArchived) }
                    } label: {
                        HStack {
                            Text(boardTitle(metadata))
                            if metadata.slug == store.selectedBoardMetadata?.slug && !store.selectedBoardSlug.isEmpty {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "square.grid.2x2")
                    .frame(width: 36, height: 36)
                    // The Tasks tab's dot counts every board: this says
                    // the blocked task is on another one.
                    .overlay(alignment: .topTrailing) {
                        if anotherBoardIsBlocked { NeedsYouDot().accessibilityHidden(true) }
                    }
            }
            .conduitGlassControl(cornerRadius: 14)
            .accessibilityLabel("Choose Kanban board")
            .accessibilityValue(anotherBoardIsBlocked ? AppLocalization.string("Needs you") : "")
            .disabled(isSelectionActive || bulkBusy)

            // V3A board-level administration stays behind ONE extra menu so
            // the main header is not overcrowded (task spec: "Kanban / Board
            // Name [ … ]").
            Menu {
                Button {
                    showBoardSettings = true
                } label: {
                    Label("Board Settings…", systemImage: "slider.vertical.3")
                }
                .disabled(loadedBoardMetadata == nil || store.isMutating || !store.isSelectedSnapshotLoaded)

                Button {
                    showNewBoard = true
                } label: {
                    Label("New Board…", systemImage: "square.badge.plus")
                }
                .disabled(store.isMutating || !store.isSelectedSnapshotLoaded)

                Button {
                    stageBoardArchive()
                } label: {
                    Label("Archive Board…", systemImage: "archivebox")
                }
                .disabled(!canArchiveSelectedBoard)

                Divider()

                Button {
                    showOrchestrationSettings = true
                } label: {
                    Label("Orchestration Settings…", systemImage: "slider.horizontal.3")
                }
                .disabled(store.orchestration == nil && store.isLoading)

                Button {
                    showProfileRouting = true
                } label: {
                    Label("Profiles…", systemImage: "person.3")
                }

                Divider()

                Button {
                    // V3A final pass: capture the board/server stamp
                    // SYNCHRONOUSLY at the tap; a nudge staged for A can
                    // never fire against B.
                    nudgeTapped()
                } label: {
                    Label("Nudge Dispatcher", systemImage: "arrow.forward.circle")
                }
                .disabled(store.isMutating || !store.isSelectedSnapshotLoaded)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 36, height: 36)
            }
            .conduitGlassControl(cornerRadius: 14)
            .accessibilityLabel("Kanban board actions")
            .disabled(bulkBusy || isSelectionActive)

            // V3C: multi-select entry - a primary board action, reachable in
            // one tap (never hidden inside two drop-down menus). Rendered by
            // the STANDARD header only; while selection is active the whole
            // row is replaced by the compact selection header (issue #98).
            Button {
                enterSelectionMode()
            } label: {
                Image(systemName: "checkmark.circle")
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .conduitGlassControl(cornerRadius: 14)
            .accessibilityLabel("Select tasks")
            .accessibilityHint("Enter selection mode to run bulk operations")
            .disabled(store.isMutating || !store.isSelectedSnapshotLoaded || loadedBoardMetadata == nil || bulkBusy)

            Button {
                Task { await store.refresh(includeArchived: includeArchived) }
            } label: {
                Image(systemName: store.isLoading ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                    .frame(width: 36, height: 36)
            }
            .conduitGlassControl(cornerRadius: 14)
            .disabled(store.isLoading || store.isMutating)
            .accessibilityLabel("Refresh Kanban board")

            Button {
                // The global + creates relative to the lane the UI actually
                // considers visible, NOT the raw chip selection — selectedLane
                // stays nil until a chip is tapped, and falling back to Todo
                // then would ignore the resolved visible lane. On the V2
                // columns board that lane is the column it is scrolled to
                // (KanbanLanePolicy.newTaskLane). Locked lanes collapse to
                // the default unlocked landing status.
                // Half open as a book, the lane on the page in view that
                // takes a new task (the tapped one, else the page's first
                // that does), so the task lands where the user is looking.
                // The column board draws only the lanes it shows (empty
                // ones fold into the jump bar), so its pages are those.
                let lanes = KanbanCalmBoardPolicy.newTaskLanes(
                    visibleColumns, columnsLayout: columnsLayout, opened: openedLanes
                )
                let names = lanes.map(\.name)
                let shownLane = foldLayout?.newTaskLane(
                    tapped: tappedColumn, scrolled: scrolledColumn, in: names
                ) ?? scrolledColumn
                let lane = KanbanLanePolicy.newTaskLane(
                    columnsLayout: columnsLayout,
                    scrolledColumn: shownLane,
                    selected: selectedLane,
                    columns: lanes
                )
                newTaskStatus = KanbanLanePolicy.newTaskInitialStatus(effectiveLane: lane)
                newTaskContext = store.loadedContextStamp
                showNewTask = true
            } label: {
                Image(systemName: "plus")
                    .frame(width: 36, height: 36)
            }
            .conduitGlassControl(cornerRadius: 14, tint: .conduitAccent.opacity(0.12))
            .disabled(store.board == nil || store.isMutating || !store.isSelectedSnapshotLoaded || isSelectionActive)
            .accessibilityLabel("New Kanban task")
        }
    }

    /// V3B search + filters row. Hidden while selection mode is active:
    /// selection chrome owns the top area (issue #98), and search/filters
    /// are inert for multi-select anyway.
    /// While typing, Cancel beside it clears the search and puts the
    /// keyboard away; Search on the keyboard or a scroll keeps the search.
    private var searchAndFilterBar: some View {
        HStack(spacing: 10) {
            searchAndFilterCapsule
            if searchFocused {
                Button(AppLocalization.string("Cancel")) {
                    searchText = ""
                    searchFocused = false
                }
                .scaledFont(.subheadline.weight(.medium))
                .foregroundStyle(Color.conduitAccent)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: searchFocused)
    }

    private var searchAndFilterCapsule: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search tasks", text: $searchText)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.conduitTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear search"))
            }
            // V3B: assignee/tenant/Show Archived/grouping live behind ONE
            // compact filter button instead of crowding the header.
            Button {
                showFilters = true
            } label: {
                Image(systemName: filtersActive
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
                    .foregroundStyle(filtersActive ? Color.conduitAccent : Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(.vertical, -6)
                    .padding(.trailing, -6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(filtersActive ? AppLocalization.string("Filters active — open filters", table: .tasks) : AppLocalization.string("Open filters", table: .tasks))
            .accessibilityHint("Shows assignee, tenant, archived, and running grouping options")
            .disabled(!store.isSelectedSnapshotLoaded)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6).frame(minHeight: 40)
        .conduitGlassControl(cornerRadius: 15)
    }

    /// Active-filter indication for the filter button (sheet-driven filters:
    /// archived toggle, grouping preference, assignee, tenant).
    private var filtersActive: Bool {
        includeArchived
            || groupRunningByProfile
            || !(assigneeFilter ?? "").isEmpty
            || !(tenantFilter ?? "").isEmpty
    }

    /// A group's heading inside a lane: Blocked's reasons, Done's window.
    private func laneGroupHeader(_ title: String, count: Int?) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let count {
                Text(String(count))
                    .scaledFont(.caption2.monospacedDigit())
                    .foregroundStyle(.conduitTertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel(count.map { count in title + ", " + AppLocalization.string("\(count) tasks", table: .tasks) } ?? title)
    }

    /// Group header for the grouped Running lane (accessibility-labeled).
    private func runningGroupHeader(_ group: KanbanRunningGroupPolicy.Group) -> some View {
        HStack(spacing: 6) {
            Text(group.displayName)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(String(group.tasks.count))
                .scaledFont(.caption2.monospacedDigit())
                .foregroundStyle(.conduitTertiary)
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(group.displayName + ", " + AppLocalization.string("\(group.tasks.count) tasks", table: .tasks))
    }

    private func move(_ task: KanbanTask, to status: String) async {
        guard task.status != status else { return }
        // The store owns mutation-error presentation for the CURRENT
        // generation; a completion that lost ownership after a server/board
        // switch is deliberately inert, so there is no second error channel
        // here that could resurface a stale failure.
        _ = try? await store.updateTask(id: task.id, patch: KanbanTaskPatch(status: status), includeArchived: includeArchived)
    }

    /// Upstream archive semantics: a plain PATCH status='archived'
    /// (kanban_db.archive_task). NOT destructive, so no confirmation.
    private func archive(_ task: KanbanTask) async {
        guard task.status != "archived" else { return }
        _ = try? await store.updateTask(id: task.id, patch: KanbanTaskPatch(status: "archived"), includeArchived: includeArchived)
    }


    /// A card's Delete… entry STAGES the shared board-level confirmation; it
    /// never issues the destructive mutation directly. The task is captured
    /// BY VALUE together with the loaded board/server context stamp, so the
    /// confirmation can later prove it still owns the store's current
    /// context before deleting.
    private func stageCardDelete(_ task: KanbanTask) {
        // Stage-time gate mirrors the confirm-time gate: only an actionable
        // loaded context may stage a destructive confirmation at all.
        guard let stamp = store.loadedContextStamp, store.isSelectedSnapshotLoaded else { return }
        if case .confirm(let staged) = KanbanCardDeletePolicy.cardRequestedDelete(for: task, stamp: stamp) {
            pendingDelete = staged
        }
    }

    /// Only an explicit confirmation that still owns the staging context
    /// resolves to a permanent DELETE. FAIL-CLOSED: if the board or server
    /// context has changed (different slug, new configuration generation, or
    /// an in-flight board navigation), the stale confirmation is discarded
    /// without any request — even if the new board happens to contain a task
    /// with the same id. The check below is EARLY UX REJECTION only: the
    /// spawned delete passes the staged stamp to the store's context-bound
    /// deleteTask, which re-validates ownership and captures its mutation
    /// context ATOMICALLY — the hard boundary that closes the check-to-
    /// Task-scheduling TOCTOU window.
    private func confirmCardDelete(_ staged: PendingCardDelete) {
        pendingDelete = nil
        guard case .perform(let task) = KanbanCardDeletePolicy.confirmed(
            staged: staged,
            currentStamp: store.loadedContextStamp,
            isSnapshotActionable: store.isSelectedSnapshotLoaded
        ) else { return }
        Task {
            try? await store.deleteTask(
                id: task.id,
                expectedContext: staged.stamp,
                includeArchived: includeArchived
            )
        }
    }
}

private struct KanbanCardView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let task: KanbanTask
    /// Whether Hermes has ANY configured default assignee fallback. When not,
    /// an unassigned ready card would silently never run — worth surfacing.
    var hasDispatcherFallback: Bool = true
    /// V3C: while multi-select is active or a bulk op is running, the card's
    /// own Move/Archive/Delete controls are HIDDEN (ellipsis menu) or
    /// disabled (context menu) instead of looking enabled-but-inert.
    var isMenusDisabled: Bool = false
    let onOpen: () -> Void
    let onMove: (String) -> Void
    let onArchive: () -> Void
    let onDelete: () -> Void

    private var presentation: KanbanStatusPresentation {
        KanbanStatusPresentation.forStatus(task.status)
    }

    private var statusOptions: [KanbanStatusPresentation] {
        KanbanStatusPresentation.manuallySelectableStatuses.filter { $0.rawValue != task.status }
    }

    private var liveness: KanbanCardLiveness.State? {
        KanbanCardLiveness.state(for: task)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                Circle()
                    .fill(presentation.tint)
                    .frame(width: 7, height: 7)
                    .padding(.top, 5)
                Text(task.title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(3)
                Spacer(minLength: 2)
                if !isMenusDisabled {
                Menu {
                    Section("Move to") {
                        ForEach(statusOptions) { status in
                            Button {
                                onMove(status.rawValue)
                            } label: {
                                Label(status.displayName, systemImage: status.systemImage)
                            }
                        }
                        // The CURRENT lane stays visible but inert, matching
                        // desktop StatusMenu (name === status || !locked): an
                        // on toggle draws the menu's own checkmark in its row
                        // (an HStack split into a row per child).
                        Toggle(isOn: .constant(true)) {
                            Label(presentation.displayName, systemImage: presentation.systemImage)
                        }
                        .disabled(true)
                        .accessibilityLabel(Text(presentation.displayName))
                        .accessibilityHint(AppLocalization.string("Current lane", table: .tasks))
                    }
                    Section {
                        Button {
                            copy(text: task.id, notice: AppLocalization.string("Task ID copied", table: .tasks))
                        } label: {
                            Label("Copy Task ID", systemImage: "doc.on.doc")
                        }
                        Button {
                            copy(text: task.title, notice: AppLocalization.string("Title copied", table: .tasks))
                        } label: {
                            Label("Copy Task Title", systemImage: "doc.on.doc.fill")
                        }
                    }
                    Section {
                        // First-class archive: plain PATCH semantics upstream,
                        // so no destructive confirmation language.
                        if task.status != "archived" {
                            Button(action: onArchive) {
                                Label("Archive", systemImage: "archivebox")
                            }
                        }
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete…", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .scaledFont(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .padding(.top, -10)
                        .padding(.trailing, -10)
                        .padding(.bottom, -4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Task actions")
                } // if !isMenusDisabled
            }

            if let summary = task.latestSummary, !summary.isEmpty {
                Text(summary)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            } else if let body = task.body, !body.isEmpty {
                Text(body)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            operationalFooter
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(presentation.tint.opacity(0.18), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: onOpen)
        // VoiceOver: expose the whole card as one tappable "Open task" button
        // while keeping every menu action (Move, Copy, Archive, Delete)
        // reachable through custom actions since `.combine` merges the menu.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens task details")
        .accessibilityActions {
            Button(AppLocalization.string("Open task", table: .tasks), action: onOpen)
            if !isMenusDisabled {
                ForEach(statusOptions) { status in
                    Button("Move to \(status.displayName)") { onMove(status.rawValue) }
                }
            }
            Button(AppLocalization.string("Copy task ID", table: .tasks)) {
                copy(text: task.id, notice: AppLocalization.string("Task ID copied", table: .tasks))
            }
            Button(AppLocalization.string("Copy task title", table: .tasks)) {
                copy(text: task.title, notice: AppLocalization.string("Title copied", table: .tasks))
            }
            if !isMenusDisabled {
                if task.status != "archived" {
                    Button("Archive", action: onArchive)
                }
                Button("Delete…", role: .destructive, action: onDelete)
            }
        }
        .contextMenu {
            Button { onOpen() } label: { Label("Open", systemImage: "arrow.up.right.square") }
            ForEach(statusOptions) { status in
                Button { onMove(status.rawValue) } label: {
                    Label("Move to \(status.displayName)", systemImage: status.systemImage)
                }
                .disabled(isMenusDisabled)
            }
            Button { copy(text: task.id, notice: AppLocalization.string("Task ID copied", table: .tasks)) } label: {
                Label("Copy Task ID", systemImage: "doc.on.doc")
            }
            Button { copy(text: task.title, notice: AppLocalization.string("Title copied", table: .tasks)) } label: {
                Label("Copy Task Title", systemImage: "doc.on.doc.fill")
            }
            if task.status != "archived" {
                Divider()
                Button(action: onArchive) { Label("Archive", systemImage: "archivebox") }
                    .disabled(isMenusDisabled)
            }
            Button(role: .destructive, action: onDelete) { Label("Delete…", systemImage: "trash") }
                .disabled(isMenusDisabled)
        }
    }

    /// Selective operational indicators (V2 §20): short ID, child progress,
    /// link counts, diagnostics warnings, run clock / stale heartbeat, and
    /// the genuine silent-failure warning — nothing decorative.
    @ViewBuilder
    private var operationalFooter: some View {
        HStack(spacing: 8) {
            if liveness == .stale {
                Label("no heartbeat", systemImage: "heartbeat.slash")
                    .foregroundStyle(.orange)
            } else if task.status == "running", let elapsed = KanbanCardLiveness.elapsedText(startedAt: task.startedAt) {
                Label(elapsed, systemImage: "timer")
                    .foregroundStyle(KanbanStatusPresentation.forStatus("running").tint)
            }
            if task.status == "ready", (task.assignee ?? "").isEmpty, !hasDispatcherFallback {
                Label("won't run", systemImage: "bolt.slash")
                    .foregroundStyle(.orange)
            }
            if let progress = task.progress, progress.total > 0 {
                Label("\(String(progress.done))/\(String(progress.total))", systemImage: "checklist")
            }
            if let comments = task.commentCount, comments > 0 {
                Label(String(comments), systemImage: "bubble.left")
            }
            let links = (task.linkCounts?.parents ?? 0) + (task.linkCounts?.children ?? 0)
            if links > 0 {
                Label(String(links), systemImage: "arrow.triangle.branch")
            }
            if let priority = task.priority, priority > 0 {
                Label(String(priority), systemImage: "flag.fill")
            }
            Spacer(minLength: 0)
            if let warnings = task.warnings, warnings.count > 0 {
                Label(String(warnings.count), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            Text(KanbanShortID.of(task.id))
                .scaledFont(.caption2.monospaced())
        }
        .scaledFont(.caption2)
        .foregroundStyle(.conduitTertiary)
    }

    private func copy(text: String, notice: String) {
        KanbanClipboard.copy(text, announcement: notice)
    }
}

// The minimal New Task editor was superseded by KanbanTaskComposerView
// (Conduit/Views/Kanban/KanbanTaskComposerView.swift) in Kanban V2.

/// One page of the Tasks board half open as a book, known by its first
/// lane (KanbanFoldBoardLayout.pages).
struct KanbanBookPage: Identifiable {
    let id: String
    let leading: ArraySlice<KanbanColumn>
    let trailing: ArraySlice<KanbanColumn>

    init(_ page: (leading: ArraySlice<KanbanColumn>, trailing: ArraySlice<KanbanColumn>)) {
        id = page.leading.first?.name ?? ""
        leading = page.leading
        trailing = page.trailing
    }
}
