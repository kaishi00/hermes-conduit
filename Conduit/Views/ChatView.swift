//
//  ChatView.swift
//  Conduit
//
//  The main chat screen. This is THE APP — everything else is a drawer.
//

import SwiftUI
import UIKit
import ImageIO

private struct OptionalAccessibilityHint: ViewModifier {
    let hint: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let hint {
            content.accessibilityHint(Text(verbatim: hint))
        } else {
            content
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var appState: AppState
    @State private var viewportSnapshotProviderID = UUID()
    /// V2: someone is typing in the composer, which hides the minimised
    /// call's bar (on a Mac or a hardware keyboard, only while the
    /// field holds words, since it keeps focus after a send).
    @State private var composerTyping = false
    /// The composer holds words.
    @State private var composerWords = V2ComposerDraftKey.Words()
    @Environment(\.accessibilityReduceMotion) private var composerReduceMotion
    /// V2: the composer floats over the transcript, which scrolls on under
    /// it and fades, instead of ending at a hard edge above it.
    @Environment(\.v2ComposerRests) private var composerFloats
    /// A window wide enough that the composer keeps its controls showing.
    @Environment(\.composerStaysExpanded) private var composerStaysExpanded
    /// A Duo half open as a laptop: the bar under the transcript fills the
    /// half under the crease (issue 3593, mockups D and E1).
    @State private var foldDeck: ChatFoldDeck?
    /// Held like a laptop, the deck up or the keyboard over it.
    @State private var foldLaptop = false
    /// The card in the bar's height, so out of the deck it takes its own
    /// height, up to `cardOutOfDeckMaximum`, and scrolls past that.
    @State private var deckCardHeight: CGFloat = 0
    private static let cardOutOfDeckMaximum: CGFloat = 200
    /// Owns the viewport: follows the latest message, holds the reader's
    /// place while browsing, restores saved positions (#1533). It reads and
    /// sets the transcript's collection view directly (TranscriptView), so
    /// scroll ticks never reach SwiftUI state; it publishes only when a value
    /// the body renders from (`renderInputs`) changes. The jump buttons
    /// observe `scroller.chrome` on their own (ChatJumpControls).
    @StateObject private var scroller = TranscriptScroller()
    /// Not observable on purpose: one stable instance rows read when built
    /// and write when tapped (see ChatRowDisclosure).
    @State private var rowDisclosure = ChatRowDisclosure(memory: .shared)
    /// A run of steps opened or closed: its rows join or leave the stack.
    @State private var stepToggleRevision: UInt64 = 0
    /// Decides the transcript's rows (TranscriptModel), updated in the body.
    @State private var transcriptModel = TranscriptModelBox()
    /// The running turn's tool and start, looked up once per transcript
    /// change rather than on every AppState publish (audit 1722).
    @State private var turnScan = ChatTurnScanCache()
    /// The live turn's rows coming or going re-run the body; it reads the
    /// projection's own shape, which is right on the first frame too.
    @State private var liveShape = LiveTurnShape()
    /// Carries the scroller's requests to AppState. Holds both weakly, so
    /// the scroller never retains this view.
    @State private var scrollEventRouter = ChatScrollEventRouter()
    @Environment(\.scenePhase) private var scenePhase
    /// The V2 shell keeps a tab's screens mounted while another tab shows.
    @Environment(\.v2Shell) private var shell
    /// Load earlier's fetch, cancelled when the view disappears. (The
    /// session/profile staleness of the response itself is AppState's
    /// concern — this is view-lifetime only.)
    @State private var backfillTask: Task<Void, Never>?
    /// The pages Load earlier read by itself for the chat on screen
    /// (hidden rows and unread landings share the same limit).
    @State private var autoEarlierPages: (conversation: String, count: Int) = ("", 0)
    /// The overview of every pinned reply, from the pinned bar (#918).
    @State private var showsPinnedReplies = false
    /// The pin whose label is being edited from the bar (#1147).
    @State private var labelingPin: PinnedReply?
    /// Gives up on an overview reveal whose reply the opened chat hasn't
    /// loaded (an older part of it).
    @State private var pinnedRevealFallbackTask: Task<Void, Never>?
    /// The reveal that fallback is for; another reveal replaces it.
    @State private var pinnedRevealFallbackReveal: PinnedReplyReveal?

    private var viewportInputs: ChatScrollRenderInputs { scroller.renderInputs }

    /// The docks above the composer show: the app is active, the tab and the
    /// chat are on screen, and the chat isn't a saved copy of another one.
    private var docksShowing: Bool {
        scenePhase == .active && shell.isTabActive && appState.savedCopyScrollSessionKey == nil
            && (!appState.showSidebar || shell.hasChatBeside)
    }

    /// The saved copy is the chat on screen, drawn as its rows: in place of
    /// an empty transcript, or of any transcript for a chat picked in the
    /// saved list.
    private var showsOfflineCopy: Bool {
        appState.showsOfflineChatCopy
    }

    /// Only a real offline state says the chat on screen is a saved copy, or
    /// an open Hermes never answered (`copyWaitsWithNothingComing`).
    /// While Hermes is on its way, between retries too, the copy reads as
    /// the chat itself, and the header and the composer say Conduit is
    /// connecting.
    private var showsOfflineBanner: Bool {
        showsOfflineCopy && !appState.chatIsRecoveringConnection
            && (!appState.chatIsConnected || appState.copyWaitsWithNothingComing)
    }

    /// When a slow or failed read of the chat shows. One for its mark and its
    /// warning, so the two never speak at once.
    @State private var chatUpdate = ChatUpdateDisplay()

    /// What the reads of the chat drawn say, or no chat while another
    /// control already speaks for it.
    private func chatUpdateFacts() -> ChatUpdateFacts {
        guard scenePhase == .active, shell.isTabActive, !shell.isChatCovered,
              !appState.showSidebar || shell.hasChatBeside,
              appState.botChatComingOverAnother == nil,
              coverFade == nil || appState.botChatCoverBot == nil,
              !appState.showsPendingNewChat,
              !appState.chatScreenAwaitsAnotherChat || appState.chatOnItsWayShowsItsCopy,
              !appState.chatRowsOnScreen.isEmpty,
              // The header, the offline banner, the restore pill, an error
              // line, the turn's own line (another device's too) and an
              // opening push's pill.
              appState.chatIsConnected, !showsOfflineBanner, !appState.showsChatRestorePill,
              !(appState.savedCopyIsTheOpenChats && appState.openChatOpenFailed),
              (appState.errorMessage ?? "").isEmpty,
              !appState.chatOnScreenIsBusy, !appState.activeChatRepliesElsewhere,
              !appState.isOpeningNotificationSession,
              let conversation = drawnScrollSessionKey else { return ChatUpdateFacts() }
        let failed = appState.savedCopyScrollSessionKey == nil && appState.chatOnScreen.chatUpdateFailed
        return ChatUpdateFacts(
            chat: .init(dashboard: appState.composerOwnerDashboardID, conversation: conversation),
            // Under a warning a refresh is its retry: the button waits for it.
            checking: appState.chatUpdateIsChecking(conversation: conversation) || (failed && appState.chatOnScreenIsBeingRead),
            failed: failed
        )
    }

    /// A message sent while this chat was on its way, waiting below its
    /// rows, the saved copy's too. A New Chat shows its own.
    private var livePendingComposerSend: PendingComposerSend? {
        Self.pendingSendOnScreen(in: appState)
    }

    @MainActor
    static func pendingSendOnScreen(in appState: AppState) -> PendingComposerSend? {
        guard !appState.showsPendingNewChat else { return nil }
        return appState.pendingComposerSendOnScreen
    }

    /// The running turn as the transcript draws it, from AppState now.
    @MainActor
    static func liveTurn(in appState: AppState, working: TranscriptWorkingLine = TranscriptWorkingLine()) -> TranscriptModel.LiveTurn {
        TranscriptModel.LiveTurn(
            shape: appState.liveTurn.shape,
            isBusy: appState.isBusy,
            repliesElsewhere: appState.activeChatRepliesElsewhere,
            // A background wake's copy is this chat's own persisted reply:
            // the live projection behind it may still be an unfinished
            // partial, so it stays hidden until reconciliation settles it.
            isShown: appState.savedCopyScrollSessionKey == nil
                && appState.offlineChatPresentation?.isBackgroundReply != true,
            working: working,
            agentsAwaited: appState.backgroundAgentsAwaited
        )
    }

    /// The conversation the scroll view draws: a saved copy's that isn't
    /// the live chat's (a chat picked in the saved list before it opens),
    /// else the live chat's.
    private var drawnScrollSessionKey: ChatScrollSessionKey? {
        appState.savedCopyScrollSessionKey ?? activeScrollSessionKey
    }

    /// A "Replying to" card's tap scrolls to the reply it quoted, once the
    /// rows are Hermes': not on the saved copy's.
    private var quotedReplyJump: QuotedReplyJumpAction? {
        guard !showsOfflineCopy else { return nil }
        return QuotedReplyJumpAction(owner: appState) { [weak appState = appState] quote, messageID in
            appState?.showQuotedReply(quote, quotedIn: messageID) ?? false
        }
    }

    private var renderedScrollSessionKey: ChatScrollSessionKey? { viewportInputs.renderedSessionKey }

    private var activeScrollSessionKey: ChatScrollSessionKey? {
        Self.activeScrollSessionKey(in: appState)
    }

    private var drawnOrFallbackScrollSessionKey: ChatScrollSessionKey {
        Self.drawnOrFallbackScrollSessionKey(in: appState)
    }

    @MainActor
    static func activeScrollSessionKey(in appState: AppState) -> ChatScrollSessionKey? {
        if let canonical = appState.activeChatScrollSessionIdentity.canonicalSessionKey {
            return canonical
        }
        guard let sessionID = appState.activeSessionId else { return nil }
        let fallback = ChatScrollSessionKey(
            profile: appState.activeProfile,
            sessionID: sessionID
        )
        return fallback.isValid ? fallback : nil
    }

    /// The conversation the transcript draws: a chat picked in the saved
    /// list, while its copy stands in, else the live chat, else a New Chat.
    @MainActor
    static func drawnOrFallbackScrollSessionKey(in appState: AppState) -> ChatScrollSessionKey {
        appState.savedCopyScrollSessionKey ?? activeScrollSessionKey(in: appState) ?? ChatScrollSessionKey(
            profile: appState.activeProfile,
            sessionID: "new"
        )
    }

    /// The conversation the transcript draws, which its kept row heights
    /// go by: row ids repeat across conversations (Load earlier, the live
    /// rows) and dashboards.
    private var drawnConversation: String { Self.drawnConversation(in: appState) }

    @MainActor
    static func drawnConversation(in appState: AppState) -> String {
        let key = drawnOrFallbackScrollSessionKey(in: appState)
        return "\(appState.activeDashboardID?.uuidString ?? "")|\(key.profile)|\(key.sessionID)"
    }

    /// What decides the transcript's rows now. The scroller's targets are
    /// the chat's rows; the cache's own revision stands for them (the
    /// scroller publishes it, so a change re-runs this body).
    private var transcriptInput: TranscriptModel.Input {
        _ = liveShape
        return TranscriptModel.Input(
            targetsRevision: scroller.targetCache.renderingRevision,
            conversation: appState.activeChatScrollSessionIdentity,
            displayPreferences: appState.chatDisplayPreferences,
            isBusy: appState.chatOnScreenIsBusy,
            disclosureRevision: stepToggleRevision,
            live: Self.liveTurn(in: appState, working: workingLine),
            pendingSend: livePendingComposerSend,
            loadsEarlier: transcriptBackfillAvailable,
            isLoadingEarlier: transcriptBackfillIsLoading,
            rowsOnTheirWay: scroller.targets.isEmpty && !appState.chatRowsOnScreen.isEmpty,
            showsSavedCopy: showsOfflineCopy,
            hasSavedCopy: appState.offlineChatPresentation != nil,
            savedCopyIsOpening: appState.offlineChatPresentation?.isPickedChat == true && !showsOfflineBanner,
            chatIsOpening: appState.liveChatIsOnItsWay,
            chatOpenFailed: appState.openChatOpenFailed
        )
    }

    /// What the working line says: the tool running in this turn and when
    /// the turn began. The body reads it on every AppState change, so the
    /// turn's rows are looked through once (issue 1722).
    private var workingLine: TranscriptWorkingLine {
        let scan = turnScan.scan(appState)
        let tool = scan.tool
        return TranscriptWorkingLine(
            toolName: tool?.name,
            // Its input, so a Tool Search batch names what it runs.
            toolInput: tool?.input,
            // A tool's own words on what it's doing come first, as on its card.
            toolTitle: tool?.progress?.message ?? tool.flatMap(runningToolTitle(for:)),
            startedAt: scan.startedAt,
            bar: scan.bar
        )
    }

    /// "Messaging Atlas…" while a delivery to a teammate runs, "Starting
    /// work…" while a work tool does, as their steps say; nil for any other
    /// tool.
    private func runningToolTitle(for tool: ToolActivity) -> String? {
        if let key = BotTeammateMessages.deliveryTarget(toolName: tool.name, input: tool.input) {
            let name = BotTeammateMessages.displayName(for: key, in: appState.shownBotRoster)
            return AppLocalization.string("Messaging \(name)…", table: .chat)
        }
        return BotWorkCall.parse(toolName: tool.name, input: tool.input, output: nil)?.title(running: true)
    }

    static func runningToolName(in messages: [ChatMessage]) -> String? {
        runningTool(in: messages)?.name
    }

    static func runningTool(in messages: [ChatMessage]) -> ToolActivity? {
        runningStep(in: messages)?.tool
    }

    /// The running tool's row.
    static func runningStep(in messages: [ChatMessage]) -> ChatMessage? {
        // Back to the turn's start: a long turn can run many tools. A steer,
        // or a queued message still waiting, starts none.
        for message in messages.reversed() {
            if message.startsATurn { return nil }
            if message.role == .tool, let tool = message.tool, tool.status == .running {
                return message
            }
        }
        return nil
    }


    static func turnStart(in messages: [ChatMessage]) -> Date? {
        guard let message = messages.last(where: { $0.role == .user && !$0.isSteer }) else { return nil }
        return MessageTimestampFormatter.date(from: message.timestamp)
    }

    /// Whether "Load earlier messages" is offered right now. AppState owns
    /// the complete truth — window state, transcript content, and
    /// active-conversation ownership — the exact predicate
    /// `loadEarlierMessages` enforces, so the control can never render for
    /// a window the action would silently reject.
    /// Not while saved rows stand in: Load earlier pages Hermes' transcript,
    /// another chat's under a chat picked in the saved list.
    private var transcriptBackfillAvailable: Bool {
        !showsOfflineCopy && appState.canLoadEarlierMessagesForActiveConversation
    }

    /// A visible answer can fill the newest page without its prompt.
    /// Use the same bounded Load earlier path as a page of hidden steps.
    private var seeksEarlierReplyStart: Bool {
        guard let generation = viewportInputs.earlierReplyStartGeneration,
              generation == appState.chatViewportTransitionGeneration,
              generation == scroller.earlierReplyStartGeneration,
              !scroller.isUserScrolling, scroller.holdsRepliesAtStart(),
              !appState.chatScreenAwaitsAnotherChat, transcriptBackfillAvailable else { return false }
        return true
    }

    private var transcriptBackfillIsLoading: Bool {
        appState.persistedTranscriptWindow?.isLoadingEarlier == true
    }

    /// Transcript-top affordance for bounded history: fetches the next older
    /// page and prepends it. The page lands above the reader, who stays on
    /// the message they were reading (TranscriptScroller). Label-exposed for
    /// accessibility — never icon-only — and the loading state is announced
    /// by the combined progress row.
    private func transcriptTopBackfillControl(isLoading: Bool) -> some View {
        Group {
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading earlier messages")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            } else {
                Button {
                    // One page at a time (AppState drops a second request).
                    guard !transcriptBackfillIsLoading else { return }
                    ChatViewportWatch.shared.command("loadEarlier")
                    backfillTask = Task { @MainActor in
                        _ = await appState.loadEarlierMessages()
                    }
                } label: {
                    Label("Load earlier messages", systemImage: "clock.arrow.circlepath")
                        .scaledFont(.footnote.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.12))
                .accessibilityLabel("Load earlier messages")
                .accessibilityHint("Fetches the next older page of this conversation")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
        }
    }

    /// Whether the chat shows the minimised call bar (and a reading's
    /// player) above its composer: not while words are typed, except
    /// beside the list, which leaves its own bar to this one (#2270).
    static func showsMinimisedCallBar(composerTyping: Bool, besideList: Bool) -> Bool {
        !composerTyping || besideList
    }

    /// Whether the bar with a bot's workstreams shows over its composer:
    /// not while words are typed on a phone, where the keyboard leaves the
    /// chat few lines and a tap meant for the field could change chats. A
    /// wide window has the room.
    static func showsWorkBar(composerTyping: Bool, hasRoom: Bool) -> Bool {
        !composerTyping || hasRoom
    }

    /// The minimised call bar and the composer, below the transcript.
    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 0) {
            // Under a laptop's crease, the card the turn waits on comes
            // first, under the crease, with Approve and Deny in reach
            // (mockup D); the docks and the composer keep to the bottom.
            // Hidden with the transcript while another chat opens (issue
            // 4354): its Approve would answer the chat being left. Kept in
            // place, collapsed, so an answer half typed into it is still
            // there when an open that stands down shows it again. Disabled
            // and out of focus meanwhile, so Return in its field can't send
            // an answer to the chat being left either.
            if cardInDeckID != nil {
                let awaitsAnotherChat = appState.chatScreenAwaitsAnotherChat
                foldDeckCard
                    .frame(height: awaitsAnotherChat ? 0 : nil, alignment: .top)
                    .clipped()
                    .opacity(awaitsAnotherChat ? 0 : 1)
                    .disabled(awaitsAnotherChat)
                    .allowsHitTesting(!awaitsAnotherChat)
                    .accessibilityHidden(awaitsAnotherChat)
                    .onChange(of: awaitsAnotherChat) { _, hidden in
                        guard hidden else { return }
                        // Also drops a waiting field's focus wish, so it
                        // doesn't take focus back on the coming chat.
                        ReturnKeyTextView.putAwayFocus()
                    }
            }
            // A live call swiped down keeps running; its bar sits here
            // (in V2, not while someone types in the composer). Beside the
            // list it stays while typing too: the list leaves its own bar
            // to this one (V2ListCallBar), so it's the only one there.
            if Self.showsMinimisedCallBar(composerTyping: composerTyping, besideList: shell.hasChatBeside) {
                MinimisedLiveVoiceBar()
                    .transition(.conduitSlide(edge: .bottom, reduceMotion: composerReduceMotion))
            }
            // Restoring the chat failed for now over the rows on screen. In
            // this bar, not over the transcript, so the last message can
            // still be scrolled clear of it.
            if appState.showsChatRestorePill, !showsOfflineBanner {
                ChatRestorePill(retry: { appState.retryOpenChatRead() })
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
            ChatUpdateFailure(
                display: chatUpdate,
                facts: { chatUpdateFacts() },
                retry: { appState.retryChatUpdateCheck() }
            )
            planDock
            // What the chat still runs in the background: its Kanban tasks
            // (desktop issue 553) and background processes, on one line
            // (desktop issue 779). Not under a saved copy of another chat,
            // which isn't this one.
            ChatBackgroundWorkDock(
                appState: appState,
                chatKey: appState.backgroundProcessChatKey,
                isBusy: appState.isBusy,
                isShowing: docksShowing
            )
            .modifier(OpenChatAnnouncer(isShown: docksShowing && !shell.isChatCovered))
            // Show reply speed: each reply's tokens per second, read for its row.
            // It draws nothing; it hangs off the background work dock only for a place
            // in this stack, so moving that dock takes the reader with it.
            .background {
                ReplySpeedReader(
                    appState: appState,
                    openChatID: appState.activeSessionId,
                    isBusy: appState.chatOnScreenIsBusy,
                    isShowing: docksShowing
                )
            }
            // The chat's bot controlling one of the user's computers, with Stop
            // (Control from Hermes, plugin 0.205+).
            ChatPcControlDock(
                appState: appState,
                openChatID: appState.activeSessionId,
                isBusy: appState.isBusy,
                isShowing: docksShowing
            )
            // The chat's standing goal, loop and heartbeat (issue 821).
            SessionControlDock(store: appState.sessionControl, appState: appState, openChatID: appState.activeSessionId)
            // A turn of the chat running in the gateway, on hermes dashboard
            // (an API chat's, another app's), with its subagents' own steps;
            // its reads fill the queue dock below (Eric, 2026-11-27).
            ChatLiveWorkDock(
                appState: appState,
                queue: appState.authorityQueue,
                openChatID: appState.activeSessionId,
                isBusy: appState.isBusy,
                isShowing: docksShowing
            )
            // The chat's queue on the Webapp's listener: messages waiting
            // their turn, and a turn a gateway restart cut off; on hermes
            // dashboard, the gateway's queue as the plugin reads it.
            AuthorityQueueDock(store: appState.authorityQueue, appState: appState, openChatID: appState.activeSessionId)
            // Introducing Workstreams, in the place of the bar it's about.
            // With the shell whose menu has it again.
            if composerFloats {
                WorkstreamsGuideDock(
                    appState: appState,
                    work: appState.botWork,
                    place: appState.workstreamsGuidePlace,
                    mayCome: appState.workstreamsGuideMayCome,
                    isBusy: appState.chatOnScreenIsBusy,
                    onScreen: appState.workstreamOnScreenRef,
                    isTyping: composerWords.typing,
                    hasWords: composerWords.holds,
                    chrome: scroller.chrome
                )
            }
            // A bot's chat and its workstreams', a tap apart. Next to the
            // composer, so nothing that comes and goes above it moves it.
            if let place = appState.botWorkPlace {
                BotWorkBarGate(
                    appState: appState,
                    work: appState.chatBotWork,
                    swapMotion: swapMotion,
                    place: place,
                    shows: Self.showsWorkBar(
                        composerTyping: composerTyping, hasRoom: composerStaysExpanded || shell.hasChatBeside
                    ) && !DiscoveryGuides.shared.showsDrawing,
                    all: allWork
                )
                .equatable()
            }
            // Composer + control bar. Equatable: it redraws for what it
            // shows, not for every redraw of this view.
            ComposerBarGate(appState: appState).equatable()
        }
        .chatFoldDeck(foldDeck)
        .animation(ConduitMotion.ease(reduceMotion: composerReduceMotion), value: cardInDeckID)
        .background { DeckCardErrors(cardInDeck: cardInDeckID) }
        // ⌘. stops the reply, as the composer's Stop does, a draft in the
        // field or not. Only the chat on screen: a hidden tab keeps its
        // screens mounted, split Settings covers the chat without taking it
        // down, and a shortcut ignores opacity.
        .background {
            Button(ConduitKeyboardShortcut.stop.title) { stopFromKeyboard() }
                .keyboardShortcut(ConduitKeyboardShortcut.stop.shortcut)
                // Nor the chat a Bot Chat on its way covers, or another open on its way hides.
                .disabled(!shell.chatTakesKeys || appState.botChatComingOverAnother != nil || appState.chatScreenAwaitsAnotherChat)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    /// The card the turn waits on, drawn in the deck under a laptop's
    /// crease (its row in the transcript says so): nil without a deck.
    /// Held like a laptop it stays in the bar while the keyboard is up and
    /// the deck down, over the composer: a field in it (a question's own
    /// answer, an input request, Tell Hermes what to do instead) keeps its
    /// focus and draft as the keyboard comes up.
    private var cardInDeckID: String? {
        foldLaptop ? appState.pendingClarifyMessageID : nil
    }

    /// That card, scrolling on its own when it's taller than the room
    /// over the docks.
    @ViewBuilder
    private var foldDeckCard: some View {
        if let id = cardInDeckID, let message = appState.messages.last(where: { $0.id == id }) {
            // One structure in the deck or out of it, so the card keeps
            // its identity: in the deck it takes the room over the docks,
            // out of it its own height, scrolling past the maximum.
            ScrollView {
                ChatWaitingCard(message: message)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { deckCardHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: foldDeck == nil ? min(deckCardHeight, Self.cardOutOfDeckMaximum) : nil)
            .frame(maxHeight: foldDeck == nil ? nil : .infinity, alignment: .top)
            // Out of the deck (the keyboard up) it sits over the transcript,
            // so it takes an opaque ground there and the replies don't show
            // through its glass; in the deck, the deck's ground is under it
            // (issue 3673).
            .background {
                Rectangle()
                    .fill(.background)
                    .opacity(foldDeck == nil ? 1 : 0)
            }
            .id(id)
            .transition(.opacity)
        }
    }

    private func stopFromKeyboard() {
        guard KeyboardCommands.nothingInFront,
              appState.isBusy || appState.workstreamStoppedByComposer != nil else { return }
        Haptics.warning()
        Task { await appState.cancelCurrent(stopsWorkstream: true) }
    }

    private var renderedScrollScope: ChatRenderedScrollScope? {
        viewportInputs.renderedScrollScope
    }

    /// Test-only seam for the dormancy fixtures (PR #201 review): ChatView
    /// re-writes `\.chatTextSize` at its own root from the shared
    /// @AppStorage preference — an environment write no OUTER harness pin
    /// can dominate (the nearer write wins). When non-nil, that inner write
    /// resolves to this value instead, so shared preference state cannot
    /// leak into (or churn) a measured fixture. Production never sets it
    /// (nil) and the preference decides exactly as before.
    var chatTextSizeOverride: ChatTextSize? = nil
    /// The slide between a Bot Chat and its workstream, from the screen
    /// that shows both in place (V2's conversation screen).
    var swapMotion: TranscriptSwapMotion? = nil
    /// The Bot Chat cover over this chat (V2's screen): while it hides the
    /// chat open before, the transcript builds no rows.
    var coverFade: BotChatCoverFade? = nil
    /// All in the bar over a bot's composer: its Work list, which the screen
    /// around the chat shows (V2's; the classic shell has none).
    var allWork: BotWorkBarGate.All? = nil
    /// Takes a sent message out of the composer.
    @State private var sentDrip = SentBubbleDrip()

    /// The chat-only text-size preference (issue #85). Local, device-only
    /// @AppStorage like ComposerReturnKey — never synced to Hermes or the
    /// profile. Injected once here so every transcript Markdown path
    /// (settled, streaming, large-document, tables, code) resolves the same
    /// typography, while non-chat subtrees keep the `.default` environment
    /// value and today's appearance.
    @AppStorage(ChatTypography.preferenceKey) private var chatTextSizeRaw = ChatTypography.defaultSize.rawValue
    /// Settings > Chat's Long replies switch, so the scroller hears a
    /// change while the chat is open (its reply room).
    @AppStorage(ChatReplyStartPreference.key) private var stopsAtReplyStart = ChatReplyStartPreference.defaultOn
    /// The chat text style (typeface), stored and injected beside the size.
    @AppStorage(ChatTypography.fontStylePreferenceKey) private var chatFontStyleRaw = ChatFontStyle.standard.rawValue

    /// A wide window's column steps its text up (`readableChatColumn`).
    @Environment(\.chatWidthTextSteps) private var chatWidthTextSteps
    @Environment(\.columnText) private var columnText

    private var chatTextSize: ChatTextAppearance {
        ChatTextAppearance(
            size: chatTextSizeOverride ?? ChatTypography.resolve(rawValue: chatTextSizeRaw),
            style: chatTextSizeOverride == nil ? ChatTypography.resolveStyle(rawValue: chatFontStyleRaw) : .standard
        )
        .widened(steps: chatWidthTextSteps, in: chatTextSizeOverride == nil ? columnText : nil)
    }

    var body: some View {
        let _ = TranscriptPerf.note(.chatViewBody)
        // Before anything reads them: the transcript draws these rows, and
        // they read these facts, from the same update.
        let transcript = transcriptModel.update(
            transcriptInput,
            targets: scroller.targets,
            disclosure: rowDisclosure
        )
        // Another chat on its way (a link, a push, a bot's Bot Chat) hasn't
        // replaced the one on screen yet: its rows stay hidden, in place, so
        // an open that stands down shows them again where they were. Unless
        // the coming chat's copy is what's drawn (a tapped notification's,
        // put up as the tap came in): the chat left isn't on screen then.
        let awaitsAnotherChat = appState.chatScreenAwaitsAnotherChat && !appState.chatOnItsWayShowsItsCopy
        VStack(spacing: 0) {
            // Message list
            sessionObservers(
                content: transcriptObservers(
                    content: lifecycleObservers(
                        content: chatTranscript(rows: transcript.rows)
                    )
                )
            )
            // VoiceOver reads only a New Chat on its way while it is up.
            .accessibilityHidden(appState.showsPendingNewChat || awaitsAnotherChat)
            // A New Chat on its way covers the transcript, as the empty chat
            // it will be, and so does another chat's open, until it replaces
            // the chat it leaves: never that chat's rows under the coming
            // chat's spinner (issue 4354). The saved copy (#99) covers
            // nothing: the transcript draws its rows as the chat's
            // (`chatRowsOnScreen`), and Hermes' rows replace them by id in
            // the same update, so the chat isn't laid out again when they
            // land (#1533).
            .opacity(appState.showsPendingNewChat || awaitsAnotherChat ? 0 : 1)
            // Hidden, the chat left takes no touches either: a blind tap
            // where its approval card sat would answer it (issue 4354).
            .allowsHitTesting(!awaitsAnotherChat)
            .overlay {
                if appState.showsPendingNewChat {
                    PendingNewChatView()
                } else if awaitsAnotherChat {
                    ChatOpeningStatus(skipsGrace: appState.isOpeningNotificationSession)
                        .padding(.top, 12)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }

            if !composerFloats {
                bottomBar
            }
        }
        .v2EdgeBar(.bottom) {
            if composerFloats {
                bottomBar
            }
        }
        .environment(sentDrip)
        // The composer mic's lock and Pause, above the composer: drawn out
        // here, where they take touches, rather than inside the edge bar.
        .voiceMessageLockAccessoryHost(recorder: VoiceMessageRecorder.shared)
        // Outside the bar, on the chat's whole area, where the bar is
        // anchored: inside it the area shrinks as the deck grows, and the
        // deck found no room under the crease and took itself down.
        .readsChatFoldDeck($foldDeck, laptop: $foldLaptop)
        .onPreferenceChange(V2ComposerTypingKey.self) { typing in
            withAnimation(ConduitMotion.ease(reduceMotion: composerReduceMotion)) {
                composerTyping = typing
            }
        }
        .onPreferenceChange(V2ComposerDraftKey.self) { words in
            withAnimation(ConduitMotion.makeRoom(reduceMotion: composerReduceMotion)) { composerWords = words }
        }
        .environment(\.chatTextSize, chatTextSize)
        .environment(\.markdownTablePlainCells, true)
        .environment(\.markdownJoinsProseRuns, true)
        // Text draws until a touch, a selection or assistive technology
        // needs its text view: rows scrolling in mount no UITextViews.
        .environment(\.selectableTextDrawsUntilTouched, true)
        // Gateway videos, audio and documents open from a download (#569).
        .environment(\.gatewayMediaFiles, appState.chatMediaResolver)
        // A tapped picture pages through the chat's pictures.
        .environment(\.imageGallery, appState.chatImageGallery)
        // Pictures' sizes from earlier launches, read once off the main
        // thread, so rows above take their final height (#1238).
        .task { await TranscriptPictureMemory.loadKeptSizes() }
        // Read back past hidden rows and, for an unread chat, to the
        // prompt that the reply stops under. The rows' revision and
        // the display settings are in the id: each page
        // that lands, or a setting that hides more, looks again. The read
        // runs in a task of its own, as the button's does: arming its
        // progress line redraws the chat, which would cancel it here.
        .task(id: "\(Self.drawnConversation(in: appState))|\(scroller.targetCache.renderingRevision)|\(appState.chatDisplayPreferences.showToolProgress)|\(appState.chatDisplayPreferences.showReasoning)|\(appState.chatDisplayPreferences.thinkingOnRequest)|\(stepToggleRevision)|\(appState.chatDisplayPreferences.showReviews)|\(seeksEarlierReplyStart)") {
            guard transcript.drawsOnlyLoadEarlier || seeksEarlierReplyStart, !transcriptBackfillIsLoading,
                  !transcriptInput.rowsOnTheirWay else { return }
            let conversation = Self.drawnConversation(in: appState)
            let generation = appState.chatViewportTransitionGeneration
            let read = autoEarlierPages.conversation == conversation ? autoEarlierPages.count : 0
            guard read < TranscriptModel.autoEarlierPageLimit else { return }
            ChatViewportWatch.shared.command("loadEarlier")
            // One read at a time: a restart's read replaces the last one's
            // (#3143). A landed page's count is written with no wait after
            // it lands, so cancelling never loses one.
            backfillTask?.cancel()
            backfillTask = Task { @MainActor in
                @MainActor func stillNeedsPage() -> Bool {
                    guard !Task.isCancelled, Self.drawnConversation(in: appState) == conversation else { return false }
                    if transcriptModel.model.drawsOnlyLoadEarlierRow { return true }
                    // A graft may already have brought back older pages.
                    // Live rows can lead the scroller by one update.
                    return generation == appState.chatViewportTransitionGeneration && seeksEarlierReplyStart
                        && appState.chatRowsOnScreen.count <= TranscriptModel.autoEarlierPageLimit * PersistedTranscriptPagination.pageSize
                        && !appState.chatRowsOnScreen.contains { $0.role == .user }
                }
                guard stillNeedsPage() else { return }
                // Only a page that landed counts: a failed read leaves the
                // budget, isn't read again here, and the next change of
                // rows tries again.
                var outcome = await appState.loadEarlierPage()
                // A page of rows already held lands nothing but moves the
                // window on: the page after it is read, a few in a row at
                // most, while the chat still needs one.
                var heldPages = 0
                while outcome == .dedupedToNothing, heldPages < TranscriptModel.autoEarlierHeldPageRetries,
                      stillNeedsPage(), appState.canLoadEarlierMessagesForActiveConversation {
                    heldPages += 1
                    outcome = await appState.loadEarlierPage()
                }
                if outcome == .landed, Self.drawnConversation(in: appState) == conversation {
                    autoEarlierPages = (conversation, read + 1)
                }
            }
        }
        .background(Color.clear)
        // Files dragged onto the chat (Finder on a Mac, Files on an iPad)
        // are staged in the composer for the user to send (#1408); a file
        // or folder from the Folder puts its path in the draft (issue 1438).
        .attachmentDropTarget(isEnabled: ComposerBar.takesAttachments(composerIsEnabled: appState.composerIsEnabled, composerWaitsForResync: appState.composerWaitsForResync) && !appState.chatScreenAwaitsAnotherChat, takesWorkspaceEntries: true) { providers in
            appState.dropIntoComposer(providers)
        }
        .overlay(alignment: .top) {
            // Not while the transcript's own opening line says it (#3152).
            // Nor while the chat left is hidden under that line (issue 4354).
            if appState.isOpeningNotificationSession, !transcriptModel.model.drawsOpeningLine,
               !appState.chatScreenAwaitsAnotherChat {
                Label("Opening conversation…", systemImage: "arrow.down.message")
                    .scaledFont(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.12))
                    .padding(.top, 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(
            .easeInOut(duration: 0.18),
            value: appState.isOpeningNotificationSession && !transcriptModel.model.drawsOpeningLine
        )
        .animation(.easeInOut(duration: 0.2), value: appState.minimisedLiveVoice)
        .overlay {
            // Cross-block selection chrome (endpoint handles + copy pill),
            // mounted at screen level so its frame always covers the whole
            // transcript; see MarkdownSelectionHandles.swift.
            MarkdownSelectionChromeRoot()
        }
        // Selected transcript text can be quoted into the composer (#385),
        // from the native selection menu and the cross-block pill alike,
        // while the composer takes input.
        .environment(
            \.chatQuoteAction,
            ChatQuoteAction(
                owner: appState,
                isAvailable: appState.canQuoteIntoComposer,
                handler: appState.quoteIntoComposer
            )
        )
        .environment(\.quotedReplyJump, quotedReplyJump)
        // The rows show AppState through this, not by observing it.
        .chatRows(facts: transcript.facts)
        // A reply's ::conduit-board line: its board is read to draw under it.
        .task(id: LineBoardsReadKey(ids: transcript.facts.lineBoardIDs,
                                    ready: appState.notifierPlugin.reports(LineBoards.capability))) {
            let ids = transcript.facts.lineBoardIDs.values.flatMap { $0 }
            if !ids.isEmpty { appState.loadLineBoards(ids) }
        }
        .sheet(isPresented: $showsPinnedReplies) {
            PinnedRepliesSheet(fromOpenChat: true)
                .environmentObject(appState)
        }
        .pinnedReplyLabelEditor($labelingPin) { pin, label in
            appState.setPinnedReplyLabel(pin, to: label)
        }
    }

    // MARK: - Transcript (layered so the type-checker can cope)

    /// The transcript (#1533): it fills the area under the bars around it
    /// and the keyboard, and keeps its rows clear of them with the safe
    /// area's insets, which a change SwiftUI animates (the keyboard coming
    /// up) moves in the same animation.
    private func chatTranscript(rows: [TranscriptRow]) -> some View {
        GeometryReader { proxy in
            TranscriptView(
                appState: appState,
                scroller: scroller,
                rows: rows,
                rowContent: { row in AnyView(transcriptRow(row)) },
                disclosure: rowDisclosure,
                insets: proxy.safeAreaInsets,
                conversation: drawnConversation,
                composerFloats: composerFloats,
                renderedScope: renderedScrollScope,
                layoutSettled: { [weak appState = appState] scope in
                    appState?.chatViewportLayoutDidSettle(
                        sessionKey: scope.sessionKey,
                        transitionGeneration: scope.viewportTransitionGeneration,
                        transcriptRevision: scope.transcriptRevision,
                        renderRevision: scope.cacheRevision,
                        receivedScopedPreference: true
                    )
                },
                pasteTarget: .chat,
                swapMotion: swapMotion,
                holdsRows: coverFade != nil && appState.botChatCoverBot != nil,
                coverFade: coverFade,
                sentDrip: sentDrip
            )
            .ignoresSafeArea()
        }
        // The card drawn in the deck under a laptop's crease: its row
        // says where it went.
        .transformEnvironment(\.chatRowState) { $0.cardInDeck = cardInDeckID }
        .onReceive(rowDisclosure.groupToggles.$revision) { stepToggleRevision = $0 }
        .onReceive(appState.liveTurn.$shape) { liveShape = $0 }
        // Inside the pinned replies' inset: before iOS 26 the transcript's
        // fade is a mask, which would fade their card too.
        .modifier(V2SoftTopScrollEdge(isOn: composerFloats, underChatHeader: true, setsOwnEdge: true))
        // The open chat's pinned replies (#918), over the transcript's top,
        // or the offline banner while the saved copy is up. Only the bar
        // animates: rows changing in the same update don't.
        .safeAreaInset(edge: .top, spacing: 0) {
            transcriptTopBar
                .animation(.easeInOut(duration: 0.2), value: showsOfflineBanner)
        }
        // Centered over the composer, so either thumb reaches it.
        .overlay(alignment: .bottom) {
            ChatJumpControls(
                chrome: scroller.chrome,
                pendingClarifyMessageID: appState.pendingClarifyMessageID,
                pendingKind: appState.pendingDecisionKind,
                jumpToQuestion: { id in scroller.explicitMessageRequested(id: id) },
                jumpToLatest: { requestLatest(animated: true) },
                followingChanged: {
                    scrollEventRouter.saveChatScrollPosition(for: renderedScrollSessionKey)
                },
                chatUpdate: chatUpdate,
                chatUpdateFacts: { chatUpdateFacts() },
                // The header's ⋯ turns while the chat is refreshed.
                headerShowsRefresh: { appState.isChatRefreshing }
            )
        }
        // A preview in this chat offers its controls in place (#3578); the
        // same card outside a transcript keeps its tap-to-full-screen rule.
        .environment(\.inlinePreviewInteractionEnabled, true)
        .environment(\.inlinePreviewOwner, drawnConversation)
        // A page touched in the chat that was just replaced is static; a
        // split's other chat keeps its own.
        .onChange(of: drawnConversation) { previous, _ in
            InlinePreviewInteraction.shared.end(owner: previous)
        }
    }

    /// One of the transcript's rows.
    @ViewBuilder
    private func transcriptRow(_ row: TranscriptRow) -> some View {
        switch row.kind {
        case .loadEarlier(let isLoading):
            transcriptTopBackfillControl(isLoading: isLoading)
        case .savedCopyStatus(let isOpening):
            savedCopyStatus(isOpening: isOpening)
        case .opening:
            // Keyed by the chat drawn: a chat opened straight from another
            // that showed this line too starts its grace and slow note over.
            ChatOpeningStatus(skipsGrace: appState.isOpeningNotificationSession)
                .id(drawnConversation)
                .padding(.top, 60)
        case .empty:
            // Room under the card as over it: the cell clips its row at the
            // top and bottom (TranscriptCell's rowContainer), and the glass
            // card's glow, cut off at its bottom edge, drew a hard line
            // across the chat.
            EmptyChatState()
                .padding(.top, 60)
                .padding(.bottom, 60)
        case .message(let target):
            messageRow(target)
        // The running turn's live rows observe only the live projection
        // for their text, so a streaming tick re-renders that row and never
        // this body, the composer, or an open sheet.
        case .thinking:
            ChatLiveThinkingRow(projection: appState.liveTurn, author: appState.activeProfile)
        case .streaming(let isActive):
            ChatLiveStreamingRow(projection: appState.liveTurn, isActive: isActive)
        case .working(let line):
            ChatWorkingLine(
                currentToolName: line.toolName,
                currentToolInput: line.toolInput,
                currentToolTitle: line.toolTitle,
                isThinking: line.isThinking,
                startedAt: line.startedAt,
                repliesElsewhere: line.repliesElsewhere,
                bar: line.bar
            )
        case .awaitingAgents(let count):
            ChatAwaitingAgentsLine(count: count) { appState.showAgentsSheet = true }
        case .pendingSend(let pending):
            PendingComposerSendBubble(pending: pending)
        case .room:
            // A group room's (GroupChatView); a chat has none.
            EmptyView()
        }
    }

    private func messageRow(_ target: ChatMessageScrollTarget) -> some View {
        MessageBubble(
            message: target.message,
            gatewayResolver: appState.chatMediaResolver,
            step: target.step,
            stepsAbove: target.stepsAbove,
            reviewRun: target.reviewRun
        )
            .equatable()
    }

    /// The open chat's plan, docked above the composer (ChatCards.swift).
    /// It is in the composer's stack, so the transcript's bottom inset
    /// grows by its height rather than the plan covering messages.
    @ViewBuilder
    private var planDock: some View {
        if appState.showsChatCards {
            // composerTyping is V2's composer-typing flag
            // (ComposerBar.hidesMinimisedCallBar); the classic shell never
            // sets it, so there the plan never keeps to its line.
            ChatPlanDock(
                cards: appState.chatCards,
                isCompact: ChatPlanDock.keepsToLine(composerFocused: composerTyping)
            )
        }
    }

    private func lifecycleObservers(content: some View) -> some View {
        content
            .onChange(of: appState.chatTranscriptRevision) { appState.refreshChatCards() }
            .onChange(of: appState.activeSessionId) { appState.refreshChatCards() }
            .onAppear {
                appState.refreshChatCards()
                installScrollerCallbacks()
                // A new chat view's scroller says where the reader is from
                // here; the last one's word went with it (a room, a sheet).
                appState.chatReaderIsUpInOlderRows = scroller.mode == .browsing
                scroller.setPaused(scenePhase == .background)
                scroller.renderedSessionChanged(
                    to: drawnScrollSessionKey,
                    identity: appState.activeChatScrollSessionIdentity,
                    viaNotification: false,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration
                )
                scroller.transcriptChanged(
                    messages: appState.chatRowsOnScreen,
                    transcriptRevision: appState.chatTranscriptRevision,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration,
                    isInitialSync: true,
                    isProvisional: showsOfflineCopy,
                    foldsNotes: foldsNotes,
                    running: appState.foldsRunningTurn
                )
                scroller.trackMessageVisibility(of: appState.pendingClarifyMessageID)
                // An unread open that finished before this view was up.
                takeReplyStartLanding()
                appState.installChatViewportSnapshotProvider(
                    id: viewportSnapshotProviderID,
                    capture: { [weak scroller = scroller] in
                        scroller?.renderedViewportSnapshot()
                    }
                )
            }
            .onDisappear {
                scroller.viewDisappeared()
                // Reinstalled on appear; late events go nowhere meanwhile.
                scroller.onEvent = nil
                backfillTask?.cancel()
                // Each visit to the chat has its own pages to read by itself.
                autoEarlierPages = ("", 0)
                pinnedRevealFallbackTask?.cancel()
                pinnedRevealFallbackTask = nil
                pinnedRevealFallbackReveal = nil
                appState.removeChatViewportSnapshotProvider(id: viewportSnapshotProviderID)
            }
            // Names for the steps Conduit has no words of its own for.
            .task(id: "\(appState.activeDashboardID?.uuidString ?? "")|\(appState.activeProfile)|\(appState.dashboardTicketBridge != nil)") {
                await appState.loadToolCatalogIfNeeded()
            }
            // A saved place to put the reader back at: the scroller places
            // it once its rows are drawn, or gives up at its deadline.
            .task(id: appState.chatResumeRestorationRequest?.generation) {
                guard let request = appState.chatResumeRestorationRequest else { return }
                scroller.restorationRequested(request, transcriptRevision: appState.chatTranscriptRevision)
            }
            // The same chat open on another device: a turn that went quiet
            // here, or one the other device ran, is checked against the
            // live registry while this chat shows. Each turn edge checks at
            // once. A tab hiding it stops the check (#1827), and showing
            // it again checks at once.
            .task(id: "\(appState.activeSessionId ?? "")|\(appState.isBusy)|\(scenePhase == .active)|\(appState.showSidebar && !shell.hasChatBeside)|\(shell.isTabActive)") {
                // Split, a page in the list column (Pulse) leaves it showing.
                guard scenePhase == .active, !appState.showSidebar || shell.hasChatBeside, shell.isTabActive else { return }
                appState.openChatSyncBecameVisible()
                while !Task.isCancelled {
                    await appState.openChatSyncTick()
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            // The chat's delegate agents (issues 2142, 4363): Hermes is
            // asked which run at each turn edge, then now and then while a
            // turn runs (it may start one) or the chat waits on them, so a
            // start or an end this chat never heard of can't hide an agent
            // or leave it waiting. Only while the chat shows, as the check
            // above. Nor under a saved copy of another chat, which draws
            // no line.
            .task(id: "\(appState.activeSessionId ?? "")|\(appState.backgroundAgentsAwaited > 0)|\(appState.isBusy || appState.activeChatRepliesElsewhere)|\(scenePhase == .active)|\(appState.showSidebar && !shell.hasChatBeside)|\(shell.isTabActive)|\(appState.savedCopyScrollSessionKey == nil)") {
                guard appState.activeSessionId != nil, scenePhase == .active,
                      appState.savedCopyScrollSessionKey == nil,
                      !appState.showSidebar || shell.hasChatBeside, shell.isTabActive else { return }
                await appState.refreshDelegateAgents()
                // A turn running on another device counts too: its agents'
                // frames may never reach this one.
                while !Task.isCancelled, appState.isBusy || appState.activeChatRepliesElsewhere || appState.backgroundAgentsAwaited > 0 {
                    try? await Task.sleep(for: ChatAwaitingAgentsLine.refreshInterval)
                    guard !Task.isCancelled else { return }
                    await appState.refreshDelegateAgents()
                }
            }
            .onChange(of: stopsAtReplyStart) { _, _ in
                scroller.replyStartPreferenceChanged()
            }
            .onChange(of: scenePhase) { _, phase in
                // In the background iOS still lays this view out for
                // app-switcher snapshots, and a backgrounded app gets little
                // CPU; the scroller leaves the offset alone until it is back.
                scroller.setPaused(phase == .background)
                // A page left interactive is static when the app comes back.
                if phase != .active { InlinePreviewInteraction.shared.endAll() }
            }
    }

    /// Settings > Chat's Fold progress notes, for the chat on screen.
    private var foldsNotes: Bool { appState.chatDisplayPreferences.foldsProgressNotes }

    private func transcriptObservers(content: some View) -> some View {
        content
            // Keyed by the rows' revision: comparing the rows themselves,
            // message by message, cost each update of a Bot Chat's open (a
            // device trace, 2026-11-24).
            .onChange(of: appState.chatRowsOnScreenKey) { _, _ in
                scroller.transcriptChanged(
                    messages: appState.chatRowsOnScreen,
                    transcriptRevision: appState.chatTranscriptRevision,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration,
                    isProvisional: showsOfflineCopy,
                    foldsNotes: foldsNotes,
                    running: appState.foldsRunningTurn,
                    activeSessionKey: drawnScrollSessionKey
                )
            }
            // Saved rows Hermes' matched leave without the rows drawn
            // changing; the scroller still learns they're the chat's now, so
            // the next turn arms the hold. Either order with the rows'
            // change works: the second call finds them unchanged.
            // Fold progress notes, switched here or on another device, folds
            // the same rows another way; so does a turn starting or ending.
            .onChange(of: [showsOfflineCopy, foldsNotes, appState.foldsRunningTurn]) { _, _ in
                scroller.transcriptChanged(
                    messages: appState.chatRowsOnScreen,
                    transcriptRevision: appState.chatTranscriptRevision,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration,
                    isProvisional: showsOfflineCopy,
                    foldsNotes: foldsNotes,
                    running: appState.foldsRunningTurn,
                    activeSessionKey: drawnScrollSessionKey
                )
            }
            .onChange(of: appState.pendingClarifyMessageID) { _, id in
                scroller.trackMessageVisibility(of: id)
                revealPendingNeedsYou()
            }
            // An Artifacts screen's "Show in chat": once the row is in and
            // any restore is done.
            .onChange(of: appState.chatTranscriptRevision) { _, _ in
                revealPendingArtifact()
                revealPendingPinnedReply()
                revealPendingNeedsYou()
                appState.refreshOpenChatPinnedReplies()
            }
            .onChange(of: appState.pendingArtifactReveal) { _, _ in revealPendingArtifact() }
            .onChange(of: appState.pendingPinnedReplyReveal) { _, _ in revealPendingPinnedReply() }
            // The Needs you list's or banner's Open: the chat's waiting card.
            .onChange(of: appState.pendingNeedsYouReveal) { _, _ in revealPendingNeedsYou() }
            // A "Replying to" card's tap (issue 1420): the reply it quoted.
            .onChange(of: appState.pendingQuotedReplyJump) { _, jump in
                guard let jump else { return }
                appState.pendingQuotedReplyJump = nil
                openWorkedSection(of: jump.messageID)
                scroller.explicitMessageRequested(id: jump.messageID)
            }
            .onAppear {
                revealPendingArtifact()
                revealPendingPinnedReply()
                revealPendingNeedsYou()
            }
            .onChange(of: appState.chatResumeRestorationRequest) { oldRequest, newRequest in
                guard oldRequest != nil, newRequest == nil else { return }
                // The published request disappeared on the AppState side
                // (completed/abandoned/cancelled elsewhere).
                scroller.restorationSystemCancelled()
                // A pinned reply, artifact, Pulse card or waiting card
                // waiting on the restore goes now.
                revealPendingArtifact()
                revealPendingPinnedReply()
                revealPendingNeedsYou()
            }
    }

    private func revealPendingArtifact() {
        guard let reveal = appState.pendingArtifactReveal else { return }
        guard reveal.expires > Date() else {
            appState.pendingArtifactReveal = nil
            return
        }
        guard appState.chatResumeRestorationRequest == nil, appState.isShowingChat(for: reveal),
              let id = ArtifactReveal.rowID(for: reveal.messageID, in: appState.messages) else { return }
        appState.pendingArtifactReveal = nil
        // After this update's layout, so the scroller knows the row.
        DispatchQueue.main.async { scroller.explicitMessageRequested(id: id) }
    }

    /// A waiting chat opened from the Needs you list or banner: its newest
    /// question, approval or input card, the one the jump button goes to,
    /// once its chat shows and has the card. Also what draws a waiting
    /// question's card in a chat as it opens or its transcript changes.
    private func revealPendingNeedsYou() {
        // A listed question whose card this chat lacks gets it first
        // (issue 2556), so there is a card to go to.
        appState.showWaitingQuestionCards()
        guard let reveal = appState.pendingNeedsYouReveal else { return }
        guard reveal.expires > Date() else {
            appState.pendingNeedsYouReveal = nil
            return
        }
        guard appState.chatResumeRestorationRequest == nil, appState.isShowingChat(for: reveal),
              let id = appState.pendingClarifyMessageID else { return }
        appState.pendingNeedsYouReveal = nil
        // After this update's layout, so the scroller knows the row.
        DispatchQueue.main.async { scroller.explicitMessageRequested(id: id) }
    }

    /// The overview's pinned reply (#918), once its chat shows and has the
    /// row.
    private func revealPendingPinnedReply() {
        guard let reveal = appState.pendingPinnedReplyReveal else { return }
        guard reveal.expires > Date() else {
            appState.pendingPinnedReplyReveal = nil
            return
        }
        guard appState.chatResumeRestorationRequest == nil, appState.isShowingChat(for: reveal),
              !appState.messages.isEmpty else { return }
        guard let id = PinnedReplies.messageID(
            for: reveal.pin, in: appState.messages, among: appState.openChatPinnedReplies
        ) else {
            // The chat shows but not the reply: give its transcript a moment
            // to finish loading, then go as close as the bar goes.
            if pinnedRevealFallbackTask != nil {
                guard pinnedRevealFallbackReveal != reveal else { return }
                pinnedRevealFallbackTask?.cancel()
            }
            pinnedRevealFallbackReveal = reveal
            pinnedRevealFallbackTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                // A cancelled task leaves the slot alone: whoever cancelled
                // it cleared it, and a newer task may hold it now.
                guard !Task.isCancelled else { return }
                pinnedRevealFallbackTask = nil
                pinnedRevealFallbackReveal = nil
                guard appState.pendingPinnedReplyReveal == reveal,
                      appState.isShowingChat(for: reveal) else { return }
                appState.pendingPinnedReplyReveal = nil
                jumpToPinnedReply(reveal.pin)
            }
            return
        }
        pinnedRevealFallbackTask?.cancel()
        pinnedRevealFallbackTask = nil
        pinnedRevealFallbackReveal = nil
        appState.pendingPinnedReplyReveal = nil
        let passage = reveal.pin.passage
        openWorkedSection(of: id)
        DispatchQueue.main.async {
            scroller.explicitMessageRequested(id: id)
            if let passage { PinnedPassageFlasher.flash(passage, inMessage: id) }
        }
    }

    /// The bar over the transcript's top: the offline banner while Hermes
    /// can't be reached and the saved copy is the chat on screen, else the
    /// open chat's pinned replies.
    @ViewBuilder
    private var transcriptTopBar: some View {
        VStack(spacing: 0) {
            if showsOfflineBanner, let offline = appState.offlineChatPresentation {
                OfflineChatBanner(
                    savedAt: offline.displayedTranscript?.savedAt,
                    showsCopy: !offline.displayedMessages.isEmpty
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 4)
                .transition(.opacity)
            } else {
                pinnedReplyBar
                // A question the bot asked here that waits past its turn.
                if !showsOfflineCopy, !appState.showsPendingNewChat {
                    ChatAskedQuestionBar(store: appState.needsYou, botWork: appState.chatBotWork)
                }
            }
            // Done for a page touched in place, even when the page's own
            // header has scrolled out of sight (#3578).
            InlinePreviewDoneBar(owner: drawnConversation)
        }
    }

    /// The saved copy on screen with no rows of its own: a chat picked in
    /// the saved list says it's on its way while Conduit connects; offline,
    /// or with nothing saved for it, it says there's no copy
    /// (TranscriptModel.rows).
    @ViewBuilder
    private func savedCopyStatus(isOpening: Bool) -> some View {
        if isOpening {
            ChatOpeningStatus(skipsGrace: appState.isOpeningNotificationSession)
                .id(drawnConversation)
                .padding(.top, 60)
        } else {
            Text("No saved copy of this conversation")
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 60)
        }
    }

    /// The bar over the transcript while the open chat has pinned replies.
    @ViewBuilder
    private var pinnedReplyBar: some View {
        let pins = appState.openChatPinnedReplies
        if !pins.isEmpty, !showsOfflineCopy, !appState.showsPendingNewChat {
            PinnedReplyBar(
                pins: pins,
                jump: { pin in jumpToPinnedReply(pin) },
                unpin: { pin in appState.unpinReply(pin) },
                label: { pin in labelingPin = pin },
                showAll: { showsPinnedReplies = true }
            )
            .id(appState.activeSessionId)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .transition(.conduitSlide(edge: .top, reduceMotion: composerReduceMotion))
        }
    }

    /// A reply folded in its turn's worked section shows before the
    /// jump to it.
    private func openWorkedSection(of messageID: String) {
        guard let step = scroller.targetCache.targets.first(where: { $0.id == messageID })?.step,
              step.group.worked != nil,
              !step.runIsOpen(preferences: appState.chatDisplayPreferences, isBusy: appState.chatOnScreenIsBusy, disclosure: rowDisclosure)
        else { return }
        rowDisclosure.willToggleGroup(step.group, to: true)
    }

    /// A pinned reply not loaded yet sits in an older part of the chat: the
    /// top of the transcript, where Load earlier messages is, is as close
    /// as the chat can go.
    private func jumpToPinnedReply(_ pin: PinnedReply) {
        if let id = PinnedReplies.messageID(for: pin, in: appState.messages, among: appState.openChatPinnedReplies) {
            ChatViewportWatch.shared.command("explicitPinnedReply (bar)")
            openWorkedSection(of: id)
            scroller.explicitMessageRequested(id: id)
            if let passage = pin.passage { PinnedPassageFlasher.flash(passage, inMessage: id) }
        } else {
            ChatViewportWatch.shared.command("explicitTop (pinned reply not loaded)")
            scroller.explicitTopRequested()
            UIAccessibility.post(
                notification: .announcement,
                argument: AppLocalization.string("This reply is earlier in the chat. Load earlier messages to reach it.", table: .chat)
            )
        }
    }

    private func sessionObservers(content: some View) -> some View {
        content
            .onChange(of: appState.chatScrollRequest) { _, _ in
                ChatViewportWatch.shared.command("explicitLatest (send pulse)")
                requestLatest(animated: false, armsReplyHold: true)
                if let row = appState.composerDeparture?.freshRow() { sentDrip.sent(row: row) }
            }
            .onChange(of: appState.chatReplyStartLandingRequest) { _, _ in
                takeReplyStartLanding()
            }
            .onChange(of: appState.chatScrollToTopRequest) { _, request in
                ChatViewportWatch.shared.command("explicitTop request=\(request)")
                scroller.explicitTopRequested()
            }
            .onChange(of: appState.activeSessionId) { _, _ in
                ChatViewportWatch.shared.command(
                    "sessionChanged viaNotification=\(appState.isOpeningNotificationSession)"
                )
                scroller.renderedSessionChanged(
                    to: drawnScrollSessionKey,
                    identity: appState.activeChatScrollSessionIdentity,
                    viaNotification: appState.isOpeningNotificationSession,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration
                )
            }
            // A chat picked in the saved list draws as a conversation of its
            // own until it opens; once the copy is the live chat's, or gone,
            // the live chat's key takes over, which isn't a switch for the
            // same chat.
            .onChange(of: appState.savedCopyScrollSessionKey) { _, _ in
                scroller.renderedSessionChanged(
                    to: drawnScrollSessionKey,
                    identity: appState.activeChatScrollSessionIdentity,
                    viaNotification: false,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration
                )
            }
            .onChange(of: appState.activeProfile) { _, _ in
                ChatViewportWatch.shared.command(
                    "profileChanged viaNotification=\(appState.isOpeningNotificationSession)"
                )
                scroller.transcriptChanged(
                    messages: appState.chatRowsOnScreen,
                    transcriptRevision: appState.chatTranscriptRevision,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration,
                    isInitialSync: true,
                    isProvisional: showsOfflineCopy,
                    foldsNotes: foldsNotes,
                    running: appState.foldsRunningTurn,
                    activeSessionKey: drawnScrollSessionKey
                )
                scroller.renderedSessionChanged(
                    to: drawnScrollSessionKey,
                    identity: appState.activeChatScrollSessionIdentity,
                    viaNotification: appState.isOpeningNotificationSession,
                    viewportTransitionGeneration: appState.chatViewportTransitionGeneration
                )
            }
            .onChange(of: appState.activeChatScrollSessionIdentity) { _, _ in
                scroller.activeIdentityRefreshed(
                    identity: appState.activeChatScrollSessionIdentity,
                    key: drawnScrollSessionKey
                )
            }
            .onChange(of: appState.isOpeningNotificationSession) { _, isOpening in
                if isOpening {
                    ChatViewportWatch.shared.command("notificationHandoffBegan")
                    scroller.notificationHandoffBegan()
                } else {
                    scroller.notificationHandoffFinished()
                }
            }
    }

    private func takeReplyStartLanding() {
        guard appState.takeChatReplyStartLanding() else { return }
        ChatViewportWatch.shared.command("replyStartLanding (unread chat opened)")
        scroller.replyStartLandingRequested(
            appState.chatReplyStartLanding,
            viewportTransitionGeneration: appState.chatViewportTransitionGeneration
        )
    }

    /// Send and the jump-to-latest button. An animated jump gets one final
    /// pin once it has landed (the scroller's own).
    private func requestLatest(animated: Bool, armsReplyHold: Bool = false) {
        scroller.explicitLatestRequested(animated: animated, armsReplyHold: armsReplyHold)
    }

    // MARK: - Scroller wiring

    private func installScrollerCallbacks() {
        let router = scrollEventRouter
        router.appState = appState
        router.scroller = scroller
        rowDisclosure.scroller = scroller
        // The conversation drawn: a saved copy picked in the saved list
        // keeps its own choices, not the live chat's.
        rowDisclosure.currentConversation = { [weak appState = appState] in
            guard let appState else { return .none }
            if let copy = appState.savedCopyScrollSessionKey {
                return ChatScrollSessionIdentity(
                    profile: copy.profile,
                    canonicalSessionID: copy.sessionID,
                    equivalentSessionIDs: [copy.sessionID],
                    isReconciling: false,
                    settledRevision: 0
                )
            }
            return appState.activeChatScrollSessionIdentity
        }
        rowDisclosure.showsSavedCopy = { [weak appState = appState] in
            appState?.savedCopyScrollSessionKey != nil
        }
        scroller.holdsRepliesAtStart = { ChatReplyStartPreference.isOn }
        scroller.onEvent = { [weak scroller = scroller, weak router] event in
            // Requests made while handling a UIKit callback can land in the
            // middle of a SwiftUI update; they run on the next turn.
            if scroller?.isHandlingSurfaceCallback == true {
                DispatchQueue.main.async { router?.handle(event) }
            } else {
                router?.handle(event)
            }
        }
    }
}

/// Carries TranscriptScroller's requests to AppState (persistence,
/// restoration outcomes). Everything is held weakly, so the scroller's
/// callback cannot keep the chat view or AppState alive.
@MainActor
private final class ChatScrollEventRouter {
    weak var appState: AppState?
    weak var scroller: TranscriptScroller?

    func handle(_ event: TranscriptScrollerEvent) {
        guard let appState else { return }
        switch event {
        case .persistSnapshot(let key):
            saveChatScrollPosition(for: key)
        case .flushPersistence:
            appState.flushChatResumeViewport()
        case .cancelAutomaticRestoration:
            appState.cancelChatResumeRestoration()
        case .completeRestoration(let generation):
            appState.completeChatResumeRestoration(generation: generation)
        case .abandonRestoration(let generation):
            appState.abandonChatResumeRestoration(generation: generation)
        case .browsingOlderRows(let isUp):
            appState.chatReaderIsUpInOlderRows = isUp
        case .reachedLatest:
            // After the scroller has finished coming back down.
            DispatchQueue.main.async { [weak appState] in appState?.trimLoadedHistoryIfLong() }
        }
    }

    func saveChatScrollPosition(for preferredKey: ChatScrollSessionKey? = nil) {
        guard let appState, let scroller else { return }
        let currentKey = preferredKey
            ?? scroller.renderedSessionKey
            ?? ChatView.activeScrollSessionKey(in: appState)
        guard let sessionKey = ChatViewportPersistenceSupport.persistenceSessionKey(
            currentKey: currentKey,
            identity: appState.activeChatScrollSessionIdentity
        ) else { return }
        guard let snapshot = scroller.renderedViewportSnapshot()?.snapshot else { return }
        // Saved once the reader stops scrolling (recordViewport).
        appState.recordChatViewport(snapshot, for: sessionKey) { [weak scroller] in
            scroller?.isUserScrolling ?? false
        }
    }
}

/// The jump-to-latest and go-to-what-Hermes-waits-on button. It observes the
/// scroller's chrome on its own, so leaving the latest message, or the button
/// appearing and going, re-renders this button and not the transcript.
private struct ChatJumpControls: View {
    @ObservedObject var chrome: TranscriptScrollChrome
    let pendingClarifyMessageID: String?
    /// What the waiting card is: the button says so.
    let pendingKind: PendingDecisionKind
    let jumpToQuestion: @MainActor (String) -> Void
    let jumpToLatest: @MainActor () -> Void
    let followingChanged: @MainActor () -> Void
    let chatUpdate: ChatUpdateDisplay
    // Read here, so what they look at doesn't redraw the transcript.
    let chatUpdateFacts: @MainActor () -> ChatUpdateFacts
    let headerShowsRefresh: @MainActor () -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var jumpIcon: String {
        switch pendingKind {
        case .question: return "questionmark.bubble"
        case .approval: return "checkmark.shield"
        case .input: return "key"
        }
    }

    private var jumpTitle: String {
        switch pendingKind {
        case .question: return AppLocalization.string("Go to your question", table: .chat)
        case .approval: return AppLocalization.string("Go to the approval", table: .chat)
        case .input: return AppLocalization.string("Go to the request", table: .chat)
        }
    }

    private var jumpAccessibilityLabel: String {
        switch pendingKind {
        case .question: return AppLocalization.string("Go to the question that needs your answer", table: .chat)
        case .approval: return AppLocalization.string("Go to the approval", table: .chat)
        case .input: return AppLocalization.string("Go to the request that needs your input", table: .chat)
        }
    }

    var body: some View {
        let inputs = chrome.inputs
        let hasPendingClarify = pendingClarifyMessageID != nil
            && inputs.visibilityTrackedMessageID == pendingClarifyMessageID
            && inputs.isVisibilityTrackedMessageOffscreen
        let facts = chatUpdateFacts()
        let isChecking = chatUpdate.status(for: facts) == .checking && !headerShowsRefresh()
        ZStack(alignment: .bottom) {
            // Keeps the onChange below in place while no button shows.
            Color.clear.frame(width: 0, height: 0)
            // Both actions share this overlay slot; the offscreen pending
            // question takes priority, and latest reappears when it is visible.
            if inputs.showsJumpToLatest || hasPendingClarify {
                Button {
                    ChatViewportWatch.shared.command(
                        hasPendingClarify
                            ? "explicitPendingClarify (button)"
                            : "explicitLatest (button)"
                    )
                    if hasPendingClarify, let pendingClarifyMessageID {
                        jumpToQuestion(pendingClarifyMessageID)
                    } else {
                        jumpToLatest()
                    }
                } label: {
                    if hasPendingClarify {
                        HStack(spacing: 7) {
                            Image(systemName: jumpIcon)
                            Text(jumpTitle)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .scaledFont(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                    } else {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 15, weight: .bold))
                            .frame(width: 44, height: 44)
                    }
                }
                .conduitGlassControl(
                    cornerRadius: 22,
                    tint: (hasPendingClarify ? Color.orange : Color.conduitAccent).opacity(0.14)
                )
                .overlay {
                    if isChecking, !hasPendingClarify {
                        ChatUpdateMark(isRing: true).transition(.opacity)
                    }
                }
                .accessibilityLabel(
                    hasPendingClarify
                        ? jumpAccessibilityLabel
                        : AppLocalization.string("Scroll to latest message")
                )
                .accessibilityValue(Text(verbatim: isChecking && !hasPendingClarify ? ChatUpdateMark.spoken : ""))
                .modifier(OptionalAccessibilityHint(
                    hint: hasPendingClarify && pendingKind == .question
                        ? AppLocalization.string("Scrolls to the pending question in the conversation", table: .chat)
                        : nil
                ))
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            } else if isChecking {
                ChatUpdateMark()
                    .padding(.bottom, 2)
                    .transition(.opacity)
            }
        }
        .animation(ConduitMotion.settle, value: isChecking)
        .task(id: facts) { await chatUpdate.follow(facts) }
        .onChange(of: inputs.isFollowingLatest) { _, _ in followingChanged() }
    }
}

enum ChatTitleScrollAnchor {
    static func id(for sessionKey: ChatScrollSessionKey) -> String {
        "chat-top-\(sessionKey.profile)-\(sessionKey.sessionID)"
    }
}

enum ChatTitleScrollViewportSnapshot {
    static func make(
        followsLatest: Bool,
        topVisibleID: String?,
        topAnchorID: String,
        targets: [ChatMessageScrollTarget]
    ) -> ChatScrollSnapshot? {
        if followsLatest {
            return ChatScrollSnapshot(
                anchorMessageID: nil,
                followsLatest: true
            )
        }
        guard let target = visibleTarget(
            topVisibleID: topVisibleID,
            topAnchorID: topAnchorID,
            targets: targets
        ) else {
            return nil
        }
        return ChatScrollSnapshot(
            anchorMessageID: target.semanticID,
            followsLatest: false,
            anchorMetadata: target.restorationMetadata,
            anchorSourceMessageID: target.id
        )
    }

    private static func visibleTarget(
        topVisibleID: String?,
        topAnchorID: String,
        targets: [ChatMessageScrollTarget]
    ) -> ChatMessageScrollTarget? {
        if topVisibleID == topAnchorID {
            return targets.first
        }
        return targets.first { $0.id == topVisibleID }
    }
}

// MARK: - Message Bubble

/// Routes a transcript row to its presentation. The expensive settled
/// content of each row type lives behind an Equatable gate (see
/// SettledAssistantMessageContent and friends) so a streaming publish —
/// which re-creates every mounted row through this switch — cannot force
/// settled Markdown presentation to re-evaluate.
///
/// Equatable on what it is handed, and mounted with `.equatable()`: the
/// transcript redraws on every publish and would otherwise rebuild each
/// row. What a row shows from AppState comes through `rowState`, which
/// redraws it on its own.
struct MessageBubble: View, Equatable {
    /// Where a work ref kept in a sentence's words opens (desktop issue
    /// 1519): the chat its card opens, mended by `target` and, in another
    /// dashboard's chat, on that dashboard, as the card's own open goes.
    private func keptWorkLinkURL(_ written: BotWorkLinks.Link) -> URL {
        let profile = written.profile ?? appState.composerOwnerProfile
        let work = appState.chatBotWork
        let items = (work.snapshot(profile)?.items ?? []) + (work.resolvedList(profile)?.items ?? [])
        let listDashboard = (appState.farChatDashboardID ?? appState.activeDashboardID)?.uuidString
        let link = BotWorkLinks.target(written, items: items, listDashboard: listDashboard)
        // In another dashboard's chat the card opens on that dashboard, whatever the link named, with its profile.
        guard let farID = appState.farChatDashboardID else { return link.url }
        return ConduitAppLink.session(id: link.sessionID, profile: link.profile ?? profile, dashboard: farID.uuidString).url
    }

    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// A thinking or tool row's place in its turn's run of steps, which
    /// draws as one card. Nil outside the chat transcript.
    var step: ChatStepPlacement? = nil
    /// On a reply, the run of steps above it when it has thinking (the
    /// reply's Show thinking). Nil outside the chat transcript.
    var stepsAbove: ChatStepGroup? = nil
    /// A review's place in its run of reviews, which folds into one line.
    /// Nil outside the chat transcript.
    var reviewRun: ChatReviewPlacement? = nil
    /// A tool row outside a run that opens before the reader picks (the
    /// kept chat pane's step, with While running's One step at a time).
    var opensToolByDefault: Bool? = nil

    nonisolated static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message == rhs.message && lhs.gatewayResolver === rhs.gatewayResolver && lhs.step == rhs.step
            && lhs.stepsAbove == rhs.stepsAbove && lhs.reviewRun == rhs.reviewRun
            && lhs.opensToolByDefault == rhs.opensToolByDefault
    }
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @Environment(\.openURL) private var openURL
    @Environment(\.chatRowDisclosure) private var rowDisclosure
    /// A chat kept beside: its work links open the open chat's lists, so
    /// they take no taps there; only its cards (#5261) and files do.
    @Environment(\.chatRowsKeptChat) private var keptChat

    /// A reply's bubble; in a Bot Chat, one naming its work ("W50 found …")
    /// links each ref to that workstream's chat once the bot's work list has it.
    @ViewBuilder
    private func botChatReply(_ message: ChatMessage) -> some View {
        if let profile = appState.chatBotChatProfile, BotWorkLinks.mayNameWork(message.content) {
            BotChatWorkReply(
                work: appState.chatBotWork,
                profile: profile,
                dashboardID: appState.farChatDashboardID,
                message: message,
                readAloudController: appState.messageReadAloudController,
                gatewayResolver: gatewayResolver,
                stepsAbove: stepsAbove
            )
        } else {
            AssistantBubble(
                message: message,
                readAloudController: appState.messageReadAloudController,
                gatewayResolver: gatewayResolver,
                stepsAbove: stepsAbove
            )
        }
    }

    /// One of this reply's ::conduit-board lines names a board the plugin
    /// no longer has, or one Conduit can't draw.
    private var hasGoneLineBoard: Bool {
        guard let ids = rowState.lineBoardIDs[message.id] else { return false }
        return ids.contains { rowState.lineBoardsGone.contains($0) && rowState.lineBoards[$0] == nil }
    }

    /// The follow-ups of the board this reply's line placed, under the
    /// reply: at the end of the turn, where the board's own row drew them.
    @ViewBuilder
    private var placedFollowUps: some View {
        let followUps = rowState.placedFollowUps(in: message.id)
        if !followUps.isEmpty {
            RichBoardFollowUps(followUps: followUps, composer: appState.predictive,
                               send: { appState.requestBoardFollowUp(.send, text: $0) },
                               edit: { appState.requestBoardFollowUp(.edit, text: $0) })
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A link to the bot's work, as a card that opens its chat.
    private func workLinkCard(_ written: BotWorkLinks.Link) -> some View {
        // In a chat kept beside it only reads: a tap opens over the open chat.
        BotWorkLinkCard(work: appState.chatBotWork, link: written,
                        profile: written.profile ?? appState.composerOwnerProfile, opens: keptChat == nil) {
            let profile = written.profile ?? appState.composerOwnerProfile
            let work = appState.chatBotWork
            let items = (work.snapshot(profile)?.items ?? []) + (work.resolvedList(profile)?.items ?? [])
            // The list is the chat's dashboard's: the far chat's, or the one in use.
            let listDashboard = (appState.farChatDashboardID ?? appState.activeDashboardID)?.uuidString
            let link = BotWorkLinks.target(written, items: items, listDashboard: listDashboard)
            if let farID = appState.farChatDashboardID {
                _ = appState.openFarWorkstreamInPlace(
                    link.sessionID,
                    profile: link.profile ?? appState.composerOwnerProfile,
                    in: farID
                )
            } else {
                openURL(link.url)
            }
        }
    }

    /// A finished workstream's result: the card, and its chat a tap away.
    private func workResult(_ note: WorkResultNote) -> some View {
        let split = BotWorkLinks.split(note.body, kept: keptWorkLinkURL)
        return VStack(alignment: .leading, spacing: 8) {
            WorkResultCard(ref: note.ref, text: split?.text ?? note.body, timestamp: message.timestamp,
                           gatewayResolver: gatewayResolver, disclosureID: message.id)
            ForEach(split?.links ?? [], id: \.ref) { written in
                workLinkCard(written)
                    .frame(maxWidth: 560, alignment: .leading)
            }
        }
    }

    /// A reply as it draws, the boards its lines place inside it.
    @ViewBuilder
    private var assistantRow: some View {
        if let note = VoiceJobLinkNote(text: message.content) {
            // A saved call's job or chat line: a card that opens it. Not a
            // reply, so it has no read-aloud or reaction controls.
            VoiceJobLinkCard(note: note, timestamp: message.timestamp) {
                openURL(note.link.url)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let sender = rowState.teammateReplies[message.id] {
            // The bot answering a teammate, not the user: folded, as on
            // Desktop ("Replied to Atlas", the reply a tap away).
            TeammateReplyNote(
                name: BotTeammateMessages.displayName(for: sender, in: appState.shownBotRoster),
                disclosureID: message.id
            ) {
                AssistantBubble(
                    message: message,
                    readAloudController: appState.messageReadAloudController,
                    gatewayResolver: gatewayResolver
                )
            }
        } else if let split = BotWorkLinks.split(message.content, kept: keptWorkLinkURL) {
            // A Bot Chat reply's links to its work: cards under the
            // reply, not plain links among its words.
            VStack(alignment: .leading, spacing: 8) {
                if let why = rowState.followUpReasons[message.id] {
                    PredictiveFollowUpTag(why: why)
                }
                if !split.text.isEmpty {
                    // A kept ref's link is mended again when tapped, as its
                    // card is (issue 4294).
                    let drawn = BotWorkLinks.drawn(split.links, kept: keptWorkLinkURL)
                    botChatReply(message.withContent(split.text))
                        .environment(\.openURL, OpenURLAction { [openURL] url in
                            openURL(BotWorkLinks.tapped(url, drawn: drawn, kept: keptWorkLinkURL) ?? url)
                            return .handled
                        })
                }
                ForEach(split.links, id: \.ref) { written in
                    workLinkCard(written)
                    .frame(maxWidth: 560, alignment: .leading)
                }
            }
        } else if let why = rowState.followUpReasons[message.id] {
            // A reply Hermes wrote on its own (Predictive follow-ups).
            VStack(alignment: .leading, spacing: 4) {
                PredictiveFollowUpTag(why: why)
                botChatReply(message)
            }
        } else {
            botChatReply(message)
        }
    }

    var body: some View {
        let _ = TranscriptPerf.note(.settledBubbleBody)
        switch message.role {
        case .user:
            if message.isContentRefused {
                ContentRefusedBubble(message: message, gatewayResolver: gatewayResolver)
            } else if let pieces = WorkstreamBrief.pieces(message, rows: rowState.coordinatorRows) {
                JoinedNotesRow(message: message, pieces: pieces, agentName: rowState.agentIdentity.name)
            } else if let brief = WorkstreamBrief.shown(message, rows: rowState.coordinatorRows) {
                // A workstream's brief from the bot coordinating it, or what
                // the bot passed on after it: a card, not something the user
                // typed (Bot workstreams).
                // Leading, as the card is, so the chips sit under its edge.
                VStack(alignment: .leading, spacing: 4) {
                    WorkstreamBriefCard(brief: brief, timestamp: message.timestamp, disclosureID: message.id)
                    // The worker can react to it like any user turn.
                    if !message.reactions.isEmpty {
                        MessageReactionChips(
                            reactions: message.reactions,
                            agentName: rowState.agentIdentity.name
                        )
                    }
                }
            } else if message.isSteer {
                SteerBubble(message: message)
            } else if let inbound = BotTeammateMessages.inbound(message.content) {
                // A teammate bot's delivery is an event in the chat, not
                // something the user said (Desktop's agent message note).
                VStack(spacing: 4) {
                    TeammateMessageNote(
                        inbound: inbound,
                        roster: appState.shownBotRoster,
                        appState: appState,
                        disclosureID: message.id
                    )
                    // The agent can react to it like any user turn.
                    if !message.reactions.isEmpty {
                        MessageReactionChips(
                            reactions: message.reactions,
                            agentName: rowState.agentIdentity.name
                        )
                    }
                }
            } else {
                UserBubble(
                    message: message,
                    gatewayResolver: gatewayResolver,
                    agentName: message.reactions.isEmpty ? "" : rowState.agentIdentity.name,
                    inboundAuthor: InboundDMAuthor.label(for: message, dmAuthor: rowState.inboundDMAuthor)
                )
            }
        case .assistant:
            if let step {
                ChatStepRow(message: message, placement: step, gatewayResolver: gatewayResolver)
            } else if hasGoneLineBoard || !rowState.placedFollowUps(in: message.id).isEmpty {
                // The boards its ::conduit-board lines name draw inside the
                // reply, where the lines are (SettledAssistantMessageContent,
                // issue 3215). Under it: the follow-ups of the one it took
                // from its conduit_show row, and for a board the plugin no
                // longer has a line saying so, as the line itself is hidden
                // (issue 2093).
                VStack(alignment: .leading, spacing: 10) {
                    assistantRow
                    placedFollowUps
                    if hasGoneLineBoard {
                        Label("A board this reply showed is no longer available.", systemImage: "rectangle.on.rectangle.slash")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                assistantRow
            }
        case .reasoning:
            if let step {
                ChatStepRow(message: message, placement: step, gatewayResolver: gatewayResolver)
            } else {
                ThinkingCard(message: message)
            }
        case .tool:
            // A finished clarify from history reads as its answered card,
            // not the raw tool call (#394). Like the live card it shows
            // whatever the tool-progress setting: it is part of the
            // conversation, not tool progress.
            if let tool = message.tool,
               let clarify = ClarifyActivity.historyRecord(for: tool, rowID: message.id) {
                ClarifyCard(message: message.presenting(clarify))
            } else if let tool = message.tool, let board = RichBoard.board(for: tool) {
                // The board Hermes showed (conduit_show): drawn from the
                // call's saved answer, so it comes back with the chat,
                // whatever the tool-progress setting.
                ChatBoardView(board: board, rowID: message.id, followUps: true)
            } else if let step {
                ChatStepRow(message: message, placement: step, gatewayResolver: gatewayResolver)
            } else {
                ToolCard(message: message, opensByDefault: opensToolByDefault)
            }
        case .clarify, .approval, .inputPrompt, .connection:
            if rowState.cardInDeck == message.id {
                // Drawn in the deck under a laptop's crease.
                ChatCardInDeckNote()
            } else {
                switch message.role {
                case .clarify: ClarifyCard(message: message)
                case .approval: ApprovalCard(message: message)
                case .inputPrompt: InputPromptCard(message: message)
                default: ConnectionCard(message: message)
                }
            }
        case .system:
            // A call card finds its call through AppState: this redraws it
            // when the links change.
            let _ = rowState.voiceCallLinksRevision
            if let level = HermesNotice.level(displayKind: message.displayKind) {
                // A notice Hermes showed (issue 4222): a muted line among the steps.
                HermesNoticeRow(message: message, level: level)
            } else if message.displayKind == VoiceCallChatLink.displayKind, let link = appState.voiceCallLink(markerID: message.id) {
                VoiceCallMarkerCard(link: link, origin: false) {
                    appState.openVoiceCallTranscript(markerID: link.markerID)
                }
            } else if message.displayKind == VoiceCallChatLink.originDisplayKind, let link = appState.voiceCallLink(markerID: message.id) {
                VoiceCallMarkerCard(link: link, origin: true) {
                    appState.openVoiceCallChat(markerID: link.originMarkerID)
                }
            } else if let report = message.delegationReport {
                // Background agents finished: each one's result a tap away
                // (issue 1553).
                DelegationReportCard(message: message, report: report)
            } else if let report = CronBotChatReport.parse(message.content) {
                // A cron job's report the bot wasn't asked to act on: the
                // report itself, not a system line (cron_bot_chat).
                CronReportCard(report: report, timestamp: message.timestamp, gatewayResolver: gatewayResolver, disclosureID: message.id)
            } else if message.displayKind == "internal_notification",
                      let result = WorkResultNote.parse(message.content) {
                // A finished workstream's result, posted here by its host
                // (notifier work_runtime.py).
                workResult(result)
            } else if let handoff = ConduitHandoffNote.parse(message.content) {
                // A one-way handoff another bot's chat passed here, or this
                // chat's receipt for one (notifier work_handoff.py, W13).
                ConduitHandoffCard(note: handoff, gatewayResolver: gatewayResolver)
            } else if let event = ConnectorEvent.parse(message.content) {
                // An email or chat message one of the bot's event rules
                // brought here (Edit Bot > Events), notice or turn.
                ConnectorEventCard(event: event, timestamp: message.timestamp, disclosureID: message.id)
            } else if let review = message.review ?? MessageNormalizer.reviewActivity(fromText: message.content) {
                if let reviewRun, reviewRun.run.count >= 2, reviewRun.index == 0, let disclosure = rowDisclosure {
                    ReviewRunCard(run: reviewRun.run, disclosure: disclosure, toggles: disclosure.groupToggles) {
                        ReviewSummaryCard(activity: review, timestamp: message.timestamp)
                    }
                } else {
                    ReviewSummaryCard(activity: review, timestamp: message.timestamp)
                }
            } else if let modelChange = MessageNormalizer.modelChangeActivity(
                fromText: message.rawContent ?? message.content
            ) {
                ModelChangeSummaryCard(
                    model: modelChange.model,
                    provider: modelChange.provider,
                    timestamp: message.timestamp
                )
            } else {
                SystemBubble(message: message)
            }
        case .partial:
            AssistantBubble(
                message: message,
                readAloudController: appState.messageReadAloudController,
                gatewayResolver: gatewayResolver
            )
        }
    }
}

struct UserBubble: View {
    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// Names the agent for the reaction chips' VoiceOver labels. Passed in
    /// so the bubble doesn't observe AppState.
    var agentName = ""
    /// Who wrote the row when the gateway brought it into a direct message
    /// (InboundDMAuthor), so another agent's words don't read as the
    /// operator's. Nil for the operator's own rows, which draw as before.
    var inboundAuthor: String? = nil
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize
    /// In a chat kept beside, only the message's files take taps: Quote and
    /// Edit and resend would act on the chat on screen.
    @Environment(\.chatRowsKeptChat) private var keptChat

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 4) {
                if let inboundAuthor {
                    InboundDMAuthorLabel(name: inboundAuthor)
                }
                UserMessageContent(
                    message: message,
                    gatewayResolver: gatewayResolver,
                    sizeCategory: sizeCategory,
                    chatTextSize: chatTextSize
                )
                    .equatable()

                // The agent can react to the user's messages.
                if !message.reactions.isEmpty {
                    MessageReactionChips(
                        reactions: message.reactions,
                        agentName: agentName
                    )
                }

                HStack(spacing: 2) {
                    Spacer(minLength: 0)
                    MessageTimestampLabel(timestamp: message.timestamp)
                        .lineLimit(1)
                    Group {
                        UserMessageCopyButton(message: message)
                        UserMessageMoreMenu(message: message)
                    }
                    // Nor from VoiceOver, whose activation hit testing doesn't
                    // stop. It still reads the time.
                    .accessibilityHidden(keptChat != nil)
                }
                .allowsHitTesting(keptChat == nil)
            }
        }
    }
}

/// The platform-supplied name over an inbound row in a gateway DM. A matching
/// bot profile is not evidence that the external account belongs to that bot.
struct InboundDMAuthorLabel: View {
    let name: String
    @ScaledMetric(relativeTo: .footnote) private var faceSize: CGFloat = 18

    var body: some View {
        HStack(spacing: 6) {
            BotAvatarView(
                name: name,
                label: name,
                colorString: nil,
                image: nil,
                size: faceSize,
                face: nil
            )
            Text(verbatim: name)
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Message from Atlas" with Atlas's face: a teammate bot's delivery,
/// centered and quiet, with what it said one tap away.
struct TeammateMessageNote: View {
    let inbound: BotTeammateMessages.Inbound
    /// Resolved from the bots shown (the kept ones until Hermes answers),
    /// and again when they change: the row's equality leaves the roster
    /// out, so a roster that lands after the row would otherwise leave the
    /// signed name.
    @State private var bot: BotProfile?
    @State private var name: String
    /// Loads the face; held, not observed, like the rows' AppState.
    let appState: AppState
    /// The row's key in `disclosure`, so a rebuilt row stays open.
    let disclosureID: String
    @Environment(\.chatRowDisclosure) private var disclosure
    /// Nil until tapped here: a rebuilt row takes what the reader chose
    /// from `disclosure`.
    @State private var tapped: Bool?
    @State private var image: UIImage?
    @ScaledMetric(relativeTo: .footnote) private var faceSize: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(inbound: BotTeammateMessages.Inbound, roster: [BotProfile], appState: AppState, disclosureID: String) {
        self.inbound = inbound
        self.disclosureID = disclosureID
        let bot = Self.resolve(inbound, in: roster)
        _bot = State(initialValue: bot)
        _name = State(initialValue: bot?.displayLabel ?? inbound.sender)
        self.appState = appState
        _image = State(initialValue: bot.flatMap { appState.botAvatarImage(for: $0) })
    }

    private var expanded: Bool {
        tapped ?? disclosure?.isExpanded(disclosureID, default: false) ?? false
    }

    var body: some View {
        VStack(spacing: 6) {
            Button {
                Haptics.selection()
                let opens = !expanded
                // Tells the scroller first, as every row that opens
                // does: following the running turn would pin the growing
                // row's bottom instead of keeping it where it was tapped.
                disclosure?.willToggle(disclosureID, to: opens)
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { tapped = opens }
            } label: {
                HStack(spacing: 6) {
                    BotAvatarView(
                        name: bot?.name ?? inbound.handle,
                        label: name,
                        colorString: bot?.shownColor,
                        image: image,
                        size: faceSize,
                        face: bot?.faceLook
                    )
                    Text(AppLocalization.string("Message from \(name)", table: .chat))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if !inbound.body.isEmpty {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .scaledFont(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(inbound.body.isEmpty)
            .accessibilityHint(Text(
                inbound.body.isEmpty ? ""
                    : expanded
                    ? AppLocalization.string("Hides what the bot said.", table: .chat)
                    : AppLocalization.string("Shows what the bot said.", table: .chat)
            ))
            .accessibilityValue(Text(
                inbound.body.isEmpty ? ""
                    : expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")
            ))

            if expanded {
                // Bots write Markdown; it reads as a reply does.
                MarkdownText(source: inbound.body)
                    .scaledFont(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                    .frame(maxWidth: 520)
                    .transition(.rowFoldSwap)
            }
        }
        .frame(maxWidth: .infinity)
        .onReceive(appState.shownBotRosterChanged) { _ in
            let resolved = Self.resolve(inbound, in: appState.shownBotRoster)
            guard resolved != bot else { return }
            bot = resolved
            name = resolved?.displayLabel ?? inbound.sender
            image = resolved.flatMap { appState.botAvatarImage(for: $0) }
        }
        .task(id: bot.map { "\($0.name)|\($0.hasAvatar)" }) {
            guard let bot, bot.hasAvatar, image == nil else { return }
            await appState.loadBotAvatarRetrying(bot)
            // The roster may have named another bot meanwhile.
            guard !Task.isCancelled, self.bot?.name == bot.name else { return }
            image = appState.botAvatarImage(for: bot)
        }
    }

    private static func resolve(_ inbound: BotTeammateMessages.Inbound, in roster: [BotProfile]) -> BotProfile? {
        BotTeammateMessages.bot(named: inbound.handle, in: roster)
            ?? BotTeammateMessages.bot(named: inbound.sender, in: roster)
    }
}

/// A bot's reply to a teammate's delivery, folded to "Replied to Atlas"
/// (Desktop's inter-agent reply notice). Tap shows the reply as usual.
struct TeammateReplyNote<Reply: View>: View {
    let name: String
    /// The row's key in `disclosure`, so a rebuilt row stays open.
    let disclosureID: String
    @ViewBuilder let reply: () -> Reply
    @Environment(\.chatRowDisclosure) private var disclosure
    /// Nil until tapped here (see TeammateMessageNote).
    @State private var tapped: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var expanded: Bool {
        tapped ?? disclosure?.isExpanded(disclosureID, default: false) ?? false
    }

    var body: some View {
        VStack(spacing: 6) {
            Button {
                Haptics.selection()
                let opens = !expanded
                disclosure?.willToggle(disclosureID, to: opens)
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { tapped = opens }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.right")
                        .scaledFont(.caption2)
                        .accessibilityHidden(true)
                    Text(AppLocalization.string("Replied to \(name)", table: .chat))
                        .scaledFont(.footnote)
                        .multilineTextAlignment(.center)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .accessibilityHint(Text(
                expanded
                    ? AppLocalization.string("Hides the reply.", table: .chat)
                    : AppLocalization.string("Shows the reply.", table: .chat)
            ))
            .accessibilityValue(Text(
                expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")
            ))

            if expanded {
                reply()
                    .transition(.rowFoldSwap)
            }
        }
    }
}

/// Copies a sent message's text (#697), as replies have a copy button. A
/// quoted reply copies only what the user wrote.
struct UserMessageCopyButton: View {
    /// Worked out once, not on each re-render of the row.
    private let text: String

    init(message: ChatMessage) {
        text = Self.copyText(for: message)
    }

    static func copyText(for message: ChatMessage) -> String {
        let text = QuotedMessage.ownWords(of: message.content)
        // A voice message copies what was said.
        return VoiceMessage.parse(text)?.transcript ?? text
    }

    var body: some View {
        if text.contains(where: { !$0.isWhitespace }) {
            GroupMessageCopyButton(text: text, label: .message)
        }
    }
}

/// The ⋯ beside a sent message's Copy (issue 1420): Quote puts its words
/// in the draft, and Edit and resend takes it back, with everything after
/// it, to change and send again.
struct UserMessageMoreMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @State private var confirmsEdit = false
    /// Worked out once, not on each re-render of the row.
    private let hasText: Bool
    /// Only typed words come back: a message with pictures, files or a
    /// recording can't be put back as it was.
    let canEdit: Bool

    init(message: ChatMessage) {
        self.message = message
        hasText = UserMessageCopyButton.copyText(for: message).contains(where: { !$0.isWhitespace })
        // A clip line left without its path (a lone `[Video frames from …]`)
        // is no typed word either: the rewind would bring back nothing (#4698's review). The
        // stored text is asked, since the shown one has the line lifted.
        canEdit = hasText && (message.attachments ?? []).isEmpty && VoiceMessage.parse(message.content) == nil
            && !MessageNormalizer.holdsClipLines(message.rawContent ?? message.content)
    }

    var body: some View {
        Menu {
            Button {
                appState.quoteOwnMessageIntoComposer(message)
            } label: {
                Label(AppLocalization.string("Quote", table: .chat), systemImage: "text.quote")
            }
            .disabled(!rowState.canQuoteIntoComposer || !hasText)

            if canEdit {
                Button {
                    let messages = appState.messages
                    let later = messages.firstIndex { $0.id == message.id }.map { index in
                        messages[(index + 1)...].contains { $0.role == .user }
                    } ?? false
                    if later {
                        confirmsEdit = true
                    } else {
                        editAndResend(confirmedLaterTurns: false)
                    }
                } label: {
                    Label(AppLocalization.string("Edit and resend", table: .chat), systemImage: "pencil")
                }
                .disabled(rowState.isBusy || rowState.isOffline || !rowState.canQuoteIntoComposer)
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(.footnote.weight(.semibold))
                // A full-size tap target in the footer, as Copy's.
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .padding(-6)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(AppLocalization.string("More"))
        .accessibilityIdentifier("chat.messageMoreMenu")
        .confirmationDialog(
            AppLocalization.string("Edit and resend this message?", table: .chat),
            isPresented: $confirmsEdit,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Edit and resend", table: .chat), role: .destructive) {
                editAndResend(confirmedLaterTurns: true)
            }
        } message: {
            Text(AppLocalization.string("Your later messages and the replies to them leave the chat, and this one goes back in the composer to change and send again.", table: .chat))
        }
    }

    private func editAndResend(confirmedLaterTurns: Bool) {
        Haptics.medium()
        Task { await appState.editAndResend(message, confirmedLaterTurns: confirmedLaterTurns) }
    }
}

/// A message steered into a running turn (issue #337). Right-aligned like
/// the user's own bubble, but a lighter outlined surface with the steering
/// glyph, so it reads as guidance delivered mid-turn rather than a new prompt.
/// A row Hermes joined from several messages added to a turn at once: each
/// note of Conduit's as its card, the user's own words as their steer.
struct JoinedNotesRow: View {
    let message: ChatMessage
    let pieces: [WorkstreamBrief.Piece]
    let agentName: String
    @Environment(\.chatRowsKeptChat) private var keptChat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(pieces) { piece in
                if let brief = piece.card {
                    // Each opens on its own.
                    WorkstreamBriefCard(brief: brief, timestamp: message.timestamp,
                                        disclosureID: "\(message.id)-part\(piece.id)", rowID: message.id)
                } else {
                    // Beside a chat a steer is view-only; the cards' taps
                    // don't reach its links there either.
                    SteerBubble(message: saying(piece.words))
                        .allowsHitTesting(keptChat == nil)
                }
            }
            if !message.reactions.isEmpty {
                MessageReactionChips(reactions: message.reactions, agentName: agentName)
            }
        }
    }

    private func saying(_ words: String) -> ChatMessage {
        var own = message
        own.content = words
        own.rawContent = nil
        own.attachments = nil
        return own
    }
}

struct SteerBubble: View {
    let message: ChatMessage
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 4) {
                SteerMessageContent(
                    message: message,
                    sizeCategory: sizeCategory,
                    chatTextSize: chatTextSize
                )
                .equatable()

                MessageTimestampLabel(timestamp: message.timestamp)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

/// The user's message of a turn the model's safety filter refused (Hermes'
/// `content_refused` row): their words greyed in a dashed card with a line
/// saying what happened. Hermes took the turn out of the model's context,
/// so there is nothing to edit, resend or retry: the row has no controls,
/// and its words can still be selected and copied.
struct ContentRefusedBubble: View {
    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 4) {
                ContentRefusedMessageContent(
                    message: message,
                    gatewayResolver: gatewayResolver,
                    sizeCategory: sizeCategory,
                    chatTextSize: chatTextSize
                )
                .equatable()

                MessageTimestampLabel(timestamp: message.timestamp)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

/// Settled refused-row content, behind the same Equatable gate as
/// UserMessageContent so streaming publishes cannot re-evaluate it.
struct ContentRefusedMessageContent: View, Equatable {
    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// Explicit Dynamic Type input — see SettledAssistantMessageContent.
    let sizeCategory: ContentSizeCategory
    /// Explicit chat text-size input — see UserMessageContent.
    let chatTextSize: ChatTextAppearance
    /// In a chat kept beside, only the message's files take taps.
    @Environment(\.chatRowsKeptChat) private var keptChat

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.gatewayResolver === rhs.gatewayResolver
            && lhs.sizeCategory == rhs.sizeCategory
            && lhs.chatTextSize == rhs.chatTextSize
    }

    /// What the row says under the user's words. Conduit's own words, in
    /// the app's language, not the English notice Hermes stores on the row.
    static var notice: String {
        AppLocalization.string("The model's safety filter refused this message. Try asking another way.", table: .chat)
    }

    var body: some View {
        let words = QuotedMessage.ownWords(of: message.content)
        VStack(alignment: .leading, spacing: 8) {
            if words.contains(where: { !$0.isWhitespace }) {
                MarkdownText(source: words)
                    .environment(\.markdownTapsCardsOnly, keptChat != nil)
                    .opacity(0.6)
            }
            // The pictures and files it held, as a sent message shows them.
            UserAttachmentPreviews(message: message, gatewayResolver: gatewayResolver, onAccent: false)
                .opacity(0.6)
            Label {
                Text(Self.notice)
            } icon: {
                Image(systemName: "exclamationmark.shield")
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .overlay {
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(words.isEmpty
            ? AppLocalization.string("The model's safety filter refused this message. Try asking another way.", table: .chat)
            : AppLocalization.string("Refused by the model's safety filter: \(words)", table: .chat))
    }
}

/// Settled steer-row content, behind the same Equatable gate as
/// UserMessageContent so streaming publishes cannot re-evaluate it.
struct SteerMessageContent: View, Equatable {
    let message: ChatMessage
    /// Explicit Dynamic Type input — see SettledAssistantMessageContent.
    let sizeCategory: ContentSizeCategory
    /// Explicit chat text-size input — see UserMessageContent.
    let chatTextSize: ChatTextAppearance

    /// One line of the reply's body text, for the icon's box.
    private var bodyLineHeight: CGFloat {
        ChatTypography.font(for: .body, appearance: chatTextSize, environmentCategory: sizeCategory).lineHeight
    }

    var body: some View {
        let reply = ReplyQuoteEnvelope.parse(message.content)
        let parts = QuotedPartsEnvelope.parse(message.content)
        // Markdown draws in UIKit text views, which give SwiftUI no text
        // baseline: top-align the icon in a box one body line tall.
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: BusyInputMode.steer.symbol)
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.conduitAura)
                .frame(height: bodyLineHeight)
                .accessibilityHidden(true)
            if let parts {
                VStack(alignment: .leading, spacing: 8) {
                    QuotedPartsCards(parts: parts.parts, onAccentSurface: false, quotedIn: message.id)
                    MarkdownText(source: parts.message)
                }
            } else if let reply {
                VStack(alignment: .leading, spacing: 8) {
                    ReplyReferenceQuoteCard(quote: reply.quote, onAccentSurface: false, quotedIn: message.id)
                    MarkdownText(source: reply.message)
                }
            } else {
                MarkdownText(source: message.content)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background(
            Color.conduitAura.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 21, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .strokeBorder(Color.conduitAura.opacity(0.32), lineWidth: 1)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AppLocalization.string("Steered: \(QuotedMessage.ownWords(of: message.content))", table: .chat))
    }
}

/// Settled user-row content: Markdown plus attachment previews. Equatable
/// over the message and the stable gateway resolver so streaming publishes
/// cannot re-evaluate it (same contract as
/// SettledAssistantMessageContent). Internal (not private) so the gate
/// contract is directly testable.
struct UserMessageContent: View, Equatable {
    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// Explicit Dynamic Type input — see SettledAssistantMessageContent.
    let sizeCategory: ContentSizeCategory
    /// Explicit chat text-size input (issue #85): a preference change must
    /// re-open the gate and re-render, while ordinary streaming publishes —
    /// which leave both explicit inputs equal — keep the isolation.
    let chatTextSize: ChatTextAppearance
    /// In a chat kept beside, only the message's files take taps: a quote's
    /// card goes to its reply in the chat on screen.
    @Environment(\.chatRowsKeptChat) private var keptChat

    static func == (lhs: Self, rhs: Self) -> Bool {
        // One comparison expression for every configuration — see
        // SettledAssistantMessageContent.== for why the DEBUG recording below
        // must never be a second copy of the field list.
        let equal = lhs.message == rhs.message
            && lhs.gatewayResolver === rhs.gatewayResolver
            && lhs.sizeCategory == rhs.sizeCategory
            && lhs.chatTextSize == rhs.chatTextSize
        #if DEBUG
        if !equal {
            var fields: [String] = []
            if lhs.message != rhs.message { fields.append("message") }
            if lhs.gatewayResolver !== rhs.gatewayResolver { fields.append("gatewayResolver") }
            if lhs.sizeCategory != rhs.sizeCategory { fields.append("sizeCategory") }
            if lhs.chatTextSize != rhs.chatTextSize { fields.append("chatTextSize") }
            TranscriptPerf.noteGateReopen(component: "UserMessageContent", fields: fields)
        }
        #endif
        return equal
    }

    private var attachmentViews: some View {
        UserAttachmentPreviews(message: message, gatewayResolver: gatewayResolver)
    }

    var body: some View {
        // A message that quoted a whole reply (#385) shows a compact
        // "Replying to" card instead of the full quote.
        // Several quotes, or one with a comment (desktop issue 1672), show
        // a numbered card for each.
        let parts = QuotedPartsEnvelope.parse(message.content)
        let reply = parts == nil ? ReplyQuoteEnvelope.parse(message.content) : nil
        let text = parts?.message ?? reply?.message ?? message.content
        // A voice message: the recording, then what was said.
        let voice = VoiceMessage.parse(text)
        VStack(alignment: .leading, spacing: 9) {
            // In a chat kept beside there's no jump, so a card is only words.
            if let parts {
                QuotedPartsCards(parts: parts.parts, quotedIn: message.id)
            } else if let reply {
                ReplyReferenceQuoteCard(quote: reply.quote, quotedIn: message.id)
            }

            if let voice {
                attachmentViews
                if !voice.transcript.isEmpty {
                    HugsIdealWidth {
                        Text(verbatim: voice.transcript)
                            .scaledFont(.subheadline)
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityLabel(AppLocalization.string("Transcript: \(voice.transcript)"))
                }
            } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // The text fills the column for its own layout; a sent
                // bubble fits a short message instead.
                HugsIdealWidth {
                    MarkdownText(source: text, foregroundStyle: .white, usesAccentSurface: true)
                }
                .environment(\.markdownTapsCardsOnly, keptChat != nil)
            }

            if voice == nil {
                attachmentViews
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 11)
        .background {
            // The shadow is the bubble shape's own. Cast by the whole bubble,
            // it was worked out again from the text's UIKit views on every
            // frame the chat scrolled.
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.conduitUserBubble, .conduitUserBubbleShade],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: Color.conduitAccent.opacity(0.16), radius: 14, y: 6)
        }
        .background { if SentBubbleMark.isLocal(message.id) { SentBubbleMark() } }
        .overlay {
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
        }
        .textSelection(.enabled)
    }
}

/// A sent message's pictures and files: one picture shows whole; two or
/// more go side by side as tiles (issue 1801), then the files. The user
/// bubble draws them on the accent, a refused message's card off it.
struct UserAttachmentPreviews: View {
    let message: ChatMessage
    let gatewayResolver: GatewayMediaDataURLResolver?
    var onAccent = true

    var body: some View {
        if let attachments = message.attachments {
            let pictures = attachments.filter { $0.kind == .image }
            if pictures.count > 1 {
                let shown = PictureGrid.shownCount(pictures.count)
                let more = PictureGrid.moreCount(total: pictures.count)
                PictureGridLayout {
                    ForEach(Array(pictures.prefix(shown).enumerated()), id: \.element.id) { index, picture in
                        UserImageAttachmentPreview(attachment: picture, gatewayResolver: gatewayResolver, isTile: true, onAccent: onAccent,
                                                   opensGrid: more != nil && index == shown - 1)
                            .modifier(PictureGridMoreBadge(more: index == shown - 1 ? more : nil))
                    }
                }
                .pictureMosaicClip()
            }
            ForEach(attachments) { attachment in
                if attachment.kind == .image {
                    if pictures.count == 1 {
                        UserImageAttachmentPreview(attachment: attachment, gatewayResolver: gatewayResolver, onAccent: onAccent)
                    }
                } else {
                    UserDocumentAttachmentChip(attachment: attachment, gatewayResolver: gatewayResolver, onAccent: onAccent)
                }
            }
        }
    }
}

/// Offers its content no more width than the content would take
/// unbounded: a view that fills whatever it's offered, as Markdown text
/// does, takes only its natural width when that is narrower.
struct HugsIdealWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(contentProposal(proposal, content: content))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }

    private func contentProposal(_ proposal: ProposedViewSize, content: LayoutSubview) -> ProposedViewSize {
        guard let width = proposal.width, width.isFinite else { return proposal }
        let ideal = content.sizeThatFits(.unspecified).width
        return ProposedViewSize(width: min(width, ideal), height: proposal.height)
    }
}

/// A message's picture: the chat's sent pictures, and a group room's
/// (GroupMessageFiles), which reads them from the room's files.
struct UserImageAttachmentPreview: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let attachment: Attachment
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// A square tile of a message's picture grid, filling the size it is
    /// proposed, instead of the picture at its own shape (issue 1801).
    var isTile = false
    /// On the user's accent bubble; a room member's plain bubble isn't.
    var onAccent = true
    /// The mosaic's "+N" tile: a tap opens the viewer's grid of every
    /// picture there, not only the picture (desktop issue 1161).
    var opensGrid = false
    /// A picture that won't load shows its file name, not only "Image
    /// unavailable": a room's message has no other place naming it.
    var namesUnavailable = false
    @State private var gatewayImage: UIImage?
    /// The cache key `gatewayImage` was loaded for, so a reused view never
    /// shows the picture it held before.
    @State private var gatewayImageKey: String?
    /// The chat's pictures, which the viewer pages through.
    @Environment(\.imageGallery) private var imageGallery
    /// In a chat kept beside, the picture is that chat's, not the open chat's.
    @Environment(\.chatRowsKeptChat) private var keptChat
    /// The cache key a load from Hermes failed for.
    @State private var gatewayFailedKey: String?
    @State private var localPreview: UIImage?
    @State private var localPreviewPath: String?
    @State private var localPreviewFailedPath: String?

    /// Cache-only lookup (no decode) so a hit renders on the first frame.
    /// Misses are filled asynchronously — see the `.task` in `body`.
    private var cachedLocalImage: UIImage? {
        guard let key = memoryCacheKey else { return nil }
        return TranscriptPictureMemory.previews.object(forKey: key as NSString)
    }

    /// Which picture the row loads.
    private var loadIdentity: String {
        "\(attachment.uri)|\(inlineImageIdentity)|\(gatewayResolver?.imageCacheKey(for: attachment) ?? "")"
    }

    /// The photo's own path when it is on this device, else where a picture
    /// from Hermes is kept on the phone.
    private var memoryCacheKey: String? {
        localFileURL?.path ?? gatewayResolver?.imageCacheKey(for: attachment)
    }

    /// The decoded preview, gated on the path it was decoded for so a stale
    /// value can't leak in if SwiftUI ever reuses this view identity for a
    /// different `attachment.uri`. Today that can't happen — `Attachment` is
    /// `Identifiable` so each id gets fresh `@State`, and uris are immutable —
    /// but this makes the invariant non-load-bearing rather than relying on it.
    private var currentLocalPreview: UIImage? {
        guard localPreviewPath == localFileURL?.path else { return nil }
        return localPreview
    }

    /// True only for a failed load of the *current* picture from Hermes.
    private var gatewayLoadFailed: Bool {
        gatewayFailedKey != nil && gatewayFailedKey == gatewayResolver?.imageCacheKey(for: attachment)
    }

    /// True only for a decode failure of the *current* path.
    private var localPreviewFailed: Bool {
        localPreviewFailedPath == localFileURL?.path
    }

    /// Decodes `url` as a thumbnail sized for the 224pt attachment preview
    /// (~3× retina on the long edge). `nonisolated` makes explicit that this is
    /// pure CoreGraphics and safe to call off the MainActor — which is how the
    /// `.task` below invokes it, so a large photo can't hitch scrolling on a
    /// cache miss. `ShouldCache` is false because the resulting `UIImage` is
    /// already retained by our cache; the default `true` would double-buffer
    /// the decoded bitmap inside ImageIO. Note: the detached caller returns a
    /// non-Sendable `UIImage` across the task boundary — fine under the
    /// project's Swift 5 mode, but it would need a Sendable box if strict
    /// concurrency is ever enabled.
    private nonisolated static func downsampledPreview(url: URL) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: CGFloat(800)
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail)
    }

    private var localFileURL: URL? {
        // A picture known only by its place inside its message has no path.
        guard !attachment.uri.isEmpty else { return nil }
        if let url = URL(string: attachment.uri), url.isFileURL { return url }
        let url = URL(fileURLWithPath: attachment.uri)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var body: some View {
        Group {
            if isTile {
                tileContent
            } else if let image = cachedLocalImage ?? currentLocalPreview ?? currentGatewayImage {
                imagePreview(image)
            } else if loadsFromHermes && localFileURL == nil && !gatewayLoadFailed {
                placeholder
                    .modifier(PictureMenu(description: attachment.imageDescription))
                    .modifier(OptionalAccessibilityHint(hint: attachment.imageDescription))
            } else if localFileURL != nil && !localPreviewFailed {
                // Local file decoding off-main on a cache miss.
                placeholder
                    .modifier(PictureMenu(description: attachment.imageDescription))
                    .modifier(OptionalAccessibilityHint(hint: attachment.imageDescription))
            } else {
                let failed = gatewayLoadFailed || localPreviewFailed
                let named = failed && namesUnavailable && !attachment.name.isEmpty
                Label(
                    named ? attachment.name
                        : failed ? AppLocalization.string("Image unavailable", table: .chat) : AppLocalization.string("Image attached", table: .chat),
                    systemImage: failed ? "photo.badge.exclamationmark" : "photo"
                )
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityLabel(Text(verbatim: named
                    ? "\(AppLocalization.string("Image unavailable", table: .chat)): \(attachment.name)"
                    : failed ? AppLocalization.string("Image unavailable", table: .chat) : AppLocalization.string("Image attached", table: .chat)))
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(onAccent ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(chipFill, in: Capsule())
                .modifier(PictureMenu(description: attachment.imageDescription))
                .modifier(OptionalAccessibilityHint(hint: attachment.imageDescription))
            }
        }
        .task(id: loadIdentity) {
            // Local file: cache hits show in `body` on the first frame via
            // `cachedLocalImage` (#1238). Misses decode off the MainActor so
            // a large photo can't hitch scrolling.
            if let url = localFileURL {
                guard currentLocalPreview == nil, cachedLocalImage == nil else { return }
                let generation = TranscriptImageCache.generation
                let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    Self.downsampledPreview(url: url)
                }.value
                guard !Task.isCancelled else { return }
                guard let image else {
                    let path = url.path
                    // Its label shows already when the task restarts as
                    // the row comes back.
                    if localPreviewFailedPath != path {
                        localPreviewFailedPath = path
                    }
                    return
                }
                if generation == TranscriptImageCache.generation {
                    TranscriptPictureMemory.previews.setObject(image, forKey: url.path as NSString, cost: TranscriptPictureMemory.bitmapCost(of: image))
                    TranscriptPictureMemory.rememberSize(image.size, for: url.path)
                }
                localPreview = image
                localPreviewPath = url.path
                // A picture from Hermes. The local-file branch returns above,
                // so a local URI never reaches here — which also removes the
                // old `localImage == nil` check that decoded local files on
                // the MainActor before short-circuiting.
            } else if loadsFromHermes, let gatewayResolver,
                      let cacheKey = gatewayResolver.imageCacheKey(for: attachment) {
                // Held by the view too, so the picture stays when the
                // shared cache evicts it while this row is on screen.
                if let cached = cachedLocalImage {
                    place(cached, as: cacheKey, generation: TranscriptImageCache.generation)
                    return
                }
                // One that failed keeps its label while it loads again.
                gatewayImage = nil
                // Kept on the phone from an earlier load (#652). Read
                // first: after a sign-out it shows, but isn't remembered.
                let keptGeneration = TranscriptImageCache.generation
                if let image = await Self.keptPreview(for: cacheKey) {
                    guard !Task.isCancelled else { return }
                    place(image, as: cacheKey, generation: keptGeneration)
                    return
                }
                guard !Task.isCancelled else { return }
                // Read first: a sign-out during the fetch keeps it off the phone.
                let generation = TranscriptImageCache.generation
                let dataURL = await gatewayResolver.sentPictureDataURL(attachment, keptChat: keptChat)
                guard !Task.isCancelled else { return }
                guard let dataURL, let image = await Self.keep(dataURL, as: cacheKey, generation: generation) else {
                    if gatewayFailedKey != cacheKey {
                        gatewayFailedKey = cacheKey
                    }
                    return
                }
                guard !Task.isCancelled else { return }
                place(image, as: cacheKey, generation: generation)
            }
        }
    }

    /// Puts a picture from Hermes in the row, remembering it. After a
    /// sign-out it shows, but isn't remembered.
    private func place(_ image: UIImage, as key: String, generation: Int) {
        if generation == TranscriptImageCache.generation {
            remember(image, as: key)
        } else {
            gatewayImage = image
            gatewayImageKey = key
        }
    }

    private func remember(_ image: UIImage, as key: String) {
        TranscriptPictureMemory.previews.setObject(image, forKey: key as NSString, cost: TranscriptPictureMemory.bitmapCost(of: image))
        TranscriptPictureMemory.rememberSize(image.size, for: key)
        gatewayImage = image
        gatewayImageKey = key
    }

    private var currentGatewayImage: UIImage? {
        guard let gatewayImageKey, gatewayImageKey == memoryCacheKey else { return nil }
        return gatewayImage
    }

    /// Which picture inside its message this is, so a message that later
    /// gains the way back to its pictures loads them again.
    private var inlineImageIdentity: String {
        attachment.inlineImage.map { "\($0.profile)/\($0.sessionId)/\($0.rowId)/\($0.index)" } ?? ""
    }

    /// The picture kept on the phone under `key`, decoded off the
    /// MainActor at preview size.
    private static func keptPreview(for key: String) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            TranscriptImageCache.cachedFile(for: key, touch: true).flatMap { Self.downsampledPreview(url: $0) }
        }.value
    }

    /// Keeps the picture in `dataURL` on the phone and decodes it at
    /// preview size, both off the MainActor. A failed write still shows it.
    private static func keep(_ dataURL: String, as key: String, generation: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            if let file = TranscriptImageCache.store(dataURL: dataURL, for: key, generation: generation) {
                return Self.downsampledPreview(url: file)
            }
            return DataURLLimits.decodeBase64DataURL(dataURL, prefix: "data:image/").flatMap { UIImage(data: $0) }
        }.value
    }

    /// The picture's size when it's known before it loads (remembered when
    /// it last loaded, on this launch or an earlier one). A row scrolled
    /// back into view then takes its final height at once instead of
    /// growing from the loading line (#1238).
    private var reservedSize: CGSize? {
        memoryCacheKey.flatMap(TranscriptPictureMemory.size(for:))
    }

    /// At the reserved size when it's known, so the row doesn't change
    /// height when the picture arrives.
    @ViewBuilder private var placeholder: some View {
        if let size = reservedSize {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(chipFill)
                .frame(width: 224, height: previewHeight(for: size))
                .overlay { ProgressView().tint(onAccent ? .white : nil) }
                .accessibilityElement()
                .accessibilityLabel(Text("Loading image…"))
        } else {
            loadingPlaceholder
        }
    }

    private var loadingPlaceholder: some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(onAccent ? .white : nil)
            Text("Loading image…")
        }
        .scaledFont(.caption.weight(.medium))
        .foregroundStyle(onAccent ? Color.white : Color.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(chipFill, in: Capsule())
    }

    private var chipFill: Color {
        onAccent ? Color.white.opacity(0.13) : Color.primary.opacity(0.05)
    }

    /// Fetched through Hermes: by its server file, or as the copy stored
    /// inside its message.
    private var loadsFromHermes: Bool {
        AppState.namesHostFile(attachment.uri) || attachment.inlineImage != nil
    }

    /// The tile: the picture cropped to its square, else its place with a
    /// spinner while it loads or a symbol when it won't. Every state takes
    /// the same square, so the row never changes height as it loads.
    @ViewBuilder private var tileContent: some View {
        if let image = cachedLocalImage ?? currentLocalPreview ?? currentGatewayImage {
            PictureTileImage(image: image, onAccent: onAccent)
                .opensMediaPreview { openPreview(showing: image) }
                .modifier(PictureMenu(copy: { copyPicture(showing: image) }, description: attachment.imageDescription))
                .accessibilityLabel("Attached image: \(attachment.imageDescription ?? attachment.name)")
                .accessibilityAddTraits(.isImage)
        } else {
            // `localPreviewFailed` compares paths, so without a local file
            // it would say a picture from Hermes still loading had failed.
            let failed = gatewayLoadFailed || (localFileURL != nil && localPreviewFailed)
            let loading = !failed && (loadsFromHermes || localFileURL != nil)
            // A tile still loading, or one that won't, opens the viewer too:
            // the viewer fetches the picture itself, and the "+N" tile is
            // the only way to the pictures without a tile.
            // One element first, so VoiceOver keeps the tap's button trait.
            PictureTilePlaceholder(state: loading ? .loading : failed ? .unavailable : .attached, onAccent: onAccent)
                .accessibilityElement()
                .accessibilityLabel(
                    loading ? AppLocalization.string("Loading image…")
                        : failed ? AppLocalization.string("Image unavailable", table: .chat) : AppLocalization.string("Image attached", table: .chat)
                )
                .opensMediaPreview { openPreview(showing: nil) }
                .modifier(PictureMenu(description: attachment.imageDescription))
                .modifier(OptionalAccessibilityHint(hint: attachment.imageDescription))
        }
    }

    private func imagePreview(_ image: UIImage) -> some View {
        Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 224, height: previewHeight(for: image.size))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(onAccent ? Color.white.opacity(0.22) : Color.primary.opacity(0.08), lineWidth: 1)
                }
                .opensMediaPreview { openPreview(showing: image) }
                .modifier(PictureMenu(copy: { copyPicture(showing: image) }, description: attachment.imageDescription))
                .accessibilityLabel("Attached image: \(attachment.imageDescription ?? attachment.name)")
                .accessibilityAddTraits(.isImage)
    }

    /// Opens the full-resolution original among the chat's pictures: the
    /// local file when the photo is still on this device, otherwise the
    /// bytes re-fetched from Hermes, with the row's copy shown meanwhile.
    /// The row keeps only the downsampled/decoded image, never the original
    /// bytes, so an image-heavy transcript doesn't pin them all in memory.
    private func openPreview(showing image: UIImage?) {
        guard let item = ImageGalleryItem.attachment(attachment, resolver: gatewayResolver, keptChat: keptChat) else { return }
        ImageGallery.open(item, in: imageGallery, placeholder: image, showsGrid: opensGrid)
    }

    /// Copies the original from its long-press menu, else the row's copy.
    private func copyPicture(showing image: UIImage) {
        PictureClipboard.copy(ImageGalleryItem.attachment(attachment, resolver: gatewayResolver, keptChat: keptChat), shown: image)
    }

    private func previewHeight(for size: CGSize) -> CGFloat {
        guard size.width > 0 else { return 168 }
        return min(260, max(120, 224 * size.height / size.width))
    }

}

/// The name a previewed attachment is saved/shared under: the display name,
/// borrowing the stored path's extension when the name has none so the
/// share sheet and Quick Look still recognize the type.
enum AttachmentPreviewFilename {
    static func make(name: String, uri: String) -> String {
        let uriName = MediaPreviewPresenter.sanitizedFilename(uri)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return uriName }
        let cleanName = MediaPreviewPresenter.sanitizedFilename(trimmed)
        let uriExtension = (uriName as NSString).pathExtension
        guard !uriExtension.isEmpty else { return cleanName }
        // The stored path's extension describes the bytes; a display name
        // that disagrees (or has none) would make Quick Look pick the wrong
        // renderer.
        let nameExtension = (cleanName as NSString).pathExtension
        if nameExtension.caseInsensitiveCompare(uriExtension) == .orderedSame { return cleanName }
        let stem = nameExtension.isEmpty ? cleanName : (cleanName as NSString).deletingPathExtension
        return MediaPreviewPresenter.truncatedFilename("\(stem).\(uriExtension)")
    }
}

/// A message's file that isn't a picture: opens in Quick Look, a long paste
/// in a page to read and copy (issue 5111), and audio plays in place. A
/// chat's sent files, and a group room's (GroupMessageFiles), read from the
/// room's files.
struct UserDocumentAttachmentChip: View {
    let attachment: Attachment
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// On the user's accent bubble; a room member's plain bubble isn't.
    var onAccent = true
    @State private var loading = false
    @State private var failed = false
    @State private var tooLarge = false
    @State private var openTask: Task<Void, Never>?
    @State private var paste: SentPaste?
    /// A sent CSV or TSV file, read as a table.
    @State private var table: MarkdownDocument?
    /// In a chat kept beside, the file is that chat's, not the open chat's.
    @Environment(\.chatRowsKeptChat) private var keptChat

    private struct SentPaste: Identifiable {
        let id = UUID()
        let text: String
    }

    private enum OpenOutcome {
        case presented
        case tooLarge
        case failed
    }

    private var localFileURL: URL? {
        if let url = URL(string: attachment.uri), url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        let url = URL(fileURLWithPath: attachment.uri)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private var isHostFile: Bool { AppState.namesHostFile(attachment.uri) }

    private var isPastedText: Bool { PastedText.isPastedText(attachment) }

    private var previewName: String { AttachmentPreviewFilename.make(name: attachment.name, uri: attachment.uri) }

    /// Audio the user attached plays in place, like the agent's (#439).
    private var isAudio: Bool {
        GatewayMediaKind(path: attachment.name) == .audio || GatewayMediaKind(path: attachment.uri) == .audio
    }

    var body: some View {
        Group {
            if isAudio {
                InlineAudioClipView(
                    id: isHostFile ? gatewayResolver?.clipID(attachment.uri, in: attachment.id) ?? "attachment:\(attachment.uri)"
                        : "attachment:\(attachment.uri)",
                    // A recorded voice message, not a file the user picked.
                    name: VoiceMessage.isVoiceMessageFile(attachment.name)
                        ? AppLocalization.string("Voice message")
                        : attachment.name,
                    filename: AttachmentPreviewFilename.make(name: attachment.name, uri: attachment.uri),
                    style: onAccent ? .bubble : .card,
                    opening: loading,
                    openFailed: failed,
                    openTooLarge: tooLarge,
                    load: loadAudio,
                    openFull: open
                )
            } else {
                chip
            }
        }
        .onDisappear {
            openTask?.cancel()
            openTask = nil
            loading = false
        }
        .sheet(item: $paste) { SentPastedTextSheet(text: $0.text) }
        .sheet(item: $table) { MarkdownDocumentSheet(document: $0) }
    }

    private var chip: some View {
        HStack(spacing: 6) {
            Label(AttachmentTypePolicy.displayName(for: attachment), systemImage: AttachmentTypePolicy.symbolName(for: attachment))
                .lineLimit(1)
            if loading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(onAccent ? .white : nil)
            } else if failed {
                // The file couldn't be read (gone from the host, too large,
                // or refused): say so rather than leave a tap that does nothing.
                Image(systemName: "exclamationmark.circle")
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(loading
            ? AppLocalization.string("Loading \(AttachmentTypePolicy.displayName(for: attachment))…")
            : failed
            ? AppLocalization.string("\(AttachmentTypePolicy.displayName(for: attachment)) unavailable", table: .chat)
            : AttachmentTypePolicy.displayName(for: attachment))
        .scaledFont(.caption.weight(.medium))
        .foregroundStyle(onAccent ? Color.white : Color.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(onAccent ? Color.white.opacity(0.13) : Color.primary.opacity(0.05), in: Capsule())
        // A tap on a file that couldn't be read asks again.
        .opensMediaPreview(open, hint: failed ? Text("Try again") : nil)
    }

    /// The clip's bytes: the local file while it is still on this device,
    /// otherwise fetched from Hermes. Read and decoded off the main actor.
    private func loadAudio() async -> ChatAudioClipPlayer.LoadResult {
        if let localFileURL {
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: localFileURL, options: .mappedIfSafe)
            }.value
            return data.map(ChatAudioClipPlayer.LoadResult.loaded) ?? .unavailable
        }
        guard isHostFile, let gatewayResolver else { return .unavailable }
        for path in await gatewayResolver.hostPaths(ofSentFile: attachment.uri, keptChat: keptChat) {
            switch await gatewayResolver.file(for: path, maxBytes: DashboardFileDownloadLimits.maxInlineAudioBytes) {
            case .downloaded(let download):
                let data = await Task.detached(priority: .userInitiated) {
                    defer { MediaPreviewPresenter.removeDirectory(download.directory) }
                    return try? Data(contentsOf: download.file)
                }.value
                return data.map(ChatAudioClipPlayer.LoadResult.loaded) ?? .unavailable
            case .tooLarge:
                return .tooLarge
            case .unavailable:
                break
            }
            guard !Task.isCancelled else { return .unavailable }
            guard let dataURL = await gatewayResolver.dataURL(for: path) else { continue }
            guard !Task.isCancelled else { return .unavailable }
            let data = await Task.detached(priority: .userInitiated) {
                DataURLLimits.decodeBase64DataURL(dataURL)
            }.value
            return data.map(ChatAudioClipPlayer.LoadResult.loaded) ?? .unavailable
        }
        return .unavailable
    }

    private func open() {
        if let localFileURL, !DelimitedTable.names(previewName),
           !(isPastedText && PastedText.opensAsText(fileAt: localFileURL)) {
            tooLarge = false
            failed = !MediaPreviewPresenter.shared.present(fileURL: localFileURL, title: AttachmentTypePolicy.displayName(for: attachment))
            return
        }
        guard !loading else { return }
        loading = true
        failed = false
        tooLarge = false
        // Cancelled on disappear, so a slow fetch can't pop a preview over
        // whatever screen the user moved on to.
        openTask = Task {
            let outcome = await fetchAndPresent()
            guard !Task.isCancelled else { return }
            loading = false
            tooLarge = outcome == .tooLarge
            // The copy here is gone, or the host couldn't give it: said on
            // the chip, never a tap that does nothing.
            failed = outcome != .presented
        }
    }

    private func fetchAndPresent() async -> OpenOutcome {
        if let localFileURL {
            if isPastedText, PastedText.opensAsText(fileAt: localFileURL) { return await presentPaste(fileAt: localFileURL) }
            if await presentTable(fileAt: localFileURL) { return .presented }
            guard !Task.isCancelled else { return .failed }
            return MediaPreviewPresenter.shared.present(
                fileURL: localFileURL, title: AttachmentTypePolicy.displayName(for: attachment)
            ) ? .presented : .failed
        }
        guard isHostFile, let gatewayResolver else { return .failed }
        for path in await gatewayResolver.hostPaths(ofSentFile: attachment.uri, keptChat: keptChat) {
            guard !Task.isCancelled else { return .failed }
            // A video or a sound plays as it arrives, never downloaded whole first.
            if await gatewayResolver.openStreamed(path, title: AttachmentTypePolicy.displayName(for: attachment)) {
                return .presented
            }
            guard !Task.isCancelled else { return .failed }
            switch await gatewayResolver.file(for: path) {
            case .downloaded(let download):
                guard !Task.isCancelled else {
                    MediaPreviewPresenter.removeDirectory(download.directory)
                    return .failed
                }
                if isPastedText, PastedText.opensAsText(fileAt: download.file) {
                    let outcome = await presentPaste(fileAt: download.file)
                    MediaPreviewPresenter.removeDirectory(download.directory)
                    return outcome
                }
                let isTable = await presentTable(fileAt: download.file)
                guard !isTable, !Task.isCancelled else {
                    MediaPreviewPresenter.removeDirectory(download.directory)
                    return isTable ? .presented : .failed
                }
                return MediaPreviewPresenter.shared.present(downloaded: download) ? .presented : .failed
            case .tooLarge:
                return .tooLarge
            case .unavailable:
                break
            }
            guard !Task.isCancelled else { return .failed }
            guard let dataURL = await gatewayResolver.dataURL(for: path) else { continue }
            guard !Task.isCancelled else { return .failed }
            if isPastedText, dataURL.utf8.count * 3 / 4 <= PastedText.maxReadableBytes {
                return presentPaste(await Task.detached(priority: .userInitiated) {
                    DataURLLimits.decodeBase64DataURL(dataURL).map { String(decoding: $0, as: UTF8.self) }
                }.value)
            }
            if let read = await DelimitedDocument.read(
                dataURL: dataURL, name: AttachmentTypePolicy.displayName(for: attachment), filename: previewName
            ) {
                table = read
                return .presented
            }
            guard !Task.isCancelled else { return .failed }
            return await MediaPreviewPresenter.shared.present(dataURL: dataURL, filename: previewName) ? .presented : .failed
        }
        return .failed
    }

    /// Opens a CSV or TSV file as a table; false leaves it to Quick Look.
    private func presentTable(fileAt url: URL) async -> Bool {
        guard let read = await DelimitedDocument.read(
            fileAt: url, name: AttachmentTypePolicy.displayName(for: attachment), filename: previewName
        ) else { return false }
        table = read
        return true
    }

    private func presentPaste(fileAt url: URL) async -> OpenOutcome {
        presentPaste(await Task.detached(priority: .userInitiated) {
            (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
        }.value)
    }

    private func presentPaste(_ text: String?) -> OpenOutcome {
        guard let text, !Task.isCancelled else { return .failed }
        paste = SentPaste(text: text)
        return .presented
    }
}

/// The settled half of an assistant row: identity header, Markdown body,
/// and code block. Equatable over immutable message presentation inputs so
/// a streaming publish re-creating this view is a no-op (`.equatable()`
/// skips body evaluation when inputs compare equal). Dynamic Type changes
/// still invalidate through the `\.sizeCategory` environment read.
struct SettledAssistantMessageContent: View, Equatable {
    let message: ChatMessage
    /// The agent this reply speaks as — the owning bot inside a Bot Chat,
    /// else the active workspace profile. One value so the gate's equality
    /// covers the whole face (name, photo, bot picture and color).
    let identity: ConversationAgentIdentity
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// Explicit Dynamic Type input (read by the shell): equality describes
    /// every visual input, so a category change re-opens the gate and
    /// re-renders with fresh fonts (the Markdown render cache keys on the
    /// content size category). Other presentation traits the subtree
    /// consumes are render-time adaptive — color scheme resolves through
    /// UIKit trait collections, layout direction through TextKit — and do
    /// not require body re-evaluation.
    let sizeCategory: ContentSizeCategory
    /// Explicit chat text-size input (issue #85): equality describes every
    /// typography input, so a preference change re-opens the gate and
    /// re-renders (the render cache keys on the chat-size identity), while
    /// unrelated streaming publishes — equal inputs — stay gated.
    let chatTextSize: ChatTextAppearance
    /// The boards this reply's ::conduit-board lines place that can be
    /// drawn now, in the lines' order (ChatRowState.placedBoards, issue
    /// 3215): the reply is cut at those lines and each board drawn between
    /// the parts. The boards themselves come from the row state.
    var placedBoards: [String] = []
    /// In a chat kept beside, only the reply's cards and files take taps.
    @Environment(\.chatRowsKeptChat) private var keptChat

    static func == (lhs: Self, rhs: Self) -> Bool {
        // ONE comparison expression for every configuration: the field list a
        // gate actually compares must never diverge between DEBUG (what the
        // tests exercise) and Release (what ships). The DEBUG-only recording
        // below observes the outcome and cannot change it.
        let equal = lhs.message == rhs.message
            && lhs.identity == rhs.identity
            && lhs.gatewayResolver === rhs.gatewayResolver
            && lhs.sizeCategory == rhs.sizeCategory
            && lhs.chatTextSize == rhs.chatTextSize
            && lhs.placedBoards == rhs.placedBoards
        #if DEBUG
        // Consultation counter: a fixture asserting "the gate reported no
        // input change" is vacuous unless the gate was reached at all, and a
        // hosting shape that re-creates the subtree without consulting the
        // comparison leaves the report list empty too.
        TranscriptPerf.note(.settledContentGateComparison)
        if !equal {
            var fields: [String] = []
            if lhs.message != rhs.message { fields.append("message") }
            if lhs.identity != rhs.identity { fields.append("identity") }
            if lhs.gatewayResolver !== rhs.gatewayResolver { fields.append("gatewayResolver") }
            if lhs.sizeCategory != rhs.sizeCategory { fields.append("sizeCategory") }
            if lhs.chatTextSize != rhs.chatTextSize { fields.append("chatTextSize") }
            if lhs.placedBoards != rhs.placedBoards { fields.append("placedBoards") }
            TranscriptPerf.noteGateReopen(component: "SettledAssistantMessageContent", fields: fields)
        }
        #endif
        return equal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Keep identity in a compact header so the actual response can use
            // the full reading column instead of inheriting the avatar indent.
            HStack(spacing: 8) {
                ConduitAgentMark(identity: identity)

                Text(identity.name)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            if !message.content.isEmpty {
                if placedBoards.isEmpty {
                    words(message.content)
                } else {
                    // Cut at the lines that place a board, each board drawn
                    // where its line was.
                    let pieces = TranscriptDirectives.pieces(in: message.content, placing: placedBoards)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                            switch piece {
                            case .text(let text):
                                words(text)
                            case .board(let id):
                                PlacedBoardView(id: id, reply: message.id)
                            }
                        }
                    }
                }
            }

            if let code = message.code {
                ChatCodeBlock(source: code)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(keptChat == nil)
                    .environment(\.markdownTapsCardsOnly, keptChat != nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The reply's words. In a chat kept beside, the cards the reply writes
    /// and its files take taps and the words around them don't.
    private func words(_ source: String) -> some View {
        markdown(source).environment(\.markdownTapsCardsOnly, keptChat != nil)
    }

    private func markdown(_ source: String) -> some View {
        MarkdownText(
            source: source,
            gatewayMediaDataURL: gatewayResolver.map { resolver in
                { path in await resolver.dataURL(for: path) }
            }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A board as the chat draws it. A live card shows only where it was last
/// brought up to date. A board this Conduit can't draw every card of shows
/// as its Markdown. `followUps`: the row's own conduit_show, whose
/// follow-ups show while nothing was sent after it.
struct ChatBoardView: View {
    let board: RichBoard
    let rowID: String
    var followUps = false
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowsKeptChat) private var keptChat
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }

    /// A kept chat's own, never the open chat's when it has none (its
    /// dashboard not connected): its cards then open and copy only.
    private var cardActions: RichCardActionContext? {
        if let keptChat { return appState.richCardActionContext(keptChat: keptChat) }
        return appState.richCardActionContext(canSend: rowState.cardsCanSend, keepsCardState: !rowState.isOffline)
    }

    private var checklistContext: RichChecklistContext? {
        if let keptChat { return appState.richChecklistContext(keptChat: keptChat) }
        return rowState.isOffline ? nil : appState.richChecklistContext
    }

    var body: some View {
        let current = RichCard.current(board.cards, row: rowID, latestLiveRows: rowState.latestLiveRows)
        VStack(alignment: .leading, spacing: 10) {
            if board.cards.isEmpty, let markdown = board.markdown {
                RichBoardMarkdown(markdown: markdown)
            } else if current.isEmpty {
                RichLiveUpdatedLine(title: board.cards.first?.title)
            } else {
                let canFloat = appState.offlineChatPresentation == nil && !rowState.isOffline
                RichCardsView(
                    cards: current,
                    tabs: board.tabs && current.count > 1,
                    floatingController: canFloat ? appState.floatingLiveCard : nil,
                    onFloatLiveCard: canFloat ? { card in appState.toggleFloatLiveCard(card) } : nil
                )
            }
            if followUps, rowID == rowState.followUpBoardRowID, !board.followUps.isEmpty {
                RichBoardFollowUps(followUps: board.followUps, composer: appState.predictive,
                                   send: { appState.requestBoardFollowUp(.send, text: $0) },
                                   edit: { appState.requestBoardFollowUp(.edit, text: $0) })
            }
        }
        // A chat kept beside (or in a window) acts on itself, through its
        // own dashboard (Eric, 2026-12-23); its rows' state carries none of
        // the open chat's.
        .environment(\.richChecklistContext, checklistContext)
        .environment(\.richChecklistInChat, true)
        // The row state carries cardTaps, so a card-taps report redraws this row.
        // An offline chat is read from no host: its cards' code keeps no
        // state there, never the open chat's.
        .environment(\.richCardActions, cardActions)
        // A far chat's diffs and review rounds are its own dashboard's, a
        // kept chat's its own.
        .environment(\.richCardHostDashboard, keptChat?.dashboardID ?? appState.richCardHostDashboard)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The board a reply's ::conduit-board line names, where the line was
/// (issue 3215): the one its turn's conduit_show row would have drawn, or
/// one the plugin kept for a call written out as text (LineBoards). Reads
/// the board from the row state, so it draws only in the chat's rows.
struct PlacedBoardView: View {
    let id: String
    let reply: String
    @Environment(\.chatRowState) private var rowState

    var body: some View {
        if let placed = rowState.placedBoard(id, reply: reply) {
            ChatBoardView(board: placed.board, rowID: placed.rowID)
        }
    }
}


/// The dynamic half of an assistant row: the copy control (quote, branch
/// and pin sit in `AssistantMessageMoreMenu`), kept small so its
/// per-publish re-evaluation is cheap.
struct AssistantMessageActions: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            copyResponse()
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .scaledFont(.subheadline.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(copied ? Color.conduitAccent : Color.secondary)
        .accessibilityLabel(copied ? AppLocalization.string("Response copied") : AppLocalization.string("Copy response"))
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            copied = false
        }
    }

    private func copyResponse() {
        let copiedTitle = AppLocalization.string("Response copied")
        UIPasteboard.general.string = message.content
        Haptics.light()
        copied = true
        // Copying says so out loud, as the same button does in a group room,
        // and a second tap keeps the checkmark up for the full moment rather
        // than letting the first tap's timer take it down.
        UIAccessibility.post(notification: .announcement, argument: copiedTitle)
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// The ⋯ at the end of a reply's row (#1147): Quote, Branch and Pin reply,
/// so the row keeps a few icons while each action stays a tap away, and
/// Show thinking while Settings > Chat's Thinking is On request.
struct AssistantMessageMoreMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    /// The thinking right above the reply (ChatThinkingReveal).
    var thinking: ChatThinkingReveal? = nil
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }

    @State private var confirmsRetry = false

    private var hasText: Bool {
        message.content.contains(where: { !$0.isWhitespace })
    }

    var body: some View {
        Menu {
            // Attaches this whole reply to the next message (#385); the
            // composer plays the haptic when the chip lands.
            Button {
                appState.replyInComposer(to: message)
            } label: {
                Label(AppLocalization.string("Quote", table: .chat), systemImage: "quote.bubble")
            }
            .disabled(!rowState.canQuoteIntoComposer || !hasText)

            if message.isAssistantReply {
                Button {
                    Haptics.medium()
                    Task { await appState.branchFromAssistantMessage(message.id) }
                } label: {
                    Label(AppLocalization.string("Branch", table: .chat), systemImage: "arrow.triangle.branch")
                }
                .disabled(rowState.isBusy || rowState.isBranchingChat || rowState.isOffline)
            }

            // The newest reply only, while it answers the last message sent:
            // /retry sends that message again (issue 1420), except on a failed
            // turn whose kind cannot benefit from retrying unchanged.
            if message.id == rowState.retryableReplyID, message.turnFailure?.offersRetry != false {
                Button {
                    if AppState.latestTurnRanTools(in: appState.messages) {
                        confirmsRetry = true
                    } else {
                        retry()
                    }
                } label: {
                    Label(AppLocalization.string("Retry"), systemImage: "arrow.clockwise")
                }
                .disabled(rowState.isBusy || rowState.isOffline || !rowState.canQuoteIntoComposer)
            }

            // The whole reply; a selection's menu pins a passage.
            if message.isAssistantReply && rowState.canPinReplies {
                let isPinned = rowState.pinnedMessageIDs.contains(message.id)
                Button {
                    Haptics.light()
                    appState.togglePinnedReply(appState.messages.first { $0.id == message.id } ?? message)
                } label: {
                    Label(
                        AppLocalization.string(isPinned ? "Unpin reply" : "Pin reply"),
                        systemImage: isPinned ? "pin.slash.fill" : "pin.fill"
                    )
                }
                .disabled(!hasText)
            }

            if let thinking {
                Button(action: thinking.toggle) {
                    Label(thinking.title, systemImage: ChatStepStyle.thinking.symbol)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(.subheadline.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(AppLocalization.string("More"))
        .accessibilityIdentifier("chat.replyMoreMenu")
        // Steps run again: a file written, a message sent, twice.
        .confirmationDialog(
            AppLocalization.string("Retry this reply?", table: .chat),
            isPresented: $confirmsRetry,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Retry")) {
                retry()
            }
        } message: {
            Text(AppLocalization.string("Steps ran for this reply, and retrying runs them again.", table: .chat))
        }
    }

    /// As typing /retry: the reply goes and your last message is sent again.
    private func retry() {
        Haptics.medium()
        Task { _ = await appState.submitComposer(text: "/retry") }
    }
}

/// A reply's ⋯ when the run above it has thinking that Settings > Chat's
/// Thinking keeps for On request: it follows the runs' toggles, so the item reads Hide thinking
/// once that thinking shows, whichever menu showed it.
private struct AssistantMessageMoreMenuWithThinking: View {
    let message: ChatMessage
    let run: ChatStepGroup
    let disclosure: ChatRowDisclosure
    @ObservedObject var toggles: ChatStepGroupToggles

    var body: some View {
        AssistantMessageMoreMenu(
            message: message,
            thinking: ChatThinkingReveal(group: run, disclosure: disclosure)
        )
    }
}

/// The read-aloud control surface. This is deliberately the ONLY part of
/// an assistant row that observes the shared read-aloud controller, so a
/// playback state transition re-renders a 44 pt button instead of every
/// response's Markdown in the transcript.
struct ReadAloudButton: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @ObservedObject var controller: MessageReadAloudController
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }

    private var isActive: Bool {
        controller.isActiveMessage(message.id)
    }

    /// Paused from the lock screen or headphones (#373): the button resumes.
    private var isPaused: Bool {
        isActive && controller.isPaused
    }

    private var unavailable: Bool {
        rowState.readAloudUnavailable || rowState.isOffline
    }

    var body: some View {
        Button {
            if isPaused {
                Haptics.light()
                controller.resume()
                return
            }
            if isActive {
                Haptics.medium()
            } else {
                Haptics.light()
            }
            appState.toggleReadAloud(message: message)
        } label: {
            Group {
                if case .preparing(let id) = controller.state, id == message.id {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: isPaused ? "play.fill" : isActive ? "stop.fill" : "speaker.wave.2")
                }
            }
            .scaledFont(.subheadline.weight(.semibold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isActive ? Color.conduitAccent : Color.secondary)
        .disabled(unavailable && !isActive)
        .opacity(unavailable && !isActive ? 0.45 : 1)
        .accessibilityLabel(
            isPaused ? AppLocalization.string("Resume reading response")
                : isActive ? AppLocalization.string("Stop reading response")
                : AppLocalization.string("Read response aloud")
        )
    }
}

/// A Bot Chat reply whose words name the bot's workstreams: each ref a
/// link to its chat. It watches the bot's work list, so a ref links once
/// the list that has it is read.
struct BotChatWorkReply: View {
    @ObservedObject var work: BotWorkStore
    let profile: String
    var dashboardID: UUID? = nil
    let message: ChatMessage
    let readAloudController: MessageReadAloudController
    let gatewayResolver: GatewayMediaDataURLResolver?
    var stepsAbove: ChatStepGroup? = nil

    var body: some View {
        let items = (work.snapshot(profile)?.items ?? []) + (work.resolvedList(profile)?.items ?? [])
        let shown = BotWorkLinks.linkingNamedRefs(message.content) { ref in
            guard let item = items.first(where: { $0.ref == ref && !$0.sessionID.isEmpty }) else { return nil }
            return ConduitAppLink.session(id: item.sessionID, profile: profile, dashboard: dashboardID?.uuidString).url
        }
        AssistantBubble(
            message: message,
            readAloudController: readAloudController,
            gatewayResolver: gatewayResolver,
            stepsAbove: stepsAbove,
            shownContent: shown == message.content ? nil : shown
        )
    }
}

/// A reply's speed and provider (ReplySpeeds), redrawn in a new App
/// Language on its own, as MessageTimestampLabel is: the bubble around it
/// redraws only when its row does.
private struct ReplyDetailsLabel: View {
    let rate: Double?
    let providers: [String]?
    @ObservedObject private var appLanguage = AppLanguageStore.shared

    var body: some View {
        if let rate {
            Text(verbatim: ReplySpeeds.label(rate))
                .scaledFont(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.leading, 4)
                .accessibilityLabel(Text(verbatim: ReplySpeeds.spokenLabel(rate)))
        }
        if let providers {
            Text(verbatim: ReplySpeeds.providerLabel(providers))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 4)
                .accessibilityLabel(Text(verbatim: ReplySpeeds.spokenProviderLabel(providers)))
        }
    }
}

struct AssistantBubble: View {
    let message: ChatMessage
    /// Held as a plain reference (not @ObservedObject): forwarding a
    /// controller instance must not subscribe this whole bubble to every
    /// read-aloud state transition. Only ReadAloudButton observes it.
    let readAloudController: MessageReadAloudController
    let gatewayResolver: GatewayMediaDataURLResolver?
    /// The run of steps above the reply, when it has thinking.
    var stepsAbove: ChatStepGroup? = nil
    /// Other words to draw (a Bot Chat reply with its work refs linked);
    /// Copy, Read Aloud and the rest keep the reply's own.
    var shownContent: String? = nil
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowDisclosure) private var disclosure
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize
    /// In a chat kept beside, only the reply's cards take taps: its
    /// reactions and actions would act on the chat on screen.
    @Environment(\.chatRowsKeptChat) private var keptChat
    @State private var showsTapback = false

    var body: some View {
        // Mirrors MessageBubble's settled-bubble counter so the dormancy
        // fixtures can prove a re-created row's body chain actually ran
        // (and therefore that the Equatable gate below was consulted)
        // instead of the update being pruned above the gate. Release
        // builds compile the note out.
        let _ = TranscriptPerf.note(.settledBubbleBody)
        let identity = rowState.agentIdentity
        VStack(alignment: .leading, spacing: 6) {
            if let failure = message.turnFailure {
                // The turn ended on an error: a card that says what failed
                // and what to do, the raw error under Details (Turn errors).
                TurnFailureCard(message: message, failure: failure)
            } else {
                SettledAssistantMessageContent(
                    message: shownContent.map(message.withContent) ?? message,
                    identity: identity,
                    gatewayResolver: gatewayResolver,
                    sizeCategory: sizeCategory,
                    chatTextSize: chatTextSize,
                    placedBoards: message.role == .assistant ? rowState.placedBoards(in: message.id) : []
                )
                .equatable()
                // Pin sits in the reply's long-press menu, not its action row
                // (#918): Pin for the selected passage, Pin reply for all of it
                // (#1147). A pinned passage's jump flashes it in this text.
                .environment(\.chatPinReplyAction, rowState.canPinReplies
                    ? ChatPinReplyAction(message: message, appState: appState)
                    : nil)
            }

            if !message.reactions.isEmpty {
                MessageReactionChips(
                    reactions: message.reactions,
                    agentName: identity.name,
                    onTap: keptChat == nil && rowState.canReact(to: message) ? { showsTapback = true } : nil
                )
            }

            HStack(spacing: 4) {
                // Pulse follows up on what Hermes promised here: opens its card.
                if let rowID = message.rowId, let card = rowState.pulseCards[rowID] {
                    PulseMessageMark { appState.openPulse(card: card) }
                        .accessibilityHidden(keptChat != nil)
                }
                // Show reply speed: how fast Hermes wrote it (ReplySpeeds).
                // Show reply speed and Show provider: how fast Hermes wrote it,
                // and who an aggregator such as OpenRouter sent it to.
                if message.isAssistantReply {
                    ReplyDetailsLabel(rate: rowState.replySpeed(for: message),
                                      providers: rowState.replyProviders(for: message))
                }
                // When it was sent, at the end of the reply where the reading
                // ends rather than above it, as under your own message
                // (issue 3855).
                MessageTimestampLabel(timestamp: message.timestamp)
                    .lineLimit(1)
                    .padding(.leading, 4)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Group {
                    if message.isAssistantReply {
                        MessageReactButton(message: message, isPresented: $showsTapback)
                    }

                    AssistantMessageActions(message: message)

                    if message.role == .assistant {
                        ReadAloudButton(message: message, controller: readAloudController)
                    }

                    if let run = stepsAbove, let disclosure, rowState.displayPreferences.offersShowThinking {
                        AssistantMessageMoreMenuWithThinking(
                            message: message,
                            run: run,
                            disclosure: disclosure,
                            toggles: disclosure.groupToggles
                        )
                    } else {
                        AssistantMessageMoreMenu(message: message)
                    }
                }
                // In a chat kept beside VoiceOver can't press them either (hit
                // testing doesn't stop it), and still reads the time.
                .accessibilityHidden(keptChat != nil)
            }
            .padding(.top, 2)
            // Keep footer glyphs fixed within their reserved button frames.
            .conduitFixedGlyph()
            .allowsHitTesting(keptChat == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - System Message (slash command output)

struct SystemBubble: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowState) private var rowState

    /// A note Conduit drew for this chat (what a command printed, a /btw or
    /// /background answer), kept on the device: it can be removed from its
    /// long-press menu (issue 3696). Hermes' own rows can't.
    private var isLocalNote: Bool { message.id.hasPrefix("slash-") }

    private var isRuntimeNotice: Bool {
        // Rows Hermes projected onto the timeline via `display_kind` are
        // runtime notices by construction, even though their projected text
        // (e.g. "Resumed interrupted turn") matches no legacy marker.
        message.displayKind != nil
            || MessageNormalizer.systemNoticeText(fromText: message.rawContent ?? message.content) != nil
    }

    var body: some View {
        if isLocalNote, let appState = rowActions?.appState {
            bubble.contextMenu {
                Button {
                    UIPasteboard.general.string = message.content
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                // A saved copy on screen isn't the chat's rows: Remove waits
                // for the chat itself, as the other row actions do.
                if !rowState.isOffline {
                    Button(role: .destructive) {
                        appState.removeLocalNote(id: message.id)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
        } else {
            bubble
        }
    }

    private var bubble: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isRuntimeNotice ? "info.circle" : "terminal")
                .scaledFont(.footnote.weight(.medium))
                .foregroundStyle(.conduitAccent)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(isRuntimeNotice ? AppLocalization.string("System") : AppLocalization.string("Command"))
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.conduitAccent)
                        .textCase(.uppercase)
                        .tracking(0.5)
                    Spacer(minLength: 8)
                    MessageTimestampLabel(timestamp: message.timestamp, tone: .supporting)
                }

                MarkdownText(source: message.content)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            Color.conduitAccent.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.conduitAccent.opacity(0.15), lineWidth: 1)
        }
        .padding(.horizontal, 4)
    }
}

/// Review activity summary. Intentionally OUTSIDE the chat text-size
/// preference (issue #85): these status/activity cards — like tool cards —
/// are not ordinary transcript Markdown and keep their fixed typography.
/// (Of the system-message surfaces, only `SystemBubble`'s Markdown body
/// follows `ChatTypography`.)
private struct ReviewSummaryCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let activity: ReviewActivity
    let timestamp: String
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed (`ChatRowState`).
    private var appState: AppState { rowActions.required }
    @Environment(\.chatRowDisclosure) private var disclosure
    @State private var expanded = false
    /// What the review changed, as the host kept it (desktop issue 1757),
    /// read when the card first opens; nil until then or when it kept none.
    @State private var changes: [ReviewChange]?
    @State private var askedForChanges = false
    @State private var openedChange: ReviewChange?
    @Environment(\.chatRowState) private var rowState

    private var details: [String] { activity.details?.filter { !$0.isEmpty } ?? [] }
    /// A card opens when it has details, or when its host may keep what it
    /// changed and the card's time can find it (issue 4536).
    private var opens: Bool {
        !details.isEmpty || (rowState.reviewChanges && ReviewChanges.cardTime(timestamp) != .unreadable)
    }
    /// Hermes' fixed summaries in the app's language, at draw time
    /// (`appLanguage` re-renders this on a change).
    private var summary: String { MessageNormalizer.localizedReviewSummary(activity.summary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                guard opens else { return }
                disclosure?.willToggle(nil, to: !expanded)
                withAnimation(ConduitMotion.response) { expanded.toggle() }
                if expanded { readChanges() }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "internaldrive.fill")
                            .foregroundStyle(.conduitAura)
                            .frame(width: 28, height: 28)
                            .background(Color.conduitAura.opacity(0.14), in: Circle())
                        CardHeaderCaption(timestamp: timestamp) {
                            Text("SELF-IMPROVEMENT REVIEW")
                                .scaledFont(.caption2.weight(.bold))
                                .tracking(0.6)
                                .foregroundStyle(.secondary)
                        }
                        if opens {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .scaledFont(.caption.weight(.semibold))
                                .conduitFixedGlyph()
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                        }
                    }
                    SelectableTextView(
                        text: summary,
                        font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText).withTraits(.traitBold),
                        textColor: .label
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!opens)
            .accessibilityLabel(!opens ? summary : (expanded ? AppLocalization.string("Collapse review details", table: .chat) : AppLocalization.string("Expand review details", table: .chat)))

            if expanded, !details.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                        SelectableTextView(
                            text: detail,
                            font: .preferredFont(forTextStyle: .callout, in: sizeCategory, from: columnText),
                            textColor: .secondaryLabel
                        )
                    }
                }
                .padding(.top, 2)
                .transition(.rowFoldSwap)
            }

            if expanded, let changes, !changes.isEmpty {
                ReviewChangesList(changes: changes) { openedChange = $0 }
                    .padding(.top, 2)
                    .transition(.rowFoldSwap)
            }

            if let fullSessionId = activity.fullSessionId, !fullSessionId.isEmpty {
                Button {
                    appState.requestOpenSession(fullSessionId)
                } label: {
                    Label("Open full review", systemImage: "arrow.up.forward.square")
                        .scaledFont(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 42)
                }
                .background(Color.conduitAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(14)
        // As it grows open, the details show only inside the card.
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .chatCard(cornerRadius: 18, tint: .conduitAura.opacity(0.09))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.conduitAura.opacity(0.18), lineWidth: 1)
        }
        .sheet(item: $openedChange) { change in
            ReviewChangeFileSheet(change: change, profile: appState.reviewChangesProfile)
                .environmentObject(appState)
        }
        // The host's capabilities answered while the card was already open.
        .onChange(of: rowState.reviewChanges) { _, keeps in
            if keeps, expanded { readChanges() }
        }
    }

    private func readChanges() {
        guard let time = ReviewChanges.readsChanges(asked: askedForChanges, hostKeeps: rowState.reviewChanges,
                                                    timestamp: timestamp) else { return }
        let date: Date?
        switch time {
        case .unreadable: return
        case .none: date = nil
        case .at(let at): date = at
        }
        askedForChanges = true
        Task { @MainActor in
            let found = await appState.loadReviewChanges(summary: activity.summary, at: date)
            withAnimation(ConduitMotion.response) { changes = found }
            // Nothing kept: asked again the next time the card opens.
            if found == nil { askedForChanges = false }
        }
    }
}

/// A run of two or more reviews (ChatReviewRun): one line with the count
/// and the last one's time, and the first review's card under it while
/// open (the run's other rows draw theirs). Like ReviewSummaryCard, outside
/// the chat text-size preference.
private struct ReviewRunCard<FirstCard: View>: View {
    let run: ChatReviewRun
    let disclosure: ChatRowDisclosure
    @ObservedObject var toggles: ChatStepGroupToggles
    @ViewBuilder let firstCard: FirstCard

    var body: some View {
        let expanded = disclosure.isGroupExpanded(run.id, default: false)
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(ConduitMotion.response) {
                    Haptics.light()
                    disclosure.willToggleGroup(run.id, to: !expanded)
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "internaldrive.fill")
                        .foregroundStyle(.conduitAura)
                        .frame(width: 28, height: 28)
                        .background(Color.conduitAura.opacity(0.14), in: Circle())
                    CardHeaderCaption(timestamp: run.lastTimestamp) {
                        Text("\(run.count) self-improvement reviews")
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption.weight(.semibold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
                .chatCard(cornerRadius: 18, tint: .conduitAura.opacity(0.09))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.conduitAura.opacity(0.18), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))

            if expanded {
                firstCard
                    .transition(.rowFoldSwap)
            }
        }
    }
}

/// Model-change summary. Intentionally OUTSIDE the chat text-size
/// preference (issue #85) — a status/activity card with fixed typography;
/// see ReviewSummaryCard.
private struct ModelChangeSummaryCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    let model: String
    let provider: String
    let timestamp: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.conduitAccent)
                    .frame(width: 28, height: 28)
                    .background(Color.conduitAccent.opacity(0.14), in: Circle())
                CardHeaderCaption(timestamp: timestamp) {
                    Text("MODEL UPDATED")
                        .scaledFont(.caption2.weight(.bold))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                }
            }
            SelectableTextView(
                text: AppLocalization.string("Model has been changed to \(provider)/\(model)", table: .chat),
                font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText).withTraits(.traitBold),
                textColor: .label
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .chatCard(cornerRadius: 18, tint: .conduitAccent.opacity(0.07))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.conduitAccent.opacity(0.16), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A voice call started from this chat: the marker opens its spoken turns,
/// kept with the chat (#556) or, for older calls and hosts, saved as their
/// own session. In such a session (`origin`), the same card leads back to
/// the chat.
private struct VoiceCallMarkerCard: View {
    let link: VoiceCallChatLink
    let origin: Bool
    let open: () -> Void
    /// Redraws the time when the App Language changes, past the row's gate.
    @ObservedObject var appLanguage = AppLanguageStore.shared

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter
    }()
    private static let timestampFormatter = ISO8601DateFormatter()

    private var duration: String? {
        Self.durationFormatter.string(from: max(0, link.endedAt.timeIntervalSince(link.startedAt)))
    }

    private var title: String {
        if origin { return AppLocalization.string("Started from \(link.chatTitle)") }
        return link.resumed ? AppLocalization.string("Voice call resumed") : AppLocalization.string("Voice call")
    }

    private var detail: String {
        if origin { return AppLocalization.string("Open chat") }
        return duration.map { AppLocalization.string("\($0) · Open transcript", table: .chat) } ?? AppLocalization.string("Open transcript", table: .chat)
    }

    private var started: String? {
        MessageTimestampFormatter.displayString(for: Self.timestampFormatter.string(from: link.startedAt))
    }

    /// Title, length (not on the origin card) and start time; the action
    /// stays in the hint.
    private var spokenLabel: String {
        [title, origin ? nil : duration, started.map { AppLocalization.string("Started \($0)") }]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: origin ? "bubble.left.and.bubble.right.fill" : "phone.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.conduitAccent)
                    .frame(width: 28, height: 28)
                    .background(Color.conduitAccent.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                // The start time on the short detail line, so a long title
                // ("Started from" a chat) keeps the row's width (#1440).
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        Text(detail)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let started {
                            Text(started)
                                .scaledFont(.caption2.weight(.medium))
                                .foregroundStyle(Color.conduitAccent.opacity(0.78))
                                .monospacedDigit()
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                    }
                }
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.conduitTertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .chatCard(cornerRadius: 18, tint: .conduitAccent.opacity(0.07))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.conduitAccent.opacity(0.16), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(spokenLabel))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text(origin ? AppLocalization.string("Opens the chat this call was started from", table: .chat) : AppLocalization.string("Opens the call's transcript", table: .chat)))
    }
}

