//
//  V2BotsHome.swift
//  Conduit
//
//  Bots Home, Conduit's first tab: every bot as a portrait on a phone's
//  grid, or as a row in its list view (BotsHomeList.swift); Pulse,
//  Artifacts and the other pages open from Places. A portrait and its name
//  open the bot's Bot Chat; Info in its touch and hold menu opens its Bot
//  Overview (its chat, its work and its artifacts), and so does the status
//  pill on it when its work is doing something. Group Chats follow the
//  bots (designs/bot-mode-coordinator/bots-home-ui.md, layout A, polished
//  in issue 3845).
//

import SwiftUI
import UniformTypeIdentifiers
import TipKit

/// A sheet over Bots Home (an overview, Reorder Bots, a new room or bot)
/// covers its grid: the portraits keep still under it, and a finish waits
/// for the grid to show again. Set by BotRosterView.
private struct BotsHomeCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var botsHomeCovered: Bool {
        get { self[BotsHomeCoveredKey.self] }
        set { self[BotsHomeCoveredKey.self] = newValue }
    }
}

/// Bots Home's Group Chats: each room a small portrait under the bots, four
/// across on a phone (Eric 2026-11-05, option B of the Group Chats canvas),
/// so the rooms read like the bots above them, smaller. A room whose bots
/// are talking now is ringed in gold and says so, in its place: like a bot,
/// a room never moves for being busy.
struct BotRoomGrid<Content: View>: View {
    /// The rooms' ids in order, so a room moved (a drag, Reorder Group
    /// Chats, another device's order) glides to its new place.
    let order: [String]
    /// A room's tile dropped past the last one, by its room id.
    var onDropAtEnd: ((String) -> Void)?
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let columns = typeSize.isAccessibilitySize
            ? Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3)
            : [GridItem(.adaptive(minimum: 76, maximum: 110), spacing: 8, alignment: .top)]
        LazyVGrid(columns: columns, alignment: .center, spacing: 16) {
            content()
        }
        .reorderMotion(order, reduceMotion: reduceMotion)
        // A drop between or after the rooms, not on one: the end.
        .onDrop(of: [UTType.text], delegate: RoomTileDrop(target: nil, targeted: .constant(false)) { dragged in
            onDropAtEnd?(dragged)
        })
    }
}

/// What a talking room's tile says under its name, for VoiceOver on a
/// tile drawn outside Bots Home's own files (a copy's, RoomCopyViews.swift;
/// another dashboard's, CombinedRoomViews.swift).
enum BotRoomTalkingText {
    static var now: String { AppLocalization.string("Talking now", table: .bots) }
}

/// A room's portrait: its icon in a ring, its name under it, and "Talking
/// now" while its bots talk. A room being started has a dashed ring.
struct BotRoomPortraitLabel<Icon: View>: View {
    let title: String
    var talking = false
    /// Ringed in gold: open beside the list, or the room being started.
    var highlighted = false
    var dashed = false
    var animates = false
    /// The zoom source key a room's screen grows out of (BotZoomSource).
    var zoomSource: String?
    @ViewBuilder let icon: (CGFloat) -> Icon
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 56

    var body: some View {
        let gold = talking || highlighted
        VStack(spacing: 6) {
            icon(size)
                .frame(width: size, height: size)
                .padding(4)
                .modifier(BotZoomSource(name: zoomSource))
                .overlay {
                    BotFaceShape(ringGap: 4).strokeBorder(
                        gold ? Color.conduitAccent.opacity(0.85) : Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: 2, dash: dashed ? [5, 4] : [])
                    )
                }
                .shadow(color: talking ? Color.conduitAccent.opacity(0.35) : .clear, radius: 8)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if talking {
                HStack(spacing: 4) {
                    BotsLiveDot(animates: animates)
                    Text(AppLocalization.string("Talking now", table: .bots))
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// What a room's tile on Bots Home does beyond its tap: its menu (the open
/// room's own, less what needs the room open) and its drag.
struct GroupRoomTileActions {
    /// Asks for the room's Group Settings, where Hermes keeps them, then
    /// opens the room with the open it's handed (the tile's own, so it zooms
    /// as a tap does), which says whether the room opened.
    var settings: ((_ open: (@escaping @MainActor (Bool) -> Void) -> Void) -> Void)?
    /// Chooses, generates or removes its picture, where the plugin keeps
    /// pictures.
    var picture: ((GroupRoomPictureRequest) -> Void)?
    let reorder: () -> Void
    /// Its Category submenu (BotCategories), where rooms can be filed.
    var category: BotCategoryMenu?
    /// Asks first (the dialog is Bots Home's, not the menu's).
    var disband: (() -> Void)?
    /// Another room's tile held over this one, or dropped on it: it takes
    /// this one's place.
    let onDrop: (String) -> Void
}

/// A hosted room on Bots Home; a tap opens it, a touch and hold has its
/// menu, and a drag moves it among the rooms, as a bot's portrait does.
struct GroupRoomPortrait: View {
    let room: GroupRoom
    var actions: GroupRoomTileActions?
    /// Another room's tile is over this one.
    @State private var dropTarget = false
    /// Held over it a moment, the tile in hand takes its place.
    @State private var slide: Task<Void, Never>?
    /// The tile in hand already took this one's place: let go here, it
    /// stays where it went rather than moving again.
    @State private var placed = false
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.v2Shell) private var shell
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.botsHomeCovered) private var covered
    @ObservedObject private var devicePower = DevicePowerState.shared

    private var talking: Bool { appState.talkingRoomIDs.contains(room.roomID) }
    private var selection: V2RowSelection { .room(room.roomID, beside: openBeside) }
    private var animates: Bool {
        shell.isTabActive && !shell.isRootCovered && !covered && scenePhase == .active
            && !reduceMotion && !devicePower.isLowPowerModeEnabled
    }

    private var zoomKey: String { BotZoomArm.roomKey(room.roomID) }

    var body: some View {
        Button {
            appState.groupSettingsOnOpen = nil
            open()
        } label: {
            BotRoomPortraitLabel(title: room.name, talking: talking, highlighted: selection == .open,
                                 animates: animates, zoomSource: zoomKey) { size in
                GroupRoomIcon(picture: appState.groupRoomPicture(roomID: room.roomID), members: room.members, size: size)
                    // Other people's agents as their own Conduits draw them.
                    .environment(\.groupRoomLooks, appState.homeRoomLooks(roomID: room.roomID))
                    .modifier(RoomTileBadge(systemImage: RoomTileBadge.linked, shown: room.isLinked))
                    // Messages since the user last looked (issue 4349).
                    .overlay(alignment: .topTrailing) {
                        if appState.isGroupRoomUnread(room) { BotsHomeUnreadDot().offset(x: 2, y: -2) }
                    }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .conduitContextMenu(for: actions) { actions in
            GroupRoomTileMenu(room: room, actions: actions) { done in open(then: done) }
        }
        .modifier(RoomTileDrag(roomID: room.roomID, enabled: actions != nil) {
            // Drawn outside the view's environment, as a bot's preview.
            GroupRoomIcon(picture: appState.groupRoomPicture(roomID: room.roomID), members: room.members, size: 56)
                .environment(\.groupRoomLooks, appState.homeRoomLooks(roomID: room.roomID))
                .modifier(RoomTileBadge(systemImage: RoomTileBadge.linked, shown: room.isLinked))
                .environmentObject(appState)
        })
        // A move, not a copy, so the tile in hand shows no + over it. Held
        // over this tile a moment, it takes its place while still in hand
        // and the others slide aside, as apps do on the Home Screen
        // (Eric, 2026-11-06); then it's over its own tile.
        // Dropped back on its own tile, it's taken here and left where it
        // was, so the grid around it never reads it as a drop at the end.
        .onChange(of: dropTarget) { _, over in
            slide?.cancel()
            slide = nil
            // The drop ends the hover before it lands, so `placed` outlives
            // it, as a bot's does, and starts over only on the next hover.
            guard over else { return }
            placed = false
            guard let dragged = RoomDragPayload.lifted else { return }
            slide = Task { @MainActor in
                try? await Task.sleep(for: BotDragPayload.slideDwell)
                guard !Task.isCancelled, dropTarget, RoomDragPayload.lifted == dragged else { return }
                placed = true
                actions?.onDrop(dragged)
            }
        }
        .onDrop(of: [UTType.text], delegate: RoomTileDrop(target: actions == nil ? nil : room.roomID,
                                                          targeted: $dropTarget) { dragged in
            guard !placed else { return }
            actions?.onDrop(dragged)
        })
        .accessibilityLabel(Text(room.name))
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityHint(Text(AppLocalization.string("Opens this group chat.")))
        .accessibilityIdentifier("bots.room.\(room.roomID)")
        .v2SelectedTrait(selection)
    }

    /// Its screen opens in Bots whatever chat was open before, and grows out
    /// of this portrait as a Bot Chat does from its bot's
    /// (BotZoomDestination), unless it opens beside the list. `done` hears
    /// whether the room opened.
    private func open(then done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        Haptics.light()
        appState.beginOpeningBotChat(zoomKey)
        if openBeside == nil { appState.botZoom.tap(zoomKey) }
        Task {
            await appState.openGroupRoom(room)
            let opened = appState.activeRoomSurface?.room.roomID == room.roomID
            if !opened { appState.botZoom.openFailed(zoomKey) }
            appState.endOpeningBotChat(zoomKey)
            done(opened)
        }
    }

    private var accessibilityValue: String {
        var parts = [AppLocalization.string("\(room.members.count) members")]
        if room.isLinked { parts.insert(AppLocalization.string("With linked people"), at: 0) }
        if appState.isGroupRoomUnread(room) { parts.insert(AppLocalization.string("Unread"), at: 0) }
        if talking { parts.insert(AppLocalization.string("Talking now", table: .bots), at: 0) }
        return parts.joined(separator: ", ")
    }
}

/// A room's menu, from its tile on Bots Home or its row in the list view
/// (issue 3845): what its own menu has that needs no open room, then
/// Reorder Group Chats, as a bot's has Reorder Bots.
struct GroupRoomTileMenu: View {
    let room: GroupRoom
    let actions: GroupRoomTileActions
    /// Opens the room (as its tap does), then says whether it opened.
    let open: (@escaping @MainActor (Bool) -> Void) -> Void
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }

    var body: some View {
        if let settings = actions.settings {
            Button { settings { done in open(done) } } label: {
                Label(AppLocalization.string("Group Settings"), systemImage: "gearshape")
            }
        }
        if let picture = actions.picture {
            Button { picture(.choose) } label: {
                Label(AppLocalization.string("Choose Group Picture"), systemImage: "photo")
            }
            if appState.canGeneratePictures {
                Button { picture(.generate) } label: {
                    Label(AppLocalization.string("Generate Group Picture"), systemImage: "sparkles")
                }
            }
            if ImagePlaygroundPicture.current == .available {
                Button { picture(.playground) } label: {
                    Label(AppLocalization.string("Image Playground"), systemImage: "apple.image.playground")
                }
            }
            if appState.hasCustomGroupRoomPicture(roomID: room.roomID) {
                Button {
                    Task { await appState.setGroupRoomPicture(nil, roomID: room.roomID) }
                } label: {
                    Label(AppLocalization.string("Remove Group Picture"), systemImage: "photo.badge.minus")
                }
            }
        }
        if let category = actions.category {
            category
        }
        if appState.canMuteRoom(room) {
            RoomMuteMenu(room: room, appState: appState)
        }
        Button(action: actions.reorder) {
            Label(AppLocalization.string("Reorder Group Chats", table: .bots), systemImage: "arrow.up.arrow.down")
        }
        if let disband = actions.disband {
            Divider()
            Button(role: .destructive, action: disband) {
                Label(AppLocalization.string("Delete Group Chat"), systemImage: "trash")
            }
        }
    }
}

/// Mute Notifications (for 15 minutes, an hour, 3 hours, 8 hours, a day or
/// until unmuted) or Unmute Notifications for one group room (RoomMutes).
struct RoomMuteMenu: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    let room: GroupRoom

    var body: some View {
        if let mute = appState.roomMute(room.roomID) {
            Button {
                Haptics.light()
                appState.setRoomMute(room.roomID, duration: nil)
            } label: {
                Label(unmuteTitle(mute), systemImage: "bell")
            }
        } else {
            Menu {
                ForEach(ChatMutes.Duration.allCases) { duration in
                    Button(title(duration)) {
                        Haptics.light()
                        appState.setRoomMute(room.roomID, duration: duration)
                    }
                }
            } label: {
                Label(AppLocalization.string("Mute Notifications", table: .rooms), systemImage: "bell.slash")
            }
        }
        .task(id: room.roomID) { appState.refreshRoomMutes() }
    }

    /// Says until when, for a timed mute.
    private func unmuteTitle(_ mute: RoomMutes.Mute) -> String {
        guard let until = mute.until else { return AppLocalization.string("Unmute Notifications", table: .rooms) }
        let time = until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .shortened)
        return AppLocalization.string("Unmute (Muted Until \(time))", table: .rooms)
    }

    private func title(_ duration: ChatMutes.Duration) -> String {
        switch duration {
        case .fifteenMinutes: AppLocalization.string("For 15 Minutes", table: .rooms)
        case .oneHour: AppLocalization.string("For 1 Hour", table: .rooms)
        case .threeHours: AppLocalization.string("For 3 Hours", table: .rooms)
        case .eightHours: AppLocalization.string("For 8 Hours", table: .rooms)
        case .oneDay: AppLocalization.string("For 1 Day", table: .rooms)
        case .untilUnmuted: AppLocalization.string("Until I Unmute", table: .rooms)
        }
    }
}

/// A room's tile picked up by a touch and hold that moves: dropped on
/// another room it moves before it, past the last one to the end. Its
/// payload is marked as a room's, so a bot's portrait never takes it for a
/// bot, nor a room's tile a bot for a room.
struct RoomTileDrag<Preview: View>: ViewModifier {
    let roomID: String
    let enabled: Bool
    @ViewBuilder let preview: () -> Preview

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag {
                RoomDragPayload.lift(roomID)
            } preview: {
                preview()
            }
        } else {
            content
        }
    }
}

