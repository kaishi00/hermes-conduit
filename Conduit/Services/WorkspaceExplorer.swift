import Foundation

/// One Folder tab's state (#1389): the folder it has open, the folders
/// expanded in its tree, search, recent files and the file being viewed.
/// Every answer is for the dashboard, profile and folder it was asked
/// under: one that lands after any of them changed is dropped, its failure
/// too, so another server's or folder's files never show here. A folder
/// opens on its listing and recent files as the plugin gave them last time
/// (#1533), kept on the phone, while it asks again.
@MainActor
final class WorkspaceExplorer: ObservableObject {
    struct Scope: Equatable {
        let dashboard: UUID?
        let profile: String
        let root: String
    }

    @Published private(set) var scope: Scope?
    @Published private(set) var entries: [String: [WorkspaceEntry]] = [:]
    @Published private(set) var expanded: Set<String> = []
    @Published private(set) var loading: Set<String> = []
    /// Folders holding more than the host lists.
    @Published private(set) var truncated: Set<String> = []
    /// A folder that couldn't be read, or an action that failed.
    @Published var error: String?
    @Published private(set) var recent: [WorkspaceEntry] = []
    @Published private(set) var search: WorkspaceSearchResult?
    /// Why the latest search failed; a folder's failure is `error`.
    @Published private(set) var searchError: String?
    @Published private(set) var searching = false
    /// What to do when the open folder's profile has the plugin turned off
    /// (Hermes answers its routes "Plugin not found", issue 1438): the
    /// folder browses through Hermes' own listing meanwhile, with no search
    /// or changes, though the dashboard's own profile reports the routes.
    @Published private(set) var pluginOff: String?
    /// What Copy picked, for Paste into a folder of the open one.
    @Published var copied: WorkspaceEntry?

    // The file being viewed.
    @Published private(set) var viewed: WorkspaceEntry?
    @Published private(set) var viewedLine: Int?
    @Published private(set) var preview: WorkspaceFilePreview?
    @Published private(set) var previewError: String?
    @Published private(set) var previewLoading = false
    /// Why reading the file on screen again failed: its last text still
    /// shows, said to be possibly out of date, until a read lands.
    @Published private(set) var reloadError: String?
    /// The files opened since the folder did, one tab each (issue 1438),
    /// the viewed one among them; the oldest goes past `openFilesLimit`.
    @Published private(set) var openFiles: [WorkspaceEntry] = []
    static let openFilesLimit = 12
    /// Open files with unsaved changes, which a new tab never pushes out.
    var keepsOpen: Set<String> = []
    /// Bumped when the viewed file's tab went with no other left: the
    /// reader closes rather than show a file that isn't there.
    @Published private(set) var viewedGone = 0

    private weak var appState: AppState?
    /// Another combined dashboard's chat open in place, whose folder this
    /// tab shows: everything is read through that dashboard's kept
    /// connection, as its profile there.
    private(set) var far: FarChatOwner?
    /// Where the open folder's listing and recent files are kept: on the
    /// dashboard it opened on, for its profile.
    private var answers: KeptAnswers?
    /// The open folder shows the listing kept last time, which no answer
    /// has replaced yet.
    private var showsKeptRoot = false
    /// Bumped by every change of scope: an answer asked before it is stale.
    private var generation = 0
    /// Bumped by each read that asks the plugin: only the latest one says
    /// whether it's on for the profile, so an older read's refusal landing
    /// after a newer answer doesn't turn it off again.
    private var pluginAsk = 0
    private var previewRequest: UUID?
    /// Bumped by each `reloadViewed` and by a save of the viewed file: only
    /// the latest one's text shows, so a reload that started before a save
    /// never lands the older text over it.
    private var reloadTicket = 0
    /// Each open tab's text as last read, so going back to a tab shows it
    /// at once instead of reading the file again (issue 2355), with the
    /// date its folder listed it at then. A refresh keeps one only while
    /// its folder, read again in full, still lists the file at that date.
    private var previews: [String: (preview: WorkspaceFilePreview, modified: Date?)] = [:]
    /// Texts past this many bytes aren't kept for their tab, and all kept
    /// together stay under `previewsByteBudget`.
    static let keptPreviewBytes = 2 * 1024 * 1024
    static let previewsByteBudget = 8 * 1024 * 1024
    private var searchRequest: UUID?

    var root: String? { scope?.root }

    /// Whether the plugin serves search, recent files and file actions for
    /// the open folder's profile.
    var canChange: Bool { (appState?.supportsWorkspaceFiles(far: far) ?? false) && pluginOff == nil }

    /// Whether the plugin pastes a copy into another folder.
    var canCopy: Bool { canChange && (appState?.workspacePlugin(far).reports(WorkspaceFilesClient.copyCapability) ?? false) }

