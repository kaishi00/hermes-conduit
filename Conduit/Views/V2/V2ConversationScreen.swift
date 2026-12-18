//
//  V2ConversationScreen.swift
//  Conduit
//
//  The open conversation, pushed over Chats (or Bots for a bot's chat) with
//  the tab bar hidden. The same ChatView and GroupChatView the drawer shell
//  showed; only the header changes: Back replaces the drawer button, and a
//  child session (a call's job, a chat's call) gets a gold link back to the
//  conversation it came from.
//

import SwiftUI
import os

private struct V2ComposerRestsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// V2's conversation: the composer rests as a slim bar beside the voice
    /// button and expands while it is in use.
    var v2ComposerRests: Bool {
        get { self[V2ComposerRestsKey.self] }
        set { self[V2ComposerRestsKey.self] = newValue }
    }
}

/// Whether a resting composer has expanded, so the voice button beside it
/// can step aside.
struct V2ComposerExpandedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The resting composer bar's height (0 while it is expanded), so the voice
/// button beside it stays centred on it when the bar grows past the
/// button: a placeholder that wraps (a long translation), a large Text Size.
struct V2RestingComposerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Whether someone is typing in a resting composer (it has focus; on a Mac
/// or a hardware keyboard, words too, since the field keeps focus
/// after a send), so the minimised call bar steps aside. Only typing hides it:
/// a running turn or a notice also expands the composer, and hiding the bar
/// then left a call started from the chat with no way back (#695).
struct V2ComposerTypingKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// A Bot Chat and its workstreams show in one pushed screen (the
/// conversation in the Bots stack), so going between them pushes nothing:
/// the screen slides the new chat's transcript in instead, a workstream from
/// the trailing edge and Back to its Bot Chat from the leading one
/// (`TranscriptSwapMotion`).
enum BotChatSwap: Equatable {
    case forward
    case back

    struct Shown: Equatable {
        /// The bot whose Bot Chat shows, if one does.
        var botChat: String?
        /// The bot whose workstream shows, if one does.
        var workstreamOf: String?
        /// That workstream's chat, which tells one of a bot's workstreams
        /// from another.
        var workstream: String?
    }

    /// What the screen watches to hear of a swap: the chat the transcript
    /// draws changes when an open is asked for, the open chat's id once
    /// Hermes has it, a moment later.
    struct Watched: Equatable {
        var openChat: String?
        var drawn: String
    }

    static func direction(from old: Shown, to new: Shown) -> BotChatSwap? {
        if let bot = old.botChat ?? old.workstreamOf, same(bot, new.workstreamOf) { return .forward }
        if let bot = old.workstreamOf, same(bot, new.botChat) { return .back }
        return nil
    }

    /// The slide for the chat now placed as `shown`, after `last`, and
    /// the placement to keep. The drawn chat's id alone (`opened` false)
    /// may not place a chat yet: that keeps the last placement, so the
    /// open chat's id can still ask for the slide. The same placement
    /// heard twice asks once.
    static func heard(_ shown: Shown, after last: Shown, opened: Bool) -> (swap: BotChatSwap?, shown: Shown) {
        guard opened || shown != Shown() else { return (nil, last) }
        guard shown != last else { return (nil, last) }
        return (direction(from: last, to: shown), shown)
    }

    /// A swipe toward the trailing edge, mostly sideways and far enough.
    static func isBackSwipe(_ translation: CGSize) -> Bool {
        translation.width > 80 && abs(translation.height) < translation.width * 0.6
    }

    private static func same(_ a: String, _ b: String?) -> Bool {
        guard let b else { return false }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }
}

struct V2ConversationScreen: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2Shell) private var shell
    @State private var composerExpanded = false
    /// Someone is typing in the composer, which stays expanded on a wide
    /// window: the swipe back waits, so a caret dragged along a line stays.
    @State private var composerTyping = false
    /// The last resting bar's height: kept while the composer is expanded,
    /// so the button doesn't move as it steps aside.
    @State private var restingComposerHeight: CGFloat = 0
    @AppStorage(V2ChatListPreference.key) private var chatListBeside = V2ChatListPreference.defaultValue
    /// The round button beside the resting composer is the chat's call;
    /// it fades while the composer is open for typing, whose own waveform
    /// is the call then.
    private var hidesVoiceButton: Bool { composerExpanded }
    @ObservedObject private var voiceMessages = VoiceMessageRecorder.shared
    @State private var chatTitlePendingRename: SessionSummary?
    @State private var chatTitlePendingDeletion: SessionSummary?
    @State private var confirmsRoomDisband = false
    /// The ended room someone else hosts whose Delete, from the menu,
    /// waits for its confirmation.
    @State private var roomCopyPendingDelete: RoomCopy?
    @State private var showsRoomInfo = false
    @State private var choosesRoomPicture: GroupRoomPictureRequest?
    @State private var showsRoomSettings = false
    /// The open chat's ids while its Artifacts sheet shows.
    @State private var artifactSessionIDs: ArtifactSheetIDs?
    /// Edit Bot from a Bot Chat's ⋯ menu (Eric 2026-11-03).
    @State private var editedBot: BotEditorSheet.Mode?
    /// Change Folder… from the ⋯ menu: the folder picker for the chat on screen.
    @State private var changesFolder = false
    /// Why Hermes didn't move the chat to the folder picked.
    @State private var folderMoveFailure: String?
    /// A refusal that came back while the picker was still closing: shown once it's gone.
    @State private var pendingFolderMoveFailure: String?
    /// The chat the picker opened for: a pick never moves another one.
    @State private var folderPickerChat: String?
    /// The bot's screen, opened from the menu (Bot Screen).
    @State private var screenTarget: BotScreenTarget?
    /// What a save from there couldn't do, said as the Bots list says it.
    @State private var editBotWarning: String?
    @State private var pendingEditBotWarning: String?
    /// Edit Bot tapped in the bot's overview: the editor opens once the
    /// overview has gone.
    @State private var editAfterOverview: BotProfile?
    /// Artifacts beside the chat, on a window wide enough for both.
    @AppStorage(ChatSidePanel.key) private var sidePanelOpen = false
    @AppStorage(ChatSidePanel.widths.key) private var storedSidePanelWidth = Double(ChatSidePanel.widths.standard)
    /// The panel's width while its line is dragged (`ColumnDivider`).
    @State private var draggedSidePanelWidth: CGFloat?
    @State private var sidePanelTab: ArtifactsTab = .made
    /// The chat's ids when the panel opened, and its dashboard when it's
    /// another combined dashboard's chat open in place.
    @State private var sidePanelIDs: [String] = []
    @State private var sidePanelFar: FarChatOwner?
    @State private var screenWidth: CGFloat = 0
    /// Whether `screenWidth` stays put while a bot's screen in full screen
    /// has the iPhone turned: not for a screen that opened during it.
    @State private var holdsWidth = true
    /// The Bot Chat's Work panel: beside the chat on a window with room,
    /// else a sheet.
    @State private var workPanelOpen = false
    /// Waits in other chats, read for the Needs you button a Duo's status
    /// strip shows in a pushed chat (issue 3593); 0 elsewhere.
    @State private var stripWaits = 0
    @State private var showsNeedsYou = false
    /// Which Bot Chat or workstream the screen showed last, so going from
    /// one to the other slides (`BotChatSwap`).
    @State private var shownChat = BotChatSwap.Shown()
    /// Plays that slide on the transcript's own view, where it doesn't
    /// wait for the main thread the swap keeps busy.
    @State private var swapMotion = TranscriptSwapMotion()
    @State private var coverFade = BotChatCoverFade()
    /// The swipe back in progress, which the chat follows (`ChatBackSwipe`).
    @State private var backSwipe = ChatBackSwipe()
    /// This Bot Chat grew out of its portrait on Bots Home.
    @Environment(\.botChatZoomed) private var botChatZoomed
    @Environment(\.dismiss) private var dismiss

    /// The bot whose Work panel can open: the open Bot Chat's.
    private var workProfile: String? {
        appState.activeRoomSurface == nil && appState.chatServesBotWorkstreams ? appState.chatBotChatProfile : nil
    }
    private var showsWorkPanel: Bool {
        workPanelOpen && fitsSidePanel && panelHasRoom && workProfile != nil && appState.botChatComingOverAnother == nil
    }

    /// A panel opens beside the chat, not as a sheet: on a window with the
    /// room, or a Duo half open as a book, where the chat and its panel
    /// meet at the crease (taking the list's half when it's beside).
    private var fitsSidePanel: Bool { foldHalves != nil || panelTakesFoldHalf || ChatSidePanel.fits(width: screenWidth) }
    /// The panel has its room now: the list's half is the chat's already.
    private var panelHasRoom: Bool { foldHalves != nil || (!panelTakesFoldHalf && ChatSidePanel.fits(width: screenWidth)) }
    /// A Duo half open as a book across this screen: the chat in one half,
    /// a panel in the other (issue 3593). The shell's reading, once it has
    /// set the list aside and this screen spans its width.
    private var foldHalves: WindowFold.Halves? { shell.foldHalves }
    /// A Duo's outer screen, this chat pushed over its tab: the toolbar
    /// stands in the status strip in the tabs' place (issue 3593).
    private var showsStripNeedsYouSlot: Bool {
        // Not gated on offersNeedsYouList: the screen doesn't redraw for the
        // store, so another dashboard's first wait would miss it; with
        // nothing waiting the count is 0 anyway.
        shell.hasStatusStrip && !shell.isSplit && shell.isTabActive
    }

    /// How far the title moves from the bar's centre to the chat's half,
    /// half open as a book with a panel beside the chat; 0 otherwise.
    private var titleFoldShift: CGFloat {
        guard let foldHalves, showsSidePanel || showsWorkPanel else { return 0 }
        return -(foldHalves.crease + foldHalves.trailing) / 2
    }
    /// Half open as a book with the list beside: a panel takes its half.
    private var panelTakesFoldHalf: Bool { shell.listBesideByFold }
    /// As wide as the user dragged it, less on a window without the room;
    /// the trailing half of a book's crease.
    private var sidePanelWidth: CGFloat {
        if let foldHalves { return foldHalves.trailing }
        // A width dragged as the window narrows goes through the same bounds.
        return ChatSidePanel.widths.resolved(draggedSidePanelWidth.map { Double($0) } ?? storedSidePanelWidth, window: screenWidth, keeping: V2SplitLayout.minimumChatWidth)
    }
    /// What the shell sets the list aside for, half open as a book: a
    /// panel this chat would show beside it. Only the tab on screen asks.
    private var wantsFoldHalf: Bool {
        // Not while Settings covers the chat: its panel can't be seen.
        guard panelTakesFoldHalf, shell.isTabActive, !shell.isChatCovered,
              appState.botChatComingOverAnother == nil else { return false }
        return (workPanelOpen && workProfile != nil) || (sidePanelOpen && appState.activeRoomSurface == nil)
    }
    private var showsSidePanel: Bool {
        sidePanelOpen && fitsSidePanel && panelHasRoom && appState.activeRoomSurface == nil && !showsWorkPanel
            // The chat open before keeps its panels until the coming one lands.
            && appState.botChatComingOverAnother == nil
    }

    private var parent: SessionSummary? {
        guard appState.activeRoomSurface == nil,
              let session = appState.chatOnScreenSessionSummary,
              // A far chat's parent is in its own dashboard's list, not
              // this one's.
              session.combinedDashboardID == nil else { return nil }
        return appState.nestingParent(of: session)
    }

    /// The chat column's width, beside Artifacts when they show.
    private var chatColumnWidth: CGFloat {
        if showsSidePanel || showsWorkPanel, let foldHalves { return foldHalves.leading }
        return showsSidePanel || showsWorkPanel ? screenWidth - sidePanelWidth - 1 : screenWidth
    }

    /// Expanded on a Mac and on an iPad with the room, so the voice button
    /// stays beside it; resting on an iPhone (#1483).
    private var composerStaysExpanded: Bool {
        ComposerLayout.staysExpanded(width: chatColumnWidth)
    }

    @ViewBuilder private var conversation: some View {
        if appState.activeRoomSurface != nil {
            // Keyed by room: another room starts with its own draft.
            GroupChatView()
                .id(appState.activeRoomSurface?.room.roomID)
                .environment(\.v2ComposerRests, true)
                .environment(\.composerStaysExpanded, composerStaysExpanded)
        } else {
            // A Bot Chat and its workstreams share this screen: one's
            // transcript slides in over the other's as a push or a pop
            // would.
            ChatView(swapMotion: swapMotion, coverFade: coverFade)
                .environment(\.v2ComposerRests, true)
                .environment(\.composerStaysExpanded, composerStaysExpanded)
        }
    }

    /// A sheet or prompt covers the chat: its notifications wait (issue 2064).
    /// Out of the body, whose modifier chain is near the type-checker's limit.
    private var sheetCoversChat: Bool {
        if screenTarget != nil || artifactSessionIDs != nil || chatTitlePendingRename != nil { return true }
        if chatTitlePendingDeletion != nil || editedBot != nil || changesFolder { return true }
        if workPanelOpen && !fitsSidePanel && workProfile != nil { return true }
        if showsRoomSettings || showsRoomInfo || confirmsRoomDisband { return true }
        return roomCopyPendingDelete != nil || choosesRoomPicture != nil
    }

    // The screen's view is built in steps, each its own property, so the
    // type checker reads one short chain at a time: as one body it was the
    // slowest function in the app to type-check (about 28 s per
    // architecture, 2026-12-04). The steps apply the same modifiers in the
    // same order as the single body did.
    var body: some View {
        sheetsLaidOver
        .modifier(ChatFolderPicker(
            changesFolder: $changesFolder,
            folderPickerChat: $folderPickerChat,
            folderMoveFailure: $folderMoveFailure,
            pendingFolderMoveFailure: $pendingFolderMoveFailure
        ))
        .alert(AppLocalization.string("Edit Bot"), isPresented: Binding(
            get: { editBotWarning != nil }, set: { if !$0 { editBotWarning = nil } }
        )) {
            Button(AppLocalization.string("OK"), role: .cancel) { editBotWarning = nil }
        } message: {
            Text(verbatim: editBotWarning ?? "")
        }
        .modifier(ConversationDialogs(
            chatTitlePendingRename: $chatTitlePendingRename,
            chatTitlePendingDeletion: $chatTitlePendingDeletion,
            confirmsRoomDisband: $confirmsRoomDisband,
            roomCopyPendingDelete: $roomCopyPendingDelete,
            choosesRoomPicture: $choosesRoomPicture,
            showsRoomSettings: $showsRoomSettings,
            showsRoomInfo: $showsRoomInfo
        ))
        // Group Settings asked for from a room's tile on Bots Home: once
        // that room is open here and Hermes has read its settings.
        .onChange(of: roomSettingsKey, initial: true) { _, _ in showRequestedRoomSettings() }
    }

    /// The chat beside its Artifacts or Work panel.
    private var columns: some View {
        HStack(spacing: 0) {
            chatColumn
            if showsSidePanel {
                if let foldHalves {
                    // The chat and the panel meet at a book's crease.
                    V2FoldCrease(width: foldHalves.crease)
                } else {
                    // Drags the panel's width (#1487).
                    ColumnDivider(
                        widths: ChatSidePanel.widths,
                        width: sidePanelWidth,
                        room: screenWidth - V2SplitLayout.minimumChatWidth - 1,
                        columnEdge: .trailing,
                        label: AppLocalization.string("Artifacts width", table: .chat),
                        stored: $storedSidePanelWidth,
                        live: $draggedSidePanelWidth
                    )
                }
                ChatSidePanel(sessionIDs: sidePanelIDs, far: sidePanelFar, tab: $sidePanelTab) {
                    sidePanelOpen = false
                }
                // The same id opened on another combined dashboard: the panel
                // reads that chat's artifacts, not the one it was opened beside.
                .onChange(of: appState.farChat) { _, far in
                    sidePanelIDs = appState.activeChatArtifactSessionIDs
                    sidePanelFar = far
                }
                .frame(width: sidePanelWidth)
                .transition(.conduitSlide(edge: .trailing, reduceMotion: reduceMotion))
            }
            if showsWorkPanel, let workProfile {
                if let foldHalves {
                    V2FoldCrease(width: foldHalves.crease)
                } else {
                    Divider()
                }
                // A workstream tapped here opens in the panel's place, the
                // Bot Chat staying where it is (issue 3771, mockup A).
                BotWorkPanel(
                    work: appState.chatBotWork,
                    profile: workProfile,
                    farDashboardID: appState.farChatDashboardID,
                    onClose: { workPanelOpen = false },
                    opensWorkstreamsBeside: true
                )
                .id("\(appState.farChatDashboardID?.uuidString ?? "")\u{1F}\(workProfile)")
                .frame(width: sidePanelWidth)
                .transition(.conduitSlide(edge: .trailing, reduceMotion: reduceMotion))
            }
        }
    }

    /// The columns' animations, the fold preference and the width tracking.
    private var columnsLaidOut: some View {
        columns
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: showsSidePanel)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: showsWorkPanel)
        // The half a panel wants from the shell while a Duo is half open
        // as a book.
        .preference(key: V2ChatPanelWantsFoldHalfKey.self, value: wantsFoldHalf)
        .background {
            GeometryReader { proxy in
                Color.clear
                    // Opened while a full screen holds the screens' widths
                    // (a push tapped as the phone turns back): this one
                    // never laid out in portrait, so it holds no width.
                    .onAppear {
                        screenWidth = proxy.size.width
                        holdsWidth = InterfaceOrientationGate.holdLeft == nil
                    }
                    // An iPhone turned sideways for a bot's screen in full
                    // screen keeps its Work panel where it was: moving it
                    // closed the screen opened from it.
                    .onChange(of: proxy.size.width) { _, width in
                        screenWidth = holdsWidth
                            ? InterfaceOrientationGate.layoutWidth(live: width, kept: screenWidth) : width
                    }
                    // Held: the window's width once the hold ends.
                    .task(id: proxy.size.width) {
                        let live = proxy.size.width
                        guard (live != screenWidth && screenWidth > 0) || !holdsWidth else { return }
                        await InterfaceOrientationGate.layoutReleased()
                        guard !Task.isCancelled else { return }
                        screenWidth = InterfaceOrientationGate.layoutWidth(live: live, kept: screenWidth)
                        holdsWidth = true
                    }
                    // The chat open before's Work closes under a Bot Chat
                    // on its way, and doesn't come back over the one that
                    // lands. (Here, off the screen's long modifier chain.)
                    .onChange(of: appState.botChatComingOverAnother) { _, coming in
                        if coming != nil { workPanelOpen = false }
                    }
                    // A workstream's Back beside the list: the Bot Chat it
                    // went to is known as one (issue 3771).
                    .onChange(of: appState.chatBotChatProfile) { _, _ in reopenWorkPanelIfReturning() }
            }
        }
    }

    /// What the screen follows while it's open: a revealed file, the chat
    /// drawn, the composer's preferences.
    private var followsChat: some View {
        columnsLaidOut
        // A file path tapped in a reply: the Folder tab beside the chat, or
        // in the chat's Artifacts sheet on a phone. The tab takes the path.
        .onChange(of: appState.workspaceReveal?.id) { _, id in
            guard id != nil, appState.activeRoomSurface == nil else { return }
            openArtifacts(tab: .folder)
        }
        .onAppear {
            // The other end of the shell's "Chat pushed" marker. It is the
            // screen being on screen, not its first painted frame; the
            // Animation Hitches track says whether that frame came late.
            ResponsivenessSignposts.signposter.emitEvent("Conversation appeared")
            sidePanelIDs = appState.activeChatArtifactSessionIDs
            sidePanelFar = appState.farChat
            shownChat = chatShown(byOpenChatToo: true)
            reopenWorkPanelIfReturning()
        }
        // With "Chat popped" and "Bots shown", a pop's steps on a trace.
        .onDisappear { ResponsivenessSignposts.signposter.emitEvent("Conversation disappeared") }
        .onChange(of: watchedChat) { old, new in
            let opened = old.openChat != new.openChat
            // The swap is heard of as the transcript draws the other chat,
            // so its slide is asked for before its rows land; the open
            // chat's id is the second chance, for a chat the drawn id
            // alone doesn't place.
            let heard = BotChatSwap.heard(chatShown(byOpenChatToo: opened), after: shownChat, opened: opened)
            if slidesBetweenChats, let swap = heard.swap {
                swapMotion.expect(swap, conversation: new.drawn)
            }
            shownChat = heard.shown
            guard opened else { return }
            sidePanelIDs = appState.activeChatArtifactSessionIDs
            sidePanelFar = appState.farChat
            // A workstream opened from the panel shows its own chat, and
            // the Bot Chat opens again without it, but for its Back beside
            // the list, which brings the Work list back.
            workPanelOpen = false
            reopenWorkPanelIfReturning()
        }
        .onPreferenceChange(V2ComposerExpandedKey.self) { expanded in
            composerExpanded = expanded
        }
        .onPreferenceChange(V2ComposerTypingKey.self) { typing in
            composerTyping = typing
        }
        .onPreferenceChange(V2RestingComposerHeightKey.self) { height in
            if height > 0 { restingComposerHeight = height }
        }
    }

    /// The navigation bar, the toolbar and the cover the sheets put on the
    /// chat's notifications.
    private var navigates: some View {
        followsChat
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // A workstream's chat goes back to the Bot Chat that started it,
        // by Back and by the edge swipe, not to the list under both.
        .navigationBarBackButtonHidden(workstreamGoesBack != nil)
        // Hiding Back doesn't stop the system's own swipes off the screen:
        // a Bot Chat's zoom from its portrait (a slow swipe went to Bots
        // Home, a quick one to the Bot Chat), and iOS 26's swipe from
        // anywhere. Only `backSwipe` goes back from a workstream.
        .background { SystemBackSwipeGate(blocked: workstreamGoesBack != nil) }
        // A swipe back let go can leave the list's hidden bar over the
        // chat (a Bot Chat or room grown from its portrait, Eric
        // 2026-11-06): the chat's title, Back and ⋯ come back. So does a
        // bar lost on a trip to another app or a resize (issue 3590).
        // With it, the probe that notes where each finger lands, for the
        // swipe home (one modifier: a second tipped the body past the
        // type checker's limit).
        .background {
            NavigationBarKeeper()
            SidewaysScrollTouchProbe()
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar { toolbarItems }
        // On a Duo's outer screen the tabs give way to a pushed chat's own
        // toolbar in the status strip: Needs you stays one tap away there
        // (issue 3593, mockup C). Only a change of the count redraws.
        .modifier(StripNeedsYou(slot: showsStripNeedsYouSlot, waits: $stripWaits, showsList: $showsNeedsYou))
        // The bot's overview and Edit Bot cover the chat too, and a room's
        // settings, info, picture picker and disband prompt cover the room
        // (issue 2064).
        .onChange(of: sheetCoversChat) { _, covered in
            appState.chatCoveredBySheet = covered
            // What came in under the sheet is read once it closes (#1579).
            if !covered { appState.clearShownChatNotifications() }
        }
        .onDisappear { appState.chatCoveredBySheet = false }
    }

    /// The overview, a bot's screen, Artifacts and Edit Bot sheets.
    private var sheetsLaidOver: some View {
        navigates
        .sheet(isPresented: Binding(
            // The chat open before's Work closes under a Bot Chat on its way.
            get: { workPanelOpen && !fitsSidePanel && workProfile != nil && appState.botChatComingOverAnother == nil },
            set: { if !$0 { workPanelOpen = false } }
        ), onDismiss: {
            if let bot = editAfterOverview {
                editAfterOverview = nil
                editedBot = .edit(bot)
            }
        }) {
            if let workProfile {
                // On a phone, the bot's overview: the same Work list, its
                // artifacts, and Chat, which is this chat.
                BotOverviewSheet(
                    work: appState.chatBotWork,
                    needsYou: appState.needsYou,
                    profile: workProfile,
                    farDashboardID: appState.farChatDashboardID,
                    onEdit: appState.farChat == nil && appState.botModePhase == .available && appState.isConnected
                        ? { (bot: BotProfile) in
                            editAfterOverview = bot
                            workPanelOpen = false
                        } : nil,
                    onChat: { workPanelOpen = false },
                    onClose: { workPanelOpen = false }
                )
                .environmentObject(appState)
            }
        }
        .sheet(item: $screenTarget) { target in
            BotScreenSheet(target: target)
                .environmentObject(appState)
        }
        .sheet(item: $artifactSessionIDs) { sheet in
            ChatArtifactsSheet(sessionIDs: sheet.ids, far: sheet.far, tab: sheet.tab) { artifactSessionIDs?.tab = $0 }
                .environmentObject(appState)
        }
        .sheet(item: $editedBot, onDismiss: {
            // Shown once the sheet is gone: an alert can't come up over it.
            editBotWarning = pendingEditBotWarning
            pendingEditBotWarning = nil
        }) { mode in
            // Editing makes no new chat: nothing to open when it closes.
            BotEditorSheet(mode: mode) { _, warning, _, _ in pendingEditBotWarning = warning }
                .environmentObject(appState)
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            workPanelOpen = false
            editAfterOverview = nil
            screenTarget = nil
            artifactSessionIDs = nil
            editedBot = nil
            pendingEditBotWarning = nil
            editBotWarning = nil
            showsRoomSettings = false
            showsRoomInfo = false
            chatTitlePendingRename = nil
            chatTitlePendingDeletion = nil
            confirmsRoomDisband = false
            roomCopyPendingDelete = nil
            choosesRoomPicture = nil
            showsNeedsYou = false
            changesFolder = false
            folderMoveFailure = nil
            pendingFolderMoveFailure = nil
            folderPickerChat = nil
        }
    }

    private var roomSettingsKey: String {
        "\(appState.activeRoomSurface?.room.roomID ?? "")|\(appState.canEditActiveRoomSettings)|\(appState.groupSettingsOnOpen.map { "\($0.roomID)@\($0.at.timeIntervalSinceReferenceDate)" } ?? "")|\(shell.isTabActive)"
    }

    private func showRequestedRoomSettings() {
        guard let request = appState.groupSettingsOnOpen, shell.isTabActive,
              request.shows(openRoomID: appState.activeRoomSurface?.room.roomID,
                            canEdit: appState.canEditActiveRoomSettings) else { return }
        appState.groupSettingsOnOpen = nil
        showsRoomSettings = true
    }

    /// The chat's ⋯ › Artifacts, or a tapped file path: beside the chat
    /// when the window has room, else the sheet.
    private func openArtifacts(tab: ArtifactsTab) {
        let ids = appState.activeChatArtifactSessionIDs
        let far = appState.farChat
        if fitsSidePanel {
            sidePanelIDs = ids
            sidePanelFar = far
            sidePanelTab = tab
            sidePanelOpen = true
            // One column beside the chat: Artifacts take the Work panel's.
            workPanelOpen = false
        } else if artifactSessionIDs?.tab != tab || tab == .made {
            // An open sheet on the other tab comes back on this one, where
            // its Folder takes the tapped path.
            artifactSessionIDs = ArtifactSheetIDs(ids: ids, far: far, tab: tab)
        }
    }

    /// The composer's own bottom padding, plus half of what the resting bar
    /// stands taller than the button, so the two share a centre line. Beside
    /// a composer that stays expanded, the button sits level with its
    /// bottom, by the controls row, however tall the draft grows.
    static func voiceButtonBottomPadding(restingComposerHeight: CGFloat, composerStaysExpanded: Bool = false) -> CGFloat {
        guard !composerStaysExpanded else { return 10 }
        return 10 + max(0, (restingComposerHeight - V2VoiceButton.diameter) / 2)
    }

    private var chatColumn: some View {
        ZStack {
            // A Bot Chat glows in its bot's color, as its working line does;
            // a group room keeps the profile in use. The window background
            // follows the chat's bot, on its own dashboard for a far chat; a
            // room has no one bot, so it shows the Everywhere one (desktop#1265).
            V2Backdrop(
                glowProfile: appState.activeRoomSurface == nil ? appState.conversationIdentityProfile : nil,
                glowDashboard: appState.farChat?.dashboardID,
                everywhere: appState.activeRoomSurface != nil
            )
            conversation
                // The bar over a workstream's own chat while it needs a
                // tap (Bot workstreams); a Bot Chat's work shows under
                // its title.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if appState.activeRoomSurface == nil, appState.chatServesBotWorkstreams {
                        BotWorkHeader(work: appState.chatBotWork, farDashboardID: appState.farChatDashboardID)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    // The chat's call, on an iPhone or iPad; a Mac calls
                    // from the header (issue 1534).
                    if appState.activeRoomSurface == nil, ChatVoiceButtonAction.roundButtonBeside() {
                        // Beside the resting composer; it slides aside,
                        // shrinks and fades while the composer is expanded
                        // for use. One that stays expanded keeps it.
                        V2VoiceButton(context: .conversation, isHidden: hidesVoiceButton)
                            .scaleEffect(hidesVoiceButton && !reduceMotion ? 0.4 : 1)
                            .offset(x: hidesVoiceButton && !reduceMotion ? 30 : 0)
                            .opacity(hidesVoiceButton ? 0 : 1)
                            .allowsHitTesting(!hidesVoiceButton)
                            .accessibilityHidden(hidesVoiceButton)
                            .padding(.trailing, 16)
                            .padding(.bottom, Self.voiceButtonBottomPadding(restingComposerHeight: restingComposerHeight, composerStaysExpanded: composerStaysExpanded))
                            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: hidesVoiceButton)
                    }
                }
                // On a wide window the transcript, the composer and the
                // voice button beside it keep to a readable column that
                // widens with the window, its text a size or more larger as
                // it does; the backdrop still fills it.
                .readableChatColumn()
                // With the finger, while a swipe back is the drag's.
                .modifier(ChatBackSwipeFollow(swipe: backSwipe))
                // Under the cover, VoiceOver doesn't reach it either: while
                // the open is out, and while the cover waits for the coming
                // chat's rows after it.
                .accessibilityHidden(appState.botChatCoverBot != nil)
                .modifier(HiddenUnderBotChatCover(shown: coverFade.shown))
            // A Bot Chat tapped in Bots is pushed before its open lands:
            // the chat open before, another bot's, stays under a cover
            // until then, and is never shown as the tapped bot's. Always in
            // the tree, shown by opacity: it is up from the push's first
            // frame, and an inserted branch there grew the zoom push's view
            // update past the main thread's stack (Debug, iOS 27.3).
            // Hidden, it keeps the open bot's glow, so a fade out as the
            // tapped bot's chat lands doesn't change color. It lifts once
            // that chat's own rows are laid out, in Core Animation
            // (`BotChatCoverFade`).
            BotChatCoverHost(
                fade: coverFade,
                bot: appState.botChatCoverBot ?? appState.activeBotChatProfile,
                coming: appState.botChatCoverBot,
                openBotChat: appState.activeRoomSurface == nil ? appState.activeBotChatProfile : nil,
                reduceMotion: reduceMotion,
                appState: appState,
                shell: shell
            )
            // Only while it's up: hidden, it took every touch on iOS 17.
            .modifier(BotChatCoverTakesTouches(shown: coverFade.shown))
            // The whole screen, under the safe area too: inside it the
            // cover's backdrop left the top and right strips uncovered
            // (issue 4226). Outside the touch gate, which stays right on
            // the host.
            .modifier(BotChatCoverFullBleed())
        }
        .modifier(ChatBackSwipeGesture(
            enabled: swipesBack,
            swipe: backSwipe,
            reduceMotion: reduceMotion,
            held: { backSwipeHeld },
            goBack: goBackBySwipe
        ))
    }

    /// The bot whose Bot Chat a workstream's Back returns to; nil for any
    /// other chat, a room shown over the workstream (its Back leaves the
    /// room), or beside the list on a wide window, which has no Back.
    private var workstreamGoesBack: String? {
        // Under a Bot Chat on its way, Back is the list's: it stands that
        // open down, rather than open the hidden workstream's Bot Chat.
        guard !shell.isSplit, appState.activeRoomSurface == nil,
              appState.botChatComingOverAnother == nil else { return nil }
        return appState.activeWorkstream?.profile
    }

    /// Beside the list on a wide window, a workstream opened in the chat's
    /// column (Open Chat in the Work panel, a link, a push) still goes
    /// back to its Bot Chat by its Back button (issue 3771); the list's
    /// own swipes are left alone.
    private var splitWorkstreamGoesBack: String? {
        guard shell.isSplit, appState.activeRoomSurface == nil,
              appState.botChatComingOverAnother == nil else { return nil }
        return appState.activeWorkstream?.profile
    }

    /// The Bot Chat a workstream's Back beside the list went to has landed:
    /// its Work list opens again.
    private func reopenWorkPanelIfReturning() {
        guard let returning = appState.botChatOpensWithWork else { return }
        // Long enough for a far dashboard's roster to be read again before
        // its Bot Chat lands.
        guard Date().timeIntervalSince(returning.at) < 15 else {
            appState.botChatOpensWithWork = nil
            return
        }
        guard appState.chatBotChatProfile == returning.profile, appState.activeWorkstream == nil else { return }
        // Kept for its few seconds: the Bot Chat's own landing steps can
        // close the panel again, and this opens it back.
        workPanelOpen = true
    }

    private func backToCoordinator() {
        guard let profile = workstreamGoesBack ?? splitWorkstreamGoesBack else { return }
        Haptics.light()
        // Beside the list, the Bot Chat comes back with its Work list
        // open, where the workstream was opened from.
        // The Bot Chat may come as a new screen, so AppState holds it.
        appState.botChatOpensWithWork = splitWorkstreamGoesBack != nil ? BotChatOpensWithWork(profile: profile) : nil
        // The workstream's rows leave under the finger; the Bot Chat's
        // come in once they're drawn.
        if slidesBetweenChats { swapMotion.leave(.back) }
        appState.openCoordinator(profile: profile)
    }

    /// A Bot Chat or a room grown from its portrait goes home by a swipe from
    /// anywhere, as a session's chat does: the zoom's own swipe starts only
    /// where the transcript has no text. A workstream's chat goes to its Bot
    /// Chat by this swipe alone, slow or quick: `SystemBackSwipeGate` holds
    /// the system's and the zoom's swipes back there.
    /// Not while the composer is in use (a caret or selection dragged
    /// along a line) or a held voice message slides to cancel.
    private var swipesBack: Bool {
        guard !composerExpanded, !composerTyping, !voiceMessages.isActive else { return false }
        return workstreamGoesBack != nil || (botChatZoomed && !shell.isSplit
            && (appState.chatBotChatProfile != nil || appState.activeRoomSurface != nil))
    }

    /// Whether something else has the drag the swipe back would take: the
    /// swipe is off (the composer in use), text in the chat is selected or
    /// a selection is being dragged (a handle dragged toward the trailing
    /// edge read as the swipe and closed the chat, issue 1948), or it
    /// started on something that scrolls sideways and could scroll back
    /// (cards, a wide table or code block, chips), as iOS's own swipe lets
    /// it be; from the screen's leading edge it's still the swipe back.
    /// Asked at each step of the drag, not only as it ends: a handle let
    /// go could read as no selection on that same touch-up (issue 3378).
    private var backSwipeHeld: Bool {
        !swipesBack || ChatTextSelection.isShowing
            || MarkdownSelectionCoordinator.activeCoordinator?.isSelectionGestureActive == true
            || SidewaysScrollTouch.lastTouchCouldScrollBack
    }

    private func goBackBySwipe() {
        guard swipesBack else { return }
        if workstreamGoesBack != nil {
            backToCoordinator()
        } else {
            dismiss()
        }
    }

    private var watchedChat: BotChatSwap.Watched {
        BotChatSwap.Watched(openChat: appState.activeSessionId, drawn: ChatView.drawnConversation(in: appState))
    }

    /// The Bot Chat or workstream the transcript draws, placed by the
    /// drawn chat's id: the open chat's id follows it by a few hundred
    /// milliseconds on an open (a device trace, #2458: a slide asked for
    /// by it came after the workstream's rows). `byOpenChatToo` places a
    /// chat the drawn id doesn't by the open chat, once that changed.
    private func chatShown(byOpenChatToo: Bool) -> BotChatSwap.Shown {
        guard appState.activeRoomSurface == nil else { return BotChatSwap.Shown() }
        let drawn = ChatView.drawnOrFallbackScrollSessionKey(in: appState).sessionID
        let ids = appState.chatOwnSessionIDs(for: drawn).union([drawn])
        let work = appState.chatOnScreenWorkstream(forSession: ids) ?? (byOpenChatToo ? appState.activeWorkstream : nil)
        let bot = appState.onChatRuntimeValue(unreachable: appState.farChatDashboardID.flatMap { appState.farBot(named: ids, in: $0)?.name }) {
            appState.botScopeProfile(forSessionIDs: ids, workspaceProfile: appState.activeProfile)
        } ?? (byOpenChatToo ? appState.chatBotChatProfile : nil)
        return BotChatSwap.Shown(botChat: bot, workstreamOf: work?.profile, workstream: work?.item.sessionID)
    }

    /// A Bot Chat and its workstream slide over one another: not beside
    /// the list on a wide window, where nothing is pushed, nor with Reduce
    /// Motion.
    private var slidesBetweenChats: Bool { !shell.isSplit && !reduceMotion }

    /// Needs you in a Duo's status strip, under the chat's menu. iOS keeps
    /// a trailing item at the bar's top unless it asks for the strip
    /// (the simulator, 2026-11-30): it does from iOS 27.1, the strip's
    /// own.
    @ToolbarContentBuilder
    private var stripNeedsYouItem: some ToolbarContent {
        if #available(iOS 27.1, *) {
            stripNeedsYouToolbarItem.axisBehavior(.verticalPreferred)
        } else {
            stripNeedsYouToolbarItem
        }
    }

    private var stripNeedsYouToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                Haptics.selection()
                showsNeedsYou = true
            } label: {
                Image(systemName: "exclamationmark.bubble")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 40, height: 40)
                    .overlay(alignment: .topTrailing) { NeedsYouCountBadge(count: stripWaits).accessibilityHidden(true) }
                    .modifier(V2PreGlassToolbarControl())
            }
            .accessibilityLabel(AppLocalization.string("Needs you"))
            .accessibilityValue(AppLocalization.string("\(Int(stripWaits)) more waiting"))
            .accessibilityIdentifier("conversation.stripNeedsYou")
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        if workstreamGoesBack != nil || splitWorkstreamGoesBack != nil {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: backToCoordinator) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 40, height: 40)
                        .modifier(V2PreGlassToolbarControl())
                }
                .accessibilityLabel(AppLocalization.string("Back"))
                .accessibilityIdentifier("workstream.backButton")
            }
        }
        // Beside the list on a wide window there is no Back: this
        // closes the chat, as Back does on a phone, and the column goes
        // back to offering a new one.
        // A workstream's Back stands in for it there.
        if shell.isSplit, splitWorkstreamGoesBack == nil {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    Haptics.light()
                    appState.showSidebar = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 40, height: 40)
                        .modifier(V2PreGlassToolbarControl())
                }
                .accessibilityLabel(AppLocalization.string("Close"))
                .accessibilityIdentifier("conversation.close")
            }
        }
        // A window wide enough for two columns: hide the list for the
        // whole width, or bring it back beside the chat (#1164). Not on a
        // Duo half open as a book, where the list shows so no chat spans
        // the crease (issue 3593).
        if shell.canSplit, !panelTakesFoldHalf {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    // Its shortcut, too, does nothing behind a sheet.
                    guard KeyboardCommands.nothingInFront else { return }
                    Haptics.light()
                    chatListBeside.toggle()
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 40, height: 40)
                        .modifier(V2PreGlassToolbarControl())
                }
                // iPadOS's own sidebar shortcut. A tab kept behind the
                // selected one still holds its chat, and a shortcut
                // ignores opacity and hit testing: only the shown tab's.
                .keyboardShortcut(ConduitKeyboardShortcut.chatList.shortcut)
                .disabled(!shell.chatTakesKeys)
                .accessibilityLabel(shell.isSplit ? AppLocalization.string("Hide chat list", table: .chat) : AppLocalization.string("Show chat list"))
                .accessibilityIdentifier("conversation.chatListToggle")
            }
        }
        // A Bot Chat on its way names its bot; the chat under the cover
        // keeps its title and actions to itself.
        if let coming = appState.botChatComingOverAnother {
            ToolbarItem(placement: .principal) {
                Text(coming)
                    .scaledFont(.headline)
                    .lineLimit(1)
            }
        }
        // Session-only controls: an open room owns the title and actions.
        if appState.activeRoomSurface == nil, appState.botChatComingOverAnother == nil {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    ChatTitleControl(
                        onRename: { chatTitlePendingRename = $0 },
                        onDelete: { chatTitlePendingDeletion = $0 },
                        compact: parent != nil
                    )
                    if let parent {
                        Button {
                            Haptics.light()
                            appState.requestOpenSession(parent.id)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.turn.left.up")
                                    .scaledFont(.caption2.weight(.bold))
                                Text(parent.title)
                                    .scaledFont(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color.conduitAccent)
                            .frame(minHeight: 18)
                        }
                        .buttonStyle(.plain)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .accessibilityLabel(AppLocalization.string("From \(parent.title)"))
                        .accessibilityHint(AppLocalization.string("Opens the conversation this one came from", table: .chat))
                    }
                    // A Bot Chat's work, or whose work a workstream is.
                    if appState.chatServesBotWorkstreams {
                        BotWorkTitleStatus(work: appState.chatBotWork, farDashboardID: appState.farChatDashboardID, isPanelOpen: workPanelOpen) {
                            workPanelOpen.toggle()
                            // One column beside the chat: the Work panel
                            // takes Artifacts'.
                            if workPanelOpen, fitsSidePanel { sidePanelOpen = false }
                        }
                    }
                    V2ConnectionLine()
                }
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.chatIsConnected)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.chatIsRecoveringConnection)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.chatHidesBriefReconnect)
                .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.chatNeedsSignIn)
                // The bar spans the window: half open as a book beside a
                // panel, the title centres on the chat's half instead of
                // standing on the crease (issue 3593). Padded, not offset:
                // the bar takes taps only inside the item's own frame, so
                // an offset title draws where it can't be tapped.
                .frame(maxWidth: titleFoldShift == 0 ? nil : max(120, (foldHalves?.leading ?? 0) - 120))
                .padding(.trailing, -2 * titleFoldShift)
            }
        }
        // On a Mac the call is up here, where a desktop client has it, and
        // shows a minimised call in gold (issue 1534). An iPhone or iPad
        // calls from the round button beside the composer (issue 4082).
        if appState.activeRoomSurface == nil, appState.botChatComingOverAnother == nil,
           ChatVoiceButtonAction.headerCallButton() {
            ToolbarItem(placement: .topBarTrailing) {
                V2VoiceButton(context: .conversation, style: .toolbar)
            }
        }
        if appState.botChatComingOverAnother == nil {
            ToolbarItem(placement: .topBarTrailing) {
                V2ConversationMenu(
                    onRename: { chatTitlePendingRename = $0 },
                    onDelete: { chatTitlePendingDeletion = $0 },
                    onShowRoomInfo: { showsRoomInfo = true },
                    onDisbandRoom: { confirmsRoomDisband = true },
                    onDeleteRoomCopy: { roomCopyPendingDelete = $0 },
                    onChooseRoomPicture: { choosesRoomPicture = $0 },
                    onRoomSettings: { showsRoomSettings = true },
                    onArtifacts: { openArtifacts(tab: .made) },
                    onEditBot: { editedBot = .edit($0) },
                    onChangeFolder: {
                        folderPickerChat = appState.activeSessionId
                        changesFolder = true
                    },
                    onScreen: { screenTarget = $0 },
                    screens: appState.botScreenSupport(for: appState.farChatDashboardID)
                )
            }
        }
        // Waits in other chats, on a Duo's outer screen where the tabs and
        // their lists give way to this chat's toolbar (issue 3593). The
        // open chat's own wait is on screen, so it doesn't count.
        if stripWaits > 0, appState.botChatComingOverAnother == nil {
            stripNeedsYouItem
        }
        // Artifacts beside the chat, on a window with room for both.
        if fitsSidePanel, appState.activeRoomSurface == nil {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard KeyboardCommands.nothingInFront else { return }
                    Haptics.light()
                    if showsSidePanel {
                        sidePanelOpen = false
                    } else {
                        openArtifacts(tab: sidePanelTab)
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(showsSidePanel ? Color.conduitAccent : Color.primary)
                        .frame(width: 40, height: 40)
                        .modifier(V2PreGlassToolbarControl())
                }
                .keyboardShortcut(ConduitKeyboardShortcut.artifacts.shortcut)
                // A Bot Chat's cover, or another chat on its way that hasn't
                // replaced the one on screen (issue 4354), hides the panel:
                // it waits for the coming chat.
                .disabled(!shell.chatTakesKeys || appState.botChatComingOverAnother != nil || appState.chatScreenAwaitsAnotherChat)
                .accessibilityLabel(showsSidePanel ? AppLocalization.string("Hide artifacts", table: .chat) : AppLocalization.string("Show artifacts"))
                .accessibilityIdentifier("conversation.sidePanelToggle")
            }
        }
    }
}

