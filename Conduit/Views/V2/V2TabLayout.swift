//
//  V2TabLayout.swift
//  Conduit
//
//  The tab bar's order and which tabs it shows (issue 2084): Settings >
//  Appearance > Tabs. The first tab shown is the one Conduit opens on, and
//  Pulse, Artifacts, Inbox, Live Pages, Studio and Code can be tabs of their own;
//  otherwise they open from Places, which always stays in the bar (Eric
//  2026-12-15). One stored list holds the order and the hidden tabs
//  together, so a sync never lands half of a change.
//

import SwiftUI

/// The tabs in the user's order, with the ones they hid.
struct V2TabLayout: Equatable {
    /// The stored list: every tab's name in order, a hidden one written
    /// with a leading "-" (`["chats", "bots", "-tasks", "settings"]`).
    static let key = "conduit.v2.tabs"

    /// The order nobody has changed. Bots comes first: picking a bot and
    /// talking to it is Conduit's home, and direct sessions are a tab over
    /// (designs/bot-mode-coordinator/bots-home-ui.md). Places, the way to
    /// every other page, sits before Settings.
    static let standardOrder: [V2Tab] = [.bots, .chats, .tasks, .places, .settings]

    /// Pages that can be tabs and aren't until the user turns them on.
    static let optional: [V2Tab] = [.pulse, .artifacts, .inbox, .pages, .studio, .code, .pinnedBot]

    /// Every tab there is, in the order an unset list has them: the
    /// optional ones wait before Settings, so one turned on lands there.
    static let allTabs: [V2Tab] = [.bots, .chats, .tasks, .places, .pulse, .artifacts, .inbox, .pages, .studio, .code, .pinnedBot, .settings]

    /// The most tabs the bar shows: five items are what fits beside the
    /// main button on a phone.
    static let mostShown = 5

    /// Tabs the bar always shows. Settings is the only way back to this
    /// choice, Sessions is where a notification, a widget, a link or a
    /// Shortcut puts the chat it opens, and Places is the only way to the
    /// pages that aren't tabs.
    static let alwaysShown: Set<V2Tab> = [.chats, .places, .settings]

    static let standard = V2TabLayout(stored: nil)

    /// Every tab, shown or hidden, in the user's order.
    private(set) var order: [V2Tab]
    private(set) var hidden: Set<V2Tab>
    /// A name this build doesn't know (a tab a newer Conduit added, synced
    /// from another device), with the tab it came after: written back
    /// there, as it came, so saving here neither drops it nor moves it on
    /// the device that knows it.
    struct Unknown: Equatable {
        let token: String
        /// Nil for one that came before every tab this build knows.
        let after: V2Tab?
    }
    private(set) var unknown: [Unknown]

    /// Reads a stored list, forgiving anything odd in it: a name twice
    /// counts once, a tab that can't be hidden isn't, a standard tab the
    /// list leaves out is shown after the ones it names (Places, which
    /// lists from before it don't have, before a Settings that comes last),
    /// an optional one it leaves out is hidden (before a Settings that
    /// comes last, where an unset list has it), and tabs past the most the
    /// bar shows are hidden from the end, so Places takes the place of the
    /// last page a full bar showed.
    init(stored: [String]?) {
        var order: [V2Tab] = []
        var hidden: Set<V2Tab> = []
        var unknown: [Unknown] = []
        for token in stored ?? [] {
            let isHidden = token.hasPrefix("-")
            let name = isHidden ? String(token.dropFirst()) : token
            guard let tab = V2Tab(rawValue: name) else {
                if !name.isEmpty, !unknown.contains(where: { $0.token == token }) {
                    unknown.append(Unknown(token: token, after: order.last))
                }
                continue
            }
            guard !order.contains(tab) else { continue }
            order.append(tab)
            if isHidden, !Self.alwaysShown.contains(tab) { hidden.insert(tab) }
        }
        for tab in Self.standardOrder where !order.contains(tab) {
            if tab == .places, order.last == .settings {
                order.insert(tab, at: order.count - 1)
            } else {
                order.append(tab)
            }
        }
        for tab in Self.optional where !order.contains(tab) {
            order.insert(tab, at: order.last == .settings ? order.count - 1 : order.count)
            hidden.insert(tab)
        }
        for tab in order.reversed() where order.count - hidden.count > Self.mostShown {
            if !Self.alwaysShown.contains(tab), !hidden.contains(tab) { hidden.insert(tab) }
        }
        self.order = order
        self.hidden = hidden
        self.unknown = unknown
    }