    /// Whether `source` may go into `folder`: not where it already is, and
    /// a folder never into itself or a folder inside it.
    static func canMove(_ source: String, into folder: String) -> Bool {
        let from = AppState.normalizedWorkspacePath(source)
        let to = AppState.normalizedWorkspacePath(folder)
        guard to != from, !AppState.workspacePath(to, isIn: from) else { return false }
        return AppState.parentWorkspacePath(from).map(AppState.normalizedWorkspacePath) != to
    }

    func attach(_ appState: AppState, far: FarChatOwner? = nil) {
        self.appState = appState
        self.far = far
    }

    /// The client for the open folder's host: a far chat's own dashboard's.
    func filesClient(profile: String) -> WorkspaceFilesClient? {
        appState?.workspaceFilesClient(profile: profile, far: far)
    }

    /// Who an answer asked now belongs to, and whether one still does.
    func runtimeOwner() -> AppState.DashboardRuntimeOwner? { appState?.workspaceRuntimeOwner(far) }
    func owns(_ owner: AppState.DashboardRuntimeOwner) -> Bool { appState?.ownsWorkspaceRuntime(owner) ?? false }

    /// Opens `root` for `profile`, from scratch (another folder, profile or
    /// server), or keeps what is open when nothing changed.
    func open(root: String, profile: String) async {
        guard let appState else { return }
        let next = Scope(dashboard: appState.workspaceFarDashboardID(far) ?? appState.activeDashboardID, profile: profile, root: root)
        guard next != scope else { return }
        generation &+= 1
        scope = next
        entries = [:]
        expanded = []
        loading = []
        truncated = []
        error = nil
        recent = []
        search = nil
        searchError = nil
        searching = false
        pluginOff = nil
        copied = nil
        openFiles = []
        keepsOpen = []
        previews = [:]
        closeFile()
        let answers = appState.workspaceAnswers(profile: profile, far: far)
        self.answers = answers
        // Before Hermes answers, so nothing comes or goes when it does.
        let client = appState.workspaceFilesClient(profile: profile, far: far)
        let kept = client.keptListing(root: root, path: root, in: answers)
        if let kept {
            entries[root] = kept.entries
            if kept.truncated { truncated.insert(root) }
        }
        showsKeptRoot = kept != nil
        recent = client.keptRecent(root: root, in: answers) ?? []
        askPluginIfUnanswered()
        // Two independent reads: together, not one after the other
        // (issue 1964).
        async let listed = load(root)
        async let recentRead: Void = loadRecent()
        _ = await (listed, recentRead)
    }

    /// Clears everything: no folder to show (a chat Hermes hasn't given a
    /// folder yet).
    func close() {
        generation &+= 1
        scope = nil
        answers = nil
        showsKeptRoot = false
        entries = [:]
        expanded = []
        loading = []
        truncated = []
        error = nil
        recent = []
        search = nil
        searchError = nil
        pluginOff = nil
        copied = nil
        openFiles = []
        keepsOpen = []
        previews = [:]
        closeFile()
    }

    /// The open folders again, in place: after Hermes changed files, a
    /// pull to refresh, or a change made here.
    /// With `rereadingViewed` false the file on screen isn't read again: a
    /// change made here (a save puts its own text on the tab).
    func refresh(rereadingViewed: Bool = true) async {
        guard let scope else { return }
        // A reply link's read from before this refresh may hold text from
        // before the change it follows, and an open, during the refresh or
        // after, would pair it with the date the refresh lists: it goes now,
        // before any folder's new listing shows, and the open reads again.
        if let kept = prefetchedText {
            kept.read.cancel()
            prefetchedText = nil
        }
        askPluginIfUnanswered()
        var folders = [scope.root] + expanded.sorted()
        // Every open folder is read at once, not one after another (issue
        // 2355), as `reveal` reads its folders. While the plugin was off,
        // the root goes first: its answer says whether the plugin is back,
        // and so which listing the other folders read.
        var first: Set<String> = []
        if pluginOff != nil {
            folders.removeFirst()
            if await load(scope.root) { first.insert(scope.root) }
            // Another folder opened meanwhile: its folders aren't these.
            guard self.scope == scope else { return }
        }
        let listed = await withTaskGroup(of: (String, Bool).self) { group -> Set<String> in
            for folder in folders {
                group.addTask { (folder, await self.load(folder)) }
            }
            var listed = first
            for await (folder, read) in group where read {
                listed.insert(folder)
            }
            return listed
        }
        // Another folder opened meanwhile: what was read belongs to the old one.
        guard self.scope == scope else { return }
        dropStalePreviews(read: listed)
        dropGoneTabs(read: listed)
        if rereadingViewed { await reloadViewed(read: listed) }
        await loadRecent()
        if let query = search?.query, !query.isEmpty {
            await runSearch(query)
        }
    }