/// What a dragged room's tile carries: its room id, marked.
enum RoomDragPayload {
    static let prefix = "conduit-room:"

    static func lift(_ roomID: String) -> NSItemProvider {
        // A room in hand isn't a bot: no face swells for it.
        BotDragPayload.lifted = nil
        let provider = NSItemProvider(object: payload(for: roomID) as NSString)
        liftedID = roomID
        liftedSeenAt = Date()
        liftedProvider = provider
        return provider
    }

    /// The room whose tile is being dragged, set as its drag starts. It
    /// counts while the drag's item lives, or a drop target saw it within
    /// `BotDragPayload.liftedGrace`, as a bot's does, so a cancelled drag
    /// leaves nothing for a later drop to borrow.
    static var lifted: String? {
        get { lifted(at: Date()) }
        set {
            liftedID = newValue
            liftedSeenAt = Date()
            if newValue == nil { liftedProvider = nil }
        }
    }
    private static var liftedID: String?
    private static weak var liftedProvider: NSItemProvider?
    private static var liftedSeenAt = Date.distantPast

    static func lifted(at now: Date) -> String? {
        guard let liftedID else { return nil }
        if liftedProvider != nil { return liftedID }
        return now.timeIntervalSince(liftedSeenAt) < BotDragPayload.liftedGrace ? liftedID : nil
    }

    /// A drop target saw the tile in hand: it still counts for a while.
    static func seen(at now: Date = Date()) {
        if lifted(at: now) != nil { liftedSeenAt = now }
    }

    /// Whether the drag that set `lifted` still holds its item. Only then
    /// is a drop surely that tile; a drop within the grace alone is read
    /// from its own text, so a foreign drop never borrows the room.
    static var isLive: Bool { liftedID != nil && liftedProvider != nil }

    static func payload(for roomID: String) -> String { prefix + roomID }

    static func roomID(from payload: String) -> String? {
        guard payload.hasPrefix(prefix) else { return nil }
        let id = String(payload.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }
}

/// Where a room's tile can land: on another tile (`target`) or the grid
/// around them (nil, the end). It proposes a move, where a plain drop
/// destination proposes a copy and so a + badge, as if the room were being
/// added somewhere. A dragged bot passes by, and text only moves a room
/// when it carries a room tile's mark.
struct RoomTileDrop: DropDelegate {
    let target: String?
    @Binding var targeted: Bool
    let onDrop: (String) -> Void

    /// A tile in hand, or, should the drag have let go of the room it set
    /// as it began, any text, read for a room's mark as it lands. Never a
    /// bot's portrait.
    func validateDrop(info: DropInfo) -> Bool {
        guard BotDragPayload.lifted == nil else { return false }
        return RoomDragPayload.lifted != nil || info.hasItemsConforming(to: [UTType.text])
    }

    func dropEntered(info: DropInfo) {
        guard let dragged = RoomDragPayload.lifted, let target else { return }
        targeted = dragged != target
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        // A bot carried over the rooms stays in hand too, or its + comes
        // back once the system lets go of its item.
        RoomDragPayload.seen()
        BotDragPayload.seen()
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        // A move only for our own tile: text from elsewhere is a copy, so
        // its source never deletes what this may not take.
        return DropProposal(operation: RoomDragPayload.lifted != nil ? .move : .copy)
    }

    func dropExited(info: DropInfo) { targeted = false }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        let target = target
        let onDrop = onDrop
        if RoomDragPayload.isLive, let dragged = RoomDragPayload.lifted {
            RoomDragPayload.lifted = nil
            if dragged != target { onDrop(dragged) }
            return true
        }
        // Past its item, the tile in hand is only a guess: read the drop's
        // own text (a tile's carries its mark).
        RoomDragPayload.lifted = nil
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let dragged = RoomDragPayload.roomID(from: text),
                  dragged != target else { return }
            DispatchQueue.main.async { onDrop(dragged) }
        }
        return true
    }
}

/// A group chat Hermes Desktop mirrored, on Bots Home: read-only, so a tap
/// shows its latest messages. A small computer marks it as Desktop's.
struct DesktopGroupPortrait: View {
    let group: DesktopGroupChat
    /// Remove Group Chat in its long-press menu; nil while offline.
    var onRemove: (() -> Void)? = nil
    let onOpen: () -> Void

    var body: some View {
        Button {
            Haptics.light()
            onOpen()
        } label: {
            BotRoomPortraitLabel(title: group.name) { size in
                GroupRoomIcon(
                    picture: GroupRoomPictureImages.image(from: group.imageData),
                    members: group.groupMembers,
                    size: size
                )
                .modifier(RoomTileBadge(systemImage: "desktopcomputer"))
            }
        }
        .buttonStyle(PressableButtonStyle())
        .conduitContextMenu(for: onRemove) { onRemove in
            Button(role: .destructive, action: onRemove) {
                Label(AppLocalization.string("Remove Group Chat"), systemImage: "trash")
            }
        }
        .accessibilityLabel(Text(group.name))
        .accessibilityValue(Text(AppLocalization.string("\(group.members.count) members")))
        .accessibilityHint(Text(AppLocalization.string("Shows this Hermes Desktop group chat.")))
    }
}

/// A small mark on a room's picture saying what kind of room it is: a
/// Hermes Desktop group chat's computer, or a room over Links' people
/// (`RoomTileBadge.linked`).
struct RoomTileBadge: ViewModifier {
    let systemImage: String
    var shown = true

    /// A room with other people's agents in it, yours or theirs.
    static let linked = "person.2.fill"

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if shown {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color(.secondarySystemBackground)))
                    .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                    .offset(x: 4, y: 4)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Where Bots Home's faces and the room being started sit, so a bot that
/// joins the room can fly from its portrait into the room's icon.
struct BotsHomeAnchorKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }

    static let newRoom = "room:new"
    static func bot(_ name: String) -> String { "bot:" + name.lowercased() }
}

/// The room being started, among the rooms: its bots' faces overlapping as
/// a room's icon does, in a dashed gold ring, under the name typed for it.
/// A bot dropped on it joins; a tap goes to its name in the bar. Faces still flying in from their portraits aren't drawn
/// yet, so each arrives.
struct NewRoomPortrait: View {
    let bots: [BotProfile]
    /// Bots whose faces are still on their way.
    let flying: Set<String>
    /// The name typed in the bar, or "New room".
    let name: String
    /// Its bots' names, for VoiceOver.
    let members: String
    let onTap: () -> Void
    /// Whether the dragged bot can join: never a hidden bot, one already
    /// in, or one past the room's limit. Without it the tile never swells.
    let canJoin: (String) -> Bool
    let onDrop: (String) -> Bool
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTargeted = false

    var body: some View {
        Button {
            onTap()
        } label: {
            BotRoomPortraitLabel(title: name, highlighted: true, dashed: true) { size in
                faces(size)
                    .anchorPreference(key: BotsHomeAnchorKey.self, value: .bounds) { [BotsHomeAnchorKey.newRoom: $0] }
                    .scaleEffect(isTargeted && !reduceMotion ? 1.12 : 1)
            }
        }
        .buttonStyle(PressableButtonStyle())
        .onDrop(of: [UTType.text], delegate: LiftedBotDrop(
            entered: {
                let joins = BotDragPayload.lifted.map(canJoin) == true
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { isTargeted = joins }
            },
            exited: {
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { isTargeted = false }
            },
            perform: onDrop
        ))
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: members))
        .accessibilityHint(Text(AppLocalization.string("Names the room in the bar below.", table: .bots)))
        .accessibilityIdentifier("bots.newRoom.tile")
    }

    private func faces(_ size: CGFloat) -> some View {
        let shown = Array(bots.prefix(3))
        let spots = GroupRoomIcon.layout(count: shown.count)
        return ZStack {
            // Brighter under a bot that can join, Reduce Motion too.
            BotFaceShape().fill(Color.conduitAccent.opacity(isTargeted ? 0.30 : 0.10))
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, bot in
                let spot = spots[index]
                BotAvatarView(
                    name: bot.name,
                    label: bot.displayLabel,
                    colorString: bot.shownColor,
                    image: appState.botAvatarImage(for: bot),
                    size: size * spot.diameter,
                    face: bot.faceLook
                )
                .overlay {
                    if shown.count > 1 {
                        BotFaceShape().strokeBorder(Color.conduitBackgroundColor, lineWidth: max(1, size * 0.03))
                    }
                }
                .offset(x: size * spot.x, y: size * spot.y)
                .opacity(flying.contains(bot.name.lowercased()) ? 0 : 1)
            }
        }
        .frame(width: size, height: size)
    }

    /// Where the face of the bot at `index` of `count` lands in the icon
    /// at `rect`: its center and diameter. Past the third it sinks into the
    /// middle, as the icon shows three.
    static func slot(index: Int, count: Int, in rect: CGRect) -> (center: CGPoint, diameter: CGFloat) {
        let spots = GroupRoomIcon.layout(count: min(count, 3))
        guard index < spots.count else {
            return (CGPoint(x: rect.midX, y: rect.midY), rect.width * 0.3)
        }
        let spot = spots[index]
        return (CGPoint(x: rect.midX + rect.width * spot.x, y: rect.midY + rect.height * spot.y),
                rect.width * spot.diameter)
    }
}

/// A face on its way from a portrait into the room being started.
struct BotRoomFlight: Identifiable, Equatable {
    let id = UUID()
    /// The bot's name, lowercased.
    let name: String
    var landed = false

    /// Quick and a little playful: the faces shrink as they go and settle
    /// with a small bounce.
    static let motion = Animation.spring(duration: 0.5, bounce: 0.28)
}

/// While Bots Home shows, asks which group rooms talk every
/// `BotsTalkingRoomsReader.every` (AppState.refreshTalkingRooms), for the
/// live rooms and the portraits' "In <room>" pills.
struct BotsTalkingRoomsReader: ViewModifier {
    static let every: Duration = .seconds(12)
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2Shell) private var shell
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        // Under a sheet too: the pills still say where each bot talks.
        let shown = shell.isTabActive && !shell.isRootCovered && scenePhase == .active
        content.task(id: "\(shown)\u{1F}\(appState.isConnected)\u{1F}\(appState.groupRoomsListed)") {
            guard shown else { return }
            // A chat changing meanwhile reads the bots' unread dots again (issue 4349).
            appState.botsHomeShowings += 1
            defer {
                appState.botsHomeShowings -= 1
                // Shown again, it catches up at once.
                appState.botsHomeUnreadReadAt = nil
            }
            await updates.settled()
            while !Task.isCancelled {
                await appState.refreshTalkingRoomsIfDue(every: Self.every)
                // The other combined dashboards' rooms, on their own runtimes.
                await appState.refreshCombinedRoomTilesIfDue(every: Self.every)
                // Rooms past the talking read and other dashboards' bots, for the dots.
                await appState.refreshBotsHomeUnreadIfDue()
                try? await Task.sleep(for: Self.every)
            }
        }
    }
}

/// A live room's dot: it breathes while the room talks and Bots Home shows.
struct BotsLiveDot: View {
    let animates: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !animates)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let pulse = animates ? CGFloat(1 - cos(t / 1.4 * 2 * .pi)) / 2 : 0
            Circle()
                .fill(Color.conduitAccent)
                .frame(width: 7, height: 7)
                .opacity(0.55 + 0.45 * Double(pulse))
                .scaleEffect(1 + 0.25 * pulse)
        }
        .accessibilityHidden(true)
    }
}

/// How large the grid's faces are, and how many go across a phone, for
/// the bots it shows (Eric, 2026-11-19, 1b): up to four large, two across;
/// from five, an even four-column grid (issue 3845, option A, Eric
/// 2026-12-03), a little smaller past twelve.
struct BotPortraitStep: Equatable {
    let columns: Int
    let portrait: CGFloat