/// Settled reasoning-row content, gated the same way as assistant/user
/// content: identical presentation inputs skip body evaluation during
/// unrelated AppState publishes. Internal (not private) so the gate
/// contract is directly testable.
struct SettledThinkingCardContent: View, Equatable {
    let message: ChatMessage
    /// Explicit Dynamic Type input — see SettledAssistantMessageContent.
    let sizeCategory: ContentSizeCategory
    /// Explicit chat text-size input — see SettledAssistantMessageContent.
    let chatTextSize: ChatTextAppearance
    /// Drawn inside a run's card: no card of its own, its time taken in
    /// place of the clock time.
    var grouped = false
    /// Settings > Chat's Open thinking opens it until the reader picks
    /// (ProfileDisplayPreferences.opensThought).
    var opensByDefault = false
    /// The live card, its words still coming: a pick is kept by its row id
    /// alone until they're done (ChatRowDisclosure.isExpanded(thought:)).
    var streaming = false
    @Environment(\.chatRowDisclosure) private var disclosure
    /// Nil until tapped here: a rebuilt row (the live card settling, a lazy
    /// row coming back) takes what the reader chose from `disclosure`.
    @State private var expanded: Bool?

    private var isExpanded: Bool {
        expanded ?? disclosure?.isExpanded(thought: message, streaming: streaming, default: opensByDefault) ?? opensByDefault
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.sizeCategory == rhs.sizeCategory
            && lhs.chatTextSize == rhs.chatTextSize
            && lhs.grouped == rhs.grouped
            && lhs.opensByDefault == rhs.opensByDefault
            && lhs.streaming == rhs.streaming
    }