    /// How long Hermes' file changes settle before the open folders are
    /// read again: the agent's file tools often land back to back, and
    /// they're read once they settle, not once each (issue 2355).
    static let changesSettle: Duration = .milliseconds(500)

    /// The open folders again once Hermes' file changes settle. The next
    /// change cancels the task waiting here, and its own waits again.
    /// Returns whether the refresh ran to its end, uncancelled.
    func refreshOnceChangesSettle() async -> Bool {
        try? await Task.sleep(for: Self.changesSettle)
        guard !Task.isCancelled else { return false }
        await refresh()
        return !Task.isCancelled
    }

    /// The plugin takes up to 25 MB a file.
    static let maxUploadBytes = 25 * 1024 * 1024

    /// Uploads `urls` into `folder`, each in turn, and reads the folders
    /// once after the last (issue 2355), whatever came back: a file the
    /// host stopped waiting on (504) may still have landed (notifier issue
    /// 834). Returns the last failure to show: a file too large, one that
    /// couldn't be opened, or a refusal, followed by a stop line when the
    /// tab moved to another folder or host before every file was sent.
    func upload(_ urls: [URL], into folder: String) async -> String? {
        var failure: String?
        var sent = false
        // The folder and host the files were picked for: a file read after
        // the tab moved to another folder or chat's host isn't sent there.
        let startedScope = scope
        let startedFar = far
        // A folder opened and left again meanwhile counts as a move too,
        // though the folder and host are the same again.
        let startedGeneration = generation
        // Said once the tab moved, so the files left unsent don't pass for
        // uploaded, after any earlier file's own failure.
        func moved() -> Bool { generation != startedGeneration || scope != startedScope || far != startedFar }
        func stop() {
            let stopped = AppLocalization.string("The remaining files weren't uploaded, since the folder or connection changed.", table: .chat)
            failure = failure.map { "\($0)\n\(stopped)" } ?? stopped
        }
        for url in urls {
            // Before the file is read at all: a file too large or unreadable
            // past the move would otherwise hide the stop.
            if moved() { stop(); break }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let tooLarge = AppLocalization.string("\(url.lastPathComponent) is too large to upload. Files up to 25 MB can be uploaded.", table: .chat)
            guard size <= Self.maxUploadBytes else {
                failure = tooLarge
                continue
            }
            guard let data = try? await Task.detached(priority: .userInitiated, operation: { try Data(contentsOf: url) }).value else {
                failure = AppLocalization.string("This file couldn't be opened.")
                continue
            }
            guard data.count <= Self.maxUploadBytes else {
                failure = tooLarge
                continue
            }
            // And again after the read, which awaited.
            if moved() { stop(); break }
            sent = true
            // A failure that came after the host went (a far chat's
            // dashboard dropped) is still this file's: `change` answers nil
            // for it, so it's caught here too.
            var thrown: Error?
            let error = await change(refreshing: false, { client, root in
                do {
                    try await client.upload(root: root, in: folder, name: url.lastPathComponent, data: data)
                } catch {
                    thrown = error
                    throw error
                }
            })
            if let error = error ?? thrown {
                failure = UserFacingError.message(for: error)
            }
        }
        if sent { await refresh() }
        return failure
    }

    /// Connected, and the plugin never said what it serves (its read failed
    /// as Conduit connected): asked again, as the Artifacts list asks, so a
    /// kept listing, which waits for its word, isn't left up until the next
    /// connect. The Folder reads again once it answers (its `Changes`).
    private func askPluginIfUnanswered() {
        guard let appState, !appState.supportsWorkspaceFiles(far: far), appState.workspaceIsConnected(far),
              appState.workspacePlugin(far).state == .unknown else { return }
        // A far chat's own dashboard's plugin is asked there.
        if let id = appState.workspaceFarDashboardID(far) {
            Task { await appState.readKeptPluginStatusIfUnknown(id) }
            return
        }
        Task { await appState.refreshNotifierPluginStatus() }
    }

    /// Opens or closes `folder`. Returns why it couldn't open, for the
    /// screen to say: the tree above it still shows, so `error` doesn't.
    @discardableResult
    func toggle(_ folder: WorkspaceEntry) async -> String? {
        guard folder.isDirectory else { return nil }
        if expanded.contains(folder.path) {
            expanded.remove(folder.path)
            return nil
        }
        expanded.insert(folder.path)
        guard entries[folder.path] == nil else { return nil }
        guard !(await load(folder.path)) else { return nil }
        expanded.remove(folder.path)
        guard let message = error, let root = scope?.root, entries[root] != nil else { return nil }
        error = nil
        return message
    }

