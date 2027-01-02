import SwiftUI
import UIKit

/// The bubble starts at the composer but flies beyond its scroll view.
enum RoomComposerBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let bounds = nextValue() { value = bounds }
    }
}

/// A room bar or approval strip takes its content's height up to its limit.
/// Measure inside the scroll view, where the content gets its ideal height
/// even when the bar itself sits inside another, shorter scroll view.
struct RoomBarScroll<Content: View>: View {
    let limit: CGFloat?
    let anchor: UnitPoint
    @ViewBuilder var content: () -> Content
    @State private var height: CGFloat?

    var body: some View {
        ScrollView {
            content()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.never)
        .defaultScrollAnchor(anchor)
        .frame(height: height.map { min($0, max(0, limit ?? $0)) })
    }
}

/// One hosted Group Chat room. A room is NOT a session: this surface reads
/// `appState.activeRoomSurface`'s replay and sends through `groups.send`,
/// while the gateway's driver owns every member turn. The composer never
/// waits on a bot; the room updates as polled events arrive.
struct GroupChatView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    /// Set by V2's conversation screen: the composer floats over the
    /// transcript under soft edges, and the header's menu holds the room's
    /// actions.
    @Environment(\.v2ComposerRests) private var isV2
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.v2Shell) private var shell
    /// This screen, to AppState's room poll: it stops while no room screen
    /// shows (`noteRoomView`).
    @State private var roomViewID = UUID()
    /// Active, not just out of the background: the poll waits for the scene
    /// to be active, so a return's catch-up lands when it can read. Split,
    /// the chat column shows it beside whatever the list column holds
    /// (Pulse, say); otherwise Back to the list or Settings covers it.
    private var roomShows: Bool {
        shell.isTabActive && (shell.hasChatBeside || !appState.showSidebar) && scenePhase == .active
            // Under a Bot Chat on its way it's covered: what comes in isn't seen.
            && !coveredByBotChatComing
    }
    /// V2's screen covers the room while a Bot Chat comes over it; the
    /// legacy shell has no cover, so its room shows and keeps its controls.
    private var coveredByBotChatComing: Bool {
        isV2 && appState.botChatComingOverAnother != nil
    }
    @State private var showingDisbandConfirmation = false
    /// The ended room someone else hosts whose Delete, from the menu,
    /// waits for its confirmation.
    @State private var copyPendingDelete: RoomCopy?
    /// A Duo half open as a laptop: the bar under the transcript fills the
    /// half under the crease (ChatFoldDeck).
    @State private var foldDeck: ChatFoldDeck?
    /// Held like a laptop: a lone approval scrolls as several do, so it
    /// and the composer fit the deck.
    @State private var foldLaptop = false
    /// The strip of approvals over the composer outside a laptop's deck:
    /// several at once scroll past this; held like a laptop with the
    /// keyboard up, a lone one too. A chat's card in the same place stops
    /// at `ChatView.cardOutOfDeckMaximum`, lower, as it shows one card.
    private static let approvalsStripMaximum: CGFloat = 300
    /// The room's height between its bars and the keyboard, which its
    /// composer's field goes by.
    @State private var visibleHeight: CGFloat?
    @State private var showingInfo = false
    @State private var choosingPicture: GroupRoomPictureRequest?
    @State private var showingSettings = false
    /// Moves the transcript by the chat's rules (#1533, the transcript
    /// rewrite): it follows the latest event, stops at a new member
    /// message's start, and keeps a reader browsing history on their row.
    /// The jump button observes `scroller.chrome` on its own.
    @StateObject private var scroller = TranscriptScroller()
    /// Takes a sent message out of the composer, as in a chat.
    @State private var sentDrip = SentBubbleDrip()
    /// The transcript's rows (GroupRoomTranscript), built again only when
    /// what they draw changes.
    @State private var roomTranscript = GroupRoomTranscriptBox()
    /// A long message's "Show all" tells the scroller first, so the row
    /// tapped stays where it is, as in a chat.
    @State private var rowDisclosure = ChatRowDisclosure()
    /// The room's pictures, which a tapped one pages through.
    @State private var imageGallery = ImageGallerySource()
    /// The chat text size and style, and a wide window's steps
    /// (`readableChatColumn`): the room's messages draw as a chat's do.
    @AppStorage(ChatTypography.preferenceKey) private var chatTextSizeRaw = ChatTypography.defaultSize.rawValue
    @AppStorage(ChatTypography.fontStylePreferenceKey) private var chatFontStyleRaw = ChatFontStyle.standard.rawValue
    /// Settings > Chat's Long replies, which rooms share with chats.
    @AppStorage(ChatReplyStartPreference.key) private var stopsAtReplyStart = ChatReplyStartPreference.defaultOn
    @Environment(\.chatWidthTextSteps) private var chatWidthTextSteps
    @Environment(\.columnText) private var columnText

    private var chatTextSize: ChatTextAppearance {
        ChatTextAppearance(
            size: ChatTypography.resolve(rawValue: chatTextSizeRaw),
            style: ChatTypography.resolveStyle(rawValue: chatFontStyleRaw)
        )
        .widened(steps: chatWidthTextSteps, in: columnText)
    }

    var body: some View {
        Group {
            if isV2 {
                transcript
                    .v2EdgeBar(.top) {
                        statusStrip
                    }
                    .v2EdgeBar(.bottom) {
                        bottomBar
                    }
            } else {
                VStack(spacing: 0) {
                    statusStrip
                    transcript
                    bottomBar
                }
            }
        }
        // Measure the space offered, not the minimum height of the room
        // with its current draft. Otherwise an overflowing field increases
        // its own limit. Keep Send above the keyboard even when the bars
        // and one line together are taller than the space left.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
        .environment(sentDrip)
        // On the room's whole area, where the bar is anchored.
        .readsChatFoldDeck($foldDeck, laptop: $foldLaptop)
        .animation(.easeInOut(duration: 0.2), value: appState.minimisedLiveVoice)
        // Each bot's color, for its name, bubble, tags and "To" chip.
        .environment(\.groupMemberTints, appState.readingRoomRuntime { appState.groupMemberTints(members) })
        // Other people's agents and the people, as their own Conduits draw them.
        .environment(\.groupRoomLooks, appState.activeRoomLooksShown)
        // Its members' avatars read its own dashboard's bots.
        .environment(\.readsOpenRoomRuntime, true)
        .environment(\.chatTextSize, chatTextSize)
        // A Desktop card reads its title and summary from the connected
        // Hermes (#1522). A member's MEDIA: files read through its own
        // profile's resolver, set on its bubble.
        .environment(\.gatewayMediaFiles, appState.roomGatewayMediaResolver())
        // Files dragged onto the room are staged in its composer (#1408);
        // a plugin that can't store them gets the composer's notice.
        .attachmentDropTarget(isEnabled: surface.map { !$0.room.isDisbanded } ?? false) { providers in
            appState.dropIntoRoomComposer(providers)
        }
        // Under a Bot Chat on its way (a portrait tapped beside the room),
        // the coming bot's name is the title; the room stays mounted, its
        // picks kept should that open fail.
        .toolbar {
            if !coveredByBotChatComing { toolbarContent }
        }
        // V2's screen hosts this view and owns the room menu and picker.
        .modifier(GroupRoomPicturePicker(request: $choosingPicture, isEnabled: !isV2))
        // On the screen, not the menu: a sheet raised as a menu closes may
        // never show.
        .sheet(isPresented: $showingInfo) {
            GroupRoomInfoSheet()
                .environment(\.readsOpenRoomRuntime, true)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingSettings) {
            GroupRoomSettingsSheet()
                .environmentObject(appState)
        }
        .confirmationDialog(
            AppLocalization.string("Delete this group chat?"),
            isPresented: $showingDisbandConfirmation,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Delete"), role: .destructive) {
                Task { await appState.disbandActiveRoom() }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: {
            Text(GroupRoomDisband.warning(members: surface?.room.members ?? [],
                                          chatsKept: appState.readingRoomRuntime { appState.notifierPlugin.runtime?.roomChatsKept == true },
                                          ownHermes: appState.activeRoomOwnHermes == true))
        }
        .modifier(RoomCopyDelete(copy: copyPendingDelete, confirming: Binding(
            get: { copyPendingDelete != nil },
            set: { if !$0 { copyPendingDelete = nil } }
        )))
    }

    private var bottomBar: some View {
        // In landscape even one line and the controls can fill the room.
        // Start at Send, but let the user scroll back to To, notices and
        // approvals without dismissing the keyboard or replacing the field.
        RoomBarScroll(limit: foldDeck?.lower ?? visibleHeight, anchor: .bottom) {
            barContents
        }
        .backgroundPreferenceValue(RoomComposerBounds.self) { anchor in
            if let anchor {
                GeometryReader { proxy in
                    let box = proxy[anchor]
                    SentBubbleOrigin()
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                }
                .allowsHitTesting(false)
            }
        }
        .chatFoldDeck(foldDeck)
    }

    private var barContents: some View {
        VStack(spacing: 0) {
            if let copy = surface?.copy {
                // Hosted elsewhere: its composer posts through your Hermes
                // while it takes your posts.
                MinimisedLiveVoiceBar()
                RoomCopyBottomBar(copy: copy, members: members, visibleHeight: visibleHeight)
            } else {
                pendingApprovals
                MinimisedLiveVoiceBar()
                GroupRoomComposer(members: members, visibleHeight: visibleHeight)
            }
        }
    }

    /// A pill per member under the title, with how its turn went: the
    /// room's statuses, which the transcript no longer lists (Desktop's
    /// layout, Eric 2026-11-06).
    /// Over a room showing the phone's copy, the banner a chat's saved copy
    /// has takes its place until Hermes' own events are in: how each turn
    /// went isn't known.
    @ViewBuilder
    private var statusStrip: some View {
        if let savedAt = appState.activeRoomSavedAt {
            OfflineChatBanner(savedAt: savedAt, showsCopy: true)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
        } else {
            GroupRoomStatusStrip(
                members: members, statuses: appState.activeRoomMemberStatuses,
                leadKey: GroupRoomTurns.leadKey(context: appState.activeRoomContext, members: members)
            )
        }
    }

    private var surface: AppState.GroupRoomSurface? { appState.activeRoomSurface }

    /// Named as the bots are now, not as they were when they joined.
    /// With their owners, for a room over Links.
    private var members: [GroupMember] {
        GroupRoomTurns.members(appState.activeRoomMembers, namedBy: appState.readingRoomRuntime { appState.shownBotRoster })
    }

    /// The member whose turn is running (memoized by AppState).
    private var respondingMember: GroupMember? {
        appState.activeRoomResponder.flatMap {
            GroupRoomTurns.members([$0], namedBy: appState.readingRoomRuntime { appState.shownBotRoster }).first
        }
    }

    // MARK: - Transcript

    /// The room's transcript (#1533, the transcript rewrite): the chat's
    /// collection view and scroller, so a room follows the latest event,
    /// stops at a new member message and keeps a reader on their row by the
    /// chat's rules. It fills the area under the bars around it and keeps
    /// its rows clear of them with the safe area's insets.
    private var transcript: some View {
        let replay = appState.activeRoomReplay
        // In the body, before the rows are laid out: the scroller hears of
        // new events as they're built (GroupRoomTranscriptBox).
        let rows = roomTranscript.update(
            GroupRoomTranscriptBox.Input(
                replay: replay,
                members: members,
                pending: appState.pendingRoomMessage,
                isSending: appState.activeRoomSendInFlight,
                responder: respondingMember,
                boards: appState.activeRoomPlacedBoards,
                byline: GroupRoomByline(
                    host: surface?.copy.map { RoomCopyText.hostName(for: $0) },
                    attribution: appState.activeRoomPostAttribution
                ),
                copyPost: copyPostState,
                responderState: appState.activeRoomResponderState,
                takesPosts: surface?.copy == nil || appState.activeRoomCopyTakesPosts
            ),
            scroller: scroller
        )
        // The closure is kept by the gallery, so it holds the events, roster and
        // app state, never the view.
        let galleryEvents = replay.events.filter(GroupRoomTurns.isVisible)
        // Former members' pictures too, as their rows draw them (issue 4704).
        let roster = members + GroupRoomTurns.formerMembers(in: replay.events, besides: members)
        let galleryAppState = appState
        let roomPictures = appState.roomFilePicturesResolver
        imageGallery.update {
            GroupRoomImageGallery.items(in: galleryEvents, files: roomPictures) { event in
                GroupRoomTurns.localProfile(of: GroupRoomTurns.speaker(of: event, members: roster))
                    .map { galleryAppState.roomGatewayMediaResolver(for: $0) }
            }
        }
        return GeometryReader { proxy in
            TranscriptView(
                appState: appState,
                scroller: scroller,
                rows: rows,
                rowContent: { row in AnyView(roomRow(row)) },
                disclosure: rowDisclosure,
                insets: proxy.safeAreaInsets,
                conversation: "room:\(replay.roomID)",
                composerFloats: isV2,
                pasteTarget: .room,
                sentDrip: sentDrip
            )
            .ignoresSafeArea()
        }
        .modifier(V2SoftTopScrollEdge(isOn: isV2, underChatHeader: true, setsOwnEdge: true))
        // Cross-block selection chrome, and Quote on selected text into the
        // room's draft, as in a chat.
        .overlay { MarkdownSelectionChromeRoot() }
        // Shown while browsing, centered over the composer as on the chat
        // screen, and inside the transcript's area as there: drawn above the
        // composer bar's bounds (#1833), it showed but iOS 26's safeAreaBar
        // passed its taps to the transcript under it.
        .overlay(alignment: .bottom) {
            GroupRoomJumpButton(chrome: scroller.chrome) {
                ChatViewportWatch.shared.command("room latest (button)")
                scroller.explicitLatestRequested(animated: true)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
        }
        .environment(\.imageGallery, imageGallery)
        .environment(\.roomFilePictures, roomPictures)
        .environment(\.roomFileReads, appState.roomFileReadsResolver)
        // As in a chat, text draws until a touch needs its text view, and
        // a drawn bubble sizes to its text.
        .environment(\.selectableTextDrawsUntilTouched, true)
        .environment(
            \.chatQuoteAction,
            ChatQuoteAction(
                owner: appState,
                isAvailable: appState.canQuoteIntoRoom,
                handler: { [weak appState = appState] text, _, _ in appState?.quoteIntoRoomComposer(text) }
            )
        )
        .environment(
            \.quotedReplyJump,
            QuotedReplyJumpAction(owner: appState) { [weak appState = appState] quote, eventID in
                appState?.showQuotedRoomMessage(quote, quotedIn: eventID) ?? false
            }
        )
        // Sending returns to the latest, as in a chat.
        .onChange(of: appState.pendingRoomMessage?.eventID) { _, eventID in
            guard let eventID else { return }
            ChatViewportWatch.shared.command("room latest (send)")
            scroller.explicitLatestRequested(animated: false)
            let row = GroupRoomOutbox.serverEventID(forClientEventID: eventID)
            if appState.composerDeparture?.freshRow() == row { sentDrip.sent(row: row) }
        }
        // A "Replying to" card's tap (issue 1420): the message it quoted, at
        // the top, the room browsing there.
        .onChange(of: appState.pendingQuotedReplyJump) { _, jump in
            guard let jump else { return }
            appState.pendingQuotedReplyJump = nil
            ChatViewportWatch.shared.command("room quotedReply")
            scroller.explicitMessageRequested(id: jump.messageID)
        }
        // In the background iOS still lays the room out for app-switcher
        // snapshots; the scroller leaves the offset alone until it's back.
        .onChange(of: scenePhase) { _, phase in
            scroller.setPaused(phase == .background)
        }
        // Long replies switched, here or synced from another device: a
        // room at a member message's stop goes on to the end now, not at
        // its next layout, as a chat does.
        .onChange(of: stopsAtReplyStart) { _, _ in
            scroller.replyStartPreferenceChanged()
        }
        .onAppear {
            rowDisclosure.scroller = scroller
            scroller.holdsRepliesAtStart = { ChatReplyStartPreference.isOn }
            scroller.setPaused(scenePhase == .background)
            appState.noteRoomView(roomViewID, shows: roomShows)
        }
        // Its tab hidden, or the chat column covered (Settings beside the
        // list, Back to the list): the room isn't seen.
        .onChange(of: roomShows) { _, shows in
            appState.noteRoomView(roomViewID, shows: shows)
        }
        // Its info, settings, picture picker or disband prompt covers it:
        // what comes in meanwhile isn't read until it closes (issue 2064).
        .onChange(of: coveredBySheet) { _, covered in
            appState.chatCoveredBySheet = covered
            if !covered { appState.clearShownChatNotifications() }
        }
        .onDisappear {
            scroller.viewDisappeared()
            appState.noteRoomView(roomViewID, shows: nil)
            if coveredBySheet { appState.chatCoveredBySheet = false }
        }
    }

    /// One of the room's own sheets or prompts is up (V2's screen keeps its own).
    private var coveredBySheet: Bool {
        showingInfo || showingSettings || showingDisbandConfirmation || copyPendingDelete != nil || choosingPicture != nil
    }

    /// Where a member's `MEDIA:` files are read: its own profile on the
    /// connected Hermes, where Hermes saved them. Another gateway's bot gets
    /// none, so its tags stay text; a member taken out is read through the
    /// transcript's roster, which keeps former members (issue 4704).
    private func mediaResolver(for member: GroupMember?) -> GatewayMediaDataURLResolver? {
        GroupRoomTurns.localProfile(of: member).map { appState.roomGatewayMediaResolver(for: $0) }
    }

    /// In a room someone else hosts, where the message on its way stands:
    /// its post goes through your Hermes (RoomPosts.swift).
    private var copyPostState: RoomPostText.RowState? {
        guard let copy = surface?.copy, appState.pendingRoomMessage != nil else { return nil }
        return RoomPostText.rowState(
            post: appState.activeRoomCopyPost,
            inFlight: appState.activeRoomSendInFlight,
            takesPosts: appState.activeRoomCopyTakesPosts,
            roomOver: copy.status == "ended",
            settling: appState.activeRoomCopyPostUnsettled,
            waitedOut: appState.activeRoomCopyPostWaitedOut,
            canAsk: appState.canPostInRoomCopies
        )
    }

    /// One of the transcript's rows.
    @ViewBuilder
    private func roomRow(_ row: TranscriptRow) -> some View {
        switch row.kind {
        case .room(.event(let event, let members, let continuesRun, let boards, let byline)):
            GroupEventRow(
                event: event, members: members, continuesRun: continuesRun,
                host: byline.host, attribution: byline.attribution, boards: boards,
                mediaResolver: event.isMemberMessage
                    ? mediaResolver(for: GroupRoomTurns.speaker(of: event, members: members)) : nil
            )
            // Set on the row, which its own cell draws: its boards' diffs and
            // review rounds are read on the room's dashboard, a far room's too.
            .environment(\.richCardHostDashboard, appState.activeRoomSurface?.dashboardID)
        case .room(.pending(let text, let members, let isSending, let copyPost, let files)):
            GroupUserBubble(text: text, members: members, timestamp: nil, eventID: row.id, files: files) {
                if let copyPost {
                    // In a room someone else hosts, where its post through
                    // your Hermes stands.
                    RoomCopyPostFooter(
                        state: copyPost,
                        retry: {
                            ChatViewportWatch.shared.command("room latest (retry)")
                            scroller.explicitLatestRequested(animated: false)
                            Task { await appState.sendGroupRoomMessage(text) }
                        },
                        edit: { appState.editActiveRoomCopyPost() },
                        copy: {
                            UIPasteboard.general.string = text
                            Haptics.success()
                        },
                        dismiss: { appState.dismissActiveRoomCopyPost() }
                    )
                } else if isSending {
                    Text(AppLocalization.string("Sending…"))
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    // Ambiguous outcome: the message may or may not have
                    // landed. Retry reuses the SAME event id, so the
                    // gateway deduplicates — never a twin message.
                    Button {
                        // A retry keeps its event id, so the send observer
                        // won't see it.
                        ChatViewportWatch.shared.command("room latest (retry)")
                        scroller.explicitLatestRequested(animated: false)
                        Task { await appState.sendGroupRoomMessage(text) }
                    } label: {
                        Label(
                            AppLocalization.string("Not delivered — retry", table: .rooms),
                            systemImage: "arrow.clockwise"
                        )
                        .scaledFont(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.conduitAccent)
                }
            }
        case .room(.responding(let member, let state)):
            GroupRespondingRow(member: member, state: state)
        case .room(.empty(let roomID, let members, let takesPosts)):
            GroupRoomEmptyState(roomID: roomID, members: members, takesPosts: takesPosts)
        default:
            // A chat's rows (ChatView); a room has none.
            EmptyView()
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if !isV2 {
            // V2 pushes the room like a chat and keeps the system Back
            // button, so the edge swipe leaves it too (V2Shell closes the
            // room when its screen is popped).
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    appState.closeGroupRoom()
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(.subheadline.weight(.semibold))
                }
                .accessibilityLabel(Text(AppLocalization.string("Leave this group chat", table: .rooms)))
            }
        }
        ToolbarItem(placement: .principal) {
            GroupRoomTitle(
                name: surface?.room.name ?? "",
                subtitle: memberSummary,
                members: members,
                picture: surface.flatMap { appState.groupRoomPicture(roomID: $0.room.roomID) }
            )
            // The bar's items don't get the looks the screen sets above
            // `.toolbar`: set here, so other people's agents draw in the
            // title as in the transcript and on Bots Home.
            .environment(\.groupRoomLooks, appState.activeRoomLooksShown)
        }
        if !isV2 {
            // V2's conversation menu carries these with the gateway's state.
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    GroupRoomActionItems(
                        onShowInfo: { showingInfo = true },
                        onDisband: { showingDisbandConfirmation = true },
                        onChoosePicture: { choosingPicture = $0 },
                        onOpenSettings: { showingSettings = true },
                        onDeleteCopy: { copyPendingDelete = $0 }
                    )
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .scaledFont(.callout.weight(.semibold))
                }
                .accessibilityLabel(Text(AppLocalization.string("Group chat actions", table: .rooms)))
            }
        }
    }

    // MARK: - Approvals

    /// A member's tool call the room is holding for the user. These are
    /// driver state, not log events, so they sit above the composer until
    /// they are answered or the gateway drops them.
    @ViewBuilder
    private var pendingApprovals: some View {
        let approvals = appState.activeRoomPendingApprovals
        if !approvals.isEmpty {
            let cards = VStack(spacing: 8) {
                ForEach(approvals) { approval in
                    GroupApprovalCard(
                        approval: approval,
                        memberName: memberName(for: approval.memberID),
                        answer: appState.roomApprovalAnswers[approval.id]
                    ) { choice in
                        Task { await appState.respondToRoomApproval(approval, choice: choice) }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            if approvals.count == 1, !foldLaptop {
                cards
            } else {
                // Several members waiting at once scroll in a bounded strip,
                // so the transcript and composer keep their room. In the
                // deck under a laptop's crease, a lone one too, in the room
                // over the composer.
                RoomBarScroll(limit: foldDeck?.lower ?? Self.approvalsStripMaximum, anchor: .top) { cards }
            }
        }
    }

    /// The driver names a member by whichever id its task carries.
    private func memberName(for memberID: String) -> String {
        if let member = GroupRoomTurns.member(withID: memberID, in: members) {
            return GroupRoomTurns.displayName(of: member)
        }
        let key = memberID.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? AppLocalization.string("A member", table: .rooms) : key
    }

    private var memberSummary: String {
        let count = surface?.room.members.count ?? 0
        if !appState.activeRoomPendingApprovals.isEmpty || !appState.activeRoomCopyApprovals.isEmpty {
            return AppLocalization.string("Approval needed")
        }
        if case .leadChoosing(let lead)? = appState.activeRoomPendingRoute {
            let named = GroupRoomTurns.members([lead], namedBy: appState.readingRoomRuntime { appState.shownBotRoster }).first ?? lead
            return AppLocalization.string("\(GroupRoomTurns.displayName(of: named)) is choosing who answers…", table: .rooms)
        }
        if case .routerChoosing? = appState.activeRoomPendingRoute {
            return AppLocalization.string("Choosing who answers…", table: .rooms)
        }
        if let responder = respondingMember {
            let name = GroupRoomTurns.displayName(of: responder)
            switch appState.activeRoomResponderState {
            case .responding: return AppLocalization.string("\(name) is responding…", table: .rooms)
            case .cutOff: return AppLocalization.string("\(name) is cut off", table: .rooms)
            case .unreachable: return AppLocalization.string("\(name) can't be reached", table: .rooms)
            }
        }
        if let driver = appState.activeRoomDriverStatus, driver.working {
            return AppLocalization.string("\(count) members · working…", table: .rooms)
        }
        if appState.activeRoomSettled {
            // Where the transcript said "The room settled.".
            return AppLocalization.string("Settled, nobody had more to say", table: .rooms)
        }
        return AppLocalization.string("\(count) members")
    }
}

/// The room's jump-to-latest button, shown while the reader browses away
/// from the latest event. It observes the scroller's chrome on its own, so
/// the button coming and going redraws it and not the room.
private struct GroupRoomJumpButton: View {
    @ObservedObject var chrome: TranscriptScrollChrome
    let jump: @MainActor () -> Void

    var body: some View {
        if chrome.inputs.showsJumpToLatest {
            Button {
                jump()
            } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 44, height: 44)
            }
            .conduitGlassControl(cornerRadius: 22, tint: Color.conduitAccent.opacity(0.14))
            .accessibilityLabel(AppLocalization.string("Scroll to latest message"))
        }
    }
}