    /// The list as stored: each tab, then the unknown names that came
    /// after it, which so travel with it when it moves.
    var stored: [String] {
        var tokens = unknown.filter { $0.after == nil }.map(\.token)
        for tab in order {
            tokens.append(hidden.contains(tab) ? "-" + tab.rawValue : tab.rawValue)
            tokens += unknown.filter { $0.after == tab }.map(\.token)
        }
        return tokens
    }

    /// The tabs the bar lists, in order.
    var shown: [V2Tab] { order.filter { !hidden.contains($0) } }

    /// The tab Conduit opens on: the first one shown.
    var first: V2Tab { first(without: []) }

    /// The first tab shown that this dashboard has: Pulse isn't one where
    /// the plugin doesn't serve it.
    func first(without unavailable: Set<V2Tab>) -> V2Tab {
        shown.first { !unavailable.contains($0) } ?? .chats
    }

    /// The bar's tabs while `selected` is showing. A hidden tab something
    /// else opened (a link to a task with Tasks hidden, a Bot Chat kept
    /// from before Bots was hidden) stands in the bar, in its place, until
    /// the reader leaves it: a screen with no selected tab in the bar would
    /// read as lost. A tab this dashboard doesn't have (`unavailable`)
    /// stays out the same way.
    func bar(selected: V2Tab, without unavailable: Set<V2Tab> = []) -> [V2Tab] {
        order.filter { (!hidden.contains($0) && !unavailable.contains($0)) || $0 == selected }
    }

    /// The tabs made with the shell, before anyone opens them: the one it
    /// opens on, Sessions (where a chat opened from outside is pushed) and
    /// Bots while the bar shows it. A hidden Bots isn't made until
    /// something opens it.
    func madeAtLaunch(opensOn: V2Tab) -> Set<V2Tab> {
        var tabs: Set<V2Tab> = [opensOn, .chats]
        if !hidden.contains(.bots) { tabs.insert(.bots) }
        return tabs
    }

    /// The bar as nobody has changed it, wherever the hidden pages wait.
    var isStandard: Bool { shown == Self.standardOrder }

    func canHide(_ tab: V2Tab) -> Bool { !Self.alwaysShown.contains(tab) }

    /// Whether a hidden tab can be turned on: the bar has room for it.
    func canShow(_ tab: V2Tab) -> Bool { hidden.contains(tab) && shown.count < Self.mostShown }

    func isHidden(_ tab: V2Tab) -> Bool { hidden.contains(tab) }

    /// Whether Edit Tabs' switch for `tab` can be flipped on a dashboard
    /// without the `unavailable` tabs. A hidden tab goes on only when the
    /// bar has room and this dashboard has the page; a shown one comes off
    /// anywhere, so a Pulse this dashboard lacks can give back its place
    /// (issue 2432).
    func canSwitch(_ tab: V2Tab, without unavailable: Set<V2Tab>) -> Bool {
        guard canHide(tab) else { return false }
        guard hidden.contains(tab) else { return true }
        return canShow(tab) && !unavailable.contains(tab)
    }

    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
    }

    mutating func setHidden(_ tab: V2Tab, _ isHidden: Bool) {
        if isHidden {
            guard canHide(tab) else { return }
            hidden.insert(tab)
        } else {
            guard canShow(tab) else { return }
            hidden.remove(tab)
        }
    }

    /// Back to the standard order with every tab shown.
    mutating func reset() {
        order = Self.allTabs
        hidden = Set(Self.optional)
    }
}