    /// The tree as rows: each folder's entries under it while it's expanded.
    func rows() -> [(entry: WorkspaceEntry, depth: Int)] {
        guard let root else { return [] }
        return flatten(root, depth: 0)
    }

    private func flatten(_ folder: String, depth: Int) -> [(entry: WorkspaceEntry, depth: Int)] {
        (entries[folder] ?? []).flatMap { entry -> [(entry: WorkspaceEntry, depth: Int)] in
            var result = [(entry: entry, depth: depth)]
            if entry.isDirectory, expanded.contains(entry.path) {
                result += flatten(entry.path, depth: depth + 1)
            }
            return result
        }
    }

    /// Whether `path` is in the open folder.
    func contains(_ path: String) -> Bool {
        guard let root else { return false }
        return AppState.workspacePath(path, isIn: root)
    }

    // MARK: - Reading

    /// Whether an answer asked at `ticket` under `owner` still belongs here.
    private func isCurrent(_ ticket: Int, _ owner: AppState.DashboardRuntimeOwner?, _ profile: String) -> Bool {
        guard ticket == generation, let appState, scope?.profile == profile else { return false }
        if let owner { return appState.ownsWorkspaceRuntime(owner) }
        return true
    }

    @discardableResult
    private func load(_ folder: String) async -> Bool {
        guard let appState, let scope else { return false }
        let ticket = generation
        let owner = appState.workspaceRuntimeOwner(far)
        // The folder's own listing is what it opens on next time; Hermes'
        // own listing (an older plugin) has no sizes or dates to keep.
        let answers = folder == scope.root ? self.answers : nil
        loading.insert(folder)
        defer { if ticket == generation { loading.remove(folder) } }
        do {
            let listed: [WorkspaceEntry]
            var cut = false
            // Whether this read says if the plugin is on for the profile:
            // its answer for the open folder, or its refusal for any folder.
            var askedPlugin = false
            var remedy: String?
            var ask = 0
            // With the plugin off for this profile, a folder in the tree
            // reads Hermes' listing straight away; the open folder asks the
            // plugin again each time, so turning it on shows on a refresh.
            if appState.supportsWorkspaceFiles(far: far), pluginOff == nil || folder == scope.root {
                pluginAsk &+= 1
                ask = pluginAsk
                do {
                    let listing = try await appState.workspaceFilesClient(profile: scope.profile, far: far)
                        .list(root: scope.root, path: folder, keptIn: answers)
                    listed = listing.entries
                    cut = listing.truncated
                    askedPlugin = folder == scope.root
                } catch let refused where DashboardTicketBridgeError.pluginOffDetail(of: refused) != nil {
                    guard isCurrent(ticket, owner, scope.profile) else { return false }
                    askedPlugin = true
                    remedy = DashboardTicketBridgeError.pluginOffDetail(of: refused)
                    // Said even when Hermes' own listing then fails too, so
                    // no change is offered on a profile that refuses them.
                    if ask == pluginAsk { markPluginOff(remedy) }
                    listed = try await appState.workspaceDirectoryEntries(at: folder, profile: scope.profile, far: far)
                }
            } else if folder == scope.root, showsKeptRoot,
                      appState.workspacePlugin(far).mayServe(WorkspaceFilesClient.capability) {
                // The kept listing waits for the plugin's word, as kept
                // Artifacts rows do: Hermes' own listing has no sizes or
                // dates, and the folder reads again once the plugin says
                // whether it serves the routes.
                return false
            } else {
                listed = try await appState.workspaceDirectoryEntries(at: folder, profile: scope.profile, far: far)
            }
            // The bridge's invalidation makes a late answer throw; this
            // re-check also covers a switch landing between that answer and
            // this resumption, so no other dashboard's listing merges in.
            guard isCurrent(ticket, owner, scope.profile) else { return false }
            if askedPlugin, ask == pluginAsk { markPluginOff(remedy) }
            entries[folder] = listed
            if cut { truncated.insert(folder) } else { truncated.remove(folder) }
            if folder == scope.root { showsKeptRoot = false }
            return true
        } catch is CancellationError {
            // A refresh replaced by the next one: that one reports.
            return false
        } catch {
            // A switch invalidates the bridge, so a listing still in flight
            // fails; that failure belongs to the dashboard switched away
            // from and isn't reported over the next.
            guard isCurrent(ticket, owner, scope.profile) else { return false }
            if folder == scope.root || entries[folder] == nil {
                self.error = UserFacingError.message(for: error)
            }
            return false
        }
    }