    var body: some View {
        // V2: a quiet step row on the full reading column, no avatar column.
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let opens = !isExpanded
                disclosure?.willToggle(thought: message, streaming: streaming, to: opens)
                withAnimation(ConduitMotion.response) {
                    expanded = opens
                }
            } label: {
                HStack(spacing: 11) {
                    ChatStepIcon(symbol: ChatStepStyle.thinking.symbol, tint: ChatStepStyle.thinking.tint)
                    AdaptiveStack(spacing: 6) {
                        Text(AppLocalization.string("Thinking"))
                            .scaledFont(.body)
                            .foregroundStyle(.secondary)
                        ChatStepTimeLabel(timestamp: message.timestamp, duration: message.stepDuration, grouped: grouped)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.conduitTertiary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
                .padding(.vertical, ChatStepStyle.rowVerticalPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))

            if isExpanded {
                SelectableTextView(
                    text: message.content,
                    font: ChatTypography.font(for: .thinking, appearance: chatTextSize),
                    textColor: .secondaryLabel
                )
                .padding(.leading, ChatStepStyle.contentInset)
                .padding(.trailing, ChatStepStyle.rowHorizontalPadding)
                .padding(.bottom, 12)
                .transition(.rowFoldSwap)
            }
        }
        .chatStepCard(!grouped)
    }
}

