//
//  V2BesideChatPane.swift
//  Conduit
//
//  The chat kept beside the one on screen in a wide window (all-live stage
//  2, AppState+BesideChat.swift): its newest rows, and its reply as it
//  streams. The pane only shows. Swap opens its chat in the chat's own
//  column, where it can be written to, and keeps the other here.
//
//  On an iPad and a Mac the pane's chat can move to a window of its own
//  (V2ChatWindow, AppState+ChatWindows.swift), drawn by this same view.
//  Both take a plain message under the rows (AppState+KeptChatSend.swift).
//
//  Studio's Room draws a bot's film chat with it too, in the Room itself
//  (AppState+StudioRoomChat.swift).
//

import SwiftUI
import Combine

struct V2BesideChatPane: View {
    @EnvironmentObject private var appState: AppState
    let chat: BackgroundChat
    /// What its window opened as, where this draws a chat window and not
    /// the pane.
    var windowKey: String?
    /// A workstream in its Bot Chat's Work panel (AppState+WorkBeside.swift):
    /// Back to the list and Open Chat in place of the pane's buttons.
    var inWorkPanel = false
    /// A bot's film chat in Studio's Room (AppState+StudioRoomChat.swift):
    /// Open Chat in place of the pane's buttons.
    var inStudioRoom = false
    /// The Room's or the Work panel's chat drawn from its saved copy while
    /// Hermes sends it: its rows show and scroll, and nothing in it acts (no
    /// composer, no card taps) until the copy it follows takes over.
    var standsInWhileOpening = false

    var body: some View {
        // Read once per publish; the pane redraws when they change, not with
        // every AppState publish (issue 1722). Its rows follow their own
        // chat's notice.
        V2BesideChatPaneContent(
            chat: chat,
            windowKey: windowKey,
            inWorkPanel: inWorkPanel,
            inStudioRoom: inStudioRoom,
            standsInWhileOpening: standsInWhileOpening,
            inputs: V2BesideChatPaneInputs(appState: appState, chat: chat),
            appState: appState
        )
        .equatable()
        .chatTextSizeFromSettings()
    }

    /// Accessibility label spoken by VoiceOver for a beside-pane or chat-window
    /// header, including its dashboard name when shown from a peer dashboard.
    static func headerAccessibilityLabel(title: String, dashboardBadge: V2DashboardBadge?) -> String {
        guard let dashboardBadge else { return title }
        return "\(title), \(dashboardBadge.name)"
    }
}

/// What the pane or a chat window shows from AppState, read once per
/// publish.
struct V2BesideChatPaneInputs: Equatable {
    /// The rows a workstream's bot wrote, as its host proved them.
    let workRows: [Int: WorkstreamBrief.Receipt]
    /// Ignored by the chat's own equality, so read here.
    var title: String
    /// The backdrop's glow, the chat's profile's color. Drawn here rather
    /// than by `V2Backdrop`, which observes AppState itself.
    var glowTint: Color?
    var dashboardBadge: V2DashboardBadge?
    /// The chat's notice and media resolver, compared by instance.
    @IdentityEquatable var live: BesideChatLive.Chat
    @IdentityEquatable var gatewayResolver: GatewayMediaDataURLResolver
    var canMoveToWindow: Bool
    /// Whether the chat takes a message (`keptChatTakesMessages`): read by
    /// nothing in the pane, it redraws the pane and its composer when that
    /// changes (a connection lost or back); the composer reads the turn
    /// from the chat itself (`KeptComposerChat`).
    var takesMessages: Bool
    /// The profile's display settings, for While running's scope (the pane
    /// keeps this dashboard's settings, as its rows do).
    var displayPreferences: ProfileDisplayPreferences