    /// Whether the open folder's profile has the plugin off (`remedy`) or
    /// on again (nil).
    private func markPluginOff(_ remedy: String?) {
        guard remedy != pluginOff else { return }
        pluginOff = remedy
        guard remedy != nil else { return }
        // Nothing the plugin gave for this profile still shows.
        recent = []
        search = nil
        searchError = nil
        copied = nil
    }

    private func loadRecent() async {
        guard let appState, let scope, canChange else { return }
        let ticket = generation
        let owner = appState.workspaceRuntimeOwner(far)
        guard let found = try? await appState.workspaceFilesClient(profile: scope.profile, far: far)
                .recent(root: scope.root, keptIn: answers),
              isCurrent(ticket, owner, scope.profile), pluginOff == nil else { return }
        recent = found
    }

    /// Names and lines inside files matching `query`; an empty query ends
    /// the search. Only the latest search's answer shows.
    func runSearch(_ query: String) async {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let appState, let scope, canChange, !words.isEmpty else {
            searchRequest = nil
            search = nil
            searchError = nil
            searching = false
            return
        }
        let ticket = generation
        let request = UUID()
        searchRequest = request
        let owner = appState.workspaceRuntimeOwner(far)
        searching = true
        defer { if searchRequest == request { searching = false } }
        do {
            let found = try await appState.workspaceFilesClient(profile: scope.profile, far: far).search(root: scope.root, query: words)
            guard searchRequest == request, isCurrent(ticket, owner, scope.profile) else { return }
            search = found
            searchError = nil
        } catch is CancellationError {
            return
        } catch {
            guard searchRequest == request, isCurrent(ticket, owner, scope.profile) else { return }
            search = WorkspaceSearchResult(query: words, names: [], matches: [], truncated: false)
            searchError = UserFacingError.message(for: error)
        }
    }

    // MARK: - Viewing

    /// Shows `entry`'s text. Only the latest pick's answer (or failure)
    /// shows, and it is the one that ends the loading state.
    func view(_ entry: WorkspaceEntry, line: Int? = nil) async {
        guard let appState else { return }
        let profile = scope?.profile ?? appState.workspaceProfile(far: far)
        let ticket = generation
        let owner = appState.workspaceRuntimeOwner(far)
        let request = UUID()
        previewRequest = request
        viewed = entry
        viewedLine = line
        reloadError = nil
        if let index = openFiles.firstIndex(where: { $0.path == entry.path }) {
            openFiles[index] = entry
        } else {
            openFiles.append(entry)
            while openFiles.count > Self.openFilesLimit,
                  let oldest = openFiles.firstIndex(where: { $0.path != entry.path && !keepsOpen.contains($0.path) }) {
                previews[openFiles.remove(at: oldest).path] = nil
            }
        }
        if scope?.profile == profile, let kept = previews[entry.path], kept.modified == entry.modified {
            // Read already for its tab, and unchanged since as far as its
            // folder's listing says: the entry opened carries the date its
            // save checks, so text kept from another date is read again.
            // A reply link's read of it started with the tap goes too: left
            // behind, a later open within its lifetime would take that read
            // under a date the file may have moved to since.
            takePrefetchedText(entry.path, profile: profile)?.cancel()
            preview = kept.preview
            previewError = nil
            previewLoading = false
            return
        }
        preview = nil
        previewError = nil
        previewLoading = true
        defer { if previewRequest == request { previewLoading = false } }
        let early = takePrefetchedText(entry.path, profile: profile)
        do {
            let text: WorkspaceFilePreview
            if let early {
                text = try await early.value
            } else {
                text = try await appState.readWorkspaceText(entry.path, profile: profile, far: far)
            }
            guard previewRequest == request, ticket == generation,
                  owner.map(appState.ownsWorkspaceRuntime) ?? true else { return }
            preview = text
            keepPreview(text, for: entry)
        } catch is CancellationError {
            return
        } catch {
            guard previewRequest == request, ticket == generation,
                  owner.map(appState.ownsWorkspaceRuntime) ?? true else { return }
            previewError = UserFacingError.message(for: error)
        }
    }

    /// A file a reply named, read while its folders are still listed: the
    /// text read starts with the tap instead of after the folder listings
    /// it doesn't need (issue 1964). `view` takes it up for the same file.
    /// A read left behind (its tap replaced, or the file never opened) is
    /// no use after this: a later open reads the file again.
    /// With the connection it read on, which an open takes it up only
    /// while that's still the folder's host's.
    private var prefetchedText: (path: String, profile: String, dashboard: UUID?, owner: AppState.DashboardRuntimeOwner?,
                                 at: Date, read: Task<WorkspaceFilePreview, Error>)?
    static let prefetchedTextLifetime: TimeInterval = 30

