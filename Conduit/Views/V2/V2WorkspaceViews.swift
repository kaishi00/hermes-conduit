//
//  V2WorkspaceViews.swift
//  Conduit
//
//  The Folder tab in Artifacts (#1389): the open chat's working folder, or a
//  project's, as a tree. Files open in the viewers chats use (Quick Look
//  for pictures, PDFs and documents) or as text, Markdown drawn, and a text
//  file can be edited. With the plugin's workspace routes (0.109+) it also
//  searches names and lines inside files, lists recent files, and makes,
//  renames, moves, duplicates, deletes and uploads files. A file path
//  tapped in a reply opens here. On a wide window the tab sits in a panel
//  beside the chat; on a phone, in the chat's Artifacts sheet.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Which half of Artifacts shows.
enum ArtifactsTab: String, CaseIterable, Identifiable {
    case made
    case folder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .made: return AppLocalization.string("Artifacts")
        case .folder: return AppLocalization.string("Folder")
        }
    }
}

struct ArtifactsTabPicker: View {
    @Binding var tab: ArtifactsTab

    var body: some View {
        Picker(AppLocalization.string("Show", table: .chat), selection: Binding(get: { tab }, set: {
            Haptics.selection()
            tab = $0
        })) {
            ForEach(ArtifactsTab.allCases) { option in
                Text(verbatim: option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
    }
}

/// A file's modified date in the Folder tab and its file sheet: the time
/// today, else the day (and the year when it isn't this one).
func workspaceDateText(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
    let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
    return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
}

/// The Folder tab.
struct WorkspaceFolderView: View {
    /// AppState through held updates: the Artifacts tab's, or AppState's
    /// own passed straight on (`V2LiveUpdates`) in a chat's sheet or panel.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var explorer = WorkspaceExplorer()
    /// Whether the open chat's folder is offered (a chat is open).
    let includesChat: Bool
    /// Whether this tab shows the files replies' paths name. Only the open
    /// chat's tab does, so a page elsewhere doesn't take them.
    var handlesReveals = false
    /// Another combined dashboard's chat open in place: its own dashboard's
    /// folders, read through that dashboard's kept connection.
    var far: FarChatOwner? = nil

    @State private var rootPath: String?
    @State private var query = ""
    @State private var showsRecent = false
    @State private var viewing: WorkspaceEntry?
    @State private var linkedDocument: MarkdownDocument?
    @State private var opening: String?
    @State private var page: OpenPage?
    @State private var prompt: NamePrompt?
    @State private var promptText = ""
    @State private var moving: WorkspaceEntry?
    @State private var deleting: WorkspaceEntry?
    @State private var uploadFolder: String?
    @State private var showsImporter = false
    @State private var showsFolderPicker = false
    @State private var failure: String?
    /// The latest open; one that lands after another, or after the folder,
    /// profile or server changed, is dropped.
    @State private var openToken: UUID?
    /// What the open in flight began on. Held while hidden inside Artifacts
    /// (audit 1722), the tab doesn't rerun its `task(id: key)`, which drops
    /// an open, when the dashboard, profile or folder changes behind it;
    /// a file read for the one before isn't shown.
    @State private var openKey: Key?
    /// The tool count and plugin routes this tab last refreshed for.
    @State private var seenChanges: Changes?

    private struct OpenPage: Identifiable {
        let id = UUID()
        let name: String
        let html: String
    }

    /// A name to ask for: a new folder or file in `folder`, or a new name
    /// for `entry`.
    private struct NamePrompt: Identifiable {
        enum Kind { case folder, file, rename }
        let id = UUID()
        let kind: Kind
        let folder: String
        var entry: WorkspaceEntry?
    }

    private var roots: [WorkspaceRoot] { appState.workspaceRoots(includingChat: includesChat, far: far) }

    private var root: WorkspaceRoot? {
        roots.first { $0.path == rootPath } ?? roots.first
    }

    private struct SearchKey: Equatable {
        let query: String
        let canSearch: Bool
    }

    private struct Key: Equatable {
        let dashboard: UUID?
        let profile: String
        let root: String?
    }

    /// What reads the open folders again: Hermes finishing a tool that may
    /// have changed files, and the plugin saying whether it serves the
    /// workspace routes, so a folder read before it said so (through
    /// Hermes' own listing, without sizes, dates or recent files) reads
    /// through them once it does, and a kept listing, which waits for its
    /// word, gives way to Hermes' own once it says it doesn't.
    private struct Changes: Equatable {
        let tools: Int
        let routes: Bool
        let mayServe: Bool
    }

    private var changes: Changes {
        Changes(
            tools: appState.workspaceChanges,
            routes: appState.supportsWorkspaceFiles(far: far),
            mayServe: appState.workspacePlugin(far).mayServe(WorkspaceFilesClient.capability)
        )
    }

    private var key: Key {
        Key(dashboard: appState.workspaceFarDashboardID(far) ?? appState.activeDashboardID,
            profile: appState.workspaceProfile(far: far), root: root?.path)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.bottom, 8)
                if root != nil, explorer.canChange {
                    searchField
                        .padding(.bottom, 6)
                }
                content
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await explorer.refresh() }
        .task { explorer.attach(appState, far: far) }
        .task(id: key) {
            explorer.attach(appState, far: far)
            openToken = nil
            opening = nil
            // Another dashboard, profile or folder: the old one's file goes.
            viewing = nil
            linkedDocument = nil
            page = nil
            guard let root = key.root else {
                explorer.close()
                return
            }
            await explorer.open(root: root, profile: key.profile)
        }
        // Gone from screen: a file still downloading never opens over
        // whatever the user moved on to.
        .onDisappear {
            openToken = nil
            opening = nil
        }
        // Again when search comes back, the plugin turned on for the
        // profile, with the words still in the field.
        .task(id: SearchKey(query: query, canSearch: explorer.canChange)) {
            // Typing settles before the host is asked.
            if !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            await explorer.runSearch(query)
        }
        // Tied to the view: a refresh ends with it.
        .task(id: changes) {
            // Marked seen only once its refresh ran: a refresh cut short by
            // the next change leaves that change to the next task.
            let target = changes
            guard let seen = seenChanges else {
                seenChanges = target
                return
            }
            guard seen != target else { return }
            // The next change cancels this task, and its own waits again.
            guard await explorer.refreshOnceChangesSettle() else { return }
            seenChanges = target
        }
        .task(id: handlesReveals ? appState.workspaceReveal?.id : nil) {
            guard handlesReveals, let reveal = appState.workspaceReveal else { return }
            appState.workspaceReveal = nil
            await show(reveal)
        }
        .sheet(item: $viewing, onDismiss: { explorer.closeFile() }) { entry in
            WorkspaceFileSheet(explorer: explorer, entry: entry)
                .environmentObject(appState)
        }
        .sheet(item: $linkedDocument) { document in
            MarkdownDocumentSheet(document: document)
        }
        .sheet(item: $page) { page in
            HTMLPreviewSheet(name: page.name, html: page.html)
        }
        .sheet(item: $moving) { entry in
            WorkspaceMoveSheet(explorer: explorer, entry: entry)
                .environmentObject(appState)
        }
        .alert(promptTitle, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField(AppLocalization.string("Name"), text: $promptText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(prompt?.kind == .rename ? AppLocalization.string("Rename") : AppLocalization.string("Create")) {
                if let prompt { submit(prompt, name: promptText) }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { prompt = nil }
        }
        .confirmationDialog(
            deleting.map { AppLocalization.string("Delete \($0.name)?") } ?? "",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Delete"), role: .destructive) {
                guard let entry = deleting else { return }
                deleting = nil
                Task { await perform { client, root in try await client.delete(root: root, path: entry.path) } }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { deleting = nil }
        } message: {
            Text(deleting?.isDirectory == true
                 ? AppLocalization.string("The folder and everything in it are deleted from your Hermes host. This can't be undone.", table: .chat)
                 : AppLocalization.string("The file is deleted from your Hermes host. This can't be undone.", table: .chat))
        }
        .alert(AppLocalization.string("Couldn't do that", table: .chat), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button(AppLocalization.string("OK"), role: .cancel) { failure = nil }
        } message: {
            Text(verbatim: failure ?? "")
        }
        .sheet(isPresented: $showsFolderPicker) {
            ProjectFolderPickerSheet(rootPath: root?.path ?? appState.projectFolderPickerRoot(far: far),
                                     profile: appState.workspaceProfile(far: far), far: far) { folder in
                appState.rememberOpenedWorkspaceFolder(folder, profile: appState.workspaceProfile(far: far), far: far)
                rootPath = folder
            }
            .foldAwareDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environmentObject(appState)
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, let folder = uploadFolder else { return }
            Task {
                if let message = await explorer.upload(urls, into: folder) { failure = message }
            }
        }
    }

    private var promptTitle: String {
        switch prompt?.kind {
        case .folder: return AppLocalization.string("New Folder", table: .chat)
        case .file: return AppLocalization.string("New File", table: .chat)
        case .rename: return AppLocalization.string("Rename")
        case nil: return ""
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(roots) { option in
                    Button {
                        Haptics.selection()
                        rootPath = option.path
                    } label: {
                        Label {
                            Text(verbatim: option.title)
                        } icon: {
                            Image(systemName: option.kind == .chat ? "bubble.left.and.text.bubble.right" : "folder")
                        }
                    }
                }
                // Any folder on the Hermes host, as far as the host lets
                // the Folder go (issue 1438).
                Section {
                    Button {
                        showsFolderPicker = true
                    } label: {
                        Label(AppLocalization.string("Open Folder…", table: .chat), systemImage: "folder.badge.plus")
                    }
                    // The chat works here from now on (Hermes Desktop's
                    // folder chip), for a folder that isn't already its own.
                    if includesChat, let root, root.kind != .chat, appState.canMoveChatOnScreenFolder {
                        Button {
                            let picked = rootPath
                            Task {
                                switch await appState.moveChatOnScreenFolder(to: root.path) {
                                case .moved:
                                    Haptics.selection()
                                    // Only if the reader hasn't picked another folder meanwhile.
                                    if rootPath == picked { rootPath = nil }
                                case .failed(let message):
                                    failure = message
                                case .superseded:
                                    break
                                }
                            }
                        } label: {
                            Label(AppLocalization.string("Work Here in This Chat", table: .chat), systemImage: "arrow.right.doc.on.clipboard")
                        }
                    }
                    if let root, root.kind == .opened {
                        Button {
                            appState.forgetOpenedWorkspaceFolder(root.path, profile: appState.workspaceProfile(far: far), far: far)
                            rootPath = nil
                        } label: {
                            Label(AppLocalization.string("Remove from List", table: .chat), systemImage: "minus.circle")
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.conduitAccent)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: root?.title ?? AppLocalization.string("No folder", table: .chat))
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let path = root?.path {
                            Text(verbatim: path)
                                .scaledFont(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    if !roots.isEmpty {
                        Image(systemName: "chevron.up.chevron.down")
                            .scaledFont(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(AppLocalization.string("Folder: \(root?.title ?? AppLocalization.string("No folder", table: .chat))", table: .chat))
            .modifier(WorkspaceMoveDropTarget(folder: root?.path ?? "", isEnabled: root != nil && explorer.canChange) { dragged in
                if let root { moveDropped(dragged, into: root.path) }
            })
            if let root, explorer.canChange {
                Menu {
                    actions(in: root.path)
                } label: {
                    // Bots Home's glass +.
                    V2AddGlyph()
                }
                .accessibilityLabel(AppLocalization.string("Add to Folder", table: .chat))
            }
        }
        .padding(.top, 8)
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
    }

    @ViewBuilder
    private func actions(in folder: String) -> some View {
        Button {
            ask(.folder, in: folder)
        } label: {
            Label(AppLocalization.string("New Folder", table: .chat), systemImage: "folder.badge.plus")
        }
        Button {
            ask(.file, in: folder)
        } label: {
            Label(AppLocalization.string("New File", table: .chat), systemImage: "doc.badge.plus")
        }
        Button {
            uploadFolder = folder
            showsImporter = true
        } label: {
            Label(AppLocalization.string("Upload Files", table: .chat), systemImage: "square.and.arrow.up")
        }
        // Copy, then Paste here (issue 1438): a folder never into itself.
        if explorer.canCopy, let copied = explorer.copied,
           !(copied.isDirectory && Self.path(folder, isIn: copied.path)) {
            Button {
                Task {
                    await perform { client, root in try await client.duplicate(root: root, path: copied.path, into: folder) }
                }
            } label: {
                Label(AppLocalization.string("Paste \(copied.name)", table: .chat), systemImage: "doc.on.clipboard")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(AppLocalization.string("Search names and inside files", table: .chat), text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if explorer.searching {
                ProgressView()
                    .controlSize(.small)
            } else if !query.isEmpty {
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

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if root == nil {
            unavailable(
                title: Text("No Folder Yet"),
                detail: Text(includesChat
                    ? AppLocalization.string("Hermes hasn't said which folder this chat works in yet. Projects' folders show here too.", table: .chat)
                    : AppLocalization.string("Your projects' folders show here.", table: .chat)),
                symbol: "folder.badge.questionmark"
            )
        } else if let error = explorer.error, explorer.entries.isEmpty {
            unavailable(title: Text("This folder couldn't load"), detail: Text(verbatim: error),
                        symbol: "exclamationmark.triangle", retry: true)
        } else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, explorer.canChange {
            searchResults
        } else {
            // The profile has the plugin off (issue 1438): how to turn it on.
            if let remedy = explorer.pluginOff {
                Label {
                    Text(verbatim: remedy)
                } icon: {
                    Image(systemName: "puzzlepiece.extension")
                }
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
            // Not while the plugin hasn't said (offline, just connected).
            } else if !explorer.canChange, !appState.workspacePlugin(far).mayServe(WorkspaceFilesClient.capability) {
                Label {
                    Text(PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to search this folder and make, move or delete files here. Settings › Conduit plugin can update it.", table: .chat)))
                } icon: {
                    Image(systemName: "arrow.down.circle")
                }
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
            }
            // Kept ones show until the plugin says it doesn't serve them.
            if !explorer.recent.isEmpty, explorer.pluginOff == nil,
               appState.workspacePlugin(far).mayServe(WorkspaceFilesClient.capability) {
                recentSection
            }
            let rows = explorer.rows()
            // A folder kept empty says so at once.
            if rows.isEmpty, let root, explorer.loading.contains(root.path), explorer.entries[root.path] == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else if rows.isEmpty {
                unavailable(title: Text("Empty Folder"), detail: Text("Nothing in this folder yet."), symbol: "folder")
            } else {
                sectionTitle(Text("Files"))
                VStack(spacing: 2) {
                    ForEach(rows, id: \.entry.id) { row in
                        treeRow(row.entry, depth: row.depth)
                    }
                }
                if !explorer.truncated.isEmpty {
                    Text("Some folders here hold more than Conduit lists. Search finds the rest.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                }
            }
        }
    }

    private func sectionTitle(_ title: Text) -> some View {
        title
            .scaledFont(.footnote.weight(.bold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                Haptics.selection()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { showsRecent.toggle() }
            } label: {
                HStack {
                    sectionTitle(Text("Recently Changed"))
                    Spacer()
                    Image(systemName: showsRecent ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsRecent ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
            if showsRecent {
                ForEach(explorer.recent.prefix(12)) { entry in
                    fileRow(entry, depth: 0, detail: relativeLocation(entry))
                }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        // An answer for an older query waits off screen for the new one.
        if let result = explorer.search,
           result.query == query.trimmingCharacters(in: .whitespacesAndNewlines) {
            if result.names.isEmpty, result.matches.isEmpty, let error = explorer.searchError {
                unavailable(title: Text("Couldn't search this folder"), detail: Text(verbatim: error),
                            symbol: "exclamationmark.triangle")
            } else if result.names.isEmpty, result.matches.isEmpty {
                unavailable(title: Text("No Results"),
                            detail: result.partialNote.map { Text(verbatim: $0) } ?? Text("Nothing in this folder matches."),
                            symbol: "magnifyingglass")
            } else {
                if !result.names.isEmpty {
                    sectionTitle(Text("Names"))
                    VStack(spacing: 2) {
                        ForEach(result.names) { entry in
                            fileRow(entry, depth: 0, detail: relativeLocation(entry))
                        }
                    }
                }
                if !result.matches.isEmpty {
                    sectionTitle(Text("Inside Files"))
                    VStack(spacing: 8) {
                        ForEach(result.matches) { match in
                            matchRow(match)
                        }
                    }
                }
                if let note = result.partialNote {
                    Text(verbatim: note)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 160)
        }
    }

    private func unavailable(title: Text, detail: Text, symbol: String, retry: Bool = false) -> some View {
        ContentUnavailableView {
            Label { title } icon: { Image(systemName: symbol) }
        } description: {
            detail
        } actions: {
            if retry {
                Button(AppLocalization.string("Try Again")) { Task { await explorer.refresh() } }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    // MARK: - Rows

    private func treeRow(_ entry: WorkspaceEntry, depth: Int) -> some View {
        Group {
            if entry.isDirectory {
                Button {
                    Haptics.selection()
                    Task {
                        if let message = await explorer.toggle(entry) { failure = message }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: explorer.expanded.contains(entry.path) ? "chevron.down" : "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                            .accessibilityHidden(true)
                        Image(systemName: "folder.fill")
                            .foregroundStyle(Color.conduitAccent)
                            .accessibilityHidden(true)
                        Text(verbatim: entry.name)
                            .scaledFont(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if explorer.loading.contains(entry.path) {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .padding(.leading, CGFloat(depth) * 16)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { menu(entry) }
                .accessibilityElement(children: .combine)
                .accessibilityValue(explorer.expanded.contains(entry.path)
                                    ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
                .modifier(WorkspaceMoveDropTarget(folder: entry.path, isEnabled: explorer.canChange) { dragged in
                    moveDropped(dragged, into: entry.path)
                })
            } else {
                fileRow(entry, depth: depth, detail: details(entry))
            }
        }
        // To a folder in the tree, the open folder's top, or the chat.
        .onDrag { WorkspaceDrag.provider(for: entry) }
    }

    /// An entry dropped on a folder in the tree moves there; one already
    /// there, or a folder dropped into itself, stays (issue 1438).
    private func moveDropped(_ path: String, into folder: String) {
        guard explorer.canChange, explorer.contains(path),
              WorkspaceExplorer.canMove(path, into: folder) else { return }
        let name = AppState.workspaceName(path)
        Haptics.selection()
        Task { await perform { client, root in try await client.move(root: root, path: path, to: folder, name: name) } }
    }

    private func fileRow(_ entry: WorkspaceEntry, depth: Int, detail: String) -> some View {
        Button {
            open(entry)
        } label: {
            HStack(spacing: 10) {
                if depth > 0 || entry.isDirectory {
                    Color.clear.frame(width: 12)
                }
                Image(systemName: entry.isDirectory ? "folder.fill" : WorkspaceFileKind(name: entry.name).symbol)
                    .foregroundStyle(entry.isDirectory ? Color.conduitAccent : Color.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: entry.name)
                        .scaledFont(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 4)
                if opening == entry.path {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.leading, CGFloat(depth) * 16)
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { menu(entry) }
        .accessibilityElement(children: .combine)
    }

    private func matchRow(_ match: WorkspaceSearchMatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: WorkspaceFileKind(name: match.name).symbol)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: match.name)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            Text(verbatim: relativeLocation(path: match.path))
                .scaledFont(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            ForEach(match.lines, id: \.self) { line in
                Button {
                    // As the tree lists it, so an edit's save checks its date.
                    Task {
                        let listed = await explorer.reveal(match.path)
                        open(listed, line: line.number)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "\(line.number)")
                            .scaledFont(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 28, alignment: .trailing)
                        Text(Self.highlighted(line))
                            .scaledFont(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Line \(String(line.number)): \(line.text)", table: .chat))
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// A match's line with the match itself in bold, tinted.
    static func highlighted(_ line: WorkspaceSearchMatch.Line) -> AttributedString {
        var text = AttributedString(line.text)
        let characters = text.characters
        guard line.matchLength > 0, line.matchStart < characters.count else { return text }
        let start = characters.index(characters.startIndex, offsetBy: line.matchStart)
        let end = characters.index(start, offsetBy: min(line.matchLength, characters.distance(from: start, to: characters.endIndex)))
        text[start..<end].foregroundColor = Color.conduitAccent
        text[start..<end].inlinePresentationIntent = .stronglyEmphasized
        return text
    }

    @ViewBuilder
    private func menu(_ entry: WorkspaceEntry) -> some View {
        if !entry.isDirectory {
            Button {
                open(entry)
            } label: {
                Label(AppLocalization.string("Open"), systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button {
                share(entry)
            } label: {
                Label(AppLocalization.string("Share or Save", table: .chat), systemImage: "square.and.arrow.up")
            }
        }
        Button {
            UIPasteboard.general.string = entry.path
        } label: {
            Label(AppLocalization.string("Copy Path"), systemImage: "doc.on.doc")
        }
        // From the open folder's top, as a project names it (issue 1438).
        if let relative = relativePath(entry.path) {
            Button {
                UIPasteboard.general.string = relative
            } label: {
                Label(AppLocalization.string("Copy Relative Path", table: .chat), systemImage: "arrow.turn.down.right")
            }
        }
        if explorer.canCopy {
            Button {
                explorer.copied = entry
            } label: {
                Label(AppLocalization.string("Copy"), systemImage: "doc.on.doc.fill")
            }
        }
        if explorer.canChange {
            if entry.isDirectory {
                Section {
                    actions(in: entry.path)
                }
            }
            Section {
                Button {
                    prompt = NamePrompt(kind: .rename, folder: entry.folder, entry: entry)
                    promptText = entry.name
                } label: {
                    Label(AppLocalization.string("Rename"), systemImage: "pencil")
                }
                Button {
                    moving = entry
                } label: {
                    Label(AppLocalization.string("Move"), systemImage: "folder")
                }
                Button {
                    Task { await perform { client, root in try await client.duplicate(root: root, path: entry.path) } }
                } label: {
                    Label(AppLocalization.string("Duplicate"), systemImage: "plus.square.on.square")
                }
            }
            Button(role: .destructive) {
                deleting = entry
            } label: {
                Label(AppLocalization.string("Delete"), systemImage: "trash")
            }
        }
    }

    private func details(_ entry: WorkspaceEntry) -> String {
        var parts: [String] = []
        if let size = entry.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if let modified = entry.modified { parts.append(workspaceDateText(modified)) }
        return parts.joined(separator: " · ")
    }

    /// Where a file sits in the open folder, for search and recent rows.
    private func relativeLocation(_ entry: WorkspaceEntry) -> String {
        let place = relativeLocation(path: entry.folder)
        let parts = [place, entry.modified.map(workspaceDateText) ?? ""].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    /// `path` from the open folder's top (`src/app.ts`); nil outside it,
    /// or for the folder itself.
    private func relativePath(_ path: String) -> String? {
        guard let root = root?.path else { return nil }
        let base = AppState.normalizedWorkspacePath(root)
        guard path != base, Self.path(path, isIn: base) else { return nil }
        let posix = base.hasPrefix("/") || base.hasPrefix("~")
        let rest = String(path.dropFirst(base.count).drop { $0 == "/" || (!posix && $0 == "\\") })
        return rest.isEmpty ? nil : rest
    }

    private func relativeLocation(path: String) -> String {
        guard let root = root?.path else { return path }
        let base = AppState.normalizedWorkspacePath(root)
        guard Self.path(path, isIn: base) else { return path }
        let posix = base.hasPrefix("/") || base.hasPrefix("~")
        let rest = path.dropFirst(base.count).drop { $0 == "/" || (!posix && $0 == "\\") }
        return rest.isEmpty ? AppState.workspaceName(base) : String(rest)
    }

    // MARK: - Opening

    private func open(_ entry: WorkspaceEntry, line: Int? = nil) {
        // One file at a time: a viewer still coming up refuses another.
        guard opening == nil, viewing == nil, linkedDocument == nil else { return }
        if entry.isDirectory {
            // A folder from search or Recently Changed: shown open in the tree.
            query = ""
            let scope = explorer.scope
            Task {
                _ = await explorer.reveal(entry.path)
                // The open folder changed meanwhile: this folder isn't its.
                guard explorer.scope == scope else { return }
                if !explorer.expanded.contains(entry.path), let message = await explorer.toggle(entry) {
                    failure = message
                }
            }
            return
        }
        Haptics.light()
        if WorkspaceDocumentPolicy.isEnvironmentFile(entry.path) {
            viewing = entry
            return
        }
        switch WorkspaceFileKind(name: entry.name) {
        case .text, .markdown:
            viewing = entry
            Task { await explorer.view(entry, line: line) }
        case .page:
            let token = startOpening(entry)
            let resolver = resolver
            Task {
                let dataURL = await resolver.dataURL(for: entry.path)
                guard finishOpening(token) else { return }
                guard let dataURL, let html = HTMLPreviewPage.decodedDocument(fromDataURL: dataURL) else {
                    failure = AppLocalization.string("This file couldn't be opened.")
                    return
                }
                page = OpenPage(name: entry.name, html: html)
            }
        case .quickLook:
            if GatewayMediaKind(path: entry.name) == .image {
                openImage(entry)
            } else {
                quickLook(entry)
            }
        }
    }

    /// A picture opens among the pictures listed with it, and swipes to
    /// the next one: the search's names, else its folder's files, else
    /// Recently Changed.
    private func openImage(_ entry: WorkspaceEntry) {
        let resolver = resolver
        let item = { (entry: WorkspaceEntry) in
            ImageGalleryItem.hostFile(path: entry.path, title: entry.name, resolver: resolver)
        }
        let searched = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : explorer.search?.names
        let lists = [searched].compactMap { $0 } + Array(explorer.entries.values) + [explorer.recent]
        let listed = lists.first { $0.contains { $0.path == entry.path } } ?? [entry]
        let images = listed.filter { !$0.isDirectory && GatewayMediaKind(path: $0.name) == .image }
        if !ImageGallery.open(item(entry), in: ImageGallerySource { images.map(item) }) {
            failure = AppLocalization.string("This file couldn't be opened.")
        }
    }

    /// A picture's viewer has Share (Save Image, Copy, Save to Files) too.
    private func share(_ entry: WorkspaceEntry) {
        if GatewayMediaKind(path: entry.name) == .image {
            openImage(entry)
        } else {
            quickLook(entry)
        }
    }

    /// Quick Look, which also offers Share and Save to Files.
    private func quickLook(_ entry: WorkspaceEntry) {
        guard opening == nil else { return }
        let token = startOpening(entry)
        let resolver = resolver
        Task {
            // A video or a sound plays as it arrives, never downloaded whole first.
            if isOpening(token), await resolver.openStreamed(entry.path, title: entry.name, stillWanted: { isOpening(token) }) {
                _ = finishOpening(token)
                return
            }
            guard isOpening(token) else { return }
            switch await resolver.file(for: entry.path) {
            case .downloaded(let read):
                guard let download = HeldListOpen.downloadToShow(read, stillOwned: isOpening(token)) else { return }
                // It removes the copy itself when it can't show it.
                if MediaPreviewPresenter.shared.present(downloaded: download) {
                    _ = finishOpening(token)
                    return
                }
            case .tooLarge:
                guard finishOpening(token) else { return }
                failure = AppLocalization.string("Too large to open on this phone")
                return
            case .unavailable:
                break
            }
            guard isOpening(token) else { return }
            let dataURL = await resolver.dataURL(for: entry.path)
            guard finishOpening(token) else { return }
            guard let dataURL, await MediaPreviewPresenter.shared.present(dataURL: dataURL, filename: entry.name) else {
                failure = AppLocalization.string("This file couldn't be opened.")
                return
            }
        }
    }

    private func startOpening(_ entry: WorkspaceEntry) -> UUID {
        let token = UUID()
        openToken = token
        openKey = key
        opening = entry.path
        return token
    }

    /// The open `token` started is still the one to show, on what it began on.
    private func isOpening(_ token: UUID) -> Bool {
        openToken == token && openKey == key
    }

    /// Whether the open `token` started is still the one to show; it ends
    /// the spinner when it is.
    private func finishOpening(_ token: UUID) -> Bool {
        guard isOpening(token) else { return false }
        openToken = nil
        opening = nil
        return true
    }

    private var resolver: GatewayMediaDataURLResolver {
        let profile = explorer.scope?.profile ?? appState.workspaceProfile(far: far)
        // A far chat's files come through its own dashboard's kept connection.
        if let id = appState.workspaceFarDashboardID(far) {
            return appState.keptGatewayMediaResolver(dashboardID: id, profile: profile)
        }
        return appState.gatewayMediaResolver(for: profile)
    }

    /// A path a reply named: the chat's own folder when it's there, and the
    /// file opens, at its line for a search match.
    private func show(_ reveal: WorkspaceReveal) async {
        // A newer link supersedes a pending preview, even if it opens in
        // the tree and never starts a replacement download.
        openToken = nil
        opening = nil
        // A folder (its path ends in a separator: a folder link, or one the
        // plugin's lookup found) opens as a folder (desktop issue 686).
        if let folder = Self.revealedFolder(reveal.path) {
            await showFolder(folder)
            return
        }
        // Links outside the tree can edit the exact file through its own
        // parent directory, without moving the Folder to that directory.
        let holder = roots.first(where: { Self.path(reveal.path, isIn: $0.path) })
        // A file to read starts reading now, while its folders are listed,
        // in the profile `explorer.view` will read it in (issue 1964).
        let name = AppState.workspaceName(reveal.path)
        let kind = WorkspaceFileKind(name: name)
        if holder == nil, kind == .text || kind == .markdown, opening == nil, viewing == nil, linkedDocument == nil {
            let path = reveal.path
            let resolver = appState.workspaceFarDashboardID(far).map {
                appState.keptGatewayMediaResolver(dashboardID: $0, profile: appState.workspaceProfile(far: far))
            } ?? appState.gatewayMediaResolver(for: appState.workspaceProfile(far: far))
            if let editor = resolver.documentEditor(for: path) {
                let entry = WorkspaceEntry(name: name, path: path, isDirectory: false)
                let token = startOpening(entry)
                Task {
                    let resolved = try? await editor.resolvePath()
                    guard isOpening(token) else { return }
                    guard let resolvedPath = resolved else {
                        guard finishOpening(token) else { return }
                        open(entry, line: reveal.line)
                        return
                    }
                    if WorkspaceDocumentPolicy.isEnvironmentFile(path, resolvedPath: resolvedPath) {
                        guard finishOpening(token) else { return }
                        linkedDocument = MarkdownDocument(name: name, path: path, text: "", gatewayMediaDataURL: nil,
                                                          gatewayMediaFiles: nil, resolvedPath: resolvedPath)
                        return
                    }
                    let read = { (_: String) in await editor.dataURL() }
                    let text = if kind == .markdown {
                        await MarkdownArtifact.load(path: path, allowEmpty: true, dataURL: read)
                    } else {
                        await MarkdownArtifact.loadPlainText(path: path, dataURL: read)
                    }
                    guard finishOpening(token) else { return }
                    guard let text else {
                        open(entry, line: reveal.line)
                        return
                    }
                    linkedDocument = MarkdownDocument(name: name, path: path, text: text,
                                                      gatewayMediaDataURL: nil, gatewayMediaFiles: nil,
                                                      editor: editor, line: reveal.line, resolvedPath: resolvedPath)
                }
                return
            }
        }
        if kind == .text || kind == .markdown, !WorkspaceDocumentPolicy.isEnvironmentFile(reveal.path),
           !(name as NSString).pathExtension.isEmpty {
            let profile = holder == nil ? (explorer.scope?.profile ?? appState.workspaceProfile(far: far)) : appState.workspaceProfile(far: far)
            explorer.prefetchText(reveal.path, profile: profile)
        }
        if let holder {
            if root?.path != holder.path { rootPath = holder.path }
            // Also when the picker already names it but the explorer hasn't
            // opened it yet (the first appearance); opening it again is free.
            await explorer.open(root: holder.path, profile: appState.workspaceProfile(far: far))
        }
        query = ""
        let entry = await explorer.reveal(reveal.path)
        // A later tap replaced this one: that one opens.
        guard !Task.isCancelled else { return }
        open(entry, line: reveal.line)
    }

    /// A revealed path that names a folder, without its trailing
    /// separator; nil for a file.
    static func revealedFolder(_ path: String) -> String? {
        // A POSIX name may end in a backslash (issue 2303): only a Windows
        // path (a drive's or a share's) takes a backslash as its separator.
        let windows = path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil || path.hasPrefix("\\\\")
        let ends = { (text: String) in text.hasSuffix("/") || (windows && text.hasSuffix("\\")) }
        guard ends(path) else { return nil }
        var folder = path
        while folder.count > 1, ends(folder),
              folder.range(of: #"^[A-Za-z]:[\\/]$"#, options: .regularExpression) == nil {
            folder.removeLast()
        }
        return folder
    }

    /// Where a folder a reply named goes (issue 3438).
    enum FolderRoute: Equatable {
        /// Shown open in the tree of the chat's or project's folder holding it.
        case inside(root: String)
        /// It is one of those folders: that folder opens.
        case root(String)
        /// An absolute path outside them: opened as a folder of its own and kept in the profile's list.
        case own
        /// A relative name nothing placed: not found, and not kept.
        case notFound(name: String)
    }

    /// The route for `folder` among the folders already offered, picked by
    /// containment, then by being one of them, then by the path's own form.
    static func folderRoute(_ folder: String, roots: [String]) -> FolderRoute {
        let normalized = AppState.normalizedWorkspacePath(folder)
        if let holder = roots.first(where: { path(folder, isIn: $0) }), normalized != AppState.normalizedWorkspacePath(holder) {
            return .inside(root: holder)
        }
        if let same = roots.first(where: { AppState.normalizedWorkspacePath($0) == normalized }) {
            return .root(same)
        }
        // A relative name nothing placed (no lookup, no chat folder) isn't a
        // folder to keep in the profile's list: say it wasn't found.
        guard AppState.isAbsoluteWorkspacePath(folder) || folder.hasPrefix("\\\\") else {
            return .notFound(name: folder.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? folder)
        }
        return .own
    }

    /// A folder a reply named: shown open in the tree of the chat's or a
    /// project's folder holding it, else opened as a folder of its own, as
    /// Open Folder… opens one (kept in its list for this profile).
    private func showFolder(_ folder: String) async {
        query = ""
        let profile = appState.workspaceProfile(far: far)
        switch Self.folderRoute(folder, roots: roots.map(\.path)) {
        case .inside(let holder):
            if root?.path != holder { rootPath = holder }
            await explorer.open(root: holder, profile: profile)
            // Another profile opened meanwhile: this folder isn't its.
            guard !Task.isCancelled, appState.workspaceProfile(far: far) == profile else { return }
            let scope = explorer.scope
            var entry = await explorer.reveal(folder)
            // Another folder opened meanwhile: this folder isn't its.
            guard !Task.isCancelled, explorer.scope == scope else { return }
            entry.isDirectory = true
            open(entry)
        case .root(let same):
            rootPath = same
            await explorer.open(root: same, profile: profile)
        case .notFound(let name):
            failure = AppLocalization.string("\(name) isn’t on the server. It may have been deleted, or it’s on another computer.", table: .chat)
        case .own:
            appState.rememberOpenedWorkspaceFolder(folder, profile: profile, far: far)
            rootPath = folder
            await explorer.open(root: folder, profile: profile)
        }
    }

    // MARK: - Changing

    static func path(_ path: String, isIn folder: String) -> Bool {
        AppState.workspacePath(path, isIn: folder)
    }

    private func ask(_ kind: NamePrompt.Kind, in folder: String) {
        promptText = ""
        prompt = NamePrompt(kind: kind, folder: folder)
    }

    private func submit(_ prompt: NamePrompt, name: String) {
        self.prompt = nil
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        Task {
            switch prompt.kind {
            case .folder:
                await perform { client, root in try await client.makeFolder(root: root, in: prompt.folder, name: name) }
            case .file:
                await perform { client, root in try await client.makeFile(root: root, in: prompt.folder, name: name) }
            case .rename:
                guard let entry = prompt.entry, name != entry.name else { return }
                await perform { client, root in
                    try await client.move(root: root, path: entry.path, to: entry.folder, name: name)
                }
            }
        }
    }

    /// Returns whether the change went through.
    @discardableResult
    private func perform(_ action: (WorkspaceFilesClient, String) async throws -> Void) async -> Bool {
        if let error = await explorer.change(action) {
            failure = UserFacingError.message(for: error)
            return false
        }
        return true
    }
}

/// A folder in the Folder's tree that takes an entry dragged from the tree,
/// outlined while one is over it (issue 1438).
private struct WorkspaceMoveDropTarget: ViewModifier {
    let folder: String
    let isEnabled: Bool
    let onDrop: (String) -> Void
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.item], isTargeted: $isTargeted) { providers in
                guard isEnabled, let provider = providers.first(where: WorkspaceDrag.isEntry) else { return false }
                Task { @MainActor in
                    if let path = await WorkspaceDrag.path(from: provider) { onDrop(path) }
                }
                return true
            }
            .background {
                if isTargeted && isEnabled {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.conduitAccent.opacity(0.14))
                        .allowsHitTesting(false)
                }
            }
    }
}

/// How a file opens: as text (Markdown drawn), as a page, or in Quick Look.
enum WorkspaceFileKind: Equatable {
    case text
    case markdown
    case page
    case quickLook

    init(name: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["md", "markdown", "mdown"].contains(ext) {
            self = .markdown
        } else if ["html", "htm"].contains(ext) {
            self = .page
        } else if Self.quickLookTypes.contains(ext) {
            self = .quickLook
        } else {
            self = .text
        }
    }

    static let quickLookTypes: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico", "pdf",
        "mp3", "m2a", "m4a", "wav", "aac", "flac", "ogg", "oga", "opus", "caf", "aiff", "aif",
        "mp4", "mov", "m4v", "webm",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "rtf",
        "zip", "tar", "gz", "tgz", "7z", "rar", "dmg", "epub", "usdz",
    ]

    var symbol: String {
        switch self {
        case .markdown: return "doc.richtext"
        case .page: return "globe"
        case .quickLook: return "doc.viewfinder"
        case .text: return "doc.text"
        }
    }
}

/// A file being edited in the Folder tab's sheet: its text, the text it
/// started from, and the date the file had then, which a save checks
/// (issue 1438: one per tab). Each draft keeps its own identity so a save
/// that finishes after the draft was discarded and reopened only touches
/// the draft it started from.
struct WorkspaceFileDraft: Equatable {
    let id: UUID
    var text: String
    let original: String
    let readAt: Date?
    let resolvedPath: String
    /// The words of a save that failed while the host may have them: other
    /// text here is a change, the original included (issue 5372).
    var unsettled: String?

    init(id: UUID = UUID(), text: String, original: String, readAt: Date?, resolvedPath: String) {
        self.id = id
        self.text = text
        self.original = original
        self.readAt = readAt
        self.resolvedPath = resolvedPath
    }

    var changed: Bool { text != original || (unsettled.map { $0 != text } ?? false) }

    /// Whether discarding this draft drops words: changed, or typed back to
    /// the original while `save` still carries others to the host.
    func hasUnsavedWords(during save: WorkspaceFileSave?) -> Bool {
        if changed { return true }
        guard let save, save.draftID == id else { return false }
        return save.text != text
    }

    /// Rebases this draft on the text the host took, keeping its own words
    /// and identity. Nil when `startedID` is another draft (the one the save
    /// started from was discarded and replaced while it waited).
    func acceptingSavedText(_ savedText: String, startedBy startedID: UUID, readAt: Date?) -> WorkspaceFileDraft? {
        guard id == startedID else { return nil }
        return WorkspaceFileDraft(id: id, text: text, original: savedText, readAt: readAt, resolvedPath: resolvedPath)
    }
}

/// A save on its way to the host: the draft it started from, and the words
/// it carries.
struct WorkspaceFileSave: Equatable {
    let draftID: UUID
    let text: String
}

/// A text file from the Folder tab: Markdown drawn (or its source), any
/// other text with line numbers, scrolled to a search match's line. A file
/// in the open folder can be edited when the plugin can save it; a save
/// that finds the file changed on the host asks before replacing it.
struct WorkspaceFileSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var explorer: WorkspaceExplorer
    let entry: WorkspaceEntry

    @State private var showsSource = false
    @State private var tables = DelimitedTableReader()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A Markdown file's pictures, which a tapped one pages through.
    @State private var imageGallery = ImageGallerySource()
    @State private var drafts: [String: WorkspaceFileDraft] = [:]
    @State private var runningSave: WorkspaceFileSave?
    @State private var configToReplace: WorkspaceEntry?
    @State private var revealedConfig: ConfigFileIdentity?
    /// The file whose save the host refused as changed since it was read:
    /// Replace It saves this one, whichever tab shows now.
    @State private var conflicted: (file: WorkspaceEntry, draft: WorkspaceFileDraft)?
    /// The tab whose changes Cancel or its close button would discard.
    @State private var discarding: WorkspaceEntry?
    /// Done with changes in tabs: discard them all?
    @State private var discardingAll = false
    @State private var failure: String?
    @State private var findRequest = 0
    /// Tabs whose file changed on the host while their changes were being
    /// typed: the editor says so, and a save asks before replacing it.
    @State private var changedOnHost: Set<String> = []

    private var shown: WorkspaceEntry { explorer.viewed ?? entry }
    private var isEnvironmentFile: Bool {
        WorkspaceDocumentPolicy.isEnvironmentFile(configIdentity.path, resolvedPath: configIdentity.resolvedPath)
    }
    private struct ConfigFileIdentity: Equatable {
        let path: String
        let resolvedPath: String?
    }

    private var configIdentity: ConfigFileIdentity {
        ConfigFileIdentity(path: shown.path, resolvedPath: drafts[shown.path]?.resolvedPath ?? explorer.preview?.resolvedPath)
    }

    private var isConfiguration: Bool {
        WorkspaceDocumentPolicy.isConfiguration(configIdentity.path, resolvedPath: configIdentity.resolvedPath)
    }
    private var hidesConfiguration: Bool { isConfiguration && revealedConfig != configIdentity }
    private var editing: Bool { drafts[shown.path] != nil }
    private var saving: Bool { runningSave != nil }
    /// The open files whose drafts hold words the host won't have.
    private var unsavedPaths: Set<String> {
        Set(drafts.filter { $0.value.hasUnsavedWords(during: runningSave) }.keys)
    }
    private var hasChanges: Bool { !unsavedPaths.isEmpty }
    private func isUnsaved(_ path: String) -> Bool {
        drafts[path]?.hasUnsavedWords(during: runningSave) == true
    }

    private var draft: Binding<String> {
        Binding(get: { drafts[shown.path]?.text ?? "" },
                set: {
                    drafts[shown.path]?.text = $0
                    // Kept in step as typed: a refresh landing before the
                    // view updates never takes a tab with changes.
                    explorer.keepsOpen = unsavedPaths
                })
    }

    /// A CSV or TSV file as a table. A file read only in part stays text, and
    /// so does one opened at a search match's line, which a table can't mark.
    private var table: DelimitedTable? {
        guard let preview = explorer.preview, !preview.binary, !preview.truncated, preview.resolvedPath != nil,
              explorer.viewedLine == nil else { return nil }
        return tables.table(path: shown.path, text: preview.text)
    }

    private var canEdit: Bool {
        guard WorkspaceDocumentPolicy.canEditOriginal(at: shown.path), explorer.canChange, explorer.contains(shown.path),
              let preview = explorer.preview, !preview.binary, !preview.truncated,
              let resolvedPath = preview.resolvedPath, WorkspaceDocumentPolicy.canEditOriginal(at: resolvedPath)
        else { return false }
        return !isConfiguration || (shown.modified ?? explorer.listed(shown.path)?.modified) != nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if isEnvironmentFile {
                    WorkspaceEnvironmentFileNotice()
                } else if hidesConfiguration && (editing || explorer.preview?.resolvedPath != nil) {
                    ConfigurationFileNotice(reveal: { revealedConfig = configIdentity })
                } else if editing {
                    VStack(spacing: 0) {
                        if changedOnHost.contains(shown.path), isUnsaved(shown.path) {
                            Label(AppLocalization.string("This file changed on your Hermes host after you started editing. Saving asks before replacing it.", table: .chat),
                                  systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(.bar)
                        }
                        Group {
                            if WorkspaceFileKind(name: shown.name) == .markdown {
                                MarkdownDocumentEditor(text: draft, findRequest: findRequest)
                            } else {
                                WorkspaceCodeEditor(text: draft, language: explorer.preview?.language ?? "text", findRequest: findRequest)
                            }
                        }
                        .id(shown.path)
                    }
                } else {
                    reader
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if explorer.openFiles.count > 1 { tabs }
            }
            .navigationTitle(Text(verbatim: shown.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { fileToolbar }
        }
        // As the Markdown reader does (issue 5184).
        .turnsWithPhone()
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(hasChanges)
        .onChange(of: unsavedPaths, initial: true) { _, changed in
            explorer.keepsOpen = changed
        }
        .onDisappear { explorer.keepsOpen = [] }
        // The viewed file went after a refresh, with no other tab to show.
        .onChange(of: explorer.viewedGone) { dismiss() }
        // Back in the app: the file may have changed meanwhile (a scheduled
        // job, another app), so the open folders and the file are read again.
        .onChange(of: scenePhase) { old, phase in
            if phase != .active { revealedConfig = nil }
            guard phase == .active, old != .active else { return }
            Task { await explorer.refresh() }
        }
        // The file read again: a draft without changes takes the new text,
        // and one with changes says the file moved on.
        .onChange(of: shown.path) { revealedConfig = nil }
        .onChange(of: explorer.openFiles.map(\.path)) { _, open in tables.keep(only: open) }
        .onChange(of: explorer.viewed) { followHost() }
        .onChange(of: explorer.preview) { followHost() }
        .alert(AppLocalization.string("Replace this file?", table: .chat), isPresented: Binding(
            get: { configToReplace != nil }, set: { if !$0 { configToReplace = nil } }
        )) {
            Button(AppLocalization.string("Replace It", table: .chat), role: .destructive) {
                guard let file = configToReplace else { return }
                configToReplace = nil
                Task { await save(file) }
            }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) { configToReplace = nil }
        } message: {
            Text(verbatim: configToReplace?.path ?? "")
        }
        .alert(AppLocalization.string("This file changed on your Hermes host", table: .chat), isPresented: Binding(
            get: { conflicted != nil }, set: { if !$0 { conflicted = nil } }
        )) {
            Button(AppLocalization.string("Replace It", table: .chat), role: .destructive) {
                guard let conflict = conflicted else { return }
                conflicted = nil
                Task { await save(conflict.file, replacing: conflict.draft) }
            }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) { conflicted = nil }
        } message: {
            Text("It changed after you opened it. Replace it with your version, or keep editing and copy what you need.")
        }
        .alert(AppLocalization.string("Discard unsaved changes?"), isPresented: Binding(
            get: { discarding != nil }, set: { if !$0 { discarding = nil } }
        )) {
            Button(AppLocalization.string("Discard Draft"), role: .destructive) {
                guard let file = discarding else { return }
                discarding = nil
                drafts[file.path] = nil
                changedOnHost.remove(file.path)
                if closingTab == file.path { close(file) }
                closingTab = nil
            }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) {
                discarding = nil
                closingTab = nil
            }
        }
        .alert(AppLocalization.string("Discard unsaved changes?"), isPresented: $discardingAll) {
            Button(AppLocalization.string("Discard Draft"), role: .destructive) {
                drafts = [:]
                changedOnHost = []
                dismiss()
            }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) {}
        }
        .alert(AppLocalization.string("Couldn't save"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button(AppLocalization.string("OK"), role: .cancel) { failure = nil }
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    /// Closing this tab once its changes are discarded.
    @State private var closingTab: String?

    /// After the file on screen was read again at another date (or, with
    /// no dates, to other text): a draft without changes takes the new text,
    /// unless only part of it came (too big) or it isn't text, when the
    /// reader shows it instead; a draft with changes keeps them and says the
    /// file changed on the host.
    private func followHost() {
        guard let viewed = explorer.viewed, let edited = drafts[viewed.path], let preview = explorer.preview else { return }
        let moved = preview.resolvedPath != edited.resolvedPath || viewed.modified != edited.readAt
            || (viewed.modified == nil && edited.readAt == nil && preview.text != edited.original)
        guard moved else { return }
        if edited.hasUnsavedWords(during: runningSave) {
            changedOnHost.insert(viewed.path)
        } else {
            if !preview.binary, !preview.truncated, let resolvedPath = preview.resolvedPath,
               WorkspaceDocumentPolicy.canEditOriginal(at: resolvedPath) {
                drafts[viewed.path] = WorkspaceFileDraft(text: preview.text, original: preview.text, readAt: viewed.modified,
                                                         resolvedPath: resolvedPath)
            } else {
                drafts[viewed.path] = nil
            }
            changedOnHost.remove(viewed.path)
        }
    }

    /// The open files, one tab each: a dot on one with changes, and its
    /// own close button (issue 1438).
    private var tabs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(explorer.openFiles) { file in
                        tab(file).id(file.path)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(.bar)
            .onChange(of: shown.path, initial: true) { _, path in
                proxy.scrollTo(path)
            }
        }
    }

    private func tab(_ file: WorkspaceEntry) -> some View {
        let selected = file.path == shown.path
        let changed = isUnsaved(file.path)
        return HStack(spacing: 4) {
            Button {
                guard !selected else { return }
                Haptics.selection()
                showsSource = false
                Task { await explorer.view(file) }
            } label: {
                HStack(spacing: 5) {
                    if changed {
                        Circle()
                            .fill(Color.conduitAccent)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: file.name)
                        .scaledFont(.footnote.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 180)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(changed ? AppLocalization.string("Unsaved Changes", table: .chat) : "")
            Button {
                ask(toClose: file)
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Close Tab", table: .chat))
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(selected ? Color.conduitAccent.opacity(0.18) : Color.secondary.opacity(0.10))
        )
    }

    /// Closes `file`'s tab, asking first when it has changes.
    private func ask(toClose file: WorkspaceEntry) {
        if isUnsaved(file.path) {
            closingTab = file.path
            discarding = file
        } else {
            drafts[file.path] = nil
            changedOnHost.remove(file.path)
            close(file)
        }
    }

    /// Another tab shows in its place; the last one closes the sheet.
    private func close(_ file: WorkspaceEntry) {
        let index = explorer.openFiles.firstIndex { $0.path == file.path } ?? 0
        explorer.closeTab(file.path)
        guard file.path == shown.path else { return }
        let rest = explorer.openFiles
        guard !rest.isEmpty else {
            dismiss()
            return
        }
        showsSource = false
        Task { await explorer.view(rest[min(index, rest.count - 1)]) }
    }

    @ToolbarContentBuilder
    private var fileToolbar: some ToolbarContent {
        if isConfiguration && revealedConfig == configIdentity {
            ToolbarItem(placement: .primaryAction) {
                Button(AppLocalization.string("Hide Contents", table: .chat), systemImage: "eye.slash") {
                    revealedConfig = nil
                }
                .labelStyle(.iconOnly)
            }
        }
        if editing {
            ToolbarItem(placement: .cancellationAction) {
                // Asks first, as the swipe does, when the draft has changes.
                Button(AppLocalization.string("Cancel")) {
                    if isUnsaved(shown.path) { discarding = shown } else {
                        drafts[shown.path] = nil
                        changedOnHost.remove(shown.path)
                    }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if !hidesConfiguration {
                    Button {
                        findRequest &+= 1
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(AppLocalization.string("Find", table: .chat))
                    .keyboardShortcut("f", modifiers: .command)
                }
                if saving {
                    ProgressView()
                } else if !hidesConfiguration {
                    Button(AppLocalization.string("Save")) {
                        if isConfiguration {
                            configToReplace = shown
                        } else {
                            let file = shown
                            Task { await save(file) }
                        }
                    }
                    .disabled(drafts[shown.path]?.changed != true)
                    .keyboardShortcut("s", modifiers: .command)
                }
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button(AppLocalization.string("Done")) {
                    if hasChanges { discardingAll = true } else { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                let formatted = WorkspaceFileKind(name: shown.name) == .markdown && explorer.preview != nil
                if formatted || table != nil {
                    Button {
                        withAnimation(formatted || reduceMotion ? nil : .easeOut(duration: 0.16)) { showsSource.toggle() }
                    } label: {
                        Image(systemName: !showsSource ? "chevron.left.forwardslash.chevron.right"
                                          : formatted ? "doc.richtext" : "tablecells")
                    }
                    .accessibilityIdentifier("document.source")
                    .accessibilityLabel(showsSource ? AppLocalization.string("Show Formatted", table: .chat) : AppLocalization.string("Show Source", table: .chat))
                }
                if explorer.preview != nil || explorer.previewError != nil {
                    // Reads the file again, whatever its folder's listing says.
                    Button {
                        Task { await explorer.reloadViewed(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(AppLocalization.string("Refresh"))
                    .keyboardShortcut("r", modifiers: .command)
                }
                if canEdit && !hidesConfiguration {
                    Button(AppLocalization.string("Edit")) {
                        guard let preview = explorer.preview, let resolvedPath = preview.resolvedPath else { return }
                        changedOnHost.remove(shown.path)
                        // A file opened from search has no date of its own:
                        // its folder's listing gives the one the save checks.
                        drafts[shown.path] = WorkspaceFileDraft(text: preview.text, original: preview.text,
                                                                readAt: shown.modified ?? explorer.listed(shown.path)?.modified,
                                                                resolvedPath: resolvedPath)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var reader: some View {
        if explorer.previewLoading {
            ProgressView(AppLocalization.string("Loading…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = explorer.previewError {
            ContentUnavailableView {
                Label(AppLocalization.string("Couldn't open this file"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: error)
            }
        } else if let preview = explorer.preview {
            if !preview.binary && preview.resolvedPath == nil {
                ContentUnavailableView {
                    Label(AppLocalization.string("Couldn't open this file"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Hermes didn't say which file this is. Tap Refresh to try again.")
                }
            } else if preview.binary {
                ContentUnavailableView {
                    Label(AppLocalization.string("Not a text file", table: .chat), systemImage: "doc.fill")
                } description: {
                    Text("Use Share or Save from the file's menu to open it in another app.")
                    if let reloadError = explorer.reloadError {
                        Label(AppLocalization.string("Refresh failed: \(reloadError)"), systemImage: "exclamationmark.circle")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if !showsSource, let table {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        metadata(preview)
                        if let reloadError = explorer.reloadError {
                            Label(AppLocalization.string("Refresh failed: \(reloadError)"), systemImage: "exclamationmark.circle")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    DelimitedTableView(table: table, model: tables.model(for: table, at: shown.path))
                        .id(shown.path)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView([.vertical]) {
                        VStack(alignment: .leading, spacing: 12) {
                            metadata(preview)
                            if let reloadError = explorer.reloadError {
                                Label(AppLocalization.string("Refresh failed: \(reloadError)"), systemImage: "exclamationmark.circle")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if WorkspaceFileKind(name: shown.name) == .markdown, !showsSource, explorer.viewedLine == nil {
                                // Draws web pictures only (no gateway media here).
                                let _ = imageGallery.update { [text = preview.text] in
                                    ChatImageGallery.markdownItems(text, resolver: nil, recognizesGatewayMedia: false)
                                }
                                MarkdownText(source: preview.text, keepsLineBreaks: false)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .environment(\.imageGallery, imageGallery)
                            } else {
                                WorkspaceCodeText(text: preview.text, language: preview.language, highlight: explorer.viewedLine)
                            }
                            if preview.truncated {
                                Text("Only the start of this file shows here. Share or Save opens all of it.")
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(16)
                    }
                    .task(id: explorer.viewedLine) {
                        guard let line = explorer.viewedLine else { return }
                        try? await Task.sleep(for: .milliseconds(150))
                        proxy.scrollTo(WorkspaceCodeText.lineID(line), anchor: .center)
                    }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func metadata(_ preview: WorkspaceFilePreview) -> some View {
        var parts = [ByteCountFormatter.string(fromByteCount: Int64(preview.byteSize), countStyle: .file)]
        if let modified = shown.modified { parts.append(workspaceDateText(modified)) }
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: shown.path)
                .scaledFont(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(verbatim: parts.joined(separator: " · "))
                .scaledFont(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func save(_ file: WorkspaceEntry, replacing confirmed: WorkspaceFileDraft? = nil) async {
        guard !saving, let edited = drafts[file.path] else { return }
        // A replacement authorizes only the exact draft that encountered the conflict.
        if let confirmed, confirmed != edited { return }
        let force = confirmed != nil
        guard let startedScope = explorer.scope, let owner = explorer.runtimeOwner() else {
            failure = AppLocalization.string("Couldn't save the file. Try again.")
            return
        }
        guard force || !WorkspaceDocumentPolicy.isConfiguration(file.path, resolvedPath: edited.resolvedPath)
            || edited.readAt != nil else {
            failure = AppLocalization.string("This file couldn't be opened for editing.", table: .chat)
            return
        }
        let text = edited.text
        let startedDraftID = edited.id
        runningSave = WorkspaceFileSave(draftID: startedDraftID, text: text)
        defer { runningSave = nil }
        var saved: WorkspaceEntry?
        // Whether the host took the save: `change` answers nil too for a
        // failure that came after its folder's host went (a far chat's
        // dashboard dropped), and the draft stays then.
        var took = false
        // The folder and host the save writes to: once the tab shows
        // another, the saved text isn't put on its file of the same path.
        let startedFar = explorer.far
        // Whether the save went out: the host may have it from then on.
        var sent = false
        var error = await explorer.change { client, root in
            let resolvedPath = try await AppState.resolvedWorkspaceFilePath(file.path, profile: startedScope.profile,
                                                                          bridge: owner.bridge)
            guard explorer.scope == startedScope, explorer.far == startedFar, explorer.owns(owner) else {
                throw DashboardTicketBridgeError.notReady
            }
            guard WorkspaceDocumentPolicy.matchesEditableTarget(resolvedPath, expected: edited.resolvedPath) else {
                throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("This file couldn't be opened for editing.", table: .chat))
            }
            guard drafts[file.path]?.id == startedDraftID, !force || drafts[file.path] == edited else {
                throw CancellationError()
            }
            sent = true
            saved = try await client.save(root: root, path: file.path, content: text, readAt: force ? nil : edited.readAt)
            took = true
        }
        // It failed, but not by a refusal: the host may have written it all
        // the same. The file is read again before a draft put back to the
        // original counts as unchanged, and until that says, the words sent
        // are held as possibly there (issue 5372).
        if sent, !took, error.map(WorkspaceSaveOutcome.refused) != true, !(error is CancellationError),
           drafts[file.path]?.id == startedDraftID {
            var now: (entry: WorkspaceEntry, text: String)?
            if explorer.scope == startedScope, explorer.far == startedFar, explorer.owns(owner) {
                now = await WorkspaceSaveOutcome.readBack { await explorer.onHost(file.path) }
            }
            let outcome = WorkspaceSaveOutcome(sent: text, before: edited.original, now: now?.text)
            if outcome == .landed {
                saved = now?.entry
                took = true
                error = nil
            } else if drafts[file.path]?.id == startedDraftID {
                drafts[file.path]?.unsettled = outcome.unsettled(sent: text, before: edited.original,
                                                                 earlier: edited.unsettled)
            }
        }
        if let error {
            // A file read again while the save ran left the words put back
            // to the original alone; with the save over they are unchanged,
            // so the draft takes the host's text as it would have then.
            defer {
                runningSave = nil
                followHost()
            }
            guard !(error is CancellationError), drafts[file.path]?.id == startedDraftID else { return }
            if case DashboardTicketBridgeError.http(status: 409, _) = error {
                guard explorer.scope == startedScope, explorer.far == startedFar else { return }
                if drafts[file.path] == edited {
                    conflicted = (file, edited)
                } else {
                    // New words need a fresh Save, not the old Replace question.
                    changedOnHost.insert(file.path)
                    failure = AppLocalization.string("Couldn't save the file. Try again.")
                }
            } else {
                failure = UserFacingError.message(for: error)
            }
            return
        }
        guard took else {
            guard drafts[file.path]?.id == startedDraftID else { return }
            failure = AppLocalization.string("Couldn't save the file. Try again.")
            return
        }
        guard explorer.scope == startedScope, explorer.far == startedFar else {
            // Text typed while the save ran stays a draft: the host took
            // only what was sent. A draft discarded and reopened meanwhile
            // is its own, even when it holds the same words.
            if let current = drafts[file.path], current.id == startedDraftID, current.text == text {
                drafts[file.path] = nil
            }
            return
        }
        // Still this folder's file, even if its connection dropped as the
        // save landed: the tab shows what the host took.
        explorer.saved(saved ?? file, text: text)
        guard let current = drafts[file.path], current.id == startedDraftID else { return }
        changedOnHost.remove(file.path)
        if current.text != text {
            var readAt = WorkspaceDocumentPolicy.versionAfterSave(path: file.path, resolvedPath: edited.resolvedPath,
                                                                 readAt: edited.readAt, savedAt: saved?.modified)
            let dateless = saved?.modified == nil
            if dateless {
                // Until the host's date is known again the draft keeps the
                // one it had (when it had one), so the next save asks before
                // replacing an edit made there meanwhile.
                readAt = edited.readAt
            }
            guard let rebased = current.acceptingSavedText(text, startedBy: startedDraftID, readAt: readAt) else { return }
            // Rebase before the forced reload below: words typed back to the
            // pre-save text stay this draft's own change while it waits,
            // rather than reading as unchanged and taking the host's text.
            drafts[file.path] = rebased
            // The host took the save without saying the file's date: the
            // file is read again (its folder's date first), and that date is
            // the draft's while the text is still what was saved, so the next
            // save isn't refused over this one (issue 4074).
            var recovered = false
            if dateless, explorer.viewed?.path == file.path {
                await explorer.reloadViewed(force: true)
                if explorer.scope == startedScope, explorer.far == startedFar, explorer.viewed?.path == file.path,
                   explorer.reloadError == nil, let preview = explorer.preview, !preview.binary, !preview.truncated,
                   let listed = WorkspaceDocumentPolicy.versionAfterDatelessSave(
                       listed: explorer.viewed?.modified, textNow: preview.text, saved: text) {
                    readAt = listed
                    recovered = true
                }
            }
            // Only the draft this save started from takes its recovered
            // baseline: one discarded and reopened during the reload keeps
            // its own.
            guard let still = drafts[file.path],
                  let finalDraft = still.acceptingSavedText(text, startedBy: startedDraftID, readAt: readAt) else { return }
            drafts[file.path] = finalDraft.changed ? finalDraft : nil
            if recovered || !finalDraft.changed { changedOnHost.remove(file.path) }
        } else {
            drafts[file.path] = nil
        }
    }
}

/// A text file's lines, numbered, one line marked.
struct WorkspaceCodeText: View {
    let text: String
    /// Hermes' name for the file's language, which colors it as the chat
    /// colors code (issue 1438).
    var language = "text"
    let highlight: Int?

    static func lineID(_ line: Int) -> String { "line-\(line)" }

    var body: some View {
        let lines = text.components(separatedBy: "\n")
        ScrollView(.horizontal, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: "\(index + 1)")
                            .scaledFont(.caption2.monospacedDigit())
                            .foregroundStyle(.conduitTertiary)
                            .frame(minWidth: 30, alignment: .trailing)
                            .accessibilityHidden(true)
                        Text(line.isEmpty || !WorkspaceCodeEditor.colorsCode(language)
                             ? AttributedString(line.isEmpty ? " " : line)
                             : SyntaxHighlighter.highlight(line, language: language))
                            .scaledFont(.caption.monospaced())
                            .fixedSize(horizontal: true, vertical: false)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 1)
                    .background(highlight == index + 1 ? Color.conduitAccent.opacity(0.18) : Color.clear)
                    .id(Self.lineID(index + 1))
                }
            }
        }
    }
}

/// Where to move a file or folder: the open folder's folders, one level at
/// a time.
struct WorkspaceMoveSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var explorer: WorkspaceExplorer
    let entry: WorkspaceEntry

    @State private var folder: String?
    @State private var folders: [WorkspaceEntry] = []
    @State private var loading = false
    @State private var failure: String?
    @State private var moving = false

    private var current: String { folder ?? explorer.root ?? "" }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    Text(verbatim: current)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.head)
                    if let root = explorer.root, AppState.normalizedWorkspacePath(current) != AppState.normalizedWorkspacePath(root) {
                        Button {
                            // Split as the Folder splits: a POSIX name may hold a backslash.
                            folder = AppState.parentWorkspacePath(current) ?? current
                        } label: {
                            Label(AppLocalization.string("Up One Folder", table: .chat), systemImage: "arrow.turn.left.up")
                        }
                        .buttonStyle(.settings)
                    }
                }
                ConduitSettingsSection(title: AppLocalization.string("Folders", table: .chat), symbol: "folder", tint: .blue) {
                    if loading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else if let failure {
                        Text(verbatim: failure)
                            .foregroundStyle(.secondary)
                    } else if folders.isEmpty {
                        Text("No folders here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(folders.filter { $0.path != entry.path }) { child in
                        Button {
                            folder = child.path
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(.blue)
                                Text(child.name)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                SettingsChevron()
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Move \(entry.name)", table: .chat))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if moving {
                        ProgressView()
                    } else {
                        Button(AppLocalization.string("Move Here", table: .chat)) { Task { await move() } }
                            .disabled(current == entry.folder || current.isEmpty)
                    }
                }
            }
            .task(id: current) { await load() }
        }
    }

    private func load() async {
        guard let root = explorer.root, let profile = explorer.scope?.profile, !current.isEmpty else { return }
        loading = true
        failure = nil
        defer { loading = false }
        let asked = current
        let scope = explorer.scope
        let owner = explorer.runtimeOwner()
        // Another folder asked for since, or another server or profile.
        let isCurrent = {
            asked == current && scope == explorer.scope && (owner.map(explorer.owns) ?? true)
        }
        do {
            guard let client = explorer.filesClient(profile: profile) else { return }
            let listing = try await client.list(root: root, path: asked)
            guard isCurrent() else { return }
            folders = listing.entries.filter(\.isDirectory)
        } catch {
            guard isCurrent() else { return }
            folders = []
            failure = UserFacingError.message(for: error)
        }
    }

    private func move() async {
        moving = true
        defer { moving = false }
        let target = current
        if let error = await explorer.change({ client, root in
            try await client.move(root: root, path: entry.path, to: target, name: entry.name)
        }) {
            failure = UserFacingError.message(for: error)
            return
        }
        dismiss()
    }
}