/// A room with nothing in it yet: its picture over an invitation to start.
private struct GroupRoomEmptyState: View {
    @EnvironmentObject private var appState: AppState
    let roomID: String
    let members: [GroupMember]
    /// A room someone else hosts may not take your messages.
    var takesPosts = true

    var body: some View {
        VStack(spacing: 12) {
            GroupRoomIcon(picture: appState.groupRoomPicture(roomID: roomID), members: members, size: 56)
            Text(takesPosts
                ? AppLocalization.string("No messages yet. Say something to the room.", table: .rooms)
                : AppLocalization.string("No messages yet.", table: .rooms))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }
}

/// The open room's actions: Group Info, Group Settings, its picture, Stop
/// while its members are working, and Disband; in a room someone else
/// hosts, Group Info and, once it's over, Delete, as its tile on Bots Home
/// has. In the room's own menu (drawer shell) or V2's conversation menu.
struct GroupRoomActionItems: View {
    @EnvironmentObject private var appState: AppState
    let onShowInfo: () -> Void
    let onDisband: () -> Void
    let onChoosePicture: (GroupRoomPictureRequest) -> Void
    let onOpenSettings: () -> Void
    /// Asks first (the dialog is the screen's, not the menu's).
    let onDeleteCopy: (RoomCopy) -> Void

    var body: some View {
        Button(action: onShowInfo) {
            Label(AppLocalization.string("Group Info", table: .rooms), systemImage: "info.circle")
        }
        if let room = appState.activeRoomSurface?.room, appState.canMuteRoom(room) {
            RoomMuteMenu(room: room, appState: appState)
        }
        // A room someone else hosts is theirs to change.
        if let copy = appState.activeRoomSurface?.copy {
            if appState.canDelete(copy) {
                Divider()
                Button(role: .destructive) { onDeleteCopy(copy) } label: {
                    Label(AppLocalization.string("Delete"), systemImage: "trash")
                }
            }
        } else {
            ownRoomItems
        }
    }

    @ViewBuilder
    private var ownRoomItems: some View {
        if appState.canEditActiveRoomSettings {
            Button(action: onOpenSettings) {
                Label(AppLocalization.string("Group Settings"), systemImage: "gearshape")
            }
        }
        if appState.readingRoomRuntime({ appState.canSetGroupRoomPictures }), let roomID = appState.activeRoomSurface?.room.roomID {
            Button {
                onChoosePicture(.choose)
            } label: {
                Label(AppLocalization.string("Choose Group Picture"), systemImage: "photo")
            }
            if appState.readingRoomRuntime({ appState.canGeneratePictures }) {
                Button {
                    onChoosePicture(.generate)
                } label: {
                    Label(AppLocalization.string("Generate Group Picture"), systemImage: "sparkles")
                }
            }
            if ImagePlaygroundPicture.current == .available {
                Button {
                    onChoosePicture(.playground)
                } label: {
                    Label(AppLocalization.string("Image Playground"), systemImage: "apple.image.playground")
                }
            }
            if appState.hasCustomGroupRoomPicture(roomID: roomID) {
                Button {
                    Task { await appState.setGroupRoomPicture(nil, roomID: roomID) }
                } label: {
                    Label(AppLocalization.string("Remove Group Picture"), systemImage: "photo.badge.minus")
                }
            }
        }
        if appState.readingRoomRuntime({ appState.groupCapabilities?.supports("groups.stop") == true }),
           let driver = appState.activeRoomDriverStatus,
           driver.running || driver.working {
            Button {
                Task { await appState.stopActiveRoomWork() }
            } label: {
                Label(AppLocalization.string("Stop"), systemImage: "stop.fill")
            }
        }
        Button(role: .destructive) {
            onDisband()
        } label: {
            Label(AppLocalization.string("Delete Group Chat"), systemImage: "trash")
        }
    }
}

/// The room's title in the header: its members' pictures and its name in
/// one glass capsule, with who is talking under the name.
struct GroupRoomTitle: View {
    let name: String
    let subtitle: String
    let members: [GroupMember]
    var picture: UIImage? = nil

