//
//  V2ArtifactsViews.swift
//  Conduit
//
//  What a profile's chats produced: files Hermes sent or wrote, the pages it
//  drew, files the user attached and links. The Artifacts page (Chats bar)
//  lists every chat in the profile (each profile All shows, while it's on)
//  and every bot's Bot Chat; a chat's … menu opens the same list for that
//  chat alone. The host's notifier plugin reads them (plugin 0.40+).
//  Tapping opens the viewer the chat itself uses: Quick Look for files, the
//  full-screen page for HTML, Safari for links. Beside the list, the
//  Folder tab browses the chat's folder or a project's (V2WorkspaceViews).
//

import AVFoundation
import CryptoKit
import ImageIO
import PDFKit
import SwiftUI
import UIKit

/// Which artifacts a list shows.
enum ArtifactScope: Equatable {
    /// Every chat in the active profile (in each profile All shows, while
    /// it's on), and every bot's Bot Chat.
    case profile
    /// One chat, by every id it's known by; `far` names another combined
    /// dashboard's chat open in place, whose store is that dashboard's.
    case chat([String], far: FarChatOwner? = nil)
    /// One bot's profile, its Bot Chat's rows by the bot's name (the Bot
    /// Overview's Artifacts); `far` names another combined dashboard when
    /// opened from a far Bot Chat.
    case bot(String, far: UUID? = nil)

    var sessionIDs: [String] {
        if case .chat(let ids, _) = self { return ids }
        return []
    }
}

/// Artifacts, mounted the way Pulse is: the shell's own redraws skip it,
/// and its page follows the gate's updates. `root`: the tab's root (or the
/// split list's); otherwise a pushed route.
struct V2ArtifactsPageGate: View, Equatable {
    @IdentityEquatable var appState: AppState
    var root = true

    var body: some View {
        V2ArtifactsPageHost(appState: appState, root: root) { V2ArtifactsPage() }
    }
}

/// Holds AppState's changes back while the page isn't on screen: another
/// tab over it, or a chat pushed over it (`V2HeldPage`, audit 1722).
typealias V2ArtifactsPageHost = V2HeldPage<V2ArtifactsPage>

/// The page pushed from the Chats bar: Artifacts, and the Folder tab for
/// the projects' folders.
struct V2ArtifactsPage: View {
    /// AppState through the gate's updates: hidden or covered, the page,
    /// its list and its Folder tab don't redraw on its publishes.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @State private var tab: ArtifactsTab = .made

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            VStack(spacing: 0) {
                ArtifactsTabPicker(tab: $tab)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                switch tab {
                case .made:
                    ArtifactsList(scope: .profile, chatIsOpen: false) { item in
                        appState.showArtifactInChat(item, chatIsOpen: false)
                    }
                case .folder:
                    WorkspaceFolderView(includesChat: false)
                }
            }
        }
        .navigationTitle(Text("Artifacts"))
        .navigationBarTitleDisplayMode(.large)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
    }
}

/// A bot's artifacts in its Bot Overview: everything its profile's chats
/// produced, its Bot Chat's under the bot's name. A row opens its chat
/// once the overview has closed (`willShowInChat`).
struct BotArtifactsList: View {
    @EnvironmentObject private var appState: AppState
    let profile: String
    var farDashboardID: UUID? = nil
    let willShowInChat: () -> Void

    var body: some View {
        // In a sheet without a navigation bar: search and Show Missing
        // Files sit in the list itself, as beside the chat.
        V2LiveUpdates(appState: appState) {
            ArtifactsList(scope: .bot(profile, far: farDashboardID), chatIsOpen: false, inPanel: true) { item in
                willShowInChat()
                appState.showArtifactInChat(item, chatIsOpen: false)
            }
        }
    }
}

/// The open chat's artifacts and its folder, from its … menu, a file path
/// tapped in a reply, or beside the chat on a wide window (`inPanel`).
struct ChatArtifactsContent: View {
    @EnvironmentObject private var appState: AppState
    /// Read once: the open chat's ids when it opened.
    let sessionIDs: [String]
    /// Another combined dashboard's chat open in place: its artifacts and
    /// its folder are read on its own dashboard.
    var far: FarChatOwner? = nil
    @Binding var tab: ArtifactsTab
    /// Beside the chat rather than in a sheet of its own: no navigation bar
    /// of its own, so the list's search is a field in the list.
    var inPanel = false
    let showInChat: (ArtifactItem) -> Void

    var body: some View {
        // Outside the Artifacts tab nothing holds AppState's publishes.
        V2LiveUpdates(appState: appState) { content }
    }

    private var content: some View {
        VStack(spacing: 0) {
            ArtifactsTabPicker(tab: $tab)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            switch tab {
            case .made:
                if sessionIDs.isEmpty {
                    ContentUnavailableView {
                        Label("No Artifacts Yet", systemImage: "square.grid.2x2")
                    } description: {
                        Text("Files, pages and links from this chat show up here once Hermes has saved it.")
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ArtifactsList(scope: .chat(sessionIDs, far: far), chatIsOpen: true, inPanel: inPanel, showInChat: showInChat)
                }
            case .folder:
                WorkspaceFolderView(includesChat: true, handlesReveals: true, far: far)
            }
        }
    }
}

/// The open chat's artifacts, from its … menu, in a sheet.
struct ChatArtifactsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// Read once: the open chat's ids when the sheet opened.
    let sessionIDs: [String]
    let far: FarChatOwner?
    @State var tab: ArtifactsTab
    /// The tab now showing, so a later open knows whether to switch.
    var onTabChange: (ArtifactsTab) -> Void = { _ in }

    init(sessionIDs: [String], far: FarChatOwner? = nil, tab: ArtifactsTab = .made,
         onTabChange: @escaping (ArtifactsTab) -> Void = { _ in }) {
        self.sessionIDs = sessionIDs
        self.far = far
        _tab = State(initialValue: tab)
        self.onTabChange = onTabChange
    }