    @MainActor
    init(appState: AppState, chat: BackgroundChat) {
        title = chat.title
        workRows = appState.keptChatCoordinatorRows(chat)
        glowTint = appState.readingKeptChatRuntime(chat) { appState.profileGlowTint(chat.profile) }
        if chat.dashboardID != appState.dashboardIDOnScreen,
           let badge = appState.combinedDashboardBadge(chat.dashboardID) {
            dashboardBadge = V2DashboardBadge(letter: badge.letter, colorIndex: badge.colorIndex, name: badge.name)
        }
        live = appState.besideChatLive.notice(for: chat)
        gatewayResolver = appState.keptChatMediaResolver(chat)
        canMoveToWindow = appState.canMoveBesideChatToWindow
        takesMessages = appState.keptChatTakesMessages(chat)
        displayPreferences = appState.displayPreferences
    }
}

/// The pane itself, behind `.equatable()`: AppState is held for its
/// actions only, never observed here.
private struct V2BesideChatPaneContent: View, Equatable {
    var chat: BackgroundChat
    var windowKey: String?
    var inWorkPanel: Bool
    var inStudioRoom: Bool
    var standsInWhileOpening: Bool
    var inputs: V2BesideChatPaneInputs
    @IdentityEquatable var appState: AppState

    var body: some View {
        ZStack {
            // V2Backdrop's, still: a pane or window never drifts.
            // The chat's own bot's background, as its glow is (desktop#1265's ruling).
            ConduitBackdrop(drifts: false, glowTint: inputs.glowTint,
                            backgroundOwner: ConduitBackgroundOwner(dashboard: chat.dashboardID, profile: chat.profile))
            VStack(spacing: 0) {
                V2BesideChatPaneHeader(
                    title: inputs.title,
                    dashboardBadge: inputs.dashboardBadge,
                    windowKey: windowKey,
                    inWorkPanel: inWorkPanel,
                    inStudioRoom: inStudioRoom,
                    canMoveToWindow: inputs.canMoveToWindow,
                    appState: appState
                )
                V2BesideChatRows(live: inputs.live, chat: chat, gatewayResolver: inputs.gatewayResolver,
                                 workRows: inputs.workRows, takesTaps: !standsInWhileOpening,
                                 displayPreferences: inputs.displayPreferences)
                if !standsInWhileOpening {
                    // Its draft is this chat's: Swap empties the box, including
                    // when another dashboard or profile owns the same session ids.
                    // Its own queue on the Webapp's listener, acted on here.
                    AuthorityQueueDock(store: chat.state.authorityQueue, appState: appState, openChatID: nil, keptChat: chat)
                    // Its Predictive asks follow the chat here, out of the composer,
                    // which a new session id rebuilds: a rebuild must not drop a
                    // paused draft's ask. The strip itself is in the composer.
                    KeptChatPredictiveWatcher(chat: chat, appState: appState)
                }
                if standsInWhileOpening {
                    // No composer for a saved copy: one would load and move
                    // the chat's draft. It comes with the copy it follows.
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(verbatim: AppLocalization.string("Opening…"))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .accessibilityElement(children: .combine)
                } else {
                    // The chat's own composer, writing to this chat (stage 3).
                    ComposerBar(appState: appState, chat: KeptComposerChat(chat, appState: appState))
                        .id(KeptChatComposerIdentity(dashboardID: chat.dashboardID, profile: chat.profile, sessionIDs: chat.sessionIDs))
                }
            }
            // Its mic's lock and Pause, above its composer.
            .voiceMessageLockAccessoryHost(recorder: VoiceMessageRecorder.shared)
        }
    }
}

/// A kept chat's Predictive asks (stage 4c): it follows the chat's last row,
/// its turn and the scene, so a reply that settles is asked about, and
/// redraws on its own rather than the whole pane (#3180). It draws nothing:
/// the strip is ComposerBar's predictiveStrip, inside the composer.
struct KeptChatPredictiveWatcher: View {
    let chat: BackgroundChat
    let appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .frame(height: 0)
            .accessibilityHidden(true)
            .onAppear { appState.updateKeptChatPredictive(chat) }
            .onDisappear { appState.keptChatPredictiveLeft(chat) }
            .onChange(of: chat.state.messages.last?.id) { _, _ in appState.updateKeptChatPredictive(chat) }
            .onChange(of: scenePhase) { _, _ in appState.updateKeptChatPredictive(chat) }
            .onReceive(chat.state.turnStateValues) { _ in appState.updateKeptChatPredictive(chat) }
    }
}

