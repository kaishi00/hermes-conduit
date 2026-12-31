import SwiftUI
import SwiftTerm

struct CodeTab: View {
    @ObservedObject var appState: AppState
    let chooseWorkspace: () -> Void
    @Environment(\.v2Shell) private var shell
    @State private var showingResume = false
    /// The host and profile the open picker was opened for: kept while a
    /// connection fence holds (`codeResumeScope` nil), so the picker can wait
    /// the fence out instead of closing or reading "Disconnected".
    @State private var pickerScope: CodeResumeScope?
    @State private var resumed: CodeResumeTarget?
    @State private var resumeVisit = UUID()
    /// Each mounted page's session reports whether it holds an End, rename or
    /// create in flight. Neither the resume nor the back button swaps the page
    /// out until it settles: replacing the session would drop the outcome of a
    /// confirmed End and its input pause.
    @State private var chatBusy = false
    @State private var resumeBusy = false
    /// The shell the resumed page's session currently shows (nil when detached
    /// or not attached yet), so re-picking a shell it no longer shows attaches it.
    @State private var resumeSelected: String?

    /// What the chat's page is made for: its session keeps one folder and one
    /// sign-in for as long as it lives, so another of either makes a new page.
    private struct PageID: Hashable {
        let workspace: CodeWorkspace
        let account: String?
    }

    private var scope: CodeResumeScope? { appState.codeResumeScope }
    private var owner: CodeResumeScope? { appState.codeResumeOwner }
    private var supported: Bool { appState.notifierPlugin.reports("terminals") }
    private var shownResumed: CodeResumeTarget? { resumed.flatMap { $0.scope == owner ? $0 : nil } }
    private var busy: Bool { chatBusy || resumeBusy }