struct ThinkingCard: View {
    let message: ChatMessage
    var grouped = false
    /// Its run's Show thinking, with Settings > Chat's Thinking On request.
    var shownAnyway = false
    /// Its turn is still going: Open thinking's While running opens it.
    var live = false
    /// With While running's One step at a time, this thought is the step
    /// Hermes is on.
    var active = true
    /// The running turn's open card (ChatLiveThinkingRow).
    var streaming = false
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize

    var body: some View {
        if rowState.displayPreferences.showReasoning || shownAnyway, !message.content.isEmpty {
            SettledThinkingCardContent(
                message: message,
                sizeCategory: sizeCategory,
                chatTextSize: chatTextSize,
                grouped: grouped,
                opensByDefault: rowState.displayPreferences.opensThoughtCard(live: live, active: active),
                streaming: streaming
            )
            .equatable()
        }
    }
}

enum MessageTimestampTone {
    case subtle
    case supporting
}

struct MessageTimestampLabel: View {
    let timestamp: String
    var tone: MessageTimestampTone = .subtle
    /// Said in the App Language's locale: a switch redraws it, even in a
    /// row its own equality keeps.
    @ObservedObject var appLanguage = AppLanguageStore.shared

    var body: some View {
        if let label = MessageTimestampFormatter.displayString(for: timestamp) {
            Text(label)
                .scaledFont(.caption2.weight(.medium))
                .foregroundStyle(tone == .supporting ? Color.conduitAccent.opacity(0.78) : Color.conduitAccent.opacity(0.70))
                .monospacedDigit()
                .accessibilityLabel(AppLocalization.string("Sent \(label)", table: .chat))
        }
    }
}