    static func of(count: Int) -> BotPortraitStep {
        switch count {
        case ...4: return BotPortraitStep(columns: 2, portrait: 112)
        case ...12: return BotPortraitStep(columns: 4, portrait: 64)
        default: return BotPortraitStep(columns: 4, portrait: 60)
        }
    }
}

/// Bots Home's pinned bots in a band of their own over the rest, as
/// Messages pins its contacts (issue 3728): a row headed Pinned on the same
/// four columns as All bots under it, its faces a little larger, with no
/// card round them (issue 3845: the card held two or three faces in a lot
/// of empty space). With none pinned, or every one, there's no band and the
/// grid is as it was. The pinned bots keep coming first in the one order
/// (#1742), so the band changes only their size and place, never the
/// order, a drag or a merge.
enum BotsHomePinnedBand {
    /// The band's faces: four across a phone, as the rest.
    static let step = BotPortraitStep(columns: 4, portrait: 68)
    /// The rest under it, a little smaller than the band's at any count.
    static let restStep = BotPortraitStep(columns: 4, portrait: 60)

    /// The pinned items and the rest, each in `items`' order; nil when
    /// there's no band (none pinned, or all of them).
    static func split<Item>(_ items: [Item], isPinned: (Item) -> Bool) -> (pinned: [Item], rest: [Item])? {
        let pinned = items.filter(isPinned)
        guard !pinned.isEmpty, pinned.count < items.count else { return nil }
        return (pinned, items.filter { !isPinned($0) })
    }

    /// VoiceOver's Move Earlier or Later target: the bot `step` places from
    /// `key` in the grid's own `line`, nil at either end or when it isn't
    /// drawn there.
    static func neighbour(of key: String, by step: Int, in line: [String]) -> String? {
        guard let index = line.firstIndex(of: key), line.indices.contains(index + step) else { return nil }
        return line[index + step]
    }
}

/// Pinned's, All bots' and Group Chats' label on Bots Home: small capitals,
/// so the sections read apart without cards (issue 3845).
struct BotsHomeBandLabel: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .scaledFont(.caption.weight(.semibold))
            .textCase(.uppercase)
            .kerning(0.6)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct BotPortraitSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat = 72
}

extension EnvironmentValues {
    /// The face at the default Text Size the grid around a portrait picked
    /// (BotPortraitStep); 72 outside one.
    var botPortraitSize: CGFloat {
        get { self[BotPortraitSizeKey.self] }
        set { self[BotPortraitSizeKey.self] = newValue }
    }
}

/// The bots as a grid of portraits, sized by how many there are
/// (BotPortraitStep): its columns on a phone; as many as fit at about the
/// same size on a wider column, and two at the largest Text Sizes, where a
/// name needs the room.
struct BotPortraitGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    /// A portrait dropped past the last one.
    var onDropAtEnd: ((String) -> Void)?
    /// How many bots the size is chosen for: under category headings, all
    /// of Bots Home's, so every heading's faces are one size.
    var sizedFor: Int?
    /// A size chosen by the caller instead (BotsHomePinnedBand's).
    var step: BotPortraitStep?
    /// Whether a portrait moved glides there. Not while a search narrows
    /// the grid: nothing lifts or moves then (#3484).
    var moves = true
    @ViewBuilder let cell: (Item) -> Cell
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Any kind of cell: Bots Home's mixed grid of a combined group's bots
    /// (CombinedBotsHomeItem).
    init(
        items: [Item],
        onDropAtEnd: ((String) -> Void)? = nil,
        sizedFor: Int? = nil,
        step: BotPortraitStep? = nil,
        moves: Bool = true,
        @ViewBuilder cell: @escaping (Item) -> Cell
    ) {
        self.items = items
        self.onDropAtEnd = onDropAtEnd
        self.sizedFor = sizedFor
        self.step = step
        self.moves = moves
        self.cell = cell
    }

    var body: some View {
        let step = self.step ?? BotPortraitStep.of(count: sizedFor ?? items.count)
        let columns: [GridItem] = if typeSize.isAccessibilitySize {
            [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        } else if sizeClass == .compact {
            Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: step.columns)
        } else {
            [GridItem(.adaptive(minimum: step.portrait + 28, maximum: step.portrait + 78), spacing: 10, alignment: .top)]
        }
        LazyVGrid(columns: columns, alignment: .center, spacing: 18) {
            ForEach(items) { item in
                cell(item)
            }
        }
        // A portrait moved (a drag, Reorder Bots, another device's order)
        // glides to its new place; a bot never moves for being busy.
        .reorderMotion(items.map(\.id), reduceMotion: reduceMotion, holds: !moves)
        // At accessibility sizes two columns hold faces grown from 72 (about
        // 115 pt); a larger step would spill into the next column.
        .environment(\.botPortraitSize, typeSize.isAccessibilitySize ? 72 : step.portrait)
        .padding(.top, 14)
        .padding(.bottom, 4)
        // A drop between or after the portraits, not on one: the end. A
        // grid with no end to drop at (the hidden bots) takes no drop, so
        // it never offers a move it would refuse.
        .onDrop(of: onDropAtEnd == nil ? [] : [UTType.text], delegate: LiftedBotDrop { dragged in
            guard let onDropAtEnd else { return false }
            onDropAtEnd(dragged)
            return true
        })
    }
}

extension BotPortraitGrid where Item == BotProfile {
    init(
        bots: [BotProfile],
        onDropAtEnd: ((String) -> Void)? = nil,
        sizedFor: Int? = nil,
        step: BotPortraitStep? = nil,
        moves: Bool = true,
        @ViewBuilder cell: @escaping (BotProfile) -> Cell
    ) {
        self.init(items: bots, onDropAtEnd: onDropAtEnd, sizedFor: sizedFor, step: step, moves: moves, cell: cell)
    }
}

/// Where Bots Home is in starting a room.
enum BotPortraitRoom: Equatable {
    /// No room being started.
    case off
    /// One is: this bot is in it, or could be added.
    case member
    case notMember

    /// What a portrait's tap does while a room is being started, for
    /// VoiceOver; nil when none is (each portrait says its own).
    var hint: String? {
        switch self {
        case .off: return nil
        case .member: return AppLocalization.string("Takes this bot out of the new room.", table: .bots)
        case .notMember: return AppLocalization.string("Adds this bot to the new room.", table: .bots)
        }
    }

    /// The part of a portrait's VoiceOver value that says it's in the room.
    var valuePart: String? {
        self == .member ? AppLocalization.string("In the new room", table: .bots) : nil
    }
}

/// Bots Home's one tip (Eric, 2026-11-06, #1850): touch and hold a bot for
/// its menu, drag it to move it, hold it over another to start a room.
/// Shown once, under the bots, when there are two or more; it goes for good
/// when it's closed, a bot is dragged, Reorder Bots opens or a room is begun.
struct BotsHomeGesturesTip: Tip {
    /// Bots Home shows two or more bots, so there's something to arrange.
    @Parameter static var hasBotsToArrange: Bool = false

    var title: Text { Text(AppLocalization.string("Arrange your bots", table: .bots)) }

    var message: Text? {
        // A Mac has no touch and hold: its menu is a right-click.
        Text(ProcessInfo.processInfo.isiOSAppOnMac
             ? AppLocalization.string("Right-click a bot for its menu. Drag it to move it, or hold it over another bot to start a room.", table: .bots)
             : AppLocalization.string("Touch and hold a bot for its menu. Drag it to move it, or hold it over another bot to start a room.", table: .bots))
    }

    var image: Image? { Image(systemName: "hand.draw") }

    var rules: [Rule] {
        [#Rule(Self.$hasBotsToArrange) { $0 == true }]
    }

    /// UI tests and the App Store screenshots run without tips, and without
    /// the inline hints that do a tip's job (the empty Group Chats' line),
    /// so what they find stays put.
    static var hiddenForTesting: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["CONDUIT_UITEST"] == "1" || environment["CONDUIT_HIDE_TIPS"] == "1"
    }

    /// The person has used what the tip shows.
    static func learned() {
        BotsHomeGesturesTip().invalidate(reason: .actionPerformed)
    }
}

/// A portrait picked up by a touch and hold that moves: dropped on another
/// it moves before it, past the last one to the end, and held over one's
/// face it starts a room with it. The payload names the bot, marked, so text dragged in from another
/// app is never taken for one.
struct BotPortraitDrag<Preview: View>: ViewModifier {
    let name: String
    let enabled: Bool
    @ViewBuilder let preview: () -> Preview

    func body(content: Content) -> some View {
        if enabled {
            // onDrag, not draggable: its closure runs as the drag starts,
            // so the portraits can tell which bot is lifted.
            content.onDrag {
                BotsHomeGesturesTip.learned()
                return BotDragPayload.lift(name)
            } preview: {
                preview()
            }
        } else {
            content
        }
    }
}

/// Where a bot's portrait can land: on another bot, the grid's end, or the
/// room being started. It proposes a move, where a plain drop destination
/// proposes a copy, so the bot in hand showed a + from the moment it was
/// lifted (Eric, 2026-11-06). A dragged room passes by, and text only lands
/// when it carries a portrait's mark.
struct LiftedBotDrop: DropDelegate {
    var entered: () -> Void = {}
    var exited: () -> Void = {}
    /// Where the bot in hand is as it moves: documented to be in the drop
    /// target's own space; a portrait cell checks (BotDragPayload.cellPoint).
    var updated: (CGPoint) -> Void = { _ in }
    let perform: (String) -> Bool

    /// A portrait in hand, or, should the drag have let go of the name it
    /// set as it began, any text, read for a portrait's mark as it lands.
    /// Never a room's tile.
    func validateDrop(info: DropInfo) -> Bool {
        guard RoomDragPayload.lifted == nil else { return false }
        return BotDragPayload.lifted != nil || info.hasItemsConforming(to: [UTType.text])
    }

    func dropEntered(info: DropInfo) { entered() }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        BotDragPayload.seen()
        RoomDragPayload.seen()
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        updated(info.location)
        // A move only for our own portrait: text from elsewhere is a copy,
        // so its source never deletes what this may not take.
        return DropProposal(operation: BotDragPayload.lifted != nil ? .move : .copy)
    }

    func dropExited(info: DropInfo) { exited() }

    func performDrop(info: DropInfo) -> Bool {
        if BotDragPayload.isLive, let dragged = BotDragPayload.lifted {
            BotDragPayload.lifted = nil
            // The target reads its own hover state first (a merge), then
            // ends it.
            let landed = perform(dragged)
            exited()
            return landed
        }
        // Past its item, the portrait in hand is only a guess: read the
        // drop's own text (a portrait's carries its mark).
        BotDragPayload.lifted = nil
        exited()
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        let perform = perform
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let dragged = BotDragPayload.botName(from: text) else { return }
            DispatchQueue.main.async { _ = perform(dragged) }
        }
        return true
    }
}

/// A bot's cell on Bots Home, the space its drop reports locations in.
enum BotPortraitCellSpace {
    static let name = "botPortraitCell"
}

/// What a dragged portrait carries.
enum BotDragPayload {
    /// How long a dragged bot stays over another's face before letting go
    /// starts a room instead of moving it (as making a folder on the Home
    /// Screen).
    static var mergeDwell: Duration { .milliseconds(500) }
    /// How long a portrait or room tile in hand waits over another before
    /// taking its place, so one carried past on the way elsewhere moves
    /// nothing (the Home Screen's pause); shorter than `mergeDwell`.
    static var slideDwell: Duration { .milliseconds(300) }

    /// How far the bot in hand may drift and still count as held still over
    /// a face: a move further starts the dwell again, so a bot carried
    /// across faces to reorder never swells one (Eric, 2026-11-06: reordering
    /// kept starting rooms instead).
    static let mergeStillness: CGFloat = 12

    /// How far past a face's edge, above and beside it, a hold still
    /// starts a room: a bot carried in slows down before it gets to the
    /// face, and held there it would otherwise take the face's place and
    /// slide it away (Eric, 2026-11-06, TestFlight: holding over a face
    /// never started a room).
    static let mergeMargin: CGFloat = 14

    /// Where a merge needs the bot held: the face and a ring around it, not
    /// the gaps between cells or the name under the face, where it moves.
    static func mergeZone(face: CGRect) -> CGRect {
        CGRect(x: face.minX - mergeMargin, y: face.minY - mergeMargin,
               width: face.width + mergeMargin * 2, height: face.height + mergeMargin)
    }

    /// A drop's location in the cell's own space. `DropInfo.location` is
    /// documented to be in the drop view's space, but holding a bot over a
    /// face never swelled it on a phone (Eric, 2026-11-06, TestFlight), which
    /// is what a location in the window's space would do. A drop target only
    /// hears hovers over itself, so a point outside the cell's own bounds that
    /// lies in its frame in the window shows the locations come in the
    /// window's space; from then on every one is read that way, even one that
    /// would also fit the cell's own bounds (a first-row cell near the
    /// window's corner). Until then a point inside them is taken as documented.
    static func cellPoint(_ location: CGPoint, cellInWindow: CGRect) -> CGPoint {
        cellPoint(location, cellInWindow: cellInWindow, windowSpace: &locationsInWindowSpace)
    }

