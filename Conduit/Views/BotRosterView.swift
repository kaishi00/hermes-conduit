import SwiftUI
import TipKit

/// The Bots roster. Every row is a Hermes profile; selecting one resolves
/// (or, only when genuinely missing, creates) the profile's ONE canonical
/// hidden "Bot Chat" and opens it through the ordinary chat stack. Bots are
/// created, edited (look, picture, description, personality), pinned and
/// deleted here, through the same gateway records Hermes Desktop uses.
struct BotRosterView: View {
    /// AppState read through the tab's updates (`V2ShownUpdates`), which
    /// hold its changes back while another tab is up: a hidden Bots Home
    /// redrew on every publish of a turn (issue 1722). The sidebar's host
    /// shows it always (`BotRosterHost`).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    /// Language changes must re-render localized strings immediately while
    /// the Bots tab stays selected (same contract as SessionList/CronList).
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @ObservedObject private var pinnedBotStore = PinnedBotStore.shared
    @State private var presentedDesktopGroup: DesktopGroupChat?
    /// The group support probe a show started, waiting for the list to settle.
    @State private var groupProbe = BotsGroupProbe()
    @State private var editorMode: BotEditorSheet.Mode?
    /// The bot Delete Bot was tapped on, and the other combined dashboard it lives on (nil: this one).
    @State private var pendingDelete: PendingBotDelete?
    /// Outcome of the last management action that needs explaining (a
    /// failed delete, a save whose picture did not land).
    @State private var managementNotice: String?
    /// Hidden bots, shown dimmed under the list when opened (Desktop's
    /// "Hidden" disclosure; this session only).
    @State private var showsHiddenBots = false
    /// New Group Chat from a bot's Groups menu starts with that bot picked.
    @State private var groupSheetBot: BotProfile?
    /// Share with a guest from a bot's menu: the bot, its host's bots and that host's guests client, so one opened
    /// from another combined dashboard's bot shares there.
    @State private var guestShareTarget: GuestShareTarget?
    @AppStorage(RoomLinkName.storageKey) private var roomName = ""
    /// A room with people you've linked that hasn't started, shown with who's
    /// invited and how they answered.
    @State private var presentedDraft: RoomDraft?
    /// An invite to a room someone you've linked hosts, with its join card.
    @State private var presentedInvite: RoomInvite?
    /// An approval one of your agents waits for in a room someone else
    /// hosts, with its card.
    @State private var presentedApproval: RoomApproval?
    /// The bot whose Bot Overview shows (Info in its menu on Bots Home, or its status pill).
    @State private var overviewBot: BotProfile?
    /// The combined dashboard the overview's bot is on, when it's another
    /// one's shown in place; nil for this dashboard's bot.
    @State private var overviewDashboardID: UUID?
    /// Edit Bot tapped in the overview: the editor opens once it's gone,
    /// since a sheet can't open over it from here. Another combined
    /// dashboard's bot also switches there first.
    @State private var editAfterOverview: PendingBotEdit?
    /// Repair Connection opened from Bots Home's top.
    @State private var repairContext: ConnectionRepairContext?
    /// A room being started on Bots Home, its bots in the order they came
    /// (empty: none), and the name typed for it. Nothing reaches the host
    /// until Create.
    @State private var newRoom = BotRoomBuild()
    /// Create was tapped and Hermes hasn't answered yet.
    @State private var creatingNewRoom = false
    /// Why Hermes didn't make the room, under its name in the bar.
    @State private var newRoomError: String?
    @FocusState private var newRoomNameFocused: Bool
    /// Faces flying from their portraits into the room being started.
    @State private var roomFlights: [BotRoomFlight] = []
    /// The rooms there were as Create was tapped: one Hermes lists after it
    /// is the room just made, kept out of the grid until it takes the new
    /// room's place, so it slides there from it.
    @State private var roomsBeforeCreate: Set<String>?
    /// The room just made, which takes the new room's place.
    @State private var landingRoomID: String?
    @Namespace private var roomTiles
    @State private var showingReorder = false
    /// Reorder Group Chats, from a room's menu on Bots Home.
    @State private var showingRoomReorder = false
    /// A room whose tile's Delete Group Chat waits for its confirmation.
    @State private var pendingDisbandRoom: GroupRoom?
    /// Another combined dashboard's room, disbanded on its own runtime.
    @State private var pendingDisbandFarRoom: CombinedRoomTile?
    /// A Hermes Desktop group chat whose Remove waits on its confirmation.
    @State private var pendingDesktopRemoval: DesktopGroupChat?
    /// A picture asked for from a room's tile, and the room it's for.
    @State private var roomPictureRequest: GroupRoomPictureRequest?
    @State private var pictureRoom: GroupRoom?
    /// New Category… or Rename… waiting on its name, and the name typed.
    @State private var categoryPrompt: BotCategoryPrompt?
    @State private var categoryName = ""
    /// A category whose Delete waits for its confirmation.
    @State private var pendingCategoryDelete: String?
    /// Manage Categories sheet, reached from a bot's or room's Category › menu (issue 3939).
    @State private var showingCategoryManager = false
    /// Folded category headings, by key, one per line (this device only).
    /// Read through `updates`, as the layout below, which lists both keys
    /// (`BotRosterHost.defaultsKeys`): an `@AppStorage` view redraws on
    /// every write to the defaults, whatever its key.
    private var foldedCategories: String {
        get { updates.defaults.string(forKey: BotCategories.foldedKey) ?? "" }
        nonmutating set { updates.set(newValue, forKey: BotCategories.foldedKey) }
    }
    /// Bots Home's grid or list (issue 3845), set by the title bar's switch.
    private var layoutRaw: String {
        updates.defaults.string(forKey: BotsHomeLayoutChoice.storageKey) ?? BotsHomeLayoutChoice.grid.rawValue
    }
    /// Bots Home's one tip on its gestures (BotsHomeGesturesTip).
    private let gesturesTip = BotsHomeGesturesTip()
    @Environment(\.v2Shell) private var shell
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// V2's Bots tab: its title bar's "+" asks for a new bot here, and the
    /// in-list create card steps aside.
    private let createRequest: Binding<Bool>?
    /// Bots Home's search, typed in its title bar (V2BotsView): while it
    /// narrows, the bots that match show in one grid in place of the
    /// headings and layouts (BotSearch).
    private let botQuery: String
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.dynamicTypeSize) private var typeSize

    init(createRequest: Binding<Bool>? = nil, botQuery: String = "") {
        self.createRequest = createRequest
        self.botQuery = botQuery
    }

    var body: some View {
        Group {
            // Group rows keep the list up even with no visible bot: a room
            // whose bots are all meta-hidden must stay reachable, and so
            // must the group probe's failure notice.
            // Hidden bots still list (under Hidden), so only an empty
            // roster is empty. Until Hermes answers, the list is the one it
            // gave last time (#1533).
            // Bots Home with other combined dashboards' bots shows them
            // (its grid lists their bots) though this one has none.
            if appState.shownBotRoster.isEmpty && !hasGroupRows && groupProbeFailure == nil
                && (createRequest == nil || appState.otherCombinedDashboardsBots.isEmpty) {
                emptyState
                    .safeAreaInset(edge: .top) {
                        VStack(spacing: 12) {
                            homeCards
                            if let notice = managementNotice {
                                managementNoticeCard(notice)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    // Bots Home's empty page reads the other combined
                    // dashboards' rosters too, so their bots replace it.
                    .task(id: "\(createRequest != nil && botsHomeShowsLiveStatus)|\(appState.keptDashboardRuntimes.count)") {
                        guard createRequest != nil, botsHomeShowsLiveStatus else { return }
                        // Not during a pop's slide (`V2ShownUpdates.settled`).
                        await updates.settled()
                        guard !Task.isCancelled else { return }
                        await appState.readOtherCombinedDashboardsBots()
                        await appState.readOtherCombinedDashboardsRooms()
                    }
            } else {
                rosterList
                    .environment(\.botsHomeCovered, coveredBySheet)
                    .safeAreaInset(edge: .bottom) {
                        if !newRoom.isEmpty {
                            newRoomBar
                        }
                    }
            }
        }
        // Leaving Bots, or a room no longer possible, drops the room being
        // started: nothing was made.
        // A room Hermes is making settles when it answers (createNewRoom),
        // so its id is kept for a retry.
        .onChange(of: shell.isTabActive) { _, active in
            if !active, !creatingNewRoom { newRoom.clear() }
        }
        // Hidden or covered, it draws none of AppState's changes, so a
        // sign-out and sign-in to the same dashboard leaves
        // rosterRefreshKey as it was and groups unprobed: shown again, it
        // probes them.
        .onChange(of: Self.isShown(in: shell)) { _, shown in
            groupProbe.show(
                shown, connected: appState.isConnected, phase: appState.groupChatPhase,
                settled: { [updates] in await updates.settled() },
                probe: { [appState] in await appState.refreshGroupChatSupport() }
            )
        }
        .onDisappear { groupProbe.cancel() }
        .onChange(of: canStartRoomHere) { _, can in
            if !can, !creatingNewRoom { newRoom.clear() }
        }
        .onChange(of: visibleBotNames) { _, _ in
            let kept = newRoom.pruned(visible: visibleBotNames + newRoomFar.map(\.id))
            if kept != newRoom { newRoom = kept }
        }
        // A new bot or name is a new try: the last one's error goes.
        .onChange(of: newRoom.names) { _, _ in newRoomError = nil }
        .onChange(of: newRoom.name) { _, _ in newRoomError = nil }
        // Its rooms' tiles draw their own dashboard's bots, a far room
        // open in place or not.
        .environment(\.readsOpenRoomRuntime, false)
        .sheet(isPresented: $showingReorder) {
            BotReorderSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingRoomReorder) {
            GroupRoomReorderSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingCategoryManager) {
            ManageCategoriesSheet(
                names: appState.shownBotCategoryNames(),
                deleteMessage: AppLocalization.string("Its bots move to Other, and its group chats back to Group Chats.", table: .bots),
                onRename: { old, to in
                    guard let clean = BotCategories.clean(to) else { return nil }
                    let notice = await appState.renameBotCategory(old, to: clean, items: categoryItems)
                    if notice == nil {
                        foldedCategories = BotCategories.refolding(foldedCategories, old, to: clean)
                    }
                    return notice
                },
                onDelete: { name in
                    await appState.deleteBotCategory(name, items: categoryItems)
                }
            )
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .modifier(GroupRoomPicturePicker(request: $roomPictureRequest, target: pictureRoom))
        .confirmationDialog(
            AppLocalization.string("Delete this group chat?"),
            isPresented: Binding(
                get: { pendingDisbandRoom != nil },
                set: { if !$0 { pendingDisbandRoom = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDisbandRoom
        ) { room in
            Button(AppLocalization.string("Delete"), role: .destructive) {
                pendingDisbandRoom = nil
                Task {
                    // Bots Home shows no chat error: say it in its notice.
                    if let failure = await appState.disbandGroupRoom(room.roomID) { managementNotice = failure }
                }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { pendingDisbandRoom = nil }
        } message: { room in
            Text(GroupRoomDisband.warning(members: room.members,
                                          chatsKept: appState.notifierPlugin.runtime?.roomChatsKept == true))
        }
        .confirmationDialog(
            AppLocalization.string("Delete this group chat?"),
            isPresented: Binding(
                get: { pendingDisbandFarRoom != nil },
                set: { if !$0 { pendingDisbandFarRoom = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDisbandFarRoom
        ) { tile in
            Button(AppLocalization.string("Delete"), role: .destructive) {
                pendingDisbandFarRoom = nil
                Task {
                    if let failure = await appState.disbandCombinedRoom(tile) { managementNotice = failure }
                }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { pendingDisbandFarRoom = nil }
        } message: { tile in
            Text(GroupRoomDisband.warning(members: tile.room.members,
                                          chatsKept: appState.runtime(for: tile.dashboardID)?.notifierPlugin.runtime?.roomChatsKept == true))
        }
        .sheet(item: $presentedDesktopGroup) { group in
            DesktopGroupChatView(group: group)
                .environmentObject(appState)
        }
        .confirmationDialog(
            AppLocalization.string("Remove this group chat?"),
            isPresented: Binding(
                get: { pendingDesktopRemoval != nil },
                set: { if !$0 { pendingDesktopRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDesktopRemoval
        ) { group in
            Button(AppLocalization.string("Remove"), role: .destructive) {
                pendingDesktopRemoval = nil
                let dashboard = appState.activeDashboardID
                Task {
                    let failure = await appState.removeDesktopGroupChat(group)
                    // Switched meanwhile: this list never asked.
                    guard appState.activeDashboardID == dashboard else { return }
                    if failure == nil { Haptics.success() } else { Haptics.warning() }
                    managementNotice = failure
                }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { pendingDesktopRemoval = nil }
        } message: { _ in
            Text(DesktopGroupChatView.removalWarning)
        }
        .sheet(item: $repairContext) { context in
            ConnectionRepairSetupSheet(context: context)
                .environmentObject(appState)
        }
        // A Bot Chat opened from here that didn't open says why here.
        .onChange(of: appState.botsListNotice, initial: true) { _, notice in
            guard let notice else { return }
            appState.botsListNotice = nil
            // Connected again meanwhile: nothing left to say.
            guard !(appState.isConnected && notice == AppState.connectToChatWithBotsMessage) else { return }
            managementNotice = notice
        }
        // Another dashboard's or profile's list: this one's notice isn't about it.
        // Another Hermes: a group sheet or Remove asked about this one's
        // group must not act on the next one's.
        .onChange(of: appState.activeDashboardID) { _, _ in
            managementNotice = nil
            presentedDesktopGroup = nil
            pendingDesktopRemoval = nil
            showingCategoryManager = false
            categoryPrompt = nil
            pendingCategoryDelete = nil
        }
        .onChange(of: appState.activeProfile) { _, _ in managementNotice = nil }
        // "Connect to Hermes" is over once it's connected (Eric, 2026-11-16:
        // it stayed up over a connected Bots Home).
        .onChange(of: appState.isConnected, initial: true) { _, connected in
            if connected, managementNotice == AppState.connectToChatWithBotsMessage { managementNotice = nil }
        }
        .sheet(item: $overviewBot, onDismiss: {
            overviewDashboardID = nil
            guard let next = editAfterOverview else { return }
            editAfterOverview = nil
            if let far = next.dashboardID {
                // Another combined dashboard's bot's editor opens once the switch there has landed.
                Task { @MainActor in
                    guard let onScreen = await appState.switchToCombinedDashboardAndFindBot(next.bot, in: far) else { return }
                    editorMode = .edit(onScreen)
                }
            } else {
                editorMode = .edit(next.bot)
            }
        }) { bot in
            let far = overviewDashboardID
            BotOverviewSheet(
                work: appState.workStore(for: far),
                needsYou: appState.needsYou,
                profile: bot.name,
                farDashboardID: far,
                // Edit Bot opens once the overview has closed (a sheet can't open over it from here): here for
                // this dashboard's bot, and for another combined dashboard's bot once the switch there has
                // landed. Another dashboard's is offered on its own kept connection, as its menu is.
                onEdit: (far.map { appState.canManageCombinedBot(bot, in: $0) } ?? canManageBots)
                    ? { (edited: BotProfile) in
                        editAfterOverview = PendingBotEdit(bot: edited, dashboardID: far)
                        overviewBot = nil
                    } : nil,
                onChat: {
                    overviewBot = nil
                    // Another dashboard's bot: its Bot Chat in place.
                    if let far {
                        appState.openCombinedBot(bot, in: far, zooms: openBeside == nil)
                        return
                    }
                    appState.beginOpeningBotChat(bot.name, label: bot.displayLabel)
                    // Grows out of its portrait, as from a tap on it
                    // (Eric 2026-11-04), unless it opens beside the list.
                    if openBeside == nil { appState.botZoom.tap(bot.name) }
                    Task {
                        let outcome = await appState.openBotChatFromListOutcome(bot)
                        if outcome != .opened, outcome != .restoreFailed { appState.botZoom.openFailed(bot.name) }
                    }
                },
                onClose: { overviewBot = nil },
                // A workstream opened from its list counts as its bot's, so
                // it and its Bot Chat shrink back into the portrait too. Its
                // open (a link) says nothing when it fails, so a failed one
                // leaves the arm to go stale (BotZoomArm.window).
                onWillOpenWork: openBeside == nil
                    ? { appState.botZoom.tap(far.map { CombinedBotsHomeOrder.key($0, bot.name) } ?? bot.name) } : nil
            )
            .environmentObject(appState)
        }
        .sheet(item: $editorMode) { mode in
            BotEditorSheet(mode: mode) { createdName, warning, introduces, farDashboard in
                managementNotice = warning
                // Made on another combined dashboard in place: its Bot Chat
                // opens there in place too.
                if let farDashboard, let createdName {
                    appState.openNewFarBotChat(named: createdName, in: farDashboard, introduces: introduces)
                    return
                }
                guard let createdName,
                      let bot = appState.botRoster.first(where: { $0.name == createdName }) else { return }
                // Desktop opens a new bot's forever chat straight away, and
                // the bot introduces itself when it can reach a model.
                appState.beginOpeningBotChat(bot.name, label: bot.displayLabel)
                Task {
                    await appState.openNewBotChat(for: bot, introduces: introduces)
                }
            }
            .environmentObject(appState)
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { target in
            Button(AppLocalization.string("Delete Bot", table: .bots), role: .destructive) {
                Task {
                    let error: String?
                    if let far = target.dashboardID {
                        error = await appState.deleteCombinedBot(target.bot, in: far)
                    } else {
                        error = await appState.deleteBot(target.bot)
                    }
                    if error == nil { Haptics.success() } else { Haptics.warning() }
                    managementNotice = error
                }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(AppLocalization.string("This permanently removes the bot's profile, chats, memory and skills from the gateway.", table: .bots))
        }
        .alert(
            categoryPrompt?.title ?? "",
            isPresented: Binding(
                get: { categoryPrompt != nil },
                set: { if !$0 { categoryPrompt = nil } }
            ),
            presenting: categoryPrompt
        ) { prompt in
            TextField(AppLocalization.string("Category name"), text: $categoryName)
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
            Button(prompt.initialName.isEmpty ? AppLocalization.string("Create") : AppLocalization.string("Save")) {
                commitCategoryPrompt(prompt)
            }
            .disabled(BotCategories.clean(categoryName) == nil)
        }
        .confirmationDialog(
            pendingCategoryDelete.map { AppLocalization.string("Delete \($0)?") } ?? "",
            isPresented: Binding(
                get: { pendingCategoryDelete != nil },
                set: { if !$0 { pendingCategoryDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingCategoryDelete
        ) { name in
            Button(AppLocalization.string("Delete Category"), role: .destructive) {
                let items = categoryItems
                Task { managementNotice = await appState.deleteBotCategory(name, items: items) }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(AppLocalization.string("Its bots move to Other, and its group chats back to Group Chats.", table: .bots))
        }
        .task(id: rosterRefreshKey) {
            // Not during a pop's slide (`V2ShownUpdates.settled`).
            await updates.settled()
            guard !Task.isCancelled else { return }
            await appState.refreshBotRoster()
            await appState.refreshGroupChatSupport()
        }
        // A picture changed on the host shows while the tab does: Hermes
        // says nothing when its file changes (desktop issue 2086).
        .task(id: "\(rosterRefreshKey)|\(shell.isTabActive)|\(scenePhase == .active)") {
            guard shell.isTabActive, scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: BotPictureRevisions.round)
                guard !Task.isCancelled else { return }
                await appState.recheckBotPictures()
            }
        }
        // Your agents' approvals in rooms other people host, kept current
        // while the list is on screen (a hidden Bots tab stays mounted).
        .task(id: "\(rosterRefreshKey)|\(shell.isTabActive)") {
            guard shell.isTabActive else { return }
            await updates.settled()
            guard !Task.isCancelled else { return }
            await appState.followLinkedRoomApprovalsOnScreen()
        }
        .onChange(of: createRequest?.wrappedValue ?? false) { _, requested in
            guard requested else { return }
            createRequest?.wrappedValue = false
            guard canManageBots else { return }
            Haptics.light()
            editorMode = .create
        }
    }

    private var deleteDialogTitle: String {
        guard let target = pendingDelete else { return "" }
        return AppLocalization.string("Delete \(target.bot.displayLabel)?")
    }

    /// A dismissible notice for the last management action that needs
    /// explaining. Shown over the list and over the empty state alike, so a
    /// warning is never lost when the roster has nothing visible.
    private func managementNoticeCard(_ notice: String) -> some View {
        HStack(alignment: .top) {
            BotModeNoticeRow(icon: "exclamationmark.circle", message: notice)
            Spacer(minLength: 0)
            Button {
                managementNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(AppLocalization.string("Dismiss")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassSurface(cornerRadius: 18, tint: .yellow.opacity(0.10))
    }

    /// This dashboard's bot's overview.
    private func showOverview(_ bot: BotProfile) {
        overviewDashboardID = nil
        overviewBot = bot
    }

    private var canManageBots: Bool {
        appState.botModePhase == .available && appState.isConnected
    }

    /// `botRoster` keeps EVERY bot (sessions-list hygiene reads the full
    /// canonical registry); meta-hidden rows are hidden from THIS view only.
    private var visibleBots: [BotProfile] {
        appState.shownBotRoster.filter { !$0.isHiddenByMeta }
    }

    private var hiddenBots: [BotProfile] {
        appState.shownBotRoster.filter(\.isHiddenByMeta)
    }

    /// A new group picks from Hermes' bots, never the kept copy's. It needs
    /// two bots, or one and someone you've linked to invite or a bot of
    /// your other Hermes to bring (GroupCreateLimits).
    private var canStartGroups: Bool {
        hostedGroupsAvailable && GroupCreateLimits.offersNewGroup(
            visibleBots: appState.botRoster.lazy.filter { !$0.isHiddenByMeta }.count,
            invitesPeople: !appState.invitableLinkedPeople.isEmpty || appState.invitableOwnBots.contains(where: \.ready)
        )
    }

    /// New Group Chat's + as the list opens: the kept bots and rooms stand
    /// in until Hermes answers, so it shows with the app; it acts only
    /// once `canStartGroups` holds.
    private var showsNewGroup: Bool {
        appState.shownGroupChatsAvailable && GroupCreateLimits.offersNewGroup(
            visibleBots: visibleBots.count,
            invitesPeople: !appState.invitableLinkedPeople.isEmpty || appState.invitableOwnBots.contains(where: \.ready)
        )
    }

    /// `profiles.list` is gateway-wide and deliberately sent UNSCOPED: the
    /// roster is fenced by server identity (epoch) and dashboard, never by
    /// the selected dashboard profile. Keying on `activeProfile` made every
    /// profile switch cancel the in-flight refresh and re-fire a
    /// replacement that could only race the single-flight claim.
    /// Connection is part of the key: sign-out tears the group state down,
    /// and a same-dashboard sign-in must probe it again.
    /// Bots Home on screen: its tab, nothing pushed over it (what its
    /// held updates follow, V2BotsView).
    static func isShown(in shell: V2ShellContext) -> Bool {
        V2ListVisibility(shell: shell).isShown
    }

    /// Shown again, connected, with group support unread (a sign-in while
    /// hidden reset it): probe it. A socket drop keeps the phase.
    static func probesGroupsOnShow(shown: Bool, connected: Bool, phase: AppState.GroupChatPhase) -> Bool {
        shown && connected && phase == .idle
    }

    private var rosterRefreshKey: String {
        "\(appState.activeDashboardID?.uuidString ?? "-")|\(appState.isConnected)"
    }

    private var hostedGroupsAvailable: Bool {
        appState.groupChatPhase == .available
    }

    private var hasGroupRows: Bool {
        !appState.shownGroupRooms.isEmpty || !appState.shownDesktopGroupChats.isEmpty || hasLinkedRoomRows
            || !appState.otherCombinedDashboardsRoomTiles.isEmpty
    }

    /// The rooms with people you've linked that haven't started, the
    /// invites to theirs, the approvals your agents wait for in them and
    /// the rooms they host your agents in (Linked Rooms).
    private var hasLinkedRoomRows: Bool {
        hasLinkedPendingRows || (hostedGroupsAvailable && !appState.shownLinkedRoomCopyRows.isEmpty)
    }

    /// Linked Rooms' rows that wait on someone: approvals, drafts and
    /// invites. Bots Home shows them as rows over the tiles.
    private var hasLinkedPendingRows: Bool {
        hostedGroupsAvailable && (!appState.linkedRoomDraftRows.isEmpty || !appState.linkedRoomInviteRows.isEmpty
            || !appState.linkedRoomApprovalRows.isEmpty)
    }

    private var groupProbeFailure: String? {
        if case .failed(let message) = appState.groupChatPhase { return message }
        return nil
    }

    /// Bots Home: every bot as a portrait, sized by how many (BotPortraitStep), in
    /// the roster's own order, so a bot never moves for being busy; one or
    /// two bots large instead (BotsHomeLayout). Hidden bots follow under
    /// their disclosure, dimmed, as on the list.
    @ViewBuilder
    private var portraitGrid: some View {
        if BotSearch.isActive(botQuery) {
            if listLayout { searchRows } else { searchResults }
        } else if listLayout {
            arrangedRows
        } else {
            arrangedPortraits
        }
    }

    /// Bots Home draws rows, not portraits (issue 3845): the title bar's
    /// switch, on Bots Home only (the drawer shell's list has its own rows).
    private var listLayout: Bool {
        createRequest != nil && BotsHomeLayoutChoice.stored(layoutRaw) == .list
    }

    // MARK: - List view (issue 3845)

    /// Bots Home's list: the pinned bots under Pinned, then the rest under
    /// All bots (or their category headings), every combined dashboard's in
    /// the group's one order, then Hidden. Rows don't drag: Reorder Bots and
    /// Start a Room with… in a bot's menu arrange them.
    @ViewBuilder
    private var arrangedRows: some View {
        let items = appState.combinedBotsHomeItems(own: visibleBots)
        let mixed = items.containsOther
        let sections = appState.botCategorySections(items)
        // In a combined group, VoiceOver's Move Earlier and Later arrange
        // the group's one order, as on the mixed grid (#2637); the rows
        // don't drag and Reorder Bots leaves the menus there.
        let shown = mixed ? items.map(\.id) : []
        VStack(alignment: .leading, spacing: 0) {
            if let band = BotsHomePinnedBand.split(items, isPinned: { $0.bot.isPinned }) {
                let pinnedIDs = band.pinned.map(\.id)
                listLabel(AppLocalization.string("Pinned"))
                ForEach(band.pinned) { listRow($0, mixed: mixed, shown: shown, among: pinnedIDs) }
                if sections != nil, let restSections = appState.botCategorySections(band.rest) {
                    categorizedRows(restSections, mixed: mixed, shown: shown)
                } else {
                    let restIDs = band.rest.map(\.id)
                    listLabel(AppLocalization.string("All bots", table: .bots))
                    ForEach(band.rest) { listRow($0, mixed: mixed, shown: shown, among: restIDs) }
                }
            } else if let sections {
                categorizedRows(sections, mixed: mixed, shown: shown)
            } else {
                ForEach(items) { listRow($0, mixed: mixed, shown: shown) }
            }
            // A lone bot keeps its open work under its row, what needs the
            // user first, as the grid's large portrait does (issue 4478:
            // its Needs you rows went with the switch to the list).
            if let bot = loneBot(mixed: mixed, sections: sections) {
                BotsHomeWorkSection(bot: bot, work: appState.botWork) { showOverview(bot) }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
        }
        .padding(.top, 6)
        .modifier(BotsTalkingRoomsReader())
        if !hiddenBots.isEmpty {
            hiddenDisclosure
            if showsHiddenBots {
                ForEach(hiddenBots) { bot in
                    listRow(ownItem(bot), mixed: false)
                        .opacity(0.6)
                }
            }
        }
    }

    /// The one bot Bots Home shows large on the grid (BotsHomeLayout's
    /// solo), whose work the list keeps under its row; nil otherwise.
    private func loneBot(mixed: Bool, sections: [BotCategorySection<CombinedBotsHomeItem>]?) -> BotProfile? {
        guard homeLayout(mixed: mixed, sections: sections) == .solo else { return nil }
        return visibleBots.first
    }

    /// The grid's and the list's one layout decision, so a lone bot's home
    /// and its row's work section never split again (issue 4478).
    private func homeLayout(mixed: Bool, sections: [BotCategorySection<CombinedBotsHomeItem>]?) -> BotsHomeLayout {
        BotsHomeLayout.of(
            visibleBots: visibleBots.count,
            accessibilitySize: typeSize.isAccessibilitySize,
            containsOther: mixed,
            hasCategories: sections != nil
        )
    }

    /// The list while the search narrows: the matches in the one order with
    /// no headings, then the hidden ones that match, dimmed.
    @ViewBuilder
    private var searchRows: some View {
        let items = appState.combinedBotsHomeItems(own: visibleBots)
        let mixed = BotsHomeSearch.isMixed(items: items)
        let found = items.filter { BotSearch.matches($0.bot, query: botQuery) }
        let foundHidden = hiddenBots.filter { BotSearch.matches($0, query: botQuery) }
        if found.isEmpty && foundHidden.isEmpty {
            Text(AppLocalization.string("No bots match"))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .rosterListRow(divider: false)
        }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(found) { listRow($0, mixed: mixed) }
            ForEach(foundHidden) { bot in
                listRow(ownItem(bot), mixed: false)
                    .opacity(0.6)
            }
        }
        .padding(.top, 6)
        .modifier(BotsTalkingRoomsReader())
    }

    /// The list's category headings, each over its bots and the group chats
    /// filed under it, as the grid's.
    @ViewBuilder
    private func categorizedRows(
        _ sections: [BotCategorySection<CombinedBotsHomeItem>], mixed: Bool, shown: [String] = []
    ) -> some View {
        let names = sections.compactMap(\.name)
        ForEach(sections) { section in
            categoryHeading(section, names: names)
                .padding(.horizontal, 6)
            if !isFolded(section) {
                let among = section.items.map(\.id)
                ForEach(section.items) { listRow($0, mixed: mixed, shown: shown, among: among) }
                ForEach(filedRooms(section)) { room in
                    GroupRosterRow(room: room, actions: roomActions(room))
                }
            }
        }
    }

    private func listLabel(_ text: String) -> some View {
        BotsHomeBandLabel(text: text)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 2)
    }

    /// One bot's row: this dashboard's with the portrait's menu, another
    /// combined dashboard's with Info and Category, as its portrait.
    /// `shown`: the group's one order, which VoiceOver's Move Earlier and
    /// Later arrange in a combined group (empty: no such actions, as while
    /// the search narrows); `among`: the bots under the same heading.
    @ViewBuilder
    private func listRow(
        _ item: CombinedBotsHomeItem, mixed: Bool, shown: [String] = [], among: [String]? = nil
    ) -> some View {
        let moveEarlier = shown.isEmpty ? nil : mixedStep(item.id, by: -1, shown: shown, among: among)
        let moveLater = shown.isEmpty ? nil : mixedStep(item.id, by: 1, shown: shown, among: among)
        switch item.kind {
        case .own(let bot):
            BotsHomeItemRow(
                item: item,
                work: appState.botWork,
                needsYou: appState.needsYou,
                room: newRoom.isEmpty || bot.isHiddenByMeta ? .off : (isInNewRoom(bot.name) ? .member : .notMember),
                dashboardBadge: mixed ? appState.activeDashboardID : nil,
                onTap: {
                    if !newRoom.isEmpty, !bot.isHiddenByMeta {
                        toggleNewRoom(bot)
                    } else {
                        appState.openBotChatFromHome(bot, zooms: openBeside == nil)
                    }
                },
                onOverview: { showOverview(bot) },
                onMoveEarlier: moveEarlier,
                onMoveLater: moveLater
            ) {
                BotRosterMenu(
                    bot: bot,
                    canManage: canManageBots,
                    canDelete: appState.canDeleteBot(bot),
                    rooms: botRooms(bot),
                    canStartGroup: canStartGroups && !bot.isHiddenByMeta,
                    // Reorder Bots arranges this dashboard's order only.
                    actions: actions(for: bot, reorders: !mixed),
                    categoryMenu: categoryMenu(item)
                )
            }
        case .other(let bot, let section):
            let far = bringsFar(item.id) != nil
            let overview = farBotOverview(bot, in: section.dashboardID)
            BotsHomeItemRow(
                item: item,
                work: appState.botWork,
                needsYou: appState.needsYou,
                room: newRoom.isEmpty || !far ? .off : (newRoom.contains(item.id) ? .member : .notMember),
                dashboardBadge: section.dashboardID,
                onTap: {
                    if !newRoom.isEmpty, far {
                        toggleNewRoomFar(item.id)
                    } else {
                        appState.openCombinedBot(bot, in: section.dashboardID, zooms: openBeside == nil)
                    }
                },
                onOverview: overview,
                onMoveEarlier: moveEarlier,
                onMoveLater: moveLater
            ) {
                farBotMenu(item, section: section)
            }
        }
    }

    @ViewBuilder
    private var arrangedPortraits: some View {
        shownPortraits
            .modifier(BotsTalkingRoomsReader())
            .rosterListRow(divider: false)
        if !hiddenBots.isEmpty {
            hiddenDisclosure
            if showsHiddenBots {
                BotPortraitGrid(bots: hiddenBots) { portrait($0) }
                    .opacity(0.6)
                    .rosterListRow(divider: false)
            }
        }
    }

    /// Bots Home while its search narrows: every bot that matches, this
    /// dashboard's and the other combined dashboards' in the group's one
    /// order, in a single grid with no headings (a folded category hides
    /// nothing), then the hidden ones that match, dimmed and shown without
    /// their disclosure. Nothing moves while it narrows: a drag would set
    /// the order from the matches alone, so the portraits don't lift and
    /// the grids take no drop. Group Chats stay below as they are.
    @ViewBuilder
    private var searchResults: some View {
        let items = appState.combinedBotsHomeItems(own: visibleBots)
        let found = items.filter { BotSearch.matches($0.bot, query: botQuery) }
        let foundHidden = hiddenBots.filter { BotSearch.matches($0, query: botQuery) }
        if found.isEmpty && foundHidden.isEmpty {
            Text(AppLocalization.string("No bots match"))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .rosterListRow(divider: false)
        }
        // With the other dashboards' bots on Bots Home (matching or not),
        // this dashboard's wear its badge and offer no Reorder Bots, as in
        // the group's mixed grid, whose order they follow.
        let mixed = BotsHomeSearch.isMixed(items: items)
        // Both grids sized for every match, so hidden faces match the rest.
        let sizedFor = found.count + foundHidden.count
        if !found.isEmpty {
            BotPortraitGrid(items: found, sizedFor: sizedFor, moves: false) { item in
                switch item.kind {
                case .own(let bot):
                    portrait(bot, mixedKey: mixed ? item.id : nil, arranges: false)
                case .other(_, let section):
                    // Nothing reads the order while it doesn't arrange.
                    farPortrait(item, section: section, shown: [], arranges: false)
                }
            }
            .modifier(BotsTalkingRoomsReader())
            .rosterListRow(divider: false)
        }
        if !foundHidden.isEmpty {
            BotPortraitGrid(bots: foundHidden, sizedFor: sizedFor, moves: false) { portrait($0, arranges: false) }
                .opacity(0.6)
                .rosterListRow(divider: false)
        }
    }

    @ViewBuilder
    private var botRows: some View {
        // The list's bots under the same headings as Bots Home's.
        let items = visibleBots.map(ownItem)
        if let sections = appState.botCategorySections(items) {
            let names = sections.compactMap(\.name)
            ForEach(sections) { section in
                categoryHeading(section, names: names)
                    .rosterListRow(divider: false)
                if !isFolded(section) {
                    ForEach(section.items.map(\.bot)) { bot in
                        botRow(bot)
                    }
                    ForEach(filedRooms(section)) { room in
                        GroupRosterRow(room: room)
                    }
                }
            }
        } else {
            ForEach(visibleBots) { bot in
                botRow(bot)
            }
        }
        if !hiddenBots.isEmpty {
            hiddenDisclosure
            if showsHiddenBots {
                ForEach(hiddenBots) { bot in
                    botRow(bot)
                        .opacity(0.6)
                }
            }
        }
    }

    /// Desktop's "Hidden" disclosure: hidden bots keep working, so they
    /// stay one tap away to open or unhide.
    private var hiddenDisclosure: some View {
        Button {
            Haptics.selection()
            withAnimation(.easeInOut(duration: 0.2)) { showsHiddenBots.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: showsHiddenBots ? "chevron.down" : "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text(AppLocalization.string("Hidden"))
                Text(verbatim: String(hiddenBots.count))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rosterListRow(divider: false)
        .accessibilityLabel(Text(AppLocalization.string("Hidden bots: \(String(hiddenBots.count))", table: .bots)))
        .accessibilityValue(Text(
            showsHiddenBots ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")
        ))
    }

    private func botRow(_ bot: BotProfile) -> some View {
        BotRosterRow(
            bot: bot,
            canManage: canManageBots,
            canDelete: appState.canDeleteBot(bot),
            rooms: botRooms(bot),
            canStartGroup: canStartGroups && !bot.isHiddenByMeta,
            actions: actions(for: bot),
            categoryMenu: categoryMenu(ownItem(bot))
        )
    }

    /// Bots Home's portrait of a bot: its chat, its Overview and the row's
    /// menu.
    @ViewBuilder
    private var shownPortraits: some View {
        // The other combined dashboards' bots join the grid, mixed with
        // these in the group's one order, so the group reads as one set of
        // bots; with any of them there, the lone and paired layouts give
        // way to the grid. One Hermes saved twice lists its bots once, so
        // only bots another Hermes adds count (issue 2640).
        let items = appState.combinedBotsHomeItems(own: visibleBots)
        let othersShown = items.containsOther
        // Headings when any bot is in a category; the lone and paired
        // layouts give way to them, as to the other dashboards' bots.
        let sections = appState.botCategorySections(items)
        switch homeLayout(mixed: othersShown, sections: sections) {
        case .solo:
            if let bot = visibleBots.first { soloHome(bot) }
        case .pair:
            pairHome
        case .grid:
            portraitGrids(items, sections: sections, mixed: othersShown)
        }
    }

    /// Bots Home's grid: the pinned bots' band over the rest when some but
    /// not all are pinned (BotsHomePinnedBand, issue 3728), the rest under
    /// their category headings when there are any. Every grid moves a bot
    /// in the one order, so a drag across the band works as before.
    @ViewBuilder
    private func portraitGrids(
        _ items: [CombinedBotsHomeItem],
        sections: [BotCategorySection<CombinedBotsHomeItem>]?,
        mixed: Bool
    ) -> some View {
        let shown = items.map(\.id)
        if let band = BotsHomePinnedBand.split(items, isPinned: { $0.bot.isPinned }) {
            // The headings sort the rest only: a pinned bot shows once, in
            // the band, whatever its category.
            let restSections = sections == nil ? nil : appState.botCategorySections(band.rest)
            VStack(alignment: .leading, spacing: 0) {
                BotsHomeBandLabel(text: AppLocalization.string("Pinned"))
                    .padding(.top, 14)
                    .padding(.horizontal, 8)
                if mixed {
                    mixedGrid(band.pinned, shown: shown, step: BotsHomePinnedBand.step, among: band.pinned.map(\.id))
                } else {
                    BotPortraitGrid(bots: band.pinned.map(\.bot), onDropAtEnd: dropAtEnd, step: BotsHomePinnedBand.step) { portrait($0) }
                }
                if let restSections {
                    categorizedGrid(restSections, mixed: mixed, shown: shown, step: BotsHomePinnedBand.restStep)
                        .padding(.top, 12)
                } else {
                    BotsHomeBandLabel(text: AppLocalization.string("All bots", table: .bots))
                        .padding(.top, 20)
                        .padding(.horizontal, 8)
                    if mixed {
                        mixedGrid(band.rest, shown: shown, step: BotsHomePinnedBand.restStep, among: band.rest.map(\.id))
                    } else {
                        BotPortraitGrid(bots: band.rest.map(\.bot), onDropAtEnd: dropAtEnd, step: BotsHomePinnedBand.restStep) { portrait($0) }
                    }
                }
            }
        } else if let sections {
            categorizedGrid(sections, mixed: mixed, shown: shown)
        } else if !mixed {
            BotPortraitGrid(bots: visibleBots, onDropAtEnd: dropAtEnd) { portrait($0) }
        } else {
            mixedGrid(items)
        }
    }

    // MARK: - Categories

    /// Bots Home with categories: a heading over each one's bots, Other
    /// last. The bots keep the one order (this dashboard's, or the group's
    /// mixed one), each heading showing its own in it.
    @ViewBuilder
    private func categorizedGrid(
        _ sections: [BotCategorySection<CombinedBotsHomeItem>],
        mixed: Bool,
        shown: [String],
        step: BotPortraitStep? = nil
    ) -> some View {
        let names = sections.compactMap(\.name)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(sections) { section in
                categoryHeading(section, names: names)
                if !isFolded(section) {
                    if !section.items.isEmpty {
                        if mixed {
                            // Its own heading's bots (under the band, the
                            // unpinned ones it left): a VoiceOver step never
                            // lands on a bot another heading draws.
                            mixedGrid(section.items, shown: shown, filing: section, step: step,
                                      among: section.items.map(\.id))
                        } else {
                            BotPortraitGrid(bots: section.items.map(\.bot), onDropAtEnd: { dragged in
                                dropAfterCategory(dragged, section: section)
                            }, sizedFor: shown.count, step: step) { portrait($0) }
                        }
                    }
                    let rooms = filedRooms(section)
                    if !rooms.isEmpty {
                        // Its group chats after its bots, as Group Chats
                        // draws them.
                        BotRoomGrid(order: rooms.map(\.roomID), onDropAtEnd: { dragged in
                            // Past its last room: after it, and filed here.
                            dropRoom(dragged, onto: nil)
                            if homeRooms.contains(where: { $0.roomID == dragged }) {
                                appState.fileGroupRoom(dragged, under: section.name)
                            }
                        }) {
                            ForEach(rooms) { room in
                                GroupRoomPortrait(room: room, actions: roomActions(room))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
    }

    private func categoryHeading(_ section: BotCategorySection<CombinedBotsHomeItem>, names: [String]) -> some View {
        var onRename: (() -> Void)?
        var onDelete: (() -> Void)?
        var onMoveEarlier: (() -> Void)?
        var onMoveLater: (() -> Void)?
        if let name = section.name {
            if canManageBots {
                onRename = {
                    categoryName = name
                    categoryPrompt = .rename(name)
                }
                onDelete = { pendingCategoryDelete = name }
            }
            if let index = names.firstIndex(where: { BotCategories.same($0, name) }) {
                if index > 0 { onMoveEarlier = { moveCategory(name, by: -1, names: names) } }
                if index < names.count - 1 { onMoveLater = { moveCategory(name, by: 1, names: names) } }
            }
        }
        return BotCategoryHeading(
            section: section,
            folded: isFolded(section),
            roomCount: filedRooms(section).count,
            onToggle: {
                Haptics.selection()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { toggleFold(section) }
            },
            onRename: onRename,
            onMoveEarlier: onMoveEarlier,
            onMoveLater: onMoveLater,
            onDelete: onDelete,
            onDropBot: { dragged in
                guard canManageBots, let item = appState.botsHomeItem(dragged: dragged) else { return false }
                Haptics.selection()
                file(item, under: section.name)
                return true
            },
            onDropRoom: { roomID in
                // A group chat's tile files that room; on Other it goes back
                // to Group Chats.
                guard homeRooms.contains(where: { $0.roomID == roomID }) else { return false }
                Haptics.selection()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    appState.fileGroupRoom(roomID, under: section.name)
                }
                return true
            },
            work: appState.botWork,
            needsYou: appState.needsYou
        )
        .padding(.horizontal, 10)
    }

    /// This dashboard's group chats filed under `section` (none under Other).
    private func filedRooms(_ section: BotCategorySection<CombinedBotsHomeItem>) -> [GroupRoom] {
        guard let name = section.name else { return [] }
        return homeRooms.filter { BotCategories.same(appState.groupRoomCategory($0.roomID), name) }
    }

    private func isFolded(_ section: BotCategorySection<CombinedBotsHomeItem>) -> Bool {
        foldedCategories.split(separator: "\n").contains { String($0) == section.id }
    }

    private func toggleFold(_ section: BotCategorySection<CombinedBotsHomeItem>) {
        var keys = foldedCategories.split(separator: "\n").map(String.init)
        if let index = keys.firstIndex(of: section.id) {
            keys.remove(at: index)
        } else {
            keys.append(section.id)
        }
        foldedCategories = keys.joined(separator: "\n")
    }

    private func moveCategory(_ name: String, by step: Int, names: [String]) {
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.moveBotCategory(name, by: step, shown: names)
        }
    }

    /// A portrait dropped past a heading's last one: after that bot in the
    /// order, and filed under the heading when it came from another.
    private func dropAfterCategory(_ dragged: String, section: BotCategorySection<CombinedBotsHomeItem>) {
        guard !CombinedBotsHomeOrder.isKey(dragged) else { return }
        Haptics.selection()
        let shown = appState.shownBotRoster.map(\.name)
        let last = section.items.last?.bot.name
        let next = last.flatMap { last in
            shown.firstIndex { $0.caseInsensitiveCompare(last) == .orderedSame }
        }.flatMap { shown.indices.contains($0 + 1) ? shown[$0 + 1] : nil }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.moveBot(dragged, before: next, shown: shown)
        }
        if canManageBots, let item = appState.botsHomeItem(dragged: dragged),
           !BotCategories.same(item.bot.category?.name, section.name) {
            file(item, under: section.name)
        }
    }

    /// Every bot a category can hold here: this dashboard's (hidden ones
    /// too) and the other combined dashboards'.
    private var categoryItems: [CombinedBotsHomeItem] {
        appState.combinedBotsHomeItems(own: visibleBots)
            + hiddenBots.map { CombinedBotsHomeItem(dashboardID: appState.activeDashboardID, kind: .own($0)) }
    }

    private func file(_ item: CombinedBotsHomeItem, under name: String?) {
        Task { managementNotice = await appState.fileBot(item, under: name) }
    }

    private func commitCategoryPrompt(_ prompt: BotCategoryPrompt) {
        guard let name = BotCategories.clean(categoryName) else { return }
        switch prompt {
        case .new(let item):
            file(item, under: name)
        case .newForRoom(let roomID):
            appState.fileGroupRoom(roomID, under: name)
        case .rename(let old):
            let items = categoryItems
            Task {
                let notice = await appState.renameBotCategory(old, to: name, items: items)
                managementNotice = notice
                // A folded heading stays folded under its new name, once the rename took.
                guard notice == nil else { return }
                foldedCategories = BotCategories.refolding(foldedCategories, old, to: name)
            }
        }
    }

    /// A bot's Category submenu, when bots can be managed on its own dashboard: this one's when it's this
    /// dashboard's bot, else its own dashboard's kept connection and read roster (`canManageCombinedBot`), not
    /// the dashboard on screen's.
    private func categoryMenu(_ item: CombinedBotsHomeItem) -> BotCategoryMenu? {
        let manageable: Bool
        switch item.kind {
        case .own:
            manageable = canManageBots
        case .other(let bot, let section):
            manageable = appState.canManageCombinedBot(bot, in: section.dashboardID)
        }
        guard manageable, !item.bot.isKeptCopy else { return nil }
        return BotCategoryMenu(
            current: item.bot.category?.name,
            names: appState.shownBotCategoryNames(),
            onFile: { file(item, under: $0) },
            onNew: {
                categoryName = ""
                categoryPrompt = .new(item)
            },
            onManage: {
                showingCategoryManager = true
            }
        )
    }

    private func ownItem(_ bot: BotProfile) -> CombinedBotsHomeItem {
        CombinedBotsHomeItem(dashboardID: appState.activeDashboardID, kind: .own(bot))
    }

    /// The group's grid: every combined dashboard's bots in one order the
    /// person arranges, each with its dashboard's badge.
    /// `shown`: the whole group's order, when `items` are one category's.
    /// `filing`: the heading `items` are under, which a bot dropped past
    /// its last one is filed under too.
    private func mixedGrid(
        _ items: [CombinedBotsHomeItem],
        shown: [String]? = nil,
        filing section: BotCategorySection<CombinedBotsHomeItem>? = nil,
        step: BotPortraitStep? = nil,
        among: [String]? = nil
    ) -> some View {
        let shown = shown ?? items.map(\.id)
        return BotPortraitGrid(items: items, onDropAtEnd: { dragged in
            moveMixed(dragged, onto: nil, shown: shown)
            if let section, canManageBots, let item = appState.botsHomeItem(dragged: dragged),
               !BotCategories.same(item.bot.category?.name, section.name) {
                file(item, under: section.name)
            }
        }, sizedFor: shown.count, step: step) { item in
            switch item.kind {
            case .own(let bot):
                portrait(bot, mixedKey: item.id, shown: shown, among: among)
            case .other(_, let section):
                farPortrait(item, section: section, shown: shown, among: among)
            }
        }
        // A bot the order doesn't name yet keeps the place it shows in, so
        // a switch between the group's dashboards never moves it; only once
        // every dashboard's bots are in, so one read first never fixes the
        // order of the ones still on their way.
        .onAppear { appState.settleCombinedBotsHomeOrder(shown) }
        .onChange(of: shown) { _, ids in appState.settleCombinedBotsHomeOrder(ids) }
    }

    /// Another combined dashboard's bot on Bots Home. `arranges`: false
    /// while the search narrows, when it neither lifts nor moves.
    private func farPortrait(
        _ item: CombinedBotsHomeItem,
        section: CombinedDashboardBotsSection,
        shown: [String],
        among: [String]? = nil,
        arranges: Bool = true
    ) -> some View {
        CombinedDashboardBotPortrait(
            item: item,
            section: section,
            // Held over its face, a bot starts a room with it, as
            // over one here; else it takes its place.
            onDrop: { dragged, merge in
                if merge, canMergeFar(dragged, onto: item.id) {
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                        addToNewRoom([item.id, dragged])
                    }
                } else {
                    moveMixed(dragged, onto: item.id, shown: shown)
                }
            },
            canMerge: { canMergeFar($0, onto: item.id) },
            room: newRoom.isEmpty || bringsFar(item.id) == nil
                ? .off : (newRoom.contains(item.id) ? .member : .notMember),
            onToggleRoom: { toggleNewRoomFar(item.id) },
            onOverview: {
                appState.openCombinedBotOverview(item.bot, in: section.dashboardID) { bot, far in
                    overviewDashboardID = far
                    overviewBot = bot
                }
            },
            needsYou: appState.needsYou,
            onMoveEarlier: arranges ? mixedStep(item.id, by: -1, shown: shown, among: among) : nil,
            onMoveLater: arranges ? mixedStep(item.id, by: 1, shown: shown, among: among) : nil,
            menu: { farBotMenu(item, section: section) },
            arranges: arranges
        )
    }

    /// VoiceOver's step of a mixed-grid portrait past its neighbour: nil at
    /// either end. `among`: the bots its grid draws, when the Pinned band or
    /// a category heading splits the order, so a step never lands on a bot
    /// in another grid and shows no change. The move itself still places it
    /// in the full shown order.
    private func mixedStep(_ key: String, by step: Int, shown: [String], among: [String]? = nil) -> (() -> Void)? {
        guard let neighbour = BotsHomePinnedBand.neighbour(of: key, by: step, in: among ?? shown) else { return nil }
        return { moveMixed(key, onto: neighbour, shown: shown) }
    }

    private func moveMixed(_ dragged: String, onto target: String?, shown: [String]) {
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.moveCombinedBot(dragged, onto: target, shown: shown)
        }
    }

    /// One bot: its large portrait, a field to message it from here, its
    /// last reply and its open work (Eric, 2026-11-15).
    private func soloHome(_ bot: BotProfile) -> some View {
        VStack(spacing: 12) {
            portrait(bot, size: BotsHomeLayout.largePortrait)
            BotsHomeAskField(bot: bot)
            BotLastReply(bot: bot, style: .card) {
                appState.openBotChatFromHome(bot, zooms: openBeside == nil)
            }
            BotsHomeWorkSection(bot: bot, work: appState.botWork) { showOverview(bot) }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    /// Two bots: large portraits side by side, each with its last reply,
    /// on the way to the grid's smaller ones. A drop on either moves or
    /// starts a room, as in the grid.
    private var pairHome: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(visibleBots) { bot in
                VStack(spacing: 2) {
                    portrait(bot, size: BotsHomeLayout.largePortrait)
                    BotLastReply(bot: bot, style: .caption) {
                        appState.openBotChatFromHome(bot, zooms: openBeside == nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    /// `mixedKey`: in the group's mixed grid, this portrait's key there;
    /// it carries its dashboard's badge, and a drop that doesn't start a
    /// room moves bots in the group's order (`shown`) instead of this
    /// dashboard's.
    private func portrait(
        _ bot: BotProfile,
        size: CGFloat? = nil,
        mixedKey: String? = nil,
        shown: [String] = [],
        among: [String]? = nil,
        arranges: Bool = true
    ) -> some View {
        BotPortraitCell(
            bot: bot,
            work: appState.botWork,
            menu: BotRosterMenu(
                bot: bot,
                canManage: canManageBots,
                canDelete: appState.canDeleteBot(bot),
                rooms: botRooms(bot),
                canStartGroup: canStartGroups && !bot.isHiddenByMeta,
                // Reorder Bots arranges this dashboard's order, which the
                // group's mixed grid doesn't follow: there a drag does it.
                actions: actions(for: bot, reorders: mixedKey == nil),
                categoryMenu: categoryMenu(ownItem(bot))
            ),
            onOverview: { showOverview(bot) },
            // A hidden bot can't join a room, so its tap still opens its chat.
            room: newRoom.isEmpty || bot.isHiddenByMeta ? .off : (isInNewRoom(bot.name) ? .member : .notMember),
            // Without a drop the portrait doesn't lift (BotPortraitDrag):
            // nothing moves while the search narrows.
            onDrop: !arranges ? nil : { dragged, merge in
                if let mixedKey, !(merge && canMerge(dragged, with: bot)) {
                    moveMixed(dragged, onto: mixedKey, shown: shown)
                } else {
                    handleDrop(dragged, on: bot, merge: merge)
                }
            },
            canMerge: !arranges ? nil : { dragged in canMerge(dragged, with: bot) },
            onSlide: !arranges ? nil : { dragged in
                if let mixedKey {
                    moveMixed(dragged, onto: mixedKey, shown: shown)
                } else {
                    slideBot(dragged, onto: bot)
                }
            },
            onToggleRoom: { toggleNewRoom(bot) },
            needsYou: appState.needsYou,
            fixedPortraitSize: size,
            dashboardBadge: mixedKey == nil ? nil : appState.activeDashboardID,
            onMoveEarlier: mixedKey.flatMap { mixedStep($0, by: -1, shown: shown, among: among) },
            onMoveLater: mixedKey.flatMap { mixedStep($0, by: 1, shown: shown, among: among) }
        )
    }

    // MARK: - Arranging and starting rooms (Bots Home)

    private var canStartRoomHere: Bool {
        canStartGroups && createRequest != nil
    }

    private func isInNewRoom(_ name: String) -> Bool {
        newRoom.contains(name)
    }

    /// Whether `dragged`, held over `target`'s face, starts a room with it
    /// (the same test the drop makes).
    private func canMerge(_ dragged: String, with target: BotProfile) -> Bool {
        // While Hermes makes the room, its bots stay as sent.
        guard canStartRoomHere, !creatingNewRoom, !target.isHiddenByMeta,
              dragged.caseInsensitiveCompare(target.name) != .orderedSame else { return false }
        // Another combined dashboard's bot: brought from its own Hermes.
        if CombinedBotsHomeOrder.isKey(dragged) {
            return bringsFar(dragged) != nil && newRoom.fits([target.name, dragged])
        }
        guard let draggedBot = appState.shownBotRoster.first(where: {
                  $0.name.caseInsensitiveCompare(dragged) == .orderedSame
              }) else { return false }
        // A room that's full takes no one new.
        return !draggedBot.isHiddenByMeta && newRoom.fits([target.name, draggedBot.name])
    }

    /// A bot held over `target` takes its place while still in hand, and
    /// the others slide aside, as on the Home Screen.
    private func slideBot(_ dragged: String, onto target: BotProfile) {
        // Another dashboard's portrait has no place in this dashboard's
        // order (the hidden bots' grid).
        guard !CombinedBotsHomeOrder.isKey(dragged) else { return }
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.dropBot(dragged, onto: target.name, shown: appState.shownBotRoster.map(\.name))
        }
    }

    /// A portrait dropped on another: held over its face, the two start a
    /// room (or the dropped one joins the room being started); else it
    /// takes its place.
    private func handleDrop(_ dragged: String, on target: BotProfile, merge: Bool) {
        if CombinedBotsHomeOrder.isKey(dragged) {
            if merge, canMerge(dragged, with: target) {
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    addToNewRoom([target.name, dragged])
                }
            }
            return
        }
        if merge, canMerge(dragged, with: target),
           let draggedBot = appState.shownBotRoster.first(where: { $0.name.caseInsensitiveCompare(dragged) == .orderedSame }) {
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                addToNewRoom([target.name, draggedBot.name])
            }
            return
        }
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.dropBot(dragged, onto: target.name, shown: appState.shownBotRoster.map(\.name))
        }
    }

    private func dropAtEnd(_ dragged: String) {
        guard !CombinedBotsHomeOrder.isKey(dragged) else { return }
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.moveBot(dragged, before: nil, shown: appState.shownBotRoster.map(\.name))
        }
    }

    private func addToNewRoom(_ names: [String]) {
        // The room Hermes is making has the bots it was sent with.
        guard !creatingNewRoom else { return }
        var seen = Set<String>()
        let joining = names.filter { !newRoom.contains($0) && seen.insert($0.lowercased()).inserted }
        // A room just made still sliding into its place gives up the new
        // room's tile id first, so the two never share it.
        if newRoom.isEmpty, landingRoomID != nil {
            var settle = Transaction()
            settle.disablesAnimations = true
            withTransaction(settle) { landingRoomID = nil }
        }
        guard newRoom.add(names) else {
            Haptics.warning()
            managementNotice = AppLocalization.string("A room holds up to 6 bots.", table: .bots)
            return
        }
        flyIntoNewRoom(joining)
    }

    /// The joining bots' faces leave their portraits, which stay put,
    /// shrink as they go and settle into the room's icon among the rooms
    /// below, so the room grows out of the drop instead of popping in.
    /// With Reduce Motion the faces are just there.
    private func flyIntoNewRoom(_ names: [String]) {
        guard !reduceMotion, !names.isEmpty else { return }
        let flights = names.map { BotRoomFlight(name: $0.lowercased()) }
        roomFlights += flights
        let ids = Set(flights.map(\.id))
        Task { @MainActor in
            // A frame for the new room's icon to be laid out, so the faces
            // know where they land.
            try? await Task.sleep(for: .milliseconds(30))
            withAnimation(BotRoomFlight.motion) {
                for index in roomFlights.indices where ids.contains(roomFlights[index].id) {
                    roomFlights[index].landed = true
                }
            } completion: {
                roomFlights.removeAll { ids.contains($0.id) }
                if !newRoom.isEmpty { Haptics.light() }
            }
        }
    }

    /// The faces in flight, over Bots Home: from each portrait to its place
    /// in the new room's icon. One whose portrait or room isn't laid out
    /// (scrolled away) isn't drawn, and its face shows in the room when it
    /// would have landed.
    @ViewBuilder
    private func roomFlightLayer(_ anchors: [String: Anchor<CGRect>]) -> some View {
        if !roomFlights.isEmpty, let target = anchors[BotsHomeAnchorKey.newRoom] {
            GeometryReader { proxy in
                let room = proxy[target]
                let names = newRoom.names.map { $0.lowercased() }
                ForEach(roomFlights) { flight in
                    if let from = anchors[BotsHomeAnchorKey.bot(flight.name)],
                       let bot = visibleBots.first(where: { $0.name.lowercased() == flight.name }),
                       let index = names.firstIndex(of: flight.name) {
                        let start = proxy[from]
                        let slot = NewRoomPortrait.slot(index: index, count: names.count, in: room)
                        BotAvatarView(
                            name: bot.name,
                            label: bot.displayLabel,
                            colorString: bot.shownColor,
                            image: appState.botAvatarImage(for: bot),
                            size: start.width,
                            face: bot.faceLook
                        )
                        .scaleEffect(flight.landed ? slot.diameter / max(start.width, 1) : 1)
                        .opacity(flight.landed && index >= 3 ? 0 : 1)
                        .position(flight.landed ? slot.center : CGPoint(x: start.midX, y: start.midY))
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The bot of your other Hermes that another combined dashboard's
    /// portrait (`key`) brings into the room being started: one that can
    /// join a room hosted here, from the same Hermes as any far bot already
    /// in it, since a room brings bots from one other Hermes
    /// (GroupCreateLimits).
    private func bringsFar(_ key: String) -> OwnHermesBot? {
        guard let found = appState.combinedBotsHomeBot(forKey: key),
              let own = appState.ownHermesBot(forCombined: found.bot, in: found.section.dashboardID) else { return nil }
        let link = newRoomFar.first { $0.id != key }?.own.linkID
        return link == nil || link == own.linkID ? own : nil
    }

    /// Whether `dragged`, held over another combined dashboard's portrait
    /// (`key`), starts a room with it: a bot here, or another of that
    /// Hermes' once a bot here is in the room to host it.
    private func canMergeFar(_ dragged: String, onto key: String) -> Bool {
        guard canStartRoomHere, !creatingNewRoom, dragged != key, let own = bringsFar(key) else { return false }
        if CombinedBotsHomeOrder.isKey(dragged) {
            guard let other = bringsFar(dragged), other.linkID == own.linkID, !newRoomBots.isEmpty else { return false }
        } else {
            guard visibleBots.contains(where: { $0.name.caseInsensitiveCompare(dragged) == .orderedSame }) else {
                return false
            }
        }
        return newRoom.fits([key, dragged])
    }

    /// Another combined dashboard's bot in or out of the room being
    /// started, by a tap while it's being started.
    private func toggleNewRoomFar(_ key: String) {
        guard !creatingNewRoom else { return }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            if newRoom.contains(key) {
                newRoom.remove(key)
            } else if bringsFar(key) != nil {
                addToNewRoom([key])
            }
        }
    }

    /// The room being started's bots from another combined dashboard, with
    /// what brings each from its own Hermes.
    private var newRoomFar: [NewRoomFarBot] {
        newRoom.names.compactMap { key in
            guard let found = appState.combinedBotsHomeBot(forKey: key),
                  let own = appState.ownHermesBot(forCombined: found.bot, in: found.section.dashboardID) else { return nil }
            return NewRoomFarBot(id: key, bot: found.bot, section: found.section, own: own)
        }
    }

    /// Create makes it: two bots or more, one of them here to host it.
    private var newRoomCreatable: Bool {
        let here = newRoomBots.count
        return here >= 1 && here + newRoomFar.count >= 2
    }

    /// Whether `dragged` can join the room being started: shown, not hidden,
    /// not in it yet, and with room for it.
    private func canJoinNewRoom(_ dragged: String) -> Bool {
        if CombinedBotsHomeOrder.isKey(dragged) {
            return canStartRoomHere && !creatingNewRoom && !newRoom.contains(dragged) && newRoom.fits([dragged])
                && bringsFar(dragged) != nil
        }
        return canStartRoomHere && !creatingNewRoom && !newRoom.contains(dragged) && newRoom.fits([dragged])
            && visibleBots.contains { $0.name.caseInsensitiveCompare(dragged) == .orderedSame }
    }

    /// A bot dropped on the room being started joins it, as on a member.
    private func dropOnNewRoom(_ dragged: String) -> Bool {
        if CombinedBotsHomeOrder.isKey(dragged) {
            guard canJoinNewRoom(dragged) else { return false }
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { addToNewRoom([dragged]) }
            return true
        }
        guard canStartRoomHere, !creatingNewRoom,
              let bot = visibleBots.first(where: { $0.name.caseInsensitiveCompare(dragged) == .orderedSame })
        else { return false }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            addToNewRoom([bot.name])
        }
        return true
    }

    /// Create in the bar: Hermes makes the room from its bots and name
    /// (the bots' names when none was typed), with no sheet between (Eric,
    /// 2026-11-06). A failure says why in the bar and keeps the room as it
    /// was; a retry with the same bots and name sends the same id.
    private func createNewRoom() {
        let bots = newRoomBots
        let far = newRoomFar
        guard !creatingNewRoom, newRoomCreatable else { return }
        let name = newRoom.roomName(suggested: joinedNames(bots + far.map(\.bot)))
        guard far.isEmpty else {
            createNewRoomWithFar(name: name, bots: bots, far: far)
            return
        }
        let roomID = newRoom.attempt(GroupCreateAttempt.Inputs(name: name, members: Set(bots.map(\.name))))
        Haptics.light()
        newRoomNameFocused = false
        newRoomError = nil
        creatingNewRoom = true
        roomsBeforeCreate = Set(appState.shownGroupRooms.map(\.roomID))
        let requestDashboardID = appState.activeDashboardID
        let requestClient = appState.client
        Task {
            let created = await appState.createGroupRoom(name: name, bots: bots, roomID: roomID)
            creatingNewRoom = false
            guard appState.activeDashboardID == requestDashboardID, appState.client === requestClient else {
                roomsBeforeCreate = nil
                return
            }
            if created {
                newRoomCreated(roomID)
            } else {
                roomsBeforeCreate = nil
                Haptics.warning()
                // Rooms no longer possible meanwhile: the room goes now, as
                // it would have, and the error shows over the grid; else in
                // the bar, also for a person who left Bots meanwhile, who
                // finds it there with the room kept for a retry.
                // (canStartRoomHere reads the live appState; the captured
                // environment would still say Bots shows.)
                if !canStartRoomHere { newRoom.clear() }
                if newRoom.isEmpty {
                    managementNotice = appState.errorMessage
                } else {
                    newRoomError = appState.errorMessage
                }
                appState.errorMessage = nil
            }
        }
    }

    /// A room with another combined dashboard's bots: a draft here that
    /// brings them from their own Hermes, as New Group Chat's far bots, which
    /// shows under Group Chats until they've joined and it starts.
    private func createNewRoomWithFar(name: String, bots: [BotProfile], far: [NewRoomFarBot]) {
        Haptics.light()
        newRoomNameFocused = false
        newRoomError = nil
        creatingNewRoom = true
        Task {
            let made = await appState.createLinkedRoomDraft(name: name, bots: bots, links: [], farBots: far.map(\.own))
            creatingNewRoom = false
            guard made == .refused else {
                Haptics.success()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    roomFlights = []
                    newRoom.clear()
                }
                return
            }
            Haptics.warning()
            if !canStartRoomHere { newRoom.clear() }
            if newRoom.isEmpty {
                managementNotice = appState.errorMessage
            } else {
                newRoomError = appState.errorMessage
            }
            appState.errorMessage = nil
        }
    }

    /// Hermes made the room: it takes the new room's place, sliding to
    /// where Hermes lists it. Then its tile lets go of that place, with no
    /// motion, so the next room started has it to itself.
    private func newRoomCreated(_ roomID: String) {
        // Only a room Hermes lists takes the place; one it hasn't listed
        // yet shows as it lands, with no slide.
        let made = NewRoomLanding.landing(made: roomID, listed: appState.shownGroupRooms.map(\.roomID))
        Haptics.success()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : BotRoomFlight.motion) {
            landingRoomID = made
            roomsBeforeCreate = nil
            roomFlights = []
            newRoom.clear()
        } completion: {
            var settle = Transaction()
            settle.disablesAnimations = true
            withTransaction(settle) { landingRoomID = nil }
        }
    }

    /// Taking a bot out always works; adding one only while it's shown.
    private func toggleNewRoom(_ bot: BotProfile) {
        guard !creatingNewRoom else { return }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            if isInNewRoom(bot.name) {
                newRoom.remove(bot.name)
            } else if !bot.isHiddenByMeta {
                addToNewRoom([bot.name])
            }
        }
    }

    private func cancelNewRoom() {
        newRoomNameFocused = false
        newRoomError = nil
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            roomFlights = []
            newRoom.clear()
        }
    }

    /// The room's bots that are still shown and not hidden: a bot hidden or
    /// deleted meanwhile leaves the room (onChange of visibleBotNames).
    private var newRoomBots: [BotProfile] {
        newRoom.names.compactMap { name in
            visibleBots.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    private var visibleBotNames: [String] { visibleBots.map(\.name) }

    /// "Atlas and Furina", in the App Language like the rest of the app
    /// (the suggested room name is kept as typed, so it matters).
    private func joinedNames(_ bots: [BotProfile]) -> String {
        let formatter = ListFormatter()
        formatter.locale = AppLocalization.formattingLocale
        return formatter.string(from: bots.map(\.displayLabel)) ?? bots.map(\.displayLabel).joined(separator: ", ")
    }

    /// The bar a room being started shows at the bottom: its bots (a tap
    /// takes one out), Cancel and Create, and under them its name, typed in place (empty: the bots' names,
    /// shown as the prompt), Cancel, and Create, which makes the room
    /// (Eric, 2026-11-06: the sheet made dragging bots together extra
    /// steps). Purpose and who answers are in Group Settings once it's made.
    private var newRoomBar: some View {
        let bots = newRoomBots
        let far = newRoomFar
        let suggested = bots.count + far.count < 2
            ? AppLocalization.string("New room", table: .bots) : joinedNames(bots + far.map(\.bot))
        // Faces and buttons on top, the name under them at full width:
        // six faces and both buttons leave a phone no room for it beside
        // them.
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: -22) {
                    ForEach(bots) { bot in
                        Button {
                            toggleNewRoom(bot)
                        } label: {
                            BotMonogramView(bot: bot, size: 30)
                                .overlay(BotFaceShape().strokeBorder(Color(.systemBackground), lineWidth: 2))
                                // A 44 pt target; the next face's sits on top
                                // where they overlap, as the faces do.
                                .frame(width: 44, height: 44)
                                .contentShape(BotFaceShape())
                        }
                        .buttonStyle(.plain)
                        .disabled(creatingNewRoom)
                        .accessibilityLabel(Text(AppLocalization.string("Take \(bot.displayLabel) out", table: .bots)))
                    }
                    // Another combined dashboard's, with its picture as
                    // saved on this phone.
                    ForEach(far) { farBot in
                        Button {
                            toggleNewRoomFar(farBot.id)
                        } label: {
                            BotAvatarView(
                                name: farBot.bot.name,
                                label: farBot.bot.displayLabel,
                                colorString: farBot.bot.shownColor,
                                image: AppState.avatar(in: farBot.section.avatars, for: farBot.bot.name).flatMap { ProfileAvatarImageCache.image(at: $0) },
                                size: 30,
                                face: farBot.bot.faceLook
                            )
                            .overlay(BotFaceShape().strokeBorder(Color(.systemBackground), lineWidth: 2))
                            .frame(width: 44, height: 44)
                            .contentShape(BotFaceShape())
                        }
                        .buttonStyle(.plain)
                        .disabled(creatingNewRoom)
                        .accessibilityLabel(Text(AppLocalization.string("Take \(farBot.bot.displayLabel) out", table: .bots)))
                    }
                }
                Spacer(minLength: 0)
                Button(AppLocalization.string("Cancel"), action: cancelNewRoom)
                    .buttonStyle(.bordered)
                    .disabled(creatingNewRoom)
                    .accessibilityIdentifier("bots.newRoom.cancel")
                Button(action: createNewRoom) {
                    if creatingNewRoom {
                        ProgressView()
                    } else {
                        Text(AppLocalization.string("Create"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.conduitAccent)
                .disabled(!newRoomCreatable || creatingNewRoom)
                .accessibilityLabel(Text(AppLocalization.string("Create")))
                .accessibilityIdentifier("bots.newRoom.create")
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField(
                    AppLocalization.string("Group name"),
                    text: $newRoom.name,
                    prompt: Text(verbatim: suggested)
                )
                .scaledFont(.subheadline.weight(.semibold))
                .focused($newRoomNameFocused)
                .submitLabel(.done)
                .onSubmit(createNewRoom)
                .disabled(creatingNewRoom)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityLabel(Text(AppLocalization.string("Group name")))
                .accessibilityHint(Text(AppLocalization.string("Empty, the room is named after its bots.", table: .bots)))
                .accessibilityIdentifier("bots.newRoom.name")
                if let error = newRoomError {
                    Text(verbatim: error)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                } else if bots.count < 2 {
                    Text(AppLocalization.string("Drag or tap bots to add them.", table: .bots))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .conduitGlassSurface(cornerRadius: 22)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func togglePinnedToTabBar(profileName: String, botDashboardID: UUID?) {
        Haptics.selection()
        if pinnedBotStore.isPinned(profileName: profileName, botDashboardID: botDashboardID, for: appState.activeDashboardID) {
            pinnedBotStore.unpin(for: appState.activeDashboardID)
        } else {
            pinnedBotStore.pin(profileName: profileName, botDashboardID: botDashboardID, for: appState.activeDashboardID)
            var layout = V2TabLayoutStore.shared.layout
            if layout.canShow(.pinnedBot) {
                layout.setHidden(.pinnedBot, false)
                V2TabLayoutStore.shared.save(layout)
            }
        }
        appState.refreshTabMarks()
    }

    private func actions(for bot: BotProfile, reorders: Bool = true) -> BotRosterRow.Actions {
        let isTabPinned = pinnedBotStore.isPinned(profileName: bot.name, botDashboardID: nil, for: appState.activeDashboardID)
        return BotRosterRow.Actions(
            overview: { showOverview(bot) },
            edit: { editorMode = .edit(bot) },
            togglePin: {
                Task { managementNotice = await appState.setBotPinned(bot, pinned: !bot.isPinned) }
            },
            toggleHidden: {
                Task { managementNotice = await appState.setBotHidden(bot, hidden: !bot.isHiddenByMeta) }
            },
            duplicate: {
                managementNotice = AppLocalization.string("Duplicating \(bot.displayLabel)…", table: .bots)
                Task { managementNotice = await appState.duplicateBot(bot) }
            },
            newChat: {
                appState.dismissSidebarDrawer(opening: true)
                appState.startNewChat(inProfile: bot.name)
            },
            openRoom: { room in
                appState.dismissSidebarDrawer()
                Task { await appState.openGroupRoom(room) }
            },
            newGroup: {
                appState.errorMessage = nil
                groupSheetBot = bot
            },
            delete: { pendingDelete = PendingBotDelete(bot: bot, dashboardID: nil) },
            startRoom: createRequest == nil || bot.isHiddenByMeta ? nil : {
                // Into the room being started, if there is one.
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    addToNewRoom([bot.name])
                }
            },
            reorder: createRequest == nil || !reorders ? nil : { showingReorder = true },
            isPinnedToTabBar: isTabPinned,
            togglePinToTabBar: V2ShellPreference.isOn && (!bot.isHiddenByMeta || isTabPinned) ? {
                togglePinnedToTabBar(profileName: bot.name, botDashboardID: nil)
            } : nil,
            shareWithGuest: appState.canShareWithGuests && !bot.isHiddenByMeta ? {
                guestShareTarget = GuestShareTarget(
                    bot: GuestBot(id: bot.name, name: bot.displayLabel),
                    allBots: appState.botRoster.filter { !$0.isHiddenByMeta }
                        .map { GuestBot(id: $0.name, name: $0.displayLabel) },
                    client: appState.guestsClient,
                    id: bot.name
                )
            } : nil
        )
    }

    /// Another combined dashboard's bot's menu: the same items this dashboard's bots have (BotRosterMenu), each
    /// action on the bot's own dashboard (`farActions`).
    @ViewBuilder
    private func farBotMenu(_ item: CombinedBotsHomeItem, section: CombinedDashboardBotsSection) -> some View {
        let bot = item.bot
        // Its own dashboard's kept connection decides its items, not the one on screen's (`canManageBots`).
        BotRosterMenu(
            bot: bot,
            canManage: appState.canManageCombinedBot(bot, in: section.dashboardID),
            canDelete: appState.canDeleteCombinedBot(bot, in: section.dashboardID),
            rooms: farBotRooms(bot, on: section.dashboardID),
            canStartGroup: appState.canStartGroupWithCombinedBot(bot, in: section.dashboardID),
            // The room being started is on the dashboard on screen, by a Link this one has: not its dashboard's
            // group rule.
            canStartRoom: AppState.canStartFarRoom(onScreenCanStartGroups: canStartGroups,
                                                   botHidden: bot.isHiddenByMeta,
                                                   linkBrings: bringsFar(item.id) != nil),
            actions: farActions(item, section: section),
            categoryMenu: categoryMenu(item)
        )
    }

    /// What another combined dashboard's bot's menu does: every action on the bot's own dashboard. Pin, Hide,
    /// Duplicate, Delete and the Categories go through its kept connection; Edit Bot and New Group Chat open on
    /// its own dashboard, which the app switches to (its editor and group sheet are the dashboard's own); New Chat
    /// is made and opened there in place; a room the bot is in opens on its own dashboard.
    private func farActions(_ item: CombinedBotsHomeItem, section: CombinedDashboardBotsSection) -> BotRosterRow.Actions {
        let bot = item.bot
        let dashboardID = section.dashboardID
        let key = item.id
        let isTabPinned = pinnedBotStore.isPinned(profileName: bot.name, botDashboardID: dashboardID, for: appState.activeDashboardID)
        return BotRosterRow.Actions(
            overview: farBotOverview(bot, in: dashboardID),
            edit: {
                Task { @MainActor in
                    guard let onScreen = await appState.switchToCombinedDashboardAndFindBot(bot, in: dashboardID) else { return }
                    editorMode = .edit(onScreen)
                }
            },
            togglePin: {
                Task { managementNotice = await appState.setCombinedBotPinned(bot, in: dashboardID, pinned: !bot.isPinned) }
            },
            toggleHidden: {
                Task { managementNotice = await appState.setCombinedBotHidden(bot, in: dashboardID, hidden: !bot.isHiddenByMeta) }
            },
            duplicate: {
                managementNotice = AppLocalization.string("Duplicating \(bot.displayLabel)…", table: .bots)
                Task { managementNotice = await appState.duplicateCombinedBot(bot, in: dashboardID) }
            },
            newChat: {
                appState.startNewChatForCombinedBot(bot, in: dashboardID)
            },
            openRoom: { room in
                appState.dismissSidebarDrawer()
                Task {
                    await appState.openCombinedRoom(CombinedRoomTile(dashboardID: dashboardID, kind: .hosted(room)),
                                                     inBots: true)
                }
            },
            newGroup: {
                Task { @MainActor in
                    guard let onScreen = await appState.switchToCombinedDashboardAndFindBot(bot, in: dashboardID) else { return }
                    appState.errorMessage = nil
                    groupSheetBot = onScreen
                }
            },
            delete: { pendingDelete = PendingBotDelete(bot: bot, dashboardID: dashboardID) },
            startRoom: createRequest == nil || bringsFar(key) == nil ? nil : {
                // Into the room being started, brought from its own Hermes over your Link, as a hold on its portrait does.
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    addToNewRoom([key])
                }
            },
            reorder: nil,
            isPinnedToTabBar: isTabPinned,
            togglePinToTabBar: V2ShellPreference.isOn && (!bot.isHiddenByMeta || isTabPinned) ? {
                togglePinnedToTabBar(profileName: bot.name, botDashboardID: dashboardID)
            } : nil,
            shareWithGuest: appState.servesGuests(onFarDashboard: dashboardID) && !bot.isHiddenByMeta ? {
                guard let client = appState.guestsClient(onFarDashboard: dashboardID) else {
                    // Its kept connection went since the menu was drawn: say so, as every far action does.
                    managementNotice = AppLocalization.string("Connect to Hermes to manage bots.")
                    return
                }
                guestShareTarget = GuestShareTarget(
                    bot: GuestBot(id: bot.name, name: bot.displayLabel),
                    // As here: a hidden bot isn't offered to share with a guest.
                    allBots: (appState.combinedDashboardBots[dashboardID]?.bots ?? [])
                        .filter { !$0.isHiddenByMeta }
                        .map { GuestBot(id: $0.name, name: $0.displayLabel) },
                    client: client,
                    id: key
                )
            } : nil
        )
    }

    /// Info in another combined dashboard's bot's menu: its overview, in place when its dashboard is kept
    /// connected, else after the switch there (`openCombinedBotOverview`).
    private func farBotOverview(_ bot: BotProfile, in dashboardID: UUID) -> () -> Void {
        {
            appState.openCombinedBotOverview(bot, in: dashboardID) { shown, dashboard in
                overviewDashboardID = dashboard
                overviewBot = shown
            }
        }
    }

    /// The hosted group chats on another combined dashboard's Hermes that the bot is in (its Groups submenu),
    /// from Bots Home's read of that dashboard's rooms.
    private func farBotRooms(_ bot: BotProfile, on dashboardID: UUID) -> [GroupRoom] {
        (appState.combinedDashboardRooms[dashboardID]?.rooms ?? []).filter { room in
            !room.isDisbanded && room.members.contains {
                $0.profile?.caseInsensitiveCompare(bot.name) == .orderedSame
            }
        }
    }

    /// The hosted group rooms this bot is a member of.
    private func botRooms(_ bot: BotProfile) -> [GroupRoom] {
        appState.shownGroupRooms.filter { room in
            !room.isDisbanded && room.members.contains {
                $0.profile?.caseInsensitiveCompare(bot.name) == .orderedSame
            }
        }
    }

    /// Bots Home is where the app opens: finishing setup and a failed
    /// connection's repair are offered at its top, as on Sessions.
    @ViewBuilder
    private var homeCards: some View {
        if createRequest != nil {
            if appState.showsFinishSetup {
                V2FinishSetupCard()
            }
            if appState.showsConnectionRepair {
                V2ConnectionRepairCard(identifier: "bots.repair-connection") { repairContext = $0 }
            }
        }
    }

    /// One of this screen's sheets is up over the grid.
    private var coveredBySheet: Bool {
        overviewBot != nil || showingReorder || showingRoomReorder || showingCategoryManager || presentedDesktopGroup != nil
            || roomPictureRequest != nil
            || repairContext != nil || editorMode != nil || showingGroupCreateSheet || groupSheetBot != nil || guestShareTarget != nil
    }

    /// Bots Home (V2's Bots tab) is a scroll view, not a List: a List
    /// takes a touch and hold and a drag for its whole row, so the
    /// portraits' grid, one row, lifted as one under the first bot's menu,
    /// and no portrait could be dragged (Eric 2026-11-03).
    private var rosterList: some View {
        Group {
            if createRequest != nil {
                homeScroll
            } else {
                plainList
            }
        }
        .refreshable {
            await appState.reloadBotRoster()
            await appState.refreshGroupChatSupport()
            await appState.readOtherCombinedDashboardsRooms(force: true)
        }
        .sheet(isPresented: $showingGroupCreateSheet) {
            GroupCreateSheet()
                .environmentObject(appState)
        }
        .sheet(item: $groupSheetBot) { bot in
            GroupCreateSheet(preselected: [bot.name])
                .environmentObject(appState)
        }
        .sheet(item: $guestShareTarget) { target in
            ShareWithGuestSheet(model: ShareWithGuestModel(
                bot: target.bot, allBots: target.allBots, client: target.client,
                owner: roomName.isEmpty ? nil : roomName))
                .environmentObject(appState)
        }
        .sheet(item: $presentedDraft) { draft in
            RoomDraftSheet(draft: draft)
                .environmentObject(appState)
        }
        .sheet(item: $presentedInvite) { invite in
            RoomInviteSheet(invite: invite)
                .environmentObject(appState)
        }
        .sheet(item: $presentedApproval) { approval in
            RoomApprovalSheet(approval: approval)
                .environmentObject(appState)
        }
    }

    private var homeScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if appState.showsFinishSetup || appState.showsConnectionRepair {
                    VStack(spacing: 12) { homeCards }
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 12)
                }
                if let notice = managementNotice {
                    managementNoticeCard(notice)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 3)
                }
                // With the Retry the empty page would have, when the other
                // combined dashboards' bots take its place (issue 2623).
                if case .failed(let message) = appState.botModePhase {
                    botModeFailure(message, retries: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 3)
                }
                // This Hermes needs an update, said over the other combined
                // dashboards' bots when they take the empty page's place.
                if appState.botModePhase == .gatewayUnsupported {
                    botModeFailure(Self.updateHermesForBotMode, retries: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 3)
                }
                if !appState.shownBotRoster.isEmpty || !appState.otherCombinedDashboardsBots.isEmpty {
                    portraitGrid
                        .padding(.bottom, 8)
                }
                // Once, under the bots, until it's closed or a gesture is
                // used (BotsHomeGesturesTip); not while the search narrows,
                // when nothing lifts, nor on the list, whose rows don't drag.
                if !BotSearch.isActive(botQuery), !listLayout {
                    TipView(gesturesTip)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .queuedTip(gesturesTip)
                }
                homeGroupSection
            }
            .overlayPreferenceValue(BotsHomeAnchorKey.self) { anchors in
                roomFlightLayer(anchors)
            }
            .environment(\.rosterRowsInScroll, true)
        }
        .scrollContentBackground(.hidden)
        // A drag of the page puts the keyboard away (the lone bot's Ask
        // field), as a drag of a chat does.
        .scrollDismissesKeyboard(.immediately)
        .onAppear { BotsHomeGesturesTip.hasBotsToArrange = visibleBots.count >= 2 }
        .onChange(of: visibleBots.count) { _, count in BotsHomeGesturesTip.hasBotsToArrange = count >= 2 }
        // Reorder Bots, or a room begun from a menu or a drop: the person
        // has found the gestures' menu, so the tip goes.
        .onChange(of: showingReorder) { _, showing in if showing { BotsHomeGesturesTip.learned() } }
        .onChange(of: newRoom.isEmpty) { _, empty in if !empty { BotsHomeGesturesTip.learned() } }
        // Each bot's chats' Running and waits, read while Bots Home shows:
        // the Chats list's poll stops here.
        // The other combined dashboards' rosters, when theirs are older
        // than a few minutes, and at once when one connects (a quiet
        // sign-in at launch, a reconnect after a drop), not only on the
        // next visit.
        .task(id: "\(botsHomeShowsLiveStatus)|\(appState.keptDashboardRuntimes.count)") {
            guard botsHomeShowsLiveStatus else { return }
            await updates.settled()
            guard !Task.isCancelled else { return }
            await appState.readOtherCombinedDashboardsBots()
            // Their group chats too, under Group Chats (Eric, 2026-11-20).
            await appState.readOtherCombinedDashboardsRooms()
            // Their plugins' capabilities, for a far bot's menu (Share with a guest where its own host keeps
            // guests): one whose read failed is asked again 30 s later while Bots Home shows, as the desktop's
            // menu does.
            while !Task.isCancelled {
                guard await appState.ensureFarPluginReports() else { return }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: "\(botsHomeShowsLiveStatus)|\(appState.isConnected)|\(visibleBotNames)") {
            guard botsHomeShowsLiveStatus, appState.isConnected else { return }
            await updates.settled()
            guard !Task.isCancelled else { return }
            await appState.runBotsHomeLiveStatus(bots: visibleBotNames)
        }
    }

    /// Bots Home is on screen: its tab shows, nothing is pushed over it,
    /// no sheet covers it, and the app is active in the foreground.
    private var botsHomeShowsLiveStatus: Bool {
        shell.isTabActive && !shell.isRootCovered && !coveredBySheet && scenePhase == .active
    }

    /// This Hermes has no Bot Mode: said by the empty page, and over the
    /// other combined dashboards' bots when they take its place.
    private static var updateHermesForBotMode: String { AppLocalization.string("Update Hermes to use Bot Mode.") }

    private func botModeFailure(_ message: String, retries: Bool = false) -> some View {
        BotModeNoticeRow(
            icon: "exclamationmark.triangle",
            message: message,
            retry: retries ? { Task { await appState.refreshBotRoster() } } : nil
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassSurface(cornerRadius: 18, tint: .yellow.opacity(0.10))
    }

    private var plainList: some View {
        List {
            if let notice = managementNotice {
                Section {
                    managementNoticeCard(notice)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                }
            }
            if case .failed(let message) = appState.botModePhase {
                Section {
                    botModeFailure(message)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                }
            }
            if !appState.shownBotRoster.isEmpty {
                Section(AppLocalization.string("Bots")) {
                    botRows
                    if canManageBots {
                        newBotButton
                    }
                }
            } else if canManageBots {
                Section(AppLocalization.string("Bots")) {
                    newBotButton
                }
            }
            groupSection
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    /// Group Chat rows, below the Bots section: hosted rooms (once the
    /// gateway advertised the foundation `groups.*` methods, or the ones it
    /// listed last time until it answers — an unsupported gateway never
    /// shows a dead control), the rooms with people you've linked that
    /// haven't started, the invites to theirs and the approvals your agents
    /// wait for in them (first: they wait on you), plus the group chats
    /// Hermes Desktop mirrored to the gateway, which need no `groups.*`
    /// support.
    @State private var showingGroupCreateSheet = false

    private var showsGroupSection: Bool {
        appState.shownGroupChatsAvailable || hasGroupRows || groupProbeFailure != nil
    }

    @ViewBuilder
    private var groupRows: some View {
        if let message = groupProbeFailure {
            // A probe failure must explain itself — an absent section
            // is indistinguishable from "this gateway has no groups".
            botModeFailure(message)
                .padding(.vertical, 3)
                .rosterListRow(divider: false)
        }
        linkedApprovalRows
        // The other combined dashboards' group chats (Eric, 2026-11-20),
        // each where Saved Dashboards puts its dashboard, so a tap on one,
        // which switches there, moves nothing (Eric, 2026-11-21).
        let combinedRooms = appState.combinedRoomTilesAroundThisDashboard
        ForEach(combinedRooms.before) { tile in
            CombinedRoomRosterRow(tile: tile)
        }
        // Those filed under a category show under its heading instead
        // (botRows), while that's where the bots are listed.
        ForEach(appState.shownGroupRooms.filter { appState.shownBotRoster.isEmpty || appState.groupRoomCategory($0.roomID) == nil }) { room in
            GroupRosterRow(room: room)
        }
        linkedRoomRows
        ForEach(combinedRooms.after) { tile in
            CombinedRoomRosterRow(tile: tile)
        }
        ForEach(appState.shownDesktopGroupChats) { group in
            DesktopGroupRosterRow(group: group, onRemove: desktopRemoval(group)) {
                presentedDesktopGroup = group
            }
        }
    }

    /// A Desktop group chat's Remove, asked first; offered while connected,
    /// since it writes the projection Hermes holds.
    private func desktopRemoval(_ group: DesktopGroupChat) -> (() -> Void)? {
        guard appState.isConnected else { return nil }
        return { pendingDesktopRemoval = group }
    }

    /// The approvals your agents wait for in rooms someone you've linked
    /// hosts: first, since they wait on you.
    @ViewBuilder
    private var linkedApprovalRows: some View {
        if hostedGroupsAvailable {
            ForEach(appState.linkedRoomApprovalRows) { approval in
                RoomApprovalRosterRow(approval: approval) {
                    presentedApproval = approval
                }
            }
        }
    }

    /// The rooms someone you've linked hosts your agents in, yours with
    /// them that haven't started, and the invites to theirs.
    @ViewBuilder
    private var linkedRoomRows: some View {
        if hostedGroupsAvailable {
            ForEach(appState.shownLinkedRoomCopyRows) { copy in
                RoomCopyRosterRow(copy: copy)
            }
            linkedPendingRows
        }
    }

    /// Yours with people you've linked that haven't started, and the
    /// invites to theirs.
    @ViewBuilder
    private var linkedPendingRows: some View {
        if hostedGroupsAvailable {
            ForEach(appState.linkedRoomDraftRows) { draft in
                RoomDraftRosterRow(draft: draft) {
                    presentedDraft = draft
                }
            }
            ForEach(appState.linkedRoomInviteRows) { invite in
                RoomInviteRosterRow(invite: invite) {
                    presentedInvite = invite
                }
            }
        }
    }

    private func startNewGroup() {
        // VoiceOver reaches it before Hermes has answered too.
        guard canStartGroups else { return }
        Haptics.light()
        // The sheet renders the shared error; start clean.
        appState.errorMessage = nil
        showingGroupCreateSheet = true
    }

    @ViewBuilder
    private var groupSection: some View {
        if showsGroupSection {
            Section(AppLocalization.string("Group Chats")) {
                groupRows
                    .modifier(HomeRoomLooksReader())
                if showsNewGroup {
                    Button(action: startNewGroup) {
                        newGroupCard
                    }
                    .buttonStyle(.plain)
                    // Its look from the start; taps once Hermes has answered.
                    .allowsHitTesting(canStartGroups)
                    .rosterListRow(divider: false)
                    .accessibilityLabel(Text(AppLocalization.string("New Group Chat")))
                }
            }
            .listSectionSeparator(.hidden)
        }
    }

    /// Bots Home's Group Chats: a heading in line with the pictures, with
    /// New Group Chat as a small "+ New" beside it (issue 3845: the big +
    /// over an empty section read as the page's main button).
    @ViewBuilder
    private var homeGroupSection: some View {
        if showsHomeGroupSection {
            HStack(alignment: .center) {
                BotsHomeBandLabel(text: AppLocalization.string("Group Chats"))
                Spacer(minLength: 8)
                if showsNewGroup {
                    BotsHomeNewGroupButton(action: startNewGroup)
                        .accessibilityIdentifier("bots.newGroupChat")
                        // Disabled would dim it and then brighten it as
                        // Hermes answers: it keeps its look and takes taps
                        // once Hermes has answered.
                        .allowsHitTesting(canStartGroups)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .frame(minHeight: 44)
            if let message = groupProbeFailure {
                // A probe failure must explain itself, as on the list.
                botModeFailure(message)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 3)
            }
            // Linked Rooms' approvals, drafts and invites, as rows above
            // the tiles; rooms others host are tiles among yours.
            if hasLinkedPendingRows {
                VStack(spacing: 0) {
                    linkedApprovalRows
                    linkedPendingRows
                }
                .padding(.bottom, 4)
            }
            if showsRoomHint {
                // No rooms yet: how to start one, two faces meeting on a
                // card, gone with the first (issue 3845).
                BotsHomeRoomHintCard(bots: Array(visibleBots.prefix(2)),
                                     layout: listLayout ? .list : .grid)
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                    // So the last linked room's faces go when it does.
                    .modifier(HomeRoomLooksReader())
            } else if listLayout {
                homeRoomRows
                    .padding(.bottom, 16)
                    .modifier(HomeRoomLooksReader())
                    .modifier(BotsTalkingRoomsReader())
            } else {
                BotRoomGrid(order: homeRooms.map(\.roomID), onDropAtEnd: { dropRoom($0, onto: nil) }) { homeRoomTiles }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                    .modifier(HomeRoomLooksReader())
                    // The rooms' rings tick here too, so a guest's room with
                    // no bots of their own still follows its work (the read
                    // is shared with the portraits' and runs once a tick).
                    .modifier(BotsTalkingRoomsReader())
                    // Whether a room's menu offers Generate Group Picture,
                    // asked as the open room's menu asks it.
                    .task(id: "\(appState.isConnected)|\(appState.canSetGroupRoomPictures)|\(homeRooms.isEmpty)") {
                        guard appState.isConnected, appState.canSetGroupRoomPictures, !homeRooms.isEmpty else { return }
                        await appState.refreshPictureGeneration()
                    }
            }
        }
    }

    /// Bots Home's Group Chats, unless there's nothing it could hold: one
    /// bot, no rooms, and nobody linked to start one with.
    private var showsHomeGroupSection: Bool {
        showsGroupSection && (visibleBots.count >= 2 || showsNewGroup || hasGroupRows || groupProbeFailure != nil)
    }

    /// Group Chats has nothing to show yet, rooms can start here and there
    /// are two bots to drop one on the other; not in UI tests or the App
    /// Store screenshots, like the tip.
    private var showsRoomHint: Bool {
        !BotsHomeGesturesTip.hiddenForTesting && !BotSearch.isActive(botQuery) && showsNewGroup && groupProbeFailure == nil && homeRooms.isEmpty
            && appState.shownDesktopGroupChats.isEmpty && !hasLinkedRoomRows && newRoom.isEmpty && visibleBots.count >= 2
            && appState.otherCombinedDashboardsRoomTiles.isEmpty
    }

    /// Bots Home's rooms as small portraits: the hosted rooms, Desktop's,
    /// then the room being started, last, where the faces fly to.
    @ViewBuilder
    private var homeRoomTiles: some View {
        // The other combined dashboards' group chats, each where Saved
        // Dashboards puts its dashboard: a room shows once, under the
        // dashboard you talk in it from (Eric, 2026-11-20), and a tap on
        // one, which switches there, moves nothing (Eric, 2026-11-21).
        let combinedRooms = appState.combinedRoomTilesAroundThisDashboard
        ForEach(combinedRooms.before) { tile in
            CombinedRoomPortrait(tile: tile, onDisband: { pendingDisbandFarRoom = $0 })
        }
        // A room filed under a category shows under its heading, except
        // while the search narrows: the headings are gone then, so here.
        let searching = BotSearch.isActive(botQuery)
        ForEach(homeRooms.filter { searching || appState.groupRoomCategory($0.roomID) == nil }) { room in
            GroupRoomPortrait(room: room, actions: roomActions(room))
                .matchedGeometryEffect(id: room.roomID == landingRoomID ? BotsHomeAnchorKey.newRoom : room.roomID,
                                       in: roomTiles)
        }
        // Rooms others host your agents in, among yours (Eric, 2026-11-08).
        if hostedGroupsAvailable {
            ForEach(appState.shownLinkedRoomCopyRows) { copy in
                RoomCopyPortrait(copy: copy)
            }
        }
        ForEach(combinedRooms.after) { tile in
            CombinedRoomPortrait(tile: tile, onDisband: { pendingDisbandFarRoom = $0 })
        }
        ForEach(appState.shownDesktopGroupChats) { group in
            DesktopGroupPortrait(group: group, onRemove: desktopRemoval(group)) {
                presentedDesktopGroup = group
            }
        }
        if !newRoom.isEmpty {
            NewRoomPortrait(
                bots: newRoomBots + newRoomFar.map(\.bot),
                flying: Set(roomFlights.map(\.name)),
                name: newRoom.roomName(suggested: AppLocalization.string("New room", table: .bots)),
                members: joinedNames(newRoomBots + newRoomFar.map(\.bot)),
                onTap: { if !creatingNewRoom { newRoomNameFocused = true } },
                canJoin: canJoinNewRoom,
                onDrop: dropOnNewRoom
            )
            .matchedGeometryEffect(id: BotsHomeAnchorKey.newRoom, in: roomTiles)
            .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }

    /// Bots Home's group chats as rows, in the list view (issue 3845): the
    /// tiles' order and kinds, each with its menu where its tile has one;
    /// rows don't drag (Reorder Group Chats in a room's menu does). The
    /// room being started stays a tile, where the faces fly to.
    @ViewBuilder
    private var homeRoomRows: some View {
        let combinedRooms = appState.combinedRoomTilesAroundThisDashboard
        let searching = BotSearch.isActive(botQuery)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(combinedRooms.before) { tile in
                CombinedRoomRosterRow(tile: tile, showsTalking: true)
            }
            ForEach(homeRooms.filter { searching || appState.groupRoomCategory($0.roomID) == nil }) { room in
                GroupRosterRow(room: room, actions: roomActions(room))
            }
            if hostedGroupsAvailable {
                ForEach(appState.shownLinkedRoomCopyRows) { copy in
                    RoomCopyRosterRow(copy: copy, showsTalking: true)
                }
            }
            ForEach(combinedRooms.after) { tile in
                CombinedRoomRosterRow(tile: tile, showsTalking: true)
            }
            ForEach(appState.shownDesktopGroupChats) { group in
                DesktopGroupRosterRow(group: group, onRemove: desktopRemoval(group)) {
                    presentedDesktopGroup = group
                }
            }
        }
        if !newRoom.isEmpty {
            BotRoomGrid(order: [], onDropAtEnd: nil) {
                NewRoomPortrait(
                    bots: newRoomBots + newRoomFar.map(\.bot),
                    flying: Set(roomFlights.map(\.name)),
                    name: newRoom.roomName(suggested: AppLocalization.string("New room", table: .bots)),
                    members: joinedNames(newRoomBots + newRoomFar.map(\.bot)),
                    onTap: { if !creatingNewRoom { newRoomNameFocused = true } },
                    canJoin: canJoinNewRoom,
                    onDrop: dropOnNewRoom
                )
                .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
        }
    }

    /// A room tile's menu and drag on Bots Home: what the open room's menu
    /// has that the host serves, plus Reorder Group Chats.
    private func roomActions(_ room: GroupRoom) -> GroupRoomTileActions {
        let capabilities = appState.groupCapabilities
        return GroupRoomTileActions(
            settings: capabilities?.supports("groups.context") == true ? { open in
                // The settings are the open room's: open it, and its
                // screen shows them once Hermes has read them.
                let request = GroupSettingsRequest(roomID: room.roomID)
                appState.groupSettingsOnOpen = request
                open { opened in
                    // An open that failed leaves no request behind for a
                    // later open of the room from elsewhere; a newer
                    // request stays.
                    guard !opened, appState.groupSettingsOnOpen == request else { return }
                    appState.groupSettingsOnOpen = nil
                    // Bots Home shows no chat error: say it in its notice.
                    if let failure = appState.errorMessage { managementNotice = failure }
                }
            } : nil,
            picture: appState.canSetGroupRoomPictures ? { request in
                pictureRoom = room
                roomPictureRequest = request
            } : nil,
            reorder: { showingRoomReorder = true },
            category: BotCategoryMenu(
                current: appState.groupRoomCategory(room.roomID),
                names: appState.shownBotCategoryNames(),
                onFile: { name in
                    Haptics.selection()
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                        appState.fileGroupRoom(room.roomID, under: name)
                    }
                },
                onNew: {
                    categoryName = ""
                    categoryPrompt = .newForRoom(room.roomID)
                },
                onManage: canManageBots ? {
                    showingCategoryManager = true
                } : nil
            ),
            disband: capabilities?.supports("groups.disband") == true ? { pendingDisbandRoom = room } : nil,
            onDrop: { dropRoom($0, onto: room.roomID) }
        )
    }

    /// A room's tile dropped on `target`'s (nil: at the end), whose place it
    /// takes.
    private func dropRoom(_ dragged: String, onto target: String?) {
        // Another dashboard's room keeps its place among its own rooms.
        guard !appState.otherCombinedDashboardsRoomTiles.contains(where: { $0.id == dragged }) else { return }
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            appState.dropGroupRoom(dragged, onto: target, shown: appState.shownGroupRooms.map(\.roomID))
        }
    }

    /// The rooms, less one Hermes made after Create was tapped while the
    /// room being started still stands in for it.
    private var homeRooms: [GroupRoom] {
        appState.shownGroupRooms.filter {
            NewRoomLanding.shows($0.roomID, before: roomsBeforeCreate, starting: !newRoom.isEmpty)
        }
    }

    private var newBotButton: some View {
        Button {
            Haptics.light()
            editorMode = .create
        } label: {
            createCard(title: AppLocalization.string("New Bot", table: .bots))
        }
        .buttonStyle(.plain)
        .rosterListRow(divider: false)
        .accessibilityLabel(Text(AppLocalization.string("New Bot", table: .bots)))
    }

    private var newGroupCard: some View {
        createCard(title: AppLocalization.string("New Group Chat"))
    }

    /// A create action as a roster row, the accent carrying the "new"
    /// affordance.
    private func createCard(title: String) -> some View {
        RosterGlyphRow(symbol: "plus", title: title, isAction: true)
    }

    @ViewBuilder
    private var emptyState: some View {
        switch appState.botModePhase {
        case .idle:
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 140)
        case .loading:
            ProgressView(AppLocalization.string("Loading bots…", table: .bots))
                .frame(maxWidth: .infinity, minHeight: 140)
        case .gatewayUnsupported:
            ContentUnavailableView {
                Label(
                    Self.updateHermesForBotMode,
                    systemImage: "arrow.triangle.2.circlepath.trianglebadge.exclamationmark"
                )
            } description: {
                Text(AppLocalization.string("Update the gateway, then come back to chat with your bots.", table: .bots))
            } actions: {
                Button(AppLocalization.string("Retry")) {
                    Task { await appState.refreshBotRoster() }
                }
            }
        case .failed(let message):
            if appState.shownBotRoster.isEmpty {
                ContentUnavailableView {
                    Label(
                        AppLocalization.string("Could not load bots."),
                        systemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(message)
                } actions: {
                    Button(AppLocalization.string("Retry")) {
                        Task { await appState.refreshBotRoster() }
                    }
                }
            } else {
                // Everything loaded earlier is meta-hidden: the user can't
                // see any bot, but the refresh failure must still surface —
                // it may be transient (or a bot was un-hidden server-side).
                ContentUnavailableView {
                    Label(
                        AppLocalization.string("Could not refresh bots."),
                        systemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(message)
                } actions: {
                    Button(AppLocalization.string("Retry")) {
                        Task { await appState.refreshBotRoster() }
                    }
                }
            }
        case .available:
            ContentUnavailableView {
                Label(
                    AppLocalization.string("No Bots Yet", table: .bots),
                    systemImage: "person.2"
                )
            } description: {
                Text(AppLocalization.string("Bots you create with Hermes appear here.", table: .bots))
            } actions: {
                if canManageBots {
                    Button(AppLocalization.string("New Bot", table: .bots)) {
                        Haptics.light()
                        editorMode = .create
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(AppLocalization.string("Retry")) {
                    Task { await appState.refreshBotRoster() }
                }
            }
        }
    }
}

/// One hosted-room row: name, member count, and the latest chat-message
/// preview. Identity is the durable `room_id` (never the display name — a
/// same-name recreate is a genuinely fresh room upstream).
struct GroupRosterRow: View {
    let room: GroupRoom
    /// On Bots Home's list view (issue 3845), its tile's menu.
    var actions: GroupRoomTileActions?
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside

    var body: some View {
        Button {
            Haptics.light()
            appState.dismissSidebarDrawer()
            Task { await appState.openGroupRoom(room) }
        } label: {
            RosterIconRow(title: room.name, subtitle: subtitleText, talking: talking) { size in
                GroupRoomIcon(picture: appState.groupRoomPicture(roomID: room.roomID), members: room.members, size: size)
                    .environment(\.groupRoomLooks, appState.homeRoomLooks(roomID: room.roomID))
                    .modifier(RoomTileBadge(systemImage: RoomTileBadge.linked, shown: room.isLinked))
                    // Messages since the user last looked (issue 4349).
                    .overlay(alignment: .topTrailing) {
                        if appState.isGroupRoomUnread(room) { BotsHomeUnreadDot(size: 12).offset(x: 1, y: -1) }
                    }
            }
        }
        .buttonStyle(.plain)
        .conduitContextMenu(for: actions) { actions in
            GroupRoomTileMenu(room: room, actions: actions) { done in
                Task {
                    await appState.openGroupRoom(room)
                    done(appState.activeRoomSurface?.room.roomID == room.roomID)
                }
            }
        }
        .rosterListRow(selection: .room(room.roomID, beside: openBeside))
        .accessibilityLabel(Text(room.name))
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityHint(Text(AppLocalization.string("Opens this group chat.")))
        .v2SelectedTrait(.room(room.roomID, beside: openBeside))
    }

    /// On Bots Home's list, whose rooms read their talk as the tiles do
    /// (`BotsTalkingRoomsReader`): "Talking now" while its bots talk.
    private var talking: Bool { actions != nil && appState.talkingRoomIDs.contains(room.roomID) }

    private var accessibilityValue: String {
        var parts = [subtitleText]
        if room.isLinked { parts.insert(AppLocalization.string("With linked people"), at: 0) }
        if appState.isGroupRoomUnread(room) { parts.insert(AppLocalization.string("Unread"), at: 0) }
        if talking { parts.insert(BotRoomTalkingText.now, at: 0) }
        return parts.joined(separator: ", ")
    }

    private var subtitleText: String {
        // `groups.list` rooms carry no log preview (the log is the room's
        // own replay surface); the member count is the row's metadata until
        // the next parity slice adds activity previews.
        AppLocalization.string("\(room.members.count) members")
    }
}

/// One roster row. Tap resolves the canonical Bot Chat and opens it; the
/// preview/activity text comes from what `profiles.list` already supplies.
/// A chat-style row with no card, like the group rows under it
/// (`RosterGlyphRow`).
private struct BotRosterRow: View {
    let bot: BotProfile
    let canManage: Bool
    let canDelete: Bool
    /// The group rooms it's in, for its Groups menu.
    let rooms: [GroupRoom]
    let canStartGroup: Bool
    let actions: Actions
    /// Its menu's Category submenu.
    var categoryMenu: BotCategoryMenu?
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside

    /// What the row's menu and swipe actions do (Desktop's row menu).
    struct Actions {
        /// Info: the bot's overview (its chat, work and artifacts), first in
        /// its menu since the ⓘ beside a portrait's name went (issue 3845).
        let overview: () -> Void
        let edit: () -> Void
        let togglePin: () -> Void
        let toggleHidden: () -> Void
        let duplicate: () -> Void
        let newChat: () -> Void
        let openRoom: (GroupRoom) -> Void
        let newGroup: () -> Void
        let delete: () -> Void
        /// Bots Home only: start a room with this bot, adding others by a
        /// tap or a drag, and Reorder Bots.
        var startRoom: (() -> Void)?
        var reorder: (() -> Void)?
        /// Pin or unpin this bot for the optional Pinned Bot tab (`V2Tab.pinnedBot`).
        var isPinnedToTabBar: Bool = false
        var togglePinToTabBar: (() -> Void)?
        /// Share with a guest, on a plugin that keeps guests (notifier#1771).
        var shareWithGuest: (() -> Void)?
    }

    var body: some View {
        Button {
            Haptics.light()
            appState.beginOpeningBotChat(bot.name, label: bot.displayLabel)
            Task {
                await appState.openBotChatFromList(bot)
            }
        } label: {
            // V2: a chat-style row, no card. Picture, name and time, then
            // the latest message.
            HStack(spacing: 12) {
                BotMonogramView(bot: bot)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(bot.displayLabel)
                            .scaledFont(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if bot.isPinned {
                            Image(systemName: "pin.fill")
                                .scaledFont(.caption2.weight(.bold))
                                .foregroundStyle(Color.primary.opacity(0.35))
                        }
                        Spacer(minLength: 4)
                        if let activity = activityLabel {
                            Text(activity)
                                .scaledFont(.footnote)
                                .foregroundStyle(Color.primary.opacity(0.45))
                                .lineLimit(1)
                        }
                    }
                    subtitleText
                        .scaledFont(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear.v2RowSelection(selection))
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .overlay(alignment: .bottom) { V2RowDivider(leadingInset: 48) }
        .accessibilityLabel(Text(bot.displayLabel))
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityHint(Text(AppLocalization.string("Opens this bot's chat.", table: .bots)))
        .v2SelectedTrait(selection)
        // Its Bot Chat's newest message, read again as the chat moves (issue 3717).
        .task(id: bot.canonicalSession) { await appState.refreshBotChatLatestPreview(bot) }
        .contextMenu {
            BotRosterMenu(bot: bot, canManage: canManage, canDelete: canDelete, rooms: rooms,
                          canStartGroup: canStartGroup, actions: actions, categoryMenu: categoryMenu)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canManage {
                if canDelete {
                    // Not a destructive role: that removes the row before the
                    // confirmation is answered, and on a Mac it can blank the list (#1364).
                    Button(action: actions.delete) {
                        Label(AppLocalization.string("Delete Bot", table: .bots), systemImage: "trash")
                    }
                    .tint(.red)
                }
                Button(action: actions.edit) {
                    Label(AppLocalization.string("Edit Bot"), systemImage: "pencil")
                }
                .tint(.conduitAccent)
            }
        }
    }

    @ViewBuilder
    private var subtitleText: some View {
        Text(subtitleString)
    }

    /// Beside its open Bot Chat on a split window. A bot's row had no
    /// shade in one column, and keeps none.
    private var selection: V2RowSelection {
        .chat(isActive: appState.activeBotChatProfile == bot.name, beside: openBeside, faintAlone: false)
    }

    /// The Bot Chat's newest message (issue 3717), else its first prompt,
    /// else the description, else the canonical chat's literal title (a wire
    /// identity, never localized). Never another chat's preview (a cron run,
    /// a workstream): the row opens the Bot Chat.
    private var subtitleString: String {
        if let latest = appState.botChatLatestPreviewLine(bot) { return latest }
        let detail = bot.profileDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = bot.canonicalSession?.preview?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let plain = PreviewText.plain(preview)
        if !plain.isEmpty { return plain }
        if !detail.isEmpty { return detail }
        return BotMode.canonicalChatTitle
    }

    /// When the bot last talked with anyone, short and relative.
    private static let activityFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var activityLabel: String? {
        guard let lastActive = bot.lastActive, lastActive > 0 else { return nil }
        let seconds = lastActive > 10_000_000_000 ? lastActive / 1000 : lastActive
        let formatter = Self.activityFormatter
        formatter.locale = AppLocalization.formattingLocale
        return formatter.localizedString(for: Date(timeIntervalSince1970: seconds), relativeTo: Date())
    }

    /// The pin badge and the subtitle, spoken after the name; the label
    /// alone would leave both visual-only.
    private var accessibilityValue: String {
        let parts = [bot.isPinned ? AppLocalization.string("Pinned") : "", subtitleString, activityLabel ?? ""]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A bot's row on Bots Home's list view (issue 3845), this dashboard's or
/// another combined dashboard's: BotsHomeListRow with the face, ring and
/// status its portrait would have, the bot's work and newest message read
/// as the portrait reads them, and its chat growing out of the face.
private struct BotsHomeItemRow<Menu: View>: View {
    let item: CombinedBotsHomeItem
    /// Followed so the status redraws as the bot's work and waits change.
    @ObservedObject var work: BotWorkStore
    @ObservedObject var needsYou: NeedsYouStore
    let room: BotPortraitRoom
    /// In a combined group, the dashboard whose bot this is.
    let dashboardBadge: UUID?
    let onTap: () -> Void
    let onOverview: () -> Void
    /// VoiceOver's steps in a combined group's one order; nil elsewhere.
    var onMoveEarlier: (() -> Void)?
    var onMoveLater: (() -> Void)?
    @ViewBuilder let menu: () -> Menu
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.v2Shell) private var shell
    @Environment(\.botsHomeCovered) private var covered
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var devicePower = DevicePowerState.shared

    private var bot: BotProfile { item.bot }

    private var farSection: CombinedDashboardBotsSection? {
        if case .other(_, let section) = item.kind { return section }
        return nil
    }

    private var animates: Bool {
        shell.isTabActive && !shell.isRootCovered && !covered && scenePhase == .active
            && !reduceMotion && !devicePower.isLowPowerModeEnabled
    }

    private var selection: V2RowSelection {
        guard farSection == nil else { return .none }
        return .chat(isActive: appState.activeBotChatProfile == bot.name, beside: openBeside, faintAlone: false)
    }

    private var color: Color {
        farSection.map { $0.color(bot) } ?? appState.botColor(bot)
    }

    /// Its Bot Chat's newest message, else its description, else the Bot
    /// Chat's title, as the Bots list's row says it.
    private var subtitle: String {
        if farSection == nil, let latest = appState.botChatLatestPreviewLine(bot) { return latest }
        let preview = PreviewText.plain(bot.canonicalSession?.preview?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        if !preview.isEmpty { return preview }
        let detail = bot.profileDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? BotMode.canonicalChatTitle : detail
    }

    var body: some View {
        let status = appState.botsHomeStatus(item)
        BotsHomeListRow(
            name: bot.displayLabel,
            status: status,
            subtitle: subtitle,
            lastActive: BotsHomeListTime.date(lastActive: bot.canonicalSession?.lastActive ?? bot.lastActive),
            isPinned: bot.isPinned,
            isUnread: appState.isBotChatUnread(bot, dashboardID: farSection?.dashboardID),
            room: room,
            selection: selection,
            accessibilityExtra: farSection?.badge.name,
            hint: farSection.map { CombinedBotOpenHint.of(appState, dashboardID: $0.dashboardID) }
                ?? AppLocalization.string("Opens this bot's chat.", table: .bots),
            onTap: {
                Haptics.light()
                onTap()
            },
            face: { size in face(size: size, status: status) },
            menu: menu
        )
        .accessibilityAction(named: Text(BotStatusPill.overviewTitle)) { onOverview() }
        .accessibilityActions {
            if case .needsYou = status, let wait = chatWait {
                Button(AppLocalization.string("Needs you")) { appState.openNeedsYou(wait) }
            }
            if let onMoveEarlier {
                Button(AppLocalization.string("Move Earlier"), action: onMoveEarlier)
            }
            if let onMoveLater {
                Button(AppLocalization.string("Move Later"), action: onMoveLater)
            }
        }
        // Its work, read each time Bots Home shows, as its portrait's.
        .task(id: "\(item.id)\u{1F}\(appState.isConnected)\u{1F}\(appState.servesBotWorkstreams)\u{1F}\(shell.isTabActive)") {
            guard shell.isTabActive else { return }
            await updates.settled()
            guard !Task.isCancelled else { return }
            if let farSection {
                await appState.refreshCombinedDashboardBotWork(farSection.dashboardID, profile: bot.name)
            } else {
                await appState.refreshBotWork(profile: bot.name)
            }
        }
        // Its Bot Chat's newest message, read again as the chat moves.
        .task(id: bot.canonicalSession) {
            guard farSection == nil else { return }
            await appState.refreshBotChatLatestPreview(bot)
        }
    }

    /// The wait its Needs you opens, as the portrait's pill.
    private var chatWait: NeedsYouItem? {
        if let farSection {
            return appState.combinedBotChatWaitThePillOpens(bot, in: farSection.dashboardID)
        }
        let snapshot = appState.servesBotWorkstreams ? work.snapshot(bot.name) : nil
        guard (snapshot?.isOn == true ? snapshot?.needsYouCount ?? 0 : 0) == 0 else { return nil }
        return appState.newestBotChatWait(bot.name, leavingOut: snapshot?.knownSessionIDs ?? [])
    }

    @ViewBuilder
    private func face(size: CGFloat, status: BotPortraitStatus) -> some View {
        Group {
            if let farSection {
                BotAvatarView(
                    name: bot.name,
                    label: bot.displayLabel,
                    colorString: bot.shownColor,
                    image: AppState.avatar(in: farSection.avatars, for: bot.name)
                        .flatMap { ProfileAvatarImageCache.image(at: $0) },
                    size: size,
                    playback: nil,
                    face: bot.faceLook,
                    petProfile: bot.name,
                    petDashboard: farSection.dashboardID
                )
            } else {
                // 44 at the default Text Size, scaled by the face itself.
                BotMonogramView(bot: bot, size: 44)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    // Where its face flies from when it joins a room.
                    .anchorPreference(key: BotsHomeAnchorKey.self, value: .bounds) { [BotsHomeAnchorKey.bot(bot.name): $0] }
            }
        }
        .padding(3)
        .modifier(BotZoomSource(name: farSection == nil ? bot.name : item.id))
        .modifier(BotPortraitMotion(
            status: status,
            color: color,
            highlighted: selection == .open || room == .member,
            animates: animates,
            finishedAt: nil
        ))
        .overlay(alignment: .bottomTrailing) {
            if let dashboardBadge, room != .member {
                CombinedDashboardBadge(dashboardID: dashboardBadge, size: 18)
                    .offset(x: 3, y: 3)
            }
        }
        .overlay(alignment: .topLeading) {
            // The bot's pet (petdex), as on the grid's portraits, on the
            // corner the row's Needs you badge leaves free; a far section's
            // bot's is read from its own dashboard.
            BotPetMark(profile: bot.name, dashboard: farSection?.dashboardID, pose: PetPose(status), height: 20,
                       moving: animates, besideFace: true)
                .offset(x: -5, y: -5)
        }
    }
}

/// A bot's menu, on its Bots list row and its Bots Home portrait
/// (Desktop's row menu).
private struct BotRosterMenu: View {
    let bot: BotProfile
    let canManage: Bool
    let canDelete: Bool
    let rooms: [GroupRoom]
    let canStartGroup: Bool
    /// Start a Room with…: a room started on the dashboard on screen, with this dashboard's bot (its callers
    /// pass canStartGroup's value) or another combined dashboard's bot the Link brings (`bringsFar`). Not another
    /// dashboard's group rule: its Hermes having one bot, or no `groups.list`, doesn't stop the Link bringing
    /// its bot into a room here.
    var canStartRoom: Bool?
    let actions: BotRosterRow.Actions
    /// Its Category submenu (BotCategories); nil where bots can't be
    /// managed.
    var categoryMenu: BotCategoryMenu?

    var body: some View {
        Button(action: actions.overview) {
            Label(BotStatusPill.overviewTitle, systemImage: "info.circle")
        }
        Button(action: actions.newChat) {
            Label(AppLocalization.string("New Chat"), systemImage: "square.and.pencil")
        }
        if !rooms.isEmpty || canStartGroup {
            Menu {
                ForEach(rooms) { room in
                    Button {
                        actions.openRoom(room)
                    } label: {
                        Text(verbatim: room.name)
                    }
                }
                if canStartGroup {
                    Button(action: actions.newGroup) {
                        Label(AppLocalization.string("New Group Chat"), systemImage: "plus")
                    }
                }
            } label: {
                Label(AppLocalization.string("Groups", table: .bots), systemImage: "person.3")
            }
        }
        if canStartRoom ?? canStartGroup, let startRoom = actions.startRoom {
            Button(action: startRoom) {
                Label(AppLocalization.string("Start a Room with…", table: .bots), systemImage: "person.2.badge.plus")
            }
        }
        if let share = actions.shareWithGuest {
            Button(action: share) {
                Label(AppLocalization.string("Share with a guest"), systemImage: "person.badge.plus")
            }
        }
        if let reorder = actions.reorder {
            Button(action: reorder) {
                Label(AppLocalization.string("Reorder Bots", table: .bots), systemImage: "arrow.up.arrow.down")
            }
        }
        if let togglePinToTabBar = actions.togglePinToTabBar {
            Button(action: togglePinToTabBar) {
                if actions.isPinnedToTabBar {
                    Label(
                        AppLocalization.string("Unpin from Tab Bar", table: .bots),
                        systemImage: "minus.circle"
                    )
                } else if let assetName = V2Tab.pinnedBot.customImageName {
                    Label(
                        AppLocalization.string("Pin to Tab Bar", table: .bots),
                        image: assetName
                    )
                } else {
                    Label(
                        AppLocalization.string("Pin to Tab Bar", table: .bots),
                        systemImage: V2Tab.pinnedBot.symbol
                    )
                }
            }
        }
        if canManage {
            Divider()
            Button(action: actions.togglePin) {
                Label(
                    bot.isPinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                    systemImage: bot.isPinned ? "pin.slash" : "pin"
                )
            }
            Button(action: actions.toggleHidden) {
                Label(
                    bot.isHiddenByMeta ? AppLocalization.string("Unhide") : AppLocalization.string("Hide"),
                    systemImage: bot.isHiddenByMeta ? "eye" : "eye.slash"
                )
            }
            if let categoryMenu { categoryMenu }
            Divider()
            Button(action: actions.edit) {
                Label(AppLocalization.string("Edit Bot"), systemImage: "pencil")
            }
            Button(action: actions.duplicate) {
                Label(AppLocalization.string("Duplicate"), systemImage: "plus.square.on.square")
            }
            if canDelete {
                Divider()
                Button(role: .destructive, action: actions.delete) {
                    Label(AppLocalization.string("Delete Bot", table: .bots), systemImage: "trash")
                }
            }
        }
    }
}

/// A bot's face on the roster and in group pickers: its gateway-stored
/// picture (the one Hermes Desktop shows) once fetched, else its initial on
/// its color.
struct BotMonogramView: View {
    let bot: BotProfile
    /// Inside a tab that holds its updates back (Bots Home), the face
    /// follows them; elsewhere (a group chat, an invite) AppState itself
    /// (audit 1722).
    @Environment(\.v2ShownUpdates) private var held
    /// Scales with Dynamic Type so the glyph never clips at accessibility
    /// sizes (a fixed 36x36 frame clipped the letter once `.body` grew).
    @ScaledMetric private var avatarSize: CGFloat

    /// Plays a moving picture; only where the face is the focus and on
    /// screen (Bots Home's portraits, the Bot Overview).
    let animates: Bool

    /// A far combined dashboard's bot (Bots Home's combined grid): its pet
    /// is read from there.
    let dashboard: UUID?

    /// `size` at the default Text Size: 36 on a row, larger on Bots Home's
    /// portraits.
    init(bot: BotProfile, size: CGFloat = 36, animates: Bool = false, dashboard: UUID? = nil) {
        self.bot = bot
        self.animates = animates
        self.dashboard = dashboard
        _avatarSize = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        if let held {
            BotMonogramHeldFace(bot: bot, size: avatarSize, animates: animates, dashboard: dashboard, updates: held)
        } else {
            BotMonogramLiveFace(bot: bot, size: avatarSize, animates: animates, dashboard: dashboard)
        }
    }
}

/// BotMonogramView following a tab's held updates.
private struct BotMonogramHeldFace: View {
    let bot: BotProfile
    let size: CGFloat
    let animates: Bool
    let dashboard: UUID?
    @ObservedObject var updates: V2ShownUpdates

    var body: some View {
        botMonogramFace(bot: bot, size: size, animates: animates, dashboard: dashboard, appState: updates.appState)
    }
}

/// BotMonogramView following AppState.
private struct BotMonogramLiveFace: View {
    let bot: BotProfile
    let size: CGFloat
    let animates: Bool
    let dashboard: UUID?
    @EnvironmentObject private var appState: AppState

    var body: some View {
        botMonogramFace(bot: bot, size: size, animates: animates, dashboard: dashboard, appState: appState)
    }
}

/// The face itself, drawn from whichever AppState its view follows: a
/// function, not a view of its own, so it's built again with each redraw
/// of the view that follows (a view holding only AppState would compare
/// equal and skip it).
@MainActor @ViewBuilder
private func botMonogramFace(bot: BotProfile, size: CGFloat, animates: Bool, dashboard: UUID?, appState: AppState) -> some View {
    BotAvatarView(
        name: bot.name,
        label: bot.displayLabel,
        colorString: bot.shownColor,
        image: appState.botAvatarImage(for: bot),
        size: size,
        playback: animates ? appState.botAvatarPlayback(for: bot) : nil,
        face: bot.faceLook,
        petProfile: bot.name,
        petDashboard: dashboard,
        petMoves: animates
    )
    // Connecting fetches again: a kept row's fetch fails offline.
    .task(id: "\(bot.name)|\(bot.hasAvatar)|\(appState.botAvatarGeneration)|\(appState.botPictureRevision(bot.name))|\(appState.isConnected)") {
        await appState.loadBotAvatarRetrying(bot)
    }
}

/// A single non-blocking notice row shown above the roster after a refresh
/// failure while a previous roster is still displayed.
private struct BotModeNoticeRow: View {
    let icon: String
    let message: String
    /// A Retry beside the message, for a row standing in for the empty
    /// page's (issue 2623).
    var retry: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            if let retry {
                Spacer(minLength: 8)
                Button(action: retry) {
                    Text(AppLocalization.string("Retry"))
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

/// What isn't a bot in the Bots list (group chats, create actions), in the
/// bots' chat-style row: an icon in place of the picture, a title and a
/// subtitle, no card.
struct RosterIconRow<Icon: View>: View {
    let title: String
    var subtitle: String? = nil
    /// A group chat whose bots talk now: "Talking now" in gold for the
    /// subtitle and a gold ring on the icon, as its tile on Bots Home.
    var talking = false
    /// A create action: the title in gold.
    var isAction = false
    /// A marker after the text (Desktop's computer on its mirrored groups).
    var trailingSymbol: String? = nil
    /// Draws the icon at the given size.
    @ViewBuilder let icon: (CGFloat) -> Icon
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 36

    var body: some View {
        HStack(spacing: 12) {
            icon(iconSize)
                .frame(width: iconSize, height: iconSize)
                .overlay {
                    if talking {
                        BotFaceShape(ringGap: 3).strokeBorder(Color.conduitAccent.opacity(0.85), lineWidth: 2).padding(-3)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .scaledFont(.callout.weight(.semibold))
                    .foregroundStyle(isAction ? Color.conduitAccent : Color.primary)
                    .lineLimit(1)
                if talking {
                    Text(BotRoomTalkingText.now)
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(Color.conduitAccent)
                        .lineLimit(1)
                } else if let subtitle {
                    Text(subtitle)
                        .scaledFont(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.58))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let trailingSymbol {
                Image(systemName: trailingSymbol)
                    .scaledFont(.caption)
                    .foregroundStyle(.conduitTertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

/// A roster row with a round gold glyph for its icon (create actions).
struct RosterGlyphRow: View {
    let symbol: String
    let title: String
    var subtitle: String? = nil
    var isAction = false
    var trailingSymbol: String? = nil

    var body: some View {
        RosterIconRow(title: title, subtitle: subtitle, isAction: isAction, trailingSymbol: trailingSymbol) { _ in
            ZStack {
                Circle()
                    .fill(Color.conduitAccent.opacity(0.16))
                Image(systemName: symbol)
                    .scaledFont(ScaledFont.caption.weight(isAction ? .bold : .regular))
                    .foregroundStyle(Color.conduitAccent)
            }
            .accessibilityHidden(true)
        }
    }
}

extension View {
    /// A Bots list row's chrome: no system background or separator, 16 pt
    /// side insets, and the row's hairline from the text column. On Bots
    /// Home, a scroll view rather than a List, the row pads itself.
    func rosterListRow(divider: Bool = true, selection: V2RowSelection = .none) -> some View {
        modifier(RosterListRow(divider: divider, selection: selection))
    }
}

private struct RosterRowsInScrollKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The roster's rows are in Bots Home's scroll view, not a List.
    var rosterRowsInScroll: Bool {
        get { self[RosterRowsInScrollKey.self] }
        set { self[RosterRowsInScrollKey.self] = newValue }
    }
}

private struct RosterListRow: ViewModifier {
    let divider: Bool
    let selection: V2RowSelection
    @Environment(\.rosterRowsInScroll) private var inScroll

    func body(content: Content) -> some View {
        if inScroll {
            content
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .v2RowSelection(selection)
                .overlay(alignment: .bottom) {
                    if divider { V2RowDivider(leadingInset: 64).padding(.trailing, 16) }
                }
        } else {
            content
                .listRowBackground(Color.clear.v2RowSelection(selection))
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .overlay(alignment: .bottom) {
                    if divider { V2RowDivider(leadingInset: 48) }
                }
        }
    }
}

/// A bot of another combined dashboard in the room being started on Bots
/// Home: its portrait's key, and the bot of your other Hermes that brings it.
private struct NewRoomFarBot: Identifiable {
    let id: String
    let bot: BotProfile
    let section: CombinedDashboardBotsSection
    let own: OwnHermesBot
}

/// BotRosterView where no tab holds its updates back (the sidebar): its
/// updates always pass on.
struct BotRosterHost: View {
    @StateObject private var updates: V2ShownUpdates

    /// The saved settings Bots Home reads through its updates.
    /// The pets' marks on its portraits read theirs through it too
    /// (`BotPetMark`).
    static let defaultsKeys = [
        BotsHomeLayoutChoice.storageKey, BotCategories.foldedKey, BotPets.shownKey, BotPets.picturesKey,
    ]

    init(appState: AppState) {
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: Self.defaultsKeys))
    }

    var body: some View {
        BotRosterView()
            .environmentObject(updates)
            .environment(\.v2ShownUpdates, updates)
    }
}

/// Bots Home's group support probe on show (issue 3227): one at a time, held
/// by the view, so a new show or the list covered again cancels the last
/// one, and one cancelled while it waits for the list to settle reads nothing.
@MainActor
final class BotsGroupProbe {
    private(set) var task: Task<Void, Never>?

    func show(_ shown: Bool, connected: Bool, phase: AppState.GroupChatPhase,
              settled: @escaping @MainActor () async -> Void, probe: @escaping @MainActor () async -> Void) {
        cancel()
        guard BotRosterView.probesGroupsOnShow(shown: shown, connected: connected, phase: phase) else { return }
        task = Task { @MainActor in
            await settled()
            guard !Task.isCancelled else { return }
            await probe()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// Edit Bot tapped in the overview, opened once it has closed; on another combined dashboard `dashboardID` is
/// that dashboard, which the app switches to first (the editor is the dashboard on screen's).
private struct PendingBotEdit {
    let bot: BotProfile
    let dashboardID: UUID?
}

/// A bot Delete Bot was tapped on in its menu, and the other combined dashboard it lives on (nil: this one): the
/// confirmation deletes it on its own Hermes (`deleteCombinedBot`), as the dashboard on screen's does here.
private struct PendingBotDelete {
    let bot: BotProfile
    let dashboardID: UUID?
}

/// Share with a guest from a bot's menu: the bot, the bots of the host it lives on (the sheet's picker) and that
/// host's guests client, so one opened from another combined dashboard's bot posts to its own Hermes.
private struct GuestShareTarget: Identifiable {
    let bot: GuestBot
    let allBots: [GuestBot]
    let client: GuestsClient
    let id: String
}