    /// The dashboard whose host the tab reads: a far chat's own.
    private var hostDashboardID: UUID? {
        guard let appState else { return nil }
        return appState.workspaceFarDashboardID(far) ?? appState.activeDashboardID
    }

    func prefetchText(_ path: String, profile: String) {
        guard let appState else { return }
        // The same file's read still under way is kept; any other one no
        // open can take up any more stops.
        if let kept = prefetchedText {
            if Self.prefetchedTextFits(
                path: kept.path, profile: kept.profile, dashboard: kept.dashboard, readAt: kept.at,
                openingPath: path, profile: profile, dashboard: hostDashboardID, now: Date()
            ) { return }
            kept.read.cancel()
        }
        let far = self.far
        prefetchedText = (path, profile, hostDashboardID, appState.workspaceRuntimeOwner(far), Date(), Task {
            try await appState.readWorkspaceText(path, profile: profile, far: far)
        })
    }

    private func takePrefetchedText(_ path: String, profile: String) -> Task<WorkspaceFilePreview, Error>? {
        guard let kept = prefetchedText else { return nil }
        prefetchedText = nil
        guard Self.prefetchedTextFits(
            path: kept.path, profile: kept.profile, dashboard: kept.dashboard, readAt: kept.at,
            openingPath: path, profile: profile, dashboard: hostDashboardID, now: Date()
        ), kept.owner.map({ appState?.ownsWorkspaceRuntime($0) ?? false }) ?? true else {
            kept.read.cancel()
            return nil
        }
        return kept.read
    }

    /// Whether a read started at `readAt` is the one an open of
    /// `openingPath` can take up: the same file, profile and dashboard,
    /// within `prefetchedTextLifetime`.
    static func prefetchedTextFits(
        path: String, profile: String, dashboard: UUID?, readAt: Date,
        openingPath: String, profile openingProfile: String, dashboard openingDashboard: UUID?, now: Date
    ) -> Bool {
        path == openingPath && profile == openingProfile && dashboard == openingDashboard
            && now.timeIntervalSince(readAt) < prefetchedTextLifetime
    }

    func closeFile() {
        previewRequest = nil
        reloadError = nil
        viewed = nil
        viewedLine = nil
        preview = nil
        previewError = nil
        previewLoading = false
    }

    /// A path a reply named, or a search match: its folders expand in the
    /// tree when it's in the open folder, and the file opens.
    func reveal(_ path: String) async -> WorkspaceEntry {
        // Split as the rest of the Folder splits: a POSIX name may hold a
        // backslash (issue 2303).
        let name = AppState.workspaceName(path)
        var entry = WorkspaceEntry(name: name.isEmpty ? path : name, path: path, isDirectory: false)
        guard let root, contains(path), path != AppState.normalizedWorkspacePath(root) else { return entry }
        var folders: [String] = []
        var folder = AppState.parentWorkspacePath(path)
        while let current = folder, contains(current), current != AppState.normalizedWorkspacePath(root) {
            folders.insert(current, at: 0)
            folder = AppState.parentWorkspacePath(current)
        }
        // Every unlisted folder on the way is read at once, not one after
        // another (issue 1964). A folder that fails stays closed, and so do
        // the ones inside it, as the walk used to stop there.
        let opening = folders.filter { !expanded.contains($0) }
        expanded.formUnion(opening)
        let reads = opening.filter { entries[$0] == nil }.map { folder in
            (folder, Task { await self.load(folder) })
        }
        var failedAt: Int?
        for (folder, read) in reads {
            let listed = await read.value
            if !listed, let index = folders.firstIndex(of: folder) {
                failedAt = min(failedAt ?? index, index)
            }
        }
        if let failedAt {
            expanded.subtract(folders[failedAt...].filter(opening.contains))
        }
        if let listed = listed(path) { entry = listed }
        return entry
    }

    /// `path` as its folder's listing has it, with its modified date.
    func listed(_ path: String) -> WorkspaceEntry? {
        guard let root else { return nil }
        guard let parent = AppState.parentWorkspacePath(path) else { return nil }
        return entries[parent == AppState.normalizedWorkspacePath(root) ? root : parent]?.first(where: { $0.path == path })
    }

    // MARK: - Changing

