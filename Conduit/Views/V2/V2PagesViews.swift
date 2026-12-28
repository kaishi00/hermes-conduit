//
//  V2PagesViews.swift
//  Conduit
//
//  Live Pages (PagesClient): the pages Hermes publishes and keeps updating
//  on the host, like Claude's artifacts. Listed on a page of their own (a
//  tab from Settings > Appearance > Tabs, or pushed from Places) and under
//  Artifacts' Live Pages chip, for the profile in
//  use, All's other profiles, each bot's and every combined dashboard's
//  (AppState.pageSources), searched by title and description, deleted with
//  a long-press. A page opens full screen, interactive, with its versions,
//  Share and Reload, and keeps its data on the host (PageStorageBridge).
//

import Combine
import SwiftUI

/// Live Pages, mounted the way Artifacts is: its page follows the gate's
/// held updates. `root`: the tab's root; otherwise a pushed route.
struct V2PagesPageGate: View, Equatable {
    @IdentityEquatable var appState: AppState
    var root = true

    var body: some View {
        V2HeldPage(appState: appState, root: root) { V2PagesPage() }
    }
}

/// The tab's root: the list, its search in the navigation bar.
struct V2PagesPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @StateObject private var model = PagesListModel()
    @State private var query = ""

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    PagesListContent(appState: appState, model: model, query: query)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.reloadAvailablePages(in: appState) }
        }
        .navigationTitle(Text(AppLocalization.string("Live Pages")))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if appState.supportsPages {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        appState.startNewChatFromLink(NewChatLink(text: LivePresentation.prompt, sends: false))
                    } label: {
                        Label("Create presentation", systemImage: "rectangle.stack.badge.plus")
                    }
                }
            }
        }
        .pageSearchable(text: $query, prompt: Text(AppLocalization.string("Search Live Pages", table: .chat)))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
    }
}
private struct LivePageTile: View {
    let id: String
    let title: String
    let summary: String
    let detail: String
    let compact: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let seed = id.utf16.reduce(UInt32(0)) { ($0 &* 31) &+ UInt32($1) }
        let tint = [Color.teal, .orange, .purple, .blue, .green][Int(seed % 5)]
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let large = typeSize.isAccessibilitySize
        VStack(spacing: 0) {
            if !compact {
                // The cover uses only the id. Opening a page is what loads its HTML.
                Canvas { context, size in
                    context.scaleBy(x: size.width / 320, y: size.height / 104)
                    if seed % 3 == 0 {
                        for i in 0..<5 {
                            let circle = CGRect(x: 30 + 41 * CGFloat(i), y: -18, width: 140, height: 140)
                            context.fill(Path(ellipseIn: circle), with: .color(tint.opacity(0.21)))
                        }
                        context.fill(Path(ellipseIn: CGRect(x: 72, y: 24, width: 56, height: 56)), with: .color(.white.opacity(0.8)))
                        return
                    }
                    if seed % 3 == 1 {
                        for i in 0..<14 {
                            let y = CGFloat(i) * 6
                            var wave = Path()
                            wave.move(to: CGPoint(x: -5, y: 15 + y))
                            wave.addQuadCurve(to: CGPoint(x: 154, y: 9 + y), control: CGPoint(x: 68, y: y - 42))
                            wave.addQuadCurve(to: CGPoint(x: 330, y: y - 4), control: CGPoint(x: 240, y: 60 + y))
                            context.stroke(wave, with: .color(tint.opacity(0.65)), lineWidth: 1)
                        }
                        return
                    }
                    let sun = CGRect(x: 41 + CGFloat(seed % 185), y: 20, width: 48, height: 48)
                    context.fill(Path(ellipseIn: sun), with: .color(.white.opacity(0.8)))
                    func ridge(_ start: CGFloat, _ control: CGPoint, _ middle: CGPoint, _ end: CGFloat) -> Path {
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: start))
                        path.addQuadCurve(to: middle, control: control)
                        path.addQuadCurve(to: CGPoint(x: 320, y: end),
                                          control: CGPoint(x: 2 * middle.x - control.x, y: 2 * middle.y - control.y))
                        path.addLine(to: CGPoint(x: 320, y: 104))
                        path.addLine(to: CGPoint(x: 0, y: 104))
                        path.closeSubpath()
                        return path
                    }
                    context.fill(ridge(78, .init(x: 52, y: 24), .init(x: 138, y: 65), 27), with: .color(tint.opacity(0.24)))
                    context.fill(ridge(54, .init(x: 92, y: 115), .init(x: 192, y: 65), 74), with: .color(tint.opacity(0.42)))
                    context.fill(ridge(102, .init(x: 74, y: 53), .init(x: 171, y: 83), 67), with: .color(tint.opacity(0.67)))
                }
                .frame(height: 104)
                .background(tint.opacity(0.18))
                .accessibilityHidden(true)
            }
            HStack(spacing: 12) {
                if compact && !large {
                    Image(systemName: "doc.text")
                        .scaledFont(.title3)
                        .foregroundStyle(tint)
                        .frame(width: 40, height: 44)
                        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                    Text(verbatim: title)
                        .scaledFont(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(large ? nil : 2)
                    if !summary.isEmpty {
                        Text(verbatim: summary)
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(large ? nil : (compact ? 1 : 2))
                    }
                    Text(verbatim: detail)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, compact ? 0 : 6)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(compact ? 12 : 16)
        }
        .background(Color.primary.opacity(0.04))
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.1)) }
        .contentShape(shape)
    }
}