/// The count of waits in other chats for the Needs you button a Duo's
/// status strip shows in a pushed chat, and the list it opens (issue
/// 3593). Its own modifier: the chat's chain is long enough already for
/// the type checker.
struct StripNeedsYou: ViewModifier {
    @EnvironmentObject private var appState: AppState
    let slot: Bool
    @Binding var waits: Int
    @Binding var showsList: Bool

    func body(content: Content) -> some View {
        content
            // A @Published publisher fires before the store holds the new
            // list: read it on the next turn of the main queue, once it does.
            .onReceive(appState.needsYou.$items.combineLatest(appState.needsYou.$otherDashboards).receive(on: DispatchQueue.main)) { _ in read() }
            .onChange(of: appState.activeSessionId) { read() }
            // A room takes the chat's place without changing the open chat:
            // its wait is on screen while it's open.
            .onChange(of: appState.activeRoomSurface?.room.roomID) { read() }
            .onChange(of: slot) { read() }
            // The list covers the chat, as the chat's other sheets do: what
            // comes in under it is read once it closes (#1579).
            .onChange(of: showsList) { _, covered in
                appState.chatCoveredBySheet = covered
                if !covered { appState.clearShownChatNotifications() }
            }
            .sheet(isPresented: $showsList) {
                NeedsYouSheet(store: appState.needsYou)
                    .foldAwareDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .environmentObject(appState)
            }
    }