/// An activity card's caption with its time on the right (#1440); the
/// card's text runs the full width below the row. The time keeps its one
/// line and is laid out first, so a long caption wraps beside it (a raw
/// time that doesn't parse truncates only past the row's width), and at
/// the accessibility text
/// sizes the time goes under the caption, as on VoiceJobLinkCard.
struct CardHeaderCaption<Caption: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let timestamp: String
    @ViewBuilder let caption: Caption

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            caption
                .frame(maxWidth: .infinity, alignment: .leading)
            MessageTimestampLabel(timestamp: timestamp, tone: .supporting)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
        }
    }
}

/// A step's time: how long it took when known; else, on a step standing
/// alone, when it happened.
private struct ChatStepTimeLabel: View {
    let timestamp: String
    let duration: TimeInterval?
    let grouped: Bool
    var tone: MessageTimestampTone = .subtle

    var body: some View {
        if let text = ChatStepTiming.text(duration) {
            Text(text)
                .scaledFont(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityLabel(ChatStepTiming.spokenText(duration) ?? text)
        } else if !grouped {
            MessageTimestampLabel(timestamp: timestamp, tone: tone)
        }
    }
}

enum MessageTimestampFormatter {
    static func displayString(for rawTimestamp: String) -> String? {
        let value = rawTimestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        guard let date = date(from: value) else {
            // Historical and external sessions can already provide a
            // display-ready timestamp. Keep it visible instead of dropping it.
            return value
        }
        return displayString(for: date)
    }