    /// Whether a drop location has shown it came in the window's space.
    static var locationsInWindowSpace = false

    static func cellPoint(_ location: CGPoint, cellInWindow: CGRect, windowSpace: inout Bool) -> CGPoint {
        guard cellInWindow.size != .zero, cellInWindow.contains(location) else { return location }
        if !windowSpace {
            if CGRect(origin: .zero, size: cellInWindow.size).contains(location) { return location }
            windowSpace = true
        }
        return CGPoint(x: location.x - cellInWindow.minX, y: location.y - cellInWindow.minY)
    }

    /// Whether the hover at `location` keeps the dwell that began at
    /// `anchor` going.
    static func staysStill(_ location: CGPoint, from anchor: CGPoint) -> Bool {
        hypot(location.x - anchor.x, location.y - anchor.y) <= mergeStillness
    }

    /// How long after a merge-ready hover ends its drop still merges: the
    /// hover ends as the drop begins, before the drop is handed over.
    static let mergeDropGrace: TimeInterval = 1

    /// Whether a drop merges: the face is still swollen, or it was until
    /// the drop ended the hover a moment ago.
    static func dropMerges(mergeReady: Bool, endedAt: Date?, now: Date = Date()) -> Bool {
        if mergeReady { return true }
        guard let endedAt else { return false }
        return now.timeIntervalSince(endedAt) < mergeDropGrace
    }

    /// Whether a drop on a portrait does anything: a bot that already slid
    /// into its place stays there (dropped again it would move back), but
    /// one held still for a room since still starts it.
    static func dropActs(placed: Bool, merges: Bool) -> Bool {
        !placed || merges
    }

    static let prefix = "conduit-bot:"

    /// The bot whose portrait is being dragged, set as its drag starts.
    /// It counts while the drag's item provider lives, or a drop target saw
    /// it within `liftedGrace` (`seen()`): the system can let go of the
    /// provider before the drag ends (Eric, 2026-11-06: a + came back now
    /// and then). A drop trusts it only while the provider lives
    /// (`isLive`), so a cancelled drag leaves no name for a later drag from
    /// another app to borrow.
    static var lifted: String? {
        get { lifted(at: Date()) }
        set {
            liftedName = newValue
            liftedSeenAt = Date()
            if newValue == nil { liftedProvider = nil }
        }
    }
    private static var liftedName: String?
    private static weak var liftedProvider: NSItemProvider?
    private static var liftedSeenAt = Date.distantPast

    /// How long a drag no drop target has seen still counts as in hand once
    /// its provider is gone; a cancelled drag is forgotten after it.
    static let liftedGrace: TimeInterval = 3

    static func lifted(at now: Date) -> String? {
        guard let liftedName else { return nil }
        if liftedProvider != nil { return liftedName }
        return now.timeIntervalSince(liftedSeenAt) < liftedGrace ? liftedName : nil
    }

    /// A drop target saw the drag in hand: it still counts for a while.
    static func seen(at now: Date = Date()) {
        if lifted(at: now) != nil { liftedSeenAt = now }
    }

    /// Whether the drag that set `lifted` still holds its item. Only then
    /// is a drop surely that portrait; a drop within the grace alone is
    /// read from its own text, so a foreign drop never borrows the name.
    static var isLive: Bool { liftedName != nil && liftedProvider != nil }

    /// Starts a portrait's drag: its item, and the name the portraits read.
    static func lift(_ name: String) -> NSItemProvider {
        // A bot in hand isn't a room, whatever an earlier room drag left.
        RoomDragPayload.lifted = nil
        let provider = NSItemProvider(object: payload(for: name) as NSString)
        liftedName = name
        liftedSeenAt = Date()
        liftedProvider = provider
        return provider
    }

    static func payload(for name: String) -> String { prefix + name }

    static func botName(from payload: String) -> String? {
        guard payload.hasPrefix(prefix) else { return nil }
        let name = String(payload.dropFirst(prefix.count))
        return name.isEmpty ? nil : name
    }
}

extension PetPose {
    /// A bot's pet's pose for what its Bots Home status says (grid and list):
    /// a reply on a thinking step reviews and one waiting on the person
    /// waits, as the chat's working line poses them.
    init(_ status: BotPortraitStatus) {
        switch status {
        case .needsYou, .waitingOn, .waiting: self = .waiting
        case .replying(let step) where ConduitOrb.waitsOnPerson(step): self = .waiting
        case .replying(let step) where step?.phase == .thinking: self = .review
        case .working, .agents, .helping, .replying, .inRooms: self = .run
        case .idle: self = .idle
        }
    }
}

/// What a bot's status line on Bots Home says: what needs the user first,
/// then what's working, else nothing. It never names the policy: that's a
/// setting, in Edit Bot.
enum BotPortraitStatus: Equatable {
    case needsYou(Int)
    /// Answering another bot's ask (an open ask_in), by that bot's name.
    case helping(String)
    case working(Int)
    /// Workstreams that only wait on their own jobs, none at work (Eric,
    /// 2026-12-26: a wait never reads as working).
    case waiting(Int)
    /// Background agents the Bot Chat itself started, still running: its
    /// workstreams are off, or it does the work itself (app issue 2206).
    case agents(Int)
    /// Talking in group rooms now (their driver works), by room name,
    /// talked in last first.
    case inRooms([String])
    /// Its own ask to another bot is unanswered (an ask_out waiting).
    case waitingOn(String)
    /// A chat of its replying, its Bot Chat's own turn included: not a
    /// workstream, so it never says "working" (Eric, 2026-11-16: the
    /// coordinator talking read as a workstream running). It says the step
    /// one is on when the plugin notes steps (BotLiveStep, Eric 2026-11-26).
    case replying(BotLiveStep? = nil)
    case idle

    /// What needs the user first, then helping another bot, its own work,
    /// the Bot Chat's own background agents, talking in a room, its chats'
    /// running turns, and waiting on another bot. `rooms`: the talking
    /// rooms it's in, which show without the plugin's workstreams too. The
    /// Bot Chat's agents show with its workstreams off too: then it's the
    /// one delegating. `chats`: what its chats do (its profile's live
    /// registry and the plugin's waits, its workstreams left out), which
    /// show without the workstreams too: a chat waiting on the user counts
    /// as needing them, and running chats add to its work, after its rooms
    /// when nothing else works (a room's own turns run in the bot's chats).
    static func of(_ snapshot: BotWorkSnapshot?, talkingIn rooms: [String] = [], chats: BotLiveChats? = nil) -> BotPortraitStatus {
        let quiet: BotPortraitStatus = rooms.isEmpty ? .idle : .inRooms(rooms)
        let chats = chats ?? BotLiveChats()
        let work = snapshot?.isOn == true ? snapshot : nil
        let needsYou = (work?.needsYouCount ?? 0) + chats.waiting
        if needsYou > 0 { return .needsYou(needsYou) }
        if let ask = work?.items.first(where: {
            $0.kind == .askIn && !$0.isClosed && ["starting", "running"].contains($0.status) && !$0.otherBot.isEmpty
        }) {
            return .helping(ask.otherBot)
        }
        // Its workstreams only: its chats replying aren't work running.
        if let work, work.workingCount > 0 { return .working(work.workingCount) }
        let agents = snapshot?.botChatAgentCount ?? 0
        if agents > 0 { return .agents(agents) }
        if !rooms.isEmpty { return quiet }
        if chats.working > 0 { return .replying(chats.step) }
        guard let snapshot = work else { return quiet }
        if snapshot.waitingCount > 0 { return .waiting(snapshot.waitingCount) }
        if let ask = snapshot.items.first(where: {
            $0.kind == .askOut && !$0.isClosed && $0.status == "waiting" && !$0.otherBot.isEmpty
        }) {
            return .waitingOn(ask.otherBot)
        }
        return quiet
    }

    /// The other bot of a hand-off, by the name it had when it asked.
    var otherBot: String? {
        switch self {
        case .helping(let name), .waitingOn(let name): return name
        default: return nil
        }
    }

    /// That bot among `bots`, by its name or the profile's; nil once it's
    /// renamed or gone.
    func otherBot(in bots: [BotProfile]) -> BotProfile? {
        guard let name = otherBot else { return nil }
        return bots.first { $0.displayLabel == name || $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    var title: String {
        switch self {
        case .needsYou(let count): return AppLocalization.string("\(count) needs you", table: .bots)
        case .helping(let name): return AppLocalization.string("Helping \(name)", table: .bots)
        case .working(let count): return AppLocalization.string("\(count) working", table: .bots)
        case .waiting(let count): return AppLocalization.string("\(count) waiting", table: .bots)
        case .agents(let count): return AppLocalization.string("\(count) agents running", table: .bots)
        case .inRooms(let rooms) where rooms.count == 1: return AppLocalization.string("In \(rooms[0])")
        case .inRooms(let rooms): return AppLocalization.string("In \(rooms.count) rooms", table: .bots)
        case .waitingOn(let name): return AppLocalization.string("Waiting on \(name)", table: .bots)
        case .replying(let step): return step?.title ?? AppLocalization.string("Replying", table: .bots)
        // Idle says nothing: the portrait's still ring says it.
        case .idle: return ""
        }
    }

    var tint: Color {
        switch self {
        case .needsYou: return .orange
        // Running work is blue, as on its work cards (Eric 2026-11-20, design D).
        // A bot at work is the working blue, as its orb is; gold is for
        // buttons (docs/design/animation-libraries.md, Eric 2026-11-29).
        case .working, .replying: return .blue
        case .helping, .agents, .inRooms: return .conduitAccent
        case .waitingOn, .waiting, .idle: return .secondary
        }
    }

    /// The orb a bot at work shows in place of a symbol: what its live
    /// reply is doing, else working.
    var orb: OrbState? {
        switch self {
        case .working: return .working
        // Its reply waits on the person: the symbol, not a bot at work.
        case .replying(let step) where ConduitOrb.waitsOnPerson(step): return nil
        case .replying(let step): return step.map { ConduitOrb.state(for: $0) } ?? .composing
        default: return nil
        }
    }

    /// The pill's symbol; working and replying draw `orb` instead, unless
    /// the reply waits on the person.
    var symbol: String? {
        switch self {
        case .needsYou: return "exclamationmark.circle.fill"
        case .helping: return "arrowshape.turn.up.left.fill"
        case .agents: return "person.2.fill"
        case .inRooms: return "bubble.left.and.bubble.right.fill"
        case .waitingOn, .waiting: return "hourglass"
        case .replying(let step) where ConduitOrb.waitsOnPerson(step): return "ellipsis.bubble.fill"
        case .working, .replying, .idle: return nil
        }
    }
}

/// One bot on Bots Home: its portrait in its own color, its whole name and
/// its status. The portrait and name open the Bot Chat; the status pill
/// opens the overview when it says something (a tap on "Needs you" goes to
/// what needs the user). Idle shows nothing there. A long press has the
/// Bots list's row menu, Info (the overview) first (issue 3845).
struct BotPortraitCell<MenuContent: View>: View {
    let bot: BotProfile
    @ObservedObject var work: BotWorkStore
    let menu: MenuContent
    let onOverview: () -> Void
    /// A room being started on Bots Home: whether this bot is in it.
    /// While one is, a tap on a portrait adds or takes out its bot instead
    /// of opening its chat.
    var room: BotPortraitRoom = .off
    /// Another bot dropped on this one: `merge` when it was held over the
    /// face long enough to start (or join) a room, else it takes this
    /// one's place.
    var onDrop: ((_ dragged: String, _ merge: Bool) -> Void)?
    /// Whether the bot being dragged can start a room with this one: never
    /// with itself, nor when either is hidden or rooms can't start here.
    /// Without it the face never swells, and a drop only moves.
    var canMerge: ((_ dragged: String) -> Bool)?
    /// A bot held over this one a moment, off its face and the ring around
    /// it (or anywhere, when they can't make a room): it takes this one's place
    /// while still in hand.
    var onSlide: ((_ dragged: String) -> Void)?
    var onToggleRoom: (() -> Void)?
    /// What waits on the user in each profile's chats (Needs you), which
    /// the status counts.
    @ObservedObject var needsYou: NeedsYouStore
    /// The face at the default Text Size: the grid's step when nil
    /// (BotPortraitStep), larger when Bots Home has only one or two bots
    /// (BotsHomeFew), with a larger name.
    var fixedPortraitSize: CGFloat?
    /// In a combined group's mixed grid, the dashboard whose bot this is:
    /// every portrait there carries its badge, this dashboard's too.
    var dashboardBadge: UUID?
    /// In the mixed grid, VoiceOver's way to arrange it (a drag there has
    /// no accessible form, and Reorder Bots arranges this dashboard only).
    var onMoveEarlier: (() -> Void)?
    var onMoveLater: (() -> Void)?
    /// Bots Home's held updates (`V2ShownUpdates`): hidden or covered,
    /// it doesn't redraw on AppState's publishes (audit 1722).
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.v2OpenBeside) private var openBeside
    @Environment(\.v2Shell) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.botPortraitSize) private var gridPortraitSize
    private var portraitSize: CGFloat { fixedPortraitSize ?? gridPortraitSize }
    /// A dragged bot is over this one; `mergeReady` once it has been held
    /// still over the face (or just beside it) for half a second
    /// (BotDragPayload.mergeDwell, mergeStillness, mergeZone).
    @State private var isTargeted = false
    @State private var mergeReady = false
    /// The wait before the bot in hand takes this one's place.
    @State private var slide: Task<Void, Never>?
    /// The bot in hand already took this one's place: let go here, it
    /// stays where it went rather than moving again.
    @State private var placed = false
    /// Where the bot in hand was when the slide's wait began: carried on
    /// further, the wait starts again, so passing over on the way to a
    /// face never slides it away (Eric, 2026-11-06).
    @State private var slideAnchor: CGPoint?
    /// When a merge-ready hover ended. A drop ends the hover before it
    /// lands, so the drop reads this rather than `mergeReady`, which has
    /// already gone (Eric 2026-11-04: dropping a bot on another never
    /// started a room).
    @State private var mergeReadyEndedAt: Date?
    @State private var dwell: Task<Void, Never>?
    /// Where the dwell over the face began; a move away starts it again.
    @State private var dwellAnchor: CGPoint?
    /// The face, in the cell's own space (where a drop's location is).
    @State private var faceFrame: CGRect = .zero
    /// The cell's frame in the window, to read a drop's location in
    /// (BotDragPayload.cellPoint).
    @State private var cellInWindow: CGRect = .zero
    @Environment(\.scenePhase) private var scenePhase
    /// Low Power Mode as it changes, so the motion stops when it turns on.
    @ObservedObject private var devicePower = DevicePowerState.shared
    @Environment(\.botsHomeCovered) private var covered
    /// When the bot last finished something (its ready count went up),
    /// for the ripple; nil once it has settled.
    @State private var finishedAt: Date?
    @State private var finishPending = false

