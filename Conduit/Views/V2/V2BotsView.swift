//
//  V2BotsView.swift
//  Conduit
//
//  Bots, Conduit's first tab: the bots as portraits or rows under a plain
//  "Bots" title with the grid / list switch, search, a "+" for a new bot
//  and the Pulse and Artifacts shortcuts
//  (the profile picker steps aside here; V2BotsHome.swift). Tapping a bot
//  opens its persistent chat in this tab; editing stays in BotEditorSheet.
//

import SwiftUI

/// Mounts Bots behind `.equatable()`, equal by AppState identity:
/// redrawn by its own changes only, while the shell redraws on every
/// publish, as Tasks (V2TasksViewGate).
struct V2BotsViewGate: View, Equatable {
    @IdentityEquatable var appState: AppState

    var body: some View {
        V2BotsView(appState: appState)
    }
}

/// Bots, mounted through V2BotsViewGate.
struct V2BotsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Followed through `updates`, which holds AppState's changes back
    /// while another tab is up: a hidden Bots Home redrew on every publish
    /// of a turn (issue 1722).
    private let appState: AppState
    @StateObject private var updates: V2ShownUpdates
    @Environment(\.v2Shell) private var shell
    @State private var createRequest = false
    /// The search under the title, opened by its magnifier (BotSearch).
    @State private var botQuery = ""
    @State private var searchOpen = false
    @FocusState private var searchFocused: Bool
    /// The magnifier asked for the cursor: given once the field is up.
    @State private var searchFocusPending = false
    /// The grid or the list (issue 3845), kept on this device.
    /// Read through `updates`, not `@AppStorage`: an `@AppStorage` view
    /// redraws on every write to the defaults, whatever its key, so a chat
    /// saving its scroll position redrew the hidden grid (Gridania,
    /// 2026-12-16).
    private var layoutRaw: String {
        get { updates.defaults.string(forKey: BotsHomeLayoutChoice.storageKey) ?? BotsHomeLayoutChoice.grid.rawValue }
        nonmutating set { updates.set(newValue, forKey: BotsHomeLayoutChoice.storageKey) }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState) {
        self.appState = appState
        _updates = StateObject(wrappedValue: V2ShownUpdates(appState, defaultsKeys: BotRosterHost.defaultsKeys))
    }

    /// What shows Bots Home: its tab, and nothing pushed over it.
    private var visibility: V2ListVisibility {
        V2ListVisibility(shell: shell)
    }

    private var canCreate: Bool {
        appState.botModePhase == .available && appState.isConnected
    }

    /// Every bot Bots Home can show: the group's, one copy per Hermes as
    /// the grid draws them, and this dashboard's hidden ones.
    private var botCount: Int {
        let visible = appState.shownBotRoster.filter { !$0.isHiddenByMeta }
        return BotsHomeSearch.botCount(
            items: appState.combinedBotsHomeItems(own: visible),
            hidden: appState.shownBotRoster.count - visible.count
        )
    }

    /// The field stays up while it holds a query, even if the bots shrink
    /// below where it's offered.
    private var showsSearch: Bool {
        searchOpen || !botQuery.isEmpty
    }

    var body: some View {
        ZStack {
            V2Backdrop(isTabRoot: true)
            if appState.isRestricted(.bots) {
                // Bot Mode refused to this account (issue 5183): no setup
                // card, no Update Hermes, no Retry. Asked again on each
                // visit, so an account given Bot Mode gets it back.
                RestrictedSurfaceView()
                    .task { await appState.refreshBotRoster() }
            } else {
                BotRosterView(createRequest: $createRequest, botQuery: botQuery)
                    .v2ProfileSwitchContent()
            }
        }
        .v2EdgeBar(.top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(V2Tab.bots.title)
                        .scaledFont(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    // Grid or list, once there's a bot to draw.
                    if botCount > 0 {
                        BotsHomeLayoutToggle(choice: Binding(
                            get: { BotsHomeLayoutChoice.stored(layoutRaw) },
                            set: { layoutRaw = $0.rawValue }
                        ))
                    }
                    if BotSearch.offered(bots: botCount), !showsSearch {
                        searchButton
                    }
                    if !appState.isRestricted(.bots) {
                        V2AddButton(title: AppLocalization.string("New Bot", table: .bots)) {
                            createRequest = true
                        }
                        .disabled(!canCreate)
                    }
                }
                // Pulse, Artifacts, Inbox, Live Pages and Studio open from
                // Places, not shortcuts here (Eric 2026-12-15).
                if showsSearch {
                    searchField
                        .transition(.opacity)
                }
            }
            // As the tabs' top bars: clear of a window corner's panel.
            .cornerClearingHorizontalPadding(16)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .frame(minHeight: 52)
            .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
        // The feed's every-minute read, as the Chats tab draws it; this tab
        // keeps its own reader so Pulse's dot and marks stay fresh here too.
        .background(PulseFeedReader())
        .toolbar(.hidden, for: .navigationBar)
        .navigationTitle(V2Tab.bots.title)
        .environmentObject(updates)
        .environment(\.v2ShownUpdates, updates)
        // Another tab or a chat pushed over Bots Home holds its updates
        // back, as the Chats list (audit 1722).
        .onChange(of: visibility, initial: true) { was, now in
            if now.isShown, !was.isShown {
                ResponsivenessSignposts.signposter.emitEvent("Bots shown", "pop \(now.isPop(from: was), privacy: .public)")
            }
            updates.follow(now, from: was)
        }
        // Beside an open chat, a streamed reply's bursts draw once, as
        // the Chats list's do.
        .onChange(of: shell.hasChatBeside, initial: true) { _, beside in
            updates.coalesces = beside
        }
    }

    /// The magnifier beside +, as round as it.
    private var searchButton: some View {
        Button(action: openSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .conduitFixedGlyph()
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .conduitGlassControl(cornerRadius: 22, interactive: false)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(Text(AppLocalization.string("Search bots")))
        .macTooltip(AppLocalization.string("Search bots"))
    }

    private func openSearch() {
        Haptics.selection()
        searchFocusPending = true
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { searchOpen = true }
    }

    /// The field over the bots, as the Chats bar's: Cancel clears it.
    private var searchField: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(AppLocalization.string("Search bots"), text: $botQuery)
                    .textFieldStyle(.plain)
                    .scaledFont(.subheadline)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($searchFocused)
                    .onSubmit { searchFocused = false }
                if !botQuery.isEmpty {
                    Button {
                        botQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppLocalization.string("Clear search"))
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .frame(minHeight: 40)
            .conduitGlassSurface(cornerRadius: 20)
            Button(AppLocalization.string("Cancel")) {
                botQuery = ""
                searchFocused = false
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { searchOpen = false }
            }
            .scaledFont(.subheadline.weight(.medium))
            .foregroundStyle(Color.conduitAccent)
            .buttonStyle(.plain)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            // Opened by the magnifier: straight to typing. Not when the
            // tab comes back with a query still in it.
            if searchFocusPending {
                searchFocusPending = false
                searchFocused = true
            }
        }
    }
}