    /// When a message was sent (issue 3855): the time today; the day's
    /// word and the time yesterday, and the day before where the language
    /// has a word for it ("Anteontem 09:10"); before that the day and month
    /// in the locale's order ("03/12, 14:32" in Brazil), with the year once
    /// it isn't this one. A time ahead of today (a host clock a little
    /// ahead past midnight) reads as today. Said in the App Language's
    /// locale, as what Conduit formats itself is. The desktop says the
    /// same (`sentTime.ts`).
    static func displayString(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = AppLocalization.formattingLocale
    ) -> String {
        var calendar = calendar
        calendar.locale = locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: now)
        ).day ?? 0
        if days <= 0 { return time }
        if days == 1 || days == 2, let word = dayWord(daysAgo: days, calendar: calendar, locale: locale) {
            return "\(word) \(time)"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .day(.twoDigits).month(.twoDigits).hour().minute()
        return date.formatted(sameYear ? style : style.year(.twoDigits))
    }

    /// "Yesterday", "Ontem", "Anteontem": the language's word for the day,
    /// or nil when it has none ("2 days ago").
    private static func dayWord(daysAgo: Int, calendar: Calendar, locale: Locale) -> String? {
        let key = "\(locale.identifier)|\(calendar.identifier)" as NSString
        let formatter = dayWordFormatters.object(forKey: key) ?? {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.dateTimeStyle = .named
            formatter.unitsStyle = .full
            formatter.formattingContext = .beginningOfSentence
            dayWordFormatters.setObject(formatter, forKey: key)
            return formatter
        }()
        let word = formatter.localizedString(from: DateComponents(day: -daysAgo))
        return word.contains(where: \.isNumber) ? nil : word
    }

    /// One per locale: making a formatter costs far more than using one,
    /// and this runs for every mounted row.
    private static let dayWordFormatters = NSCache<NSString, RelativeDateTimeFormatter>()

    /// Whether two rows' times can be the same message's: true when either
    /// doesn't say one, or they're within a couple of seconds (Hermes'
    /// stored rows and a resume's spell the same time differently). Times
    /// this can't read match only when spelled the same. The same text at
    /// another time is another message (#1648).
    static func sameMoment(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty else { return true }
        guard let leftDate = date(from: left), let rightDate = date(from: right) else { return left == right }
        return abs(leftDate.timeIntervalSince(rightDate)) <= 2
    }

    static func date(from rawTimestamp: String) -> Date? {
        let value = rawTimestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        if let number = Double(value) {
            let seconds = number > 10_000_000_000 ? number / 1_000 : number
            return Date(timeIntervalSince1970: seconds)
        }

        if let date = internetDateFormatter.date(from: value) { return date }
        return fractionalInternetDateFormatter.date(from: value)
    }

    // Shared parsers: building an ISO8601DateFormatter is expensive, and
    // this runs for every mounted row on each streaming publish.
    private static let internetDateFormatter = ISO8601DateFormatter()
    private static let fractionalInternetDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

// MARK: - Tool Card

/// Settled tool-row content, gated on the message and expansion default so
/// streaming publishes skip its SelectableTextView measurement work.
private struct SettledToolCardContent: View, Equatable {
    let message: ChatMessage
    /// The step's words, named from Hermes' tools catalog when Conduit has
    /// none of its own.
    let label: ChatStepLabel
    let expandToolsByDefault: Bool
    /// Explicit Dynamic Type input — see SettledAssistantMessageContent.
    let sizeCategory: ContentSizeCategory
    /// Drawn inside a run's card; see SettledThinkingCardContent.
    var grouped = false
    /// Resolves a picture or audio file a tool made on the Hermes host.
    var gatewayResolver: GatewayMediaDataURLResolver?
    @Environment(\.chatRowDisclosure) private var disclosure
    /// Nil until tapped here; see SettledThinkingCardContent.
    @State private var tapped: Bool?
    /// Names the teammate a delivery messaged; read, not observed.
    @Environment(\.chatRowActions) private var rowActions
    /// Its `botLabels` redraw that name once the roster loads.
    @Environment(\.chatRowState) private var rowState

    /// Open from the start when tools expand by default, rather than opening
    /// on appear: a row that grows after its first layout moves everything
    /// below it.
    private var expanded: Bool {
        tapped ?? disclosure?.isExpanded(toolCard: message, default: expandToolsByDefault) ?? expandToolsByDefault
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.label == rhs.label
            && lhs.expandToolsByDefault == rhs.expandToolsByDefault
            && lhs.sizeCategory == rhs.sizeCategory
            && lhs.grouped == rhs.grouped
            && lhs.gatewayResolver === rhs.gatewayResolver
    }

    private func teammateName(_ key: String) -> String {
        let _ = rowState.botLabels
        return BotTeammateMessages.displayName(for: key, in: rowActions?.appState.shownBotRoster ?? [])
    }

    /// "Messaged Atlas" for a delivery to a teammate bot, as Desktop shows
    /// it; otherwise the step's own words.
    private func stepTitle(
        _ delivery: BotTeammateMessages.Delivery?,
        work: BotWorkCall? = nil,
        running: Bool
    ) -> String {
        // A Bot Chat's work tools draw as work cards ("Started W3: Login bug").
        if let title = work?.title(running: running) { return title }
        guard let delivery else { return running ? label.runningTitle : label.doneTitle }
        let name = teammateName(delivery.target)
        return running
            ? AppLocalization.string("Messaging \(name)…", table: .chat)
            : AppLocalization.string("Messaged \(name)", table: .chat)
    }

    /// The readable part of a finished call's result, if Conduit has one.
    private var presentation: ToolResultPresentation? {
        guard let tool = message.tool, tool.status == .complete else { return nil }
        return ToolResultPresentation.cached(toolName: tool.name, input: tool.input, output: tool.output)
    }