/// Identifies the chat a kept-chat composer is currently bound to so SwiftUI
/// rebuilds draft/picker state when its dashboard, profile, or session IDs change.
struct KeptChatComposerIdentity: Hashable {
    let dashboardID: UUID
    let profile: String
    let sessionIDs: Set<String>
}

/// The pane's title and buttons, or a chat window's.
private struct V2BesideChatPaneHeader: View {
    let title: String
    let dashboardBadge: V2DashboardBadge?
    let windowKey: String?
    let inWorkPanel: Bool
    let inStudioRoom: Bool
    let canMoveToWindow: Bool
    /// Held for the buttons, not observed.
    let appState: AppState
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        header
    }

    private var header: some View {
        HStack(spacing: 6) {
            if inWorkPanel {
                Button {
                    Haptics.light()
                    appState.closeWorkBeside()
                } label: {
                    Image(systemName: "chevron.backward")
                        .scaledFont(.system(.body, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(AppLocalization.string("Back"))
                .accessibilityHint(AppLocalization.string("Goes back to the work list."))
                .accessibilityIdentifier("workBeside.back")
            }
            if let dashboardBadge {
                CombinedDashboardBadge.Mark(badge: dashboardBadge, size: 16)
                    .accessibilityHidden(true)
            }
            Text(verbatim: title)
                .scaledFont(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityLabel(
                    V2BesideChatPane.headerAccessibilityLabel(
                        title: title,
                        dashboardBadge: dashboardBadge
                    )
                )
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if inWorkPanel {
                Button {
                    Haptics.selection()
                    appState.openWorkBesideInMainColumn()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(AppLocalization.string("Open Chat"))
                .accessibilityHint(AppLocalization.string("Opens this workstream's chat in place of the Bot Chat, with its cards and the full composer.", table: .chat))
                .accessibilityIdentifier("workBeside.open")
            } else if inStudioRoom {
                Button {
                    Haptics.selection()
                    appState.openStudioRoomChatInChats()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(AppLocalization.string("Open Chat"))
                .accessibilityHint(AppLocalization.string("Opens this chat in your chats, with its cards and approvals.", table: .chat))
                .accessibilityIdentifier("studioRoom.open")
            } else if let windowKey {
                Button {
                    Haptics.selection()
                    if appState.openWindowChatInMainWindow(windowKey) {
                        // The main window was closed: open it to show the chat.
                        openWindow(id: "conduit-primary")
                    }
                } label: {
                    Image(systemName: "arrow.down.left.square")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(AppLocalization.string("Open in Main Window", table: .chat))
                .accessibilityHint(AppLocalization.string("Opens this chat to write in, and closes this window.", table: .chat))
            } else {
                paneButtons
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.conduitAccent)
        .padding(.leading, inWorkPanel ? 4 : 16)
        .padding(.trailing, 8)
        .frame(height: 52)
    }

    @ViewBuilder
    private var paneButtons: some View {
        if supportsMultipleWindows, canMoveToWindow {
            Button {
                Haptics.selection()
                if let key = appState.moveBesideChatToWindow() {
                    openWindow(id: V2ChatWindow.sceneID, value: key)
                }
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(AppLocalization.string("Open in New Window", table: .chat))
            .accessibilityHint(AppLocalization.string("Moves this chat to a window of its own, and closes the pane.", table: .chat))
        }
        Button {
            Haptics.selection()
            appState.swapBesideChat()
        } label: {
            Image(systemName: "arrow.left.arrow.right")
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(AppLocalization.string("Swap Chats", table: .chat))
        .accessibilityHint(AppLocalization.string("Opens this chat to write in, and keeps the other one here.", table: .chat))
        Button {
            Haptics.selection()
            appState.closeBesideChat()
        } label: {
            Image(systemName: "xmark")
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(AppLocalization.string("Close Chat Beside", table: .chat))
    }
}

/// A chat in a window of its own (AppState+ChatWindows.swift). The window
/// closes once its chat is followed no longer: opened in the main window,
/// deleted, a dashboard left, or any change of profile (a switch, one
/// Hermes no longer has, one a sign-in brings). One the system brings back
/// at a relaunch opens its chat again when it was kept, else closes too
/// (AppState+ChatWindowRestore.swift, issue 931).
struct V2ChatWindow: View {
    static let sceneID = "conduit-chat"

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase
    let key: String?
    /// Opening its chat again after a relaunch (issue 931): it waits for it
    /// rather than closing.
    @State private var reopening = false

    private var chat: BackgroundChat? { key.flatMap { appState.windowChat($0) } }

    var body: some View {
        Group {
            if let chat, let key {
                V2BesideChatPane(chat: chat, windowKey: key)
            } else {
                // Closing (`closeWithoutAChat`), or reopening its chat; this
                // view reads AppState already, so its backdrop doesn't
                // observe it again.
                ConduitBackdrop(drifts: false, glowTint: appState.profileGlowTint(appState.activeProfile))
                    .overlay {
                        if reopening { ProgressView() }
                    }
            }
        }
        .onAppear { reopenOrClose() }
        .onChange(of: appState.windowChatIDs) { _, _ in closeWithoutAChat() }
        .onChange(of: appState.windowChatOwners) { _, _ in closeWithoutAChat() }
        // On screen, it keeps the app's connection live while the main
        // window is behind it.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if let key, chat != nil { appState.noteScenePhase(phase, scene: "chat-window:\(key)") }
        }
        // Kept to reopen once it shows its chat (AppState+ChatWindowRestore.swift).
        .onChange(of: chat != nil, initial: true) { _, shows in
            guard let key, shows else { return }
            appState.noteChatWindowShown(key)
            // A window that reopened its chat counts from now, as its phase
            // may not change again.
            appState.noteScenePhase(scenePhase, scene: "chat-window:\(key)")
        }
        .onDisappear {
            if let key {
                // Before its phase goes: closed while the app is active,
                // it isn't kept to reopen.
                appState.noteChatWindowGone(key)
                // Closed while it waited for its chat: the reopen stops.
                // Its own phase tells the user's close from a quit (issue 3676).
                if reopening { appState.abandonChatWindowReopen(key, windowPhase: scenePhase) }
                // Gone to the background first, as the main window does, so
                // the last window closing still runs the background steps.
                // Only a window that counted: one restored at a relaunch with
                // no chat never did, and mustn't send the launch to the
                // background before the main window's first phase.
                if appState.windowScenePhases["chat-window:\(key)"] != nil {
                    appState.noteScenePhase(.background, scene: "chat-window:\(key)")
                }
                appState.noteScenePhase(nil, scene: "chat-window:\(key)")
                appState.closeChatWindow(key)
            }
        }
    }

    /// A window that came back at a relaunch with a kept chat opens it
    /// again (issue 931); any other window with no chat closes.
    private func reopenOrClose() {
        guard chat == nil else { return }
        guard let key, appState.canReopenChatWindow(key) else {
            dismissWindow()
            return
        }
        reopening = true
        Task { @MainActor in
            let opened = await appState.reopenChatWindow(key)
            reopening = false
            if !opened { dismissWindow() }
        }
    }

    private func closeWithoutAChat() {
        if chat == nil && !reopening { dismissWindow() }
    }
}

/// The pane's rows. They follow their own chat's notice (`BesideChatLive`),
/// so a reply streaming here redraws these and nothing else, not another
/// window's rows (issue 2625).
private struct V2BesideChatRows: View {
    @ObservedObject var live: BesideChatLive.Chat
    let chat: BackgroundChat
    let gatewayResolver: GatewayMediaDataURLResolver
    /// The rows a workstream's bot wrote, whose cards open here.
    let workRows: [Int: WorkstreamBrief.Receipt]
    /// False while a saved copy stands in for the chat: it scrolls, and its
    /// cards wait for the chat it follows.
    var takesTaps = true
    /// The profile's display settings, for While running's scope.
    var displayPreferences = ProfileDisplayPreferences()
    @Environment(\.v2Shell) private var shell

    /// The newest rows it draws: Swap shows the whole chat.
    private static let rowLimit = 60
    /// Where the settled rows' boards go, worked out again only when those
    /// rows change, not for each streamed event (issue 3266).
    @State private var placement = LineBoards.PlacementMemo()
    /// This chat's pictures, which a tapped one pages through.
    @State private var imageGallery = ImageGallerySource()

    var body: some View {
        // Behind another tab the pane stays mounted: it draws no rows
        // there, so a reply streaming into it costs nothing until the tab
        // shows again, with the rows as they then stand.
        if shell.isTabActive {
            rows
        } else {
            Color.clear
        }
    }

    private var rows: some View {
        let state = chat.state
        let isRunning = chat.isRunning
        // A board a reply's line places is drawn there, and its
        // conduit_show row left out, as in the chat opened (issue 3215).
        let settled = chat.newestSettledRows(Self.rowLimit)
        let boards = placement.placement(in: settled)
        let hidden = boards.hiddenRows
        let shown = hidden.isEmpty ? settled : settled.filter { !hidden.contains($0.id) }
        // While running's One step at a time keeps only the step Hermes is on
        // open: the newest step of the rows drawn, across thinking and tools.
        let active = BesideChatTurn.activeSteps(
            in: shown, isRunning: isRunning, preferences: displayPreferences,
            liveThinking: chat.liveThinkingRow != nil
        )
        imageGallery.update { [gatewayResolver, chat] in
            ChatImageGallery.items(in: state.messages, resolver: gatewayResolver, keptChat: chat)
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(shown) { row in
                    if active.thoughts.contains(row.id) {
                        // A thought its turn committed when a tool started: the
                        // turn still runs, so Open thinking's While running
                        // keeps it open, as the chat on screen does.
                        ThinkingCard(message: row, live: true)
                            .allowsHitTesting(false)
                    } else {
                        // Only a row with cards or files takes taps, and in it
                        // only those (MessageBubble reads chatRowsKeptChat).
                        MessageBubble(
                            message: row,
                            gatewayResolver: gatewayResolver,
                            opensToolByDefault: row.id == active.toolID ? true : nil
                        )
                            .equatable()
                            .allowsHitTesting(takesTaps && BesideChatCards.takesTaps(row, boards: boards, workRows: workRows))
                    }
                }
                if let thinking = chat.liveThinkingRow {
                    // Only while its turn streams reasoning: Open thinking's While running opens it.
                    ThinkingCard(message: thinking, live: true, streaming: true)
                        .allowsHitTesting(false)
                }
                if !state.streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    StreamingBubble(text: state.streamingBuffer, active: isRunning)
                        .allowsHitTesting(false)
                } else if isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.conduitAccent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel(AppLocalization.string("Working"))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            // Nothing here acts on its chat but its cards (Eric, 2026-12-23),
            // which act on it: Swap opens it for the rest. Its files open to
            // look at or play, which acts on no chat (Eric, 2026-12-24).
        }
        .defaultScrollAnchor(.bottom)
        .environment(\.imageGallery, imageGallery)
        .chatRowsBeside(profile: chat.profile, isBusy: isRunning, boards: boards, chat: chat)
        // As in the chat column, text draws until a touch needs its text
        // view. Without it a reply streaming here laid out and drew a whole
        // UITextView again for every few characters (issue 1722).
        .environment(\.selectableTextDrawsUntilTouched, true)
        // Its tool cards and running reply read files where its rows do.
        .environment(\.gatewayMediaFiles, gatewayResolver)
    }
}

/// The kept pane's cards and files, the only parts of its rows that take
/// taps (Eric, 2026-12-23 and 2026-12-24).
enum BesideChatCards {
    /// Whether `row` takes taps in the pane at all.
    static func takesTaps(_ row: ChatMessage, boards: LineBoards.Placement,
                          workRows: [Int: WorkstreamBrief.Receipt] = [:]) -> Bool {
        holdsFiles(row) || holdsCards(row, boards: boards, workRows: workRows)
    }

    /// Whether `row` may draw a picture or a file to open: one a reply
    /// attached (`MEDIA:`), or one sent with a message. A cheap look, not a
    /// parse, as it's asked on every redraw: the row's own views take taps
    /// only where one is drawn. Not a failed turn's row, which draws its
    /// error card, whose buttons act on the chat on screen, nor a steer,
    /// which draws no files, nor a call's note, whose card opens a chat.
    static func holdsFiles(_ row: ChatMessage) -> Bool {
        switch row.role {
        case .user: return !row.isSteer && row.attachments?.isEmpty == false
        case .assistant, .partial: return row.turnFailure == nil && ChatImageGallery.mayHoldPictures(row.content)
            && VoiceJobLinkNote(text: row.content) == nil
        default: return false
        }
    }

    /// Whether `row` draws cards in the pane: Hermes' conduit_show with its
    /// board, a reply that writes a card or whose lines place boards the
    /// pane holds, or a workstream's card, which opens for the rest of its
    /// words: its result, or what its bot told it (`workRows`).
    static func holdsCards(_ row: ChatMessage, boards: LineBoards.Placement,
                           workRows: [Int: WorkstreamBrief.Receipt] = [:]) -> Bool {
        if row.role == .user {
            return WorkstreamBrief.shown(row, rows: workRows) != nil || WorkstreamBrief.pieces(row, rows: workRows) != nil
        }
        if row.role == .system, row.displayKind == "internal_notification" { return WorkResultNote.parse(row.content) != nil }
        if row.role == .tool, let tool = row.tool {
            return ClarifyActivity.historyRecord(for: tool, rowID: row.id) == nil && RichBoard.board(for: tool) != nil
        }
        if row.role == .assistant, TranscriptDirectives.writesCard(row.content) { return true }
        return boards.placed[row.id]?.contains { boards.shown[$0] != nil } == true
    }
}

/// The kept pane's running turn.
enum BesideChatTurn {
    /// The settled thoughts of the turn Hermes is on: those after the row
    /// that started it (a steer, a correction or a queued prompt starts
    /// none), or every one shown when that row is past the rows drawn. None
    /// once the turn is done.
    static func runningThoughts(in rows: [ChatMessage], isRunning: Bool) -> Set<String> {
        guard isRunning else { return [] }
        return Set(rows[ChatMessage.lastTurnStart(in: rows)...].filter { $0.role == .reasoning }.map(\.id))
    }

    /// What While running keeps open in the rows drawn: the turn's thoughts
    /// with Whole turn; with One step at a time, the newest visible step of a
    /// kind While running opens — a thought, or the one tool card to open.
    struct ActiveSteps: Equatable {
        var thoughts: Set<String> = []
        var toolID: String?
    }

    static func activeSteps(
        in rows: [ChatMessage],
        isRunning: Bool,
        preferences: ProfileDisplayPreferences,
        liveThinking: Bool
    ) -> ActiveSteps {
        guard isRunning else { return ActiveSteps() }
        if preferences.runningScope == .turn {
            return ActiveSteps(thoughts: runningThoughts(in: rows, isRunning: isRunning))
        }
        // A streaming thought, when Thinking shows it and Open thinking is
        // While running, is the newest step: no settled card stays open.
        if liveThinking, preferences.showReasoning, preferences.openThinking == .running { return ActiveSteps() }
        let thinking = preferences.openThinking == .running
        let tools = preferences.openRunningSteps && !preferences.expandToolsByDefault
        for row in rows[ChatMessage.lastTurnStart(in: rows)...].reversed() {
            // A reply, an interim note or a question after the run ends it: no
            // older step stays open. A queued prompt still waiting for its turn
            // does not.
            guard ChatStepGroup.isStep(row) else {
                if row.isQueuedPrompt && !row.queuedTurnStarted { continue }
                return ActiveSteps()
            }
            switch row.role {
            case .reasoning:
                guard preferences.showReasoning else { continue }
                if thinking { return ActiveSteps(thoughts: [row.id]) }
            case .tool:
                guard preferences.showToolProgress else { continue }
                if tools { return ActiveSteps(toolID: row.id) }
            default:
                continue
            }
        }
        return ActiveSteps()
    }
}