    private func read() {
        let count = Self.count(slot: slot, waits: appState.needsYou.everyItem) { appState.isOpenChat($0) }
        if waits != count { waits = count }
    }

    /// Waits the button counts: every one but the open chat's, whose card
    /// is on screen, and none without a strip to hold the button.
    static func count(slot: Bool, waits: [NeedsYouItem], isOpen: (NeedsYouItem) -> Bool) -> Int {
        slot ? waits.filter { !isOpen($0) }.count : 0
    }
}

/// The conversation's rename sheet, delete alert, room picture picker, room
/// settings and info, and its disband or (hosted elsewhere) delete
/// confirmation.
private struct ConversationDialogs: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Binding var chatTitlePendingRename: SessionSummary?
    @Binding var chatTitlePendingDeletion: SessionSummary?
    @Binding var confirmsRoomDisband: Bool
    @Binding var roomCopyPendingDelete: RoomCopy?
    @Binding var choosesRoomPicture: GroupRoomPictureRequest?
    @Binding var showsRoomSettings: Bool
    @Binding var showsRoomInfo: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showsRoomSettings) {
                GroupRoomSettingsSheet()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showsRoomInfo) {
                GroupRoomInfoSheet()
                    .environmentObject(appState)
            }
            .sheet(item: $chatTitlePendingRename) { session in
                RenameSheet.conversation(session) { title in
                    Task { await appState.renameSession(session, to: title) }
                }
            }
            .alert("Delete conversation?", isPresented: Binding(
                get: { chatTitlePendingDeletion != nil },
                set: { if !$0 { chatTitlePendingDeletion = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    guard let session = chatTitlePendingDeletion else { return }
                    chatTitlePendingDeletion = nil
                    Task { await appState.deleteSession(session) }
                }
                Button("Cancel", role: .cancel) { chatTitlePendingDeletion = nil }
            } message: {
                Text("This permanently deletes the conversation and cannot be undone.")
            }
            // On the screen, not the menu: a dialog raised as a menu closes
            // may never show.
            .modifier(GroupRoomPicturePicker(request: $choosesRoomPicture))
            .confirmationDialog(
                AppLocalization.string("Delete this group chat?"),
                isPresented: $confirmsRoomDisband,
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Delete"), role: .destructive) {
                    Task { await appState.disbandActiveRoom() }
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            } message: {
                Text(GroupRoomDisband.warning(members: appState.activeRoomSurface?.room.members ?? [],
                                              chatsKept: appState.notifierPlugin.runtime?.roomChatsKept == true,
                                              ownHermes: appState.activeRoomOwnHermes == true))
            }
            .modifier(RoomCopyDelete(copy: roomCopyPendingDelete, confirming: Binding(
                get: { roomCopyPendingDelete != nil },
                set: { if !$0 { roomCopyPendingDelete = nil } }
            )))
    }
}