    /// Runs a change through the plugin and reads the folders again. A
    /// refusal is shown, and returned for the caller (a stale save); one
    /// the host gave up waiting on reads the folders again too.
    /// With `refreshing` false the caller reads them once its changes are
    /// done (an upload of several files, issue 2355).
    @discardableResult
    func change(refreshing: Bool = true, _ action: (WorkspaceFilesClient, String) async throws -> Void) async -> Error? {
        guard let appState, let scope else { return nil }
        let ticket = generation
        let owner = appState.workspaceRuntimeOwner(far)
        do {
            try await action(appState.workspaceFilesClient(profile: scope.profile, far: far), scope.root)
            guard isCurrent(ticket, owner, scope.profile) else { return nil }
            Haptics.success()
            if refreshing { await refresh(rereadingViewed: false) }
            return nil
        } catch {
            guard isCurrent(ticket, owner, scope.profile) else { return nil }
            if error is CancellationError { return error }
            // The host stopped waiting (504), but the change may still land
            // there: the folders are read again, so what shows is what the
            // host has rather than a guess to repeat (notifier issue 834).
            // A refusal changed nothing, and a stale save keeps its date.
            if refreshing, case DashboardTicketBridgeError.http(status: 504, _) = error {
                await refresh(rereadingViewed: false)
                // Another folder opened meanwhile: this failure isn't its.
                guard isCurrent(ticket, owner, scope.profile) else { return nil }
            }
            Haptics.error()
            return error
        }
    }

    /// After a refresh (a change, pull to refresh, the agent's edits): a
    /// tab, or the copied entry, whose folder was just read in full and no
    /// longer lists it goes, so it never opens a file that isn't there. A
    /// tab with unsaved changes stays; the reader moves off a tab that goes.
    private func dropGoneTabs(read: Set<String>) {
        guard let root else { return }
        let base = AppState.normalizedWorkspacePath(root)
        // Gone when a folder on its way up, just read in full, no longer
        // lists the part below it (the file, or a folder holding it).
        func gone(_ path: String) -> Bool {
            var child = path
            while let parent = AppState.parentWorkspacePath(child), contains(parent) {
                let atTop = AppState.normalizedWorkspacePath(parent) == base
                let folder = atTop ? root : parent
                if read.contains(folder), !truncated.contains(folder), let listed = entries[folder],
                   !listed.contains(where: { $0.path == child }) {
                    return true
                }
                if atTop { break }
                child = parent
            }
            return false
        }
        openFiles.removeAll { gone($0.path) && !keepsOpen.contains($0.path) }
        let open = Set(openFiles.map(\.path))
        previews = previews.filter { open.contains($0.key) }
        if let copied, gone(copied.path) { self.copied = nil }
        if let viewed, !openFiles.contains(where: { $0.path == viewed.path }) {
            if let next = openFiles.last {
                // Dropped if another folder opened, or the tab went, first.
                let ticket = generation
                Task {
                    guard ticket == generation, openFiles.contains(where: { $0.path == next.path }) else { return }
                    await view(next)
                }
            } else {
                viewedGone += 1
            }
        }
    }

    /// Takes `path`'s tab away; the sheet shows another or closes.
    func closeTab(_ path: String) {
        openFiles.removeAll { $0.path == path }
        previews[path] = nil
    }

    /// The viewed file after a save, its new date the next save checks.
    func saved(_ entry: WorkspaceEntry, text: String) {
        if let index = openFiles.firstIndex(where: { $0.path == entry.path }) { openFiles[index] = entry }
        if var kept = previews[entry.path] {
            kept.preview.text = text
            kept.preview.byteSize = text.utf8.count
            kept.modified = entry.modified
            previews[entry.path] = kept
        }
        guard viewed?.path == entry.path else { return }
        // A reload that started before the save would land older text.
        reloadTicket &+= 1
        viewed = entry
        reloadError = nil
        if var preview {
            preview.text = text
            preview.byteSize = text.utf8.count
            self.preview = preview
        }
    }

    /// Keeps `text` for `entry`'s tab, the oldest kept going past the
    /// budget. One its folder listed with no date can't be checked after a
    /// refresh, so it is kept only until then.
    private func keepPreview(_ text: WorkspaceFilePreview, for entry: WorkspaceEntry) {
        guard openFiles.contains(where: { $0.path == entry.path }), text.byteSize <= Self.keptPreviewBytes else {
            previews[entry.path] = nil
            return
        }
        previews[entry.path] = (text, entry.modified)
        let open = Set(openFiles.map(\.path))
        previews = previews.filter { open.contains($0.key) }
        var total = previews.values.reduce(0) { $0 + $1.preview.byteSize }
        for file in openFiles where total > Self.previewsByteBudget && file.path != entry.path {
            guard let dropped = previews.removeValue(forKey: file.path) else { continue }
            total -= dropped.preview.byteSize
        }
    }