    var body: some View {
        if let tool = message.tool {
            let style = ChatStepStyle(toolName: tool.name)
            let running = tool.status == .running
            let delivery = BotTeammateMessages.delivery(of: tool)
            let work = BotWorkCall.parse(toolName: tool.name, input: tool.input, output: tool.output)
            // Run on this computer: the step ran (or was refused) on the
            // user's computer, not the Hermes host.
            let place = ChatStepPlace(input: tool.input, output: running ? nil : tool.output)
            // A stopped turn can leave its call's card running for good: its
            // bar ends with the turn.
            let bar = rowState.isBusy ? ToolStepBar(tool, timestamp: message.timestamp) : nil
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    let opens = !expanded
                    disclosure?.willToggle(toolCard: message, to: opens)
                    withAnimation(ConduitMotion.response) {
                        Haptics.light()
                        tapped = opens
                    }
                } label: {
                    // V2: plain words for what the step did, what it was
                    // about underneath, and the tool's own name only once
                    // it is opened.
                    HStack(spacing: ChatStepStyle.iconGap) {
                        ChatStepIcon(symbol: style.symbol, tint: style.tint)

                        VStack(alignment: .leading, spacing: 1) {
                            // Large text: the time goes under the words
                            // instead of squeezing them.
                            AdaptiveStack(spacing: 6) {
                                Text(stepTitle(delivery, work: work, running: running))
                                    .scaledFont(.body)
                                    .foregroundStyle(running ? Color.conduitAccent : Color.primary)
                                    .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1)
                                ChatStepTimeLabel(
                                    timestamp: message.timestamp,
                                    duration: tool.duration,
                                    grouped: grouped,
                                    tone: .supporting
                                )
                                if let bar { ToolStepBarText(bar: bar) }
                                if ToolStepLimit.movedToBackground(toolName: tool.name, output: tool.output) {
                                    Text(AppLocalization.string("Moved to background", table: .chat))
                                        .scaledFont(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            // A started workstream's card says where it is
                            // now ("Working · Running df -h /", "Done ·
                            // 7.6G free"), so its answer needn't repeat it.
                            if !expanded, !running, work?.tool == .start, let ref = work?.ref,
                               let appState = rowActions?.appState,
                               let profile = work?.profile ?? appState.chatBotChatProfile {
                                WorkStartStatusLine(work: appState.chatBotWork, profile: profile, ref: ref,
                                                    fallback: label.action ?? ChatStepSubject.line(from: tool.input))
                                    .transition(.rowFoldSwap)
                            } else if running, let said = tool.progress?.message {
                                // What a running call says it is doing now,
                                // opened too: nothing under it repeats it.
                                ChatStepPlaceLine(place: place, subject: said)
                                    .transition(.rowFoldSwap)
                            } else if !expanded, let subject = delivery?.message.flatMap({ ChatStepSubject.line(from: $0) })
                                ?? label.subjectLine
                                ?? ChatStepSubject.line(from: tool.input)
                                ?? ChatStepSubject.line(from: tool.output) {
                                ChatStepPlaceLine(place: place, subject: subject)
                                    .transition(.rowFoldSwap)
                            } else if let place {
                                // Opened, the place still shows: the row's
                                // words don't say where it ran.
                                ChatStepPlaceLine(place: place, subject: nil)
                                    .transition(.rowFoldSwap)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if let bar { ToolStepBarTrack(bar: bar).offset(y: 6) }
                        }

                        Spacer(minLength: 8)

                        if running {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Color.conduitAccent)
                                .accessibilityHidden(true)
                        }

                        Image(systemName: "chevron.down")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.conduitTertiary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
                    .padding(.vertical, ChatStepStyle.rowVerticalPadding)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))

                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(tool.name)
                            .scaledFont(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.conduitTertiary)
                        if let work, let session = work.sessionID, let ref = work.ref {
                            // The workstream it started or reached, opened on its bot's profile.
                            Button {
                                Haptics.light()
                                if let appState = rowActions?.appState, let farID = appState.farChatDashboardID {
                                    _ = appState.openFarWorkstreamInPlace(
                                        session,
                                        profile: work.profile ?? appState.composerOwnerProfile,
                                        in: farID
                                    )
                                } else {
                                    rowActions?.appState.openAppLink(.session(id: session, profile: work.profile))
                                }
                            } label: {
                                Label(AppLocalization.string("Open \(ref)"), systemImage: "arrow.up.right.square")
                                    .scaledFont(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let detail = label.detail {
                            Text(detail)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        let presentation = self.presentation
                        if let presentation {
                            ToolResultBodyView(presentation: presentation, gatewayResolver: gatewayResolver)
                        }
                        if let input = tool.input, !input.isEmpty {
                            ToolRawTextSection(
                                title: AppLocalization.string("Input"),
                                text: ToolResultPresentation.cachedPrettyJSON(input) ?? input
                            )
                        }
                        if let output = tool.output, !output.isEmpty {
                            // What the tool returned, word for word, under
                            // the readable part above.
                            ToolRawTextSection(
                                title: AppLocalization.string("Output"),
                                text: ToolResultPresentation.cachedPrettyJSON(output) ?? output
                            )
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.leading, ChatStepStyle.contentInset)
                    .padding(.trailing, 12)
                    .padding(.bottom, 12)
                    .transition(.rowFoldSwap)
                }

                // A terminal delivery waits for the teammate's answer: it
                // reads as their message, as on Desktop.
                if !running, let delivery, let reply = delivery.reply, let appState = rowActions?.appState {
                    TeammateMessageNote(
                        inbound: BotTeammateMessages.Inbound(
                            sender: teammateName(delivery.target),
                            handle: delivery.target,
                            body: reply
                        ),
                        roster: appState.shownBotRoster,
                        appState: appState,
                        disclosureID: message.id + "#teammate-reply"
                    )
                    .padding(.bottom, 8)
                }
            }
            .chatStepCard(!grouped)
        }
    }
}

/// A step's line under its words: where it ran, when that was the user's
/// computer ("On your computer · ls ~/Downloads"), then what it was about.
struct ChatStepPlaceLine: View {
    /// Its row is equatable without the language: the mark redraws itself.
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let place: ChatStepPlace?
    let subject: String?

    var body: some View {
        text
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var text: Text {
        guard let place else { return Text(verbatim: subject ?? "") }
        let mark = Text(verbatim: place.title)
            .foregroundColor(place == .notRunOnUserComputer ? Color.conduitAttention : Color.secondary)
            .fontWeight(.semibold)
        guard let subject else { return mark }
        return mark + Text(verbatim: " · \(subject)")
    }
}

struct ToolCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    var grouped = false
    /// Whether the card opens before the reader picks: nil reads Open tool
    /// cards' Always (the profile's own default).
    var opensByDefault: Bool? = nil
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        if rowState.displayPreferences.showToolProgress, message.tool != nil {
            SettledToolCardContent(
                message: message,
                label: ChatStepLabel(
                    toolName: message.tool?.name ?? "",
                    input: message.tool?.input,
                    catalog: rowState.toolCatalog
                ),
                expandToolsByDefault: opensByDefault ?? rowState.displayPreferences.expandToolsByDefault,
                sizeCategory: sizeCategory,
                grouped: grouped,
                // Its own chat's reader: a pane or a window draws another chat than the screen's.
                gatewayResolver: gatewayMediaFiles ?? appState.chatMediaResolver
            )
            .equatable()
        }
    }

    /// Limits tool output rendered in the non-scrolling SelectableTextView to
    /// avoid a single massive layout pass when expanding large command logs or
    /// file reads. Returns the original string if under the cap; otherwise
    /// truncates to the first `maxLines` lines with an ellipsis indicator.
    static func truncateForDisplay(_ text: String, maxLines: Int) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.count > maxLines else { return text }
        return lines.prefix(maxLines).joined(separator: "\n") + AppLocalization.string("\n… (\(lines.count - maxLines) more lines)", table: .chat)
    }
}

/// One labeled block of a tool's raw input or result, in monospace.
private struct ToolRawTextSection: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .scaledFont(.caption2.bold())
                .foregroundStyle(.conduitTertiary)
            SelectableTextView(
                text: ToolCard.truncateForDisplay(text, maxLines: ToolResultPresentation.displayLineLimit),
                font: .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1, in: sizeCategory, from: columnText).pointSize, weight: .regular),
                textColor: .secondaryLabel,
                maximumNumberOfLines: 0
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Clarify Card

/// Where the visible question text lives on one clarification card. The
/// header always renders the returned text exactly once; rows render their
/// own titles only in a batch, so a single question is never title-less and
/// a batch summary is never duplicated.
enum ClarifyCardLayout {
    /// One question: the header carries the question itself and the row
    /// renders controls only — the exact legacy clarify card layout.
    case singleQuestion
    /// Several questions: the header summarizes once and every row carries
    /// its own question title.
    case batch

    init(questionCount: Int) {
        self = questionCount > 1 ? .batch : .singleQuestion
    }

    /// Text rendered in the card header beneath the status title.
    func headerText(for activity: ClarifyActivity) -> String {
        switch self {
        case .singleQuestion:
            return activity.questions.first?.question ?? ""
        case .batch:
            return AppLocalization.string("Hermes asked \(activity.questions.count) questions before it can continue", table: .chat)
        }
    }