    var body: some View {
        NavigationStack {
            ChatArtifactsContent(sessionIDs: sessionIDs, far: far, tab: $tab) { item in
                dismiss()
                appState.showArtifactInChat(item, chatIsOpen: true)
            }
            .navigationTitle(tab == .made ? Text("In This Chat") : Text("Folder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onChange(of: tab) { _, now in onTabChange(now) }
    }
}

/// Search, kind chips and the list itself, paged from the host.
/// A day over its rows, in Artifacts and the Inbox: Today, Yesterday, then
/// its weekday and date, with the year once it's another.
enum V2DayTitle {
    static func text(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return AppLocalization.string("Today", table: .chat) }
        if calendar.isDateInYesterday(day) { return AppLocalization.string("Yesterday", table: .chat) }
        let sameYear = calendar.isDate(day, equalTo: Date(), toGranularity: .year)
        let style: Date.FormatStyle = sameYear
            ? .dateTime.weekday(.wide).month(.wide).day()
            : .dateTime.month(.wide).day().year()
        // In Conduit's language, as Today and Yesterday are.
        return day.formatted(style.locale(AppLocalization.formattingLocale))
    }
}

private struct ArtifactsList: View {
    /// AppState through held updates: the Artifacts tab's
    /// (`V2ArtifactsPageHost`), or AppState's own passed straight on
    /// (`V2LiveUpdates`) in a chat's sheet or panel and a bot's overview.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let scope: ArtifactScope
    /// A chat's own sheet: rows give the time rather than the chat's name.
    let chatIsOpen: Bool
    /// Beside the chat: the search is a field in the list and the Show
    /// Missing Files toggle a chip, since the chat's bar isn't the list's.
    var inPanel = false
    let showInChat: (ArtifactItem) -> Void

    /// Read through `updates`, not `@AppStorage`, which would redraw the
    /// hidden or covered list on every write to the defaults; its own
    /// toggle draws at once (`V2ShownUpdates.set`).
    private var showMissing: Bool {
        get { updates.defaults.bool(forKey: ArtifactsClient.showMissingKey) }
        nonmutating set { updates.set(newValue, forKey: ArtifactsClient.showMissingKey) }
    }
    @State private var filter: ArtifactFilter = .all
    /// With other combined dashboards' artifacts in All: the one dashboard
    /// shown (nil for the one on screen's own), or every one while unset.
    @State private var onlyDashboard: UUID??
    @State private var query = ""
    @State private var feed: ArtifactFeed?
    /// `ArtifactsShownFeeds.mark` from before the feed's rows were read.
    @State private var feedMark: [Int] = []
    @State private var loadedKey: ArtifactsListKey?
    @State private var isLoading = false
    /// The cursor the next page is being read from. Apart from
    /// `isLoading`, which swaps an empty list for the centred spinner: that
    /// swap unmounted the pager and cancelled its read, so a page with
    /// nothing to list never paged on. A cursor rather than a flag, so a
    /// pager restarted on a new cursor isn't turned away by the old read
    /// still unwinding.
    @State private var loadingBefore: ArtifactFeed.Cursor?
    @State private var failure: String?
    @State private var generation = 0
    @State private var openingID: String?
    @State private var page: OpenPage?
    @State private var markdown: MarkdownDocument?
    @State private var missing: ArtifactItem?
    /// The open alert is for a file too big for the phone, not a gone one.
    @State private var missingIsTooLarge = false
    /// Cancelled when the list goes, so a slow fetch can't present a viewer
    /// over whatever screen the user moved on to.
    @State private var openTask: Task<Void, Never>?
    /// The open in flight: a cancelled one finishing late can't clear a
    /// newer open's spinner, even of the same item.
    @State private var openToken: UUID?
    /// Saved (issue 2467): showing the saved artifacts instead of the
    /// feed, each read store's saved set (`savedRows[i]` for source i)
    /// and what it was read for.
    @State private var savedOnly = false
    /// Live Pages (PagesClient) in place of the feed: every store's pages
    /// (AppState.pageSources), under their own chip on the Artifacts page.
    @State private var pagesOnly = false
    @StateObject private var pages = PagesListModel()
    @State private var savedRows: [[ArtifactItem]?] = []
    @State private var savedKey: SavedListKey?
    @State private var savedFailure: String?
    @State private var savedGeneration = 0
    /// The artifact whose note is being written, and the note.
    @State private var noting: ArtifactItem?
    /// The store the note editor was opened on, so a profile or dashboard
    /// switch while it's up can't write the note somewhere else.
    @State private var notingStore: (profile: String, dashboard: UUID?)?
    @State private var noteText = ""
    @State private var saveFailure: String?
    /// Whether `saveFailure` is from Remove from Saved.
    @State private var removeFailed = false
    @State private var shareFailed = false
    @State private var saveFileFailed = false
    /// Lists what Remove from Artifacts took out too, to put back. For this
    /// look only, unlike Show Missing Files.
    @State private var showRemoved = false
    /// Picking several, and those picked, by id.
    @State private var selecting = false
    @State private var pickedIDs: Set<String> = []
    @State private var isRemoving = false
    @State private var removedNote: ArtifactRemovedNote?
    @State private var deletion: ArtifactDeletion?
    @State private var removalFailure: String?

    private struct RemovalOwner: Equatable {
        let dashboard: UUID?
        let profile: String
        let scope: ArtifactScope
    }

    private struct OpenPage: Identifiable {
        let id = UUID()
        let name: String
        let html: String
    }

    /// What the list is read for: its key, and whether the plugin says it
    /// serves artifacts, so a list opened before it said so (on its kept
    /// rows, just connected or offline) reads once it does.
    private struct Reading: Equatable {
        let key: ArtifactsListKey
        let served: Bool
    }

    /// The dashboard and profile the list is read for: a far chat's own,
    /// so another far chat's rows and opens don't carry over to it.
    private var keyOwner: (dashboard: UUID?, profile: String) {
        switch scope {
        case .chat(_, let far?): return (far.dashboardID, far.profile)
        case .bot(let profile, let far?): return (far, profile)
        default: return (appState.activeDashboardID, appState.activeProfile)
        }
    }

    private var currentKey: ArtifactsListKey {
        ArtifactsListKey(dashboard: keyOwner.dashboard, profile: keyOwner.profile,
                         sources: shownSources(appState.artifactSources(for: scope)), filter: effectiveFilter,
                         query: query.trimmingCharacters(in: .whitespacesAndNewlines), showMissing: showMissing,
                         showRemoved: showRemoved && offersRemove)
    }

    /// The plugin the feed is read through: a far chat's own dashboard's.
    private var hostPlugin: NotifierPluginStatus { appState.artifactsHost(for: scope).plugin }
    private var hostIsConnected: Bool { appState.artifactsHost(for: scope).isConnected }
    private var hostServes: Bool { hostPlugin.reports(ArtifactsClient.capability) }
    /// The kind chips the stores the list is showing serve: Videos and
    /// Audios wait for every one of them (this dashboard's while its store
    /// is shown, or a far chat's own dashboard, and each combined
    /// dashboard's whose store is listed) to report its own groups (plugin
    /// `artifact-video-audio`). A dashboard a chip has narrowed the list
    /// away from doesn't block them.
    private var offeredFilters: [ArtifactFilter] {
        var plugins: [NotifierPluginStatus] = []
        var readOwn = false
        for source in shownSources(appState.artifactSources(for: scope)) {
            if let id = source.dashboardID {
                guard let runtime = appState.runtime(for: id) else { return ArtifactFilter.legacy }
                plugins.append(runtime.notifierPlugin)
            } else if !readOwn {
                readOwn = true
                plugins.append(hostPlugin)
            }
        }
        return ArtifactFilter.offered(by: plugins)
    }
    /// What the list reads: a kind no longer offered (another dashboard's
    /// plugin, or a status that stopped reporting it) reads All instead.
    private var effectiveFilter: ArtifactFilter {
        offeredFilters.contains(filter) ? filter : .all
    }
    /// Whether the feed's host is the one on screen's, whose status this
    /// list may ask for again.
    private var hostIsOnScreen: Bool { appState.artifactsHostIsOnScreen(scope) }

    /// The dashboards whose artifacts the list can show, the one on screen
    /// first (nil), when All reaches other combined dashboards too.
    private var dashboardChoices: [UUID?] {
        let sources = appState.artifactSources(for: scope)
        var choices: [UUID?] = []
        for source in sources where !choices.contains(source.dashboardID) { choices.append(source.dashboardID) }
        return choices.count > 1 ? choices : []
    }

    /// The stores of the one dashboard picked, or every store; a pick no
    /// longer offered (that dashboard left the group) shows them all.
    private func shownSources(_ sources: [ArtifactSource]) -> [ArtifactSource] {
        guard let only = onlyDashboard else { return sources }
        let picked = sources.filter { $0.dashboardID == only }
        return picked.isEmpty ? sources : picked
    }

    /// The stores Saved reads: this dashboard's, which keeps the pins,
    /// whichever dashboard's chip the feed shows.
    private var ownSources: [ArtifactSource] {
        appState.artifactSources(for: scope).filter { $0.dashboardID == nil }
    }

    private var items: [ArtifactItem] { feed?.items ?? [] }

    /// What Saved is read for: the stores the list reads, on this
    /// dashboard, once the plugin says it keeps them.
    private var currentSavedKey: SavedListKey {
        SavedListKey(dashboard: appState.activeDashboardID, sources: ownSources,
                     served: appState.supportsArtifactPins)
    }

    /// Saved's rows as last read for this list's stores.
    private var savedItems: [ArtifactItem] {
        guard savedKey?.sameStores(as: currentSavedKey) == true else { return [] }
        return ArtifactPinsClient.items(sources: ownSources, saved: savedRows, query: currentKey.query,
                                        filter: effectiveFilter)
    }

    /// Every artifact saved in the stores read, so a row says whether
    /// it's saved; by id and the profile it's saved in.
    private var savedIDs: Set<String> {
        guard savedKey?.sameStores(as: currentSavedKey) == true else { return [] }
        return Set(ArtifactPinsClient.items(sources: ownSources, saved: savedRows).map(\.id))
    }

    /// Saved reads this dashboard's pins: a far chat's list has none to show.
    private var offersSaved: Bool { hostIsOnScreen && appState.supportsArtifactPins }
    /// Live Pages are the profile's, so only the Artifacts page (every
    /// chat) offers their chip, where the plugin keeps them.
    private var offersPages: Bool { scope == .profile && appState.offersPages }
    private var nextBefore: ArtifactFeed.Cursor? { feed?.nextCursor }

    var body: some View {
        list
        .safeAreaInset(edge: .bottom, spacing: 0) { removalBar }
        .modifier(ArtifactsListChrome(inPanel: inPanel, query: $query, showMissing: Binding(get: { showMissing }, set: { showMissing = $0 }),
                                      offersMissing: hostServes,
                                      showRemoved: offersRemove && showsFeed ? $showRemoved : nil,
                                      select: (offersRemove || offersDelete) && showsFeed ? { startSelecting(nil) } : nil))
        .sheet(item: $deletion) { deletion in
            ArtifactDeleteSheet(deletion: deletion, delete: { Task { await deleteChecked() } }, close: { self.deletion = nil })
        }
        .alert(
            Text(verbatim: removalFailure ?? ""),
            isPresented: Binding(get: { removalFailure != nil }, set: { if !$0 { removalFailure = nil } })
        ) {
            Button("OK", role: .cancel) { removalFailure = nil }
        }
        // Another dashboard's or profile's list: nothing picked, asked or
        // undone on the one before carries over.
        .onChange(of: removalOwner) { _, _ in
            stopSelecting()
            removedNote = nil
            deletion = nil
        }
        // Before the first frame, so nothing comes or goes when Hermes answers.
        .onAppear { showKept(currentKey) }
        // Places' preview pushed the page for one artifact: it opens as a
        // tap on its row would.
        .onChange(of: appState.artifactOpenRequest, initial: true) { _, request in
            guard scope == .profile, let request else { return }
            appState.artifactOpenRequest = nil
            if request.isFresh() { open(request.item) }
        }
        // A kind this host doesn't serve (another dashboard's older plugin)
        // goes back to All, so no hidden chip stays picked.
        .onChange(of: offeredFilters) { _, offered in
            if !offered.contains(filter) { filter = .all }
        }
        .task(id: Reading(key: currentKey, served: hostServes)) {
            // A far chat's list has no Saved (its pins are the screen's
            // dashboard's), even when Saved was picked beside another chat.
            if savedOnly, !hostIsOnScreen { savedOnly = false }
            // Typing settles before the host is asked.
            if loadedKey != nil, currentKey.query != loadedKey?.query {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            await reload()
        }
        .task(id: currentSavedKey) { await reloadSaved() }
        // Every list over these stores opens on what this one shows now,
        // once every store is in: a read left before a later store answered
        // would leave that store's rows out of the other list's first paint.
        .onChange(of: feed) { _, now in
            guard let now, let key = loadedKey, failure == nil, now.sources == key.sources else { return }
            ArtifactsShownFeeds.keep(now, for: key, mark: feedMark)
        }
        .sheet(item: $page) { page in
            HTMLPreviewSheet(name: page.name, html: page.html)
        }
        .sheet(item: $markdown) { document in
            MarkdownDocumentSheet(document: document)
        }
        .onDisappear { openTask?.cancel() }
        .alert(
            missingIsTooLarge ? Text("Too large to open on this phone") : Text("This file is no longer on your Hermes host."),
            isPresented: Binding(get: { missing != nil }, set: { if !$0 { missing = nil } })
        ) {
            Button("OK", role: .cancel) { missing = nil }
        } message: {
            Text(verbatim: missing?.path ?? "")
        }
        .alert(
            Text("Note"),
            isPresented: Binding(get: { noting != nil }, set: { if !$0 { noting = nil } })
        ) {
            TextField(AppLocalization.string("Note"), text: Binding(
                get: { noteText },
                // Match the host's code-point limit, keeping each character whole.
                set: { noteText = ArtifactPinsClient.limitedNote($0) }
            ))
            Button("Save") {
                if let item = noting, let store = notingStore {
                    if store.dashboard == appState.activeDashboardID {
                        Task { await save(item, note: noteText, profile: store.profile) }
                    } else {
                        noting = nil
                    }
                }
            }
            Button("Cancel", role: .cancel) { noting = nil }
        } message: {
            Text("A few words that show under it in Saved.")
        }
        .alert(
            removeFailed ? Text("Couldn't Remove from Saved") : Text("Couldn't Save"),
            isPresented: Binding(get: { saveFailure != nil }, set: { if !$0 { saveFailure = nil } })
        ) {
            Button("OK", role: .cancel) { saveFailure = nil }
        } message: {
            Text(verbatim: saveFailure ?? "")
        }
        .alert(Text("Couldn't open the share sheet. Try again."), isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert(Text("Couldn't save the file. Try again."), isPresented: $saveFileFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                if inPanel {
                    ArtifactsInlineSearch(query: $query)
                        .padding(.bottom, 6)
                }
                chips
                    .padding(.bottom, 6)
                content
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            if pagesOnly, offersPages {
                await pages.reloadAvailablePages(in: appState)
            } else if savedOnly, hostIsOnScreen {
                await reloadSaved()
            } else {
                await reload()
            }
        }
    }

    // MARK: - Chips

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(offeredFilters) { option in
                    // A kind keeps Saved on: Images + Saved lists the saved
                    // pictures (desktop#1150, Eric 2026-12-03).
                    chip(Text(option.title), isOn: option == effectiveFilter && !(pagesOnly && offersPages)) {
                        filter = option
                        pagesOnly = false
                    }
                    // Saved stands beside All, a toggle over the kind
                    // picked; its count is everything kept.
                    // Kept rows show it before the plugin has answered
                    // (offline, just launched); Save itself waits for it.
                    if option == .all, hostIsOnScreen, offersSaved || savedOnly
                        || savedKey != nil && appState.notifierPlugin.mayServe(ArtifactPinsClient.capability) {
                        let count = savedIDs.count
                        chip(Text("Saved") + Text(verbatim: count == 0 ? "" : " \(count)"),
                             isOn: savedOnly && !(pagesOnly && offersPages)) {
                            savedOnly = (pagesOnly && offersPages) || !savedOnly
                            pagesOnly = false
                        }
                    }
                }
                // Live Pages after the kinds: not a kind of artifact but the
                // pages Hermes keeps, so a chip of their own (the Pages chip
                // is the HTML files it drew).
                if offersPages {
                    chip(Text(AppLocalization.string("Live Pages")), isOn: pagesOnly) {
                        pagesOnly.toggle()
                    }
                }
                // Each combined dashboard's own chip, once All reaches
                // theirs: it shows that dashboard's alone, and again every
                // one (Eric, 2026-11-16).
                if !savedOnly, !(pagesOnly && offersPages), !dashboardChoices.isEmpty {
                    Divider()
                        .frame(height: 22)
                        .accessibilityHidden(true)
                    ForEach(dashboardChoices, id: \.self) { choice in
                        let isOn = onlyDashboard == .some(choice)
                        chip(dashboardChipTitle(choice), isOn: isOn) {
                            onlyDashboard = isOn ? nil : .some(choice)
                        }
                    }
                }
                if inPanel, hostServes {
                    toggleChip(Text("Show Missing Files"), isOn: showMissing) { showMissing.toggle() }
                    if showsFeed, offersRemove {
                        toggleChip(Text(AppLocalization.string("Show Removed", table: .chat)), isOn: showRemoved) { showRemoved.toggle() }
                    }
                    if showsFeed, offersRemove || offersDelete {
                        chip(Text(AppLocalization.string("Select", table: .chat)), isOn: selecting) {
                            if selecting { stopSelecting() } else { startSelecting(nil) }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
            // So the last chip clears the fade below once the row is
            // scrolled to its end.
            .padding(.trailing, Self.chipFadeWidth)
        }
        .mask(chipFade)
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
    }

    private func toggleChip(_ title: Text, isOn: Bool, toggle: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            toggle()
        } label: {
            Label(title: { title }, icon: { Image(systemName: isOn ? "checkmark.circle.fill" : "circle") })
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(isOn ? Color.conduitAccent : Color.primary.opacity(0.75))
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// The width the row's trailing edge fades over: the chip clipped there
    /// reads as more to scroll, and the last one shows whole at the end.
    private static let chipFadeWidth: CGFloat = 24

    private var chipFade: some View {
        HStack(spacing: 0) {
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.chipFadeWidth)
        }
    }

    /// A dashboard's chip: its name, as its badge gives it.
    private func dashboardChipTitle(_ id: UUID?) -> Text {
        let badge = (id ?? appState.activeDashboardID).flatMap { appState.combinedDashboardBadge($0) }
        return Text(verbatim: badge?.name ?? "")
    }

    private func chip(_ title: Text, isOn: Bool, select: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { select() }
        } label: {
            title
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(isOn ? Color.conduitAccent : Color.primary.opacity(0.75))
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(
                    isOn ? Color.conduitAccent.opacity(0.18) : Color.primary.opacity(0.06),
                    in: Capsule()
                )
                .overlay {
                    Capsule().strokeBorder(isOn ? Color.conduitAccent.opacity(0.45) : Color.primary.opacity(0.08))
                }
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        // Only once the plugin says it doesn't serve artifacts (or is too
        // old to say), never while Conduit hasn't heard from it: kept rows
        // show meanwhile, and with none kept, the loader, or offline, why
        // nothing can load yet.
        if pagesOnly, offersPages {
            PagesListContent(appState: appState, model: pages, query: query)
        } else if savedOnly, hostIsOnScreen {
            savedContent
        } else if !hostPlugin.mayServe(ArtifactsClient.capability) {
            unavailable(
                title: Text(PluginUpdateAsk.title(AppLocalization.string("Update the Conduit plugin"))),
                detail: Text(PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to see artifacts here. Settings › Conduit plugin can update it.", table: .chat))),
                symbol: "arrow.down.circle"
            )
        } else if items.isEmpty, loadedKey != currentKey, !hostServes, !hostIsConnected,
                  !appState.showsRecoveringConnection {
            // Nothing kept or loaded: a list kept empty says so below.
            unavailable(
                title: Text("Artifacts couldn't load"),
                detail: Text("Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment."),
                symbol: "wifi.slash"
            )
        } else if items.isEmpty, loadedKey != currentKey || (isLoading && failure != nil) {
            // A list kept or loaded empty says so at once, through a
            // refresh too; Try Again after a failure shows the loader.
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if items.isEmpty, let failure {
            unavailable(title: Text("Artifacts couldn't load"), detail: Text(verbatim: failure),
                        symbol: "exclamationmark.triangle", retry: true)
        } else if items.isEmpty, nextBefore == nil {
            // Hidden missing files may be all there is, so the way back
            // is offered under either message.
            let hiddenNote = showMissing ? Text(verbatim: "")
                : Text(verbatim: " ") + Text("Files no longer on your Hermes host are hidden.")
            if currentKey.query.isEmpty && effectiveFilter == .all {
                unavailable(
                    title: Text("No Artifacts Yet"),
                    detail: Text("Files Hermes sends or writes, pages it draws, files you attach and links show up here.")
                        + hiddenNote,
                    symbol: "square.grid.2x2",
                    showMissingAction: !showMissing
                )
            } else {
                unavailable(title: Text("No Results"), detail: Text("Nothing here matches.") + hiddenNote,
                            symbol: "magnifyingglass", showMissingAction: !showMissing)
            }
        } else {
            ForEach(ArtifactsClient.days(items)) { day in
                section(day.day, items: day.items)
            }
            // The last filter's rows, dimmed until the new ones arrive.
            .opacity(loadedKey == currentKey ? 1 : 0.45)
            .allowsHitTesting(loadedKey == currentKey)
            if nextBefore != nil {
                if failure != nil {
                    Button("Try Again") {
                        failure = nil
                        Task { await loadMore() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    if items.isEmpty, !showMissing {
                        // A history of deleted files can take a few pages
                        // to get past.
                        VStack(spacing: 8) {
                            Text("Files no longer on your Hermes host are hidden.")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("Show Missing Files") { showMissing = true }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    }
                    // Reaching the end reads the next page.
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 60)
                        // Asked again once the stores' first pages are in:
                        // the cursor may not change when they land.
                        .task(id: isLoading ? nil : nextBefore) { await loadMore() }
                }
            }
        }
    }

    /// Saved: everything kept in the stores the list reads, the one saved
    /// last first, missing files included (that's what keeping them is
    /// for), searched like the list.
    @ViewBuilder
    private var savedContent: some View {
        let items = savedItems
        if items.isEmpty, savedKey == nil, appState.notifierPlugin.state != .unknown, !appState.supportsArtifactPins {
            // Kept by a plugin from before saved artifacts: nothing to
            // read, so the update notice, as the list gives its own.
            unavailable(
                title: Text(PluginUpdateAsk.title(AppLocalization.string("Update the Conduit plugin"))),
                detail: Text(PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to see artifacts here. Settings › Conduit plugin can update it.", table: .chat))),
                symbol: "arrow.down.circle"
            )
        } else if items.isEmpty, let savedFailure {
            ContentUnavailableView {
                Label("Saved artifacts couldn't load", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: savedFailure)
            } actions: {
                Button("Try Again") { Task { await reloadSaved() } }
            }
            .frame(maxWidth: .infinity, minHeight: 280)
        } else if items.isEmpty, savedKey == nil, !appState.supportsArtifactPins, !appState.isConnected,
                  !appState.showsRecoveringConnection {
            // Nothing kept, and nothing can be read until Conduit connects.
            unavailable(
                title: Text("Saved artifacts couldn't load"),
                detail: Text("Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment."),
                symbol: "wifi.slash"
            )
        } else if items.isEmpty, savedKey?.sameStores(as: currentSavedKey) != true {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if items.isEmpty, !currentKey.query.isEmpty || effectiveFilter != .all && !savedIDs.isEmpty {
            // Something is saved, just none of this kind or search.
            unavailable(title: Text("No Results"), detail: Text("Nothing here matches."), symbol: "magnifyingglass")
        } else if items.isEmpty {
            unavailable(
                title: Text("Nothing Saved Yet"),
                detail: Text("Long-press an artifact and choose Save to keep it here. Hermes keeps a copy of each file, so it still opens after its chat is gone."),
                symbol: "bookmark"
            )
        } else {
            // In the order saved: a run of pictures shares a grid, so a
            // grid never puts an older picture above a newer file. Lazy, so
            // opening Saved doesn't read and parse every PDF or video
            // preview at once (issue 4134).
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(ArtifactPinsClient.runs(items)) { run in
                    if run.isVisual {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                            ForEach(run.items) { item in
                                // A picture's note under it, as a row shows its own.
                                VStack(alignment: .leading, spacing: 3) {
                                    tile(item)
                                    if let note = item.note {
                                        Text(verbatim: note)
                                            .scaledFont(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(maxHeight: .infinity, alignment: .top)
                            }
                        }
                    } else {
                        ForEach(run.items) { item in
                            row(item)
                        }
                    }
                }
            }
            .padding(.top, 10)
        }
    }

    private func unavailable(title: Text, detail: Text, symbol: String, retry: Bool = false,
                             showMissingAction: Bool = false) -> some View {
        ContentUnavailableView {
            Label { title } icon: { Image(systemName: symbol) }
        } description: {
            detail
        } actions: {
            if retry {
                Button("Try Again") { Task { await reload() } }
            }
            if showMissingAction {
                Button("Show Missing Files") { showMissing = true }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 280)
    }

    @ViewBuilder
    private func section(_ day: Date, items: [ArtifactItem]) -> some View {
        Text(verbatim: V2DayTitle.text(day))
            .scaledFont(.footnote.weight(.bold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .padding(.top, 16)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
        let visual = items.filter(\.isVisual)
        if !visual.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(visual) { item in
                    tile(item)
                }
            }
            .padding(.bottom, 8)
        }
        LazyVStack(spacing: 8) {
            ForEach(items.filter { !$0.isVisual }) { item in
                row(item)
            }
        }
    }

    // MARK: - Items

    private func tile(_ item: ArtifactItem) -> some View {
        Button {
            tap(item)
        } label: {
            ArtifactThumbnail(item: item, resolver: resolver(for: item),
                              dashboard: item.dashboardID ?? appState.activeDashboardID,
                              profile: item.otherProfile ?? appState.activeProfile)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if openingID == item.id {
                        ProgressView()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08))
                }
                .opacity(item.canOpen && !item.isRemoved ? 1 : 0.45)
                .overlay(alignment: .bottomTrailing) {
                    if isPicking {
                        pickMark(item)
                            .background(.black.opacity(0.35), in: Circle())
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if savedIDs.contains(item.id) {
                        Image(systemName: "bookmark.fill")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(.black.opacity(0.5), in: Circle())
                            .padding(5)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .topLeading) {
                    // Over the dimming, which alone reads as a dark picture,
                    // and clear of the name along the bottom.
                    if !item.canOpen {
                        Label("Missing", systemImage: "exclamationmark.circle.fill")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(5)
                            .dynamicTypeSize(...DynamicTypeSize.xLarge)
                            // The tile's label says it already.
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(isPicking && !canPick(item))
        .contextMenu { if !isPicking { menu(item) } }
        .accessibilityLabel(Text(verbatim: accessibilityName(item)))
        .accessibilityAddTraits(isPicking && pickedIDs.contains(item.id) ? .isSelected : [])
    }

    @ViewBuilder
    private func row(_ item: ArtifactItem) -> some View {
        if item.kind == .audio, !isPicking, let path = item.openPath {
            let owner = keyOwner
            ArtifactAudioRow(
                item: item,
                dashboard: item.dashboardID ?? owner.dashboard,
                profile: item.otherProfile ?? owner.profile,
                isSaved: savedIDs.contains(item.id),
                detail: detail(item),
                opening: openingID == item.id,
                load: { await loadAudio(path: path, resolver: resolver(for: item), key: currentKey) },
                openFull: { open(item) }
            )
            .contextMenu { menu(item) }
        } else {
            Button {
                tap(item)
            } label: {
                HStack(spacing: 12) {
                    if isPicking { pickMark(item) }
                    if ArtifactPreviewPolicy.isPDF(item.openPath ?? item.path ?? item.name) {
                        ArtifactPDFThumbnail(item: item, resolver: resolver(for: item),
                                             dashboard: item.dashboardID ?? appState.activeDashboardID,
                                             profile: item.otherProfile ?? appState.activeProfile)
                    } else {
                        ArtifactIcon(kind: item.kind)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(verbatim: item.name)
                                .scaledFont(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if savedIDs.contains(item.id) {
                                Image(systemName: "bookmark.fill")
                                    .scaledFont(.caption)
                                    .foregroundStyle(Color.conduitAccent)
                                    .accessibilityHidden(true)
                            }
                        }
                        if let note = item.note {
                            Text(verbatim: note)
                                .scaledFont(.subheadline)
                                .foregroundStyle(Color.primary.opacity(0.8))
                                .lineLimit(2)
                        }
                        Text(verbatim: detail(item))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if openingID == item.id {
                        ProgressView()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 60)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08))
                }
                .opacity(item.canOpen && !item.isRemoved ? 1 : 0.55)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isPicking && !canPick(item))
            .contextMenu { if !isPicking { menu(item) } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isPicking && pickedIDs.contains(item.id) ? .isSelected : [])
        }
    }

    @ViewBuilder
    private func menu(_ item: ArtifactItem) -> some View {
        Button {
            open(item)
        } label: {
            Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        // A copy saved straight to Files, without the share sheet (1809).
        if item.path != nil {
            Button {
                saveToFiles(item)
            } label: {
                Label("Save to Files", systemImage: "folder")
            }
        }
        // Another dashboard's chat and pins are on that dashboard; the
        // open chat's own (a far chat open in place) is on screen.
        if item.dashboardID == nil || chatIsOpen {
            Button {
                showInChat(item)
            } label: {
                Label("Show in Chat", systemImage: "text.bubble")
            }
        }
        if offersSaved, item.dashboardID == nil {
            if let saved = savedItem(item) {
                Button {
                    noteText = saved.note ?? ""
                    notingStore = (saved.otherProfile ?? appState.activeProfile, appState.activeDashboardID)
                    noting = saved
                } label: {
                    if saved.note == nil {
                        Label("Add Note", systemImage: "square.and.pencil")
                    } else {
                        Label("Edit Note", systemImage: "square.and.pencil")
                    }
                }
                Button {
                    Task { await unsave(saved) }
                } label: {
                    Label("Remove from Saved", systemImage: "bookmark.slash")
                }
            } else {
                Button {
                    Task { await save(item, note: nil) }
                } label: {
                    Label("Save", systemImage: "bookmark")
                }
            }
        }
        if let url = item.url {
            // Not a ShareLink: inside a context menu on iPad its popover
            // has nothing left to anchor to and never shows (issue 2701).
            Button {
                if !MediaPreviewPresenter.shared.presentShare(link: url) {
                    shareFailed = true
                }
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Button {
                UIPasteboard.general.url = url
            } label: {
                Label("Copy Link", systemImage: "link")
            }
        } else if let path = item.path {
            Button {
                UIPasteboard.general.string = path
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
        }
        if canRemove(item) || canPutBack(item) || canDelete(item) {
            Divider()
            if canPutBack(item) {
                Button {
                    Task { await changeRemoved(.restore, [item], in: removalStore) }
                } label: {
                    Label(AppLocalization.string("Put Back", table: .chat), systemImage: "arrow.uturn.backward")
                }
            }
            if canRemove(item) {
                Button {
                    Task { await changeRemoved(.remove, [item], in: removalStore) }
                } label: {
                    Label(AppLocalization.string("Remove from Artifacts", table: .chat), systemImage: "eye.slash")
                }
            }
            if canPick(item), showsFeed {
                Button {
                    startSelecting(item)
                } label: {
                    Label(AppLocalization.string("Select", table: .chat), systemImage: "checkmark.circle")
                }
            }
            if canDelete(item) {
                Button(role: .destructive) {
                    Task { await askToDelete([item]) }
                } label: {
                    Label(AppLocalization.string("Delete from Host…", table: .chat), systemImage: "trash")
                }
            }
        }
    }

    // MARK: - Remove from Artifacts and Delete from Host

    /// The feed itself is showing, not Saved (which has Remove from Saved;
    /// its rows still offer Delete from Host one by one) nor Live Pages.
    private var showsFeed: Bool { !(savedOnly && hostIsOnScreen) && !(pagesOnly && offersPages) }
    private var offersRemove: Bool { hostIsOnScreen && appState.supportsArtifactRemove }
    private var offersDelete: Bool { hostIsOnScreen && appState.supportsArtifactDelete }
    private var isPicking: Bool { selecting && showsFeed && (offersRemove || offersDelete) }

    /// Another dashboard's rows are that dashboard's to change, as with Save.
    private func canRemove(_ item: ArtifactItem) -> Bool {
        offersRemove && showsFeed && item.dashboardID == nil && !item.isRemoved && !item.hostID.isEmpty
    }
    private func canPutBack(_ item: ArtifactItem) -> Bool {
        offersRemove && showsFeed && item.dashboardID == nil && item.isRemoved
    }
    private func canDelete(_ item: ArtifactItem) -> Bool {
        offersDelete && item.dashboardID == nil && item.path != nil && item.exists
    }
    private func canPick(_ item: ArtifactItem) -> Bool { canRemove(item) || canDelete(item) }

    /// What a bulk step acts on: the rows picked that the list shows now. A
    /// chip, a search or a reload that took one off the screen leaves it out.
    private var pickable: [ArtifactItem] {
        isPicking && loadedKey == currentKey ? items.filter(canPick) : []
    }

    private var removalOwner: RemovalOwner {
        RemovalOwner(dashboard: appState.activeDashboardID, profile: keyOwner.profile, scope: scope)
    }

    /// Where a removal goes: every profile this list reads here.
    private var removalStore: ArtifactRemovalStore {
        ArtifactRemovalStore(dashboard: appState.activeDashboardID, profiles: ownSources.map(\.profile))
    }

    private func pickMark(_ item: ArtifactItem) -> some View {
        let isPicked = pickedIDs.contains(item.id)
        return Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
            .scaledFont(.title3)
            .foregroundStyle(isPicked ? Color.conduitAccent : Color.secondary)
            .opacity(canPick(item) ? 1 : 0.3)
            .accessibilityHidden(true)
    }

    private func tap(_ item: ArtifactItem) {
        guard isPicking else { return open(item) }
        guard canPick(item) else { return }
        Haptics.selection()
        if pickedIDs.remove(item.id) == nil { pickedIDs.insert(item.id) }
    }

    private func startSelecting(_ item: ArtifactItem?) {
        removedNote = nil
        pickedIDs = item.map { [$0.id] } ?? []
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { selecting = true }
    }

    private func stopSelecting() {
        pickedIDs = []
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { selecting = false }
    }

    @ViewBuilder
    private var removalBar: some View {
        if isPicking {
            let pickable = pickable
            let chosen = pickable.filter { pickedIDs.contains($0.id) }
            let removable = chosen.filter(canRemove)
            let allChosen = !pickable.isEmpty && chosen.count == pickable.count
            ArtifactSelectionBar(
                offersRemove: offersRemove, offersDelete: offersDelete,
                removable: removable.count, deletable: chosen.filter(canDelete).count,
                allChosen: allChosen, isBusy: isRemoving || deletion != nil,
                toggleAll: { pickedIDs = allChosen ? [] : Set(pickable.map(\.id)) },
                remove: { Task { await changeRemoved(.remove, removable, in: removalStore) } },
                delete: { Task { await askToDelete(chosen) } },
                done: { stopSelecting() }
            )
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        } else if let note = removedNote, showsFeed {
            ArtifactRemovedNotice(
                kind: note.kind,
                undo: { Task { await undoRemoval(note) } },
                close: { withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { removedNote = nil } }
            )
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func changeRemoved(_ action: ArtifactRemovalClient.Action, _ targets: [ArtifactItem], in store: ArtifactRemovalStore) async {
        guard !isRemoving, !targets.isEmpty, store.dashboard == appState.activeDashboardID else { return }
        isRemoving = true
        defer { isRemoving = false }
        removedNote = nil
        let owner = removalOwner
        let change = await appState.artifactRemovalClient(on: store.dashboard).change(action, targets, profiles: store.profiles)
        guard action == .remove else { return await settleBack(change, in: store, owner: owner) }
        let failed = change.failure != nil
        // What other lists kept may hold a row that's out now: on the
        // dashboard that took it, whichever shows by now.
        var mark = ArtifactsShownFeeds.forget(dashboard: store.dashboard, mark: feedMark)
        for taken in ArtifactRemovalClient.byProfile(change.taken) {
            await appState.changeKeptArtifacts(.removed(Set(taken.ids)), profile: taken.profile, on: store.dashboard)
        }
        // Again: a list opened meanwhile may have read what was kept before.
        mark = ArtifactsShownFeeds.forget(dashboard: store.dashboard, mark: mark)
        // Another list shows by now, which reads its own.
        guard removalOwner == owner else { return }
        if failed, !change.taken.isEmpty {
            // Taken in part only: said, with an Undo for that part.
            Haptics.error()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                selecting = false
                pickedIDs = []
                removedNote = ArtifactRemovedNote(taken: change.taken, kind: .partlyRemoved, store: store)
            }
        } else if failed {
            Haptics.error()
            removalFailure = AppLocalization.string("Couldn’t remove from Artifacts", table: .chat)
        } else {
            Haptics.success()
        }
        if !failed {
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                feedMark = mark
                feed?.noteRemoved(Set(targets.map(\.id)), showRemoved: currentKey.showRemoved)
                selecting = false
                pickedIDs = []
                removedNote = ArtifactRemovedNote(taken: change.taken, kind: .removed, store: store)
            }
            await readAgainIfReading()
        } else {
            // Taken in part only: what Hermes lists now is what counts.
            await reload()
        }
    }

    private func undoRemoval(_ note: ArtifactRemovedNote) async {
        guard !isRemoving, note.store.dashboard == appState.activeDashboardID else { return }
        isRemoving = true
        defer { isRemoving = false }
        removedNote = nil
        let owner = removalOwner
        let change = await appState.artifactRemovalClient(on: note.store.dashboard).undo(note.taken)
        await settleBack(change, in: note.store, owner: owner)
    }

    /// After an Undo or a Put Back: what wasn't taken stays there to try
    /// again, with when it had been taken out before.
    private func settleBack(_ change: ArtifactRemovalClient.Change, in store: ArtifactRemovalStore, owner: RemovalOwner) async {
        ArtifactsShownFeeds.forget(dashboard: store.dashboard)
        for taken in ArtifactRemovalClient.byProfile(change.taken) {
            await appState.changeKeptArtifacts(.restored(Set(taken.ids), was: taken.was), profile: taken.profile,
                                               on: store.dashboard)
        }
        // Again: a list opened meanwhile may have read what was kept before.
        ArtifactsShownFeeds.forget(dashboard: store.dashboard)
        guard removalOwner == owner else { return }
        if change.rest.isEmpty {
            Haptics.success()
        } else {
            Haptics.error()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                removedNote = ArtifactRemovedNote(taken: change.rest, kind: change.taken.isEmpty ? .notBack : .partlyBack,
                                                  store: store)
            }
        }
        await reload()
    }

    /// A page asked before a removal or a delete still lists what's gone.
    private func readAgainIfReading() async {
        if isLoading || loadingBefore != nil { await reload() }
    }

    /// Everything saved in the profiles this list reads, asked of the host
    /// now: a delete never passes over what Saved it couldn't read. Nil then.
    private func savedNow() async -> [ArtifactItem]? {
        var saved: [ArtifactItem] = []
        for profile in offersSaved ? Set(ownSources.map(\.profile)) : [] {
            guard let rows = try? await appState.artifactPinsClient.list(
                profile: profile, keptIn: appState.screenAnswers(profile: profile)) else { return nil }
            saved += rows
        }
        return saved
    }

    private func askToDelete(_ targets: [ArtifactItem]) async {
        guard deletion == nil, !targets.isEmpty else { return }
        let asked = ArtifactDeletion(dashboard: appState.activeDashboardID)
        let own = appState.activeProfile
        deletion = asked
        do {
            let files = try await appState.artifactRemovalClient(on: asked.dashboard)
                .check(targets) { $0.otherProfile ?? own }
            guard deletion?.id == asked.id, appState.activeDashboardID == asked.dashboard else { return }
            // The sheet says which of them Saved keeps no copy of.
            let saved = await savedNow()
            guard deletion?.id == asked.id else { return }
            deletion?.saved = saved
            deletion?.files = files
        } catch {
            guard deletion?.id == asked.id else { return }
            deletion = nil
            Haptics.error()
            removalFailure = AppLocalization.string("Couldn’t check these files on the host. Nothing was deleted.", table: .chat)
        }
    }

    private func deleteChecked() async {
        guard let agreed = deletion, let files = agreed.files, !agreed.isDeleting, agreed.left == nil else { return }
        deletion?.isDeleting = true
        let owner = removalOwner
        let sources = ownSources
        let outcomes = await appState.artifactRemovalClient(on: agreed.dashboard).delete(files)
        let went = outcomes.filter(\.status.isGone).map(\.file)
        let gone = went.map(\.item)
        let left = ArtifactRemovalClient.left(outcomes, of: files)
        var mark = ArtifactsShownFeeds.forget(dashboard: agreed.dashboard, mark: feedMark)
        // On the dashboard it was deleted on, whichever shows by now.
        let deleted = Dictionary(grouping: went, by: \.profile).mapValues { Set($0.map(\.item.hostID)) }
        for (profile, ids) in deleted {
            await appState.changeKeptArtifacts(.deleted(ids), profile: profile, on: agreed.dashboard)
        }
        // Again: a list opened meanwhile may have read what was kept before.
        mark = ArtifactsShownFeeds.forget(dashboard: agreed.dashboard, mark: mark)
        if !deleted.isEmpty {
            Task { await appState.changeArtifactsKeptElsewhere(deleted: deleted, among: Set(sources.map(\.profile)), on: agreed.dashboard) }
        }
        guard removalOwner == owner else { return }
        if left.isEmpty { Haptics.success() } else { Haptics.error() }
        let goneIDs = Set(gone.map(\.id))
        // The copies Saved keeps open in the originals' place from here on,
        // also when reading Saved again fails; a read of it asked before the
        // delete still points at them, so it's let go.
        savedGeneration &+= 1
        let elsewhere = went.contains { feed?.lists($0.item.id, outside: $0.profile) == true }
        for profile in Set(sources.map(\.profile)) {
            changeSavedRows(profile: profile) { rows in rows = rows.map { goneIDs.contains($0.id) ? $0.goneFromHost : $0 } }
        }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            feedMark = mark
            feed?.noteDeleted(goneIDs, showMissing: showMissing)
            // What stayed stays picked, to look at or try again.
            pickedIDs = Set(left.map(\.file.item.id))
            if left.isEmpty { selecting = false }
        }
        if deletion?.id == agreed.id {
            if left.isEmpty {
                deletion = nil
            } else {
                deletion?.isDeleting = false
                deletion?.left = left
            }
        }
        // Another profile's machine may still have a file at the same path.
        if elsewhere { await reload() } else { await readAgainIfReading() }
        await reloadSaved()
    }

    private func detail(_ item: ArtifactItem) -> String {
        var parts = [Self.kindLabel(item.kind)]
        if item.source == .attached { parts.append(AppLocalization.string("You sent", table: .chat)) }
        if item.isRemoved { parts.append(AppLocalization.string("Removed from Artifacts", table: .chat)) }
        if !item.exists {
            parts.append(AppLocalization.string("No longer on the host", table: .chat))
            if item.keptPath != nil { parts.append(AppLocalization.string("Kept copy", table: .chat)) }
        } else if let size = item.size, item.kind != .link {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let host = item.host, item.kind == .link {
            parts.append(host)
        }
        if chatIsOpen {
            parts.append(item.date.formatted(date: .omitted, time: .shortened))
        } else if let chat = chatName(item) {
            parts.append(chat)
        }
        return parts.joined(separator: " · ")
    }

    /// A Bot Chat goes by its bot's name; another profile's chat is led by
    /// that profile's.
    private func chatName(_ item: ArtifactItem) -> String? {
        if item.isBotChat { return item.otherProfileLabel }
        let parts = [item.otherProfileLabel ?? "", item.sessionTitle].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Another profile's files are read through that profile.
    private func resolver(for item: ArtifactItem) -> GatewayMediaDataURLResolver {
        appState.artifactMediaResolver(for: item)
    }

    private func accessibilityName(_ item: ArtifactItem) -> String {
        [item.name, item.note ?? "", Self.kindLabel(item.kind),
         savedIDs.contains(item.id) ? AppLocalization.string("Saved") : "",
         item.isRemoved ? AppLocalization.string("Removed from Artifacts", table: .chat) : "",
         item.exists ? "" : AppLocalization.string("No longer on the host", table: .chat),
         item.exists || item.keptPath == nil ? "" : AppLocalization.string("Kept copy", table: .chat),
         chatIsOpen ? "" : chatName(item) ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    static func kindLabel(_ kind: ArtifactItem.Kind) -> String {
        switch kind {
        case .image: return AppLocalization.string("Image")
        case .video: return AppLocalization.string("Video", table: .chat)
        case .audio: return AppLocalization.string("Audio")
        case .page: return AppLocalization.string("Page", table: .chat)
        case .document: return AppLocalization.string("Document")
        case .file: return AppLocalization.string("File", table: .chat)
        case .link: return AppLocalization.string("Link", table: .chat)
        }
    }

    // MARK: - Opening

    private func open(_ item: ArtifactItem) {
        if let url = item.url, item.path == nil {
            openURL(url)
            return
        }
        guard item.path != nil, openingID == nil else { return }
        // A saved file whose original is gone opens its kept copy.
        guard let path = item.openPath else {
            missingIsTooLarge = false
            missing = item
            return
        }
        Haptics.light()
        if WorkspaceDocumentPolicy.isEnvironmentFile(path) {
            markdown = MarkdownDocument(name: item.name, path: path, text: "",
                                        gatewayMediaDataURL: nil, gatewayMediaFiles: nil)
            return
        }
        if item.kind == .image {
            openImage(item, path: path)
            return
        }
        let isMarkdown = MarkdownArtifact.isMarkdown(path)
        let mayBeText = (item.kind == .document || item.kind == .file)
            && WorkspaceFileKind(name: AppState.workspaceName(path)) == .text
        if isMarkdown || mayBeText {
            openText(item, path: path, formatted: isMarkdown)
            return
        }
        openingID = item.id
        let token = UUID()
        openToken = token
        let resolver = resolver(for: item)
        let key = currentKey
        openTask = Task { @MainActor in
            // A cancelled open unwinding late leaves a newer open's spinner,
            // also one of the same item on another dashboard.
            defer {
                if openToken == token {
                    openingID = nil
                    openToken = nil
                }
            }
            if item.kind == .page {
                guard let dataURL = await resolver.dataURL(for: path), !Task.isCancelled,
                      stillOwns(key) else { return }
                guard let html = HTMLPreviewPage.decodedDocument(fromDataURL: dataURL) else {
                    openFailed(item, key: key)
                    return
                }
                page = OpenPage(name: item.name, html: html)
                return
            }
            await presentAsFile(item, path: path, resolver: resolver, key: key)
        }
    }

    /// Whether the list still shows what an open began on: held while
    /// hidden (audit 1722), the list doesn't reload, and so doesn't cancel
    /// an open, when the dashboard or profile changes behind it. A file
    /// read for the one before isn't presented.
    private func stillOwns(_ key: ArtifactsListKey) -> Bool {
        currentKey.stillShows(openBegunOn: key)
    }

    /// Markdown keeps its formatted reader. Other eligible text files can
    /// open in the same sheet, with the original host file as the edit target.
    private func openText(_ item: ArtifactItem, path: String, formatted: Bool) {
        openingID = item.id
        let token = UUID()
        openToken = token
        let resolver = resolver(for: item)
        let key = currentKey
        openTask = Task { @MainActor in
            defer {
                if openToken == token {
                    openingID = nil
                    openToken = nil
                }
            }
            let trusted = item.source != .attached
            let editor = item.exists && trusted ? resolver.documentEditor(for: path) : nil
            let resolved = await resolver.resolvedDocumentPath(for: path)
            guard !Task.isCancelled, stillOwns(key) else { return }
            guard let resolvedPath = resolved else {
                openFailed(item, key: key)
                return
            }
            if WorkspaceDocumentPolicy.isEnvironmentFile(path, resolvedPath: resolvedPath) {
                markdown = MarkdownDocument(name: item.name, path: path, text: "", gatewayMediaDataURL: nil,
                                            gatewayMediaFiles: nil, resolvedPath: resolvedPath)
                return
            }
            let isConfiguration = WorkspaceDocumentPolicy.isConfiguration(path, resolvedPath: resolvedPath)
            let read = { (path: String) in
                if let editor { return await editor.dataURL() }
                return await resolver.dataURL(for: path)
            }
            let text: String?
            if formatted {
                text = await MarkdownArtifact.load(path: path, knownSize: item.size,
                                                   allowEmpty: editor != nil, dataURL: read)
            } else if (item.size ?? 0) <= Int64(DataURLLimits.maxDecodedBytes),
                      editor != nil || isConfiguration {
                text = await MarkdownArtifact.loadPlainText(path: path, dataURL: read)
            } else {
                text = nil
            }
            guard !Task.isCancelled, stillOwns(key) else { return }
            guard let text else {
                if isConfiguration {
                    markdown = MarkdownDocument(name: item.name, path: path, text: "",
                                                gatewayMediaDataURL: nil, gatewayMediaFiles: nil, resolvedPath: resolvedPath,
                                                revealFallback: {
                        await presentAsFile(item, path: path, resolver: resolver, key: key, showFailure: false)
                    })
                } else {
                    await presentAsFile(item, path: path, resolver: resolver, key: key)
                }
                return
            }
            // User attachments' MEDIA lines stay literal, as in the chat.
            markdown = MarkdownDocument(name: item.name, path: path, text: text,
                                        gatewayMediaDataURL: trusted && formatted ? { await resolver.dataURL(for: $0) } : nil,
                                        gatewayMediaFiles: trusted && formatted ? resolver : nil,
                                        editor: editor, resolvedPath: resolvedPath)
        }
    }

    /// Fetches the file as Open does (its kept copy when the original is
    /// gone) and hands it to the Files picker, which removes the fetched
    /// copy when it closes.
    private func saveToFiles(_ item: ArtifactItem) {
        guard openingID == nil else { return }
        guard let path = item.openPath else {
            missingIsTooLarge = false
            missing = item
            return
        }
        openingID = item.id
        let token = UUID()
        openToken = token
        let resolver = resolver(for: item)
        let key = currentKey
        openTask = Task { @MainActor in
            defer {
                if openToken == token {
                    openingID = nil
                    openToken = nil
                }
            }
            switch await resolver.file(for: path) {
            case .downloaded(let read):
                guard let download = HeldListOpen.downloadToShow(read, stillOwned: stillOwns(key)) else { return }
                if MediaPreviewPresenter.shared.presentSaveToFiles(downloaded: download) { return }
            case .tooLarge:
                openFailed(item, tooLarge: true, key: key)
                return
            case .unavailable:
                break
            }
            guard !Task.isCancelled else { return }
            let dataURL = await resolver.dataURL(for: path)
            guard !Task.isCancelled, stillOwns(key) else { return }
            if let dataURL, await MediaPreviewPresenter.shared.presentSaveToFiles(dataURL: dataURL, filename: item.name) {
                return
            }
            guard !Task.isCancelled, stillOwns(key) else { return }
            Haptics.error()
            saveFileFailed = true
        }
    }

    /// Downloads the file and opens it in its usual viewer (Quick Look, or
    /// the share sheet for active content). The fallback for a Markdown
    /// file that isn't readable text, and the path every other file takes.
    @discardableResult
    private func presentAsFile(_ item: ArtifactItem, path: String,
                               resolver: GatewayMediaDataURLResolver, key: ArtifactsListKey,
                               showFailure: Bool = true) async -> Bool {
        guard !Task.isCancelled, stillOwns(key) else { return false }
        // A video or a sound plays as it arrives, never downloaded whole first.
        if await resolver.openStreamed(path, title: item.name, stillWanted: { stillOwns(key) }) { return true }
        guard !Task.isCancelled, stillOwns(key) else { return false }
        switch await resolver.file(for: path) {
        case .downloaded(let read):
            guard let download = HeldListOpen.downloadToShow(read, stillOwned: !Task.isCancelled && stillOwns(key)) else {
                return false
            }
            let table = await DelimitedDocument.read(fileAt: download.file, name: item.name, filename: path)
            guard !Task.isCancelled, stillOwns(key) else {
                MediaPreviewPresenter.removeDirectory(download.directory)
                return false
            }
            if let table {
                MediaPreviewPresenter.removeDirectory(download.directory)
                markdown = table
                return true
            }
            if MediaPreviewPresenter.shared.present(downloaded: download) { return true }
        case .tooLarge:
            if showFailure { openFailed(item, tooLarge: true, key: key) }
            return false
        case .unavailable:
            break
        }
        // A cancelled download reads as unavailable; no fallback for a
        // list that has gone.
        guard !Task.isCancelled else { return false }
        guard let dataURL = await resolver.dataURL(for: path) else {
            if showFailure { openFailed(item, key: key) }
            return false
        }
        guard !Task.isCancelled, stillOwns(key) else { return false }
        let table = await DelimitedDocument.read(dataURL: dataURL, name: item.name, filename: path)
        guard !Task.isCancelled, stillOwns(key) else { return false }
        if let table {
            markdown = table
            return true
        }
        let shown = await MediaPreviewPresenter.shared.present(dataURL: dataURL, filename: item.name)
        if !shown, showFailure { openFailed(item, key: key) }
        return shown
    }

    /// Fetches an audio artifact's bytes for inline playback, discarding the
    /// copy if the list switched server or profile while the fetch was in flight.
    private func loadAudio(path: String, resolver: GatewayMediaDataURLResolver,
                           key: ArtifactsListKey) async -> ChatAudioClipPlayer.LoadResult {
        switch await resolver.file(for: path, maxBytes: DashboardFileDownloadLimits.maxInlineAudioBytes) {
        case .downloaded(let read):
            guard let download = HeldListOpen.downloadToShow(read, stillOwned: !Task.isCancelled && stillOwns(key)) else {
                return .discarded
            }
            let data = await Task.detached(priority: .userInitiated) {
                defer { MediaPreviewPresenter.removeDirectory(download.directory) }
                return try? Data(contentsOf: download.file)
            }.value
            return HeldListOpen.audioResultToReturn(data, stillOwned: !Task.isCancelled && stillOwns(key))
        case .tooLarge:
            return (!Task.isCancelled && stillOwns(key)) ? .tooLarge : .discarded
        case .unavailable:
            break
        }
        guard !Task.isCancelled, stillOwns(key) else { return .discarded }
        let dataURL = await resolver.dataURL(for: path)
        if let settled = HeldListOpen.audioFallbackSettled(
            fetched: dataURL != nil, stillOwned: !Task.isCancelled && stillOwns(key)
        ) {
            return settled
        }
        guard let dataURL else { return .unavailable }
        let data = await Task.detached(priority: .userInitiated) {
            DataURLLimits.decodeBase64DataURL(dataURL)
        }.value
        return HeldListOpen.audioResultToReturn(data, stillOwned: !Task.isCancelled && stillOwns(key))
    }

    /// A picture opens among the list's pictures, in the order they show,
    /// and swipes to the next one.
    private func openImage(_ item: ArtifactItem, path: String) {
        let tapped = galleryItem(item, path: path)
        let shown = savedOnly && hostIsOnScreen ? savedItems : ArtifactsClient.days(items).flatMap(\.items)
        let images = shown.compactMap { other -> ImageGalleryItem? in
            guard other.kind == .image, let path = other.openPath else { return nil }
            return other.id == item.id ? tapped : galleryItem(other, path: path)
        }
        if !ImageGallery.open(tapped, in: ImageGallerySource { images }) {
            openFailed(item, key: nil)
        }
    }

    private func galleryItem(_ item: ArtifactItem, path: String) -> ImageGalleryItem {
        .hostFile(path: path, title: item.name, resolver: resolver(for: item))
    }

    /// `key`: what the open began on; a failure for a list that has since
    /// moved to another server or profile isn't shown over it. Nil only for
    /// a failure the tap meets at once, with nothing awaited.
    private func openFailed(_ item: ArtifactItem, tooLarge: Bool = false, key: ArtifactsListKey?) {
        guard !Task.isCancelled, key.map(stillOwns) ?? true else { return }
        Haptics.error()
        missingIsTooLarge = tooLarge
        missing = item
    }

    // MARK: - Loading

    private func reload() async {
        let key = currentKey
        if !key.showsRows(of: loadedKey) {
            // Another server's list isn't shown, even dimmed, under this one,
            // nor a file of it still opening: also when this one has no
            // artifacts to show.
            feed = nil
            failure = nil
            // A list never loaded yet keeps an open begun on it (Places' preview
            // tapped): it opens once read, as the open checks its own key.
            if loadedKey != nil {
                openTask?.cancel()
                openTask = nil
                openingID = nil
                openToken = nil
            }
            loadedKey = nil
        } else if loadedKey?.profile != key.profile {
            // Another profile's rows may stay up, dimmed, but its file
            // still opening is not presented under this one.
            openTask?.cancel()
            openTask = nil
            openingID = nil
            openToken = nil
        }
        showKept(key)
        // Every reload, also one that loads nothing, outdates the request
        // before it: the previous dashboard's page can't land under this one.
        generation &+= 1
        let ticket = generation
        // Connected, and the plugin never said what it serves (its read
        // failed as Conduit connected): asked again here, as Settings ›
        // Conduit plugin asks on every visit, so the list isn't left on
        // its loader until the next connect.
        if hostIsOnScreen, !appState.supportsArtifacts, appState.isConnected, appState.notifierPlugin.state == .unknown {
            isLoading = true
            await appState.refreshNotifierPluginStatusOnce()
            guard ticket == generation else { return }
            if appState.notifierPlugin.state == .unknown, loadedKey != key {
                failure = AppLocalization.string("Couldn't reach this dashboard's notifier.")
                feed = nil
                loadedKey = key
            }
        }
        // A far chat's own dashboard whose plugin never said: asked there.
        let farDashboardID: UUID? = {
            switch scope {
            case .chat(_, let far?): return far.dashboardID
            case .bot(_, let far?): return far
            default: return nil
            }
        }()
        if !hostIsOnScreen, let farDashboardID, hostIsConnected, hostPlugin.state == .unknown {
            isLoading = true
            await appState.readKeptPluginStatusIfUnknown(farDashboardID)
            guard ticket == generation else { return }
            if hostPlugin.state == .unknown, loadedKey != key {
                failure = AppLocalization.string("Couldn't reach this dashboard's notifier.")
                feed = nil
                loadedKey = key
            }
        }
        guard hostServes else {
            isLoading = false
            return
        }
        isLoading = true
        defer { if ticket == generation { isLoading = false } }
        // One store at a time: the host reads two lists at once at most.
        // A refresh keeps the list it refreshes until every store answers.
        let refreshing = loadedKey == key
        let mark = ArtifactsShownFeeds.mark(for: key.dashboard)
        var pages: [ArtifactPage?] = []
        for (index, source) in key.sources.enumerated() {
            do {
                pages.append(try await appState.artifactsClient(for: source).page(
                    source, filter: key.filter, query: key.query, showMissing: key.showMissing,
                    // Another dashboard's removed ones are put back there.
                    showRemoved: key.showRemoved && source.dashboardID == nil, keptIn: answers(for: source)
                ))
            } catch is CancellationError {
                return
            } catch {
                // A bot's chat that can't be read leaves the rest listed,
                // with the rows it listed last time, which don't page on;
                // the first store is the list itself.
                if index > 0 {
                    pages.append(keptPage(source, for: key).map { ArtifactPage(items: $0.items, nextBefore: nil) })
                } else {
                    // A failed refresh keeps the list it was refreshing (and
                    // the end of it keeps paging).
                    guard ticket == generation, loadedKey != key else { return }
                    failure = UserFacingError.message(for: error)
                    feed = nil
                    loadedKey = key
                    return
                }
            }
            guard ticket == generation else { return }
            // Otherwise each store shows as it arrives, so a slow one
            // doesn't hold the page blank; the feed holds older rows back.
            guard !refreshing || pages.count == key.sources.count else { continue }
            feedMark = mark
            feed = ArtifactFeed(sources: Array(key.sources.prefix(pages.count)), pages: pages)
            failure = nil
            loadedKey = key
        }
    }

    /// Shows the list as it opened last time while Hermes is asked again
    /// (#1533), unless this key's rows are up already: kept only as it
    /// opens, of every kind and unsearched, and only when the list's own
    /// store (the first) kept its page.
    private func showKept(_ key: ArtifactsListKey) {
        guard loadedKey != key, hostPlugin.mayServe(ArtifactsClient.capability) else { return }
        // What another list over the same stores showed last, this launch:
        // the page from Sessions and from Bots Home open alike.
        if let shown = ArtifactsShownFeeds.feed(for: key) {
            feedMark = ArtifactsShownFeeds.mark(for: key.dashboard)
            feed = shown
            failure = nil
            loadedKey = key
            return
        }
        let pages = key.sources.map { keptPage($0, for: key) }
        guard let first = pages.first, first != nil else { return }
        feedMark = ArtifactsShownFeeds.mark(for: key.dashboard)
        feed = ArtifactFeed(sources: key.sources, pages: pages)
        failure = nil
        loadedKey = key
    }

    private func keptPage(_ source: ArtifactSource, for key: ArtifactsListKey) -> ArtifactPage? {
        guard let answers = answers(for: source) else { return nil }
        return ArtifactsClient.keptPage(source, filter: key.filter, query: key.query, showMissing: key.showMissing,
                                        in: answers)
    }

    /// Where a store's list is kept: on the dashboard open, for the
    /// store's profile. Another combined dashboard's isn't kept here.
    private func answers(for source: ArtifactSource) -> KeptAnswers? {
        source.dashboardID == nil ? appState.screenAnswers(profile: source.profile) : nil
    }

    /// Reads each store's saved set (once per profile), showing what was
    /// read last time while Hermes is asked, offline too.
    private func reloadSaved() async {
        let key = currentSavedKey
        savedGeneration &+= 1
        let ticket = savedGeneration
        let profiles = key.sources.map(\.profile)
        if savedKey?.sameStores(as: key) != true {
            savedFailure = nil
            let kept = profiles.map { ArtifactPinsClient.kept(profile: $0, in: appState.screenAnswers(profile: $0)) }
            if kept.contains(where: { $0 != nil }) {
                savedRows = kept
                savedKey = key
            } else {
                savedRows = []
                savedKey = nil
            }
        }
        guard key.served else {
            // Connected, and the plugin never said what it serves: asked
            // again, as the feed's refresh asks, so pulling Saved isn't a
            // no-op until the next connect.
            if appState.isConnected, appState.notifierPlugin.state == .unknown {
                await appState.refreshNotifierPluginStatusOnce()
                guard ticket == savedGeneration else { return }
                if currentSavedKey.served {
                    await reloadSaved()
                } else if appState.notifierPlugin.state == .unknown, savedKey == nil {
                    // Still no answer: say so, as the feed does, with Try
                    // Again, rather than leave Saved on its loader.
                    savedFailure = AppLocalization.string("Couldn't reach this dashboard's notifier.")
                }
            }
            return
        }
        var read: [String: [ArtifactItem]] = [:]
        var rows: [[ArtifactItem]?] = []
        for (index, profile) in profiles.enumerated() {
            if let done = read[profile] {
                rows.append(done)
                continue
            }
            do {
                let pins = try await appState.artifactPinsClient.list(
                    profile: profile, keptIn: appState.screenAnswers(profile: profile))
                read[profile] = pins
                rows.append(pins)
            } catch is CancellationError {
                return
            } catch {
                guard ticket == savedGeneration else { return }
                // The list's own store is Saved itself; another keeps
                // what it read last time.
                if index == 0, savedKey?.sameStores(as: key) != true {
                    savedFailure = UserFacingError.message(for: error)
                    savedKey = nil
                    return
                }
                rows.append(savedKey?.sameStores(as: key) == true && index < savedRows.count ? savedRows[index] : nil)
            }
        }
        guard ticket == savedGeneration else { return }
        savedRows = rows
        savedKey = key
        savedFailure = nil
    }

    /// The saved row for `item`, as Saved lists it: tagged with the store
    /// that holds the pin, so Edit Note and Remove act there even when the
    /// list showed it from another profile.
    private func savedItem(_ item: ArtifactItem) -> ArtifactItem? {
        guard savedKey?.sameStores(as: currentSavedKey) == true else { return nil }
        return ArtifactPinsClient.items(sources: ownSources, saved: savedRows).first { $0.id == item.id }
    }

    /// Saves `item` in the profile its store reads (or changes its note),
    /// then reads Saved again so every list shows it.
    private func save(_ item: ArtifactItem, note: String?, profile store: String? = nil) async {
        let profile = store ?? item.otherProfile ?? appState.activeProfile
        let dashboard = appState.activeDashboardID
        noting = nil
        do {
            let saved = try await appState.artifactPinsClient.save(item, note: note, profile: profile)
            guard appState.activeDashboardID == dashboard else { return }
            Haptics.success()
            // Shown at once, and kept if reading Saved again fails.
            changeSavedRows(profile: profile, seeding: true) { rows in
                rows.removeAll { $0.id == saved.id }
                rows.insert(saved, at: 0)
            }
            appState.screenAnswers(profile: profile).noteWrite(ArtifactPinsClient.listPath(profile: profile))
            await reloadSaved()
        } catch is CancellationError {
            return
        } catch {
            guard appState.activeDashboardID == dashboard else { return }
            Haptics.error()
            removeFailed = false
            saveFailure = UserFacingError.message(for: error)
        }
    }

    private func unsave(_ item: ArtifactItem) async {
        let profile = item.otherProfile ?? appState.activeProfile
        let dashboard = appState.activeDashboardID
        do {
            try await appState.artifactPinsClient.remove(item, profile: profile)
            guard appState.activeDashboardID == dashboard else { return }
            Haptics.success()
            changeSavedRows(profile: profile) { rows in rows.removeAll { $0.id == item.id } }
            appState.screenAnswers(profile: profile).noteWrite(ArtifactPinsClient.listPath(profile: profile))
            await reloadSaved()
        } catch is CancellationError {
            return
        } catch {
            guard appState.activeDashboardID == dashboard else { return }
            Haptics.error()
            removeFailed = true
            saveFailure = UserFacingError.message(for: error)
        }
    }

    /// A save or removal the host took, applied to every store of
    /// `profile` before Saved is read again. A save also lands in a store
    /// Saved hasn't read yet (its read failed or hasn't answered), so it
    /// shows at once and stays if reading again fails; a removal there
    /// has nothing to take out.
    private func changeSavedRows(profile: String, seeding: Bool = false,
                                 _ change: (inout [ArtifactItem]) -> Void) {
        let key = currentSavedKey
        if savedKey?.sameStores(as: key) != true {
            guard seeding else { return }
            savedRows = Array(repeating: nil, count: ownSources.count)
            savedKey = key
            savedFailure = nil
        }
        for (index, source) in ownSources.enumerated() where source.profile == profile && index < savedRows.count {
            guard var rows = savedRows[index] ?? (seeding ? [] : nil) else { continue }
            change(&rows)
            savedRows[index] = rows
        }
    }

    private func loadMore() async {
        guard let cursor = nextBefore, let key = loadedKey, key == currentKey, !isLoading,
              loadingBefore != cursor, key.sources.indices.contains(cursor.source) else { return }
        let ticket = generation
        loadingBefore = cursor
        defer { if loadingBefore == cursor { loadingBefore = nil } }
        do {
            let source = key.sources[cursor.source]
            let result = try await appState.artifactsClient(for: source).page(
                source, filter: key.filter, query: key.query,
                showMissing: key.showMissing, showRemoved: key.showRemoved && source.dashboardID == nil, before: cursor.before
            )
            guard ticket == generation else { return }
            feed?.append(result, at: cursor)
        } catch is CancellationError {
            return
        } catch {
            // The end of the list offers Try Again.
            guard ticket == generation else { return }
            failure = UserFacingError.message(for: error)
        }
    }
}

/// What an artifacts list was read for. The dashboard is part of it: two
/// servers' profiles can share a name (every server has a "default"), and
/// switching servers keeps the Chats tab's screens.
struct ArtifactsListKey: Equatable {
    let dashboard: UUID?
    let profile: String
    /// The stores it reads: the profile's (All's), and bots' for their Bot
    /// Chats.
    var sources: [ArtifactSource] = []
    let filter: ArtifactFilter
    let query: String
    var showMissing = true
    var showRemoved = false

    /// Whether rows read for `loaded` may stay up, dimmed, while this key's
    /// rows load: another filter or search, not another server.
    func showsRows(of loaded: ArtifactsListKey?) -> Bool {
        loaded?.dashboard == dashboard
    }

    /// Whether a list on this key still shows what an open began on: the
    /// same dashboard and profile, whatever the filter or search since.
    func stillShows(openBegunOn began: ArtifactsListKey) -> Bool {
        showsRows(of: began) && profile == began.profile
    }

    /// One host path can be another file in another profile, or on another
    /// server.
    static func thumbnailCacheKey(dashboard: UUID?, profile: String, path: String) -> NSString {
        NSString(string: "\(dashboard?.uuidString ?? "")\u{0}\(profile)\u{0}\(path)")
    }

    /// Audio rows scope `ChatAudioClipPlayer` clip IDs and problem state by
    /// dashboard and profile so identically pathed files on different servers
    /// or profiles do not bleed state across switches.
    static func audioClipID(dashboard: UUID?, profile: String, itemID: String) -> String {
        "artifact:\(dashboard?.uuidString ?? "")\u{0}\(profile)\u{0}\(itemID)"
    }
}

/// A file read for an open on a list that is held while hidden (audit
/// 1722): the list doesn't reload, and so doesn't cancel the open, when
/// the dashboard, profile or Folder root changes behind it.
enum HeldListOpen {
    /// The downloaded file to show: nil, its copy removed, once the list
    /// no longer shows what the open began on.
    static func downloadToShow(
        _ download: DashboardDownloadedFile, stillOwned: Bool,
        remove: (URL?) -> Void = MediaPreviewPresenter.removeDirectory
    ) -> DashboardDownloadedFile? {
        guard stillOwned else {
            remove(download.directory)
            return nil
        }
        return download
    }

    /// Inline audio bytes read or decoded off the main actor: discarded if the
    /// list moved to another server or profile while in flight, so the row
    /// records no problem for a read that isn't its own failure.
    /// What the data-URL fallback's fetch settles before any decode, nil
    /// when there is a URL to decode. Ownership first: a fetch that failed
    /// after the list moved is the abandoned read, not a failure this row
    /// should report (the order regressed twice in #4175, issue 4182).
    static func audioFallbackSettled(fetched: Bool, stillOwned: Bool) -> ChatAudioClipPlayer.LoadResult? {
        guard stillOwned else { return .discarded }
        return fetched ? nil : .unavailable
    }

    static func audioResultToReturn(_ data: Data?, stillOwned: Bool) -> ChatAudioClipPlayer.LoadResult {
        guard stillOwned else { return .discarded }
        guard let data else { return .unavailable }
        return .loaded(data)
    }
}

/// What a list's Saved was read for: its stores on a dashboard, and
/// whether the plugin keeps saved artifacts.
struct SavedListKey: Equatable {
    let dashboard: UUID?
    let sources: [ArtifactSource]
    let served: Bool

    /// The same stores, whether or not the plugin had said so yet.
    func sameStores(as other: SavedListKey) -> Bool {
        dashboard == other.dashboard && sources == other.sources
    }
}

/// An audio artifact row that plays in place through `ChatAudioClipPlayer`,
/// matching `InlineAudioClipView` in chat, while keeping the list's metadata,
/// note, bookmark badge, and full-screen Quick Look button.
private struct ArtifactAudioRow: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject private var player = ChatAudioClipPlayer.shared
    let item: ArtifactItem
    let dashboard: UUID?
    let profile: String
    let isSaved: Bool
    let detail: String
    let opening: Bool
    let load: () async -> ChatAudioClipPlayer.LoadResult
    let openFull: () -> Void
    @ScaledMetric(relativeTo: .body) private var playSize: CGFloat = 40
    @ScaledMetric(relativeTo: .footnote) private var expandSize: CGFloat = 32

    private var clipID: String {
        ArtifactsListKey.audioClipID(dashboard: dashboard, profile: profile, itemID: item.id)
    }
    private var clip: ChatAudioClipPlayer.Clip? {
        player.clip?.id == clipID ? player.clip : nil
    }
    private var problem: ChatAudioClipPlayer.Problem? { player.problems[clipID] }

    var body: some View {
        HStack(spacing: 12) {
            playButton
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: item.name)
                        .scaledFont(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isSaved {
                        Image(systemName: "bookmark.fill")
                            .scaledFont(.caption)
                            .foregroundStyle(Color.conduitAccent)
                            .accessibilityHidden(true)
                    }
                }
                if let note = item.note {
                    Text(verbatim: note)
                        .scaledFont(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.8))
                        .lineLimit(2)
                }
                if let clip, clip.duration > 0 {
                    AudioClipScrubber(
                        progress: player.progress,
                        duration: clip.duration,
                        tint: .conduitAccent,
                        secondary: .secondary,
                        seek: { player.seek(id: clipID, to: $0) }
                    )
                } else {
                    Text(verbatim: problem?.localizedDescription ?? detail)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(problem == nil ? 1 : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            openButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 60)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08))
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        // A profile switch on the same dashboard re-reads this row under a new
        // clip ID: the clip started under the old one is another profile's
        // row and would otherwise play on with no control here.
        .onChange(of: clipID) { oldID, _ in player.stop(id: oldID) }
        .onDisappear { player.stop(id: clipID) }
    }

    private var playButton: some View {
        Button {
            player.toggle(id: clipID, filename: item.name, loadResult: load)
        } label: {
            ZStack {
                Circle().fill(Color.conduitAccent.opacity(0.16))
                if clip?.phase == .loading {
                    ProgressView().tint(.conduitAccent)
                } else {
                    Image(systemName: clip?.phase == .playing ? "pause.fill" : "play.fill")
                        .scaledFont(.body.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                }
            }
            .frame(width: playSize, height: playSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(clip?.phase == .playing ? Text("Pause") : Text("Play"))
        .accessibilityValue(Text(verbatim: item.name))
    }

    private var openButton: some View {
        Button {
            // Quick Look has its own player; don't play underneath it.
            player.stop(id: clipID)
            openFull()
        } label: {
            Group {
                if opening {
                    ProgressView().tint(.secondary)
                } else {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(.footnote.weight(.semibold))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: expandSize, height: expandSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Open full screen"))
        .accessibilityHint(Text("Opens full screen with save and share"))
    }
}

/// A PDF's first page in a row's tile, read from the host and kept small;
/// a file it can't read keeps the document glyph.
private struct ArtifactPDFThumbnail: View {
    let item: ArtifactItem
    let resolver: GatewayMediaDataURLResolver
    let dashboard: UUID?
    let profile: String
    @State private var image: UIImage?

    private var cacheKey: NSString {
        ArtifactsListKey.thumbnailCacheKey(dashboard: dashboard, profile: profile, path: item.openPath ?? item.path ?? "")
    }

    /// The task restarts when the file it reads changes, not only its cache key.
    private var loadKey: String { "\(cacheKey)|\(item.openPath ?? "")" }

    /// A failed render is remembered by the file's size too, so one replaced
    /// at the same path gets another try (issue 4135).
    private var unrenderableKey: NSString {
        ArtifactThumbnailCache.unrenderableKey(for: cacheKey, size: item.size)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ArtifactIcon(kind: .document)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .task(id: loadKey) { await loadThumbnail() }
        .accessibilityHidden(true)
    }

    private func loadThumbnail() async {
        // A row can move from its original to its kept copy, or another
        // path: never show the last one's page while the new one loads.
        image = nil
        guard let path = item.openPath,
              ArtifactPreviewPolicy.canRead(openPath: path, size: item.size) else { return }
        // Taken before any read: a purge from here on keeps what this load
        // finds out of the cache.
        let started = ArtifactThumbnailCache.currentGeneration
        if let cached = ArtifactThumbnailCache.shared.object(forKey: cacheKey) {
            image = cached
            return
        }
        if let kept = await ArtifactThumbnailCache.keptImage(forKey: cacheKey, size: item.size, generation: started) {
            guard !Task.isCancelled else { return }
            image = kept
            return
        }
        // A file already known not to render keeps its glyph without another
        // read, until its path or size changes (issue 4135).
        guard !ArtifactThumbnailCache.isUnrenderable(forKey: unrenderableKey) else { return }
        guard let dataURL = await resolver.dataURL(for: path), !Task.isCancelled else { return }
        async let page = ArtifactPreviewRenderer.pdfPage(dataURL: dataURL)
        let rendered = await page
        guard !Task.isCancelled else { return }
        guard let rendered else {
            ArtifactThumbnailCache.markUnrenderable(forKey: unrenderableKey, generation: started)
            return
        }
        ArtifactThumbnailCache.store(rendered, forKey: cacheKey, size: item.size, generation: started)
        image = rendered
    }
}

/// What a video's frame read produced: a frame, a file that can't render
/// (remembered so its row keeps the glyph), or a temporary failure worth
/// retrying, such as the temporary copy not writing (issue 4135's review).
private enum ArtifactPreviewOutcome {
    case rendered(UIImage)
    case unrenderable
    case retryable
}

/// Reads the bytes a preview needs and draws them off the main actor. A
/// child task (`async let`) follows the tile's cancellation, so scrolling
/// away stops the work instead of decoding a frame nobody sees.
private enum ArtifactPreviewRenderer {
    nonisolated static func pdfPage(dataURL: String) async -> UIImage? {
        guard !Task.isCancelled, let data = DataURLLimits.decodeBase64DataURL(dataURL),
              !Task.isCancelled, let document = PDFDocument(data: data),
              let first = document.page(at: 0) else { return nil }
        let bounds = first.bounds(for: .cropBox)
        guard bounds.width > 0, bounds.height > 0, !Task.isCancelled else { return nil }
        let scale = 120 / max(bounds.width, bounds.height)
        return first.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale),
                               for: .cropBox)
    }

    nonisolated static func videoFrame(dataURL: String, path: String) async -> ArtifactPreviewOutcome {
        guard !Task.isCancelled else { return .retryable }
        guard let data = DataURLLimits.decodeBase64DataURL(dataURL) else {
            return .unrenderable
        }
        guard !Task.isCancelled else { return .retryable }
        let ext = (path as NSString).pathExtension
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("artifact-frame-\(UUID().uuidString)", isDirectory: false)
            .appendingPathExtension(ext.isEmpty ? "mp4" : ext)
        defer { try? FileManager.default.removeItem(at: temporary) }
        // A temporary copy that can't be written says nothing about whether
        // the video renders: retry when the row shows again.
        guard !Task.isCancelled else { return .retryable }
        do {
            try data.write(to: temporary, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return .retryable
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: temporary))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        // A moment in, so a clip fading in from black still shows
        // something; the very first frame is the fallback.
        if let frame = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)),
           !Task.isCancelled {
            return .rendered(UIImage(cgImage: frame.image))
        }
        guard !Task.isCancelled else { return .retryable }
        guard let frame = try? await generator.image(at: .zero) else { return .unrenderable }
        return .rendered(UIImage(cgImage: frame.image))
    }
}

/// A row's round-cornered kind glyph.
private struct ArtifactIcon: View {
    let kind: ArtifactItem.Kind

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 40, height: 40)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch kind {
        case .image: return "photo"
        case .video: return "play.rectangle"
        case .audio: return "waveform"
        case .page: return "chart.xyaxis.line"
        case .document: return "doc.text"
        case .file: return "doc"
        case .link: return "link"
        }
    }

    private var tint: Color {
        switch kind {
        case .page: return .conduitAccent
        case .document, .file: return .red
        case .audio: return .blue
        case .image, .video: return .purple
        case .link: return .secondary
        }
    }
}

/// A picture's thumbnail, or a video's first frame (read from the host and
/// kept small), in a grid tile. A video the host can't give whole (past the
/// read limit) keeps its play glyph.
struct ArtifactThumbnail: View {
    let item: ArtifactItem
    let resolver: GatewayMediaDataURLResolver
    let dashboard: UUID?
    let profile: String
    @State private var image: UIImage?

    private var cacheKey: NSString {
        ArtifactsListKey.thumbnailCacheKey(dashboard: dashboard, profile: profile, path: item.openPath ?? item.path ?? "")
    }

    /// The task restarts when the file it reads changes, not only its cache key.
    private var loadKey: String { "\(cacheKey)|\(item.openPath ?? "")" }

    /// A failed render is remembered by the file's size too, so one replaced
    /// at the same path gets another try (issue 4135).
    private var unrenderableKey: NSString {
        ArtifactThumbnailCache.unrenderableKey(for: cacheKey, size: item.size)
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(Color.primary.opacity(0.08))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
            } else {
                placeholderGlyph
            }
            if image == nil {
                Text(verbatim: item.name)
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(7)
            }
        }
        .overlay {
            if item.kind == .video, image != nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(.black.opacity(0.55), in: Circle())
                    .accessibilityHidden(true)
            }
        }
        .task(id: loadKey) { await loadThumbnail() }
    }

    private var placeholderGlyph: some View {
        Image(systemName: item.kind == .video ? "play.fill" : "photo")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadThumbnail() async {
        // A tile can be reused for another artifact: never show its last
        // image while the new one is judged or loaded.
        image = nil
        switch item.kind {
        case .image: await loadImageThumbnail()
        case .video: await loadVideoThumbnail()
        default: return
        }
    }

    private func loadImageThumbnail() async {
        if item.path == nil, let url = item.url {
            // A web image: fetched and downsampled within bounds, like the
            // same picture in the chat.
            if let cached = BoundedRemoteImage.cachedImage(url, maxPixelSize: 360) {
                image = cached
                return
            }
            image = nil
            guard case .image(let thumbnail) = await BoundedRemoteImage.load(url, maxPixelSize: 360),
                  !Task.isCancelled else { return }
            image = thumbnail
            return
        }
        guard let path = item.openPath else { return }
        // Taken before any read: a purge from here on keeps what this load
        // finds out of the cache.
        let started = ArtifactThumbnailCache.currentGeneration
        if let cached = ArtifactThumbnailCache.shared.object(forKey: cacheKey) {
            image = cached
            return
        }
        if let kept = await ArtifactThumbnailCache.keptImage(forKey: cacheKey, size: item.size, generation: started) {
            guard !Task.isCancelled else { return }
            image = kept
            return
        }
        image = nil
        // A picture that can't be decoded keeps its glyph without another
        // read, until its path or size changes (issue 4135).
        guard !ArtifactThumbnailCache.isUnrenderable(forKey: unrenderableKey) else { return }
        guard let dataURL = await resolver.dataURL(for: path), !Task.isCancelled else { return }
        let thumbnail = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let data = DataURLLimits.decodeBase64DataURL(dataURL),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cgImage)
        }.value
        guard !Task.isCancelled else { return }
        guard let thumbnail else {
            ArtifactThumbnailCache.markUnrenderable(forKey: unrenderableKey, generation: started)
            return
        }
        ArtifactThumbnailCache.store(thumbnail, forKey: cacheKey, size: item.size, generation: started)
        image = thumbnail
    }

    /// A video's first readable frame, taken from the file the host gives.
    /// The file is written to a temporary copy only because the generator
    /// reads a URL; it goes as soon as the frame is made.
    private func loadVideoThumbnail() async {
        guard item.path != nil, let path = item.openPath,
              ArtifactPreviewPolicy.canRead(openPath: path, size: item.size) else { return }
        // Taken before any read: a purge from here on keeps what this load
        // finds out of the cache.
        let started = ArtifactThumbnailCache.currentGeneration
        if let cached = ArtifactThumbnailCache.shared.object(forKey: cacheKey) {
            image = cached
            return
        }
        if let kept = await ArtifactThumbnailCache.keptImage(forKey: cacheKey, size: item.size, generation: started) {
            guard !Task.isCancelled else { return }
            image = kept
            return
        }
        image = nil
        // A codec AVFoundation can't decode keeps its play glyph without
        // another read, until its path or size changes (issue 4135).
        guard !ArtifactThumbnailCache.isUnrenderable(forKey: unrenderableKey) else { return }
        guard let dataURL = await resolver.dataURL(for: path), !Task.isCancelled else { return }
        async let frame = ArtifactPreviewRenderer.videoFrame(dataURL: dataURL, path: path)
        let outcome = await frame
        guard !Task.isCancelled else { return }
        switch outcome {
        case .rendered(let rendered):
            ArtifactThumbnailCache.store(rendered, forKey: cacheKey, size: item.size, generation: started)
            image = rendered
        case .unrenderable:
            ArtifactThumbnailCache.markUnrenderable(forKey: unrenderableKey, generation: started)
        case .retryable:
            break
        }
    }
}

/// Thumbnails by host path, so scrolling back doesn't read them again,
/// and kept on the phone (Caches, under a budget) so the next launch's
/// Artifacts page draws them at once instead of reading every file again
/// (on Gridania its first open filled tiles one by one for over 6.5 s,
/// 2026-12-17). They go with the chats' pictures at Sign Out, Remove
/// Dashboard and Delete Saved Chats (`wipeOfflineChatCache`, issue 2512):
/// the next sign-in may be another account.
enum ArtifactThumbnailCache {
    /// Past this the least recently used kept thumbnails go until the
    /// folder is back under `diskTrimTargetBytes`; a 360-pixel JPEG is a
    /// few tens of kilobytes.
    static let diskBudgetBytes = 40 * 1024 * 1024
    static let diskTrimTargetBytes = 30 * 1024 * 1024

    static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ArtifactThumbnails", isDirectory: true)
    }

    /// Moves on with every `purge`: a read or render that started before
    /// one keeps nothing, in memory or on disk. A tile takes it as its load
    /// starts and hands it to `keptImage` and `store`.
    private nonisolated(unsafe) static var generation = 0
    private static let lock = NSLock()

    static var currentGeneration: Int { lock.withLock { generation } }

    /// Purges whose folder removal hasn't run yet: until it has, no kept
    /// file is read (it's about to go) and none is written (it would go
    /// with it).
    private nonisolated(unsafe) static var removalsPending: [String: Int] = [:]

    /// Read only under `lock`, as every caller holds it.
    private static func removalPending(in directory: URL) -> Bool {
        (removalsPending[directory.standardizedFileURL.path] ?? 0) > 0
    }

    /// The kept file's name: the thumbnail key and the file's reported
    /// size, so a file replaced at the same path is drawn anew.
    static func diskFile(forKey key: NSString, size: Int64?, in directory: URL = directory) -> URL {
        let stem = SHA256.hash(data: Data("\(key)\u{0}\(size.map { String($0) } ?? "")".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(stem).thumb")
    }

    /// The thumbnail kept on the phone for `key`, read off the main thread,
    /// and held in memory from then on; nil when none is kept.
    static func keptImage(forKey key: NSString, size: Int64?, generation started: Int, in directory: URL = directory) async -> UIImage? {
        let file = diskFile(forKey: key, size: size, in: directory)
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard lock.withLock({ !removalPending(in: directory) }),
                  let data = try? Data(contentsOf: file), let image = UIImage(data: data) else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return image
        }.value
        guard let image else { return nil }
        // A purge while the file was read: it's gone, keep nothing.
        let current = lock.withLock { () -> Bool in
            guard generation == started else { return false }
            shared.setObject(image, forKey: key, cost: cost(of: image))
            return true
        }
        return current ? image : nil
    }

    /// Holds a thumbnail in memory and keeps it on the phone for the next
    /// launch (the write off the caller's thread), unless a purge came since
    /// `started`, the generation its load began in.
    static func store(_ image: UIImage, forKey key: NSString, size: Int64?, generation started: Int, in directory: URL = directory) {
        let current = lock.withLock { () -> Bool in
            guard generation == started else { return false }
            store(image, forKey: key)
            return true
        }
        guard current else { return }
        let file = diskFile(forKey: key, size: size, in: directory)
        Task.detached(priority: .utility) {
            guard let data = encoded(image) else { return }
            let kept = lock.withLock { () -> Bool in
                guard generation == started, !removalPending(in: directory) else { return false }
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    var folder = directory
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? folder.setResourceValues(values)
                    try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    return true
                } catch {
                    return false
                }
            }
            if kept {
                TranscriptImageCache.trim(directory, budget: diskBudgetBytes, target: diskTrimTargetBytes)
            }
        }
    }

    /// A picture with transparency is kept as PNG, so its clear parts stay
    /// clear; anything else as JPEG, smaller.
    static func encoded(_ image: UIImage) -> Data? {
        let alpha = image.cgImage?.alphaInfo ?? .none
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast:
            return image.jpegData(compressionQuality: 0.8)
        default:
            return image.pngData()
        }
    }

    private static func cost(of image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }

    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        // About 50 thumbnails of 360 pixels at full size.
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Files a preview has already failed on, by thumbnail key and size. A
    /// corrupt PDF, or a video AVFoundation can't decode, keeps its glyph
    /// without reading up to 16 MB again every time its row shows (#4135).
    private static let unrenderable: NSCache<NSString, NSNull> = {
        let cache = NSCache<NSString, NSNull>()
        cache.countLimit = 300
        return cache
    }()

    static func store(_ image: UIImage, forKey key: NSString) {
        shared.setObject(image, forKey: key, cost: cost(of: image))
    }

    /// Remembers a failed render, unless a purge came after its load
    /// started: the purge promised that file another try.
    static func markUnrenderable(forKey key: NSString, generation started: Int) {
        lock.withLock {
            guard generation == started else { return }
            unrenderable.setObject(NSNull(), forKey: key)
        }
    }

    static func isUnrenderable(forKey key: NSString) -> Bool {
        unrenderable.object(forKey: key) != nil
    }

    /// The key a failed render is remembered under: its thumbnail key and
    /// the file's reported size, so a file replaced at the same path gets
    /// another try (issue 4135).
    static func unrenderableKey(for key: NSString, size: Int64?) -> NSString {
        NSString(string: "\(key)\u{0}\(size.map { String($0) } ?? "")")
    }

    /// Every dashboard's: NSCache can't list its keys, as
    /// TranscriptImageCache can't tell its files apart by server, and the
    /// kept files are named by a hash. Renders under way keep nothing.
    @discardableResult
    static func purge(in directory: URL = directory) -> Task<Void, Never> {
        // Under the lock the kept reads, stores and failed-render marks
        // check: none lands between the bump and the clear.
        let folder = directory.standardizedFileURL.path
        lock.withLock {
            unrenderable.removeAllObjects()
            generation += 1
            removalsPending[folder, default: 0] += 1
            shared.removeAllObjects()
        }
        // The removal itself runs outside the lock (a full folder takes a
        // while, and tiles on the main actor take the lock): the pending
        // count keeps reads and writes off the folder meanwhile.
        return Task.detached(priority: .utility) {
            _ = try? FileManager.default.removeItem(at: directory)
            lock.withLock {
                let left = (removalsPending[folder] ?? 1) - 1
                removalsPending[folder] = left > 0 ? left : nil
            }
        }
    }
}

/// The list's search and its Show Missing Files toggle: in the navigation
/// bar of the page or sheet it fills, or (beside the chat, `inPanel`) in
/// the list itself.
private struct ArtifactsListChrome: ViewModifier {
    let inPanel: Bool
    @Binding var query: String
    @Binding var showMissing: Bool
    let offersMissing: Bool
    /// Nil where the host doesn't remove artifacts from the lists, or the
    /// feed isn't what shows.
    var showRemoved: Binding<Bool>?
    var select: (() -> Void)?

    func body(content: Content) -> some View {
        if inPanel {
            content
        } else {
            content
                .pageSearchable(text: $query, prompt: Text("Search names and chats"))
                .toolbar {
                    if offersMissing {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                if let select {
                                    Button(action: select) {
                                        Label(AppLocalization.string("Select", table: .chat), systemImage: "checkmark.circle")
                                    }
                                }
                                Toggle("Show Missing Files", isOn: $showMissing)
                                if let showRemoved {
                                    Toggle(AppLocalization.string("Show Removed", table: .chat), isOn: showRemoved)
                                }
                            } label: {
                                Label("More", systemImage: "ellipsis.circle")
                            }
                        }
                    }
                }
        }
    }
}

/// The list's search beside the chat.
private struct ArtifactsInlineSearch: View {
    @Binding var query: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(AppLocalization.string("Search names and chats"), text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear search"))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