    /// After a refresh: a tab's kept text stays only when its folder was
    /// just read in full and lists the file at the date it was read at.
    private func dropStalePreviews(read: Set<String>) {
        guard let root else { return }
        let base = AppState.normalizedWorkspacePath(root)
        previews = previews.filter { path, kept in
            guard let modified = kept.modified, let parent = AppState.parentWorkspacePath(path) else { return false }
            let folder = AppState.normalizedWorkspacePath(parent) == base ? root : parent
            guard read.contains(folder), !truncated.contains(folder) else { return false }
            return entries[folder]?.first(where: { $0.path == path })?.modified == modified
        }
    }

    /// The file on screen read again in place, its old text shown until the
    /// new one lands: after a refresh whose listing can't vouch for the text
    /// shown (the agent, a scheduled job or another app changed the file),
    /// and from the reader's Reload, which reads it whatever the listing
    /// says (`force`). Its folder's listing is read first, so the date a
    /// save checks is never newer than the text shown; a folder this refresh
    /// didn't read is asked on its own, outside the tree. A failure leaves
    /// the text shown: a file that's gone goes with its tab.
    func reloadViewed(read: Set<String> = [], force: Bool = false) async {
        guard let appState, let scope, let viewed, !viewed.isDirectory, !previewLoading,
              preview != nil || previewError != nil else { return }
        guard openFiles.contains(where: { $0.path == viewed.path }) else { return }
        if !force, previews[viewed.path] != nil {
            reloadError = nil
            return
        }
        // Not kept (past 2 MB), but listed just now at the date its text was
        // read at: still what the host has.
        if !force, let modified = viewed.modified, listed(viewed.path)?.modified == modified,
           let parent = AppState.parentWorkspacePath(viewed.path),
           read.contains(AppState.normalizedWorkspacePath(parent) == AppState.normalizedWorkspacePath(scope.root) ? scope.root : parent) {
            reloadError = nil
            return
        }
        let path = viewed.path
        let ticket = generation
        let owner = appState.workspaceRuntimeOwner(far)
        let request = previewRequest
        // A later reload of the same file wins over this one.
        reloadTicket &+= 1
        let reload = reloadTicket
        func current() -> Bool {
            reloadTicket == reload && previewRequest == request && self.viewed?.path == path
                && isCurrent(ticket, owner, scope.profile)
        }
        var entry = viewed
        if let parent = AppState.parentWorkspacePath(path), contains(path) {
            let base = AppState.normalizedWorkspacePath(scope.root)
            let folder = AppState.normalizedWorkspacePath(parent) == base ? scope.root : parent
            if read.contains(folder) {
                if let listed = listed(path) { entry = listed }
            } else if canChange,
                      let listing = try? await appState.workspaceFilesClient(profile: scope.profile, far: far)
                          .list(root: scope.root, path: folder, keptIn: nil),
                      let listed = listing.entries.first(where: { $0.path == path }) {
                entry = listed
            }
            guard current() else { return }
        }
        let text: WorkspaceFilePreview
        do {
            text = try await appState.readWorkspaceText(path, profile: scope.profile, far: far)
        } catch is CancellationError {
            return
        } catch {
            if current() { reloadError = UserFacingError.message(for: error) }
            return
        }
        guard current() else { return }
        reloadError = nil
        if let index = openFiles.firstIndex(where: { $0.path == path }) { openFiles[index] = entry }
        if self.viewed != entry { self.viewed = entry }
        if preview != text { preview = text }
        previewError = nil
        keepPreview(text, for: entry)
    }

    /// The file as the host has it now, after a save that failed without a
    /// refusal (issue 5372): its folder's date first, so it's never newer
    /// than the text. Nil when either can't be read, or not whole.
    func onHost(_ path: String) async -> (entry: WorkspaceEntry, text: String)? {
        guard let appState, let scope, let parent = AppState.parentWorkspacePath(path) else { return nil }
        let ticket = generation
        let far = self.far
        let owner = appState.workspaceRuntimeOwner(far)
        let base = AppState.normalizedWorkspacePath(scope.root)
        let folder = AppState.normalizedWorkspacePath(parent) == base ? scope.root : parent
        guard let listing = try? await appState.workspaceFilesClient(profile: scope.profile, far: far)
                  .list(root: scope.root, path: folder),
              let entry = listing.entries.first(where: { $0.path == path }),
              isCurrent(ticket, owner, scope.profile),
              let read = try? await appState.readWorkspaceText(path, profile: scope.profile, far: far),
              isCurrent(ticket, owner, scope.profile), !read.binary, !read.truncated else { return nil }
        return (entry, read.text)
    }

    /// Whether `path`'s text is kept for its tab. Readable for tests.
    func keepsPreview(of path: String) -> Bool { previews[path] != nil }
    /// Whether a reply link's read waits to be taken up. Readable for tests.
    var keepsPrefetchedText: Bool { prefetchedText != nil }
}