/// The rows, or what stands in for them: the update notice, the loader, a
/// failure with Try Again, the empty list. Read once it shows and whenever
/// the profile or dashboard changes.
struct PagesListContent: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Passed in, not read from the page's held updates: the list also
    /// shows in a sheet over a chat (a card's All Live Pages).
    let appState: AppState
    @ObservedObject var model: PagesListModel
    let query: String
    /// The stores listed, when not every one the app reads: one bot's, in
    /// its overview.
    var sources: [PageSource]? = nil

    @EnvironmentObject private var updates: V2ShownUpdates
    private var compact: Bool { updates.compactPages }
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var open: PageRow?
    @State private var deleting: PageRow?
    @State private var deleteFailed = false
    @State private var retries = 0

    /// What the list is read for: a profile or dashboard switch, All
    /// turned on or off, a bot added, or a plugin saying it keeps pages,
    /// reads it again.
    private struct Reading: Equatable {
        let dashboard: UUID?
        let sources: [PageSource]
        let connected: Bool
        let retries: Int
    }

    private var listed: [PageSource] { sources ?? appState.pageSources }

    private var reading: Reading {
        Reading(dashboard: appState.activeDashboardID, sources: listed, connected: appState.isConnected, retries: retries)
    }

    var body: some View {
        content
            .task(id: reading) {
                if let sources {
                    await model.reloadPages(sources, in: appState)
                } else {
                    await model.reloadAvailablePages(in: appState)
                }
            }
            // From the registry itself, not a read of `appState` in this body: pushed in a bot's
            // overview or a card's All Live Pages, nothing above this list need draw again on a
            // switch, and `onChange` runs only when the body does.
            .onReceive(appState.$savedDashboardRegistry.map(\.activeDashboardID).removeDuplicates().dropFirst()) { _ in
                // A confirmation still up is for the page of the dashboard it opened under, and so
                // is a page still open: their client is one the switch outdated.
                deleting = nil
                open = nil
                model.reset()
            }
            .sheet(item: $open) { row in
                appState.pageViewer(row)
            }
            .confirmationDialog(
                Text(AppLocalization.string("Delete this page?", table: .chat)),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible,
                presenting: deleting
            ) { row in
                Button(AppLocalization.string("Delete"), role: .destructive) {
                    Task {
                        let visit = appState.dashboardSwitchGeneration
                        let result = await model.delete(row, with: appState.pagesClient(for: row.source))
                        if result == false { deleteFailed = true }
                        if result == true, visit == appState.dashboardSwitchGeneration {
                            appState.removeLivePageFromWidget(row)
                        }
                    }
                }
            } message: { _ in
                Text(AppLocalization.string("Hermes removes the page, every version of it and what it saved.", table: .chat))
            }
            .alert(Text(AppLocalization.string("Couldn't delete the page. Try again.", table: .chat)), isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            }
    }

    @ViewBuilder
    private var content: some View {
        let shown = model.shown(query: query)
        // Another combined dashboard that keeps pages still lists its own.
        if !appState.notifierPlugin.mayServe(PagesClient.capability), listed.isEmpty {
            unavailable(
                title: Text(PluginUpdateAsk.title(AppLocalization.string("Update the Conduit plugin"))),
                detail: Text(AppLocalization.string("Live Pages need a newer Conduit plugin on your Hermes host.", table: .chat)),
                symbol: "arrow.down.circle"
            )
        } else if shown.isEmpty, case .failed(let message) = model.phase {
            ContentUnavailableView {
                Label(AppLocalization.string("Live Pages couldn't load", table: .chat), systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Try Again") { retries += 1 }
            }
            .frame(maxWidth: .infinity, minHeight: 280)
        } else if shown.isEmpty, model.phase != .loaded {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if shown.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty {
            unavailable(title: Text("No Results"), detail: Text("Nothing here matches."), symbol: "magnifyingglass")
        } else if shown.isEmpty {
            unavailable(
                title: Text(AppLocalization.string("No Live Pages Yet", table: .chat)),
                detail: Text(AppLocalization.string("Ask Hermes for a tracker, a checklist or a calculator and it can publish one here.", table: .chat)),
                symbol: "macwindow.badge.plus"
            )
        } else {
            let columns = compact || typeSize.isAccessibilitySize
                ? [GridItem(.flexible())]
                : [GridItem(.adaptive(minimum: 254), spacing: 14, alignment: .top)]
            VStack(alignment: .trailing, spacing: 12) {
                Picker(selection: $updates.compactPages) {
                    Label(AppLocalization.string("Gallery view"), systemImage: "square.grid.2x2").tag(false)
                    Label(AppLocalization.string("List view"), systemImage: "list.bullet").tag(true)
                } label: {
                    Text(AppLocalization.string("Live Pages"))
                }
                .labelStyle(.iconOnly)
                .pickerStyle(.segmented)
                .frame(width: 108)
                LazyVGrid(columns: columns, spacing: compact ? 8 : 14) {
                    ForEach(shown) { row in
                        self.row(row)
                    }
                }
            }
            .padding(.top, 10)
        }
    }

    private func unavailable(title: Text, detail: Text, symbol: String) -> some View {
        ContentUnavailableView {
            Label { title } icon: { Image(systemName: symbol) }
        } description: {
            detail
        }
        .frame(maxWidth: .infinity, minHeight: 280)
    }

    private func row(_ row: PageRow) -> some View {
        let page = row.page
        return Button {
            open = row
        } label: {
            LivePageTile(id: page.id, title: page.title, summary: page.description,
                         detail: Self.detail(row), compact: compact)
        }
        .buttonStyle(PressableButtonStyle())
        .contextMenu {
            Button {
                open = row
            } label: {
                Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button(role: .destructive) {
                deleting = row
            } label: {
                Label(AppLocalization.string("Delete"), systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text(AppLocalization.string("Delete"))) { deleting = row }
    }

    /// Whose it is (another profile's, a bot's or another dashboard's),
    /// when it changed last, and how many versions it has.
    static func detail(_ row: PageRow) -> String {
        let page = row.page
        var parts: [String] = []
        if let label = V2PagesListDetail.label(row) { parts.append(label) }
        if let updated = page.updatedAt {
            parts.append(updated.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))
        }
        parts.append(AppLocalization.string("\(page.versionCount) versions", table: .chat))
        return parts.joined(separator: " · ")
    }
}

/// The page a viewer shows: its versions, the HTML of the one showing and why a read of it failed.
@MainActor
final class PageViewerModel: ObservableObject {
    let id: String
    let client: PagesClient
    @Published private(set) var title: String
    @Published private(set) var meta: PageMeta?
    /// The version showing; nil is the current one.
    @Published private(set) var version: Int?
    /// The version is the one a reply named: shown as it was, read-only
    /// even when it's the current one, as the reply's card shows it. Picking
    /// a version in the menu ends that.
    @Published private(set) var named: Bool
    @Published private(set) var html: String?
    /// The card itself, for a page that is one (KeptCards); `html` is nil then.
    @Published private(set) var card: KeptCard?
    /// Its live values couldn't be asked again: they show as they last were.
    @Published private(set) var valuesFailed = false
    @Published private(set) var failure: String?
    /// The host no longer has the page, or this version of it.
    @Published private(set) var isGone = false
    /// Counts reloads, so Reload draws the page afresh even when its HTML
    /// is the same.
    @Published private(set) var reloads = 0
    private let storages = PageStorageCache()
    /// Counts loads, so only the newest one's answer is shown: another
    /// version picked, or Reload tapped again, while one is read.
    private var loads = 0
    /// The load whose card's values are being asked again.
    private var refreshing: Int?

    init(id: String, client: PagesClient, title: String, version: Int? = nil, html: String? = nil) {
        self.id = id
        self.client = client
        self.title = title
        self.version = version
        named = version != nil
        self.html = html
    }

    /// An older version than the current one only reads its data, and so
    /// does the version a reply named.
    var isOlder: Bool {
        if named { return true }
        guard let version, let current = meta?.summary.current else { return version != nil }
        return version < current
    }

    /// Why a reload failed while the copy from before it still shows.
    var reloadFailure: String? { isDrawn ? failure : nil }

    /// Whether there's a page or a card to show.
    var isDrawn: Bool { html != nil || card != nil }

    var hasStaleValues: Bool { valuesFailed || card?.problems.isEmpty == false }

    var storage: PageStorage {
        storages.storage(for: id, client: client, readOnly: isOlder, dashboard: nil)
    }

    /// A version picked in the menu; `load` reads it.
    func show(_ picked: Int) {
        named = false
        version = picked == meta?.summary.current ? nil : picked
    }

    /// Whether the viewer draws a page this size: up to what a card or a written page draws.
    static func draws(_ page: String) -> Bool {
        page.utf8.count <= HTMLPreviewPage.maximumDocumentBytes
    }

    /// The page's versions and the HTML of the one showing. `reloading`
    /// reads both again over a page already drawn, which stays when that fails.
    /// A card's live values are asked again after it, unless they're younger
    /// than `maxAge` seconds (a few minutes as it opens, now on Reload).
    func load(reloading: Bool = false, maxAge: TimeInterval? = nil) async {
        failure = nil
        isGone = false
        if !reloading {
            html = nil
            card = nil
        }
        let wanted = version
        loads += 1
        let load = loads
        do {
            let read = try await client.meta(id)
            // A later load reads the page itself: this one's answer, the
            // versions and title included, may be the older of the two.
            guard load == loads else { return }
            if read.summary.isCard {
                let kept = try await client.card(id, version: wanted)
                guard load == loads else { return }
                meta = read
                title = read.summary.title
                html = nil
                card = kept
                valuesFailed = false
                if reloading { reloads += 1 }
                if kept.isLive { await refreshValues(maxAge: maxAge ?? (reloading ? 0 : PagesClient.cardFreshFor)) }
                return
            }
            let page = try await client.html(id, version: wanted)
            guard load == loads else { return }
            // Past what a card draws, the viewer doesn't draw it either: it's framed again on
            // the main thread each time the sheet's body runs (Yelan audit 4904).
            guard Self.draws(page) else {
                html = nil
                failure = AppLocalization.string("This page is too large to show here.", table: .chat)
                return
            }
            // A new storage for what's drawn now: it reads the host's data
            // again, which another device may have changed.
            meta = read
            title = read.summary.title
            storages.reset()
            html = page
            if reloading { reloads += 1 }
        } catch PagesClient.Failure.gone {
            guard load == loads else { return }
            html = nil
            card = nil
            isGone = true
            failure = AppLocalization.string("Page no longer on the host", table: .chat)
        } catch is CancellationError {
        } catch {
            guard load == loads, !Task.isCancelled else { return }
            failure = PagesListModel.describe(error)
        }
    }

    /// Asks the current card's live values again, unless they're younger than
    /// `maxAge` seconds. An older version stays as it was.
    func refreshValues(maxAge: TimeInterval) async {
        let load = loads
        guard card?.isLive == true, version == nil, refreshing != load else { return }
        refreshing = load
        defer { if refreshing == load { refreshing = nil } }
        do {
            let kept = try await client.refresh(id, maxAge: maxAge)
            guard load == loads else { return }
            card = kept
            valuesFailed = false
        } catch is CancellationError {
        } catch {
            guard load == loads, !Task.isCancelled else { return }
            valuesFailed = true
        }
    }
}

extension AppState {
    /// A listed page's viewer, which reads a kept card's pictures on the host that keeps the page.
    func pageViewer(_ row: PageRow) -> some View {
        PageViewerSheet(summary: row.page, client: pagesClient(for: row.source))
            .environment(\.gatewayMediaFiles, gatewayMediaResolver(forDashboard: row.source.dashboardID, profile: row.source.profile))
    }
}

/// A Live Page full screen: interactive, with its storage, a menu of its
/// versions (an older one opens read-only), Share (the HTML file) and
/// Reload. From the list or from a reply's card.
struct PageViewerSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var slideControlFontSize: CGFloat = 16

    @StateObject private var model: PageViewerModel
    @State private var shareFailed = false
    @State private var presentation: PresentationDeck?
    /// Reads the files the page opens, from the store that keeps it.
    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    @StateObject private var pageFiles = PageFiles()
    /// From a reply's card: the app whose Live Pages the viewer's All Live
    /// Pages lists, pushed in this sheet. Nil from the list itself.
    private var listsAll: AppState?

    init(summary: PageSummary, client: PagesClient) {
        _model = StateObject(wrappedValue: PageViewerModel(id: summary.id, client: client, title: summary.title))
    }

    /// From a reply's card: the page it drew, at the version it named.
    init(page: HostedPage, title: String, html: String, listsAll: AppState? = nil) {
        self.listsAll = listsAll
        _model = StateObject(wrappedValue: PageViewerModel(
            id: page.id, client: page.client, title: title, version: page.version, html: html))
    }

    /// From a reply's card page: the same page, with a card of its own.
    init(kept: PageViewerModel, listsAll: AppState? = nil) {
        self.listsAll = listsAll
        _model = StateObject(wrappedValue: PageViewerModel(
            id: kept.id, client: kept.client, title: kept.title, version: kept.named ? kept.version : nil))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if let html = model.html {
                    HTMLPreviewWebView(
                        html: HTMLPreviewPage.framed(html, theme: HTMLPreviewTheme(light: colorScheme == .light),
                                                     presentation: .fullScreen, storage: true),
                        interactive: true,
                        // WebKit kept ending the page: close rather than stay blank.
                        onFailed: { dismiss() },
                        storage: model.storage,
                        openFile: { path in await pageFiles.open(path, client: model.client, files: gatewayMediaFiles) }
                    )
                    .id("\(model.version ?? 0)|\(model.reloads)|\(model.isOlder)")
                    .ignoresSafeArea(edges: .bottom)
                } else if model.card != nil {
                    ScrollView {
                        KeptCardView(model: model)
                            .padding(16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                } else if let failure = model.failure {
                    ContentUnavailableView {
                        Label(AppLocalization.string("Live Page", table: .chat), systemImage: "macwindow")
                    } description: {
                        Text(verbatim: failure)
                    } actions: {
                        Button("Try Again") { Task { await model.load() } }
                    }
                } else {
                    ProgressView()
                }
            }
            // Another version, or a reload: a file the page before asked for
            // doesn't open over it. Out here, where the page's own id can't
            // start it afresh.
            .onChange(of: "\(model.version ?? 0)|\(model.reloads)") { pageFiles.leave() }
            // A wide page can fill the phone turned sideways (issue 5184). On
            // the page, not the stack: All Live Pages pushed over it is a
            // list, which stays in portrait.
            .turnsWithPhone()
            .navigationTitle(Text(verbatim: model.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let listsAll, listsAll.offersPages {
                        NavigationLink {
                            PagesBrowser(appState: listsAll)
                        } label: {
                            Label(AppLocalization.string("All Live Pages", table: .chat), systemImage: "square.stack")
                        }
                    }
                    if let html = model.html, LivePresentation.recognizes(html) {
                        Button { preparePresentation(html) } label: {
                            Label("Present slides", systemImage: "play.rectangle")
                        }
                        .accessibilityIdentifier("livePages.presentSlides")
                    }
                    versionMenu
                    Button {
                        share()
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.html == nil)
                    Button {
                        Task { await model.load(reloading: true) }
                    } label: {
                        Label(AppLocalization.string("Reload", table: .chat), systemImage: "arrow.clockwise")
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let failure = model.reloadFailure {
                    VStack(spacing: 4) {
                        Text(AppLocalization.string("Couldn't reload this page. Showing the previous copy.", table: .chat))
                            .scaledFont(.subheadline.weight(.semibold))
                        Text(verbatim: failure).scaledFont(.caption)
                        Button("Try Again") { Task { await model.load(reloading: true) } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(.bar)
                }
                if model.isOlder, let version = model.version {
                    Text(AppLocalization.string("Version \(String(version)), read-only", table: .chat))
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(.bar)
                }
            }
        }
        .fullScreenCover(item: $presentation) { deck in
            PresentedLivePage(deck: deck)
        }
        .showsPageFiles(pageFiles)
        .task { await model.load(reloading: model.isDrawn) }
        .alert(Text("Couldn't open the share sheet. Try again."), isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var versionMenu: some View {
        Menu {
            Picker(selection: Binding(
                // Nothing is checked while a reply's version shows, so picking
                // that same version counts as a pick and ends the read-only view.
                get: { model.named ? 0 : model.version ?? model.meta?.summary.current ?? 0 },
                set: { picked in
                    model.show(picked)
                    Task { await model.load() }
                }
            )) {
                ForEach(model.meta?.versions ?? []) { entry in
                    Text(Self.versionTitle(entry, current: model.meta?.summary.current)).tag(entry.number)
                }
            } label: {
                Text("Version")
            }
        } label: {
            Label("Version", systemImage: "clock.arrow.circlepath")
        }
        // One version is nothing to pick from, unless a reply named it: picking it ends the read-only view.
        .disabled((model.meta?.versions.count ?? 0) < (model.named ? 1 : 2))
    }

    static func versionTitle(_ version: PageVersion, current: Int?) -> String {
        var parts = [AppLocalization.string("Version \(String(version.number))", table: .chat)]
        if version.number == current { parts.append(AppLocalization.string("Current")) }
        if let date = version.createdAt {
            parts.append(date.formatted(.dateTime.month(.abbreviated).day().hour().minute()
                .locale(AppLocalization.formattingLocale)))
        }
        return parts.joined(separator: " · ")
    }

    private func preparePresentation(_ html: String) {
        let framedHTML = HTMLPreviewPage.framed(
            html, theme: HTMLPreviewTheme(light: colorScheme == .light),
            presentation: .fullScreen,
            headAddition: LivePresentation.prelude(
                previous: AppLocalization.string("Previous slide", table: .chat),
                next: AppLocalization.string("Next slide", table: .chat),
                countLabel: AppLocalization.string("Slide", table: .chat),
                navigationLabel: AppLocalization.string("Slide navigation", table: .chat),
                controlFontSize: Double(slideControlFontSize)
            )
        )
        presentation = PresentationDeck(title: model.title, framedHTML: framedHTML)
    }

    /// The page's HTML as a file, for the share sheet.
    private func share() {
        guard let html = model.html else { return }
        let name = model.title.replacingOccurrences(of: "/", with: "-") + ".html"
        guard let staged = MediaPreviewPresenter.stage(text: html, filename: name),
              MediaPreviewPresenter.shared.presentShare(stagedFile: staged.file, in: staged.directory) else {
            shareFailed = true
            return
        }
    }
}

/// Keep the selected version and its framed theme fixed for the whole
/// presentation. Environment changes must not reload the web view mid-deck.
private struct PresentationDeck: Identifiable {
    let id = UUID()
    let title: String
    let framedHTML: String
}

/// Presentation can use the existing isolated HTML renderer, but does
/// not expose the Live Page's host storage bridge or persist slide state.
private struct PresentedLivePage: View {
    @Environment(\.dismiss) private var dismiss
    let deck: PresentationDeck

    var body: some View {
        NavigationStack {
            HTMLPreviewWebView(
                html: deck.framedHTML,
                interactive: true,
                onFailed: { dismiss() }
            )
            // Under the home indicator, so the controls bar's
            // env(safe-area-inset-bottom) padding lifts its buttons clear.
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(Text(verbatim: deck.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        // Slides are wide (issue 5184).
        .turnsWithPhone()
    }
}

/// Every Live Page, pushed inside a card's full-screen viewer (All Live
/// Pages): the same list the tab shows, in the sheet's own stack.
struct PagesBrowser: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @StateObject private var model = PagesListModel()
    @State private var query = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                V2LiveUpdates(appState: appState) {
                    PagesListContent(appState: appState, model: model, query: query)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await model.reloadAvailablePages(in: appState) }
        .navigationTitle(Text(AppLocalization.string("Live Pages")))
        .navigationBarTitleDisplayMode(.inline)
        .pageSearchable(text: $query, prompt: Text(AppLocalization.string("Search Live Pages", table: .chat)))
    }
}

/// A bot's Live Pages in its overview: a row over its artifacts once its
/// profile keeps a page, opening the list of them in the sheet's stack.
struct BotPagesRow: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    let source: PageSource
    let botName: String
    /// Passed as a value by the overview, which follows AppState: the row
    /// doesn't, so it reads again only when this flips.
    let bridge: ObjectIdentifier?
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = PagesListModel()
    /// Once shown the row stays, so deleting the last page in its list
    /// doesn't pop that list from under the user.
    @State private var shown = false

    var body: some View {
        Group {
            if shown || !model.rows.isEmpty {
                NavigationLink {
                    BotPagesBrowser(appState: appState, source: source, botName: botName, model: model)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: V2Tab.pages.symbol)
                            .scaledFont(.body)
                            .foregroundStyle(Color.conduitAccent)
                            .accessibilityHidden(true)
                        Text(AppLocalization.string("Live Pages"))
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(verbatim: model.rows.count.formatted(.number.locale(AppLocalization.formattingLocale)))
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.forward")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("botOverview.pages")
            }
        }
        // Again once the connection is back: a read that failed shows no row.
        .task(id: Reading(source: source, bridge: bridge, active: scenePhase == .active)) {
            guard scenePhase == .active, bridge != nil else { return }
            await model.reload([source], client: appState.pagesClient(for:))
        }
        .onChange(of: model.rows.isEmpty) { _, empty in
            if !empty { shown = true }
        }
    }

    private struct Reading: Equatable {
        let source: PageSource
        let bridge: ObjectIdentifier?
        let active: Bool
    }
}

/// The bot's pages, pushed from its overview's row: the list the tab
/// shows, for its profile alone.
private struct BotPagesBrowser: View {
    let appState: AppState
    let source: PageSource
    let botName: String
    @ObservedObject var model: PagesListModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                V2LiveUpdates(appState: appState) {
                    PagesListContent(appState: appState, model: model, query: "", sources: [source])
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .refreshable { await model.reload([source], client: appState.pagesClient(for:)) }
        .background { SettingsBackdrop().ignoresSafeArea() }
        .navigationTitle(Text(verbatim: botName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}

/// A Live Page the Chats search found by its title, under the chats.
struct PageMatchRow: View {
    let row: PageRow

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: V2Tab.pages.symbol)
                .scaledFont(.body)
                .foregroundStyle(Color.conduitAccent)
                .frame(width: 32, height: 32)
                .background(Color.conduitAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.page.title)
                    .scaledFont(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(verbatim: PagesListContent.detail(row))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// What a row says about the store that keeps its page.
enum V2PagesListDetail {
    /// Another profile's, a bot's or another dashboard's name; nil for the profile in use's.
    static func label(_ row: PageRow) -> String? {
        guard let label = row.source.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
        return label
    }
}