    /// Whether a question row draws its own title line.
    var rowsShowTitles: Bool {
        switch self {
        case .singleQuestion: return false
        case .batch: return true
        }
    }
}

/// A waiting card's row while the card is in the deck under a Duo's
/// crease, half open as a laptop (ChatFoldDeck): one line saying where it
/// is, so it isn't drawn twice.
struct ChatCardInDeckNote: View {
    var body: some View {
        Label(AppLocalization.string("Waiting on you below", table: .chat), systemImage: "arrow.down.circle")
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
    }
}

struct ClarifyCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowState) private var rowState
    /// Acted on, not observed (`ChatRowState`).
    private var appState: AppState { rowActions.required }
    // Per-question draft state, keyed by the gateway qid: typed custom text
    // and in-progress picks (a multi-select's, or any form field's). Picks
    // intentionally buffer locally — an RPC fires only on that question's
    // confirm, or the form's Send.
    @State private var customAnswers: [String: String] = [:]
    @State private var multiSelections: [String: Set<String>] = [:]
    // A form's choice fields the user answers in their own words
    // ("Something else…").
    @State private var ownAnswerFields: Set<String> = []

    var body: some View {
        if let clarify = message.clarify {
            let layout = ClarifyCardLayout(questionCount: clarify.questions.count)
            let displayStatus = clarify.presentationStatus
            // Fields filled in and sent together (`isForm`), while any of
            // them still waits.
            let showsForm = clarify.isForm && clarify.hasPendingDecision
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "questionmark.bubble")
                            .foregroundStyle(Color.conduitAttention)
                            .accessibilityHidden(true)
                        CardHeaderCaption(timestamp: message.timestamp) {
                            Text(statusTitle(for: displayStatus))
                                .accessibilityAddTraits(.isHeader)
                                .scaledFont(.caption2.weight(.bold))
                                .tracking(0.5)
                                .foregroundStyle(statusColor(for: displayStatus))
                        }
                        if displayStatus == .submitting {
                            ProgressView().controlSize(.small)
                        } else if displayStatus == .answered,
                                  clarify.questions.contains(where: { $0.answer != nil }) {
                            // Only an answer this device holds earns the check;
                            // an answered-elsewhere settle renders no checkmark so
                            // the header agrees with the body copy.
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                    SelectableTextView(
                        text: layout.headerText(for: clarify),
                        font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText).withTraits(.traitBold),
                        textColor: .label
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if showsForm {
                    Text("Fill in what you know, and leave the rest blank.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(clarify.questions) { question in
                    ClarifyQuestionRow(
                        question: question,
                        showsTitle: layout.rowsShowTitles,
                        isFormField: clarify.isForm,
                        customAnswer: bindingForCustomAnswer(question),
                        selection: bindingForSelection(question),
                        typesOwnAnswer: bindingForOwnAnswer(question),
                        onSend: { answer in send(answer, for: question, in: clarify) },
                        onConfirmMultiSelect: { confirmMultiSelect(for: question, in: clarify) },
                        onSkip: clarify.mayLeaveBlank(question) ? { skip(question, in: clarify) } : nil,
                        onAnswerInMessage: rowState.canQuoteIntoComposer
                            ? { answer in appState.answerInComposer(expiredQuestion: question.question, answer: answer) }
                            : nil
                    )
                    .announcesError(question.error, key: ChatMessage.questionErrorKey(card: message.id, question: question.id))
                }

                if showsForm {
                    let canSend = canSendForm(clarify)
                    Button {
                        sendForm(clarify)
                    } label: {
                        HStack {
                            Text("Send")
                                .scaledFont(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "arrow.up")
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.conduitAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.primary)
                    }
                    .disabled(!canSend)
                    .opacity(canSend ? 1 : 0.45)
                    .accessibilityHint("Fill in what you know, and leave the rest blank.")
                }

                if clarify.offersSkipAll {
                    // Dismisses the questions still open in one tap; on a
                    // form, ones with nothing filled in too, which Send can't.
                    Button {
                        Task { await appState.skipRemainingClarify(requestId: clarify.requestId) }
                    } label: {
                        HStack {
                            Text(AppLocalization.string("Skip all", table: .chat))
                                .scaledFont(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "forward.end")
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(AppLocalization.string("Hermes goes on without answers to these questions.", table: .chat))
                }

                if layout.rowsShowTitles, rowState.canQuoteIntoComposer,
                   clarify.questions.contains(where: { $0.status == .expired && !$0.choices.isEmpty }) {
                    Text(AppLocalization.string("Tap one to answer in a message.", table: .chat))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = clarify.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
            .announcesError(clarify.error, key: message.id)
            .padding(16)
            .chatCard(cornerRadius: 22, tint: .conduitAccent.opacity(0.08))
            .onChange(of: Set(clarify.questions.filter(\.isFreeText).map(\.id))) { previousFreeTextIDs, _ in
                ownAnswerFields = Self.ownAnswerFieldsPreservingTypedDrafts(
                    currentOwnAnswerFields: ownAnswerFields,
                    previousFreeTextIDs: previousFreeTextIDs,
                    questions: clarify.questions,
                    customAnswers: customAnswers,
                    multiSelections: multiSelections
                )
            }
        }
    }

    /// When a pending form card upgrades in place (for example, a redacted
    /// push card receiving choices from `/waiting`) and a field transitions
    /// from free-text to choice-backed, promote any non-empty typed draft into
    /// `ownAnswerFields` so the draft stays visible and is included when the
    /// form is sent, without overriding an explicit "Leave blank" (which
    /// clears `customAnswers[qid]` to `""`).
    static func ownAnswerFieldsPreservingTypedDrafts(
        currentOwnAnswerFields: Set<String>,
        previousFreeTextIDs: Set<String>,
        questions: [ClarifyQuestion],
        customAnswers: [String: String],
        multiSelections: [String: Set<String>]
    ) -> Set<String> {
        var updated = currentOwnAnswerFields
        for question in questions where !question.isFreeText && previousFreeTextIDs.contains(question.id) {
            let hasTypedDraft = !(customAnswers[question.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ?? true)
            let hasSelection = !(multiSelections[question.id]?.isEmpty ?? true)
            if hasTypedDraft, !hasSelection {
                updated.insert(question.id)
            }
        }
        return updated
    }

    private func bindingForCustomAnswer(_ question: ClarifyQuestion) -> Binding<String> {
        Binding(
            get: { customAnswers[question.id] ?? "" },
            set: { customAnswers[question.id] = $0 }
        )
    }

    private func bindingForSelection(_ question: ClarifyQuestion) -> Binding<Set<String>> {
        Binding(
            get: { multiSelections[question.id] ?? [] },
            set: { multiSelections[question.id] = $0 }
        )
    }

    private func bindingForOwnAnswer(_ question: ClarifyQuestion) -> Binding<Bool> {
        Binding(
            get: { ownAnswerFields.contains(question.id) },
            set: { typing in
                if typing {
                    ownAnswerFields.insert(question.id)
                } else {
                    ownAnswerFields.remove(question.id)
                }
            }
        )
    }

    private func send(_ answer: String, for question: ClarifyQuestion, in clarify: ClarifyActivity) {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, question.isAnswerable else { return }
        // Keep the typed answer available if submission fails.
        Task { await appState.respondToClarify(requestId: clarify.requestId, questionId: question.id, answer: trimmed) }
    }

    private func skip(_ question: ClarifyQuestion, in clarify: ClarifyActivity) {
        guard question.isAnswerable else { return }
        Task { await appState.respondToClarify(requestId: clarify.requestId, questionId: question.id, answer: nil) }
    }

    /// What each open field of a form holds, by qid; empty when left blank.
    private func formAnswers(for clarify: ClarifyActivity) -> [String: String] {
        var answers: [String: String] = [:]
        for question in clarify.questions where question.isAnswerable {
            let typed = question.isFreeText || ownAnswerFields.contains(question.id)
                ? customAnswers[question.id] ?? ""
                : ""
            answers[question.id] = question.formAnswer(picked: multiSelections[question.id] ?? [], typed: typed)
        }
        return answers
    }

    /// A form sends once something in it is filled in, or once Hermes
    /// already has an answer from it (a retry where only blanks are left),
    /// and not while it is sending.
    private func canSendForm(_ clarify: ClarifyActivity) -> Bool {
        guard clarify.needsAnswer, !clarify.questions.contains(where: { $0.status == .submitting }) else { return false }
        return formAnswers(for: clarify).values.contains { !$0.isEmpty }
            || clarify.questions.contains { $0.status == .answered && !$0.isSkipped }
    }

    private func sendForm(_ clarify: ClarifyActivity) {
        guard canSendForm(clarify) else { return }
        // The fields keep what was typed if a question fails to send.
        let answers = formAnswers(for: clarify)
        Task { await appState.respondToClarifyForm(requestId: clarify.requestId, answers: answers) }
    }

    private func confirmMultiSelect(for question: ClarifyQuestion, in clarify: ClarifyActivity) {
        // Preserve the gateway's choice order rather than selection order.
        let values = question.choices.filter { multiSelections[question.id]?.contains($0.value) == true }
            .map(\.value)
        guard !values.isEmpty else { return }
        send(ClarifyQuestion.multiSelectAnswer(values), for: question, in: clarify)
    }

    private func statusTitle(for status: ClarifyActivity.Status) -> String {
        switch status {
        case .pending: return AppLocalization.string("NEEDS YOUR INPUT", table: .chat)
        case .submitting: return AppLocalization.string("SENDING ANSWER", table: .chat)
        case .answered: return AppLocalization.string("ANSWERED", table: .chat)
        case .error: return AppLocalization.string("TRY AGAIN")
        case .expired: return AppLocalization.string("EXPIRED", table: .chat)
        }
    }

    private func statusColor(for status: ClarifyActivity.Status) -> Color {
        switch status {
        case .pending, .submitting: return .conduitAttention
        case .answered: return .green
        case .error: return .red
        case .expired: return .secondary
        }
    }
}

/// One question inside a clarification card: single-choice buttons, genuine
/// multi-select toggles with a confirm step, or a free-text field. Each row
/// owns its answer/lock lifecycle — one question submitting or failing never
/// disables its siblings, and an accepted answer renders locked. In a batch
/// each row draws its own grouped box and title; a single-question card keeps
/// the legacy flat layout (the card header already carries the title). A
/// form's row is a field instead, sent with the card's one Send.
struct ClarifyQuestionRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let question: ClarifyQuestion
    var showsTitle: Bool = true
    /// A form's field (`ClarifyActivity.isForm`): a text box, or a menu of
    /// the choices, with no send of its own.
    var isFormField: Bool = false
    @Binding var customAnswer: String
    @Binding var selection: Set<String>
    /// A form's choice field the user answers in their own words.
    var typesOwnAnswer: Binding<Bool> = .constant(false)
    let onSend: (String) -> Void
    let onConfirmMultiSelect: () -> Void
    /// Skips this question: Hermes reads it as skipped and goes on without
    /// it. Nil where the row has no Skip button (a form's field, which
    /// skips by being left blank).
    var onSkip: (() -> Void)? = nil
    /// A question Hermes stopped waiting for: a choice tapped (nil for an
    /// open question) goes to the composer under the quoted question, to
    /// send as an ordinary message (issue 2850). Nil where the composer
    /// takes nothing (a saved copy, a reconnecting chat).
    var onAnswerInMessage: ((String?) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsTitle {
                HStack(alignment: .top, spacing: 6) {
                    SelectableTextView(
                        text: question.question,
                        font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText).withTraits(.traitBold),
                        textColor: .label
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    statusIcon
                }
            }
            // Without a title (single-question card) the card header already
            // carries the question text and the status title/icon.

            switch question.status {
            case .answered:
                answeredBlock
            case .expired:
                Text("No longer active")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                expiredChoices
            case .submitting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Locking your answer…")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            case .pending, .error:
                controls
                if let onSkip, !isFormField {
                    Button {
                        onSkip()
                    } label: {
                        Label(AppLocalization.string("Skip"), systemImage: "forward")
                            .scaledFont(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(!isAnswerable)
                    // Several rows each have a Skip: VoiceOver names the question.
                    .accessibilityLabel(Text(AppLocalization.string("Skip")) + Text(verbatim: ": \(question.question)"))
                    .accessibilityHint(AppLocalization.string("Hermes goes on without an answer to this question.", table: .chat))
                }
                if let error = question.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(showsTitle ? 12 : 0)
        .background {
            if showsTitle {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch question.status {
        case .answered:
            // A field left blank says Skipped below instead.
            if !question.isSkipped {
                Image(systemName: "checkmark.circle.fill")
                    .scaledFont(.caption)
                    .foregroundStyle(.green)
            }
        case .error:
            Image(systemName: "exclamationmark.circle.fill")
                .scaledFont(.caption)
                .foregroundStyle(.red)
        case .expired:
            Image(systemName: "clock.badge.xmark")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        case .pending, .submitting:
            EmptyView()
        }
    }

    /// What the question offered, kept once Hermes stops waiting so the
    /// user still sees what was asked (issue 2850). With a composer to fill,
    /// each choice (or, for an open question, one button) answers in a
    /// message instead.
    @ViewBuilder
    private var expiredChoices: some View {
        if let onAnswerInMessage {
            if question.choices.isEmpty {
                Button {
                    onAnswerInMessage(nil)
                } label: {
                    Label(AppLocalization.string("Answer in a message", table: .chat), systemImage: "text.bubble")
                        .scaledFont(.subheadline)
                }
                .buttonStyle(.borderless)
            } else {
                // A batch says it once, under its rows (ClarifyCard).
                if !showsTitle {
                    Text(AppLocalization.string("Tap one to answer in a message.", table: .chat))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(question.choices) { choice in
                    Button {
                        // Words the user reads and Hermes reads as theirs: the label the card showed.
                        onAnswerInMessage(choice.label.isEmpty ? choice.value : choice.label)
                    } label: {
                        HStack {
                            Text(verbatim: choice.label.isEmpty ? choice.value : choice.label)
                                .scaledFont(.body)
                                .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "text.bubble")
                                .scaledFont(.caption)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(AppLocalization.string("Answer in a message", table: .chat))
                }
            }
        } else if !question.choices.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(question.choices) { choice in
                    // A plain list, nothing here to pick.
                    Text(verbatim: "• \(choice.label.isEmpty ? choice.value : choice.label)")
                        .scaledFont(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var answeredBlock: some View {
        if question.isSkipped {
            // A form's field left blank: Hermes read it as skipped.
            Label(AppLocalization.string("Skipped"), systemImage: "forward")
                .scaledFont(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        } else if let answer = question.resolvedAnswer, !answer.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("YOUR ANSWER")
                    .scaledFont(.caption2.weight(.bold))
                    .tracking(0.5)
                    .foregroundStyle(.green)
                SelectableTextView(
                    text: answer,
                    font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText),
                    textColor: .label
                )
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            // Answered elsewhere (relay 409): settled, but this device's
            // rejected text must not display as what Hermes received.
            Text("Answered on another device")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var controls: some View {
        if isFormField {
            formField
        } else if question.multiSelect {
            multiSelectControls
        } else {
            singleChoiceControls
        }
    }

    /// A form's field: a text box for an open question, or a menu of the
    /// choices that also takes the user's own words. Nothing here sends;
    /// left alone, the field goes back blank.
    @ViewBuilder
    private var formField: some View {
        if question.isFreeText {
            formTextField
        } else {
            Menu {
                ForEach(question.choices) { choice in
                    Button {
                        pick(choice.value)
                    } label: {
                        if selection.contains(choice.value) {
                            Label(choice.label, systemImage: "checkmark")
                        } else {
                            Text(choice.label)
                        }
                    }
                    // Several picks in one go.
                    .menuActionDismissBehavior(question.multiSelect ? .disabled : .automatic)
                }
                Divider()
                Button {
                    typeOwnAnswer()
                } label: {
                    if typesOwnAnswer.wrappedValue {
                        Label(AppLocalization.string("Something else…", table: .chat), systemImage: "checkmark")
                    } else {
                        Text(AppLocalization.string("Something else…", table: .chat))
                    }
                }
                if hasFormPick {
                    Button(AppLocalization.string("Leave blank")) {
                        leaveBlank()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(formMenuTitle)
                        .scaledFont(.body)
                        .foregroundStyle(hasFormPick ? Color.primary : Color.secondary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.conduitAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .disabled(!isAnswerable)
            .accessibilityLabel(question.question)
            .accessibilityValue(formMenuTitle)

            if typesOwnAnswer.wrappedValue {
                formTextField
            }
        }
    }

    private var formTextField: some View {
        TextField(AppLocalization.string("Type your answer…", table: .chat), text: $customAnswer, axis: .vertical)
            .lineLimit(1...4)
            .disabled(!isAnswerable)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            // Named by its question for VoiceOver, like a choice field's menu.
            .accessibilityLabel(question.question)
    }

    /// What a form's choice field shows: the picks, or Choose while blank.
    private var formMenuTitle: String {
        var parts = question.choices.filter { selection.contains($0.value) }.map(\.label)
        if typesOwnAnswer.wrappedValue {
            parts.append(AppLocalization.string("Something else…", table: .chat))
        }
        return parts.isEmpty ? AppLocalization.string("Choose") : parts.joined(separator: ", ")
    }

    private var hasFormPick: Bool {
        !selection.isEmpty || typesOwnAnswer.wrappedValue
    }

    private func pick(_ value: String) {
        guard isAnswerable else { return }
        if question.multiSelect {
            toggle(value)
        } else {
            selection = [value]
            typesOwnAnswer.wrappedValue = false
        }
    }

    private func typeOwnAnswer() {
        guard isAnswerable else { return }
        if question.multiSelect {
            typesOwnAnswer.wrappedValue.toggle()
        } else {
            // One answer: the user's words take the pick's place.
            selection = []
            typesOwnAnswer.wrappedValue = true
        }
    }

    private func leaveBlank() {
        selection = []
        typesOwnAnswer.wrappedValue = false
        customAnswer = ""
    }

    @ViewBuilder
    private var singleChoiceControls: some View {
        ForEach(question.choices) { choice in
            Button {
                onSend(choice.value)
            } label: {
                HStack {
                    Text(choice.label)
                        .scaledFont(.body)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.conduitAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(.primary)
            }
            .disabled(!isAnswerable)
        }

        HStack(spacing: 8) {
            TextField(
                question.choices.isEmpty ? AppLocalization.string("Type your answer…", table: .chat) : AppLocalization.string("Something else…", table: .chat),
                text: $customAnswer,
                axis: .vertical
            )
            .lineLimit(1...4)
            .submitLabel(.send)
            .onSubmit { submitCustomAnswer() }
            .disabled(!isAnswerable)

            Button {
                submitCustomAnswer()
            } label: {
                Image(systemName: "arrow.up")
                    .scaledFont(.subheadline.weight(.bold))
                    .conduitFixedGlyph()
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Send answer", table: .chat))
            .foregroundStyle(.white)
            .background(Color.orange, in: Circle())
            .disabled(!canSubmitCustomAnswer)
            .opacity(canSubmitCustomAnswer ? 1 : 0.45)
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var multiSelectControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(question.choices) { choice in
                Button {
                    toggle(choice.value)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: selection.contains(choice.value) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(choice.value) ? Color.orange : Color.secondary)
                            .accessibilityHidden(true)
                        Text(choice.label)
                            .scaledFont(.body)
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Color.conduitAccent.opacity(selection.contains(choice.value) ? 0.2 : 0.12),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!isAnswerable)
                // VoiceOver announces "«choice», selected/not selected" from
                // one label + trait pair; the decorative checkmark image is
                // hidden so the state is never announced twice.
                .accessibilityLabel(choice.label)
                .accessibilityAddTraits(selection.contains(choice.value) ? .isSelected : [])
            }

            Button {
                onConfirmMultiSelect()
            } label: {
                HStack {
                    Text(confirmTitle)
                        .scaledFont(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "arrow.up")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.conduitAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(.primary)
            }
            .disabled(selection.isEmpty || !isAnswerable)
            .opacity(selection.isEmpty || !isAnswerable ? 0.45 : 1)

            HStack(spacing: 8) {
                TextField(
                    "Or type a custom answer…",
                    text: $customAnswer,
                    axis: .vertical
                )
                .lineLimit(1...4)
                .submitLabel(.send)
                .onSubmit { submitCustomAnswer() }
                .disabled(!isAnswerable)

                Button {
                    submitCustomAnswer()
                } label: {
                    Image(systemName: "arrow.up")
                        .scaledFont(.subheadline.weight(.bold))
                        .conduitFixedGlyph()
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Send answer", table: .chat))
                .foregroundStyle(.white)
                .background(Color.orange, in: Circle())
                .disabled(!canSubmitCustomAnswer)
                .opacity(canSubmitCustomAnswer ? 1 : 0.45)
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var confirmTitle: String {
        selection.isEmpty ? AppLocalization.string("Select to confirm", table: .chat) : AppLocalization.string("Confirm \(selection.count) selected", table: .chat)
    }

    private var isAnswerable: Bool {
        question.isAnswerable
    }

    private var canSubmitCustomAnswer: Bool {
        isAnswerable && !customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func toggle(_ value: String) {
        guard isAnswerable else { return }
        // Explicit copy-mutate-assign through the binding (a Binding<Set>'s
        // wrappedValue also supports in-place mutation, but the explicit form
        // makes the write-back unmistakable).
        var updated = selection
        if !updated.insert(value).inserted {
            updated.remove(value)
        }
        selection = updated
    }

    private func submitCustomAnswer() {
        guard canSubmitCustomAnswer else { return }
        onSend(customAnswer)
    }
}

// MARK: - Approval Card

/// An approval's command with every line reachable before Run: drawn in
/// full while it fits `maxHeight`, scrolled inside that height past it, so
/// one long heredoc can't make its chat row thousands of points tall. The
/// height is settled in the first layout pass, from a hidden copy of the
/// content measured at the offered width: no measure-then-shrink, so the
/// chat list never sees the row at full length.
struct ApprovalCommandBox<Content: View>: View {
    /// About this many lines show before the command scrolls.
    static var maxLines: CGFloat { 12 }

    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        ApprovalCommandHeightLayout(maxHeight: maxHeight) {
            content()
                .hidden()
                .accessibilityHidden(true)
            ScrollView(.vertical) {
                content()
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .scrollIndicators(.visible)
            .scrollIndicatorsFlash(onAppear: true)
        }
    }
}

/// Two subviews: the first is measured at the offered width with no height
/// limit, and the box takes that height up to `maxHeight`; the second (the
/// scroll view) is laid out in exactly that box.
private struct ApprovalCommandHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let natural = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? natural.width, height: min(natural.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
        subviews[1].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct ApprovalCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed (`ChatRowState`).
    private var appState: AppState { rowActions.required }
    @State private var confirmAlways = false
    /// The approval as drawn when Always allow was tapped: the confirmation
    /// answers that one, even if the card changes while it is up.
    @State private var alwaysShown: ApprovalActivity?
    /// "Tell Hermes what to do instead" is open: the field for the words
    /// that go to Hermes with the rejection.
    @State private var tellsInstead = false
    @State private var instead = ""
    @FocusState private var insteadFocused: Bool

    var body: some View {
        if let approval = message.approval {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .foregroundStyle(statusColor(for: approval.status))
                            .accessibilityHidden(true)
                        CardHeaderCaption(timestamp: message.timestamp) {
                            Text(statusTitle(for: approval.status))
                                .accessibilityAddTraits(.isHeader)
                                .scaledFont(.caption2.weight(.bold))
                                .tracking(0.5)
                                .foregroundStyle(statusColor(for: approval.status))
                        }
                        if approval.status == .submitting {
                            ProgressView().controlSize(.small)
                        } else if approval.status == .approved || approval.status == .rejected {
                            Image(systemName: approval.status == .approved ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(statusColor(for: approval.status))
                                .accessibilityHidden(true)
                        } else if approval.status == .expired {
                            Image(systemName: "clock.badge.xmark")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    SelectableTextView(
                        text: ApprovalDisplayText.revealingHidden(HermesApprovalText.description(approval.description)),
                        font: .preferredFont(forTextStyle: .subheadline, in: sizeCategory, from: columnText).withTraits(.traitBold),
                        textColor: .label
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !approval.command.isEmpty {
                    let commandFont = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1, in: sizeCategory, from: columnText).pointSize, weight: .regular)
                    ApprovalCommandBox(maxHeight: ApprovalCommandBox<EmptyView>.maxLines * commandFont.lineHeight) {
                        SelectableTextView(
                            text: ApprovalDisplayText.revealingHidden(HermesApprovalText.command(approval.command)),
                            font: commandFont,
                            textColor: .label
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                        .padding(12)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if approval.status == .approved || approval.status == .rejected {
                    let text = approval.choice.map { decisionTitle($0) } ?? statusTitle(for: approval.status)
                    Label(text, systemImage: approval.status == .approved ? "checkmark" : "xmark")
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(statusColor(for: approval.status))
                } else if approval.status == .expired {
                    let explanation = approval.error?.isEmpty == false
                        ? approval.error!
                        : AppLocalization.string("This approval is no longer active — Hermes timed it out and continued.")
                    // The gateway's text can carry the same hidden marks
                    // as the command.
                    Text(verbatim: ApprovalDisplayText.revealingHidden(explanation))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    // Longer translations (German, Russian, French) don't fit
                    // four buttons on one phone-width row, so the buttons fall
                    // back to two rows instead of truncating their titles.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            runButton(approval)
                            allowButtons(approval)
                            Spacer(minLength: 0)
                            rejectButton(approval)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                runButton(approval)
                                Spacer(minLength: 0)
                                rejectButton(approval)
                            }
                            if allows("session", for: approval) || allows("always", for: approval) {
                                HStack(spacing: 8) {
                                    allowButtons(approval)
                                }
                            }
                        }
                        // When even two per row don't fit (large text,
                        // narrow screens): one button per row.
                        VStack(alignment: .leading, spacing: 8) {
                            runButton(approval)
                            allowButtons(approval)
                            rejectButton(approval)
                        }
                    }
                    .scaledFont(.subheadline.weight(.medium))

                    insteadControls(approval)
                }

                if approval.status != .expired, let error = approval.error, !error.isEmpty {
                    Label(ApprovalDisplayText.revealingHidden(error), systemImage: "exclamationmark.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
            .announcesError(approval.error.map(ApprovalDisplayText.revealingHidden), key: message.id)
            .padding(16)
            .chatCard(cornerRadius: 22, tint: statusColor(for: approval.status).opacity(0.08))
            .confirmationDialog(
                "Always allow this command?",
                isPresented: $confirmAlways,
                titleVisibility: .visible,
                presenting: alwaysShown
            ) { shown in
                Button("Always allow", role: .destructive) {
                    send("always", for: shown)
                }
            } message: { _ in
                Text("Hermes will save this approval pattern for future commands.")
            }
        }
    }

    private func runButton(_ approval: ApprovalActivity) -> some View {
        Button {
            send("once", for: approval)
        } label: {
            Label("Run", systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(!allows("once", for: approval) || !canRespond(approval.status))
    }

    @ViewBuilder
    private func allowButtons(_ approval: ApprovalActivity) -> some View {
        if allows("session", for: approval) {
            Button("Allow session") {
                send("session", for: approval)
            }
            .buttonStyle(.bordered)
            .disabled(!canRespond(approval.status))
        }

        if allows("always", for: approval) {
            Button("Always allow") {
                alwaysShown = approval
                confirmAlways = true
            }
            .buttonStyle(.bordered)
            .disabled(!canRespond(approval.status))
        }
    }

    private func rejectButton(_ approval: ApprovalActivity) -> some View {
        Button("Reject", role: .destructive) {
            send("deny", for: approval)
        }
        .buttonStyle(.bordered)
        .disabled(!allows("deny", for: approval) || !canRespond(approval.status))
    }

    /// Reject, and tell Hermes what to do instead: the words steer the
    /// waiting turn, then the command is rejected (Hermes' TUI has the same
    /// choice wherever Deny is offered).
    @ViewBuilder
    private func insteadControls(_ approval: ApprovalActivity) -> some View {
        if allows("deny", for: approval) {
            if tellsInstead {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(
                        AppLocalization.string("What should Hermes do instead?", table: .chat),
                        text: $instead,
                        axis: .vertical
                    )
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($insteadFocused)
                    .submitLabel(.send)
                    .onSubmit { sendInstead(approval) }
                    HStack(spacing: 8) {
                        Button(AppLocalization.string("Reject and send", table: .chat), role: .destructive) {
                            sendInstead(approval)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canRespond(approval.status) || !instead.contains(where: { !$0.isWhitespace }))
                        Button("Cancel") {
                            tellsInstead = false
                            insteadFocused = false
                        }
                        .buttonStyle(.borderless)
                        Spacer(minLength: 0)
                    }
                    .scaledFont(.subheadline.weight(.medium))
                }
            } else {
                Button {
                    tellsInstead = true
                    insteadFocused = true
                } label: {
                    Label(AppLocalization.string("Tell Hermes what to do instead", table: .chat), systemImage: "text.bubble")
                }
                .buttonStyle(.borderless)
                .scaledFont(.footnote.weight(.medium))
                .disabled(!canRespond(approval.status))
            }
        }
    }

    private func sendInstead(_ approval: ApprovalActivity) {
        let words = instead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, allows("deny", for: approval), canRespond(approval.status) else { return }
        tellsInstead = false
        insteadFocused = false
        instead = ""
        Task { await appState.rejectApprovalAndSteer(messageId: message.id, instruction: words, shown: approval) }
    }

    private func allows(_ choice: String, for approval: ApprovalActivity) -> Bool {
        let choices = approval.choices ?? (approval.smartDenied ? ["once", "deny"] : ["once", "session", "always", "deny"])
        if choice == "always" && !approval.allowPermanent { return false }
        return choices.contains(choice)
    }

    private func canRespond(_ status: ApprovalActivity.Status) -> Bool {
        status == .pending || status == .error
    }

    private func send(_ choice: String, for approval: ApprovalActivity) {
        guard allows(choice, for: approval), canRespond(approval.status) else { return }
        Task { await appState.respondToApproval(messageId: message.id, choice: choice, shown: approval) }
    }

    private func decisionTitle(_ choice: String) -> String {
        switch choice {
        case "once": return AppLocalization.string("Approved once", table: .chat)
        case "session": return AppLocalization.string("Approved for this session", table: .chat)
        case "always": return AppLocalization.string("Always allowed")
        case "deny": return AppLocalization.string("Rejected", table: .chat)
        default: return choice
        }
    }

    private func statusTitle(for status: ApprovalActivity.Status) -> String {
        switch status {
        case .pending: return AppLocalization.string("APPROVAL NEEDED")
        case .submitting: return AppLocalization.string("SENDING DECISION")
        case .approved: return AppLocalization.string("APPROVED", table: .chat)
        case .rejected: return AppLocalization.string("REJECTED", table: .chat)
        case .expired: return AppLocalization.string("EXPIRED", table: .chat)
        case .error: return AppLocalization.string("TRY AGAIN")
        }
    }

    private func statusColor(for status: ApprovalActivity.Status) -> Color {
        switch status {
        case .pending, .submitting: return .conduitAttention
        case .approved: return .green
        case .rejected, .expired, .error: return .red
        }
    }
}

/// Private-input prompt: a sudo password, a secret, a password-manager
/// unlock, a website's login or its one-time code. What the user types lives
/// only in this view's state: it is handed to AppState once on submit and
/// cleared, never stored on the message.
struct InputPromptCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed (`ChatRowState`).
    private var appState: AppState { rowActions.required }
    /// The typed secret. Deliberately view state only — never AppState, the
    /// message model or any cache — even though a lazy transcript can drop
    /// it if the row scrolls far away: retyping is the accepted cost of the
    /// value never outliving this card.
    @State private var value = ""
    /// vault.save_login: the account's email or username (the password is
    /// `value`). View state only, like `value`.
    @State private var identifier = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        if let prompt = message.inputPrompt {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: iconName(for: prompt.kind))
                            .foregroundStyle(statusColor(for: prompt.status))
                            .accessibilityHidden(true)
                        CardHeaderCaption(timestamp: message.timestamp) {
                            Text(statusTitle(for: prompt.status))
                                .accessibilityAddTraits(.isHeader)
                                .scaledFont(.caption2.weight(.bold))
                                .tracking(0.5)
                                .foregroundStyle(statusColor(for: prompt.status))
                        }
                        if prompt.status == .submitting {
                            ProgressView().controlSize(.small)
                        } else if prompt.status == .expired {
                            Image(systemName: "clock.badge.xmark")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(prompt.title)
                        .scaledFont(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let note = explanation(for: prompt) {
                    Text(note)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let detail = detail(for: prompt), !detail.isEmpty {
                    SelectableTextView(
                        text: detail,
                        font: .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1, in: sizeCategory, from: columnText).pointSize, weight: .regular),
                        textColor: .label,
                        maximumNumberOfLines: 5
                    )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                switch prompt.status {
                case .submitted:
                    Label(AppLocalization.string("Sent"), systemImage: "checkmark")
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                case .skipped:
                    Label(AppLocalization.string("Skipped"), systemImage: "forward")
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                case .expired:
                    Text(prompt.error.flatMap { $0.isEmpty ? nil : $0 }
                         ?? AppLocalization.string("This request is no longer active."))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                case .pending, .submitting, .error:
                    fields(for: prompt)

                    HStack(spacing: 8) {
                        Button {
                            submit(prompt)
                        } label: {
                            Label(sendTitle(for: prompt.kind), systemImage: "paperplane.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!prompt.isAnswerable || answer(for: prompt) == nil)

                        Spacer(minLength: 0)

                        Button(skipTitle(for: prompt.kind)) {
                            skip(prompt)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!prompt.isAnswerable)
                    }
                    .scaledFont(.subheadline.weight(.medium))
                }

                if prompt.status == .error, let error = prompt.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
            .announcesError(prompt.error, key: message.id)
            .padding(16)
            .chatCard(cornerRadius: 22, tint: statusColor(for: prompt.status).opacity(0.08))
            .onChange(of: prompt.status) { _, status in
                // Drop the typed value once the request is settled either
                // way. A failed send (.error) keeps it so the user can retry
                // without retyping; it never leaves this view's state.
                if status == .submitted || status == .skipped || status == .expired {
                    value = ""
                    identifier = ""
                }
            }
        }
    }

    @ViewBuilder
    private func fields(for prompt: InputPromptActivity) -> some View {
        switch prompt.kind {
        case .vaultSaveLogin:
            // No .username / .password content types: once the card
            // settles, iOS would offer to save the site's login to the
            // keychain under Conduit's own domain.
            TextField(AppLocalization.string("Email or username", table: .chat), text: $identifier)
                .privacySensitive()
                .accessibilityHint(AppLocalization.string("Save & sign in gives Hermes this login for the site. The model never sees the password.", table: .chat))
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .onSubmit { fieldFocused = true }
                .inputPromptField()
                .disabled(!prompt.isAnswerable)
            SecureField(placeholder(for: prompt.kind), text: $value)
                .accessibilityHint(AppLocalization.string("Save & sign in gives Hermes this login for the site. The model never sees the password.", table: .chat))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($fieldFocused)
                .submitLabel(.send)
                .onSubmit { submit(prompt) }
                .inputPromptField()
                .disabled(!prompt.isAnswerable)
        case .vaultCode:
            // Shown as typed, like Hermes Desktop: a short code is not worth
            // masking and a typo must be visible. .oneTimeCode offers the
            // code a text message or email just brought; letters come first
            // because an email's code can have them.
            TextField(placeholder(for: prompt.kind), text: $value)
                .accessibilityHint(AppLocalization.string("Enter code has Hermes type it into the page. The model never sees it.", table: .chat))
                .privacySensitive()
                .textContentType(.oneTimeCode)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($fieldFocused)
                .submitLabel(.send)
                .onSubmit { submit(prompt) }
                .inputPromptField()
                .disabled(!prompt.isAnswerable)
        case .sudo, .secret, .vaultUnlock:
            // No .textContentType(.password): it would offer to save
            // a sudo or password-manager master password to the
            // system keychain.
            SecureField(placeholder(for: prompt.kind), text: $value)
                .accessibilityHint(AppLocalization.string("Send gives Hermes this value. Skip lets it continue without one.", table: .chat))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($fieldFocused)
                .submitLabel(.send)
                .onSubmit { submit(prompt) }
                .inputPromptField()
                .disabled(!prompt.isAnswerable)
        }
    }

    private func submit(_ prompt: InputPromptActivity) {
        guard prompt.isAnswerable, let answer = answer(for: prompt) else { return }
        fieldFocused = false
        Task { await appState.respondToInputPrompt(messageId: message.id, value: answer) }
    }

    /// What Send gives Hermes, or nil while there is nothing to send.
    private func answer(for prompt: InputPromptActivity) -> String? {
        switch prompt.kind {
        case .vaultSaveLogin:
            return InputPromptActivity.loginAnswer(identifier: identifier, password: value)
        case .vaultCode:
            let code = InputPromptActivity.codeAnswer(value)
            return code.isEmpty ? nil : code
        case .sudo, .secret, .vaultUnlock:
            // Sent untrimmed: a password may legitimately contain spaces.
            return hasValue ? value : nil
        }
    }

    /// Whitespace alone is not an answer (Hermes would store it as the
    /// secret); only a real value enables Send. Deliberate trade-off: an
    /// all-space password cannot be entered here, while one merely
    /// containing spaces is sent untrimmed.
    private var hasValue: Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func skip(_ prompt: InputPromptActivity) {
        guard prompt.isAnswerable else { return }
        value = ""
        identifier = ""
        fieldFocused = false
        Task { await appState.respondToInputPrompt(messageId: message.id, value: nil) }
    }

    private func detail(for prompt: InputPromptActivity) -> String? {
        switch prompt.kind {
        case .sudo: return prompt.command
        case .secret: return prompt.envVar
        case .vaultUnlock, .vaultCode: return nil
        // The exact origin, so the user sees which site gets the login.
        case .vaultSaveLogin: return prompt.origin
        }
    }

    private func explanation(for prompt: InputPromptActivity) -> String? {
        switch prompt.kind {
        case .vaultSaveLogin:
            return AppLocalization.string("Hermes reached this sign-in page and has no login for it. It's saved encrypted where Hermes runs and filled into the page; the model never sees the password.", table: .chat)
        case .vaultCode:
            return AppLocalization.string("The site is asking for a one-time code from a text message, email or authenticator app. Hermes types it into the page; the model never sees it.", table: .chat)
        case .sudo, .secret, .vaultUnlock:
            return nil
        }
    }

    private func iconName(for kind: InputPromptActivity.Kind) -> String {
        switch kind {
        case .sudo: return "lock.shield"
        case .secret: return "key"
        case .vaultUnlock: return "lock.rectangle.stack"
        case .vaultSaveLogin: return "person.badge.key"
        case .vaultCode: return "number"
        }
    }

    private func placeholder(for kind: InputPromptActivity.Kind) -> String {
        switch kind {
        case .sudo: return AppLocalization.string("sudo password", table: .chat)
        case .secret: return AppLocalization.string("Secret value", table: .chat)
        case .vaultUnlock: return AppLocalization.string("Master password")
        case .vaultSaveLogin: return AppLocalization.string("Password")
        // Not "Code": some languages read that key as program code.
        case .vaultCode: return AppLocalization.string("Verification code")
        }
    }

    private func sendTitle(for kind: InputPromptActivity.Kind) -> String {
        switch kind {
        case .vaultSaveLogin: return AppLocalization.string("Save & sign in", table: .chat)
        case .vaultCode: return AppLocalization.string("Enter code", table: .chat)
        case .sudo, .secret, .vaultUnlock: return AppLocalization.string("Send")
        }
    }

    private func skipTitle(for kind: InputPromptActivity.Kind) -> String {
        switch kind {
        case .vaultSaveLogin: return AppLocalization.string("Don't save", table: .chat)
        case .sudo, .secret, .vaultUnlock, .vaultCode: return AppLocalization.string("Skip")
        }
    }

    private func statusTitle(for status: InputPromptActivity.Status) -> String {
        switch status {
        case .pending: return AppLocalization.string("INPUT NEEDED", table: .chat)
        case .submitting: return AppLocalization.string("SENDING")
        case .submitted: return AppLocalization.string("SENT", table: .chat)
        case .skipped: return AppLocalization.string("SKIPPED", table: .chat)
        case .expired: return AppLocalization.string("EXPIRED", table: .chat)
        case .error: return AppLocalization.string("TRY AGAIN")
        }
    }

    private func statusColor(for status: InputPromptActivity.Status) -> Color {
        switch status {
        case .pending, .submitting: return .conduitAttention
        case .submitted: return .green
        case .skipped: return .secondary
        case .expired, .error: return .red
        }
    }
}

private extension View {
    /// The input card's field well.
    func inputPromptField() -> some View {
        padding(10)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Live Turn Rows

/// The running turn's open thinking card, at the end of the transcript.
/// TranscriptModel decides that it shows; its text comes from
/// `LiveTurnProjection`, which publishes at streaming cadence, so those
/// ticks re-render this row instead of ChatView's body. Chronology matches
/// the settled transcript: thinking streams at the tail, before the answer.
struct ChatLiveThinkingRow: View {
    @ObservedObject var projection: LiveTurnProjection
    let author: String

    var body: some View {
        if let segment = projection.reasoningSegment {
            ThinkingCard(
                message: ChatMessage(
                    id: segment.id,
                    role: .reasoning,
                    content: segment.content,
                    timestamp: segment.timestamp,
                    author: author
                ),
                live: true,
                streaming: true
            )
        }
    }
}

/// The reply streaming in, its text from the live projection likewise.
struct ChatLiveStreamingRow: View {
    @ObservedObject var projection: LiveTurnProjection
    /// Still being written ("Responding", not "Finishing").
    let isActive: Bool

    var body: some View {
        if !projection.streamingText.isEmpty {
            StreamingBubble(text: projection.streamingText, active: isActive)
        }
    }
}

// MARK: - Streaming Bubble

struct StreamingBubble: View {
    let text: String
    let active: Bool
    @Environment(\.chatRowState) private var rowState
    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    @Environment(\.chatRowActions) private var rowActions
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }

    var body: some View {
        let identity = rowState.agentIdentity
        return VStack(alignment: .leading, spacing: 6) {
            // Streaming uses the same reading column and Markdown renderer as
            // a completed reply. Only the active mark/status changes, so the
            // final message settles in rather than swapping presentation.
            HStack(spacing: 8) {
                ConduitAgentMark(
                    isActive: true,
                    identity: identity
                )

                Text(identity.name)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(active ? AppLocalization.string("Responding", table: .chat) : AppLocalization.string("Finishing", table: .chat))
                    .scaledFont(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                ProgressView()
                    .controlSize(.mini)
                    .tint(.conduitAccent)
            }

            StreamingText(
                text: text,
                active: active,
                gatewayMediaDataURL: { path in
                    // The chat's own reader: a far chat's files are on its dashboard.
                    if let gatewayMediaFiles { return await gatewayMediaFiles.dataURL(for: path) }
                    return await appState.gatewayMediaDataURL(for: path, profile: rowState.activeProfile)
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Empty State

/// "Opening conversation…" while Hermes sends a chat Conduit has nothing
/// to draw for yet (issue 3148), and over a chat picked in the saved list
/// while Conduit connects. It waits out `ResyncGrace.duration`, so a quick
/// open doesn't flash it (unless it takes over from the notification pill,
/// see `skipsGrace`), and after `slowAfter` says the connection is
/// slow, rather than leaving a spinner with no word on why. Its height
/// stays the same throughout: the scroller measures the row once.
struct ChatOpeningStatus: View {
    /// The row's height: the line and the slow note under it.
    static let height: CGFloat = 64
    static let slowAfter: Duration = .seconds(6)

    /// It takes over from the notification-open pill, which shows at
    /// once: it skips the grace, so nothing blank sits between them.
    var skipsGrace = false

    private enum Stage { case waiting, opening, slow }
    @State private var stage = Stage.waiting

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Opening conversation…")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text("Still loading. This can take a moment on a slow connection.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .opacity(stage == .slow ? 1 : 0)
                .accessibilityHidden(stage != .slow)
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .top)
        .padding(.horizontal, 24)
        .opacity(stage == .waiting ? 0 : 1)
        .animation(.easeOut(duration: 0.2), value: stage)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(stage == .waiting)
        .accessibilityIdentifier("chat-opening-status")
        .task {
            if !skipsGrace {
                try? await Task.sleep(for: ResyncGrace.duration)
            }
            guard !Task.isCancelled else { return }
            stage = .opening
            AccessibilityNotification.Announcement(AppLocalization.string("Opening conversation…")).post()
            try? await Task.sleep(for: max(.zero, Self.slowAfter - ResyncGrace.duration))
            guard !Task.isCancelled else { return }
            stage = .slow
        }
    }
}

/// A New Chat Hermes hasn't created yet, drawn as the live transcript draws
/// an empty chat, so the real one takes its place without a jump.
private struct PendingNewChatView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.v2ComposerRests) private var composerFloats

    var body: some View {
        ScrollView {
            LazyVStack(spacing: ChatStepStyle.transcriptRowSpacing) {
                Color.clear
                    .frame(height: 1)
                // A message sent before Hermes created the chat waits in it.
                if let pending = appState.pendingComposerSendOnScreen {
                    PendingComposerSendBubble(pending: pending)
                } else {
                    EmptyChatState().padding(.top, 60)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
        }
        .modifier(V2SoftTopScrollEdge(isOn: composerFloats, underChatHeader: true))
        .accessibilityIdentifier("pending-new-chat")
    }
}

struct EmptyChatState: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 18) {
            ConduitAppIconArtwork(
                assetName: appState.appIconChoice.previewAssetName,
                size: 62
            )
            VStack(spacing: 6) {
                Text("Start a conversation")
                    .scaledFont(.title3.weight(.semibold))
                Text("Conduit is ready when you are.")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(28)
        .conduitGlassSurface(cornerRadius: 28, tint: .conduitAccent.opacity(0.06))
    }
}
struct ConduitAgentMark: View {
    var isActive = false
    /// Required on purpose: a call site that forgets it would render a
    /// workspace face inside a Bot Chat — the very bug this type exists to
    /// prevent — so the compiler catches the omission.
    let identity: ConversationAgentIdentity
    /// The ring and breath color: the profile's glow, else the gold accent.
    var glow: Color?

    /// One breath in and out: 1.1 s each way, eased at both ends.
    static let breathDuration: TimeInterval = 2.2
    /// The mark breathes for the whole turn, redrawing its glow each frame.
    /// A forever animation runs at the display's rate; 30 fps looks the same
    /// on a 30 pt avatar at half the frames or less.
    static let breathingFramesPerSecond: Double = 30

    /// 0 at rest, 1 at the full breath.
    static func breath(at elapsed: TimeInterval) -> CGFloat {
        CGFloat((1 - cos(2 * .pi * elapsed / breathDuration)) / 2)
    }

    var body: some View {
        if isActive {
            ConduitBreathing { breath in
                mark
                    .shadow(color: (glow ?? .conduitAccent).opacity(0.42), radius: 3 + 6 * breath)
                    .scaleEffect(1 + 0.06 * breath)
            }
        } else {
            // At rest the glow is invisible, so there's no shadow to draw:
            // this mark heads every answer in the chat.
            mark
        }
    }

    private var mark: some View {
        face
            .overlay {
                BotFaceShape()
                    .strokeBorder((glow ?? .conduitAccent).opacity(isActive ? 0.52 : 0.22), lineWidth: 1)
            }
    }

    /// Same size as ProfileAvatarView's default face (one shared constant);
    /// the bot face sizes itself to it.
    private static let faceSize: CGFloat = ProfileAvatarView.defaultSize

    /// A Bot Chat's agent wears the roster's own face — `BotAvatarView`, the
    /// one definition of the initial-on-color recipe, so the face's styling
    /// can never drift from the Bots tab (the initial keeps the captured
    /// label by design); ordinary conversations keep ProfileAvatarView's
    /// photo, else their profile's starter face, else the gold monogram.
    @ViewBuilder
    private var face: some View {
        if let botFace = identity.botFace {
            BotAvatarView(
                name: botFace.name,
                label: identity.name,
                colorString: botFace.colorString,
                image: botFace.image,
                size: Self.faceSize,
                face: botFace.starterFace.map(StarterFaces.face)
            )
        } else {
            ProfileAvatarView(profile: identity.profile, displayName: identity.name, url: identity.photoURL)
        }
    }
}

/// Breathes under the backdrop's rules: only while the app is active, and
/// not with Reduce Motion, in Low Power Mode or while the phone runs hot.
/// Each start (a new turn, or coming back to the app) begins at rest.
private struct ConduitBreathing<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var devicePower = DevicePowerState.shared
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        if ConduitBackdropMotionPolicy.shouldAnimate(
            drifts: true,
            sceneIsActive: scenePhase == .active,
            reduceMotion: reduceMotion,
            lowPowerMode: devicePower.isLowPowerModeEnabled,
            // It breathes only while the chat shows work in progress (a
            // turn, or compacting), never on an idle screen left alone, so
            // the backdrop's idle pause doesn't apply.
            idle: false,
            thermalState: devicePower.thermalState
        ) {
            ConduitBreathingTimeline(content: content)
        } else {
            content(0)
        }
    }
}

/// Drives a breath from the moment it appears, so each turn's breathing
/// starts at rest. Timed by system uptime like the backdrop, so a clock
/// change mid-turn can't jump the phase.
private struct ConduitBreathingTimeline<Content: View>: View {
    @State private var startedAt = ProcessInfo.processInfo.systemUptime
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / ConduitAgentMark.breathingFramesPerSecond)) { _ in
            content(ConduitAgentMark.breath(at: ProcessInfo.processInfo.systemUptime - startedAt))
        }
    }
}

/// V2 (iOS 26): the transcript (or a pushed page's list) fades out under the
/// header instead of the navigation bar's edge ending it at a line.
/// A chat's transcript (`underChatHeader`) fades out under the chat's header
/// before iOS 26 too: its text turns transparent across the navigation bar,
/// as under a bar's fade (`V2LegacyEdgeBar`), rather than a material
/// drawn behind the header.
struct V2SoftTopScrollEdge: ViewModifier {
    let isOn: Bool
    var underChatHeader = false
    /// A chat's or a group room's transcript, a collection view that sets
    /// its iOS 26 soft edge itself (TranscriptViewController's
    /// applyEdgeEffect): on it, only the fade before iOS 26 is this
    /// modifier's.
    var setsOwnEdge = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if isOn && !setsOwnEdge {
                content.scrollEdgeEffectStyle(.soft, for: .top)
            } else {
                content
            }
        } else {
            if isOn && underChatHeader {
                content.mask { headerFade }
            } else {
                content
            }
        }
    }

    /// Opaque below the navigation bar, fading out to clear across it.
    private var headerFade: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.15), location: 0.45),
                        .init(color: .black, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: proxy.safeAreaInsets.top)
                Color.black
            }
            .ignoresSafeArea()
        }
    }
}

extension View {
    /// A card inside the transcript (a question, an approval, a call): a
    /// faint fill in its tint with a hairline, like the settings cards. Not
    /// glass: glass redraws what is behind it on every frame the content
    /// under it moves, so each glass card cost a redraw per frame of scroll.
    func chatCard(cornerRadius: CGFloat, tint: Color = .clear) -> some View {
        background(tint, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .settingsCard(cornerRadius: cornerRadius)
    }
}

/// The running turn's tool and when it began, as the working line shows
/// them: looked through the transcript again only when it changed (its
/// chat or revision) or the turn started or ended, not on every AppState
/// publish (audit 1722).
@MainActor
final class ChatTurnScanCache {
    private struct Key: Equatable {
        let chat: ObjectIdentifier
        let revision: UInt64
        let isBusy: Bool
    }
    private var key: Key?
    private var value: (tool: ToolActivity?, startedAt: Date?, bar: ToolStepBar?) = (nil, nil, nil)
    /// How many times the transcript was looked through, for tests.
    private(set) var lookups = 0

    func scan(_ appState: AppState) -> (tool: ToolActivity?, startedAt: Date?, bar: ToolStepBar?) {
        let now = Key(chat: ObjectIdentifier(appState.shownChat), revision: appState.chatTranscriptRevision,
                      isBusy: appState.isBusy)
        if now == key { return value }
        key = now
        if now.isBusy { lookups += 1 }
        guard now.isBusy else {
            value = (nil, nil, nil)
            return value
        }
        let step = ChatView.runningStep(in: appState.messages)
        value = (
            step?.tool,
            ChatView.turnStart(in: appState.messages),
            step.flatMap { step in step.tool.flatMap { ToolStepBar($0, timestamp: step.timestamp) } }
        )
        return value
    }
}
