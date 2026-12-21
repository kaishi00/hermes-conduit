import Foundation
import Combine

/// Owns viewers, never a host process, except when the person confirms End
/// terminal. Each tab keeps its renderer and drawn byte offset; only the
/// selected one holds a socket. Switching away drops queued keystrokes.
/// A failed POST or DELETE is never repeated automatically.
@MainActor
final class CodeSession: ObservableObject {
    enum Phase: Equatable {
        case idle, listing, choosing, connecting, live, disconnected, unavailable, ended
    }

    enum ActionError: String, Identifiable {
        case rename, end
        var id: String { rawValue }
    }

    let host: CodeHost
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var shells: [CodeShell] = []
    @Published private(set) var selected: CodeShell?
    @Published private(set) var tabs: [CodeShell] = []
    @Published private(set) var missingSessions = false
    // Cross-device viewers never replace the chat workspace's open tab set.
    private let folderPage: Bool
    private var restoredTabs = false
    private var tabKey: String { shortcutKey + ".openTabs" }

    private func saveTabs() {
        guard folderPage, restoredTabs, let defaults else { return }
        let hashes = tabs.filter { !hidden($0) && parked[$0.id]?.exited != true }
            .map { CodeShortcuts.digest($0.id) }
        if hashes.isEmpty { defaults.removeObject(forKey: tabKey) }
        else { defaults.set(hashes, forKey: tabKey) }
    }

    private func refreshTabs(_ rows: [CodeShell]) {
        if folderPage && !restoredTabs {
            let saved = defaults?.stringArray(forKey: tabKey) ?? []
            restoredTabs = true
            var seen = Set<String>()
            tabs = saved.compactMap { key in
                guard seen.insert(key).inserted else { return nil }
                return rows.first { CodeShortcuts.digest($0.id) == key && !hidden($0) }
            }
            // Hidden tabs still exist on the host. Only a successful, scoped
            // list that lacks a saved shell can establish that it is gone.
            let running = Set(rows.map { CodeShortcuts.digest($0.id) })
            missingSessions = saved.contains { !running.contains($0) }
        } else {
            // Keep existing local buffers available, including ended scrollback.
            tabs = tabs.map { tab in rows.first { $0.id == tab.id } ?? tab }
            if tabs.contains(where: { tab in !rows.contains { $0.id == tab.id } }) {
                missingSessions = true
            }
        }
        saveTabs()
    }
    @Published private(set) var renaming = false
    @Published private(set) var ending = false
    /// The shown shell's End is out from this or another Code page (CodeEndGate).
    @Published private(set) var endPending = false
    @Published var actionError: ActionError?
    /// A rename or End is in flight, or a new shell is being created.
    var updating: Bool { renaming || ending || (phase == .connecting && selected == nil) }
    var acceptsInput: Bool { phase == .live && !ending && !endPending }
    // Move the renderer together with its cursor, before opening the new socket.
    var showBuffer: ((String?) -> Void)?
    var discardBuffer: ((String) -> Void)?
    private var parked: [String: CodeCursor] = [:]
    private var endRefusedAway = false
    private var endKey: String?
    private var endToken: UUID?
    private var generation = 0
    private var visible = false
    private var socket: CodeSocket?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var renamer: Task<Void, Never>?
    private var queue: [String] = []
    private var cursor = CodeCursor()
    private var size: (columns: Int, rows: Int)?
    var draw: ((Data) -> Void)?

    private var initialResume: CodeShell?

    // A page torn down after activate(false) must still drop its End watcher;
    // the gate outlives sessions on AppState.
    isolated deinit {
        if let key = endKey, let token = endToken, let gate = host.endGate {
            gate.unwatch(key, token)
        }
    }