/// The saved tab layout, published only when it changes: the shell, both
/// bars, the menu bar's ⌘1 to ⌘5 and the Keyboard Shortcuts sheet follow it.
/// Read here rather than through `@AppStorage`, which redraws its view on
/// every write to the defaults, whatever the key.
@MainActor
final class V2TabLayoutStore: ObservableObject {
    static let shared = V2TabLayoutStore()

    @Published private(set) var layout: V2TabLayout
    /// Tabs the dashboard in use doesn't have: Pulse where the plugin
    /// doesn't serve it. The shell says which.
    @Published private(set) var unavailable: Set<V2Tab> = []

    /// The tabs the bar lists and the ⌘ keys count: the ones shown that
    /// this dashboard has.
    var tabs: [V2Tab] { layout.shown.filter { !unavailable.contains($0) } }

    private let defaults: UserDefaults
    private var defaultsObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        layout = V2TabLayout(stored: defaults.stringArray(forKey: V2TabLayout.key))
        // A write from elsewhere: Sync across devices bringing another
        // device's layout. No queue, as SyncedPreferencesController: with
        // `queue: .main` a write off the main thread waits on main.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    /// Saves the layout and publishes it at once.
    func save(_ layout: V2TabLayout) {
        guard layout != self.layout else { return }
        self.layout = layout
        defaults.set(layout.stored, forKey: V2TabLayout.key)
    }

    func setAvailable(_ tab: V2Tab, _ isAvailable: Bool) {
        guard unavailable.contains(tab) == isAvailable else { return }
        if isAvailable { unavailable.remove(tab) } else { unavailable.insert(tab) }
    }

    func reload() {
        let stored = V2TabLayout(stored: defaults.stringArray(forKey: V2TabLayout.key))
        if stored != layout { layout = stored }
    }
}

