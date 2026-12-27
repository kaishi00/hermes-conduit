//
//  V2TopBar.swift
//  Conduit
//
//  The V2 top bar (Chats, Tasks, Settings): the profile picker as a row of
//  profile pictures, and an optional trailing capsule of controls. When the
//  profiles don't fit beside the controls, they get a full-width row of
//  their own and the controls move under it. No large title; the bar floats
//  over the soft scroll edge its screen draws under it (`v2EdgeBar`).
//

import SwiftUI
import TipKit
import UIKit
import UniformTypeIdentifiers

struct V2TopBar<Trailing: View, LowerLeading: View>: View {
    /// AppState read through its tab's updates (`V2ShownUpdates`), which
    /// hold its changes back while another tab or a chat covers the bar:
    /// each tab keeps its bar loaded, and a hidden one redrew its profiles
    /// on every publish of a turn (Gridania, 2026-12-16). Chats, Tasks and
    /// Settings each give theirs.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @State private var showProfileManager = false
    @State private var showAllProfilesChooser = false
    /// Settings > Appearance > Avatar shape's tip (AvatarShapeTip).
    private let avatarShapeTip = AvatarShapeTip()
    /// The controls; `true` when they sit on the second row, under the
    /// profiles.
    private let trailing: (Bool) -> Trailing
    /// Leads the second row when the bar stacks (Chats: the filter pill).
    private let lowerLeading: LowerLeading
    /// Chats: an All chip leads the profiles, for every profile's chats in
    /// one list.
    private var leadsWithAllChip = false
    /// Tasks: another dashboard's face shows its Tasks in place.
    private var showsTasksInPlace = false
    /// Chats: another dashboard's face narrows All to its chats in place.
    /// Off while the list shows Projects, which lists the dashboard on
    /// screen's projects alone: there the face switches to its dashboard.
    private var showsFarChatsInPlace = true

    init(@ViewBuilder lowerLeading: () -> LowerLeading,
         @ViewBuilder trailing: @escaping (_ stacked: Bool) -> Trailing) {
        self.lowerLeading = lowerLeading()
        self.trailing = trailing
    }

    var body: some View {
        // Read once: it walks the catalog, and the bar measures both its
        // layouts.
        let unread = V2ProfileStrip.unreadProfiles(appState)
        VStack(spacing: 0) {
            Group {
                if Trailing.self == EmptyView.self {
                    strip(scrolls: true, unread: unread)
                } else {
                    // One row while every profile fits beside the controls
                    // (one or two, usually); otherwise the profiles get the
                    // whole width, where a cut-off one shows that they scroll.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            strip(scrolls: false, unread: unread)
                            Spacer(minLength: 0)
                            trailing(false)
                        }
                        VStack(spacing: 6) {
                            strip(scrolls: true, unread: unread)
                            HStack(spacing: 10) {
                                lowerLeading
                                Spacer(minLength: 0)
                                trailing(true)
                            }
                        }
                    }
                    // Never wider than offered: unconstrained, ViewThatFits
                    // reports its first candidate's ideal width (the one-row
                    // bar, 436 pt with five buttons), and the screen's safe area
                    // bar sized the Duo's outer screen's Chats past its column:
                    // 328 pt centered off the left, empty bands either side
                    // (issue 2118).
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
            // Clear of what iOS stands in the window's top corners: a Duo's
            // inner screen puts its clock there, over the trailing controls.
            .cornerClearingHorizontalPadding(16)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .frame(minHeight: 52)
            // The avatar shape's tip, under the Chats bar whose faces it's
            // about (AvatarShapeTip).
            if leadsWithAllChip {
                TipView(avatarShapeTip)
                    .tipViewStyle(AvatarShapeTipStyle(openAppearance: {
                        appState.settingsLinkRequest = .appearance
                    }))
                    .cornerClearingHorizontalPadding(16)
                    .padding(.bottom, 8)
                    .queuedTip(avatarShapeTip)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        .sheet(isPresented: $showProfileManager) {
            ProfilePickerSheet(offersAllChatsRow: leadsWithAllChip)
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showAllProfilesChooser) {
            V2AllProfilesSheet()
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
    }

    private func strip(scrolls: Bool, unread: Set<String>) -> some View {
        V2ProfileStrip(
            needsYou: appState.needsYou,
            scrolls: scrolls,
            unread: unread,
            showsAllChip: leadsWithAllChip && appState.allProfilesChatsAvailable,
            showsTasksInPlace: showsTasksInPlace,
            showsFarChatsInPlace: showsFarChatsInPlace,
            onManage: { showProfileManager = true },
            onChooseAll: { showAllProfilesChooser = true }
        )
    }
}

extension V2TopBar where LowerLeading == EmptyView {
    init(@ViewBuilder trailing: @escaping (_ stacked: Bool) -> Trailing) {
        self.init(lowerLeading: { EmptyView() }, trailing: trailing)
    }
}

extension V2TopBar where Trailing == EmptyView, LowerLeading == EmptyView {
    init() {
        self.init(lowerLeading: { EmptyView() }, trailing: { _ in EmptyView() })
    }
}

extension V2TopBar {
    /// The Chats bar: an All chip before the profiles. With `farChatsInPlace`
    /// off (Projects), another dashboard's face switches there rather than
    /// narrowing All in place.
    func withAllProfilesChip(farChatsInPlace: Bool = true) -> Self {
        var bar = self
        bar.leadsWithAllChip = true
        bar.showsFarChatsInPlace = farChatsInPlace
        return bar
    }

    /// The Tasks bar: another combined dashboard's face shows its Board
    /// and scheduled jobs in place, no switch.
    func showingFarTasksInPlace() -> Self {
        var bar = self
        bar.showsTasksInPlace = true
        return bar
    }
}

extension View {
    /// Pins `bar` to a screen edge, with this view's lists scrolling under
    /// it and fading out beneath it. On iOS 26 it is a `safeAreaBar`, so the
    /// lists draw the system's soft scroll edge under it; before, and on a
    /// Mac, it is a `safeAreaInset`, and the lists fade out under it
    /// themselves (`V2LegacyEdgeBar`).
    @ViewBuilder
    func v2EdgeBar<Bar: View>(_ edge: VerticalEdge, @ViewBuilder bar: () -> Bar) -> some View {
        let content = bar()
        if #available(iOS 26.0, *), V2SystemScrollEdge.isUsed {
            scrollEdgeEffectStyle(.soft, for: edge == .top ? .top : .bottom)
                .safeAreaBar(edge: edge, spacing: 0) { content }
        } else {
            modifier(V2LegacyEdgeBar(edge: edge, bar: content))
        }
    }
}

/// Whether bars use the system's scroll edge (iOS 26's `safeAreaBar`).
/// Not when the iPad app runs on a Mac (`isiOSAppOnMac`; Conduit ships no
/// Catalyst build): there, at some window sizes, a chat's composer bar drew
/// a hard edge well above the composer and hid the transcript under it
/// (#1357), so bars keep Conduit's own inset and fade.
enum V2SystemScrollEdge {
    static let isUsed = !ProcessInfo.processInfo.isiOSAppOnMac
}

/// Before iOS 26, and on a Mac, a bar over the content's edge, with the
/// content fading out under it: its text turns transparent toward the
/// edge, over the bar's height, so the backdrop shows through as it does
/// under iOS 26's soft edge. A material behind the bar instead drew a
/// lighter box around a Mac's composer, as wide as the chat's column.
struct V2LegacyEdgeBar<Bar: View>: ViewModifier {
    let edge: VerticalEdge
    let bar: Bar

    /// Where the bar is, in the window's space: the content's frame starts
    /// above or below it depending on the safe area, so the fade goes by
    /// the bar's own frame.
    @State private var barFrame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .mask {
                GeometryReader { proxy in
                    fade(in: proxy.frame(in: .global))
                }
                // The whole area the content draws in: a transcript still
                // scrolls under the navigation bar and the window's edges.
                .ignoresSafeArea()
            }
            .safeAreaInset(edge: edge, spacing: 0) {
                // A stack, so an empty bar still reports its frame.
                VStack(spacing: 0) { bar }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        barFrame = frame
                    }
            }
            // The screen's backdrop fades with its content, so the same
            // backdrop goes behind it: the fade shows it, not the window.
            .backgroundPreferenceValue(ConduitBackdropBehindFade.self) { request in
                if let request {
                    ConduitBackdrop(drifts: request.drifts, glowTint: request.glowTint, backgroundOwner: request.backgroundOwner, everywhere: request.everywhere)
                }
            }
    }