    var body: some View {
        HStack(spacing: 8) {
            GroupRoomIcon(picture: picture, members: members, size: 28)
            VStack(alignment: .leading, spacing: 0) {
                Text(name)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 14)
        .padding(.vertical, 5)
        .conduitGlassSurface(cornerRadius: 20, tint: .conduitAccent.opacity(0.06))
        // The navigation bar doesn't grow; touch and hold shows it large.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(subtitle))
        .accessibilityShowsLargeContentViewer { Text(name) }
    }
}

// MARK: - Approval card

/// One member's pending approval. Rooms answer Run (once) or Reject only:
/// session and permanent grants aren't offered for a room member's turn.
struct GroupApprovalCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let approval: GroupPendingApproval
    let memberName: String
    let answer: AppState.RoomApprovalAnswer?
    let respond: (String) -> Void

    private var submitting: Bool { answer == .submitting }

    private var failure: String? {
        if case .failed(let message) = answer { return message }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                // One VoiceOver stop for who is asking and why, so the
                // command and buttons that follow keep their context.
                VStack(alignment: .leading, spacing: 2) {
                    Text(submitting
                        ? AppLocalization.string("SENDING DECISION")
                        : (failure == nil ? AppLocalization.string("APPROVAL NEEDED") : AppLocalization.string("TRY AGAIN")))
                        .scaledFont(.caption2.weight(.bold))
                        .tracking(0.5)
                        .foregroundStyle(failure == nil ? Color.orange : Color.red)
                    Text(memberName)
                        .scaledFont(.subheadline.weight(.semibold))
                    if !approval.description.isEmpty {
                        Text(verbatim: ApprovalDisplayText.revealingHidden(HermesApprovalText.description(approval.description)))
                            .scaledFont(.subheadline)
                            .textSelection(.enabled)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                if submitting {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text(AppLocalization.string("SENDING DECISION")))
                }
            }
            if !approval.command.isEmpty {
                ApprovalCommandBox(
                    maxHeight: ApprovalCommandBox<EmptyView>.maxLines
                        * UIFont.preferredFont(forTextStyle: .caption1, in: sizeCategory, from: columnText).lineHeight
                ) {
                    Text(verbatim: ApprovalDisplayText.revealingHidden(HermesApprovalText.command(approval.command)))
                        .scaledFont(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            // Large text and longer translations stack the buttons rather
            // than truncating them, like the chat approval card.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    runButton
                    Spacer(minLength: 0)
                    rejectButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    runButton
                    rejectButton
                }
            }
            .scaledFont(.subheadline.weight(.medium))
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .conduitGlassSurface(cornerRadius: 20, tint: Color.orange.opacity(0.08))
    }

    private var runButton: some View {
        Button {
            respond("once")
        } label: {
            Label(AppLocalization.string("Run"), systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(!approval.allows("once") || submitting)
    }

    private var rejectButton: some View {
        Button(AppLocalization.string("Reject"), role: .destructive) {
            respond("deny")
        }
        .buttonStyle(.bordered)
        .disabled(!approval.allows("deny") || submitting)
    }
}

// MARK: - Event rows

/// One room-log event, rendered by actor kind: the user's messages trail in
/// the accent bubble a chat uses, members' lead with their picture, and
/// every other (or unknown future) kind is a compact system caption — a room
/// this client predates still renders, never crashes.
struct GroupEventRow: View {
    @Environment(\.groupRoomLooks) private var looks
    let event: GroupEvent
    let members: [GroupMember]
    /// The previous row is the same speaker's: no picture or name again.
    var continuesRun = false
    /// In a room someone else hosts, who posts its people's messages: they
    /// aren't yours, unless the copy says one was posted for you.
    var host: String? = nil
    /// Whose the people's posted messages are (RoomPosts.swift).
    var attribution = RoomPostAttribution.none
    /// The boards the agent showed for this message (RoomBoards).
    var boards: [RichBoard] = []
    /// Reads a member's `MEDIA:` files (its own profile's).
    var mediaResolver: GatewayMediaDataURLResolver? = nil

    var body: some View {
        if event.isScheduledPost {
            // A job's post: on the members' side under its job's name, never
            // as the user's own bubble. A bot's work update shows its lines.
            GroupMemberBubble(
                member: nil,
                name: scheduledName,
                text: event.workUpdateText ?? event.messageText ?? "",
                members: members,
                timestamp: event.createdAt,
                roomEventID: event.id,
                roomThreadID: event.threadID
            )
        } else if let name = personName {
            GroupMemberBubble(
                member: nil,
                name: name,
                text: attribution.text(of: event),
                members: members,
                timestamp: event.createdAt,
                continuesRun: continuesRun,
                roomEventID: event.id,
                roomThreadID: event.threadID,
                files: event.attachments.map { $0.attachment(roomID: event.roomID) },
                personLook: looks.person(named: name)
            )
        } else if event.isUserMessage, attribution.poster(of: event) == nil, let host {
            GroupMemberBubble(
                member: nil,
                name: host,
                text: event.messageText ?? "",
                members: members,
                timestamp: event.createdAt,
                continuesRun: continuesRun,
                roomEventID: event.id,
                roomThreadID: event.threadID,
                files: event.attachments.map { $0.attachment(roomID: event.roomID) },
                personLook: looks.home
            )
        } else if event.isUserMessage {
            GroupUserBubble(
                text: attribution.text(of: event), members: members, timestamp: event.createdAt, eventID: event.id,
                files: event.attachments.map { $0.attachment(roomID: event.roomID) }
            ) {
                EmptyView()
            }
        } else if event.isMemberMessage {
            GroupMemberBubble(
                member: GroupRoomTurns.speaker(of: event, members: members),
                name: speakerLabel,
                text: event.messageText ?? "",
                members: members,
                timestamp: event.createdAt,
                continuesRun: continuesRun,
                roomEventID: event.id,
                roomThreadID: event.threadID,
                boards: boards,
                mediaResolver: mediaResolver
            )
        } else {
            GroupSystemEventCaption(event: event, members: members)
        }
    }

    /// The person a room's home posted this message for, when it isn't you.
    private var personName: String? {
        if case .person(let name) = attribution.poster(of: event) { return name }
        return nil
    }

    private var scheduledName: String {
        let name = (event.actor.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        // Unnamed jobs stay told apart by their job id (the actor after "cron:").
        let job = event.actor.id.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
        let label = AppLocalization.string("Scheduled job")
        // Its end, where jobs that share a prefix differ.
        let shown: String = job.count > 12 ? "…" + String(job.suffix(12)) : job
        return job.isEmpty ? label : "\(label) · \(shown)"
    }

    /// The member's name; another person's agent shows its owner in a
    /// chip beside it (GroupMemberOwnerChip).
    private var speakerLabel: String {
        let label = event.actor.displayLabel(members: members)
        return label.isEmpty ? AppLocalization.string("Member", table: .rooms) : label
    }

    /// Two rows in a row from one member (or both from the user, or both
    /// from one of the room's people, or one scheduled job's).
    nonisolated static func sameSpeaker(
        _ previous: GroupEvent, _ next: GroupEvent, attribution: RoomPostAttribution = .none
    ) -> Bool {
        if previous.isScheduledPost || next.isScheduledPost {
            return previous.isScheduledPost && next.isScheduledPost && previous.actor.id == next.actor.id
        }
        if previous.isUserMessage && next.isUserMessage {
            return attribution.poster(of: previous) == attribution.poster(of: next)
        }
        guard previous.isMemberMessage, next.isMemberMessage else { return false }
        let key = previous.actor.id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty && key == next.actor.id.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The pictures in a room's messages, in order: pictures sent into the
/// room where `files` reads them, web pictures, and a member's `MEDIA:`
/// pictures where `resolver` gives its message one. The user's own messages
/// draw their `MEDIA:` lines as text, as in a chat.
enum GroupRoomImageGallery {
    @MainActor
    static func items(
        in events: [GroupEvent],
        files: GatewayMediaDataURLResolver? = nil,
        resolver: (GroupEvent) -> GatewayMediaDataURLResolver? = { _ in nil }
    ) -> [ImageGalleryItem] {
        let items = events.filter(\.isChatMessage).flatMap { event -> [ImageGalleryItem] in
            let parts = GroupMessageParts(event.messageText ?? "")
            // A scheduled post's pictures are the ones its bubble shows.
            let shownParts = event.isScheduledPost
                ? GroupMessageParts(event.workUpdateText ?? event.messageText ?? "") : parts
            let shown = event.isScheduledPost
                ? shownParts.text
                : event.isUserMessage ? (GroupRoomReplyQuote.parse(parts.text)?.message ?? parts.text) : parts.text
            // Its files come first, as its bubble draws them.
            let sent = files.map { files in
                // A scheduled post's bubble draws no Hermes attachments.
                ((event.isScheduledPost ? [] : event.attachments.map { $0.attachment(roomID: event.roomID) })
                    + shownParts.files)
                    .filter { $0.kind == .image && files.roomFileReads.reads($0) }
                    .compactMap { ImageGalleryItem.attachment($0, resolver: files) }
            } ?? []
            let media = event.isMemberMessage ? resolver(event) : nil
            return sent + ChatImageGallery.markdownItems(shown, resolver: media, recognizesGatewayMedia: media != nil)
        }
        return ImageGallery.deduplicated(items)
    }
}

/// A message's files and text. Files a message opens with (`@file:` lines,
/// how Conduit sends a room its uploads) show as chips above the text.
struct GroupMessageParts {
    let text: String
    let files: [Attachment]

    init(_ source: String) {
        let split = MessageNormalizer.splitLeadingFileReferences(source, messageId: "room")
        text = split.content
        files = split.attachments
    }
}

/// A message's files: its pictures as pictures where the room's files can
/// be read (one whole, more as tiles, as in a chat), and its other files as
/// a chat's chips that open and play, else by name.
private struct GroupMessageFiles: View {
    let files: [Attachment]
    var onAccent = false
    @Environment(\.roomFilePictures) private var pictureFiles
    @Environment(\.roomFileReads) private var readFiles

    var body: some View {
        // Only what the room can read: a file on an older plugin stays a name.
        let pictures = pictureFiles.map { resolver in files.filter { $0.kind == .image && resolver.roomFileReads.reads($0) } } ?? []
        if pictures.count > 1 {
            let shown = PictureGrid.shownCount(pictures.count)
            let more = PictureGrid.moreCount(total: pictures.count)
            PictureGridLayout {
                ForEach(Array(pictures.prefix(shown).enumerated()), id: \.element.id) { index, picture in
                    UserImageAttachmentPreview(attachment: picture, gatewayResolver: pictureFiles, isTile: true, onAccent: onAccent,
                                               opensGrid: more != nil && index == shown - 1)
                        .modifier(PictureGridMoreBadge(more: index == shown - 1 ? more : nil))
                }
            }
            .pictureMosaicClip()
        } else if let picture = pictures.first {
            UserImageAttachmentPreview(attachment: picture, gatewayResolver: pictureFiles, onAccent: onAccent, namesUnavailable: true)
        }
        ForEach(pictures.isEmpty ? files : files.filter { file in !pictures.contains { $0.id == file.id } }) { file in
            if let readFiles, readFiles.roomFileReads.reads(file) {
                UserDocumentAttachmentChip(attachment: file, gatewayResolver: readFiles, onAccent: onAccent)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: AttachmentTypePolicy.symbolName(for: file))
                        .scaledFont(.callout)
                        .frame(width: 30, height: 30)
                        .background(
                            (onAccent ? Color.white.opacity(0.18) : Color.primary.opacity(0.07)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    Text(AttachmentTypePolicy.displayName(for: file))
                        .scaledFont(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(onAccent ? Color.white : Color.primary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(AppLocalization.string("Attached: \(AttachmentTypePolicy.displayName(for: file))", table: .rooms)))
            }
        }
    }
}

/// The user's message: the chat's accent bubble on the trailing side, its
/// time and a Copy button under it. `footer` carries a pending send's state.
struct GroupUserBubble<Footer: View>: View {
    /// Its time is said in the App Language's locale: a switch redraws it.
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let text: String
    let members: [GroupMember]
    let timestamp: Double?
    /// The room event it is: its "Replying to" card scrolls to the message
    /// it quoted; a send not in the log yet looks through all of it.
    var eventID: String? = nil
    /// The files Hermes keeps as the message's own attachments.
    var files: [Attachment] = []
    @ViewBuilder let footer: Footer

    var body: some View {
        let parts = GroupMessageParts(text)
        // A message that quoted a whole room message shows a compact
        // "Replying to" card instead of the full quote.
        let reply = GroupRoomReplyQuote.parse(parts.text)
        let ownText = reply?.message ?? parts.text
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 2) {
                VStack(alignment: .leading, spacing: 8) {
                    GroupMessageFiles(files: files + parts.files, onAccent: true)
                    if let reply {
                        ReplyReferenceQuoteCard(quote: reply.quote, authorName: reply.author, quotedIn: eventID)
                    }
                    if !ownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HugsIdealWidth {
                            MarkdownText(
                                source: GroupRoomMentions.linkingMarkdown(ownText, members: members),
                                foregroundStyle: .white,
                                usesAccentSurface: true
                            )
                        }
                    }
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(
                    LinearGradient(
                        colors: [.conduitUserBubble, .conduitUserBubbleShade],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 21, style: .continuous)
                )
                // On its way: what its thread from the composer hangs from.
                .background { if timestamp == nil { SentBubbleMark() } }
                .overlay {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
                }
                .shadow(color: Color.conduitAccent.opacity(0.16), radius: 14, y: 6)
                HStack(spacing: 2) {
                    footer
                    if let timestamp {
                        Text(GroupBubbleTime.text(timestamp))
                            .scaledFont(.caption2)
                            .foregroundStyle(.conduitTertiary)
                            .lineLimit(1)
                    }
                    // Like a chat, Copy takes only what the user wrote.
                    if !ownText.isEmpty {
                        GroupMessageCopyButton(text: GroupRoomMentions.refanged(ownText), label: .message)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// A member's message: its picture, name and time (once per run) over a
/// soft bubble, and the Copy button under it.
struct GroupMemberBubble: View {
    /// Its time is said in the App Language's locale: a switch redraws it.
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let member: GroupMember?
    let name: String
    let text: String
    let members: [GroupMember]
    let timestamp: Double?
    var continuesRun = false
    /// A hosted room's event id: its messages can be quoted and read
    /// aloud. A Desktop group, read-only here, passes none.
    var roomEventID: String? = nil
    /// The thread it was said in: a reply to it goes there (as Desktop's do).
    var roomThreadID: String? = nil
    /// The boards the agent showed with this message, under its bubble.
    var boards: [RichBoard] = []
    /// A person's message's Hermes attachments (a room over Links shows
    /// people's messages on this side), above its `@file:` files.
    var files: [Attachment] = []
    /// Reads the files its `MEDIA:` tags attach, from its own profile on
    /// the connected Hermes, as a Bot Chat's reply does. Nil (a Desktop
    /// group, another gateway's bot) leaves the tags as text.
    var mediaResolver: GatewayMediaDataURLResolver? = nil
    /// A person's look (RoomLooks), for one of the room's people: their
    /// picture and color, as their own Conduit gave them.
    var personLook: RoomLook? = nil
    @Environment(\.groupRoomLooks) private var looks
    @Environment(\.groupMemberTints) private var tints
    /// The room's resolver, which a Desktop card in a message without one
    /// of its own still reads (#1522).
    @Environment(\.gatewayMediaFiles) private var roomFiles

    /// The picture beside the name, above the bubble.
    static let avatarSize: CGFloat = 24
    /// The room left past a bot's bubble. A bot's reply is long, like a
    /// chat's, so the bubble runs nearly to the edge; the picture and the
    /// tinted bubble already say who is talking.
    static let trailingRoom: CGFloat = 8

    private var tint: CustomAccentColor? { member.flatMap { tints[$0.identityKey] } ?? personLook?.tint }

    /// Whose agent it is, when it's another person's: their name, beside
    /// the agent's (Eric, 2026-11-07: "Bot · Owner's" read oddly).
    /// None in a room of only your own Hermes: every bot there is yours.
    private var owner: String? { GroupRoomTurns.shownOwner(of: member, ownHermes: looks.ownHermes) }

    func quoteButton(text: String) -> GroupMessageQuoteButton {
        GroupMessageQuoteButton(text: text, authorName: name, authorHandle: handle, threadID: roomThreadID)
    }

    /// The member's tag, when the room can be addressed to it.
    private var handle: String? {
        // A member taken out, or out of the room over Links, keeps its name,
        // not a mention or a Reply to it: the room can't be addressed to it
        // (GroupRoomRecipients.pickable). Quoting what it said still works
        // (it quotes the message).
        guard roomEventID != nil, member?.isAddressable != false,
              let handle = member?.handle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !handle.isEmpty else { return nil }
        return handle
    }

    var body: some View {
        let parts = GroupMessageParts(text)
        // The picture sits by the name, not in a column of its own, so the
        // bubble starts at the column's edge and runs nearly the chat's
        // width (Eric, 2026-11-06).
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if !continuesRun {
                    HStack(spacing: 7) {
                        avatar
                        Text(name)
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(tint.map { Color(uiColor: $0.readableColor) } ?? .secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if let owner {
                            GroupMemberOwnerChip(owner: owner, look: looks.person(named: owner))
                        }
                        if let timestamp {
                            Text(GroupBubbleTime.text(timestamp))
                                .scaledFont(.caption2)
                                .foregroundStyle(.conduitTertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    GroupMessageFiles(files: files + parts.files)
                    if !parts.text.isEmpty {
                        HugsIdealWidth {
                            MarkdownText(
                                source: GroupRoomMentions.linkingMarkdown(parts.text, members: members, tints: tints),
                                gatewayMediaDataURL: mediaResolver.map { resolver in
                                    { path in await resolver.dataURL(for: path) }
                                }
                            )
                            .environment(\.gatewayMediaFiles, mediaResolver ?? roomFiles)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .groupMemberBubbleSurface(tint: tint)
                if !boards.isEmpty {
                    RoomBoardsView(boards: boards)
                        .frame(maxWidth: 560, alignment: .leading)
                        .padding(.top, 6)
                }
                if !parts.text.isEmpty {
                    HStack(spacing: 2) {
                        GroupMessageCopyButton(text: GroupRoomMentions.refanged(parts.text), label: .response)
                        if let roomEventID {
                            quoteButton(text: parts.text)
                            GroupReadAloudButton(eventID: roomEventID, text: parts.text, memberProfile: member?.profile)
                        }
                    }
                    .padding(.leading, 4)
                }
            }
            Spacer(minLength: GroupMemberBubble.trailingRoom)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var avatar: some View {
        GroupMemberHeaderAvatar(member: member, name: name, handle: handle, look: personLook)
    }
}

/// Whose another person's agent is, after its name: their picture and name
/// in a small capsule, as their own Conduit gives the picture.
struct GroupMemberOwnerChip: View {
    let owner: String
    let look: RoomLook?

    var body: some View {
        HStack(spacing: 4) {
            BotAvatarView(name: owner, label: owner, colorString: look?.color, image: look?.image, size: 14, round: true)
            Text(verbatim: owner)
                .scaledFont(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.leading, 2)
        .padding(.trailing, 7)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.07), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(AppLocalization.string("\(owner)'s agent", table: .rooms)))
    }
}

/// The room's members under its title, each a pill with its picture, its
/// name in its bot's color and how its turn went ("passed", "replied",
/// "responding…"), as Desktop's group header shows them. Tapping one picks
/// the bot in the "To" row, as tapping its picture does.
struct GroupRoomStatusStrip: View {
    let members: [GroupMember]
    let statuses: [String: GroupMemberStatus]
    /// The room's lead, when its Who answers setting names one.
    var leadKey: String? = nil
    @Environment(\.groupMemberTints) private var tints
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !members.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(members, id: \.identityKey) { member in
                        pill(member)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: statuses)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AppLocalization.string("Members", table: .rooms))
        }
    }

    @ViewBuilder
    private func pill(_ member: GroupMember) -> some View {
        let name = GroupRoomTurns.displayName(of: member)
        // One the room can't be addressed to (out over Links, or taken out)
        // isn't a button that would pick it in the To row.
        let handle = member.isAddressable ? member.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
        let status = statuses[member.identityKey]
        let isLead = member.identityKey == leadKey
        let label = GroupRoomStatusPill(
            member: member, name: name, status: status, tint: tints[member.identityKey], isLead: isLead
        )
        if handle.isEmpty {
            label
        } else {
            GroupMemberMentionButton(handle: handle, name: name) { label }
                .accessibilityLabel(Text(GroupRoomStatusPill.spokenName(name, isLead: isLead)))
                .accessibilityValue(Text(status?.spoken ?? ""))
                .accessibilityHint(Text(AppLocalization.string("Picks this bot in the To row", table: .rooms)))
        }
    }
}

/// One member's pill: picture, name, and the word for its status. The
/// room's lead carries Group Settings' crown beside its name.
struct GroupRoomStatusPill: View {
    let member: GroupMember
    let name: String
    let status: GroupMemberStatus?
    let tint: CustomAccentColor?
    var isLead = false

    static func spokenName(_ name: String, isLead: Bool) -> String {
        isLead ? "\(name), \(AppLocalization.string("Lead", table: .rooms))" : name
    }

    var body: some View {
        let color = tint.map { Color(uiColor: $0.readableColor) } ?? Color.primary
        HStack(spacing: 5) {
            GroupMemberAvatar(member: member, name: name, size: 20)
            Text(name)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(1)
            if isLead {
                Image(systemName: "crown.fill")
                    .scaledFont(.caption2)
                    .foregroundStyle(.yellow)
                    .accessibilityHidden(true)
            }
            if let status {
                Text(verbatim: status.label)
                    .scaledFont(.caption)
                    .foregroundStyle(statusColor(status))
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .padding(.leading, 3)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .conduitGlassSurface(cornerRadius: 14, tint: .conduitAccent.opacity(0.06))
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        // The bar doesn't grow past the title's sizes.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Self.spokenName(name, isLead: isLead)))
        .accessibilityValue(Text(status?.spoken ?? ""))
    }

    private func statusColor(_ status: GroupMemberStatus) -> Color {
        switch status {
        case .failed, .unavailable: return .red
        case .needsApproval: return .orange
        case .responding: return tint.map { Color(uiColor: $0.readableColor) } ?? .conduitAccent
        default: return .secondary
        }
    }
}

/// A member's picture beside its name. Where the room can be addressed to
/// it, tapping it picks the bot in the "To" row, through a 44 pt target
/// around the drawn 24 pt picture.
struct GroupMemberHeaderAvatar: View {
    let member: GroupMember?
    let name: String
    let handle: String?
    var look: RoomLook? = nil

    var body: some View {
        let size = GroupMemberBubble.avatarSize
        Group {
            if let handle {
                GroupMemberMentionButton(handle: handle, name: name) {
                    GroupMemberAvatar(member: member, name: name, size: size, look: look)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(-(44 - size) / 2)
            } else {
                GroupMemberAvatar(member: member, name: name, size: size, look: look)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Compact caption for gateway/system/unknown room events.
struct GroupSystemEventCaption: View {
    let event: GroupEvent
    let members: [GroupMember]

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 1) {
                Text(caption)
                // A linked member's failure says why, as its Hermes wrote it.
                if let detail = GroupRoomTurns.failureDetail(event, members: members) {
                    Text(verbatim: detail)
                        .multilineTextAlignment(.center)
                }
            }
            .scaledFont(.caption2)
            .foregroundStyle(.conduitTertiary)
            .accessibilityElement(children: .combine)
            if event.kind == "room.activity", GroupRoomTurns.roomActivityOutcome(event) == .bounded {
                GroupRoomContinueButton(eventID: event.id)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 2)
    }

    /// "Ada and Linus", in the App Language like the rest of the app.
    private func names(_ members: [GroupMember]) -> String {
        let names = members.map(GroupRoomTurns.displayName(of:))
        let formatter = ListFormatter()
        formatter.locale = AppLocalization.formattingLocale
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    /// `turn.*` events are one member's turn, never the whole room: they
    /// name the member. Only `room.activity` speaks for the room.
    private var caption: String {
        let name = GroupRoomTurns.member(for: event, members: members).map { GroupRoomTurns.displayName(of: $0) } ?? ""
        switch event.kind {
        case "room.renamed": return AppLocalization.string("The room was renamed.", table: .rooms)
        case "room.members_changed":
            // Who joined and who left, as Hermes Desktop says it (issue 4704).
            guard let change = GroupRoomTurns.membersChange(event), !(change.joined.isEmpty && change.left.isEmpty) else {
                return AppLocalization.string("The room's members changed.", table: .rooms)
            }
            let joined = change.joined.isEmpty ? nil : AppLocalization.string("\(names(change.joined)) joined.", table: .rooms)
            let left = change.left.isEmpty ? nil : AppLocalization.string("\(names(change.left)) left.", table: .rooms)
            return [joined, left].compactMap { $0 }.joined(separator: " ")
        case "room.disbanded": return AppLocalization.string("This room was disbanded.", table: .rooms)
        case "room.stop_requested": return AppLocalization.string("Stop requested.", table: .rooms)
        case "room.context_set": return AppLocalization.string("The room's settings changed.", table: .rooms)
        case "room.continued": return AppLocalization.string("The conversation continued.", table: .rooms)
        case "room.assignment":
            // The lead's pick for a message that named nobody.
            let lead = event.payload["lead_member_id"]?.stringValue
                .flatMap { GroupRoomTurns.member(withID: $0, in: members) }
                .map(GroupRoomTurns.displayName(of:)) ?? AppLocalization.string("The lead", table: .rooms)
            let picked = GroupRoomTurns.memberIDs(event.payload["member_ids"], in: members)
            let leadID = event.payload["lead_member_id"]?.stringValue?.lowercased()
            let keptIt = picked.count == 1 && (picked[0].memberID?.lowercased() ?? picked[0].identityKey.lowercased()) == leadID
            if event.payload["fallback"]?.boolValue == true || picked.isEmpty || keptIt {
                return AppLocalization.string("\(lead) is taking this.", table: .rooms)
            }
            return AppLocalization.string("\(lead) gave this to \(names(picked)).", table: .rooms)
        case "room.routed":
            // The router's pick for a message that named nobody.
            if event.payload["fallback"]?.boolValue == true {
                return AppLocalization.string("Couldn't choose who answers, so everyone will.", table: .rooms)
            }
            let picked = GroupRoomTurns.memberIDs(event.payload["member_ids"], in: members)
            if event.payload["everyone"]?.boolValue == true || picked.isEmpty {
                return AppLocalization.string("Assigned to everyone.", table: .rooms)
            }
            return AppLocalization.string("Assigned to \(names(picked)).", table: .rooms)
        case "room.activity":
            switch GroupRoomTurns.roomActivityOutcome(event) {
            // Settled is the title's ("Settled, nobody had more to say").
            case .settled, .other: return AppLocalization.string("Room updated.", table: .rooms)
            case .bounded: return AppLocalization.string("The conversation reached its turn limit.", table: .rooms)
            }
        case "turn.failed":
            return name.isEmpty
                ? AppLocalization.string("A member's turn failed.", table: .rooms)
                : AppLocalization.string("\(name)'s turn failed.", table: .rooms)
        case "turn.cancelled":
            return name.isEmpty
                ? AppLocalization.string("Work was stopped.", table: .rooms)
                : AppLocalization.string("\(name)'s turn was stopped.", table: .rooms)
        case "member.unavailable":
            return name.isEmpty
                ? AppLocalization.string("A member is unavailable.", table: .rooms)
                : AppLocalization.string("\(name) is unavailable.", table: .rooms)
        default: return AppLocalization.string("Room updated.", table: .rooms)
        }
    }
}


/// Continue under a discussion paused at its cap, while the host can still
/// reopen it (`groups.continue`): another budget of rounds and messages.
struct GroupRoomContinueButton: View {
    @EnvironmentObject private var appState: AppState
    let eventID: String

    var body: some View {
        if let pause = appState.activeRoomContinuablePauses[eventID] {
            let continuing = appState.continuingRoomDiscussions.contains(pause.discussionEventID)
            Button {
                Haptics.light()
                Task { await appState.continueActiveRoomDiscussion(pause.discussionEventID) }
            } label: {
                Label(AppLocalization.string("Continue"), systemImage: "arrow.forward.circle")
                    .scaledFont(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(.conduitAccent)
            .disabled(continuing || appState.activeRoomSavedAt != nil || !appState.readingRoomRuntime { appState.isConnected })
            .accessibilityHint(Text(AppLocalization.string("Lets the members keep talking about this message.", table: .rooms)))
        }
    }
}

/// The member whose turn is running, as a placeholder bubble where their
/// reply will land.
struct GroupRespondingRow: View {
    @EnvironmentObject private var appState: AppState
    let member: GroupMember
    /// A member on another Hermes whose route is cut off or unreachable
    /// says so where its reply would land.
    var state: GroupResponderState = .responding
    @Environment(\.groupMemberTints) private var tints

    var body: some View {
        let name = GroupRoomTurns.displayName(of: member)
        let tint = tints[member.identityKey]
        // As on its bubble, the picture picks the bot in the "To" row.
        let trimmed = member.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let handle: String? = trimmed.isEmpty ? nil : trimmed
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    GroupMemberHeaderAvatar(member: member, name: name, handle: handle)
                    Text(name)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(tint.map { Color(uiColor: $0.readableColor) } ?? .secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    switch state {
                    case .responding:
                        ProgressView()
                            .controlSize(.mini)
                        Text(AppLocalization.string("Responding…"))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    case .cutOff:
                        Image(systemName: "exclamationmark.triangle")
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                        Text(AppLocalization.string("Cut off: its Hermes no longer accepts this room", table: .rooms))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    case .unreachable:
                        Image(systemName: "wifi.exclamationmark")
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                        Text(AppLocalization.string("Can't be reached. Hermes keeps trying.", table: .rooms))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .groupMemberBubbleSurface(tint: tint)
            }
            Spacer(minLength: GroupMemberBubble.trailingRoom)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(spokenLabel(name)))
        .accessibilityAddTraits(.updatesFrequently)
        // The row reads as one, so its picture's mention is an action.
        .accessibilityActions {
            if let handle, appState.canQuoteIntoRoom() {
                Button(AppLocalization.string("Mention \(name)", table: .rooms)) {
                    appState.mentionInRoomComposer(handle: handle)
                }
            }
        }
    }

    private func spokenLabel(_ name: String) -> String {
        switch state {
        case .responding: return AppLocalization.string("\(name) is responding…", table: .rooms)
        case .cutOff: return AppLocalization.string("\(name) is cut off", table: .rooms)
        case .unreachable: return AppLocalization.string("\(name) can't be reached", table: .rooms)
        }
    }
}

private struct ReadsOpenRoomRuntimeKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether a member's avatar reads the open group chat's dashboard's
    /// bots (a far room open in place); off on Bots Home, whose tiles are
    /// their own dashboard's.
    var readsOpenRoomRuntime: Bool {
        get { self[ReadsOpenRoomRuntimeKey.self] }
        set { self[ReadsOpenRoomRuntimeKey.self] = newValue }
    }
}

private struct RoomTileDashboardKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The combined dashboard whose group chat a Bots Home tile is, when it
    /// isn't the one on screen: its members' faces are that dashboard's bots
    /// and pictures, read on its kept runtime (build 283: a far room's
    /// faces drew from this dashboard's, at random).
    var roomTileDashboardID: UUID? {
        get { self[RoomTileDashboardKey.self] }
        set { self[RoomTileDashboardKey.self] = newValue }
    }
}

/// A room member's picture: the bot's own (its profile's avatar), else its
/// starter face. Another person's member wears the look their Conduit sent.
struct GroupMemberAvatar: View {
    let member: GroupMember?
    let name: String
    let size: CGFloat
    /// A person's look, for a bubble that isn't a member's.
    var look: RoomLook? = nil
    /// Inside a tab that holds its updates back (a room's tile on Bots
    /// Home), the face follows them, as `BotMonogramView` does; elsewhere
    /// (the room's own screen) AppState itself (audit 1722, issue 3147).
    @Environment(\.v2ShownUpdates) private var held

    var body: some View {
        if let held {
            GroupMemberHeldAvatar(member: member, name: name, size: size, look: look, updates: held)
        } else {
            GroupMemberLiveAvatar(member: member, name: name, size: size, look: look)
        }
    }
}

/// GroupMemberAvatar following a tab's held updates.
private struct GroupMemberHeldAvatar: View {
    let member: GroupMember?
    let name: String
    let size: CGFloat
    let look: RoomLook?
    @ObservedObject var updates: V2ShownUpdates
    @Environment(\.groupRoomLooks) private var roomLooks
    @Environment(\.readsOpenRoomRuntime) private var readsOpenRoom
    @Environment(\.roomTileDashboardID) private var tileDashboardID

    var body: some View {
        groupMemberAvatarFace(
            appState: updates.appState, member: member, name: name, size: size, look: look,
            roomLooks: roomLooks, readsOpenRoom: readsOpenRoom, tileDashboardID: tileDashboardID
        )
    }
}

/// GroupMemberAvatar following AppState.
private struct GroupMemberLiveAvatar: View {
    let member: GroupMember?
    let name: String
    let size: CGFloat
    let look: RoomLook?
    @EnvironmentObject private var appState: AppState
    @Environment(\.groupRoomLooks) private var roomLooks
    /// Off outside the room's screen (Bots Home's tiles): a far room open
    /// in place doesn't lend them its bots.
    @Environment(\.readsOpenRoomRuntime) private var readsOpenRoom
    @Environment(\.roomTileDashboardID) private var tileDashboardID

    var body: some View {
        groupMemberAvatarFace(
            appState: appState, member: member, name: name, size: size, look: look,
            roomLooks: roomLooks, readsOpenRoom: readsOpenRoom, tileDashboardID: tileDashboardID
        )
    }
}

/// The face itself, drawn from whichever AppState its view follows: a
/// function, not a view of its own, so it's built again with each redraw
/// of the view that follows (a view holding only AppState would compare
/// equal and skip it), as `botMonogramFace` is.
@MainActor
private func groupMemberAvatarFace(
    appState: AppState, member: GroupMember?, name: String, size: CGFloat, look: RoomLook?,
    roomLooks: RoomLooks, readsOpenRoom: Bool, tileDashboardID: UUID? = nil
) -> some View {
    /// The open room's dashboard's, where this avatar is the room's; a far
    /// room's tile's, its own dashboard's.
    func reading<T>(_ body: () -> T) -> T {
        if let tileDashboardID, let runtime = appState.keptDashboardRuntimes[tileDashboardID]?.runtime {
            return appState.act(onRuntime: runtime, body)
        }
        return readsOpenRoom ? appState.readingRoomRuntime(body) : body()
    }
    // A far room's tile whose dashboard isn't kept connected: its members
    // are its own dashboard's bots as Bots Home last read them, faced by
    // that dashboard's pictures kept here, never this dashboard's bots by
    // name. Nothing is fetched until it's back.
    if let tileDashboardID, appState.keptDashboardRuntimes[tileDashboardID] == nil {
        let bot: BotProfile? = member == nil && look != nil ? nil : GroupRoomTurns.rosterBot(
            for: member, name: name, in: appState.combinedDashboardBots[tileDashboardID]?.bots ?? []
        )
        let image = bot.flatMap { bot in
            bot.hasAvatar
                ? appState.farAvatarURL(for: bot.name, on: tileDashboardID).flatMap { ProfileAvatarImageCache.image(at: $0) }
                : nil
        }
        return groupMemberAvatarFace(
            appState: appState, bot: bot, image: image, fetchID: bot.map { "\($0.name)|\($0.hasAvatar)|far" } ?? "",
            name: name, size: size, look: look ?? roomLooks.member(member),
            isPerson: member == nil && look != nil, readsOpenRoom: readsOpenRoom,
            tileDashboardID: tileDashboardID
        )
    }
    // The roster bot this member is. A person's bubble, which comes with
    // their look, is never matched to one of your bots by name.
    let bot: BotProfile? = member == nil && look != nil ? nil : reading { appState.groupMemberBot(member, name: name) }
    return groupMemberAvatarFace(
        appState: appState, bot: bot, image: bot.flatMap { bot in reading { appState.botAvatarImage(for: bot) } },
        fetchID: bot.map { bot in "\(bot.name)|\(bot.hasAvatar)|\(reading { appState.botAvatarGeneration })|\(reading { appState.botPictureRevision(bot.name) })|\(reading { appState.isConnected })" } ?? "",
        name: name, size: size, look: look ?? roomLooks.member(member),
        isPerson: member == nil && look != nil, readsOpenRoom: readsOpenRoom,
        tileDashboardID: tileDashboardID
    )
}

/// `groupMemberAvatarFace` with what it read: the member's bot and its
/// picture, else the look another person's Conduit sent.
@MainActor @ViewBuilder
private func groupMemberAvatarFace(
    appState: AppState, bot: BotProfile?, image: UIImage?, fetchID: String, name: String, size: CGFloat,
    look: RoomLook?, isPerson: Bool = false, readsOpenRoom: Bool, tileDashboardID: UUID?
) -> some View {
    if let bot {
        BotAvatarView(
            name: bot.name,
            label: bot.displayLabel,
            colorString: bot.shownColor,
            image: image,
            size: size,
            face: bot.faceLook
        )
        // Connecting fetches again: a kept bot's fetch fails offline. A
        // far room's bots are fetched from their own dashboard.
        .task(id: fetchID) {
            if let tileDashboardID {
                // A far room's tile: fetched into its own dashboard's store,
                // and only through its own kept connection.
                guard let runtime = appState.keptDashboardRuntimes[tileDashboardID]?.runtime else { return }
                await appState.actAcrossAwaits(onRuntime: runtime) { await appState.loadBotAvatarRetrying(bot) }
            } else if readsOpenRoom {
                await appState.onRoomRuntime { await appState.loadBotAvatarRetrying(bot) }
            } else {
                await appState.loadBotAvatarRetrying(bot)
            }
        }
        .accessibilityHidden(true)
    } else {
        // Another person's agent (a squircle), or a person (round, their
        // bubble comes with their look): as their own Conduit draws them.
        BotAvatarView(name: name, label: name, colorString: look?.color, image: look?.image, size: size, round: isPerson)
            .accessibilityHidden(true)
    }
}

/// How the open room's new picture is made: picked from Photos, or
/// generated by Hermes.
enum GroupRoomPictureRequest: String, Identifiable {
    case choose, generate
    /// Apple's Image Playground (ImagePlaygroundPicture).
    case playground
    var id: String { rawValue }
}

/// Picks or generates a picture for the open room and saves it, or for
/// `target`, a room's tile on Bots Home. On the screen, not in its menu: a
/// sheet raised as a menu closes may never show.
struct GroupRoomPicturePicker: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Binding var request: GroupRoomPictureRequest?
    var isEnabled = true
    /// The room the picture is for, when it isn't the open one.
    var target: GroupRoom?
    @State private var picked: UIImage?
    @State private var room: GroupRoom?
    /// Image Playground's own sheet, which `.sheet(item:)` can't hold.
    @State private var showingPlayground = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            picker(content)
        } else {
            content
        }
    }

    /// The requests shown in a sheet of ours; Image Playground has its own.
    private var sheetRequest: Binding<GroupRoomPictureRequest?> {
        Binding(
            get: { request == .playground ? nil : request },
            set: { request = $0 }
        )
    }

    private func picker(_ content: Content) -> some View {
        content
            .sheet(item: sheetRequest) { request in
                switch request {
                case .choose:
                    ImagePicker(image: $picked)
                case .generate:
                    // One room for the prompt and the save: the open one
                    // (the capture below may still hold the last one while
                    // this sheet is first built).
                    let target = self.target ?? appState.activeRoomSurface?.room ?? room
                    GeneratePictureSheet(
                        defaultPrompt: PictureGeneration.groupPrompt(
                            name: target?.name ?? "",
                            members: target?.members.map { GroupRoomTurns.displayName(of: $0) } ?? []
                        ),
                        forGroup: true
                    ) { image in
                        guard let roomID = target?.roomID else { return }
                        Task { await appState.setGroupRoomPicture(image, roomID: roomID) }
                    }
                    .environmentObject(appState)
                case .playground:
                    EmptyView()
                }
            }
            .imagePlaygroundPicture(
                isPresented: $showingPlayground,
                prompt: ImagePlaygroundPicture.Prompt(
                    name: room?.name ?? "",
                    details: room?.members.map { GroupRoomTurns.displayName(of: $0) } ?? []
                ),
                source: room.flatMap { appState.groupRoomPicture(roomID: $0.roomID) },
                onImage: { image in
                    guard let roomID = room?.roomID else { return }
                    Task { await appState.setGroupRoomPicture(image, roomID: roomID) }
                },
                onFailure: { appState.errorMessage = AppLocalization.string("That picture could not be used.") }
            )
            .onChange(of: showingPlayground) { _, showing in
                if !showing, request == .playground { request = nil }
            }
            .onChange(of: request) { _, request in
                // The room the menu was for, even if another opens meanwhile.
                if request != nil { room = target ?? appState.activeRoomSurface?.room }
                if request == .playground { showingPlayground = true }
            }
            .onChange(of: picked) { _, image in
                guard let image else { return }
                picked = nil
                guard let roomID = room?.roomID else { return }
                Task { await appState.setGroupRoomPicture(image, roomID: roomID) }
            }
            // Whether the menu offers Generate Group Picture: asked only
            // where a room is open, again for each room.
            .task(id: "\(appState.activeRoomSurface?.room.roomID ?? "")|\(appState.canSetGroupRoomPictures)") {
                guard appState.activeRoomSurface != nil, appState.canSetGroupRoomPictures else { return }
                await appState.refreshPictureGeneration()
            }
    }
}

/// A group chat's picture: the one set for it, else up to three members'
/// pictures packed into one icon, like a group in Messages, else a quiet
/// gray glyph. Drawn in the picked face shape, as a bot's face is.
struct GroupRoomIcon: View {
    let picture: UIImage?
    let members: [GroupMember]
    let size: CGFloat

    /// Where each of `count` member pictures sits, as offsets from the
    /// center and a diameter, all in fractions of the icon's size. Every
    /// circle stays inside the icon.
    nonisolated static func layout(count: Int) -> [(x: CGFloat, y: CGFloat, diameter: CGFloat)] {
        switch count {
        case ..<1: return []
        case 1: return [(0, 0, 1)]
        case 2: return [(-0.17, -0.17, 0.64), (0.17, 0.17, 0.64)]
        default: return [(0, -0.22, 0.54), (-0.22, 0.17, 0.54), (0.22, 0.17, 0.54)]
        }
    }

    var body: some View {
        Group {
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(BotFaceShape())
            } else if members.isEmpty {
                ZStack {
                    BotFaceShape().fill(Color.primary.opacity(0.08))
                    Image(systemName: "person.3")
                        .font(.system(size: size * 0.32))
                        .foregroundStyle(.secondary)
                }
                .frame(width: size, height: size)
            } else {
                let shown = Array(members.prefix(3))
                let spots = Self.layout(count: shown.count)
                ZStack {
                    ForEach(shown.indices, id: \.self) { index in
                        let spot = spots[index]
                        let diameter = size * spot.diameter
                        GroupMemberAvatar(
                            member: shown[index],
                            name: GroupRoomTurns.displayName(of: shown[index]),
                            size: diameter
                        )
                        .overlay {
                            if shown.count > 1 {
                                BotFaceShape().strokeBorder(Color.conduitBackgroundColor, lineWidth: max(1, size * 0.03))
                            }
                        }
                        .offset(x: size * spot.x, y: size * spot.y)
                    }
                }
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Copies a whole message, mirroring a single chat's response Copy button
/// (same icon, haptic, and brief checkmark).
struct GroupMessageCopyButton: View {
    enum Kind { case response, message }

    let text: String
    let label: Kind
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var copiedTitle: String {
        label == .response ? AppLocalization.string("Response copied") : AppLocalization.string("Message copied", table: .rooms)
    }

    private var title: String {
        label == .response ? AppLocalization.string("Copy response") : AppLocalization.string("Copy message", table: .rooms)
    }

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            Haptics.light()
            copied = true
            UIAccessibility.post(notification: .announcement, argument: copiedTitle)
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .scaledFont(.footnote.weight(.semibold))
                // A full-size tap target in the footer's 32 pt.
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .padding(-6)
        }
        .buttonStyle(.plain)
        .foregroundStyle(copied ? Color.conduitAccent : Color.secondary)
        .accessibilityLabel(copied ? copiedTitle : title)
        .onDisappear { resetTask?.cancel() }
    }
}

/// Only view bodies format, so the shared formatter stays on the main actor.
@MainActor
/// A room message's time, said as a chat's are: with its day once it isn't
/// today (issue 3855).
enum GroupBubbleTime {
    static func text(_ value: Double) -> String {
        MessageTimestampFormatter.displayString(for: Date(timeIntervalSince1970: value))
    }
}

// MARK: - Room message actions

/// Attaches a whole room message to the next one, as the "Replying to…"
/// chip in the room composer.
struct GroupMessageQuoteButton: View {
    @EnvironmentObject private var appState: AppState
    let text: String
    let authorName: String
    /// The author's tag: replying also addresses the next message to it.
    var authorHandle: String? = nil
    /// The message's thread: the reply is sent in it.
    var threadID: String? = nil

    var body: some View {
        // A room someone else hosts has a composer only while it takes
        // your posts.
        if appState.activeRoomSurface?.copy == nil || appState.activeRoomCopyTakesPosts {
            button
        }
    }

    func quote(in state: AppState) {
        state.replyInRoomComposer(text: text, authorName: authorName, authorHandle: authorHandle, threadID: threadID)
    }

    private var button: some View {
        Button {
            quote(in: appState)
        } label: {
            Image(systemName: "quote.bubble")
                .scaledFont(.footnote.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .padding(-6)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(!appState.canQuoteIntoRoom())
        .accessibilityLabel(
            authorHandle == nil
                ? AppLocalization.string("Quote this response", table: .rooms)
                : AppLocalization.string("Reply to \(authorName)", table: .rooms)
        )
    }
}

/// A bot's picture in the room: tapping it picks the bot in the composer's
/// "To" row.
struct GroupMemberMentionButton<Label: View>: View {
    @EnvironmentObject private var appState: AppState
    let handle: String
    let name: String
    @ViewBuilder let label: Label

    var body: some View {
        if appState.activeRoomSurface?.copy != nil, !appState.activeRoomCopyTakesPosts {
            // No "To" row in a room someone else hosts that you can't post in.
            label
        } else {
            button
        }
    }

    private var button: some View {
        Button {
            Haptics.selection()
            appState.mentionInRoomComposer(handle: handle)
        } label: {
            label
        }
        .buttonStyle(.plain)
        .disabled(!appState.canQuoteIntoRoom())
        .accessibilityLabel(AppLocalization.string("Mention \(name)", table: .rooms))
    }
}

extension View {
    /// A member's bubble: a wash of the bot's color, else the neutral one.
    func groupMemberBubbleSurface(tint: CustomAccentColor?) -> some View {
        let fill = tint.map { Color(uiColor: $0.readableColor).opacity(0.10) } ?? Color.primary.opacity(0.06)
        let stroke = tint.map { Color(uiColor: $0.readableColor).opacity(0.18) } ?? Color.primary.opacity(0.06)
        return background(fill, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder(stroke, lineWidth: 1)
            }
    }
}

private struct GroupMemberTintsKey: EnvironmentKey {
    static let defaultValue: [String: CustomAccentColor] = [:]
}

extension EnvironmentValues {
    /// The open room's member colors by `identityKey`.
    var groupMemberTints: [String: CustomAccentColor] {
        get { self[GroupMemberTintsKey.self] }
        set { self[GroupMemberTintsKey.self] = newValue }
    }
}

/// Reads a room message aloud, like a chat reply's button. The only part
/// of a member's bubble that observes the read aloud controller.
struct GroupReadAloudButton: View {
    @EnvironmentObject private var appState: AppState
    let eventID: String
    let text: String
    /// The bot's profile, whose own voice reads the message.
    var memberProfile: String? = nil

    var body: some View {
        ReadAloudControl(
            controller: appState.messageReadAloudController,
            messageID: appState.activeRoomSurface.map {
                AppState.roomReadAloudID(roomID: $0.room.roomID, eventID: eventID)
            } ?? "",
            unavailable: appState.readAloudUnavailableReason != nil,
            toggle: { appState.toggleRoomReadAloud(eventID: eventID, text: text, memberProfile: memberProfile) }
        )
    }
}

/// The @mention picker shown above a composer while a trailing `@query`
/// is being typed. Tapping a row completes the tag.
struct MentionSuggestionList: View {
    let candidates: [MentionAutocomplete.Candidate]
    /// The row a hardware keyboard's arrows highlighted.
    var highlighted: Int? = nil
    let onSelected: (MentionAutocomplete.Candidate) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 44

    /// The hairlines between the visible rows (at most five).
    private var dividerAllowance: CGFloat { CGFloat(max(0, min(candidates.count, 5) - 1)) }

    var body: some View {
        ScrollViewReader { reader in
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                    Button {
                        Haptics.selection()
                        onSelected(candidate)
                    } label: {
                        HStack(spacing: 10) {
                            Text(candidate.title)
                                .scaledFont(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(verbatim: "@\(candidate.tag)")
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(index == highlighted ? Color.conduitAccent.opacity(0.14) : Color.clear)
                    .accessibilityAddTraits(index == highlighted ? .isSelected : [])
                    .accessibilityHint(Text(AppLocalization.string("Inserts this mention.", table: .rooms)))
                    if index < candidates.count - 1 {
                        Divider().opacity(0.3)
                    }
                }
            }
        }
        .onChange(of: highlighted) { _, index in
            guard let index, candidates.indices.contains(index) else { return }
            reader.scrollTo(candidates[index].id)
        }
        }
        // Sized to its rows (a bare max height would stretch two rows to
        // the cap), scrolling past five; the row height follows Dynamic Type.
        .frame(height: min(rowHeight * 5, CGFloat(candidates.count) * rowHeight) + dividerAllowance)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}


// MARK: - Create sheet

/// New Group Chat: one name field plus a 2–6 bot picker restricted to the
/// current gateway's roster (cross-gateway rooms are a later parity slice).
/// When the host's plugin makes rooms with people you've linked, they can
/// be picked too: the room then waits for their answers as a draft
/// (RoomDrafts.swift), and one bot of yours is enough.
struct GroupCreateSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var name = ""
    @State private var selected = Set<String>()
    /// The Links of the people picked.
    @State private var selectedPeople = Set<String>()
    /// Bots of your own other Hermes picked (`OwnHermesBot.id`).
    @State private var selectedFar = Set<String>()
    /// The room id is minted ONCE per logical room (per sheet): a retry of
    /// an ambiguous create reuses the SAME id, so the gateway's create
    /// idempotency deduplicates instead of forking a twin room.
    @State private var roomID = GroupCreateAttempt.mintRoomID()
    /// The inputs the CURRENT `roomID` was first sent with. The id is the
    /// gateway's dedup key for exactly those inputs: a retry with an edited
    /// name or roster is a different room, so it gets a fresh id instead of
    /// recovering (or being refused as) the first attempt.
    @State private var attemptedInputs: GroupCreateAttempt.Inputs?
    /// The picks of a draft that was made while its invites were still
    /// going out: Create again would invite everyone twice.
    @State private var sendingDraft: DraftPicks?
    @State private var isCreating = false

    /// `preselected`: bots already picked, as from a bot's Groups menu.
    /// (A room started on Bots Home is named and made from its bar.)
    init(preselected: Set<String> = []) {
        _selected = State(initialValue: preselected)
    }

    private var visibleBots: [BotProfile] {
        appState.orderedBots(appState.botRoster).filter { !$0.isHiddenByMeta }
    }

    /// The picked bots still listed: one hidden or deleted while the sheet
    /// is open can't be unticked, so it never counts.
    private var pickedNames: Set<String> {
        selected.intersection(visibleBots.map(\.name))
    }

    private var pickedBots: [BotProfile] {
        visibleBots.filter { selected.contains($0.name) }
    }

    private var people: [RoomLink] {
        appState.invitableLinkedPeople
    }

    /// Who's picked of the people still linked.
    private var pickedPeople: [RoomLink] {
        people.filter { selectedPeople.contains($0.id) }
    }

    /// Your other Hermes' bots, listed with your own (multi-instance plan).
    private var farBots: [OwnHermesBot] {
        appState.invitableOwnBots
    }

    private var pickedFar: [OwnHermesBot] {
        farBots.filter { selectedFar.contains($0.id) && $0.ready }
    }

    private var pickedFarByLink: [String: Int] {
        Dictionary(grouping: pickedFar, by: \.linkID).mapValues(\.count)
    }

    /// Any pick that makes the room a draft over Links.
    private var makesDraft: Bool { !pickedPeople.isEmpty || !pickedFar.isEmpty }

    private struct DraftPicks: Equatable {
        let name: String
        let bots: [String]
        let links: [String]
        let far: [String]
    }

    private var draftPicks: DraftPicks {
        DraftPicks(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            bots: pickedBots.map(\.name).sorted(),
            links: pickedPeople.map(\.id).sorted(),
            far: pickedFar.map(\.id).sorted()
        )
    }

    private var canCreate: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && GroupCreateLimits.canCreate(bots: pickedBots.count, far: pickedFarByLink, people: pickedPeople.count)
            && !isCreating
            && (!makesDraft || draftPicks != sendingDraft)
    }

    /// Settings > Multiplayer, pushed in the sheet: Link with someone, room
    /// setup and your picture. Back returns here, which reads the people
    /// again.
    private func linkSomeoneLink(_ title: String) -> some View {
        NavigationLink {
            PeopleSettingsPage()
        } label: {
            Label(title, systemImage: "link.badge.plus")
        }
        .buttonStyle(.settingsPrimary)
        .accessibilityIdentifier("newGroup.linkSomeone")
    }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let error = appState.errorMessage, !error.isEmpty {
                    // Create failures (handle collision, RPC refusal) must
                    // surface INSIDE the sheet — the room surface's notice
                    // is behind the dismissal.
                    Text(error)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
                ConduitSettingsSection(title: AppLocalization.string("Name"), symbol: "textformat", tint: .conduitAccent) {
                    TextField(AppLocalization.string("Group name"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                }
                ConduitSettingsSection(
                    title: pickedPeople.isEmpty ? AppLocalization.string("Members (2–6)", table: .rooms) : AppLocalization.string("Your bots", table: .rooms),
                    symbol: "person.3", tint: .blue
                ) {
                    ForEach(visibleBots) { bot in
                        memberToggleRow(bot)
                    }
                    ForEach(farBots) { bot in
                        farToggleRow(bot)
                    }
                    if !farBots.isEmpty {
                        Text(GroupCreateLimits.farText)
                            .settingsCaption()
                    }
                    Text(AppLocalization.string(
                        "Group chats run on this gateway. The gateway drives each member's turn — closing Conduit never stops a room.", table: .rooms
                    ))
                    .settingsCaption()
                }
                if !people.isEmpty {
                    ConduitSettingsSection(title: AppLocalization.string("Multiplayer"), symbol: "person.2", tint: .green) {
                        ForEach(people) { person in
                            personToggleRow(person)
                        }
                        Text(AppLocalization.string(
                            "Each person gets an invite on their Hermes. The room starts once they've all answered, or when you start it.", table: .rooms
                        ))
                        .settingsCaption()
                        Text(AppLocalization.string("A room holds up to 6 agents: your bots, and at least one for each person.", table: .rooms))
                            .settingsCaption()
                        // Linking is set up here too, where rooms with people
                        // are made (Eric, 2026-11-08), not only in Settings.
                        linkSomeoneLink(AppLocalization.string("Link with someone else", table: .rooms))
                    }
                } else if appState.linkedRoomStartsUnavailable {
                    ConduitSettingsSection(title: AppLocalization.string("Multiplayer"), symbol: "person.2", tint: .green) {
                        Text(AppLocalization.string(
                            "Your Hermes can't host rooms with people you've linked yet. Update Hermes to invite them.", table: .rooms
                        ))
                        .settingsCaption()
                    }
                } else if appState.canLinkRooms, !appState.canInviteLinkedPeople {
                    // Links, but a plugin too old to start rooms with them.
                    ConduitSettingsSection(title: AppLocalization.string("Multiplayer"), symbol: "person.2", tint: .green) {
                        Text(AppLocalization.string(
                            "Your Hermes can't host rooms with people you've linked yet. Update Hermes to invite them.", table: .rooms
                        ))
                        .settingsCaption()
                    }
                } else if appState.canLinkRooms, appState.linkedRoomDraftsRead {
                    // Nobody linked yet: where to start, so rooms with other
                    // people are found from here too. Not before the drafts
                    // are read, which say whether rooms with people can start.
                    ConduitSettingsSection(title: AppLocalization.string("Multiplayer"), symbol: "person.2", tint: .green) {
                        linkSomeoneLink(AppLocalization.string("Link with someone", table: .rooms))
                        Text(AppLocalization.string("Link with someone to make rooms with their agents.", table: .rooms))
                            .settingsCaption()
                    }
                }
            }
            .navigationTitle(AppLocalization.string("New Group Chat"))
            .navigationBarTitleDisplayMode(.inline)
            .task { await appState.refreshLinkedRoomDrafts() }
            // A far bot that's gone or no longer ready is no longer picked,
            // so it doesn't come back picked when it's ready again.
            .onChange(of: farBots) { _, bots in
                selectedFar.formIntersection(bots.filter(\.ready).map(\.id))
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Create")) {
                        // Double-tap protection: two taps mint two ids and
                        // the gateway would host two real rooms.
                        guard !isCreating else { return }
                        isCreating = true
                        let bots = pickedBots
                        let roomName = name
                        let links = pickedPeople.map(\.id)
                        let far = pickedFar
                        guard links.isEmpty, far.isEmpty else {
                            let picks = draftPicks
                            Task { @MainActor in
                                let outcome = await appState.createLinkedRoomDraft(
                                    name: roomName, bots: bots, links: links, farBots: far)
                                isCreating = false
                                switch outcome {
                                case .made:
                                    dismiss()
                                case .sending:
                                    sendingDraft = picks
                                case .refused:
                                    break
                                }
                            }
                            return
                        }
                        let inputs = GroupCreateAttempt.Inputs(
                            name: roomName.trimmingCharacters(in: .whitespacesAndNewlines),
                            members: pickedNames
                        )
                        roomID = GroupCreateAttempt.roomID(
                            for: inputs, current: roomID, attempted: attemptedInputs
                        )
                        attemptedInputs = inputs
                        let pendingRoomID = roomID
                        Task { @MainActor in
                            let created = await appState.createGroupRoom(
                                name: roomName, bots: bots, roomID: pendingRoomID
                            )
                            isCreating = false
                            if created {
                                dismiss()
                            }
                        }
                    }
                    .disabled(!canCreate)
                }
            }
        }
    }

    private func memberToggleRow(_ bot: BotProfile) -> some View {
        let isSelected = selected.contains(bot.name)
        let canPick = isSelected
            || GroupCreateLimits.canPickBot(bots: pickedBots.count + pickedFar.count, people: pickedPeople.count)
        return Button {
            toggle(bot.name)
        } label: {
            HStack(spacing: 12) {
                BotMonogramView(bot: bot)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bot.displayLabel)
                        .scaledFont(.body)
                        .foregroundStyle(.primary)
                    Text(bot.name)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                selectionGlyph(isSelected: isSelected)
            }
            .opacity(canPick ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canPick)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A bot of your own other Hermes: picked like your own, and named by
    /// the Hermes it lives on. One not set up for rooms there can't be picked.
    private func farToggleRow(_ bot: OwnHermesBot) -> some View {
        let isSelected = selectedFar.contains(bot.id) && bot.ready
        // Within 6 and within its Hermes' share of the places.
        let canPick = bot.ready && (isSelected
            || GroupCreateLimits.canPickFar(bots: pickedBots.count, far: pickedFarByLink, link: bot.linkID,
                                            people: pickedPeople.count))
        return Button {
            Haptics.light()
            if selectedFar.contains(bot.id) {
                selectedFar.remove(bot.id)
            } else {
                selectedFar.insert(bot.id)
            }
        } label: {
            HStack(spacing: 12) {
                RoomPersonGlyph()
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: bot.displayName)
                        .scaledFont(.body)
                        .foregroundStyle(.primary)
                    Text(bot.ready
                         ? AppLocalization.string("On \(bot.linkName)", table: .rooms)
                         : AppLocalization.string("On \(bot.linkName) · turn on rooms for it there first", table: .rooms))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                selectionGlyph(isSelected: isSelected)
            }
            .opacity(canPick ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canPick)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func personToggleRow(_ person: RoomLink) -> some View {
        let isSelected = selectedPeople.contains(person.id)
        let canPick = isSelected
            // Far bots join by themselves only when nobody else is invited.
            || (pickedFar.isEmpty
                && GroupCreateLimits.canPickPerson(bots: pickedBots.count, people: pickedPeople.count))
        return Button {
            Haptics.light()
            if isSelected {
                selectedPeople.remove(person.id)
            } else {
                selectedPeople.insert(person.id)
            }
        } label: {
            HStack(spacing: 12) {
                RoomPersonGlyph()
                Text(person.name)
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                selectionGlyph(isSelected: isSelected)
            }
            .opacity(canPick ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canPick)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectionGlyph(isSelected: Bool) -> some View {
        Group {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.conduitAccent)
            } else {
                Image(systemName: "circle")
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    private func toggle(_ botName: String) {
        Haptics.light()
        if selected.contains(botName) {
            selected.remove(botName)
        } else {
            selected.insert(botName)
        }
    }
}

// MARK: - Room settings

/// The open room's settings (`groups.context`): its purpose and shared notes,
/// which every member reads with each message, and who answers a message
/// that names nobody, where the host routes (Hermes 0.23).
/// Who answers > Pick who answers automatically: the model that picks, the
/// default profile's Group router helper, which Hermes uses for every
/// auto-routed room on this Hermes whichever bot is open (issue 2909). It
/// opens that helper's page, read and saved in the default profile. Shown
/// once Hermes lists the slot (the plugin adds it from 0.187.0).
struct GroupRouterModelRow: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var slot: HelperModelSlot?
    /// Names the newest read: an older one that answers later is dropped.
    @State private var reads = 0

    static let profile = HelperModelSlot.defaultProfile

    var body: some View {
        // Held, so the read runs while nothing shows: it's what shows the
        // row, and the saved notice can bring it back (a Group that shows
        // nothing runs no onAppear or onReceive).
        ModifierHost {
            // Another dashboard's room open in place: its router is that
            // Hermes', read and saved through its kept connection.
            if let slot {
                // The section's own spacing between the row and its caption.
                VStack(alignment: .leading, spacing: 14) {
                    NavigationLink {
                        HelperModelPage(slot: slot, settings: appState.roomHelperModelSettings(task: slot.id, inProfile: Self.profile))
                    } label: {
                        ModelChooserLinkRow(title: AppLocalization.string("Model"), value: slot.value)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("room.settings.routerModel")
                    Text(AppLocalization.string(
                        "This is \(appState.readingRoomRuntime { appState.profileDisplayName(Self.profile) })’s Group router helper. It picks who answers in every group chat on this Hermes set to pick automatically.", table: .rooms
                    ))
                    .settingsCaption()
                }
            }
        }
        .task { await read() }
        .onReceive(NotificationCenter.default.publisher(for: HelperModelSlot.saved)) { _ in
            Task { await read() }
        }
    }

    /// Kept first, then Hermes; a read that fails keeps what was shown.
    private func read() async {
        reads += 1
        let read = reads
        if let kept = Self.router(in: appState.readingRoomRuntime { appState.keptHelperModels(inProfile: Self.profile) }) {
            slot = kept
        }
        let answer = await appState.onRoomRuntime { try? await appState.loadHelperModels(inProfile: Self.profile) }
        guard let loaded = answer, read == reads else { return }
        slot = Self.router(in: loaded)
    }

    static func router(in slots: [HelperModelSlot]?) -> HelperModelSlot? {
        slots?.first { $0.id == HelperModelSlot.groupRouter }
    }
}

struct GroupRoomSettingsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var draft = GroupRoomContext()
    /// The settings the draft was read from. Save compares against these,
    /// so another client's change while the sheet is open enables nothing.
    @State private var original = GroupRoomContext()
    @State private var loaded = false
    /// Whether only the lead's replies push, as picked here and as the
    /// room had it; nil until the plugin answers, or where it can't.
    @State private var leadPushes: Bool?
    @State private var originalLeadPushes: Bool?
    /// The save's retry key, kept while the settings sent with it are: a
    /// retry after an unclear failure returns the first save, and edited
    /// settings are another save with a key of their own.
    @State private var attempt: (eventID: String, context: GroupRoomContext)?
    @State private var isSaving = false
    @State private var failure: String?
    /// The room the draft was read from, and its dashboard: another one's
    /// room can carry the same id.
    @State private var roomID: String?
    @State private var dashboardID: UUID?
    /// A change to the room's members on its way (issue 4704): one at a
    /// time, applied as it's picked, apart from Save.
    @State private var changingMembers = false
    @State private var membersFailure: String?
    @State private var memberToRemove: GroupMember?
    /// The member change's retry key, kept while it is the same change.
    @State private var memberChange: (key: String, eventID: String)?

    private var members: [GroupMember] {
        GroupRoomTurns.members(appState.activeRoomSurface?.room.members ?? [],
                               namedBy: appState.readingRoomRuntime { appState.shownBotRoster })
    }

    /// The modes to offer: the host's known ones, or just Everyone when the
    /// room runs on a mode newer than this app and the host lists no other,
    /// so that mode can still be replaced.
    private var modes: [GroupRouting] {
        let known = appState.activeRoomRoutingModes
        return known.isEmpty && !original.newerRouting.isEmpty ? [.everyone] : known
    }

    private var purposeTooLong: Bool { draft.purpose.count > GroupRoomContext.maxPurposeCharacters }
    private var notesTooLong: Bool {
        draft.notes.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > GroupRoomContext.maxNotesBytes
    }

    private var canSave: Bool {
        loaded && !isSaving && !changingMembers && !purposeTooLong && !notesTooLong
            && (draft.routing != .lead || GroupRoomTurns.member(withID: draft.leadMemberID, in: members) != nil)
            && (normalized(draft) != original || leadPushesChanged)
    }

    /// Offered while one of this Hermes' own bots leads: a lead on another
    /// Hermes sends no notifications here, so the plugin keeps every
    /// member's.
    private var offersLeadPushes: Bool {
        leadPushes != nil && draft.routing == .lead
            && GroupRoomTurns.member(withID: draft.leadMemberID, in: members)?.isPeer == false
    }

    private var canReadLeadPushes: Bool {
        appState.readingRoomRuntime { appState.isConnected && appState.notifierPlugin.reports(RoomLeadPushes.capability) }
    }

    private var leadPushesChanged: Bool { offersLeadPushes && leadPushes != originalLeadPushes }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let failure {
                    // Inside the sheet: the room's notice is behind it.
                    Text(failure)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
                if appState.activeRoomEditsMembers {
                    membersSection
                }
                ConduitSettingsSection(title: AppLocalization.string("Purpose", table: .rooms), symbol: "scope", tint: .conduitAccent) {
                    TextField(AppLocalization.string("What this room is for, in one line", table: .rooms), text: $draft.purpose)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                    if purposeTooLong {
                        Text(AppLocalization.string("Keep the purpose under 500 characters.", table: .rooms))
                            .scaledFont(.caption)
                            .foregroundStyle(.red)
                    }
                }
                ConduitSettingsSection(title: AppLocalization.string("Shared notes", table: .rooms), symbol: "note.text", tint: .orange) {
                    TextField(
                        AppLocalization.string("Facts every member should keep in mind", table: .rooms),
                        text: $draft.notes,
                        axis: .vertical
                    )
                    .lineLimit(3...10)
                    .textFieldStyle(.roundedBorder)
                    if notesTooLong {
                        Text(AppLocalization.string("Shared notes are too long. Keep them under 4 KB.", table: .rooms))
                            .scaledFont(.caption)
                            .foregroundStyle(.red)
                    }
                    Text(AppLocalization.string(
                        "Every member reads the purpose and notes with each message. A change applies from the next message.", table: .rooms
                    ))
                    .settingsCaption()
                }
                if !modes.isEmpty {
                    ConduitSettingsSection(
                        title: AppLocalization.string("Who answers", table: .rooms),
                        symbol: "arrow.triangle.branch",
                        tint: .purple
                    ) {
                        if !original.newerRouting.isEmpty {
                            newerModeRow
                        }
                        ForEach(modes, id: \.self) { mode in
                            modeRow(mode)
                        }
                        Text(modeCaption)
                            .settingsCaption()
                        if draft.routing == .auto && draft.newerRouting.isEmpty {
                            GroupRouterModelRow()
                                // Its router is its room's dashboard's: the
                                // same room id on another dashboard starts
                                // the row over (issue 3252).
                                .id(appState.activeRoomSurface?.dashboardID)
                        }
                    }
                    if draft.routing == .lead {
                        ConduitSettingsSection(title: AppLocalization.string("Lead", table: .rooms), symbol: "crown", tint: .yellow) {
                            ForEach(members, id: \.identityKey) { member in
                                leadRow(member)
                            }
                        }
                        if offersLeadPushes {
                            SettingsCard {
                                Toggle(AppLocalization.string("Notify me only of the lead's replies", table: .rooms), isOn: Binding(
                                    get: { leadPushes ?? false },
                                    set: { leadPushes = $0 }
                                ))
                                .tint(.conduitAccent)
                                .accessibilityIdentifier("room.settings.leadPushes")
                                Text(AppLocalization.string(
                                    "The other members' replies stay in the room. Their approvals, questions and failed turns still notify you.", table: .rooms
                                ))
                                .settingsCaption()
                            }
                        }
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Group Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                        .disabled(isSaving || changingMembers)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(AppLocalization.string("Save")) { save() }
                            .disabled(!canSave)
                    }
                }
            }
        }
        // A save or a member change in flight finishes in the sheet, so
        // its failure is seen and a retry keeps its event id.
        .interactiveDismissDisabled(isSaving || changingMembers)
        .onAppear {
            guard !loaded, let context = appState.activeRoomContext else { return }
            draft = context
            original = context
            roomID = appState.activeRoomSurface?.room.roomID
            dashboardID = appState.activeRoomSurface?.dashboardID
            loaded = true
        }
        // Again once the plugin says it has the setting: its report can land
        // after the sheet opens.
        .task(id: canReadLeadPushes) {
            guard canReadLeadPushes, leadPushes == nil,
                  let roomID = appState.activeRoomSurface?.room.roomID,
                  let kept = await appState.readRoomLeadPushes(roomID: roomID) else { return }
            leadPushes = kept
            originalLeadPushes = kept
        }
        // The room closed, or another opened, under the sheet.
        .onChange(of: appState.activeRoomSurface?.room.roomID) { _, current in
            if current != roomID { dismiss() }
        }
        .onChange(of: appState.activeRoomSurface?.dashboardID) { _, current in
            if current != dashboardID { dismiss() }
        }
    }

    /// The room's members, each with Remove where it can go, and Add Bot
    /// with this Hermes' bots that aren't in it (issue 4704).
    private var membersSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Members", table: .rooms), symbol: "person.2", tint: .teal) {
            ForEach(members, id: \.identityKey) { member in
                memberRow(member)
            }
            let toAdd = appState.activeRoomBotsToAdd
            if !toAdd.isEmpty {
                Menu {
                    ForEach(toAdd, id: \.name) { bot in
                        Button(bot.displayLabel) { changeMembers(adding: bot) }
                    }
                } label: {
                    Label(AppLocalization.string("Add Bot", table: .rooms), systemImage: "person.badge.plus")
                        .frame(minHeight: 44)
                }
                .disabled(changingMembers || isSaving)
            }
            if changingMembers {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            if let membersFailure {
                Text(membersFailure)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
            }
            Text(AppLocalization.string(
                "A bot that joins reads the purpose, notes and recent messages on its first turn. The room shows who joined or left.",
                table: .rooms
            ))
            .settingsCaption()
        }
        .confirmationDialog(
            memberToRemove.map {
                AppLocalization.string("Remove \(GroupRoomTurns.displayName(of: $0)) from this group chat?", table: .rooms)
            } ?? "",
            isPresented: Binding(get: { memberToRemove != nil }, set: { if !$0 { memberToRemove = nil } }),
            titleVisibility: .visible
        ) {
            if let member = memberToRemove {
                Button(AppLocalization.string("Remove"), role: .destructive) {
                    changeMembers(removing: member)
                }
            }
        } message: {
            Text(AppLocalization.string("It stops taking turns here. What it said stays in the room.", table: .rooms))
        }
    }

    private func memberRow(_ member: GroupMember) -> some View {
        let name = GroupRoomTurns.displayName(of: member)
        return HStack(spacing: 12) {
            GroupMemberAvatar(member: member, name: name, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                if let handle = member.handle, !handle.isEmpty {
                    Text(verbatim: "@\(handle)")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if appState.activeRoomCanRemove(member) {
                Button {
                    Haptics.light()
                    memberToRemove = member
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.red)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(changingMembers || isSaving)
                .accessibilityLabel(AppLocalization.string("Remove \(name)"))
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func changeMembers(adding bot: BotProfile? = nil, removing member: GroupMember? = nil) {
        guard !changingMembers, !isSaving, let roomID = appState.activeRoomSurface?.room.roomID else { return }
        let key = "\(roomID)|+\(bot?.name ?? "")|-\(member?.identityKey ?? "")"
        let eventID = memberChange?.key == key ? memberChange!.eventID : "members-\(UUID().uuidString.lowercased())"
        memberChange = (key, eventID)
        changingMembers = true
        membersFailure = nil
        Task {
            let error = await appState.changeActiveRoomMembers(adding: bot, removing: member, eventID: eventID, roomID: roomID)
            changingMembers = false
            membersFailure = error
            if error == nil {
                Haptics.success()
                memberChange = nil
            }
        }
    }

    private var modeCaption: String {
        if !draft.newerRouting.isEmpty {
            return AppLocalization.string(
                "This room answers in a way set in a newer app. It stays that way unless you pick another.", table: .rooms
            )
        }
        switch draft.routing {
        case .everyone:
            return AppLocalization.string("Every member gets a turn on a message that names nobody.", table: .rooms)
        case .lead:
            return AppLocalization.string(
                "The lead picks who takes a message that names nobody. @mentions and @everyone still go straight to those members.", table: .rooms
            )
        case .auto:
            return AppLocalization.string(
                "A quick model call picks who a message is for. @mentions still go straight to the members you name.", table: .rooms
            )
        }
    }

    private func modeTitle(_ mode: GroupRouting) -> String {
        switch mode {
        case .everyone: return AppLocalization.string("Everyone answers", table: .rooms)
        case .lead: return AppLocalization.string("A lead picks who answers", table: .rooms)
        case .auto: return AppLocalization.string("Pick who answers automatically", table: .rooms)
        }
    }

    /// The room's own mode, where it is one this app predates: kept until
    /// another is picked, and pickable again until the save.
    private var newerModeRow: some View {
        let isSelected = !draft.newerRouting.isEmpty
        return Button {
            Haptics.light()
            draft.routing = .everyone
            draft.leadMemberID = ""
            draft.newerRouting = original.newerRouting
        } label: {
            HStack(spacing: 12) {
                Text(AppLocalization.string("As set elsewhere (\(original.newerRouting))", table: .rooms))
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                selectionGlyph(isSelected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func modeRow(_ mode: GroupRouting) -> some View {
        let isSelected = draft.newerRouting.isEmpty && draft.routing == mode
        return Button {
            Haptics.light()
            draft.newerRouting = ""
            draft.routing = mode
            if mode == .lead, GroupRoomTurns.member(withID: draft.leadMemberID, in: members) == nil {
                // The first member until one is picked, as Desktop starts it.
                draft.leadMemberID = members.first?.memberID ?? ""
            }
        } label: {
            HStack(spacing: 12) {
                Text(modeTitle(mode))
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                selectionGlyph(isSelected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func leadRow(_ member: GroupMember) -> some View {
        let name = GroupRoomTurns.displayName(of: member)
        let isSelected = (member.memberID ?? "").caseInsensitiveCompare(draft.leadMemberID) == .orderedSame
        return Button {
            Haptics.light()
            draft.leadMemberID = member.memberID ?? ""
        } label: {
            HStack(spacing: 12) {
                GroupMemberAvatar(member: member, name: name, size: 32)
                Text(name)
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                selectionGlyph(isSelected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectionGlyph(_ isSelected: Bool) -> some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.conduitAccent : Color.secondary)
            .accessibilityHidden(true)
    }

    /// The settings as the host keeps them: the purpose on one line, the
    /// notes trimmed, no lead unless the room has one.
    private func normalized(_ context: GroupRoomContext) -> GroupRoomContext {
        var normalized = GroupRoomContext(
            purpose: context.purpose.split(whereSeparator: \.isWhitespace).joined(separator: " "),
            notes: context.notes.trimmingCharacters(in: .whitespacesAndNewlines),
            routing: context.routing,
            leadMemberID: context.leadMemberID
        )
        normalized.newerRouting = context.newerRouting
        return normalized
    }

    private func save() {
        guard canSave, let roomID else { return }
        let context = normalized(draft)
        let eventID: String
        if let attempt, attempt.context == context {
            eventID = attempt.eventID
        } else {
            eventID = "context-\(UUID().uuidString.lowercased())"
        }
        if context != original { attempt = (eventID, context) }
        let pushes = leadPushesChanged ? leadPushes : nil
        isSaving = true
        failure = nil
        Task {
            var error: String?
            if context != original {
                error = await appState.saveActiveRoomSettings(
                    context, eventID: eventID, roomID: roomID, original: original
                )
                // Saved, whatever the pushes' save says next: a change
                // taken back before trying again is a save of its own.
                if error == nil { original = context }
            }
            if error == nil, let pushes {
                error = await appState.saveRoomLeadPushes(pushes, roomID: roomID, dashboardID: dashboardID)
            }
            isSaving = false
            if let error {
                failure = AppLocalization.string("Could not save this group chat's settings: \(error)", table: .rooms)
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Desktop-synced group chats

/// A roster row for a group chat Hermes Desktop created. Same card as a
/// hosted room, with the latest mirrored message as its preview.
struct DesktopGroupRosterRow: View {
    let group: DesktopGroupChat
    /// Remove Group Chat in its long-press menu; nil while offline.
    var onRemove: (() -> Void)? = nil
    let onOpen: () -> Void

    var body: some View {
        Button {
            Haptics.light()
            onOpen()
        } label: {
            RosterIconRow(title: group.name, subtitle: subtitleText, trailingSymbol: "desktopcomputer") { size in
                GroupRoomIcon(
                    picture: GroupRoomPictureImages.image(from: group.imageData),
                    members: group.groupMembers,
                    size: size
                )
            }
        }
        .buttonStyle(.plain)
        .rosterListRow()
        .conduitContextMenu(for: onRemove) { onRemove in
            Button(role: .destructive, action: onRemove) {
                Label(AppLocalization.string("Remove Group Chat"), systemImage: "trash")
            }
        }
        .accessibilityLabel(Text(group.name))
        .accessibilityValue(Text(subtitleText))
        .accessibilityHint(Text(AppLocalization.string("Shows this Hermes Desktop group chat.")))
    }

    private var subtitleText: String {
        if let last = group.messages.last {
            let text = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return AppLocalization.string("\(group.members.count) members")
    }
}

/// Read-only transcript of a Desktop group chat: the latest messages Desktop
/// mirrored to the gateway. Desktop runs the rounds for these rooms, so
/// there is no composer here — sending would need Desktop's orchestrator.
struct DesktopGroupChatView: View {
    let group: DesktopGroupChat
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false
    @State private var removing = false
    @State private var removalFailure: String?

    /// What Remove asks under its title, here and in the Bots list.
    static var removalWarning: String {
        AppLocalization.string(
            "It goes from Conduit and from Hermes Desktop, for everyone using this Hermes. This cannot be undone."
        )
    }
    @ObservedObject private var appLanguage = AppLanguageStore.shared

    /// Mention styling reuses the hosted-room classifier: the projection's
    /// members carry a display name and, on current Desktop builds, the
    /// room handle.
    private var mentionMembers: [GroupMember] { group.groupMembers }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        Text(AppLocalization.string(
                            "Created in Hermes Desktop. Desktop runs this group's conversation, so reply from there; this shows the latest synced messages.", table: .rooms
                        ))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 4)
                        if group.omitted > 0 {
                            Text(AppLocalization.string("Earlier messages are only in Hermes Desktop.", table: .rooms))
                                .scaledFont(.caption2)
                                .foregroundStyle(.conduitTertiary)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(group.messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }
                        if group.messages.isEmpty {
                            Text(AppLocalization.string("No messages yet.", table: .rooms))
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.top, 32)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .onAppear {
                    if let last = group.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    GroupRoomTitle(
                        name: group.name,
                        subtitle: AppLocalization.string("\(group.members.count) members"),
                        members: mentionMembers,
                        picture: GroupRoomPictureImages.image(from: group.imageData)
                    )
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                        .disabled(removing)
                }
                // Conduit can't reply here, so this is how it stops showing.
                if appState.isConnected {
                    ToolbarItem(placement: .primaryAction) {
                        Button(AppLocalization.string("Remove"), role: .destructive) { confirmingRemoval = true }
                            .tint(.red)
                            .disabled(removing)
                    }
                }
            }
            // Open until a Remove answers, so a failure shows here.
            .interactiveDismissDisabled(removing)
            .confirmationDialog(
                AppLocalization.string("Remove this group chat?"),
                isPresented: $confirmingRemoval,
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Remove"), role: .destructive) { remove() }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            } message: {
                Text(Self.removalWarning)
            }
            .alert(
                removalFailure ?? "",
                isPresented: Binding(get: { removalFailure != nil }, set: { if !$0 { removalFailure = nil } })
            ) {
                Button(AppLocalization.string("OK"), role: .cancel) {}
            }
        }
    }

    private func remove() {
        removing = true
        let dashboard = appState.activeDashboardID
        Task {
            let failure = await appState.removeDesktopGroupChat(group)
            removing = false
            // Switched meanwhile: the sheet was dismissed with this Hermes.
            guard appState.activeDashboardID == dashboard else { return }
            if let failure {
                Haptics.warning()
                removalFailure = failure
            } else {
                Haptics.success()
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: DesktopGroupChat.Message) -> some View {
        let speaker = message.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: message.isMember ? .leading : .trailing, spacing: 2) {
            if message.isMember {
                GroupMemberBubble(
                    member: nil,
                    name: speaker.isEmpty ? AppLocalization.string("Member", table: .rooms) : speaker,
                    text: message.text,
                    members: mentionMembers,
                    timestamp: message.timestamp
                )
            } else {
                GroupUserBubble(text: message.text, members: mentionMembers, timestamp: message.timestamp) {
                    EmptyView()
                }
            }
            if message.truncated {
                Text(AppLocalization.string("Shortened — the full message is in Hermes Desktop.", table: .rooms))
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, message.isMember ? 4 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isMember ? .leading : .trailing)
    }
}

private struct RoomFilePicturesKey: EnvironmentKey {
    static let defaultValue: GatewayMediaDataURLResolver? = nil
}

private struct RoomFileReadsKey: EnvironmentKey {
    static let defaultValue: GatewayMediaDataURLResolver? = nil
}

extension EnvironmentValues {
    /// Where a room's messages read the other files sent into it; nil
    /// shows them by name (AppState.roomFileReadsResolver).
    var roomFileReads: GatewayMediaDataURLResolver? {
        get { self[RoomFileReadsKey.self] }
        set { self[RoomFileReadsKey.self] = newValue }
    }

    /// Where a room's messages read the pictures sent into it; nil draws
    /// them by name (AppState.roomFilePicturesResolver).
    var roomFilePictures: GatewayMediaDataURLResolver? {
        get { self[RoomFilePicturesKey.self] }
        set { self[RoomFilePicturesKey.self] = newValue }
    }
}
