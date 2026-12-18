import SwiftUI
import SwiftTerm

struct CodeTab: View {
    @ObservedObject var appState: AppState
    @Environment(\.v2Shell) private var shell

    var body: some View {
        Group {
            if let workspace = appState.codeWorkspace {
                CodeTerminalPage(host: DashboardCodeHost(app: appState, workspace: workspace),
                                 active: shell.isTabActive, connected: appState.isConnected,
                                 supported: appState.notifierPlugin.reports("terminals"),
                                 pending: appState.notifierPlugin.mayServe("terminals")
                                     && !appState.notifierPlugin.reports("terminals"))
                    .id(workspace)
            } else {
                ContentUnavailableView {
                    Label(AppLocalization.string("Code", table: .chat), systemImage: "terminal")
                } description: {
                    Text(AppLocalization.string("Open a chat with a working folder on this dashboard."))
                }
            }
        }
        .accessibilityIdentifier("code.tab")
    }
}

struct CodeTerminalPage: View {
    @StateObject private var session: CodeSession
    @StateObject private var display = CodeDisplay()
    @Environment(\.scenePhase) private var scene
    @State private var restoreKeyboard = true
    @ScaledMetric(relativeTo: .body) private var pointSize: CGFloat = CodeDisplay.pointSize
    let active: Bool
    let connected: Bool
    let supported: Bool
    /// The plugin hasn't said yet whether it serves terminals.
    let pending: Bool

    init(host: CodeHost, active: Bool, connected: Bool, supported: Bool, pending: Bool = false) {
        _session = StateObject(wrappedValue: CodeSession(host: host))
        self.active = active
        self.connected = connected
        self.supported = supported
        self.pending = pending
    }

    private var watching: Bool { active && connected && supported && scene == .active }
    private var typing: Bool { watching && session.phase == .live }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !connected && session.selected == nil {
                notice(AppLocalization.string("Disconnected"))
            } else if connected && pending && session.selected == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if connected && ((!supported && !pending) || session.phase == .unavailable) {
                notice(AppLocalization.string("Terminals are unavailable on this host or profile."))
            } else if session.phase == .choosing {
                picker
            } else if session.selected != nil {
                CodeTerminalSurface(view: display.view, acceptsInput: typing, pointSize: pointSize)
                    .id(ObjectIdentifier(display.view))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .clipped()
                if !connected {
                    Text(AppLocalization.string("Disconnected")).padding(8)
                } else if session.phase == .disconnected {
                    retry
                }
                if session.phase == .ended { Text(AppLocalization.string("Terminal ended")).padding(8) }
            } else if session.phase == .disconnected {
                Spacer()
                retry
                Spacer()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if watching {
                display.bind(session)
                session.activate(true)
            }
        }
        .onChange(of: watching) { _, value in
            if value { display.bind(session) }
            if !value { resign() }
            session.activate(value)
        }
        .onChange(of: typing) { _, value in
            if value && restoreKeyboard { display.focus() }
            if !value { _ = display.view.resignFirstResponder() }
        }
        .onDisappear {
            resign()
            session.activate(false)
        }
        .privacySensitive()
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
                } else if session.phase == .connecting {
                    ProgressView()
                }
                Button {
                    session.detach()
                    display.reset(session)
                    restoreKeyboard = true
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(AppLocalization.string("Detach from terminal")))
                .accessibilityIdentifier("code.detach")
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

    private var picker: some View {
        ScrollView {
            VStack(spacing: 12) {
                Button { session.newTerminal() } label: {
                    Label(AppLocalization.string("New Terminal"), systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("code.new")
                ForEach(session.shells) { row in
                    Button { session.choose(row) } label: {
                        HStack {
                            Label(row.title, systemImage: "terminal")
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("code.attach")
                }
            }
            .padding()
        }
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
    @Published private(set) var view = CodeTerminalView(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
    private weak var session: CodeSession?

    // A tab change only detaches the socket. A new workspace discards
    // the owner and must also stop SwiftTerm's display link.
    isolated deinit { view.retire() }

    func bind(_ session: CodeSession) {
        guard self.session !== session || view.terminalDelegate == nil else { return }
        self.session = session
        view.terminalDelegate = self
        view.font = UIFont.monospacedSystemFont(ofSize: Self.pointSize, weight: .regular)
        view.allowMouseReporting = false
        view.onPaste = { [weak session] text, bracketed in
            session?.paste(text, bracketed: bracketed)
        }
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.keyboardAppearance = .dark
        view.accessibilityIdentifier = "code.terminal"
        session.draw = { [weak self] bytes in self?.view.feed(byteArray: Array(bytes)[...]) }
        let terminal = view.getTerminal()
        session.resize(columns: terminal.cols, rows: terminal.rows)
    }

    func reset(_ session: CodeSession) {
        view.retire()
        view = CodeTerminalView(frame: view.frame)
        bind(session)
    }

    func focus() {
        Task { @MainActor [weak self] in
            guard let self, self.session?.phase == .live, self.view.window != nil,
                  self.view.acceptsInput else { return }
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
    var onPaste: ((String, Bool) -> Void)?

    // Keep the scroll view and selection gestures usable with a closed socket.
    var acceptsInput = false {
        didSet {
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

private struct CodeTerminalSurface: UIViewRepresentable {
    let view: CodeTerminalView
    let acceptsInput: Bool
    let pointSize: CGFloat

    func makeUIView(context: Context) -> CodeTerminalView { view }
    func updateUIView(_ uiView: CodeTerminalView, context: Context) {
        if uiView.font.pointSize != pointSize {
            uiView.font = UIFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        }
        uiView.acceptsInput = acceptsInput
    }
}

/// Names the attached terminal to VoiceOver, and nothing when none is.
private struct CodeHeaderHint: ViewModifier {
    let title: String?
    func body(content: Content) -> some View {
        if let title, !title.isEmpty { content.accessibilityHint(Text(verbatim: title)) } else { content }
    }
}