/// Settings > Appearance > Tabs' sheet: the tabs with drag handles and a
/// switch on each one that can be hidden.
struct V2TabsOrderSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = V2TabLayoutStore.shared
    @ObservedObject private var pinnedBotStore = PinnedBotStore.shared
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .active

    private var ownBots: [BotProfile] {
        appState.shownBotRoster.filter { !$0.isHiddenByMeta }
    }

    private var combinedSections: [CombinedDashboardBotsSection] {
        appState.otherCombinedDashboardsBots
    }

    var body: some View {
        let layout = store.layout
        let tabs = layout.order
        NavigationStack {
            ConduitList {
                Section {
                    ForEach(Array(tabs.enumerated()), id: \.element) { index, tab in
                        row(tab, in: layout)
                            .accessibilityActions {
                                if index > 0 {
                                    Button(AppLocalization.string("Move up")) {
                                        move(from: [index], to: index - 1)
                                    }
                                }
                                if index < tabs.count - 1 {
                                    Button(AppLocalization.string("Move down")) {
                                        move(from: [index], to: index + 2)
                                    }
                                }
                            }
                    }
                    .onMove { source, destination in
                        move(from: source, to: destination)
                    }
                } footer: {
                    Text(AppLocalization.string("Drag tabs into the order you want, and turn off the ones you don't use. Conduit opens on the first tab. Sessions, Places and Settings always stay in the bar, which holds up to five tabs.", table: .settings))
                }
                pinnedBotSection
                if !layout.isStandard {
                    Section {
                        Button(AppLocalization.string("Reset Tabs", table: .settings)) {
                            Haptics.selection()
                            var next = store.layout
                            next.reset()
                            store.save(next)
                        }
                        .accessibilityIdentifier("settings.tabs.reset")
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(AppLocalization.string("Tabs", table: .settings))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var pinnedBotSection: some View {
        let currentSelection = pinnedBotStore.selection(for: appState.activeDashboardID)
        Section {
            Button {
                Haptics.selection()
                pinnedBotStore.unpin(for: appState.activeDashboardID)
                appState.refreshTabMarks()
            } label: {
                HStack(spacing: 12) {
                    V2TabGlyph(tab: .pinnedBot, size: 18, weight: .semibold)
                        .foregroundStyle(Color.conduitAccent)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    Text(AppLocalization.string("Default"))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if currentSelection == nil {
                        Image(systemName: "checkmark")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .moveDisabled(true)
            .deleteDisabled(true)
            .accessibilityAddTraits(currentSelection == nil ? .isSelected : [])
            .accessibilityIdentifier("settings.tabs.pinnedBot.default")

            ForEach(ownBots) { bot in
                let selected = pinnedBotStore.isPinned(
                    profileName: bot.name,
                    botDashboardID: nil,
                    for: appState.activeDashboardID
                )
                Button {
                    Haptics.selection()
                    pinnedBotStore.pin(
                        profileName: bot.name,
                        botDashboardID: nil,
                        for: appState.activeDashboardID
                    )
                    appState.refreshTabMarks()
                } label: {
                    HStack(spacing: 12) {
                        BotMonogramView(bot: bot, size: 28)
                            .accessibilityHidden(true)
                        Text(verbatim: bot.displayLabel)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if selected {
                            Image(systemName: "checkmark")
                                .scaledFont(.footnote.weight(.semibold))
                                .foregroundStyle(Color.conduitAccent)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .moveDisabled(true)
                .deleteDisabled(true)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }

            ForEach(combinedSections, id: \.dashboardID) { section in
                ForEach(section.bots) { bot in
                    let selected = pinnedBotStore.isPinned(
                        profileName: bot.name,
                        botDashboardID: section.dashboardID,
                        for: appState.activeDashboardID
                    )
                    let avatarURL = AppState.avatar(in: section.avatars, for: bot.name)
                    Button {
                        Haptics.selection()
                        pinnedBotStore.pin(
                            profileName: bot.name,
                            botDashboardID: section.dashboardID,
                            for: appState.activeDashboardID
                        )
                        appState.refreshTabMarks()
                    } label: {
                        HStack(spacing: 12) {
                            BotAvatarView(
                                name: bot.name,
                                label: bot.displayLabel,
                                colorString: bot.shownColor,
                                image: avatarURL.flatMap { ProfileAvatarImageCache.image(at: $0) },
                                size: 28,
                                face: bot.faceLook
                            )
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: bot.displayLabel)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    CombinedDashboardBadge.Mark(badge: section.badge, size: 14)
                                    Text(verbatim: section.badge.name)
                                        .scaledFont(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            if selected {
                                Image(systemName: "checkmark")
                                    .scaledFont(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.conduitAccent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .moveDisabled(true)
                    .deleteDisabled(true)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        } header: {
            Text(AppLocalization.string("Pinned Bot"))
        } footer: {
            Text(AppLocalization.string("Choose which bot opens in the Pinned Bot tab on this dashboard. When set to Default, Conduit opens this dashboard's default bot.", table: .settings))
        }
    }

    @ViewBuilder
    private func row(_ tab: V2Tab, in layout: V2TabLayout) -> some View {
        let label = HStack(spacing: 8) {
            if let assetName = tab.customImageName {
                Label {
                    Text(tab.title)
                } icon: {
                    Image(decorative: assetName)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                }
            } else {
                Label(tab.title, systemImage: tab.symbol)
            }
            if layout.first(without: store.unavailable) == tab {
                Text(AppLocalization.string("Opens first", table: .settings))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            } else if store.unavailable.contains(tab) {
                Text(AppLocalization.string("Not on this dashboard", table: .settings))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        if layout.canHide(tab) {
            Toggle(isOn: Binding(
                get: { !store.layout.isHidden(tab) },
                set: { shown in
                    Haptics.selection()
                    var next = store.layout
                    next.setHidden(tab, !shown)
                    store.save(next)
                }
            )) { label }
                .tint(.conduitAccent)
                // The bar is full: one comes off before another goes on.
                // Or this dashboard doesn't have the page (Pulse without
                // the plugin serving it): it can't go on here, and a layout
                // that shows it keeps it for the dashboards that do, unless
                // it's turned off here to free its place (issue 2432).
                .disabled(!layout.canSwitch(tab, without: store.unavailable))
                .accessibilityIdentifier("settings.tabs.show.\(tab.rawValue)")
        } else {
            label
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        var next = store.layout
        next.move(fromOffsets: source, toOffset: destination)
        store.save(next)
    }
}