    /// Without the plugin's workstreams, nothing to show, even if a read
    /// from before is still kept (the overview hides Work then too).
    private var status: BotPortraitStatus {
        let snapshot = appState.servesBotWorkstreams ? work.snapshot(bot.name) : nil
        return .of(snapshot,
                   talkingIn: appState.talkingRooms(of: bot.name).map(\.name),
                   chats: appState.botLiveChats(bot.name, leavingOut: snapshot?.knownSessionIDs ?? []))
    }

    /// The pill's tap: a wait in the bot's chats, when none of its
    /// workstreams waits, opens that chat at its card, as Needs you does;
    /// anything else opens the overview, where its work is.
    private func statusTapped(_ status: BotPortraitStatus) {
        if let wait = chatWaitThePillOpens(status) {
            appState.openNeedsYou(wait)
            return
        }
        onOverview()
    }

    /// The wait in the bot's chats its "needs you" opens: only when none
    /// of its workstreams waits, whose list the overview shows.
    private func chatWaitThePillOpens(_ status: BotPortraitStatus) -> NeedsYouItem? {
        guard case .needsYou = status else { return nil }
        // As the status counts them: a bot whose work is off has none.
        let snapshot = appState.servesBotWorkstreams ? work.snapshot(bot.name) : nil
        guard (snapshot?.isOn == true ? snapshot?.needsYouCount ?? 0 : 0) == 0 else { return nil }
        return appState.newestBotChatWait(bot.name, leavingOut: snapshot?.knownSessionIDs ?? [])
    }

    private var color: Color { appState.botColor(bot) }

    /// Beside its open Bot Chat on a split window.
    private var selection: V2RowSelection {
        .chat(isActive: appState.activeBotChatProfile == bot.name, beside: openBeside, faintAlone: false)
    }

    var body: some View {
        let status = status
        VStack(spacing: 2) {
            Button(action: tapped) {
                portrait(status)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .contextMenu { menu }
            // The status sits on the face's lower edge, so a still bot
            // keeps no empty line under its name (Eric, 2026-11-19, 1b).
            .overlay(alignment: .bottom) {
                if !typeSize.isAccessibilitySize { statusLine(status, onFace: true) }
            }
            .padding(.bottom, typeSize.isAccessibilitySize ? 0 : 10)
            .modifier(BotPortraitDrag(name: bot.name, enabled: onDrop != nil) {
                // A drag preview is drawn outside the view's environment:
                // without AppState handed in, a long press crashed as the
                // lift began (build 248).
                BotMonogramView(bot: bot, size: 64)
                    .environmentObject(appState)
            })
            .accessibilityLabel(Text(bot.displayLabel))
            .accessibilityValue(Text(accessibilityValue(status)))
            .accessibilityHint(Text(portraitHint))
            .accessibilityAction(named: Text(BotStatusPill.overviewTitle)) { onOverview() }
            // The pill is hidden from VoiceOver: a wait in the bot's chats
            // that it opens gets its own action, beside Overview.
            .accessibilityActions {
                if let wait = chatWaitThePillOpens(status) {
                    Button(AppLocalization.string("Needs you")) { appState.openNeedsYou(wait) }
                }
                if let onMoveEarlier {
                    Button(AppLocalization.string("Move Earlier"), action: onMoveEarlier)
                }
                if let onMoveLater {
                    Button(AppLocalization.string("Move Later"), action: onMoveLater)
                }
            }
            .v2SelectedTrait(selection)

            // The whole name, on up to two lines: no ⓘ beside it takes its
            // width, so "Research-assistant" shows in full (issue 3845; Info
            // is in the touch and hold menu).
            Button(action: tapped) {
                BotPortraitName(text: bot.displayLabel, large: portraitSize > 100)
            }
            .buttonStyle(PressableButtonStyle())
            .contextMenu { menu }
            // The portrait says it, name and all.
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)

            // At accessibility sizes the pill outgrows the face: it keeps
            // its line under the name.
            if typeSize.isAccessibilitySize {
                statusLine(status, onFace: false)
            }
        }
        // The whole cell, pill included, takes a dropped bot, so a drop
        // under a face lands there rather than at the end.
        // A move, not a copy, so the bot in hand shows no +; the face it's
        // over swells for a merge instead (LiftedBotDrop).
        .coordinateSpace(name: BotPortraitCellSpace.name)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { cellInWindow = $0 }
        .onDrop(of: [UTType.text], delegate: LiftedBotDrop(
            entered: { if onDrop != nil { beginTargeting() } },
            exited: { if onDrop != nil { endTargeting() } },
            updated: { location in if onDrop != nil { hover(at: location) } }
        ) { dragged in
            guard let onDrop else { return false }
            // Back on its own place: taken here and left where it was.
            guard dragged.caseInsensitiveCompare(bot.name) != .orderedSame else { return true }
            let merge = BotDragPayload.dropMerges(mergeReady: mergeReady, endedAt: mergeReadyEndedAt)
            // It already slid into this one's place: as a move it stays
            // there, but held still since for a room, the room still starts
            // (a slide across pinned bots may have moved nothing).
            if !BotDragPayload.dropActs(placed: placed, merges: merge) {
                endTargeting()
                mergeReadyEndedAt = nil
                return true
            }
            endTargeting()
            // After endTargeting, which stamps it when the hover hadn't
            // ended yet: this drop has used it.
            mergeReadyEndedAt = nil
            onDrop(dragged, merge)
            return true
        })
        // The pill's words: read once each time Bots Home shows or
        // connects, not polled (the Bot Chat and its overview poll).
        // The shell keeps a visited tab mounted, so the tab showing again is
        // part of the key.
        .task(id: "\(bot.name)\u{1F}\(appState.isConnected)\u{1F}\(appState.servesBotWorkstreams)\u{1F}\(shell.isTabActive)") {
            guard shell.isTabActive else { return }
            // Not during a pop's slide: every portrait's read waits for it
            // and they go out together (`V2ShownUpdates.settled`).
            await updates.settled()
            guard !Task.isCancelled else { return }
            await appState.refreshBotWork(profile: bot.name)
        }
        // Counted by a read on one dashboard: the phone's copy of an earlier
        // read catching up, or a switch onto another whose bot of the same
        // name has more ready, isn't a result coming back (Eric, 2026-11-16:
        // opening a far bot flashed another bot's ring).
        .onChange(of: ReadyCount(dashboardID: appState.activeDashboardID, snapshot: work.snapshot(bot.name))) { old, new in
            if old.dashboardID == new.dashboardID, !old.isKept, let was = old.count, let now = new.count, now > was {
                noteFinished()
            }
        }
        .onChange(of: isShown) { _, shown in
            if shown && finishPending { noteFinished() }
        }
    }

    /// The portrait's and the name's tap: the Bot Chat, or, while a room is
    /// being started, in or out of it.
    private func tapped() {
        Haptics.light()
        if room != .off, let onToggleRoom {
            onToggleRoom()
            return
        }
        // This chat grows out of this portrait (BotZoomDestination),
        // unless it opens beside the list, or doesn't open.
        appState.openBotChatFromHome(bot, zooms: openBeside == nil)
    }

    /// What the bot is doing: nothing when idle (its still ring says so);
    /// anything else a pill that opens the overview, where its work is.
    /// `onFace`: on the face's lower edge, centered on it, so a row never
    /// jumps when a bot starts work; else on its own line, in the same
    /// height either way. VoiceOver hears it as the portrait's value, and
    /// its Info action opens the overview.
    @ViewBuilder
    private func statusLine(_ status: BotPortraitStatus, onFace: Bool) -> some View {
        if status == .idle {
            if !onFace {
                Color.clear
                    .frame(width: 1, height: 44)
                    .accessibilityHidden(true)
            }
        } else {
            Button {
                Haptics.light()
                statusTapped(status)
            } label: {
                BotStatusPill(status: status, onFace: onFace, moving: isShown)
            }
            .alignmentGuide(.bottom) { onFace ? $0[VerticalAlignment.center] : $0[.bottom] }
            .buttonStyle(PressableButtonStyle())
            .accessibilityHidden(true)
        }
    }

    private var portraitHint: String {
        room.hint ?? AppLocalization.string("Opens this bot's chat.", table: .bots)
    }

    private func beginTargeting() {
        // Only a portrait being dragged, and not over its own place: text
        // from another app, or a bot over itself, shows nothing.
        guard let lifted = BotDragPayload.lifted,
              lifted.caseInsensitiveCompare(bot.name) != .orderedSame else { return }
        isTargeted = true
        placed = false
        mergeReady = false
        mergeReadyEndedAt = nil
        dwell?.cancel()
        dwellAnchor = nil
    }

    /// The bot in hand moved over this cell, as on the Home Screen: held
    /// still over the face (or just beside it) for `mergeDwell`, it swells for a
    /// room (a folder there); carried on, the dwell starts again and a
    /// swollen face lets go. Off the face and the ring around it, or when the two
    /// can't make a room, it takes this one's place after `slideDwell` and
    /// the others slide aside, while it's still in hand.
    private func hover(at reported: CGPoint) {
        guard isTargeted, let lifted = BotDragPayload.lifted else { return }
        let location = BotDragPayload.cellPoint(reported, cellInWindow: cellInWindow)
        guard canMerge?(lifted) == true, BotDragPayload.mergeZone(face: faceFrame).contains(location) else {
            dwell?.cancel()
            dwell = nil
            dwellAnchor = nil
            if mergeReady {
                // Moved off the face: this drop moves, it doesn't merge.
                mergeReadyEndedAt = nil
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { mergeReady = false }
            }
            beginSlide(lifted, at: location)
            return
        }
        // Over the face: a room, not a move, unless it's
        // carried off again.
        slide?.cancel()
        slide = nil
        slideAnchor = nil
        if let anchor = dwellAnchor, BotDragPayload.staysStill(location, from: anchor) { return }
        if mergeReady {
            // Carried on across a swollen face: it lets go, and a drop now
            // moves until the bot is held still again.
            mergeReadyEndedAt = nil
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { mergeReady = false }
        }
        dwellAnchor = location
        dwell?.cancel()
        dwell = Task { @MainActor in
            try? await Task.sleep(for: BotDragPayload.mergeDwell)
            // The same bot still in hand: a drag that ended unseen never
            // swells a face for a later drop.
            guard !Task.isCancelled, isTargeted, BotDragPayload.lifted == lifted else { return }
            Haptics.medium()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { mergeReady = true }
        }
    }

    /// Starts the wait before `lifted` takes this one's place, held still
    /// (`mergeStillness`) for `slideDwell`: passing over on the way
    /// somewhere, a face included, moves nothing.
    private func beginSlide(_ lifted: String, at location: CGPoint) {
        // Once it has slid here, staying over this one moves nothing more.
        guard !placed, let onSlide else { return }
        // Held still: the wait already running goes on. Carried on: it
        // starts again from here.
        if slide != nil, let anchor = slideAnchor, BotDragPayload.staysStill(location, from: anchor) { return }
        slide?.cancel()
        slideAnchor = location
        slide = Task { @MainActor in
            try? await Task.sleep(for: BotDragPayload.slideDwell)
            guard !Task.isCancelled, isTargeted, BotDragPayload.lifted == lifted else { return }
            slide = nil
            placed = true
            onSlide(lifted)
        }
    }