    var body: some View {
        VStack(spacing: 0) {
            // Back is local and only needs the shown viewer (owner); the Resume
            // button and discovery need the stricter connection fence.
            if shownResumed != nil || (scope != nil && appState.isConnected && supported) {
                HStack {
                    if let resumed = shownResumed {
                        Button(AppLocalization.string("Back to Chat Terminal")) {
                            guard !busy else { return }
                            self.resumed = nil
                        }
                        .disabled(busy)
                    }
                    Spacer()
                    if scope != nil, appState.isConnected, supported {
                        Button { pickerScope = scope; showingResume = true } label: {
                            Label(AppLocalization.string("Sessions"), systemImage: "rectangle.stack")
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("code.resume")
                    }
                }
                .scaledFont(.subheadline)
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            ZStack {
                // The chat's terminal page stays mounted while a resumed
                // terminal is on screen, so its tabs, order and local
                // scrollback are there when Back returns to it.
                if let workspace = appState.codeWorkspace {
                    let visible = shownResumed == nil
                    terminal(host: DashboardCodeHost(app: appState, workspace: workspace),
                             eligible: visible, onBusy: { chatBusy = $0 })
                        .id(PageID(workspace: workspace, account: owner?.account))
                        .opacity(visible ? 1 : 0)
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                } else if shownResumed == nil {
                    noChatTerminal
                }
                if let resumed = shownResumed {
                    let eligible = resumed.scope == scope
                    ZStack {
                        terminal(host: DashboardCodeHost(app: appState, resume: resumed),
                                 resuming: resumed.shell, eligible: eligible, onBusy: { resumeBusy = $0 },
                                 onSelected: { resumeSelected = $0 })
                            .id(resumeVisit)
                            .opacity(eligible ? 1 : 0)
                            .allowsHitTesting(eligible)
                            .accessibilityHidden(!eligible)
                        if !eligible { resumeFenced }
                    }
                }
            }
        }
        .accessibilityIdentifier("code.tab")
        // Only a new dashboard, profile, account or the sign-in screen closes the picker; a connection
        // fence (scope nil, owner kept) leaves it to show "Terminal unavailable right now." and reload once it lifts.
        .onChange(of: owner) {
            resumed = nil
            showingResume = false
        }
        .sheet(isPresented: $showingResume) {
            if let pickerScope {
                CodeResumePicker(appState: appState, scope: pickerScope) { target in
                    guard !busy, appState.codeResumeScope == target.scope,
                          appState.isConnected, supported else { return }
                    if let current = resumed, current.canReuseViewer(for: target, showing: resumeSelected) {
                        resumed = target
                        showingResume = false
                        return
                    }
                    resumed = target
                    resumeVisit = UUID()
                    showingResume = false
                }
                .id(pickerScope)
            }
        }
    }

    private var noChatTerminal: some View {
        ContentUnavailableView {
            Label(AppLocalization.string("Code", table: .chat), systemImage: "terminal")
        } description: {
            Text(AppLocalization.string("Open a chat with a working folder on this dashboard."))
        } actions: {
            Button(action: chooseWorkspace) {
                Label(AppLocalization.string("New Session"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint(Text(AppLocalization.string("Open a chat with a working folder on this dashboard.")))
            .accessibilityIdentifier("code.chooseWorkspace")
        }
    }

    /// A resumed viewer the connection fence has parked: its scrollback is
    /// kept, and it resumes once the fence lifts.
    private var resumeFenced: some View {
        ContentUnavailableView {
            Label(AppLocalization.string("Terminal"), systemImage: "terminal")
        } description: {
            Text(AppLocalization.string("Terminal unavailable right now."))
        }
    }

    private func terminal(host: CodeHost, resuming shellToResume: CodeShell? = nil,
                          eligible: Bool = true, onBusy: @escaping (Bool) -> Void = { _ in },
                          onSelected: @escaping (String?) -> Void = { _ in }) -> some View {
        CodeTerminalPage(host: host, active: shell.isTabActive, eligible: eligible,
                         connected: appState.isConnected, supported: supported,
                         pending: appState.notifierPlugin.mayServe("terminals") && !supported,
                         resuming: shellToResume, onBusy: onBusy, onSelected: onSelected)
    }
}

private struct CodeResumePicker: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var status = CodeResumeDiscoveryStatus.loading
    @State private var attempt = 0
    private struct Fetch: Equatable {
        let attempt: Int
        let connected: Bool
        let mayDiscover: Bool
    }
    let scope: CodeResumeScope
    let select: (CodeResumeTarget) -> Void

    private var availability: CodeResumePickerAvailability {
        CodeResumePickerAvailability(ownsScope: appState.codeResumeOwner == scope,
                                      fencedOff: appState.codeResumeScope != scope,
                                      connected: appState.isConnected)
    }
    private var mayDiscover: Bool { availability == .ready }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(verbatim: "\(scope.baseURL) · \(scope.profile)")
                    .scaledFont(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal)
                switch availability {
                case .fenced:
                    ContentUnavailableView {
                        Label(AppLocalization.string("Terminal"), systemImage: "terminal")
                    } description: {
                        Text(AppLocalization.string("Terminal unavailable right now."))
                    }
                case .disconnected:
                    // Never the discovery status here: a drop restarts load() and leaves it loading, and
                    // reconnection restarts discovery on its own (the task's Fetch), so no Retry is offered.
                    ContentUnavailableView {
                        Label(AppLocalization.string("Disconnected"), systemImage: "terminal")
                    }
                case .ready:
                    switch status {
                    case .disconnected:
                        ContentUnavailableView {
                            Label(AppLocalization.string("Disconnected"), systemImage: "terminal")
                        } actions: {
                            Button(AppLocalization.string("Retry")) { attempt += 1 }
                                .disabled(!mayDiscover)
                        }
                    case .unavailable:
                        ContentUnavailableView(AppLocalization.string("Terminals are unavailable on this host or profile."),
                                               systemImage: "terminal")
                    case .running(let targets):
                        if targets.isEmpty {
                            ContentUnavailableView(AppLocalization.string("No Running Terminals"),
                                                   systemImage: "terminal")
                        } else {
                            List(targets) { target in
                                Button { select(target) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: target.shell.title)
                                        Text(verbatim: target.workspace.folder)
                                            .scaledFont(.caption).foregroundStyle(.secondary)
                                            .truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("code.resume.attach")
                            }
                        }
                    case .loading:
                        ProgressView()
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Resume Terminal"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(AppLocalization.string("Refresh"), systemImage: "arrow.clockwise") { attempt += 1 }
                        .disabled(!mayDiscover)
                }
            }
        }
        .task(id: Fetch(attempt: attempt, connected: appState.isConnected, mayDiscover: mayDiscover)) { await load() }
    }

    private func load() async {
        status = .loading
        guard mayDiscover else { return }
        do {
            let result = try await discoverCodeTerminals(app: appState, scope: scope)
            guard !Task.isCancelled, mayDiscover else { return }
            status = .running(result)
        } catch {
            if !Task.isCancelled, mayDiscover { status = CodeResumeDiscoveryStatus(failure: error) }
        }
    }
}

/// Snapshot what a mounted page can watch, including bridge replacements
/// that leave connectivity unchanged. A drop or return needs only one edge.
struct CodePageWatch: Equatable {
    var watching: Bool
    let connection: ObjectIdentifier?

    @MainActor
    init(host: CodeHost, eligible: Bool) {
        watching = eligible && host.current
        connection = host.connectionIdentity
    }

    func transition(from old: Self, update: (Bool) -> Void) {
        if watching != old.watching {
            update(watching)
        } else if watching, let previous = old.connection, let current = connection, previous != current {
            update(false)
            update(true)
        }
    }
}

struct CodeTerminalPage: View {
    @StateObject private var session: CodeSession
    @StateObject private var display = CodeDisplay()
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var restoreKeyboard = true
    @ScaledMetric(relativeTo: .body) private var pointSize: CGFloat = CodeDisplay.pointSize
    @State private var keyboardShown = false
    @State private var zoom = 0
    @State private var renameID: String?
    @State private var name = ""
    @State private var confirmingEnd: CodeShell?
    @State private var showCommands = false
    @State private var insertTarget: Int?
    @State private var filter = ""
    @State private var search: CodeSearch?
    private var fontSize: CGFloat { max(9, pointSize + CGFloat(zoom)) }
    let active: Bool
    private let awayFromTab: Bool
    let connected: Bool
    let supported: Bool
    private let hostWatch: CodePageWatch
    /// The plugin hasn't said yet whether it serves terminals.
    let pending: Bool
    private let mayCreate: Bool
    /// Tells the tab whether this session holds an End, rename or create in flight.
    private let onBusy: (Bool) -> Void
    /// Tells the tab which shell this page's session currently shows.
    private let onSelected: (String?) -> Void

    init(host: CodeHost, active: Bool, eligible: Bool = true, connected: Bool, supported: Bool, pending: Bool = false,
         resuming shell: CodeShell? = nil, onBusy: @escaping (Bool) -> Void = { _ in },
         onSelected: @escaping (String?) -> Void = { _ in }) {
        _session = StateObject(wrappedValue: CodeSession(host: host, resuming: shell, defaults: .standard))
        self.active = active && eligible
        // A covered folder or fenced Resume viewer is not a tab switch.
        awayFromTab = !active && eligible
        hostWatch = CodePageWatch(host: host, eligible: active && eligible && connected && supported)
        self.connected = connected
        self.supported = supported
        self.pending = pending
        mayCreate = shell == nil
        self.onBusy = onBusy
        self.onSelected = onSelected
    }

    private var watch: CodePageWatch {
        var snapshot = hostWatch
        if scene != .active { snapshot.watching = false }
        return snapshot
    }
    private var watching: Bool { watch.watching }
    private var typing: Bool { watching && session.acceptsInput }

    var body: some View {
        VStack(spacing: 0) {
            header
            if session.selected != nil && watching {
                HStack {
                    Button { filter = ""; session.showPicker() } label: {
                        Label(AppLocalization.string("Switch terminal"), systemImage: "rectangle.stack")
                    }.accessibilityIdentifier("code.switch")
                    Spacer()
                    if mayCreate { newSession }
                }
                .scaledFont(.subheadline)
                .padding(.horizontal)
                .frame(minHeight: 44)
                .disabled(session.updating || session.endPending)
            }
            if !session.tabs.isEmpty { tabStrip }
            if !connected && session.selected == nil {
                notice(AppLocalization.string("Disconnected"))
            } else if connected && pending && session.selected == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if connected && ((!supported && !pending) || session.phase == .unavailable) {
                notice(AppLocalization.string("Terminals are unavailable on this host or profile."))
            } else if session.phase == .choosing {
                picker
            } else if session.selected != nil {
                CodeTerminalSurface(view: display.view, acceptsInput: typing && search == nil, pointSize: fontSize)
                    .id(ObjectIdentifier(display.view))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .clipped()
                if typing && keyboardShown { navigationKeys }
                if session.ending || session.endPending {
                    Text(AppLocalization.string("Ending terminal…")).padding(8)
                } else if session.phase == .ended {
                    Text(AppLocalization.string("Terminal ended")).padding(8)
                } else if !connected {
                    Text(AppLocalization.string("Disconnected")).padding(8)
                } else if session.phase == .disconnected {
                    retry
                }
            } else if session.phase == .disconnected {
                Spacer()
                retry
                Spacer()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            onBusy(session.updating)
            onSelected(session.selected?.id)
            if watching { updateWatching(true) }
        }
        .onChange(of: session.updating) { _, value in onBusy(value) }
        .onChange(of: session.selected?.id) { _, id in onSelected(id) }
        .onChange(of: watch) { previous, current in
            if previous.connection != current.connection {
                display.focusedOnTabExit = nil
            } else if previous.watching && !current.watching && awayFromTab && scene == .active &&
                        connected && supported && search == nil {
                display.rememberTabFocus()
            }
            current.transition(from: previous, update: updateWatching)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { note in
            // UIKit can resign the terminal before the scene-phase change parks it.
            guard let owner = note.object as? UIWindowScene else { return }
            display.rememberFocus(in: owner, typing: typing)
        }
        .onChange(of: typing) { _, value in
            if value {
                if display.takePausedFocus() || restoreKeyboard { display.focus() }
            } else {
                if scene == .active { display.focusedOnPause = nil }
                display.cancelPaste()
                _ = display.view.resignFirstResponder()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardShown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardShown = false
        }
        .sheet(isPresented: $showCommands, onDismiss: { if restoreKeyboard && typing { display.focus() } }) {
            CodeCommandSheet(session: session, target: insertTarget) { command, target in
                session.insert(command, target: target, bracketed: display.view.getTerminal().bracketedPasteMode)
            }.privacySensitive()
        }
        .sheet(item: $search, onDismiss: { if restoreKeyboard && typing { display.focus() } }) { snapshot in
            CodeSearchSheet(snapshot: snapshot, size: fontSize).privacySensitive()
        }
        .alert(AppLocalization.string("Rename tab"), isPresented: presenting($renameID), presenting: renameID) { id in
            TextField(AppLocalization.string("Tab name"), text: $name)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("code.name")
            Button(AppLocalization.string("Save")) { session.rename(id, to: name) }
                .disabled(CodeShell.validTitle(name) == nil)
            Button(AppLocalization.string("Reset name")) { session.rename(id, to: session.host.workspace.defaultTitle) }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { _ in Text(AppLocalization.string("This name is shared with other clients.")) }
        // A confirmation popover can omit the Cancel button on iPad and iOS 26.
        // Keep an explicit, accessible way out beside this destructive action.
        .alert(AppLocalization.string("End terminal?"), isPresented: presenting($confirmingEnd), presenting: confirmingEnd) { row in
            Button(AppLocalization.string("End terminal"), role: .destructive) { session.end(row.id) }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { row in
            Text(verbatim: row.title + "\n" + AppLocalization.string("This stops the shell and its running commands. Close the tab to leave it running."))
        }
        .alert(item: $session.actionError) { error in
            Alert(title: Text(error == .rename ? AppLocalization.string("Could not rename terminal.")
                                               : AppLocalization.string("Could not end terminal.")))
        }
        .alert(AppLocalization.string("Paste multiple lines?"), isPresented: $display.confirmPaste) {
            Button(AppLocalization.string("Paste")) { if typing { display.sendPaste() } }
            Button(AppLocalization.string("Cancel"), role: .cancel) { display.cancelPaste() }
        }
        .alert(AppLocalization.string("Paste exceeds 16 KiB."), isPresented: $display.tooLarge) {}
        .onDisappear {
            onBusy(false)
            onSelected(nil)
            display.focusedOnPause = nil
            display.focusedOnTabExit = nil
            resign()
            session.activate(false)
        }
        .privacySensitive()
    }

    private func updateWatching(_ visible: Bool) {
        if visible {
            guard session.host.current else { return }
            display.bind(session)
            // The retained contents need a paint even when the view comes
            // back at identical bounds and the server has no new output.
            display.view.setNeedsLayout()
            display.view.setNeedsDisplay()
        } else {
            if scene == .active || !hostWatch.watching { display.focusedOnPause = nil }
            resign()
            showCommands = false
            search = nil
            renameID = nil
            confirmingEnd = nil
            display.cancelPaste()
        }
        session.activate(visible)
    }

    private func presenting<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func resign() {
        if session.phase == .live { restoreKeyboard = display.view.isFirstResponder }
        _ = display.view.resignFirstResponder()
    }

    private var header: some View {
        let workspace = session.host.workspace
        return HStack(spacing: 8) {
            Image(systemName: "terminal")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(workspace.baseURL) · \(workspace.profile)")
                    .scaledFont(.caption).foregroundStyle(.secondary)
                    .truncationMode(.middle)
                Text(verbatim: workspace.folder)
                    .scaledFont(.footnote.monospaced().weight(.medium))
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .modifier(CodeHeaderHint(title: session.selected?.title))
            .frame(maxWidth: .infinity, alignment: .leading)
            if session.selected != nil {
                if typing {
                    Button {
                        if display.view.isFirstResponder { _ = display.view.resignFirstResponder() }
                        else { display.focus() }
                    } label: {
                        Image(systemName: "keyboard").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(Text(AppLocalization.string("Keyboard")))
                } else if session.phase == .connecting || (active && connected && supported && !hostWatch.watching) {
                    ProgressView()
                        .accessibilityLabel(AppLocalization.string("Connecting…"))
                }
                Button { display.page(up: true) } label: {
                    Image(systemName: "chevron.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(AppLocalization.string("Page up")))
                .accessibilityIdentifier("code.pageUp")
                Button { display.page(up: false) } label: {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(AppLocalization.string("Page down")))
                .accessibilityIdentifier("code.pageDown")
                if let row = session.selected { actions(row) }
            } else if session.phase == .choosing {
                Button { session.resume() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(AppLocalization.string("Refresh")))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 52)
    }

    private var tabStrip: some View {
        ScrollViewReader { scroll in
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(session.tabs) { row in
                            let current = session.selected?.id == row.id
                            Button {
                                if !current { restoreKeyboard = true; session.switchTab(row.id) }
                            } label: {
                                HStack(spacing: 5) {
                                    if current { Image(systemName: "terminal.fill") }
                                    Text(verbatim: row.title).lineLimit(1).truncationMode(.middle)
                                }
                                .scaledFont(.subheadline.weight(current ? .semibold : .regular))
                                .padding(.horizontal, 12).frame(maxWidth: 200, minHeight: 34)
                                .background(current ? Color.accentColor.opacity(0.17) : Color.secondary.opacity(0.08), in: Capsule())
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .disabled(!watching || session.updating)
                            .accessibilityAddTraits(current ? .isSelected : [])
                            .accessibilityIdentifier("code.tab.item")
                            .contextMenu { tabOperations(row) }
                            .id(row.id)
                        }
                    }.padding(.horizontal, 8)
                }
                .accessibilityLabel(Text(AppLocalization.string("Terminal tabs")))
                .onChange(of: session.selected?.id, initial: true) { _, id in
                    if let id { scroll.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    @ViewBuilder private func tabOperations(_ row: CodeShell) -> some View {
        if row.id == session.selected?.id && typing && !session.updating {
            Button {
                name = row.title
                renameID = row.id
            } label: { Label(AppLocalization.string("Rename tab"), systemImage: "pencil") }
            .accessibilityIdentifier("code.rename")
        }
        if session.tabs.count > 1 {
            Button { session.moveTab(row.id, by: -1) } label: {
                Label(AppLocalization.string("Move left"), systemImage: "arrow.left")
            }.disabled(session.tabs.first?.id == row.id)
            Button { session.moveTab(row.id, by: 1) } label: {
                Label(AppLocalization.string("Move right"), systemImage: "arrow.right")
            }.disabled(session.tabs.last?.id == row.id)
        }
    }

    private func actions(_ row: CodeShell) -> some View {
        Menu {
            tabOperations(row)
            commandsButton
            if typing && !session.updating { shortcuts(row) }
            Section {
                Button {
                    resign()
                    search = CodeSearch(terminal: display.view.getTerminal())
                } label: { Label(AppLocalization.string("Find in scrollback"), systemImage: "magnifyingglass") }
                .accessibilityIdentifier("code.find")
                Button { display.view.jumpToLatestOutput() } label: {
                    Label(AppLocalization.string("Jump to bottom"), systemImage: "arrow.down.to.line")
                }
                Button {
                    if let text = display.view.getSelection(), !text.isEmpty {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                    }
                } label: { Label(AppLocalization.string("Copy selection"), systemImage: "doc.on.doc") }
                Button { if typing { display.requestPaste(UIPasteboard.general.string) } } label: {
                    Label(AppLocalization.string("Paste"), systemImage: "doc.on.clipboard")
                }.disabled(!typing)
            }
            Section {
                Button { zoom -= 1 } label: {
                    Label(AppLocalization.string("Smaller text"), systemImage: "textformat.size.smaller")
                }.disabled(zoom <= -4)
                Button { zoom += 1 } label: {
                    Label(AppLocalization.string("Larger text"), systemImage: "textformat.size.larger")
                }.disabled(zoom >= 12)
                Button { zoom = 0 } label: {
                    Label(AppLocalization.string("Reset text size"), systemImage: "arrow.counterclockwise")
                }.disabled(zoom == 0)
            }
            Section {
                Button { session.detach(); restoreKeyboard = true } label: {
                    Label(AppLocalization.string("Close tab"), systemImage: "xmark.rectangle")
                    if session.phase != .ended { Text(AppLocalization.string("Shell keeps running")) }
                }.accessibilityIdentifier("code.detach")
                if typing && !session.updating {
                    Button(role: .destructive) { confirmingEnd = row } label: {
                        Label(AppLocalization.string("End terminal"), systemImage: "stop.circle")
                    }.accessibilityIdentifier("code.end")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
        }
        .disabled(session.ending)
        .accessibilityLabel(Text(AppLocalization.string("Terminal actions")))
        .accessibilityIdentifier("code.actions")
    }

    private var navigationKeys: some View {
        HStack(spacing: 0) {
            navigationKey(AppLocalization.string("Line start"), display.lineKey(home: true))
            navigationKey(AppLocalization.string("Line end"), display.lineKey(home: false))
            Button { _ = display.view.resignFirstResponder() } label: {
                Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
            }.accessibilityLabel(Text(AppLocalization.string("Keyboard")))
        }.background(.bar)
    }

    private func navigationKey(_ title: String, _ text: @autoclosure @escaping () -> String) -> some View {
        Button {
            if typing && display.view.isFirstResponder { session.input(text()) }
        } label: {
            Text(verbatim: title).scaledFont(.footnote).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private var commandsButton: some View {
        Button {
            resign()
            insertTarget = session.insertionTarget
            showCommands = true
        } label: {
            Label(AppLocalization.string("Command shortcuts"), systemImage: "command")
        }.accessibilityIdentifier("code.commands")
    }

    /// A pinned, hidden or forgotten terminal eases to its new group.
    private func eased(_ change: () -> Void) {
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion), change)
    }

    @ViewBuilder private func shortcuts(_ row: CodeShell) -> some View {
        if !session.hidden(row) {
            Button { eased { session.togglePin(row) } } label: {
                if session.pinned(row) { Label(AppLocalization.string("Unpin terminal"), systemImage: "pin.slash") }
                else { Label(AppLocalization.string("Pin terminal"), systemImage: "pin") }
            }
        }
        Button { eased { session.toggleHidden(row) } } label: {
            if session.hidden(row) { Label(AppLocalization.string("Restore terminal"), systemImage: "eye") }
            else { Label(AppLocalization.string("Hide terminal"), systemImage: "eye.slash") }
        }
        if session.pinned(row) || session.recent(row) || session.hidden(row) {
            Button { eased { session.forget(row) } } label: {
                Label(AppLocalization.string("Forget shortcut"), systemImage: "minus.circle")
            }
        }
    }

    @ViewBuilder private func group(_ title: String, _ rows: [CodeShell]) -> some View {
        let filtered = rows.filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
        if !filtered.isEmpty {
            Section {
                ForEach(filtered) { row in
                    HStack {
                        if session.hidden(row) {
                            Label(row.title, systemImage: "eye.slash")
                        } else {
                            Button { filter = ""; session.choose(row) } label: {
                                Label(row.title, systemImage: session.pinned(row) ? "pin.fill" : "terminal")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("code.attach")
                        }
                        Spacer()
                        Menu { shortcuts(row) } label: {
                            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(Text(AppLocalization.string("Terminal actions")))
                        .accessibilityHint(Text(verbatim: row.title))
                        .accessibilityIdentifier("code.manage")
                    }
                }
            } header: { Text(verbatim: title) }
        }
    }

    private var newSession: some View {
        Button {
            filter = ""
            restoreKeyboard = true
            session.newTerminal()
        } label: {
            Label(AppLocalization.string("New Session"), systemImage: "plus")
        }
        .disabled(!watching || session.updating)
        .accessibilityHint(Text(AppLocalization.string("New Terminal")))
        .accessibilityIdentifier("code.new")
    }

    private var picker: some View {
        let visible = session.shells.filter { !session.hidden($0) }
        let recent = session.recentShells
        return List {
            Section {
                if let last = recent.first, watching, !showCommands, filter.isEmpty {
                    Button { session.choose(last) } label: {
                        VStack(alignment: .leading) {
                            Label(AppLocalization.string("Resume last terminal"), systemImage: "play.fill")
                            Text(verbatim: last.title).scaledFont(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .accessibilityIdentifier("code.resume.last")
                }
                if mayCreate { newSession }
                if session.missingSessions {
                    Text(AppLocalization.string("Some sessions ended on the host. Open a new session to reconnect with tmux or Claude."))
                        .foregroundStyle(.secondary)
                } else if session.shells.isEmpty {
                    Label(AppLocalization.string("No Running Terminals"), systemImage: "terminal")
                        .foregroundStyle(.secondary)
                }
                commandsButton
            }
            TextField(AppLocalization.string("Search terminals"), text: $filter)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            group(AppLocalization.string("Pinned"), visible.filter(session.pinned))
            group(AppLocalization.string("Recent"), recent.filter { !session.pinned($0) })
            group(AppLocalization.string("Other terminals"), visible.filter { !session.pinned($0) && !session.recent($0) })
            group(AppLocalization.string("Hidden terminals"), session.shells.filter(session.hidden))
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private var retry: some View {
        HStack {
            Text(AppLocalization.string("Disconnected"))
            Button(AppLocalization.string("Reconnect")) { session.resume() }
                .buttonStyle(.bordered)
        }
        .padding(.vertical, 6)
    }

    private func notice(_ message: String) -> some View {
        ContentUnavailableView {
            Label(AppLocalization.string("Terminal"), systemImage: "terminal")
        } description: {
            Text(verbatim: message)
        }
    }
}

/// Keep the terminal emulator and its scrollback alive across tab changes.
/// SwiftTerm supplies hardware key handling and Esc, Ctrl, Tab and arrows
/// on the phone keyboard. Host escape sequences must not open URLs, change
/// the clipboard, or change Conduit's workspace.
@MainActor
final class CodeDisplay: ObservableObject, @preconcurrency TerminalViewDelegate {
    /// The terminal's text size before Dynamic Type scales it.
    nonisolated static let pointSize: CGFloat = 13
    @Published private(set) var view = CodeTerminalView.fresh(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
    private weak var session: CodeSession?
    private var buffers: [String: CodeTerminalView] = [:]
    private var displayedID: String?
    fileprivate weak var focusedOnPause: CodeTerminalView?
    fileprivate weak var focusedOnTabExit: CodeTerminalView?
    @Published var confirmPaste = false
    @Published var tooLarge = false
    private var pendingPaste: String?

    func requestPaste(_ text: String?) {
        guard let text, view.acceptsInput, session?.phase == .live else { return }
        guard text.utf8.count <= CodeCursor.maxInputBytes else { tooLarge = true; return }
        if text.rangeOfCharacter(from: .newlines) != nil {
            pendingPaste = text
            confirmPaste = true
        } else {
            session?.paste(text, bracketed: view.getTerminal().bracketedPasteMode)
        }
    }

    func sendPaste() {
        defer { cancelPaste() }
        guard let text = pendingPaste, session?.phase == .live else { return }
        session?.paste(text, bracketed: view.getTerminal().bracketedPasteMode)
    }

    func cancelPaste() { pendingPaste = nil; confirmPaste = false }

    func lineKey(home: Bool) -> String {
        let application = view.getTerminal().applicationCursor
        let bytes = home
            ? (application ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
            : (application ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Page the terminal as desktop's buttons do: local scrollback in the
    /// normal buffer, without terminal input, or Page Up/Down to a live
    /// full-screen program that owns its own viewport.
    func page(up: Bool) {
        let terminal = view.getTerminal()
        if terminal.isCurrentBufferAlternate {
            guard view.acceptsInput, session?.acceptsInput == true else { return }
            session?.input(up ? "\u{1b}[5~" : "\u{1b}[6~")
        } else {
            view.pageScrollback(up: up)
        }
    }

    private func show(_ id: String?, session: CodeSession) {
        guard displayedID != id else { return }
        focusedOnPause = nil
        focusedOnTabExit = nil
        cancelPaste()
        if displayedID == nil, let id, buffers[id] == nil {
            displayedID = id
            return
        }
        if let displayedID {
            view.acceptsInput = false
            view.terminalDelegate = nil
            buffers[displayedID] = view
        } else { view.retire() }
        displayedID = id
        view = id.flatMap { buffers.removeValue(forKey: $0) } ?? CodeTerminalView.fresh(frame: view.frame)
        bind(session)
    }

    // A tab change only detaches the socket. A new workspace discards
    // the owner and must also stop SwiftTerm's display link.
    isolated deinit {
        view.retire()
        for buffer in buffers.values { buffer.retire() }
    }

    func bind(_ session: CodeSession) {
        guard self.session !== session || view.terminalDelegate == nil else { return }
        if self.session !== session { focusedOnTabExit = nil }
        self.session = session
        session.showBuffer = { [weak self, weak session] id in
            if let session { self?.show(id, session: session) }
        }
        session.discardBuffer = { [weak self] id in self?.buffers.removeValue(forKey: id)?.retire() }
        view.terminalDelegate = self
        // The surface sets the requested size only when it changes. Even
        // reassigning an identical font soft-resets SwiftTerm's input modes.
        view.allowMouseReporting = false
        view.onPaste = { [weak self, weak view] text, _ in
            guard let self, self.view === view else { return }
            self.requestPaste(text)
        }
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.keyboardAppearance = .dark
        view.accessibilityIdentifier = "code.terminal"
        session.draw = { [weak self] bytes in self?.view.feedOutput(bytes) }
        let terminal = view.getTerminal()
        session.resize(columns: terminal.cols, rows: terminal.rows)
    }

    func reset(_ session: CodeSession) {
        view.retire()
        view = CodeTerminalView.fresh(frame: view.frame)
        bind(session)
    }

    func rememberFocus(in scene: UIWindowScene, typing: Bool) {
        guard scene === view.window?.windowScene else { return }
        focusedOnPause = typing && view.isFirstResponder ? view : nil
    }

    func rememberTabFocus() {
        focusedOnTabExit = nil
        guard let session, session.acceptsInput, session.host.current,
              let displayedID, displayedID == session.selected?.id,
              view.focusedBeforeInputPause || view.isFirstResponder else { return }
        focusedOnTabExit = view
    }

    func takePausedFocus() -> Bool {
        defer {
            focusedOnPause = nil
            focusedOnTabExit = nil
        }
        return focusedOnPause === view ||
            (focusedOnTabExit === view && session?.host.current == true && session?.acceptsInput == true)
    }

    func focus() {
        Task { @MainActor [weak self, weak target = view] in
            guard let self, self.view === target, self.session?.acceptsInput == true,
                  self.session?.host.current == true, self.view.window != nil, self.view.acceptsInput else { return }
            _ = self.view.becomeFirstResponder()
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard source === view, let text = String(bytes: data, encoding: .utf8) else { return }
        session?.input(text)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if source === view { session?.resize(columns: newCols, rows: newRows) }
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func bell(source: TerminalView) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

final class CodeTerminalView: TerminalView {
    /// The representation waiting for this terminal while another still
    /// shows it (`CodeTerminalSurface.Mount`).
    fileprivate weak var waitingMount: CodeTerminalSurface.Mount?

    static func fresh(frame: CGRect) -> CodeTerminalView {
        let view = CodeTerminalView(frame: frame)
        view.font = .monospacedSystemFont(ofSize: CodeDisplay.pointSize, weight: .regular)
        return view
    }

    func updatePointSize(_ size: CGFloat) {
        guard font.pointSize != size else { return }
        let terminal = getTerminal()
        let applicationCursor = terminal.applicationCursor
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        terminal.applicationCursor = applicationCursor
    }

    private var holdingScrollbackDuringOutput = false
    private weak var trackedNormalBuffer: Buffer?
    private var oldestNormalRow = 0

    private var latestOutputOffset: CGFloat {
        max(0, contentSize.height - bounds.height)
    }

    /// Move the visible scrollback one page, as a drag would, keeping the
    /// terminal's logical position untouched so no input or mouse report goes out.
    func pageScrollback(up: Bool) {
        guard !getTerminal().isCurrentBufferAlternate else { return }
        let page = max(bounds.height, 1)
        let limit = latestOutputOffset
        let target = up ? max(0, contentOffset.y - page) : min(limit, contentOffset.y + page)
        setContentOffset(CGPoint(x: 0, y: target), animated: false)
    }

    // SwiftTerm uses UIKit's contentOffset to render the scrollback. Its
    // terminal updates also assign a bottom offset on each output line, even
    // after the user has dragged elsewhere. Ignore just those synchronous
    // output writes so UIKit can keep the user's offset and momentum.
    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            if holdingScrollbackDuringOutput, !getTerminal().isCurrentBufferAlternate,
               super.contentOffset.y <= latestOutputOffset { return }
            super.contentOffset = newValue
        }
    }

    override func bufferActivated(source terminal: Terminal) {
        // SwiftTerm resizes and restores the active buffer's scroll view.
        // A single feed can enter and leave the alternate screen.
        holdingScrollbackDuringOutput = false
        super.bufferActivated(source: terminal)
    }

    override func scrolled(source terminal: Terminal, yDisp: Int) {
        if !terminal.isCurrentBufferAlternate {
            if trackedNormalBuffer !== terminal.buffer
                || (oldestNormalRow > 0 && terminal.getScrollInvariantLine(row: 0) != nil) {
                // A hard reset replaces the buffer; clearing scrollback
                // restarts its absolute row numbering in the same buffer.
                trackedNormalBuffer = terminal.buffer
                oldestNormalRow = 0
                holdingScrollbackDuringOutput = false
            }
            // Each normal scroll callback can evict at most one oldest row.
            if terminal.getScrollInvariantLine(row: oldestNormalRow) == nil,
               terminal.getScrollInvariantLine(row: oldestNormalRow + 1) != nil {
                oldestNormalRow += 1
            }
        }
        super.scrolled(source: terminal, yDisp: yDisp)
    }

    func feedOutput(_ bytes: Data) {
        let terminal = getTerminal()
        let oldFirstRow = oldestNormalRow
        holdingScrollbackDuringOutput = !terminal.isCurrentBufferAlternate
            && latestOutputOffset > 0
            && contentOffset.y < latestOutputOffset - 1
        feed(byteArray: Array(bytes)[...])
        let evictedRows = holdingScrollbackDuringOutput ? oldestNormalRow - oldFirstRow : 0
        holdingScrollbackDuringOutput = false

        if evictedRows > 0 {
            // The viewport's pixel extent is unchanged at history capacity,
            // but the same text now sits closer to its first retained row.
            let rowHeight = getOptimalFrameSize().height / CGFloat(terminal.rows)
            var offset = contentOffset
            offset.y = max(0, offset.y - CGFloat(evictedRows) * rowHeight)
            setContentOffset(offset, animated: false)
        }
    }

    func jumpToLatestOutput() {
        // UIKit gestures don't update SwiftTerm's logical yDisp. Drive the
        // visible scroll view even when SwiftTerm thinks it is at the bottom.
        guard !getTerminal().isCurrentBufferAlternate else { return }
        setContentOffset(CGPoint(x: 0, y: latestOutputOffset), animated: false)
    }

    var onPaste: ((String, Bool) -> Void)?

    // Keep the scroll view and selection gestures usable with a closed socket.
    fileprivate private(set) var focusedBeforeInputPause = false
    var acceptsInput = false {
        didSet {
            // SwiftUI can update the surface before the page observes the tab change.
            if oldValue != acceptsInput { focusedBeforeInputPause = !acceptsInput && isFirstResponder }
            if !acceptsInput {
                allowMouseReporting = false
                if isFirstResponder { _ = resignFirstResponder() }
            }
        }
    }

    override var canBecomeFirstResponder: Bool { acceptsInput && super.canBecomeFirstResponder }

    override func paste(_ sender: Any?) {
        guard acceptsInput, isFirstResponder, let text = UIPasteboard.general.string else { return }
        onPaste?(text, getTerminal().bracketedPasteMode)
    }

    override func mouseModeChanged(source: Terminal) {
        // Keep the scroll view's pan gesture. The text socket cannot carry
        // arbitrary X10 coordinates, and SwiftTerm keeps the encoding private.
        allowMouseReporting = false
    }

    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // SwiftTerm's accessory can re-enable mouse reporting. Suppress the
        // whole legacy report family, including coordinates below column 95.
        // This callback is for terminal responses, separate from typed text.
        if data.starts(with: [0x1b, 0x5b, 0x4d]) || data.starts(with: [0x9b, 0x4d]) {
            allowMouseReporting = false
            return
        }
        super.send(source: source, data: data)
    }

    func retire() {
        acceptsInput = false
        onPaste = nil
        terminalDelegate = nil
        updateUiClosed()
    }
}

struct CodeTerminalSurface: UIViewRepresentable {
    let view: CodeTerminalView
    let acceptsInput: Bool
    let pointSize: CGFloat

    // SwiftUI may make a second representation while switching scenes.
    // A temporary representation must not take the terminal from a live one.
    final class Mount: UIView {
        var terminal: CodeTerminalView?
        /// What SwiftUI last asked of this representation, applied while it
        /// holds the terminal.
        var acceptsInput = false
        var pointSize: CGFloat?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfNeeded()
            // Leaving the screen, the one that waited for it takes it, once
            // this one's own removal is over.
            if window == nil, let next = terminal?.waitingMount, next !== self {
                Task { @MainActor [weak next] in next?.installIfNeeded() }
            }
        }

        func installIfNeeded() {
            guard let terminal else { return }
            guard window != nil, terminal.superview !== self else { return }
            guard terminal.window == nil else {
                terminal.waitingMount = self
                return
            }
            if terminal.waitingMount === self { terminal.waitingMount = nil }
            terminal.frame = bounds
            terminal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(terminal)
            applySettings()
        }

        func applySettings() {
            guard let terminal, let pointSize, terminal.superview === self || terminal.window == nil else { return }
            terminal.updatePointSize(pointSize)
            terminal.acceptsInput = acceptsInput
        }
    }

    func makeUIView(context: Context) -> Mount {
        let mount = Mount(frame: view.bounds)
        mount.terminal = view
        return mount
    }

    func updateUIView(_ mount: Mount, context: Context) {
        mount.pointSize = pointSize
        mount.acceptsInput = acceptsInput
        mount.installIfNeeded()
        mount.applySettings()
    }
}

/// Names the attached terminal to VoiceOver, and nothing when none is.
private struct CodeHeaderHint: ViewModifier {
    let title: String?
    func body(content: Content) -> some View {
        if let title, !title.isEmpty { content.accessibilityHint(Text(verbatim: title)) } else { content }
    }
}

/// Search a fixed copy so live output cannot move the selected match.
struct CodeSearch: Identifiable {
    let id = UUID()
    let text: String

    init(data: Data) { text = String(decoding: data, as: UTF8.self) }

    init(terminal: Terminal) {
        // SwiftTerm clamps the final position to the active buffer. Its
        // selection exporter preserves hard breaks and joins soft wraps.
        text = terminal.getText(start: Position(col: 0, row: 0),
                                end: Position(col: terminal.cols, row: Int.max))
    }

    func matches(_ query: String) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let source = text as NSString
        var result: [NSRange] = []
        var start = 0
        while start < source.length {
            let match = source.range(of: query, options: [.caseInsensitive, .literal],
                                     range: NSRange(location: start, length: source.length - start))
            guard match.location != NSNotFound, match.length > 0 else { break }
            result.append(match)
            start = NSMaxRange(match)
        }
        return result
    }
}

private struct CodeSearchSheet: View {
    let snapshot: CodeSearch
    let size: CGFloat
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var ranges: [NSRange] = []
    @State private var index = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    TextField(AppLocalization.string("Find in scrollback"), text: $query)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .focused($focused).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("code.query")
                        .onSubmit { step(1) }
                    if !ranges.isEmpty {
                        Text(verbatim: "\(index + 1)/\(ranges.count)").monospacedDigit()
                            .accessibilityIdentifier("code.matches")
                    }
                    Button { step(-1) } label: { Image(systemName: "chevron.up").frame(width: 44, height: 44) }
                        .accessibilityLabel(Text(AppLocalization.string("Previous match")))
                        .disabled(ranges.isEmpty)
                    Button { step(1) } label: { Image(systemName: "chevron.down").frame(width: 44, height: 44) }
                        .accessibilityLabel(Text(AppLocalization.string("Next match")))
                        .disabled(ranges.isEmpty)
                }.padding(.horizontal)
                if !query.isEmpty && ranges.isEmpty { Text(AppLocalization.string("No matches")).padding(6) }
                CodeTranscript(text: snapshot.text, size: size, match: ranges.indices.contains(index) ? ranges[index] : nil)
            }
            .navigationTitle(AppLocalization.string("Find in scrollback"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(AppLocalization.string("Done")) { dismiss() } }
            .onAppear { focused = true }
            .onChange(of: query) { _, value in
                ranges = snapshot.matches(value)
                index = max(0, ranges.count - 1)
            }
        }
    }

    private func step(_ delta: Int) {
        guard !ranges.isEmpty else { return }
        index = (index + ranges.count + delta) % ranges.count
    }
}

private struct CodeTranscript: UIViewRepresentable {
    let text: String
    let size: CGFloat
    let match: NSRange?

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.backgroundColor = .black
        view.textColor = .white
        view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let storage = view.textStorage
        storage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: storage.length))
        if let match {
            storage.addAttribute(.backgroundColor, value: UIColor.systemIndigo, range: match)
            view.scrollRangeToVisible(match)
        }
    }
}

private struct CodeCommandSheet: View {
    @ObservedObject var session: CodeSession
    let target: Int?
    let insert: (CodeCommand, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saved: [CodeCommand] = []
    @State private var draft: CodeCommand?
    @State private var query = ""
    @State private var failed = false
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List {
                if loaded {
                    Button { draft = CodeCommand() } label: {
                        Label(AppLocalization.string("Add shortcut"), systemImage: "plus")
                    }
                }
                ForEach((saved + CodeCommand.presets.filter { preset in !saved.contains { $0.text == preset.text } }).filter(matches)) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: item.name).scaledFont(.headline)
                        if item.name != item.text { Text(verbatim: item.text).scaledFont(.body.monospaced()) }
                        HStack {
                            Button(AppLocalization.string("Copy")) {
                                UIPasteboard.general.setItems([["public.utf8-plain-text": item.text]], options: [.localOnly: true])
                                dismiss()
                            }
                            if let target, session.insertionTarget == target {
                                Button(AppLocalization.string("Insert")) { insert(item, target); dismiss() }
                            }
                            Spacer()
                            if saved.contains(item) {
                                Button { draft = item } label: {
                                    Image(systemName: "pencil").frame(width: 44, height: 44)
                                }.accessibilityLabel(Text(AppLocalization.string("Edit shortcut")))
                            }
                        }.buttonStyle(.bordered)
                    }
                }
            }
            .searchable(text: $query, prompt: AppLocalization.string("Search shortcuts"))
            .navigationTitle(AppLocalization.string("Command shortcuts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(AppLocalization.string("Done")) { dismiss() } }
        }
        .onAppear {
            do { saved = try session.host.readCommands(); loaded = true } catch { failed = true }
        }
        .sheet(item: $draft) { item in
            CodeCommandEditor(initial: item, existing: saved.contains(item)) { value in
                var next = saved
                if let index = next.firstIndex(where: { $0.id == item.id }) { next.remove(at: index) }
                if let value { next.insert(value, at: 0) }
                try session.host.saveCommands(next)
                saved = next
                draft = nil
            }
        }
        .alert(AppLocalization.string("Couldn’t save shortcuts."), isPresented: $failed) {}
    }

    private func matches(_ item: CodeCommand) -> Bool {
        query.isEmpty || item.name.localizedCaseInsensitiveContains(query) || item.text.localizedCaseInsensitiveContains(query)
    }
}

private struct CodeCommandEditor: View {
    @State private var item: CodeCommand
    let existing: Bool
    let save: (CodeCommand?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    @State private var deleting = false

    init(initial: CodeCommand, existing: Bool, save: @escaping (CodeCommand?) throws -> Void) {
        _item = State(initialValue: initial)
        self.existing = existing
        self.save = save
    }

    private func commit(_ value: CodeCommand?) {
        do { try save(value) } catch { failed = true }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(AppLocalization.string("Command name"), text: $item.name)
                    TextField(AppLocalization.string("Command"), text: $item.text, axis: .vertical)
                        .scaledFont(.body.monospaced()).textInputAutocapitalization(.never)
                    if !item.text.isEmpty && !CodeCommand(name: "x", text: item.text).valid {
                        Text(AppLocalization.string("Use one line without control characters."))
                    }
                } footer: {
                    Text(AppLocalization.string("Never save passwords or tokens. Insert adds text without pressing Return."))
                }
                if existing {
                    Button(AppLocalization.string("Delete"), role: .destructive) { deleting = true }
                }
            }
            .autocorrectionDisabled()
            .navigationTitle(existing ? AppLocalization.string("Edit shortcut") : AppLocalization.string("Add shortcut"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(AppLocalization.string("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Save")) { commit(item) }.disabled(!item.valid)
                }
            }
            .confirmationDialog(item.name, isPresented: $deleting) {
                Button(AppLocalization.string("Delete"), role: .destructive) { commit(nil) }
            }
            .alert(AppLocalization.string("Couldn’t save shortcuts."), isPresented: $failed) {}
        }.privacySensitive()
    }
}