/// Artifacts beside the chat on a wide window (#1389): the chat's own
/// files and its Folder, as the ⋯ › Artifacts sheet shows them on a phone.
struct ChatSidePanel: View {
    static let key = "chatSidePanelOpen"
    /// The panel's widths as the user drags it (#1487). It shows on a
    /// window with room for its standard width, as before the drag, and a
    /// window too small for the user's gets less.
    static let widths = ColumnWidth(key: "conduit.chatSidePanelWidth", standard: 340, minimum: 300, maximum: 720)

    /// Whether a window this wide keeps a readable chat beside the panel.
    static func fits(width: CGFloat) -> Bool {
        width >= V2SplitLayout.minimumChatWidth + widths.standard + 1
    }

    @EnvironmentObject private var appState: AppState
    let sessionIDs: [String]
    var far: FarChatOwner? = nil
    @Binding var tab: ArtifactsTab
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Artifacts")
                    .scaledFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    Haptics.light()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Hide artifacts", table: .chat))
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.top, 8)
            ChatArtifactsContent(sessionIDs: sessionIDs, far: far, tab: $tab, inPanel: true) { item in
                appState.showArtifactInChat(item, chatIsOpen: true)
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }
}

/// Shown under the title only while the gateway isn't connected, so the
/// header stays quiet when all is well. Coming back to the app, a
/// reconnect gets a few seconds to land before it shows, until a message
/// waits for it (#296, #1624).
private struct V2ConnectionLine: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if !appState.chatIsConnected, !appState.chatHidesBriefReconnect {
            let connecting = appState.chatIsRecoveringConnection
            // A far chat's dashboard waiting for a sign-in: orange, as its
            // Saved Dashboards row, with that row's words.
            let needsSignIn = !connecting && appState.networkPathUsable && appState.chatNeedsSignIn
            let word = appState.chatDisconnectedWord
            HStack(spacing: 4) {
                Image(systemName: connecting ? "arrow.triangle.2.circlepath" : needsSignIn ? "lock.fill" : "wifi.slash")
                    .scaledFont(.caption2.weight(.bold))
                Text(word)
                    .scaledFont(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(connecting || needsSignIn ? Color.orange : Color.red)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .transition(.opacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(word)
        }
    }
}

/// The header's one trailing control: refresh and the conversation's own
/// actions, with the gateway's state as a dot on the button and its
/// diagnostics one item away.
private struct V2ConversationMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onRename: (SessionSummary) -> Void
    let onDelete: (SessionSummary) -> Void
    let onShowRoomInfo: () -> Void
    let onDisbandRoom: () -> Void
    let onDeleteRoomCopy: (RoomCopy) -> Void
    let onChooseRoomPicture: (GroupRoomPictureRequest) -> Void
    let onRoomSettings: () -> Void
    let onArtifacts: () -> Void
    let onEditBot: (BotProfile) -> Void
    /// Change Folder…: the chat on screen moves to another folder on its host.
    let onChangeFolder: () -> Void
    let onScreen: (BotScreenTarget) -> Void
    @ObservedObject var screens: BotScreenSupport