    private func endTargeting() {
        if mergeReady { mergeReadyEndedAt = Date() }
        dwell?.cancel()
        dwell = nil
        slide?.cancel()
        slide = nil
        slideAnchor = nil
        // `placed` outlives the hover on purpose: a drop ends the hover
        // before it lands, and the drop reads it (beginTargeting clears it).
        dwellAnchor = nil
        isTargeted = false
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { mergeReady = false }
    }

    private func portrait(_ status: BotPortraitStatus) -> some View {
        let ringed = selection == .open || room == .member || mergeReady
        // 72 at the default Text Size (larger with one or two bots); the
        // monogram scales it once, up to accessibility1 (about 115 from 72),
        // so a two-column cell still holds it.
        return BotMonogramView(bot: bot, size: portraitSize, animates: animates, dashboard: dashboardBadge)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            // Where its face flies from when it joins a room being started.
            .anchorPreference(key: BotsHomeAnchorKey.self, value: .bounds) { [BotsHomeAnchorKey.bot(bot.name): $0] }
            // Where a merge's hold counts (BotDragPayload.mergeZone).
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(BotPortraitCellSpace.name)) } action: { faceFrame = $0 }
            .padding(4)
            .modifier(BotZoomSource(name: bot.name))
            .modifier(BotPortraitMotion(
                status: status,
                color: mergeReady ? Color.conduitAccent : color,
                highlighted: ringed,
                animates: animates,
                finishedAt: finishedAt,
                askerColor: askerColor(status)
            ))
            .scaleEffect(mergeReady ? 1.1 : 1)
            .overlay(alignment: .leading) {
                // The bot's pet (petdex), small at the face's leading edge,
                // the one place nothing else sits (the pin, the Needs you
                // badge, the check and the dashboard badge hold the corners;
                // the status pill the lower edge), moving only while the
                // bot works. A far dashboard's bot in a combined grid reads
                // its pet from its own dashboard.
                BotPetMark(profile: bot.name, dashboard: dashboardBadge, pose: PetPose(status), height: max(22, portraitSize * 0.38),
                           moving: animates, besideFace: true)
                    .offset(x: -8)
            }
            .overlay(alignment: .topLeading) {
                // Pinned: first among the bots, as in Hermes Desktop.
                if bot.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color(.secondarySystemBackground)))
                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                        .offset(x: -2, y: -2)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let dashboardBadge, !mergeReady, room != .member {
                    CombinedDashboardBadge(dashboardID: dashboardBadge, size: 22)
                        .offset(x: 2, y: 2)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if mergeReady || room == .member {
                    Image(systemName: mergeReady ? "plus" : "checkmark")
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(.black)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.conduitAccent))
                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                        .offset(x: 2, y: 2)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                if finishedAt != nil, !isNeedsYou(status) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(.black)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.green))
                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                        .offset(x: 2, y: -2)
                        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                // Waiting on another bot: its face on the badge.
                if case .waitingOn = status, finishedAt == nil,
                   let other = status.otherBot(in: appState.shownBotRoster) {
                    BotMonogramView(bot: other, size: 24)
                        .dynamicTypeSize(.large)
                        .overlay(BotFaceShape().strokeBorder(Color(.systemBackground), lineWidth: 2))
                        .offset(x: 2, y: -2)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                // A reply not seen yet (issue 4349), where nothing else
                // takes the corner.
                if isUnread, finishedAt == nil, !isNeedsYou(status), !wearsWaitedOnFace(status) {
                    BotsHomeUnreadDot()
                        .offset(x: -2, y: 2)
                        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                }
            }
            .overlay(alignment: .topTrailing) {
                if case .needsYou(let count) = status {
                    // How many things wait on the person (issue 3845).
                    BotNeedsYouBadge(count: count)
                        // One small nudge when it first shows, and when more
                        // comes to need the user.
                        .keyframeAnimator(initialValue: CGFloat(1), trigger: count) { badge, scale in
                            badge.scaleEffect(reduceMotion ? 1 : scale)
                        } keyframes: { _ in
                            KeyframeTrack {
                                SpringKeyframe(1.25, duration: 0.15)
                                SpringKeyframe(1, duration: 0.3)
                            }
                        }
                        .offset(x: 2, y: -2)
                }
            }
    }

    private func askerColor(_ status: BotPortraitStatus) -> Color? {
        guard case .helping = status, let asker = status.otherBot(in: appState.shownBotRoster) else { return nil }
        return appState.botColor(asker)
    }

    private func isNeedsYou(_ status: BotPortraitStatus) -> Bool {
        if case .needsYou = status { return true }
        return false
    }

    /// Waiting on another bot, whose face takes the corner.
    private func wearsWaitedOnFace(_ status: BotPortraitStatus) -> Bool {
        if case .waitingOn = status { return status.otherBot(in: appState.shownBotRoster) != nil }
        return false
    }

    /// Bots Home is on screen: its tab shows and nothing is pushed over it
    /// (split, the chat beside the grid leaves it showing).
    private var isShown: Bool { shell.isTabActive && !shell.isRootCovered && !covered }

    /// The portrait moves only while Bots Home is on screen and the person
    /// hasn't asked for less motion or for Low Power Mode.
    private var animates: Bool {
        isShown && scenePhase == .active && !reduceMotion
            && !devicePower.isLowPowerModeEnabled
    }

    /// A result came back (the bot's ready count went up): one ripple and a
    /// check on the badge, then still. Off screen, it waits for Bots Home
    /// to show again.
    /// A bot's ready count and the dashboard it was read on.
    private struct ReadyCount: Equatable {
        let dashboardID: UUID?
        let count: Int?
        let isKept: Bool

        init(dashboardID: UUID?, snapshot: BotWorkSnapshot?) {
            self.dashboardID = dashboardID
            count = snapshot?.readyCount
            isKept = snapshot?.isKept ?? false
        }
    }

    private func noteFinished() {
        guard isShown else {
            finishPending = true
            return
        }
        finishPending = false
        let finished = Date()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { finishedAt = finished }
        Task { @MainActor in
            try? await Task.sleep(for: BotPortraitMotion.finishShown)
            // A later finish keeps its own check up for its full time.
            guard finishedAt == finished else { return }
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { finishedAt = nil }
        }
    }

    /// Its Bot Chat has a reply the user hasn't seen (issue 4349).
    private var isUnread: Bool { appState.isBotChatUnread(bot) }

    private func accessibilityValue(_ status: BotPortraitStatus) -> String {
        let parts = [
            bot.isPinned ? AppLocalization.string("Pinned") : "",
            room.valuePart ?? "",
            status == .idle ? "" : status.title,
            isUnread ? AppLocalization.string("Unread") : "",
        ]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A portrait's name on Bots Home, whole on up to two lines (issue 3845: a
/// long name was cut to "Resea…" beside the ⓘ that took its width). A
/// line breaks only between words: a word wider than the cell steps the
/// name down a text style until it fits, rather than leaving its last
/// letter alone on the second line (issue 4023: "Archimede" / "s").
struct BotPortraitName: View {
    let text: String
    /// The one- and two-bot homes' larger faces.
    var large = false

    var body: some View {
        let fonts = Self.fonts(large: large)
        // The first whose widest word fits the width; its ideal width is
        // that word's (WidestWordLayout).
        ViewThatFits(in: .horizontal) {
            WholeWordsText(text: text, font: fonts[0])
            WholeWordsText(text: text, font: fonts[1])
            WholeWordsText(text: text, font: fonts[2])
            WholeWordsText(text: text, font: fonts[3])
            // Narrower than even the smallest style's widest word: on one
            // line, shrunk to fit.
            Text(verbatim: text)
                .scaledFont(fonts[3])
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .foregroundStyle(.primary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 32)
        .contentShape(Rectangle())
    }

    /// The name's text styles, largest first, so it still follows Dynamic Type.
    static func fonts(large: Bool) -> [ScaledFont] {
        large
            ? [.title3.weight(.bold), .headline.weight(.bold), .subheadline.weight(.bold), .footnote.weight(.bold)]
            : [.subheadline.weight(.semibold), .footnote.weight(.semibold), .caption.weight(.semibold), .caption2.weight(.semibold)]
    }

    /// The spaces a line never breaks at: no-break, figure, narrow no-break
    /// and zero-width no-break.
    private static let noBreakSpaces: Set<Character> = ["\u{00A0}", "\u{2007}", "\u{202F}", "\u{FEFF}"]

    /// One word to a line, so a text's ideal width is its widest word's: a
    /// line may break after a space or a hyphen ("Research-assistant"), never
    /// at a no-break space, which the line breaker keeps whole.
    static func wordPerLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace && !noBreakSpaces.contains($0) })
            .map { $0.replacingOccurrences(of: "-", with: "-\n") }
            .joined(separator: "\n")
    }
}

/// A name on up to two lines in one text style, whose ideal width is its
/// widest word's, so ViewThatFits takes it only where no word must break.
private struct WholeWordsText: View {
    let text: String
    let font: ScaledFont

    var body: some View {
        WidestWordLayout {
            Text(verbatim: BotPortraitName.wordPerLine(text))
                .scaledFont(font)
                .hidden()
            Text(verbatim: text)
                .scaledFont(font)
                .lineLimit(2)
        }
    }
}

/// Two views: the words one to a line, unseen, which give the ideal width,
/// and the text, laid out at the width it's given and centered.
struct WidestWordLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let widest = subviews[0].sizeThatFits(.unspecified).width
        let width = proposal.width.map { $0.isFinite ? $0 : widest } ?? widest
        let height = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: .zero)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// A reply the user hasn't seen, on a bot's or a room's face on Bots Home
/// (issue 4349): the gold dot a Chats row and a project's tile wear.
/// What needs the user outranks it, so a face shows one or the other.
struct BotsHomeUnreadDot: View {
    var size: CGFloat = 14

    var body: some View {
        Circle()
            .fill(Color.conduitAccent)
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
            .accessibilityHidden(true)
    }
}

/// How many things wait on the person, on a face's corner and at a list
/// row's end (issue 3845): the needs-you orange, with the count.
struct BotNeedsYouBadge: View {
    let count: Int
    var size: CGFloat = 24

    var body: some View {
        Text(verbatim: count > 99 ? "99+" : String(count))
            .font(.system(size: size * 0.5, weight: .heavy).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, count > 9 ? 5 : 0)
            .frame(minWidth: size, minHeight: size)
            .background(Capsule().fill(Color.orange))
            .overlay(Capsule().strokeBorder(Color(.systemBackground), lineWidth: 2))
            .fixedSize()
            .accessibilityHidden(true)
    }
}

/// A bot's status pill on Bots Home, this dashboard's and another combined
/// dashboard's alike.
struct BotStatusPill: View {
    let status: BotPortraitStatus
    /// On the face's lower edge (Eric, 2026-11-19, 1b): smaller, on an
    /// opaque ground so the face doesn't show through, its target the pill.
    var onFace = false
    /// Whether Bots Home shows: a kept tab not showing holds the orb still.
    var moving = true

    /// The overview's name in a bot's menu and VoiceOver's actions, which
    /// another combined dashboard's portrait shares (issue 3845: Info).
    static var overviewTitle: String { AppLocalization.string("Info") }

    var body: some View {
        if onFace {
            // On the face the cell's width is all it has (issue 4023: "1
            // working" was cut to "1 worki…" in the four-column grid):
            // tighter, then its words a little smaller, before any cut.
            ViewThatFits(in: .horizontal) {
                pill(tight: false)
                pill(tight: true)
                // The same ideal width as the one above, so it's never
                // picked as fitting: it's the fallback when nothing fits.
                pill(tight: true, shrinks: true)
            }
        } else {
            pill(tight: false)
        }
    }

