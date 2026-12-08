//
//  V2PagesViews.swift
//  Conduit
//
//  Live Pages (PagesClient): the pages Hermes publishes and keeps updating
//  on the host, like Claude's artifacts. Listed for the profile in use under
//  Artifacts' Live Pages chip or as a tab of their own (Settings >
//  Appearance > Tabs), searched by title and description, deleted with a
//  long-press. A page opens full screen, interactive, with its versions,
//  Share and Reload, and keeps its data on the host (PageStorageBridge).
//

import SwiftUI

/// Live Pages as a tab, mounted the way Artifacts is: its page follows the
/// gate's held updates.
struct V2PagesPageGate: View, Equatable {
    @IdentityEquatable var appState: AppState

    var body: some View {
        V2HeldPage(appState: appState, root: true) { V2PagesPage() }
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
                    PagesListContent(model: model, query: query)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.reload(appState.pagesClient) }
        }
        .navigationTitle(Text(AppLocalization.string("Live Pages")))
        .navigationBarTitleDisplayMode(.large)
        .pageSearchable(text: $query, prompt: Text(AppLocalization.string("Search Live Pages", table: .chat)))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
    }
}

/// The rows, or what stands in for them: the update notice, the loader, a
/// failure with Try Again, the empty list. Read once it shows and whenever
/// the profile or dashboard changes.
struct PagesListContent: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @ObservedObject var model: PagesListModel
    let query: String

    @State private var open: PageSummary?
    @State private var deleting: PageSummary?
    @State private var deleteFailed = false

    /// What the list is read for: a profile or dashboard switch, or the
    /// plugin saying it keeps pages, reads it again.
    private struct Reading: Equatable {
        let dashboard: UUID?
        let profile: String
        let served: Bool
    }

    private var reading: Reading {
        Reading(dashboard: appState.activeDashboardID, profile: appState.activeProfile, served: appState.supportsPages)
    }

    var body: some View {
        content
            .task(id: reading) {
                guard reading.served else { return }
                if model.profile != reading.profile || model.phase == .idle { model.reset() }
                await model.reload(appState.pagesClient)
            }
            .onChange(of: appState.activeDashboardID) { _, _ in model.reset() }
            .sheet(item: $open) { page in
                PageViewerSheet(summary: page, client: appState.pagesClient)
            }
            .confirmationDialog(
                Text(AppLocalization.string("Delete this page?", table: .chat)),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible,
                presenting: deleting
            ) { page in
                Button(AppLocalization.string("Delete"), role: .destructive) {
                    Task {
                        if await !model.delete(page, with: appState.pagesClient) { deleteFailed = true }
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
        if !appState.notifierPlugin.mayServe(PagesClient.capability) {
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
                Button("Try Again") { Task { await model.reload(appState.pagesClient) } }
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
                detail: Text(AppLocalization.string("Ask Hermes for a tracker, a checklist or a calculator and it can publish one here. A page keeps what you enter in it.", table: .chat)),
                symbol: "macwindow.badge.plus"
            )
        } else {
            LazyVStack(spacing: 8) {
                ForEach(shown) { page in
                    row(page)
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

    private func row(_ page: PageSummary) -> some View {
        Button {
            open = page
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "macwindow")
                    .scaledFont(.title3)
                    .foregroundStyle(Color.conduitAccent)
                    .frame(width: 40, height: 40)
                    .background(Color.conduitAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: page.title)
                        .scaledFont(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !page.description.isEmpty {
                        Text(verbatim: page.description)
                            .scaledFont(.subheadline)
                            .foregroundStyle(Color.primary.opacity(0.8))
                            .lineLimit(2)
                    }
                    Text(verbatim: Self.detail(page))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 60)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08))
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .contextMenu {
            Button {
                open = page
            } label: {
                Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button(role: .destructive) {
                deleting = page
            } label: {
                Label(AppLocalization.string("Delete"), systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text(AppLocalization.string("Delete"))) { deleting = page }
    }

    /// When it changed last, and how many versions it has.
    static func detail(_ page: PageSummary) -> String {
        var parts: [String] = []
        if let updated = page.updatedAt {
            parts.append(updated.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))
        }
        parts.append(AppLocalization.string("\(page.versionCount) versions", table: .chat))
        return parts.joined(separator: " · ")
    }
}

/// A Live Page full screen: interactive, with its storage, a menu of its
/// versions (an older one opens read-only), Share (the HTML file) and
/// Reload. From the list or from a reply's card.
struct PageViewerSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let id: String
    let client: PagesClient
    @State private var title: String
    @State private var meta: PageMeta?
    /// The version showing; nil is the current one.
    @State private var version: Int?
    @State private var html: String?
    @State private var failure: String?
    /// Counts reloads, so Reload draws the page afresh even when its HTML
    /// is the same.
    @State private var reloads = 0
    @State private var storages = PageStorageCache()
    @State private var shareFailed = false

    init(summary: PageSummary, client: PagesClient) {
        id = summary.id
        self.client = client
        _title = State(initialValue: summary.title)
    }

    /// From a reply's card: the page it drew, at the version it named.
    init(page: HostedPage, title: String, html: String) {
        id = page.id
        client = page.client
        _title = State(initialValue: title)
        _version = State(initialValue: page.version)
        _html = State(initialValue: html)
    }

    /// An older version than the current one only reads its data.
    private var isOlder: Bool {
        guard let version, let current = meta?.summary.current else { return version != nil }
        return version < current
    }

    var body: some View {
        NavigationStack {
            Group {
                if let html {
                    HTMLPreviewWebView(
                        html: HTMLPreviewPage.framed(html, theme: HTMLPreviewTheme(light: colorScheme == .light),
                                                     presentation: .fullScreen, storage: true),
                        interactive: true,
                        // WebKit kept ending the page: close rather than stay blank.
                        onFailed: { dismiss() },
                        storage: storages.storage(for: id, client: client, readOnly: isOlder, dashboard: nil)
                    )
                    .id("\(version ?? 0)|\(reloads)|\(isOlder)")
                    .ignoresSafeArea(edges: .bottom)
                } else if let failure {
                    ContentUnavailableView {
                        Label(AppLocalization.string("Live Page", table: .chat), systemImage: "macwindow")
                    } description: {
                        Text(verbatim: failure)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    versionMenu
                    Button {
                        share()
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .disabled(html == nil)
                    Button {
                        Task { await load(reloading: true) }
                    } label: {
                        Label(AppLocalization.string("Reload", table: .chat), systemImage: "arrow.clockwise")
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if isOlder, let version {
                    Text(AppLocalization.string("Version \(String(version)), read-only", table: .chat))
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(.bar)
                }
            }
        }
        .task { await load(reloading: html != nil) }
        .alert(Text("Couldn't open the share sheet. Try again."), isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var versionMenu: some View {
        Menu {
            Picker(selection: Binding(
                get: { version ?? meta?.summary.current ?? 0 },
                set: { picked in
                    version = picked == meta?.summary.current ? nil : picked
                    Task { await load() }
                }
            )) {
                ForEach(meta?.versions ?? []) { entry in
                    Text(Self.versionTitle(entry, current: meta?.summary.current)).tag(entry.number)
                }
            } label: {
                Text("Version")
            }
        } label: {
            Label("Version", systemImage: "clock.arrow.circlepath")
        }
        .disabled((meta?.versions.count ?? 0) < 2)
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

    /// The page's versions and the HTML of the one showing. `reloading`
    /// reads both again over a page already drawn.
    private func load(reloading: Bool = false) async {
        failure = nil
        if !reloading { html = nil }
        do {
            let read = try await client.meta(id)
            meta = read
            title = read.summary.title
            let page = try await client.html(id, version: version)
            html = page
            if reloading { reloads += 1 }
        } catch PagesClient.Failure.gone {
            html = nil
            failure = AppLocalization.string("Page no longer on the host", table: .chat)
        } catch is CancellationError {
        } catch {
            guard html == nil else { return }
            failure = PagesListModel.describe(error)
        }
    }

    /// The page's HTML as a file, for the share sheet.
    private func share() {
        guard let html else { return }
        let name = title.replacingOccurrences(of: "/", with: "-") + ".html"
        guard let staged = MediaPreviewPresenter.stage(text: html, filename: name),
              MediaPreviewPresenter.shared.presentShare(stagedFile: staged.file, in: staged.directory) else {
            shareFailed = true
            return
        }
    }
}