    private let defaults: UserDefaults?
    private let shortcutKey: String
    @Published private var shortcuts: CodeShortcuts {
        didSet {
            guard shortcuts != oldValue else { return }
            if let visit = host.temporaryVisit {
                visit.shortcuts[shortcutKey] = shortcuts
                return
            }
            guard let defaults else { return }
            if shortcuts == CodeShortcuts() { defaults.removeObject(forKey: shortcutKey) }
            else if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: shortcutKey) }
        }
    }

    init(host: CodeHost, resuming shell: CodeShell? = nil, defaults: UserDefaults? = nil) {
        folderPage = shell == nil
        self.host = host
        self.defaults = host.temporaryVisit == nil ? defaults : nil
        let key = host.shortcutScope
        shortcutKey = key
        shortcuts = host.temporaryVisit?.shortcuts[key] ?? self.defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(CodeShortcuts.self, from: $0) }
            ?? CodeShortcuts()
        if let shell, shell.matches(host.workspace), !shell.exited { initialResume = shell }
    }

    func pinned(_ row: CodeShell) -> Bool { shortcuts.pinned.contains(CodeShortcuts.digest(row.id)) }
    func hidden(_ row: CodeShell) -> Bool { shortcuts.hidden.contains(CodeShortcuts.digest(row.id)) }
    func recent(_ row: CodeShell) -> Bool { shortcuts.recent.contains(CodeShortcuts.digest(row.id)) }

    var recentShells: [CodeShell] {
        shortcuts.recent.compactMap { key in
            shells.first { CodeShortcuts.digest($0.id) == key && !hidden($0) }
        }
    }

    private func canEdit(_ row: CodeShell) -> Bool {
        visible && host.current && !updating && !endPending && row.matches(host.workspace)
            && ((phase == .choosing && shells.contains(row)) || (phase == .live && selected == row))
    }

    func togglePin(_ row: CodeShell) {
        guard canEdit(row) else { return }
        let key = CodeShortcuts.digest(row.id)
        if pinned(row) { shortcuts.pinned.remove(key) } else { shortcuts.pinned.insert(key) }
    }

    func toggleHidden(_ row: CodeShell) {
        guard canEdit(row) else { return }
        let key = CodeShortcuts.digest(row.id)
        if hidden(row) { shortcuts.hidden.remove(key) }
        else {
            shortcuts.hidden.insert(key)
            if tabs.contains(where: { $0.id == row.id }) { drop(row.id) }
        }
    }

    func forget(_ row: CodeShell) {
        guard canEdit(row) else { return }
        shortcuts.forget(row.id)
    }

    func activate(_ active: Bool) {
        guard active != visible else { return }
        visible = active
        if active {
            // A retained chat page can share a folder with Resume Terminal.
            // Pick up edits made there before recording another visit.
            if let visit = host.temporaryVisit {
                shortcuts = visit.shortcuts[shortcutKey] ?? CodeShortcuts()
            } else if let defaults {
                let saved = defaults.data(forKey: shortcutKey).flatMap {
                    try? JSONDecoder().decode(CodeShortcuts.self, from: $0)
                } ?? CodeShortcuts()
                if shortcuts != saved { shortcuts = saved }
            }
            // The resumed viewer can hide a tab while its folder page is
            // parked. Reconcile before resume() can open another socket.
            if folderPage {
                let removed = tabs.filter(hidden)
                if !removed.isEmpty {
                    if let selected, hidden(selected) { park() }
                    tabs.removeAll { row in removed.contains(row) }
                    for row in removed {
                        parked[row.id] = nil
                        discardBuffer?(row.id)
                    }
                    saveTabs()
                }
            }
            if endRefusedAway {
                endRefusedAway = false
                actionError = .end
            }
            if !cursor.exited {
                resume()
            } else if let row = selected {
                // A stored refusal is shown even when the shell's cursor already exited.
                adoptEnd(for: row)
            }
        } else {
            stop()
            if !cursor.exited { phase = .idle }
        }
    }

    /// Closes this tab and leaves the shell running on the host.
    func detach() {
        guard !ending, let id = selected?.id else { return }
        drop(id)
    }

    private func drop(_ id: String) {
        if selected?.id == id { park() }
        tabs.removeAll { $0.id == id }
        parked[id] = nil
        saveTabs()
        discardBuffer?(id)
        if selected == nil { resume() }
    }

    private func park() {
        stop()
        stopWatchingEnd()
        if let selected { parked[selected.id] = cursor }
        cursor = CodeCursor()
        selected = nil
        size = nil
        showBuffer?(nil)
    }

    func showPicker() {
        guard visible, host.current, selected != nil, !updating else { return }
        park()
        resume()
    }

    func switchTab(_ id: String) {
        guard visible, host.current, selected?.id != id, !updating,
              let row = tabs.first(where: { $0.id == id }), !folderPage || !hidden(row) else { return }
        park()
        select(row)
        if cursor.exited {
            phase = .ended
            adoptEnd(for: row)
        } else {
            resume()
        }
    }

    private func select(_ row: CodeShell) {
        stopWatchingEnd()
        if let index = tabs.firstIndex(where: { $0.id == row.id }) { tabs[index] = row }
        else { tabs.append(row) }
        selected = row
        cursor = parked.removeValue(forKey: row.id) ?? CodeCursor()
        showBuffer?(row.id)
        watchEnd(for: row)
    }

    private func stopWatchingEnd() {
        if let key = endKey, let token = endToken, let gate = host.endGate { gate.unwatch(key, token) }
        endKey = nil
        endToken = nil
        if endPending { endPending = false }
    }

    private func watchEnd(for row: CodeShell) {
        guard let gate = host.endGate else { return }
        let key = CodeEndGate.key(row, host.workspace)
        endKey = key
        endToken = gate.watch(key) { [weak self] in self?.adoptEnd(for: row) }
        let pending = gate.isPending(key)
        if endPending != pending { endPending = pending }
    }

    /// Pauses input while the shown shell's End is out (this page's or another's),
    /// and shows a refusal once on the visible page that shows the shell.
    private func adoptEnd(for row: CodeShell) {
        guard let gate = host.endGate, let key = endKey, selected?.id == row.id,
              key == CodeEndGate.key(row, host.workspace) else { return }
        let pending = gate.isPending(key)
        if endPending != pending {
            // An adopted pause drops keystrokes queued before it, as the asking page does.
            if pending { queue.removeAll() }
            endPending = pending
        }
        guard !pending, visible, gate.takeRefusal(key) else { return }
        actionError = .end
        if socket == nil {
            // Leaving Code while ending closed the viewer: reattach (never resend the DELETE).
            if phase != .connecting && phase != .live { resume() }
        } else if let size = size {
            // A rotation while ending sent no frame.
            resize(columns: size.columns, rows: size.rows)
        }
    }

    /// Order is this device's only.
    func moveTab(_ id: String, by offset: Int) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs.indices.contains(i + offset) else { return }
        tabs.swapAt(i, i + offset)
        saveTabs()
    }

    /// The host owns the name, so other clients see it too.
    func rename(_ id: String, to raw: String) {
        guard visible, host.current, !updating, acceptsInput, let title = CodeShell.validTitle(raw),
              let row = selected, row.id == id, row.matches(host.workspace) else { return }
        let visit = generation
        renaming = true
        renamer = Task { [weak self, host] in
            do {
                let result = try await host.rename(row, title: title)
                guard let self, self.generation == visit else { return }
                self.renaming = false
                guard host.current else { return }
                guard result.id == id, result.matches(host.workspace),
                      let i = self.tabs.firstIndex(where: { $0.id == id }) else { throw CodeFailure.invalid }
                self.tabs[i] = result
                self.selected = result
            } catch {
                guard let self, self.generation == visit else { return }
                self.renaming = false
                self.actionError = .rename
            }
        }
    }

    /// Stops the host shell after the person confirmed it, then closes its
    /// tab. Input stops at once; the request is never retried.
    func end(_ id: String) {
        guard visible, host.current, !updating, acceptsInput,
              let row = selected, row.id == id, row.matches(host.workspace) else { return }
        let gate = host.endGate
        let key = gate.map { _ in CodeEndGate.key(row, host.workspace) }
        if let gate, let key, !gate.begin(key) { return }
        ending = true
        queue.removeAll()
        Task { [weak self, host, gate, key] in
            do {
                try await host.end(row)
                if let self {
                    self.ending = false
                    self.shortcuts.forget(id)
                    self.drop(id)
                }
                if let gate, let key { gate.finish(key, refused: false) }
            } catch {
                if let self { self.ending = false }
                if let gate, let key {
                    gate.finish(key, refused: true)
                    return
                }
                guard let self else { return }
                // A hidden Code tab never alerts over another tab: say it on return.
                guard self.visible else { self.endRefusedAway = true; return }
                self.actionError = .end
                if self.socket == nil {
                    // Leaving Code while ending closed the viewer: reattach (never resend the DELETE).
                    self.resume()
                } else if let size = self.size {
                    // A rotation while ending sent no frame.
                    self.resize(columns: size.columns, rows: size.rows)
                }
            }
        }
    }

    func choose(_ shell: CodeShell) {
        guard visible, host.current, phase == .choosing, shells.contains(shell), !hidden(shell),
              shell.matches(host.workspace), !shell.exited else { return }
        select(shell)
        // The listing already validated this tab. Only recency needs hello.
        saveTabs()
        if cursor.exited {
            phase = .ended
            adoptEnd(for: shell)
        } else {
            resume()
        }
    }

    func newTerminal() {
        guard folderPage, visible, host.current, !updating, !endPending,
              phase == .choosing || selected != nil else { return }
        if selected != nil { park() }
        run(create: true)
    }

    func resume() {
        guard visible, !cursor.exited, !ending else { return }
        if let shell = initialResume {
            guard host.current else { phase = .disconnected; return }
            initialResume = nil
            select(shell)
        }
        run(create: false)
        if let row = selected { adoptEnd(for: row) }
    }

    private func run(create: Bool) {
        stop()
        let visit = generation
        phase = selected == nil && !create ? .listing : .connecting
        let host = host
        reader = Task { [weak self] in
            do {
                guard host.current else { throw CodeFailure.changed }
                if create {
                    let row = try await host.create()
                    guard self?.generation == visit else { return }
                    guard host.current, row.matches(host.workspace), !row.exited else { throw CodeFailure.invalid }
                    self?.select(row)
                    // A failed socket open must not lose a successful creation.
                    self?.saveTabs()
                }
                guard let shell = self?.selected else {
                    let rows = try await host.list().filter { !$0.exited && $0.matches(host.workspace) }
                    guard self?.generation == visit else { return }
                    guard host.current else { throw CodeFailure.changed }
                    self?.shortcuts.reconcile(rows)
                    self?.shells = rows
                    self?.refreshTabs(rows)
                    self?.phase = .choosing
                    return
                }
                let channel = try await host.open(id: shell.id, since: self?.cursor.end ?? 0)
                guard self?.generation == visit, host.current else {
                    channel.cancel()
                    throw CodeFailure.changed
                }
                self?.socket = channel
                while !Task.isCancelled {
                    let bytes = try await channel.read()
                    guard let self, self.generation == visit else { return }
                    guard host.current else { throw CodeFailure.changed }
                    let frame = try JSONDecoder().decode(CodeFrame.self, from: bytes)
                    if let output = try self.cursor.consume(frame, shell: shell, workspace: host.workspace) {
                        self.draw?(output)
                    }
                    if self.cursor.exited {
                        self.shortcuts.forget(shell.id)
                        self.stop()
                        self.phase = .ended
                        return
                    }
                    if frame.type == "hello" {
                        // Another client may have renamed this shell while it was parked.
                        // consume has checked both the shell ID and the exact folder.
                        if let current = frame.terminal, current.title != shell.title,
                           let index = self.tabs.firstIndex(where: { $0.id == shell.id }) {
                            self.tabs[index] = current
                            self.selected = current
                        }
                        self.shortcuts.record(shell.id)
                        self.saveTabs()
                        self.phase = .live
                        if let size = self.size { self.resize(columns: size.columns, rows: size.rows) }
                    }
                }
            } catch {
                guard self?.generation == visit else { return }
                self?.stop()
                self?.phase = error as? CodeFailure == .unavailable ? .unavailable : .disconnected
            }
        }
    }

    private func stop() {
        generation &+= 1
        renamer?.cancel()
        renamer = nil
        renaming = false
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        queue.removeAll()
        socket?.cancel()
        socket = nil
        cursor.reconnect()
    }

    var insertionTarget: Int? {
        visible && host.current && acceptsInput ? generation : nil
    }

    func insert(_ command: CodeCommand, target: Int, bracketed: Bool) {
        guard insertionTarget == target, command.valid else { return }
        paste(command.text, bracketed: bracketed)
    }

    func input(_ text: String) {
        guard !text.isEmpty, text.utf8.count <= CodeCursor.maxInputBytes else { return }
        enqueue(["type": "input", "data": text])
    }

    func paste(_ text: String, bracketed: Bool) {
        // Check the raw paste once. Both delimiters belong in the same
        // queued frame so a disconnect cannot split them from the text.
        guard let payload = CodeCursor.paste(text, bracketed: bracketed) else { return }
        enqueue(["type": "input", "data": payload])
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 1, rows > 1 else { return }
        size = (columns, rows)
        enqueue(["type": "resize", "cols": columns, "rows": rows])
    }

    /// One ordered sender. Never replay pending input across an interruption.
    private func enqueue(_ frame: [String: Any]) {
        guard visible, acceptsInput, let socket, host.current,
              let data = try? JSONSerialization.data(withJSONObject: frame) else { return }
        guard queue.count < 256 else {
            stop()
            phase = .disconnected
            return
        }
        queue.append(String(decoding: data, as: UTF8.self))
        guard writer == nil else { return }
        let visit = generation
        writer = Task { [weak self] in
            while let self, visit == self.generation {
                guard !self.queue.isEmpty else { self.writer = nil; return }
                guard !self.endPending else { self.queue.removeAll(); self.writer = nil; return }
                do {
                    guard self.host.current else { throw CodeFailure.changed }
                    try await socket.send(self.queue.removeFirst())
                } catch {
                    guard visit == self.generation else { return }
                    self.stop()
                    self.phase = .disconnected
                    return
                }
            }
        }
    }
}