    private func pill(tight: Bool, shrinks: Bool = false) -> some View {
        HStack(spacing: tight ? 2 : (onFace ? 3 : 4)) {
            if let orb = status.orb {
                // What the bot is doing now, drawn rather than named by a symbol.
                ConduitOrb(state: orb, displaySize: tight ? 11 : (onFace ? 13 : 16), moving: moving)
            } else if let symbol = status.symbol {
                Image(systemName: symbol)
                    .scaledFont(.caption2.weight(.bold))
                    .accessibilityHidden(true)
            }
            Text(verbatim: status.title)
                .scaledFont(onFace ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(shrinks ? 0.75 : 1)
        }
        .foregroundStyle(status.tint)
        .padding(.horizontal, tight ? 5 : (onFace ? 8 : 11))
        .frame(minHeight: onFace ? 22 : 28)
        .background(Capsule().fill(status.tint.opacity(0.14)))
        .background(Capsule().fill(Color(.systemBackground)).opacity(onFace ? 1 : 0))
        .overlay(Capsule().strokeBorder(status.tint.opacity(onFace ? 0.5 : 0.35), lineWidth: 1))
        // A 44-point target round the smaller pill on its own line; on the
        // face, the pill, so the rest of the face still opens the chat.
        .frame(minHeight: onFace ? 0 : 44)
        .contentShape(onFace ? AnyShape(Capsule()) : AnyShape(Rectangle()))
        // Past accessibility2 the pill's words outgrow a two-column cell
        // and truncate to nothing; the overview sheet says them in full.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// A bot's overview: who it is, its chat a tap away, its work (the Work
/// panel's list) and what its chats produced. From Bots Home's pill, and on
/// a phone from All in the bar over the composer of its Bot Chat, where Chat
/// just closes it, or of a workstream's chat, where Chat goes to the Bot Chat.
struct BotOverviewSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// Low Power Mode as it changes, so the motion stops when it turns on.
    @ObservedObject private var devicePower = DevicePowerState.shared
    @ObservedObject var work: BotWorkStore
    /// The plugin's waits, which the header's chat counts include.
    @ObservedObject var needsYou: NeedsYouStore
    let profile: String
    /// Another combined dashboard when opened from a far Bot Chat; nil for
    /// the dashboard on screen's bot.
    var farDashboardID: UUID? = nil
    /// Edit Bot, for a bot that can be edited here; nil hides it.
    var onEdit: ((BotProfile) -> Void)?
    /// Its Bot Chat: opens it from Bots Home, closes the sheet over it.
    let onChat: () -> Void
    let onClose: () -> Void
    /// Runs just before its Work list opens a workstream's chat. On Bots
    /// Home it arms the zoom, so that chat, and the Bot Chat after it,
    /// shrink back into the portrait.
    var onWillOpenWork: (() -> Void)? = nil

    enum Section: Hashable {
        case work
        case holds
        case artifacts
    }

    @State private var section: Section = .work
    @State private var screenTarget: BotScreenTarget?

    private var bot: BotProfile? {
        let roster = farDashboardID.map { appState.farBotRoster(in: $0) } ?? appState.shownBotRoster
        return roster.first { AppState.profilesMatch($0.name, profile) }
    }

    private var botName: String {
        bot?.displayLabel ?? work.snapshot(profile)?.botName
            ?? farDashboardID.map { appState.farBotName(profile, on: $0) }
            ?? appState.profileDisplayName(profile)
    }

    /// Work shows where the plugin keeps a bot's work; elsewhere the
    /// overview is its chat and its artifacts.
    private var showsWork: Bool {
        farDashboardID.map {
            appState.runtime(for: $0)?.notifierPlugin.reports(BotWorkstreamsClient.capability) ?? false
        } ?? appState.servesBotWorkstreams
    }

    private var headerStatus: BotPortraitStatus {
        let snapshot = showsWork ? work.snapshot(profile) : nil
        if let farDashboardID {
            let waits = bot.map { appState.combinedBotChatWaits($0, in: farDashboardID).count } ?? 0
            return .of(snapshot, chats: waits > 0 ? BotLiveChats(waiting: waits) : nil)
        }
        return .of(snapshot,
                   talkingIn: appState.talkingRooms(of: profile).map(\.name),
                   chats: appState.botLiveChats(profile, leavingOut: snapshot?.knownSessionIDs ?? []))
    }

    /// Its Holds in the bot directory, where the plugin keeps one.
    private var showsHolds: Bool { appState.servesBotDirectory(on: farDashboardID) }

    /// The overview's sections here: Work and Holds where the plugin keeps
    /// them, Artifacts always.
    private var sections: [Section] {
        (showsWork ? [.work] : []) + (showsHolds ? [.holds] : []) + [.artifacts]
    }

    private var shown: Section { sections.contains(section) ? section : sections[0] }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                Button {
                    Haptics.light()
                    onChat()
                } label: {
                    Label(AppLocalization.string("Chat with \(botName)", table: .bots), systemImage: "bubble.left.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                // Settings' primary button, as every sheet's.
                .buttonStyle(.settingsPrimary)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                // Without Work's picker under it, the artifacts' search
                // field comes next: room between them.
                .padding(.bottom, sections.count > 1 ? 0 : 12)
                .accessibilityIdentifier("botOverview.chat")
                if sections.count > 1 {
                    Picker(AppLocalization.string("Overview"), selection: Binding(get: { shown }, set: { section = $0 })) {
                        if showsWork { Text(AppLocalization.string("Work (workstreams)", table: .bots)).tag(Section.work) }
                        if showsHolds { Text(AppLocalization.string("Holds", table: .bots)).tag(Section.holds) }
                        Text(AppLocalization.string("Artifacts")).tag(Section.artifacts)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 4)
                }
                switch shown {
                case .work:
                    BotWorkPanel(work: work, profile: profile, farDashboardID: farDashboardID, onClose: onClose, showsHeader: false, onWillOpen: onWillOpenWork)
                        .environment(\.isInSheetOverChat, true)
                case .holds:
                    BotHoldsList(profile: profile, botName: botName, farDashboardID: farDashboardID)
                case .artifacts:
                    // Its Live Pages over what its chats produced, once it has one.
                    if let source = appState.botPageSource(profile, far: farDashboardID) {
                        BotPagesRow(appState: appState, source: source, botName: botName, bridge: appState.pageBridge(for: source))
                    }
                    BotArtifactsList(profile: profile, farDashboardID: farDashboardID, willShowInChat: onClose)
                }
            }
            // Settings' backdrop, as every sheet (see Sheets in Settings' look).
            .background { SettingsBackdrop().ignoresSafeArea() }
            .toolbar(.hidden, for: .navigationBar)
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // Opened from a Bot Chat too, where Bots Home doesn't ask, so the
        // header's "In <room>" doesn't go stale (a read already running
        // from Bots Home this round is shared).
        .task(id: scenePhase == .active) {
            guard scenePhase == .active, farDashboardID == nil else { return }
            while !Task.isCancelled {
                await appState.refreshTalkingRoomsIfDue(every: BotsTalkingRoomsReader.every)
                try? await Task.sleep(for: BotsTalkingRoomsReader.every)
            }
        }
        // The header's chats, as its portrait's on Bots Home, which this
        // covers (its reads stop then); opened from a Bot Chat too.
        .task(id: "\(scenePhase == .active)|\(appState.isConnected)|\(profile)") {
            guard scenePhase == .active, farDashboardID == nil, appState.isConnected else { return }
            await appState.runBotsHomeLiveStatus(bots: [profile], key: "overview")
        }
        // A workstream opened from its list shows its own chat.
        .onChange(of: appState.activeSessionId) { _, _ in onClose() }
        .sheet(item: $screenTarget) { target in
            BotScreenSheet(target: target)
                .environmentObject(appState)
        }
        .accessibilityIdentifier("botOverview")
    }

    private var header: some View {
        let animates = scenePhase == .active && !reduceMotion && !devicePower.isLowPowerModeEnabled
        return HStack(spacing: 12) {
            Group {
                if let bot {
                    if let farDashboardID {
                        let url = appState.farAvatarURL(for: bot.name, on: farDashboardID)
                        let playback: AnimatedAvatarPlayback? = {
                            guard animates, let url, ProfileAvatarImageCache.isAnimated(at: url) else { return nil }
                            return .file(url, revision: ProfileAvatarImageCache.revision(of: url))
                        }()
                        let glows = appState.combinedDashboardBots[farDashboardID]?.glows ?? [:]
                        BotAvatarView(
                            name: bot.name,
                            label: bot.displayLabel,
                            colorString: bot.shownColor,
                            image: url.flatMap { ProfileAvatarImageCache.image(at: $0) },
                            size: 52,
                            playback: playback,
                            face: bot.faceLook,
                            petProfile: bot.name,
                            petDashboard: farDashboardID,
                            petMoves: animates
                        )
                        .modifier(BotPortraitMotion(
                            status: headerStatus,
                            color: AppState.botColor(bot, glow: glows[bot.name]),
                            highlighted: false,
                            animates: animates,
                            finishedAt: nil,
                            askerColor: { () -> Color? in
                                guard case .helping = headerStatus,
                                      let asker = headerStatus.otherBot(in: appState.farBotRoster(in: farDashboardID)) else { return nil }
                                return AppState.botColor(asker, glow: glows[asker.name])
                            }()
                        ))
                    } else {
                        // The same life as its portrait on Bots Home, its
                        // moving picture included, and still as its portrait is in Low Power Mode.
                        BotMonogramView(bot: bot, size: 52, animates: animates)
                            .modifier(BotPortraitMotion(
                                status: headerStatus,
                                color: appState.botColor(bot),
                                highlighted: false,
                                animates: animates,
                                finishedAt: nil,
                                askerColor: { () -> Color? in
                                    guard case .helping = headerStatus,
                                          let asker = headerStatus.otherBot(in: appState.shownBotRoster) else { return nil }
                                    return appState.botColor(asker)
                                }()
                            ))
                    }
                } else {
                    ProfileAvatarView(
                        profile: profile,
                        displayName: botName,
                        url: farDashboardID.map { appState.farAvatarURL(for: profile, on: $0) }
                            ?? appState.profileAvatarURL(for: profile),
                        size: 52,
                        animates: true
                    )
                    .clipShape(BotFaceShape())
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: botName)
                    .scaledFont(.title3.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if showsWork, let text = work.snapshot(profile)?.stripText {
                    // Wraps rather than cutting a count off, as a Settings
                    // row's second line does.
                    Text(verbatim: text)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // What its chats do, as its portrait counts them (its
                // workstreams' are in the line above), in words for
                // VoiceOver too, which skips the portrait.
                let liveChats: BotLiveChats? = farDashboardID.map { farID in
                    bot.map { BotLiveChats(waiting: appState.combinedBotChatWaits($0, in: farID).count) }
                } ?? appState.botLiveChats(profile, leavingOut: (showsWork ? work.snapshot(profile)?.knownSessionIDs : nil) ?? [])
                if let chats = liveChats,
                   chats.waiting + chats.working > 0 {
                    let parts = [
                        chats.waiting > 0 ? BotPortraitStatus.needsYou(chats.waiting).title : nil,
                        chats.working > 0 ? BotPortraitStatus.replying(chats.step).title : nil,
                    ].compactMap { $0 }
                    Label {
                        Text(verbatim: parts.joined(separator: " · "))
                    } icon: {
                        Image(systemName: "bubble.left.fill")
                    }
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                }
                // Where it talks now, as its portrait's pill says.
                let rooms = farDashboardID == nil ? appState.talkingRooms(of: profile).map(\.name) : []
                if !rooms.isEmpty {
                    let inRooms = BotPortraitStatus.inRooms(rooms)
                    Label {
                        Text(verbatim: inRooms.title)
                    } icon: {
                        Image(systemName: inRooms.symbol ?? "bubble.left.and.bubble.right.fill")
                    }
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            // Its screen (Bot Screen), once its host said it can have one.
            BotScreenButton(support: appState.botScreenSupport(for: farDashboardID), profile: profile, open: {
                Haptics.light()
                screenTarget = BotScreenTarget(profile: profile, botName: botName, dashboardID: farDashboardID)
            }, title: AppLocalization.string("\(botName)'s Screen", table: .bots), iconOnly: true)
            if let bot, let onEdit {
                Button {
                    Haptics.light()
                    onEdit(bot)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Edit Bot"))
            }
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Close"))
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }
}

/// Reorder Bots, from a portrait's menu: the bots as a list with handles,
/// for VoiceOver, a pointer, or anyone who'd rather not drag in the grid.
/// The same order as the grid's drags (BotOrder).
struct BotReorderSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let bots = appState.shownBotRoster
        NavigationStack {
            ConduitList {
                ForEach(bots) { bot in
                    HStack(spacing: 12) {
                        BotMonogramView(bot: bot)
                        Text(bot.displayLabel)
                            .scaledFont(.body)
                        if bot.isHiddenByMeta {
                            Text("Hidden")
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onMove { source, destination in
                    appState.moveBots(fromOffsets: source, toOffset: destination, shown: bots.map(\.name))
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(AppLocalization.string("Reorder Bots", table: .bots))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
    }
}

/// Reorder Group Chats, from a room's menu: the hosted rooms as a list with
/// handles, for VoiceOver, a pointer, or anyone who'd rather not drag. The
/// same order as the tiles' drags.
struct GroupRoomReorderSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rooms = appState.shownGroupRooms
        NavigationStack {
            ConduitList {
                ForEach(rooms) { room in
                    HStack(spacing: 12) {
                        GroupRoomIcon(picture: appState.groupRoomPicture(roomID: room.roomID), members: room.members, size: 36)
                            .environment(\.groupRoomLooks, appState.homeRoomLooks(roomID: room.roomID))
                            .accessibilityHidden(true)
                        Text(verbatim: room.name)
                            .scaledFont(.body)
                    }
                }
                .onMove { source, destination in
                    appState.moveGroupRooms(fromOffsets: source, toOffset: destination, shown: rooms.map(\.roomID))
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(AppLocalization.string("Reorder Group Chats", table: .bots))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Portrait to chat

/// The namespace a Bots Home portrait and the Bot Chat it opens share, so
/// the chat grows out of the portrait (iOS 18's zoom) and Back shrinks it
/// back in. Nil outside the Bots stack, and split, where the chat opens
/// beside the list rather than over it.
private struct BotZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var botZoomNamespace: Namespace.ID? {
        get { self[BotZoomNamespaceKey.self] }
        set { self[BotZoomNamespaceKey.self] = newValue }
    }
}

private struct BotChatZoomedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// This chat grew out of its portrait on Bots Home. The zoom's own
    /// swipe back starts only where the transcript has no text, so the chat
    /// adds one that starts anywhere (V2ConversationScreen).
    var botChatZoomed: Bool {
        get { self[BotChatZoomedKey.self] }
        set { self[BotChatZoomedKey.self] = newValue }
    }
}

/// The portrait the chat grows from, in the picked face shape, keyed by its
/// bot, or by its room (`BotZoomArm.roomKey`). No key: no source.
struct BotZoomSource: ViewModifier {
    let name: String?
    @Environment(\.botZoomNamespace) private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // Read here, where SwiftUI follows it, not in the source's closure.
        let style = BotFaceStyleSetting.shared.style
        if let namespace, let name, !reduceMotion {
            // The source is a copy behind the portrait, not the portrait:
            // iOS hides a zoom's source while it runs, and on a phone a
            // source sometimes stayed hidden afterwards, leaving empty rings
            // on Bots Home (build 248). The copy draws the same picture, so
            // the chat still grows out of it.
            content.background {
                GeometryReader { proxy in
                    content
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .matchedTransitionSource(id: name, in: namespace) { source in
                            // Only a RoundedRectangle may clip a source: the
                            // face shape's own corner (half the side is a circle).
                            source.clipShape(RoundedRectangle(
                                cornerRadius: style.cornerRadius(side: min(proxy.size.width, proxy.size.height)),
                                style: style.cornerStyle))
                        }
                }
            }
        } else {
            content
        }
    }
}

/// A Bot Chat or a room pushed in the Bots stack: it zooms from its bot's
/// or its room's portrait. Any other page, a plain session, or Reduce
/// Motion: the usual push.
struct BotZoomDestination: ViewModifier {
    let route: V2Route
    let namespace: Namespace.ID
    /// The chat was pushed on Bots Home itself, where its portrait shows.
    let fromHome: Bool
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The portrait this chat grew from, once its chat landed. Back lets
    /// the arm go at the pop's start; without this the screen changed
    /// branch there and was built again as it shrank.
    @State private var landedSource: String?

    func body(content: Content) -> some View {
        let open = appState.botZoomOpenKey
        let armed = route == .conversation && fromHome && !reduceMotion ? appState.botZoom.source(open: open) : nil
        let held = reduceMotion ? nil : landedSource.flatMap { source in
            open?.caseInsensitiveCompare(source) == .orderedSame ? source : nil
        }
        Group {
            if let source = armed ?? held {
                content
                    .navigationTransition(.zoom(sourceID: source, in: namespace))
                    .environment(\.botChatZoomed, true)
            } else {
                content
            }
        }
        .onChange(of: appState.botZoom.landed ? armed : nil, initial: true) { _, landed in
            if let landed { landedSource = landed }
        }
    }
}

/// Which Bot Chat or room grows out of its portrait, by its key: a bot's
/// name, or `roomKey` for a room. A portrait's tap arms it for a
/// few seconds; the push that follows takes it, and it lasts while that
/// chat is in the Bots stack, so Back shrinks it home. A Bot Chat a
/// notification, widget, Shortcut, call or link opens finds nothing armed
/// and pushes as usual, and so does any open once the arm has gone stale.
struct BotZoomArm: Equatable {
    /// How long a tap waits for its chat to be pushed.
    static let window: TimeInterval = 3

    /// A room's key, apart from any bot's name.
    static func roomKey(_ roomID: String) -> String { "room:" + roomID }

    private(set) var tapped: String?
    private(set) var tappedAt: Date?
    /// The bot whose chat is in the Bots stack, grown from its portrait.
    private(set) var zooming: String?
    /// Its chat has landed (it is the open Bot Chat). The shell pushes the
    /// conversation as the list closes, before the open lands, while the
    /// chat open before is still the active one (#1700), so until then the
    /// zoom holds whatever chat is named open.
    private(set) var landed = false

    mutating func tap(_ name: String, now: Date = Date()) {
        tapped = name
        tappedAt = now
    }

    /// Its open failed: only this tap's arm goes, and a push it made that
    /// never landed zooms no more.
    mutating func openFailed(_ name: String) {
        if tapped == name {
            tapped = nil
            tappedAt = nil
        }
        if zooming == name && !landed { zooming = nil }
    }

    /// The Bots stack now shows a conversation: a fresh tap's chat zooms
    /// until it leaves, whichever chat is still named open; otherwise
    /// nothing does.
    mutating func pushed(open: String?, now: Date = Date()) {
        zooming = freshTap(now: now) ?? source(open: open, now: now)
        landed = Self.same(zooming, open)
        tapped = nil
        tappedAt = nil
    }

    /// `open` is now the open Bot Chat. Another bot's chat landing first
    /// (a notification's, a link's) means the push carried that one: it
    /// zooms no more.
    mutating func opened(_ open: String?) {
        if Self.same(zooming, open) {
            landed = true
        } else if open != nil, zooming != nil, !landed {
            zooming = nil
        }
    }

    /// The chat left the Bots stack, or closed.
    mutating func left() {
        self = BotZoomArm()
    }

    /// The portrait name the pushed chat grows from (its source key), or
    /// nil for the usual push. Before the tapped chat lands, `open` is
    /// still the chat open before it.
    func source(open: String?, now: Date = Date()) -> String? {
        if let zooming { return !landed || Self.same(zooming, open) ? zooming : nil }
        return freshTap(now: now)
    }

    private func freshTap(now: Date) -> String? {
        guard let tapped, let tappedAt, now.timeIntervalSince(tappedAt) < Self.window else { return nil }
        return tapped
    }

    private static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }
}

extension AppState {
    /// The open room's zoom key (`BotZoomArm.roomKey`): a room shows over
    /// the chat under it, so it comes before the open Bot Chat.
    var botZoomRoomKey: String? {
        activeRoomSurface.map { BotZoomArm.roomKey($0.room.roomID) }
    }

    /// The zoom key of the portrait a bot's chat on screen grows from: its
    /// name on this dashboard, or its combined key
    /// (`CombinedBotsHomeOrder.key`) when the chat is another combined
    /// dashboard's, open in place, whose portrait stays in that
    /// dashboard's section of the grid.
    func botZoomKey(forBot profile: String?) -> String? {
        guard let profile else { return nil }
        if let far = farChatDashboardID { return CombinedBotsHomeOrder.key(far, profile) }
        return profile
    }

    /// What the Bots stack's zoom takes as open: the room over the chat,
    /// else the portrait key of the bot whose Bot Chat or workstream is
    /// open. Both show in one pushed screen and Back leaves it from either,
    /// so a workstream counts as its bot's: the zoom holds through it, and
    /// one opened from the bot's overview has landed too. A transition
    /// changed on a pushed screen leaves Back with no animation.
    var botZoomOpenKey: String? {
        botZoomRoomKey ?? botZoomKey(forBot: chatBotChatProfile ?? activeWorkstream?.profile)
    }
}

/// A portrait's life (Eric, 2026-11-03): still when idle; a comet of the
/// bot's color circling the ring while it works; a slow orange breath when
/// something needs the user; one ripple when a result comes back. With
/// `animates` off (Reduce Motion, Low Power Mode, Bots Home off screen)
/// every state is still: a bright ring for working, the orange ring for
/// needs you, and the check alone for finished.
struct BotPortraitMotion: ViewModifier {
    let status: BotPortraitStatus
    let color: Color
    /// Ringed in the accent: the open chat beside the list, a bot in the
    /// room being started, or a drop about to start one.
    let highlighted: Bool
    let animates: Bool
    let finishedAt: Date?
    /// Helping another bot: that bot's color, a stripe in the comet.
    var askerColor: Color? = nil

    /// One lap of the working comet.
    static let lap: Double = 6
    /// One breath of needs you.
    static let breath: Double = 2.6
    /// The finished ripple, and how long the check shows.
    static let ripple: Double = 1.2
    static let finishShown: Duration = .milliseconds(1600)

    private var isWorking: Bool {
        switch status {
        case .working, .helping, .agents, .replying: return true
        default: return false
        }
    }
    private var isNeedsYou: Bool { if case .needsYou = status { return true } else { return false } }
    private var isWaiting: Bool {
        switch status {
        case .waitingOn, .waiting: return true
        default: return false
        }
    }

    /// The working comet's turn. It runs as one repeating rotation, which
    /// SwiftUI animates without building the portrait again each frame: a
    /// grid of working bots drawn from a 30 fps clock kept the main thread
    /// about 40% busy while nothing else moved (Gridania, 2026-12-16).
    @State private var cometTurned = false

    private var spins: Bool { animates && isWorking && !highlighted && !isNeedsYou }

    func body(content: Content) -> some View {
        // The comet turns by itself; only the breath, the creeping dashes
        // and the ripple still read the clock.
        let moving = animates && (isNeedsYou || isWaiting || finishedAt != nil)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            // 0 to 1 and back, once a breath.
            let breath: CGFloat = animates && isNeedsYou ? CGFloat(1 - cos(t / Self.breath * 2 * .pi)) / 2 : 0
            let lap = Angle.degrees((t / Self.lap).truncatingRemainder(dividingBy: 1) * 360)
            content
                .overlay { ring(lap: lap) }
                .shadow(color: glowColor.opacity(glowOpacity(breath)), radius: isNeedsYou ? 14 + 6 * breath : 14)
                .scaleEffect(1 + 0.04 * breath)
                .overlay { ripple(now: context.date) }
        }
        .task(id: spins) {
            // Back to the start at once, then round and round while it works.
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { cometTurned = false }
            guard spins else { return }
            withAnimation(.linear(duration: Self.lap).repeatForever(autoreverses: false)) { cometTurned = true }
        }
    }

    private var glowColor: Color {
        if highlighted { return .conduitAccent }
        return isNeedsYou ? .orange : color
    }

    private func glowOpacity(_ breath: CGFloat) -> Double {
        if isNeedsYou { return 0.3 + 0.4 * Double(breath) }
        if isWorking { return animates ? 0.3 : 0.45 }
        return highlighted ? 0.45 : 0
    }

    @ViewBuilder
    private func ring(lap: Angle) -> some View {
        if highlighted {
            BotFaceShape().strokeBorder(Color.conduitAccent, lineWidth: 3)
        } else if isNeedsYou {
            BotFaceShape().strokeBorder(Color.orange, lineWidth: 2.5)
        } else if isWorking && animates {
            ZStack {
                BotFaceShape().strokeBorder(color.opacity(0.35), lineWidth: 2)
                // The gradient turns under the ring's stroke; scaled past the
                // frame so its corners stay covered as it turns.
                AngularGradient(gradient: Gradient(stops: cometStops), center: .center)
                    .scaleEffect(1.5)
                    .rotationEffect(.degrees(cometTurned ? 360 : 0))
                    .mask(BotFaceShape().strokeBorder(Color.white, lineWidth: 3))
                    .shadow(color: color.opacity(0.8), radius: 4)
            }
        } else if isWorking {
            BotFaceShape().strokeBorder(color, lineWidth: 2.5)
        } else if isWaiting {
            // Slow dashes: it waits on another bot, whose face is on the
            // badge. They creep round while Bots Home shows.
            BotFaceShape()
                .inset(by: 1)
                .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 6],
                                                                dashPhase: animates ? -CGFloat(lap.degrees / 360) * 44 : 0))
        } else {
            BotFaceShape().strokeBorder(color.opacity(0.45), lineWidth: 2)
        }
    }

    /// The comet's tail: the bot's color, led by the asking bot's when it
    /// helps another.
    private var cometStops: [Gradient.Stop] {
        guard let askerColor else {
            return [.init(color: color.opacity(0), location: 0), .init(color: color.opacity(0), location: 0.55),
                    .init(color: color, location: 0.97), .init(color: color.opacity(0), location: 1)]
        }
        return [.init(color: askerColor.opacity(0), location: 0), .init(color: askerColor.opacity(0), location: 0.5),
                .init(color: askerColor, location: 0.8), .init(color: color, location: 0.96),
                .init(color: color.opacity(0), location: 1)]
    }

    @ViewBuilder
    private func ripple(now: Date) -> some View {
        if animates, let finishedAt {
            let progress = CGFloat(min(max(now.timeIntervalSince(finishedAt) / Self.ripple, 0), 1))
            BotFaceShape()
                .stroke(Color.green, lineWidth: 2)
                .scaleEffect(1 + 0.9 * progress)
                .opacity(0.9 * (1 - progress))
                .allowsHitTesting(false)
        }
    }
}

extension BotPortraitStatus {
    /// Something waits on the user: its count takes the face's corner,
    /// where the unread dot would go (issue 4349).
    var isNeedsYouForDot: Bool {
        if case .needsYou = self { return true }
        return false
    }
}