    /// The bot whose screen this chat can open, once its host said it can
    /// have one: a Bot Chat's or a workstream's bot, else the profile an
    /// ordinary chat runs under (issue 2132). Not a room's (its bots may be
    /// another host's) or a saved copy's (no host to ask).
    private var screenProfile: String? {
        // A far chat (another combined dashboard's, open in place) is an
        // ordinary chat of its profile there, asked through that dashboard's
        // connection; a saved copy has no host to ask.
        if let far = appState.farChat {
            guard appState.offlineChatPresentation == nil, appState.activeSessionId?.isEmpty == false else { return nil }
            return far.profile
        }
        return BotScreenUse.menuProfile(
            inRoom: appState.activeRoomSurface != nil,
            botChatProfile: appState.activeBotChatProfile,
            workstreamProfile: appState.activeWorkstream?.profile,
            savedCopy: appState.offlineChatPresentation != nil,
            sessionID: appState.activeSessionId,
            rowProfile: appState.activeChatSessionSummary?.profile,
            activeProfile: appState.activeProfile
        )
    }

    /// The bot whose chat this is, once the roster has it.
    private var chatBot: BotProfile? {
        guard appState.farChat == nil, let profile = appState.activeBotChatProfile else { return nil }
        return appState.botRoster.first { $0.name == profile }
    }