    /// Opaque away from the bar, fading out to clear across it, and clear
    /// past it (under the home indicator). With no bar (a chat's composer
    /// that isn't floating), the content draws as it is.
    @ViewBuilder
    private func fade(in area: CGRect) -> some View {
        if barFrame.height > 0 {
            let gradient = LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.15), location: 0.45),
                    .init(color: .black, location: 1)
                ],
                startPoint: edge == .top ? .top : .bottom,
                endPoint: edge == .top ? .bottom : .top
            )
            .frame(height: barFrame.height)
            VStack(spacing: 0) {
                if edge == .bottom {
                    Color.black.frame(height: max(0, barFrame.minY - area.minY))
                    gradient
                } else {
                    Spacer().frame(height: max(0, barFrame.minY - area.minY))
                    gradient
                    Color.black
                }
            }
            .frame(width: area.width, height: area.height, alignment: .top)
        } else {
            Color.black
        }
    }
}

/// Profile pictures in a row. The selected one sits in a glass capsule with
/// its name; the others are dimmed, with a gold dot when that profile has
/// unread conversations. Tapping the selected one opens the profile manager
/// (photos, order); tapping another switches to it. Touch and hold opens a
/// chip's menu (its name and model, Overview, Move Earlier and Move Later),
/// and a hold that moves drags the chip to another place in the row
/// (issue 3524).
///
/// A scrolling strip runs past the bar's side padding to the screen edges
/// and fades out there, so a profile cut off at the edge reads as "more
/// this way". A fixed one (the Chats bar's single row) is as wide as its
/// widest selection, so switching profiles never moves the bar between one
/// row and two. Current only draws one chip instead, so there is no row to
/// keep still: a long name truncates rather than reserving the width.
struct V2ProfileStrip: View {
    /// Its tab's updates, as the bar's (`V2TopBar`); the Profiles setting is
    /// read through them too, since an `@AppStorage` view redraws on every
    /// write to the defaults, whatever its key. Its tab lists the key.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    private var profilesPreference: V2SessionsBarPreferences.Profiles {
        V2SessionsBarControls.resolve(defaults: updates.defaults).profiles
    }
    @Environment(\.v2Shell) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Chats waiting on the user in each profile (issue 1705): observed, so
    /// a chip's count and what VoiceOver says of it follow each read.
    @ObservedObject var needsYou: NeedsYouStore
    let scrolls: Bool
    /// Profiles other than the selected one with unread chats
    /// (`unreadProfiles`).
    let unread: Set<String>
    /// The All chip first (Chats, with two or more profiles).
    var showsAllChip = false
    /// Tasks: another dashboard's face shows its Tasks in place
    /// (`AppState.focusTasksOnFarProfile`) rather than switching there.
    var showsTasksInPlace = false
    /// Chats: another dashboard's face narrows All to its chats in place
    /// (`AppState.focusChatsOnFarProfile`). Off on Projects, which lists
    /// only the dashboard on screen's projects: the face switches there.
    var showsFarChatsInPlace = true
    let onManage: () -> Void
    /// A tap on the selected All chip: which profiles it shows.
    var onChooseAll: () -> Void = {}

    @Namespace private var selection

    /// A chip's Overview, from its menu (issue 3524): the overview Bots
    /// Home's Info opens, a profile and its bot being one in Hermes.
    @State private var overview: ProfileChipOverview?
    /// Edit Bot from that overview, opened once it has closed. Another combined dashboard's bot also switches
    /// there first.
    @State private var editAfterOverview: PendingOverviewEdit?
    @State private var editedBot: BotEditorSheet.Mode?
    @State private var editBotWarning: String?
    @State private var pendingEditBotWarning: String?

    /// The All chip's scroll id; no profile is named this.
    private static let allChipID = "\u{1F}all"

    private var currentOnly: Bool { profilesPreference == .currentOnly }

    /// All is on and its chip is the selected one. Only Chats draws the All
    /// chip, so only there does All stand in for the profile chips; Tasks and
    /// Settings keep the active profile's chip.
    private var allSelected: Bool {
        showsAllChip && appState.isAllProfilesChatsOn && farFocus == nil
    }

    /// Another dashboard's profile Chats is narrowed to, or Tasks shows,
    /// in place: its chip is the selected one. Settings switches there.
    private var farFocus: ChatsFarProfileFocus? {
        if showsAllChip { return showsFarChatsInPlace ? appState.chatsFarProfileInEffect : nil }
        return showsTasksInPlace ? appState.tasksFarProfileInEffect : nil
    }

    private let pictureSize: CGFloat = 34
    /// The selected chip's pill, concentric with the picture 3 pt inside
    /// it: a capsule round a circle, a rounded rectangle round a squircle,
    /// so no corner of the face pokes past the pill.
    private var pillRadius: CGFloat {
        BotFaceStyleSetting.shared.style.concentricRadius(side: pictureSize, padding: 3)
    }
    /// The bar's side padding, which the scrolling strip runs into.
    private let edgeBleed: CGFloat = 16

    private var profiles: [String] {
        Self.profiles(appState)
    }

    private static func profiles(_ appState: AppState) -> [String] {
        appState.profiles.isEmpty ? [appState.activeProfile] : appState.profiles
    }

    /// The profiles that get a gold dot. The selected chip never shows one.
    /// Exact match, as the chip's own `isSelected`.
    static func unreadProfiles(_ appState: AppState) -> Set<String> {
        appState.profilesWithUnread(among: profiles(appState).filter { $0 != appState.activeProfile })
    }

    /// What this strip draws, from the same value the tests read.
    private var stripStyle: V2SessionsBarControls.StripStyle {
        V2SessionsBarControls.stripStyle(profiles: profilesPreference, allChipDrawn: allSelected)
    }

    var body: some View {
        rows
            .sheet(item: $overview, onDismiss: {
                guard let next = editAfterOverview else { return }
                editAfterOverview = nil
                if let far = next.dashboardID {
                    // Another combined dashboard's bot's editor opens once the switch there has landed.
                    Task { @MainActor in
                        guard let onScreen = await appState.switchToCombinedDashboardAndFindBot(next.bot, in: far) else { return }
                        editedBot = .edit(onScreen)
                    }
                } else {
                    editedBot = .edit(next.bot)
                }
            }) { item in
                overviewSheet(item)
            }
            .sheet(item: $editedBot, onDismiss: {
                // Shown once the sheet is gone: an alert can't come up over it.
                editBotWarning = pendingEditBotWarning
                pendingEditBotWarning = nil
            }) { mode in
                BotEditorSheet(mode: mode) { _, warning, _, _ in pendingEditBotWarning = warning }
                    .environmentObject(appState)
            }
            .alert(AppLocalization.string("Edit Bot"), isPresented: Binding(
                get: { editBotWarning != nil }, set: { if !$0 { editBotWarning = nil } }
            )) {
                Button(AppLocalization.string("OK"), role: .cancel) { editBotWarning = nil }
            } message: {
                Text(verbatim: editBotWarning ?? "")
            }
    }

    @ViewBuilder private var rows: some View {
        if stripStyle != .strip {
            // No scrolling row or widest-name reservation: the user opted
            // out of the one-tap strip to give this space back to the bar.
            HStack(spacing: 8) {
                if stripStyle == .allChip {
                    allChip
                } else {
                    chip(appState.activeProfile, unread: !unread.isEmpty, order: .fixed)
                }
            }
            .padding(.vertical, 2)
            // A full-width context (a stacked Chats bar, Tasks, Settings) puts
            // the lone chip on the row's leading edge as the strip does rather
            // than centering it; the one-row candidate stays content-sized, so
            // ViewThatFits still measures it as it is.
            .frame(maxWidth: scrolls ? .infinity : nil, alignment: .leading)
        } else if scrolls {
            let order = rowOrder
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    chips(order)
                        .padding(.horizontal, edgeBleed)
                }
                .scrollClipDisabled()
                // Too few to fill the row: they start at the leading edge
                // instead of centering.
                .defaultScrollAnchor(.leading)
                .mask { edgeFade }
                .padding(.horizontal, -edgeBleed)
                // A new strip (launch, or the bar turning to two rows)
                // starts at the first profile; bring the selected one in.
                // After the first layout pass, or the scroll does nothing.
                .onAppear {
                    let id = selectedChipID(order)
                    Task { @MainActor in proxy.scrollTo(id, anchor: .center) }
                }
                // In a group, the chip is the dashboard's and the profile's:
                // a switch to another dashboard on the same profile name
                // scrolls to that dashboard's, never the one just left
                // (Eric, 2026-11-16: the strip bounced off the pick).
                .onChange(of: selectedChipID(order)) { _, id in
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        } else {
            chips(rowOrder)
                .padding(.trailing, widestNameSlack)
        }
    }

    /// The selected profile's chip: in a group, keyed by its dashboard too.
    private func selectedChipID(_ order: RowOrder) -> String {
        if !order.group.isEmpty, let farFocus { return farFocus.chipID }
        return order.group.isEmpty ? appState.activeProfile
            : CombinedBotsHomeOrder.key(appState.activeDashboardID, appState.activeProfile)
    }

    /// A combined group: every dashboard's profiles in one row, in the
    /// group's order, each with its dashboard's badge (Eric, 2026-11-16),
    /// in Chats, Tasks and Settings alike (Eric, 2026-11-25: Tasks and
    /// Settings had no way to another dashboard's profiles). Empty outside
    /// a group, and until another dashboard's profiles are known.
    private var groupChips: [CombinedProfileChip] {
        let chips = appState.combinedProfileStrip(own: profiles)
        return chips.contains(where: \.isOther) ? chips : []
    }

    private func chips(_ order: RowOrder) -> some View {
        let group = order.group
        return HStack(spacing: 8) {
            if showsAllChip {
                allChip
                    .id(Self.allChipID)
            }
            if group.isEmpty {
                ForEach(profiles, id: \.self) { profile in
                    chip(profile, unread: unread.contains(profile), order: order)
                        .modifier(dragging(profile, order: order, picture: picture(profile, name: appState.profileDisplayName(profile))))
                        .id(profile)
                }
            } else {
                let avatars = otherAvatars(group)
                ForEach(group) { item in
                    if item.isOther, let dashboardID = item.dashboardID {
                        otherChip(item.profile, in: dashboardID, avatar: avatars[item.id], order: order)
                            .modifier(dragging(item.id, order: order, picture: ProfileAvatarView(
                                profile: item.profile, displayName: appState.sessionsBotName(item.profile, on: dashboardID), url: avatars[item.id],
                                size: pictureSize, dashboardID: dashboardID
                            )))
                            .id(item.id)
                    } else {
                        chip(item.profile, unread: unread.contains(item.profile), badge: item.dashboardID, order: order)
                            .modifier(dragging(item.id, order: order, picture: picture(item.profile, name: appState.profileDisplayName(item.profile))))
                            .id(item.id)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .animation(ConduitMotion.overshoot(reduceMotion: reduceMotion), value: appState.activeProfile)
        .animation(ConduitMotion.overshoot(reduceMotion: reduceMotion), value: allSelected)
        .animation(ConduitMotion.overshoot(reduceMotion: reduceMotion), value: farFocus)
    }

    // MARK: - Arranging the row and a chip's Overview (issue 3524)

    /// The chips the row arranges, by their keys in its order: this
    /// dashboard's profiles (Settings > Profiles' order), or in a group
    /// every chip's key (the group's one order, Bots Home's).
    private var arrangedKeys: [String] {
        rowOrder.keys
    }

    /// The row's chips, their keys in its order and whether it arranges,
    /// worked out once for a whole drawing of the row and handed to each
    /// chip. In a group the chips come from `combinedProfileStrip`, which
    /// reads every list of the group, so asking it again for each chip's
    /// drag, menu and moves redid that read many times on every list
    /// refresh (the battery report of 2026-12-10).
    struct RowOrder {
        let group: [CombinedProfileChip]
        let keys: [String]
        /// Only the scrolling or fixed row of every profile arranges: one
        /// chip has nowhere to go.
        let arranges: Bool

        /// The lone chip of a row that doesn't arrange.
        static let fixed = RowOrder(group: [], keys: [], arranges: false)
    }

    private var rowOrder: RowOrder {
        let group = groupChips
        let keys = group.isEmpty ? profiles : group.map(\.id)
        return RowOrder(group: group, keys: keys, arranges: stripStyle == .strip && keys.count > 1)
    }

    /// The chip `key` dropped on `target`'s: it takes that one's place.
    /// Not while a switch runs, when the list under it may change, nor
    /// once the dashboard the drop, menu or action came from (`dashboard`)
    /// is no longer the one on screen, so it never rewrites another's order.
    private func move(_ key: String, onto target: String, from dashboard: UUID?) {
        let keys = arrangedKeys
        guard key != target, keys.contains(key), keys.contains(target),
              appState.activeDashboardID == dashboard,
              !appState.isProfileSwitching, !shell.isPickingProfile else { return }
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            if groupChips.isEmpty {
                appState.moveProfile(key, onto: target)
            } else {
                appState.moveCombinedBot(key, onto: target, shown: keys)
            }
        }
    }

    /// Move Earlier (-1) or Move Later (1) for the chip `key`, or nil at
    /// that end of the row.
    private func step(_ key: String, by step: Int, in order: RowOrder) -> (() -> Void)? {
        let keys = order.keys
        guard order.arranges, let index = keys.firstIndex(of: key), keys.indices.contains(index + step) else { return nil }
        let target = keys[index + step]
        let dashboard = appState.activeDashboardID
        return { move(key, onto: target, from: dashboard) }
    }

    /// A chip's drag and drop, while the row arranges. A drop whose text
    /// is read late (its drag let go of the item) lands only on the
    /// dashboard it started on.
    private func dragging<Picture: View>(_ key: String, order: RowOrder, picture: Picture) -> ProfileChipDrag<some View> {
        let dashboard = appState.activeDashboardID
        return ProfileChipDrag(key: key, enabled: order.arranges, onDrop: { move($0, onto: key, from: dashboard) }) {
            // A drag preview is drawn outside the view's environment: the
            // picture gets AppState handed in (BotPortraitDrag's build 248).
            picture.environmentObject(appState)
        }
    }

    /// The bot a profile chip stands for: this dashboard's, or another
    /// combined dashboard's as last read. Nil while the roster hasn't
    /// named it (bots unavailable on that Hermes): no Overview then.
    private func bot(_ profile: String, in dashboardID: UUID? = nil) -> BotProfile? {
        let roster = dashboardID.map { appState.farBotRoster(in: $0) } ?? appState.shownBotRoster
        return roster.first { appState.profilesMatch($0.name, profile) }
    }

    /// What a chip's menu says and does: its profile's name over its
    /// model, Overview, and the moves along the row.
    private func menuItems(_ profile: String, key: String, in dashboardID: UUID? = nil, order: RowOrder) -> ProfileChipMenuItems {
        let bot = bot(profile, in: dashboardID)
        let model = bot?.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProfileChipMenuItems(
            // Another dashboard's main profile goes by its own name there.
            name: bot?.displayLabel ?? dashboardID.map { appState.farBotName(profile, on: $0) } ?? appState.profileDisplayName(profile),
            model: model?.isEmpty == false ? model : nil,
            onOverview: bot.map { bot -> () -> Void in { showOverview(bot, in: dashboardID) } },
            onMoveEarlier: step(key, by: -1, in: order),
            onMoveLater: step(key, by: 1, in: order)
        )
    }

    /// The menu's items as VoiceOver actions, as Bots Home's portraits
    /// offer their moves.
    @ViewBuilder private func menuActions(_ items: ProfileChipMenuItems) -> some View {
        if let onOverview = items.onOverview {
            Button(AppLocalization.string("Overview"), action: onOverview)
        }
        if let onMoveEarlier = items.onMoveEarlier {
            Button(AppLocalization.string("Move Earlier"), action: onMoveEarlier)
        }
        if let onMoveLater = items.onMoveLater {
            Button(AppLocalization.string("Move Later"), action: onMoveLater)
        }
    }

    private func showOverview(_ bot: BotProfile, in dashboardID: UUID?) {
        Haptics.light()
        guard let dashboardID else {
            overview = ProfileChipOverview(bot: bot, dashboardID: nil)
            return
        }
        // Through its kept connection, else after a switch there, as Bots
        // Home's Info on another dashboard's bot.
        appState.openCombinedBotOverview(bot, in: dashboardID) { shown, far in
            overview = ProfileChipOverview(bot: shown, dashboardID: far)
        }
    }

    private func overviewSheet(_ item: ProfileChipOverview) -> some View {
        let far = item.dashboardID
        let bot = item.bot
        // Edit Bot for another combined dashboard's bot opens on its own dashboard (the switch happens once the
        // overview has closed, then its editor opens there) and is offered on its own kept connection, as its
        // menu is; this dashboard's bot's on this one's.
        let canEdit = far.map { appState.canManageCombinedBot(bot, in: $0) }
            ?? (appState.botModePhase == .available && appState.isConnected)
        return BotOverviewSheet(
            work: appState.workStore(for: far),
            needsYou: appState.needsYou,
            profile: bot.name,
            farDashboardID: far,
            onEdit: canEdit
                ? { (edited: BotProfile) in
                    editAfterOverview = PendingOverviewEdit(bot: edited, dashboardID: far)
                    overview = nil
                } : nil,
            onChat: {
                overview = nil
                if let far {
                    appState.openCombinedBot(bot, in: far, zooms: false)
                } else {
                    appState.openBotChatFromHome(bot, zooms: false)
                }
            },
            onClose: { overview = nil }
        )
        .environmentObject(appState)
    }

    /// Opaque except the outer `edgeBleed`, which fades to clear. Taller
    /// than the strip so the glass capsule's edge and the unread dots
    /// aren't clipped.
    private var edgeFade: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: edgeBleed)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: edgeBleed)
        }
        .padding(.vertical, -8)
    }

    /// How much wider the selected chip would be with the longest name, so
    /// the fixed row measures the same whichever profile is selected. A
    /// little over, since UIKit's metrics can trail SwiftUI's text by a
    /// point or two.
    private var widestNameSlack: CGFloat {
        let names = profiles.map { appState.profileDisplayName($0) } + (showsAllChip ? [Self.allTitle] : [])
        let widest = names.map(nameWidth).max() ?? 0
        let selected = allSelected ? Self.allTitle
            : farFocus.map { appState.sessionsBotName($0.profile, on: $0.dashboardID) }
                ?? appState.profileDisplayName(appState.activeProfile)
        return max(0, widest - nameWidth(selected)) + 4
    }

    private static var allTitle: String { AppLocalization.string("All") }

    /// The selected chip's name width: subheadline semibold at the bar's
    /// text size.
    private func nameWidth(_ name: String) -> CGFloat {
        let category = UIContentSizeCategory(min(dynamicTypeSize, .pinnedChromeCap))
        let size = UIFont.preferredFont(
            forTextStyle: .subheadline,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category)
        ).pointSize
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        return ceil((name as NSString).size(withAttributes: [.font: font]).width)
    }

    /// One view per profile whichever is selected, so a switch moves the
    /// glass capsule and the name across instead of swapping two different
    /// buttons (which also reloaded both pictures).
    /// The pictures this phone saved for the other dashboards' profiles:
    /// the ones Bots Home's read of that dashboard already holds, so a
    /// redraw lists no folder; the folder only when that read lacks a
    /// profile's exact spelling (a picture saved since, or another case).
    private func otherAvatars(_ chips: [CombinedProfileChip]) -> [String: URL] {
        var urls: [String: URL] = [:]
        for id in Set(chips.filter(\.isOther).compactMap(\.dashboardID)) {
            let roster = appState.combinedDashboardBots[id]?.avatars ?? [:]
            var saved: [String: URL]?
            for chip in chips where chip.dashboardID == id {
                urls[chip.id] = AppState.avatar(in: roster, saved: {
                    if let saved { return saved }
                    let listed = appState.profileAppearanceStore.loadAvatarURLs(dashboardID: id)
                    saved = listed
                    return listed
                }(), for: chip.profile)
            }
        }
        return urls
    }

    /// Counts picks across every strip (Chats, Tasks, Settings): a far
    /// face, one of this dashboard's, or All. A switch started for an
    /// earlier pick (the strip's own far switch, or Projects' over a far
    /// narrowing) stops before it commits.
    @MainActor static var farPickGeneration = 0

    /// Another combined dashboard's profile: its picture, dimmed as an
    /// unselected chip, with the dashboard's badge and what waits there. On
    /// Chats a tap narrows All to that profile's chats there, in place with
    /// no switch, while that dashboard is kept connected
    /// (`focusChatsOnFarProfile`), its chip then the selected one with its
    /// name; otherwise (and on Projects, Tasks and Settings) it switches to that
    /// dashboard (through its kept connection), then to the profile, as a
    /// pick on one dashboard does.
    private func otherChip(_ profile: String, in dashboardID: UUID, avatar: URL?, order: RowOrder) -> some View {
        let waiting = (needsYou.otherDashboards[dashboardID] ?? [])
            .filter { appState.profilesMatch($0.profile, profile) }.count
        let dashboardName = appState.combinedDashboardBadge(dashboardID)?.name ?? ""
        let items = menuItems(profile, key: CombinedBotsHomeOrder.key(dashboardID, profile), in: dashboardID, order: order)
        let isSelected = farFocus == ChatsFarProfileFocus(dashboardID: dashboardID, profile: profile)
        // Named as its own dashboard names it (its saved and roster names).
        let name = appState.sessionsBotName(profile, on: dashboardID)
        return Button {
            Haptics.selection()
            // Chats: in place, no switch. The last tap wins over a pick
            // kept for after a running switch, as All's does.
            let chatsInPlace = showsAllChip && showsFarChatsInPlace
            if chatsInPlace || showsTasksInPlace {
                Self.farPickGeneration += 1
                if isSelected { return }
                let inPlace = chatsInPlace
                    ? appState.focusChatsOnFarProfile(profile, in: dashboardID)
                    : appState.focusTasksOnFarProfile(profile, in: dashboardID)
                if inPlace {
                    shell.dropQueuedProfilePick()
                    return
                }
            }
            // Of two far picks in a row, from any tab's strip, only the
            // last switches: an earlier one whose list read ends later
            // would otherwise land on its dashboard after it.
            Self.farPickGeneration += 1
            let generation = Self.farPickGeneration
            Task { @MainActor in
                guard await appState.switchForCombinedProfile(
                    in: dashboardID,
                    profile: profile,
                    stillWanted: { Self.farPickGeneration == generation }
                ) else { return }
                // A newer far pick started while this switch ran.
                guard Self.farPickGeneration == generation else { return }
                // Picked by the name its own list gives, never one it
                // doesn't list (issue 2646).
                if !appState.profilesMatch(appState.activeProfile, profile),
                   let listed = appState.profiles.first(where: { appState.profilesMatch($0, profile) }) {
                    shell.pickProfile(listed)
                }
            }
        } label: {
            HStack(spacing: 7) {
                ProfileAvatarView(profile: profile, displayName: name, url: avatar, size: pictureSize, dashboardID: dashboardID)
                    .opacity(isSelected ? 1 : 0.62)
                    .overlay {
                        BotFaceShape()
                            .strokeBorder(Color.conduitAccent, lineWidth: 1.5)
                            .opacity(isSelected ? 1 : 0)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        CombinedDashboardBadge(dashboardID: dashboardID, size: 14)
                            .offset(x: 2, y: 2)
                            .accessibilityHidden(true)
                    }
                    .overlay(alignment: .topTrailing) {
                        if waiting > 0 {
                            NeedsYouCountBadge(count: waiting)
                                .offset(x: 5, y: -4)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                if isSelected {
                    Text(name)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .transition(.opacity.combined(with: .scale(scale: 0.7, anchor: .leading)))
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, isSelected ? 12 : 3)
            .padding(.vertical, 3)
            .background {
                if isSelected {
                    Color.clear
                        .conduitGlassControl(cornerRadius: pillRadius, interactive: false)
                        .matchedGeometryEffect(id: "selectedProfile", in: selection)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .modifier(DashboardSwitchMenu(enabled: false, profileItems: items))
        .accessibilityActions { menuActions(items) }
        .accessibilityIdentifier("v2.profile.\(dashboardID.uuidString).\(profile)")
        .accessibilityLabel(AppLocalization.string("\(name) profile", table: .chat))
        .accessibilityValue(Self.spokenValue(waiting: waiting, also: dashboardName.isEmpty ? nil : dashboardName))
        // The face already shown: a tap does nothing, so no hint.
        .accessibilityHint(isSelected ? "" : farChipHint(in: dashboardID))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// What a far chip's tap does: shows that profile in place while its
    /// dashboard is kept connected (Chats, Tasks), else switches there.
    private func farChipHint(in dashboardID: UUID) -> String {
        let inPlace = appState.runtime(for: dashboardID)?.isConnected == true
        if inPlace, showsAllChip, showsFarChatsInPlace { return AppLocalization.string("Shows this profile's chats", table: .chat) }
        if inPlace, showsTasksInPlace { return AppLocalization.string("Shows this profile's tasks", table: .chat) }
        return AppLocalization.string("Switches to that dashboard and this profile", table: .chat)
    }

    private func chip(_ profile: String, unread: Bool, badge: UUID? = nil, order: RowOrder) -> some View {
        let name = appState.profileDisplayName(profile)
        let isSelected = !allSelected && farFocus == nil && profile == appState.activeProfile
        let waiting = needsYou.count(for: profile, matches: appState.profilesMatch)
        // One chip stands for the active profile, so its gold dot means
        // another profile's unread chats: say which, rather than sounding
        // like this profile's own.
        let unreadValue = unread
            ? AppLocalization.string(currentOnly ? "Unread in another profile" : "Unread")
            : nil
        let items = menuItems(profile, key: badge.map { CombinedBotsHomeOrder.key($0, profile) } ?? profile, order: order)
        return Button {
            // The newer pick: a far switch still on its way stops.
            Self.farPickGeneration += 1
            // While a switch runs, every chip is a pick the shell keeps for
            // when it ends (`V2QueuedProfilePick`), the one on screen too.
            let switching = appState.isProfileSwitching || shell.isPickingProfile
            if farFocus != nil, !switching, showsTasksInPlace {
                // Back from a far profile's Tasks to one here.
                Haptics.selection()
                appState.clearTasksFarProfile()
                if profile != appState.activeProfile { shell.pickProfile(profile) }
            } else if farFocus != nil, !switching {
                // Back from a far profile to one here: All narrowed to it,
                // as a pick from All does.
                Haptics.selection()
                if profile == appState.activeProfile {
                    appState.setAllProfilesChatsOn(false)
                } else {
                    appState.clearChatsFarProfile()
                    shell.pickProfileLeavingAll(profile)
                }
            } else if currentOnly {
                // The one chip is the active profile: a tap while a switch
                // runs is kept like any other, and otherwise it opens the
                // profiles list, which switches as well as manages.
                if switching {
                    shell.pickProfile(profile)
                } else {
                    onManage()
                }
            } else if isSelected, !switching {
                onManage()
            } else if allSelected, profile == appState.activeProfile, !switching {
                // Back to this profile's own list: nothing to switch.
                Haptics.selection()
                appState.setAllProfilesChatsOn(false)
            } else {
                // The shell turns All off as the switch starts, and during
                // a call only once the user accepts, so Cancel leaves the
                // list as it was (V2Shell.pickProfile). A pick while a
                // switch runs is only kept for later and asks nothing, so
                // All goes off now, as before, and a far profile's
                // narrowing with it.
                if allSelected || (farFocus != nil && showsAllChip), switching {
                    appState.setAllProfilesChatsOn(false)
                    shell.pickProfile(profile)
                } else if farFocus != nil, switching {
                    // Tasks: back to this dashboard's, the pick kept.
                    appState.clearTasksFarProfile()
                    shell.pickProfile(profile)
                } else if allSelected {
                    shell.pickProfileLeavingAll(profile)
                } else {
                    shell.pickProfile(profile)
                }
            }
        } label: {
            HStack(spacing: 7) {
                picture(profile, name: name)
                    .opacity(isSelected ? 1 : 0.62)
                    .overlay {
                        BotFaceShape()
                            .strokeBorder(Color.conduitAccent, lineWidth: 1.5)
                            .opacity(isSelected ? 1 : 0)
                    }
                    // In a combined group's strip, every profile carries its
                    // dashboard's badge, this one's too.
                    .overlay(alignment: .bottomTrailing) {
                        if let badge {
                            CombinedDashboardBadge(dashboardID: badge, size: 14)
                                .offset(x: 2, y: 2)
                                .accessibilityHidden(true)
                        }
                    }
                    // Another profile's unread. With one chip the waiting
                    // badge owns the top-trailing corner, so the dot moves
                    // to the bottom corner rather than hiding under it.
                    .overlay(alignment: currentOnly ? .bottomTrailing : .topTrailing) {
                        if unread {
                            Circle()
                                .fill(Color.conduitAccent)
                                .frame(width: 9, height: 9)
                                .overlay { Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 1) }
                                .offset(x: 1, y: currentOnly ? 1 : -1)
                                .transition(.opacity)
                        }
                    }
                    // Chats waiting on the user there (issue 1705): on
                    // every chip, the selected one too, over the unread dot.
                    .overlay(alignment: .topTrailing) {
                        if waiting > 0 {
                            NeedsYouCountBadge(count: waiting)
                                .offset(x: 5, y: -4)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                if isSelected {
                    Text(name)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        // A fixed row reserves the widest name so its layout
                        // never moves; one chip has no row to keep still, so
                        // a long name truncates inside the bar instead.
                        .fixedSize(horizontal: !currentOnly, vertical: false)
                        .transition(.opacity.combined(with: .scale(scale: 0.7, anchor: .leading)))
                    if currentOnly {
                        Image(systemName: "chevron.down")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, isSelected ? 12 : 3)
            .padding(.vertical, 3)
            .background {
                if isSelected {
                    Color.clear
                        .conduitGlassControl(cornerRadius: pillRadius, interactive: false)
                        .matchedGeometryEffect(id: "selectedProfile", in: selection)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        // Tappable while a switch runs: the shell keeps the tap for when
        // it ends (`V2QueuedProfilePick`).
        .buttonStyle(PressableButtonStyle())
        .modifier(DashboardSwitchMenu(enabled: profile == appState.activeProfile, profileItems: items))
        .accessibilityActions { menuActions(items) }
        .accessibilityIdentifier(isSelected ? "sidebar.workspace" : "v2.profile.\(profile)")
        .accessibilityLabel(AppLocalization.string("\(name) profile", table: .chat))
        .accessibilityValue(Self.spokenValue(waiting: waiting, also: unreadValue))
        .accessibilityHint(currentOnly || (isSelected && !(appState.isProfileSwitching || shell.isPickingProfile)) ? AppLocalization.string("Manage profiles", table: .chat) : AppLocalization.string("Switches to this profile", table: .chat))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// All: up to three of its profiles' pictures, overlapping, and its
    /// name while selected. It shares the glass capsule with the profile
    /// chips, so choosing it slides the capsule over.
    private var allChip: some View {
        let isSelected = allSelected
        let shown = Array(appState.allProfilesIncluded.prefix(3))
        // Alone on the bar, All is the only chip left to carry what waits in
        // the profiles it lists (issue 1705). Beside the profile chips each
        // of those carries its own count, so summing here would count twice.
        let waiting = stripStyle == .allChip
            ? Self.waiting(in: appState.allProfilesIncluded, needsYou: needsYou, matches: appState.profilesMatch)
            : 0
        return Button {
            Haptics.selection()
            // The last tap wins: a profile kept for after a running switch
            // no longer goes, nor a far switch still on its way.
            Self.farPickGeneration += 1
            shell.dropQueuedProfilePick()
            if isSelected {
                onChooseAll()
            } else {
                appState.setAllProfilesChatsOn(true)
            }
        } label: {
            HStack(spacing: 7) {
                ZStack(alignment: .leading) {
                    ForEach(Array(shown.enumerated()), id: \.element) { index, profile in
                        ProfileAvatarView(
                            profile: profile,
                            displayName: appState.profileDisplayName(profile),
                            url: appState.profileAvatarURL(for: profile),
                            size: 22
                        )
                        .offset(x: CGFloat(index) * 6)
                        .zIndex(Double(shown.count - index))
                    }
                }
                .frame(width: pictureSize, height: pictureSize, alignment: .leading)
                .opacity(isSelected ? 1 : 0.62)
                .overlay(alignment: .bottomTrailing) {
                    if currentOnly && !unread.isEmpty {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 9, height: 9)
                            .overlay { Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 1) }
                            // The waiting badge takes the picture's top
                            // corner, so the dot sits at the bottom as the
                            // single profile chip's does.
                            .offset(x: 1, y: 1)
                            .accessibilityHidden(true)
                    }
                }
                // Chats waiting on the user in every profile All lists, the
                // same badge a drawn chip carries.
                .overlay(alignment: .topTrailing) {
                    if waiting > 0 {
                        NeedsYouCountBadge(count: waiting)
                            .offset(x: 5, y: -4)
                            .transition(.opacity)
                            .accessibilityHidden(true)
                    }
                }
                if isSelected {
                    Text(Self.allTitle)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity.combined(with: .scale(scale: 0.7, anchor: .leading)))
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, isSelected ? 12 : 3)
            .padding(.vertical, 3)
            .background {
                if isSelected {
                    Color.clear
                        .conduitGlassControl(cornerRadius: pillRadius, interactive: false)
                        .matchedGeometryEffect(id: "selectedProfile", in: selection)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        // The lone chip is the bar's selected chip once All is on, so the
        // saved dashboards hang off it as they do the active profile's chip.
        .modifier(DashboardSwitchMenu(enabled: isSelected, carriesAllProfilesChats: true))
        .accessibilityIdentifier("v2.profile.all")
        .accessibilityLabel(AppLocalization.string("All profiles"))
        .accessibilityValue(Self.spokenValue(
            waiting: waiting,
            also: currentOnly && !unread.isEmpty ? AppLocalization.string("Unread in another profile") : nil
        ))
        .accessibilityHint(isSelected
            ? AppLocalization.string("Chooses which profiles All shows", table: .chat)
            : AppLocalization.string("Shows the chats of several profiles in one list"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func picture(_ profile: String, name: String) -> some View {
        ProfileAvatarView(
            profile: profile,
            displayName: name,
            url: appState.profileAvatarURL(for: profile),
            size: pictureSize
        )
    }
}

/// A chip's long-press menu. A profile chip's starts with its own items
/// (issue 3524): its name, Overview with its model, and the moves along the
/// row. The active profile's chip (selected, or under All) then lists the
/// other saved dashboards, for moving to another Hermes without opening
/// Settings (#288 in the notifier repo). Only with two or more saved; the
/// Profiles sheet lists them too.
private struct DashboardSwitchMenu: ViewModifier {
    /// The strip's updates, as the strip.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.layoutDirection) private var layoutDirection
    let enabled: Bool
    /// A profile chip's own items (issue 3524), above the saved dashboards.
    var profileItems: ProfileChipMenuItems? = nil
    /// The All chip's menu: a switch carries All to the next dashboard
    /// (issue 3903). A profile chip's, in Chats or anywhere else, keeps the
    /// next dashboard's own choice.
    var carriesAllProfilesChats = false
    /// A switch picked during a call, waiting on the user's answer (issue 2390).
    @State private var pendingCallEndingSwitch: CallEndingSwitch?

    func body(content: Content) -> some View {
        // Always attached, with the items gated: switching the modifier on
        // and off would rebuild the chip as it becomes (or stops being) the
        // selected one, under its matched-geometry capsule. An empty menu
        // doesn't open.
        content.contextMenu {
            if let items = profileItems, items.hasActions {
                Section {
                    if let onOverview = items.onOverview {
                        Button(action: onOverview) {
                            Label {
                                Text(AppLocalization.string("Overview"))
                                if let model = items.model {
                                    Text(verbatim: model)
                                }
                            } icon: {
                                Image(systemName: "info.circle")
                            }
                        }
                    }
                    // The row runs right to left there: earlier is rightward.
                    if let onMoveEarlier = items.onMoveEarlier {
                        Button(action: onMoveEarlier) {
                            Label(AppLocalization.string("Move Earlier"), systemImage: layoutDirection == .rightToLeft ? "arrow.right" : "arrow.left")
                        }
                    }
                    if let onMoveLater = items.onMoveLater {
                        Button(action: onMoveLater) {
                            Label(AppLocalization.string("Move Later"), systemImage: layoutDirection == .rightToLeft ? "arrow.left" : "arrow.right")
                        }
                    }
                } header: {
                    Text(verbatim: items.name)
                }
            }
            let others = appState.savedDashboardRegistry.dashboards.filter { $0.id != appState.activeDashboardID }
            if enabled && !others.isEmpty {
                Section(AppLocalization.string("Saved Dashboards")) {
                    ForEach(others) { dashboard in
                        Button {
                            Haptics.medium()
                            appState.switchEndingCall(to: dashboard.label, dashboard: dashboard.id, pending: &pendingCallEndingSwitch) {
                                // Picked from All, the next dashboard opens
                                // on its All too (issue 3903).
                                if carriesAllProfilesChats { appState.carryAllProfilesChats(to: dashboard.id) }
                                Task { await appState.switchDashboard(to: dashboard.id) }
                            }
                        } label: {
                            Label {
                                Text(verbatim: dashboard.label)
                                // A combined dashboard says how it is
                                // beside this one (stage 3c).
                                if let status = appState.combinedDashboardStatus(dashboard.id) {
                                    Text(verbatim: status.label)
                                }
                            } icon: {
                                Image(systemName: "server.rack")
                            }
                        }
                    }
                }
            }
        }
        .callEndingSwitchConfirmation($pendingCallEndingSwitch)
    }
}

/// What a profile chip's menu offers (issue 3524).
struct ProfileChipMenuItems {
    /// Its profile's name, the menu's heading.
    let name: String
    /// Its bot's model, under Overview.
    let model: String?
    /// Its bot's overview; nil while no roster names its bot.
    let onOverview: (() -> Void)?
    /// The moves along the row; nil at that end, or with one chip drawn.
    let onMoveEarlier: (() -> Void)?
    let onMoveLater: (() -> Void)?

    var hasActions: Bool { onOverview != nil || onMoveEarlier != nil || onMoveLater != nil }
}

/// A chip's Overview sheet: its bot, on this dashboard (nil) or another.
struct ProfileChipOverview: Identifiable {
    let bot: BotProfile
    let dashboardID: UUID?

    var id: String { CombinedBotsHomeOrder.key(dashboardID, bot.name) }
}

/// A profile chip lifted by a touch and hold that moves, and dropped on
/// another chip, whose place it takes (issue 3524). It carries Bots Home's
/// portrait payload, a profile and its bot being one, so text from another
/// app is never taken for a chip. `enabled` follows only how many chips
/// the row arranges, never a running switch (the drop refuses those), so
/// the chip isn't rebuilt under its matched-geometry capsule mid-switch.
struct ProfileChipDrag<Preview: View>: ViewModifier {
    let key: String
    let enabled: Bool
    let onDrop: (String) -> Void
    @ViewBuilder let preview: () -> Preview
    @State private var targeted = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .onDrag {
                    BotDragPayload.lift(key)
                } preview: {
                    preview()
                }
                .onDrop(of: [UTType.text], delegate: LiftedBotDrop(
                    entered: { targeted = true },
                    exited: { targeted = false },
                    perform: { dragged in
                        onDrop(dragged)
                        return true
                    }
                ))
                // The chip it would take the place of swells a little.
                .scaleEffect(targeted ? 1.12 : 1)
                .animation(.easeOut(duration: 0.15), value: targeted)
        } else {
            content
        }
    }
}

/// One glass capsule holding a row of icon buttons (the Chats top bar's
/// view toggle, filter and new chat).
struct V2ControlCapsule<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 2)
        .conduitGlassControl(cornerRadius: 22, interactive: false)
    }
}

/// An icon inside `V2ControlCapsule`: a 36 pt glyph in a 44 pt target.
struct V2CapsuleIcon: View {
    let systemImage: String
    var dot: Color? = nil
    /// The control's on state (Projects showing): the glyph turns gold.
    var tint: Color? = nil

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 16, weight: .semibold))
            .conduitFixedGlyph()
            .foregroundStyle(tint ?? Color.primary)
            .frame(width: 36, height: 36)
            .overlay(alignment: .topTrailing) {
                if let dot {
                    Circle()
                        .fill(dot)
                        .frame(width: 8, height: 8)
                        .offset(x: -5, y: 6)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

/// The root screens' backdrop: drifting while its tab is on screen, its warm
/// glow in the active profile's color, or in `glowProfile`'s when given.
struct V2Backdrop: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.v2Shell) private var shell
    var drifts = true
    /// A tab root's backdrop (Chats, Bots): it also holds still while a chat
    /// or page is pushed over the root, which draws its own.
    var isTabRoot = false
    /// The profile whose color the glow takes instead of the active one: the
    /// open chat's, so a Bot Chat glows in its bot's color. Its window
    /// background follows it (desktop#1265).
    var glowProfile: String?
    /// The dashboard `glowProfile` is on, when it isn't the active one (a far chat).
    var glowDashboard: UUID?
    /// Shows the Everywhere window background: a room has no one bot.
    var everywhere = false

    var body: some View {
        // A capsule tab hidden behind the selected one holds still.
        let covered = isTabRoot && shell.isRootCovered
        let profile = glowProfile ?? appState.activeProfile
        ConduitBackdrop(
            drifts: drifts && shell.isTabActive && !covered,
            glowTint: appState.profileGlowTint(profile),
            backgroundOwner: ConduitBackgroundOwner(dashboard: glowDashboard ?? appState.activeDashboardID, profile: profile),
            everywhere: everywhere
        )
    }
}

/// A sliding two-way glass segmented control (Tasks: Board | Scheduled).
///
/// The highlight is one capsule that slides to the selected segment, keyed
/// on the selection itself rather than on the tap's transaction, so it moves
/// even when the selection is stored somewhere that drops the transaction
/// (an `@AppStorage` write does).
struct V2SegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    /// An option with something waiting on the user, while it isn't the one shown.
    var waiting: Value?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    private let spacing: CGFloat = 2

    private var selectedIndex: Int? {
        options.firstIndex { $0.value == selection }
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = index == selectedIndex
                let waits = !isSelected && option.value == waiting
                Button {
                    selection = option.value
                } label: {
                    Text(option.title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .overlay(alignment: .topTrailing) {
                            if waits { NeedsYouDot(size: 7).offset(x: 10).accessibilityHidden(true) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityValue(waits ? AppLocalization.string("Needs you") : "")
                .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
            }
        }
        .background(alignment: .leading) {
            GeometryReader { proxy in
                let count = CGFloat(max(options.count, 1))
                let width = (proxy.size.width - spacing * (count - 1)) / count
                // An offset doesn't mirror on its own: right to left, the
                // first segment is the rightmost.
                let step = layoutDirection == .rightToLeft ? -(width + spacing) : width + spacing
                if let selectedIndex {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: width)
                        .offset(x: CGFloat(selectedIndex) * step)
                }
            }
        }
        .animation(ConduitMotion.overshoot(reduceMotion: reduceMotion), value: selectedIndex)
        .padding(3)
        .conduitGlassControl(cornerRadius: 21, interactive: false)
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
    }
}


extension V2ProfileStrip {
    /// A chip's spoken value: what waits there, then what else the chip
    /// says (its unread line, which the one chip words as another
    /// profile's, or another dashboard's name).
    static func spokenValue(waiting: Int, also: String?) -> String {
        [waiting > 0 ? AppLocalization.string("\(Int(waiting)) waiting on you", table: .chat) : nil, also]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// What waits across the profiles All lists: the lone All chip's count.
    static func waiting(in profiles: [String], needsYou: NeedsYouStore,
                        matches: (String, String) -> Bool) -> Int {
        profiles.reduce(0) { $0 + needsYou.count(for: $1, matches: matches) }
    }
}

/// Edit Bot tapped in a chip's overview, opened once it has closed; on another combined dashboard `dashboardID`
/// is that dashboard, which the app switches to first (the editor is the dashboard on screen's).
private struct PendingOverviewEdit {
    let bot: BotProfile
    let dashboardID: UUID?
}