    /// The dot stays a neutral grey while a reconnect back in the app is
    /// still kept quiet, as the line under the title does: calm, without
    /// claiming Connected. The menu's own words say what is happening to
    /// anyone who opens it (#1624).
    private var statusColor: Color {
        if appState.chatIsConnected { return .green }
        if appState.chatHidesBriefReconnect { return .secondary }
        return appState.chatIsRecoveringConnection || (appState.networkPathUsable && appState.chatNeedsSignIn) ? .orange : .red
    }

    private var statusWord: String {
        if appState.chatIsConnected { return AppLocalization.string("Connected") }
        return appState.chatDisconnectedWord
    }

    var body: some View {
        Menu {
            if appState.activeRoomSurface != nil {
                GroupRoomActionItems(
                    onShowInfo: onShowRoomInfo,
                    onDisband: onDisbandRoom, onChoosePicture: onChooseRoomPicture, onOpenSettings: onRoomSettings,
                    onDeleteCopy: onDeleteRoomCopy
                )
            } else {
                Button {
                    Task { await appState.refreshActiveSession() }
                } label: {
                    Label(AppLocalization.string("Refresh conversation"), systemImage: "arrow.clockwise")
                }
                // A New Chat on its way has nothing to refresh yet.
                .disabled(!appState.chatIsConnected || appState.isChatRefreshing || appState.showsPendingNewChat)
                Button(action: onArtifacts) {
                    Label(AppLocalization.string("Artifacts"), systemImage: "square.grid.2x2")
                }
                // A saved copy has no host to ask.
                .disabled(appState.activeChatArtifactSessionIDs.isEmpty)
                if let bot = chatBot {
                    Button { onEditBot(bot) } label: {
                        Label(AppLocalization.string("Edit Bot"), systemImage: "pencil")
                    }
                    // As the Bots list's Edit Bot: Hermes answers its reads and saves.
                    .disabled(appState.botModePhase != .available || !appState.isConnected)
                }
                // A made chat (a Bot Chat's and a workstream's too) moves to any
                // folder on its host, as the desktop's composer folder chip does.
                if appState.canMoveChatOnScreenFolder, appState.offlineChatPresentation == nil {
                    Button(action: onChangeFolder) {
                        Label(AppLocalization.string("Change Folder…"), systemImage: "folder")
                    }
                    .disabled(!appState.chatIsConnected)
                }
                if let profile = screenProfile, screens.isSupported(profile) {
                    Button {
                        if let far = appState.farChat {
                            // Its own dashboard's bot: its name and ids as
                            // that dashboard has them, not the screen's.
                            onScreen(BotScreenTarget(profile: profile,
                                                     botName: appState.farBotName(profile, on: far.dashboardID),
                                                     chatSessionIDs: Set(appState.activeChatArtifactSessionIDs),
                                                     dashboardID: far.dashboardID))
                        } else {
                            onScreen(BotScreenTarget(profile: profile,
                                                     botName: appState.botWork.snapshot(profile)?.botName
                                                         ?? appState.profileDisplayName(profile),
                                                     chatSessionIDs: appState.activeSessionId.map { appState.chatOwnSessionIDs(for: $0) } ?? []))
                        }
                    } label: {
                        Label(AppLocalization.string("Bot's Screen", table: .chat), systemImage: "display")
                    }
                    .disabled(!appState.chatIsConnected)
                }
                if let session = appState.chatOnScreenSessionSummary {
                    Section {
                        SessionActionMenuItems(
                            session: session,
                            onRename: { onRename(session) },
                            onDelete: { onDelete(session) }
                        )
                    }
                }
            }
            Section(statusWord) {
                Button {
                    // The sheet loads its diagnostics as it opens.
                    appState.showGatewaySheet = true
                } label: {
                    Label(AppLocalization.string("Gateway"), systemImage: "antenna.radiowaves.left.and.right")
                }
            }
        } label: {
            // The two glyphs crossfade in one fixed frame, so the dot stays put.
            ZStack {
                // Mounted only while refreshing, so a hidden spinner never runs.
                if appState.isChatRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity)
                }
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .opacity(appState.isChatRefreshing ? 0 : 1)
            }
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.isChatRefreshing)
            .accessibilityHidden(true)
            .frame(width: 40, height: 40)
            .overlay(alignment: .topTrailing) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .offset(x: -8, y: 8)
                    .accessibilityHidden(true)
            }
            .modifier(V2PreGlassToolbarControl())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(AppLocalization.string("Conversation options", table: .chat))
        .accessibilityValue(statusWord)
        .accessibilityIdentifier("conversation.menu")
        // Asks the bot's host once whether it can have a screen, so the
        // entry shows only where it can (never on Windows or macOS hosts).
        .task(id: "\(screenProfile ?? "")\u{1F}\(appState.chatIsConnected)\u{1F}\(appState.farChatDashboardID?.uuidString ?? "")\u{1F}\(UInt(bitPattern: ObjectIdentifier(screens)))") {
            if let profile = screenProfile, appState.chatIsConnected {
                screens.check(profile, client: appState.botScreenClient(for: appState.farChatDashboardID))
            }
        }
    }
}

/// iOS 26 draws toolbar items on its own glass; earlier versions get the
/// app's glass circle so the control still reads as a button.
private struct V2PreGlassToolbarControl: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.conduitGlassControl(cornerRadius: 20, tint: .conduitAccent.opacity(0.10))
        }
    }
}

/// The ids a chat's Artifacts sheet reads, as a sheet item.
private struct ArtifactSheetIDs: Identifiable {
    let id = UUID()
    let ids: [String]
    var far: FarChatOwner?
    var tab: ArtifactsTab = .made
}
