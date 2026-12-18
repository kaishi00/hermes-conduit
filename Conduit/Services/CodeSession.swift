import Foundation
import Combine

/// Owns a viewer, never the host process. Switching away drops the socket
/// and queued keystrokes. Only the selected shell ID and drawn byte offset
/// are used on return. A failed POST is never repeated automatically.
@MainActor
final class CodeSession: ObservableObject {
    enum Phase: Equatable {
        case idle, listing, choosing, connecting, live, disconnected, unavailable, ended
    }

    let host: CodeHost
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var shells: [CodeShell] = []
    @Published private(set) var selected: CodeShell?
    @Published private(set) var tabs: [CodeShell] = []
    enum EndState {
        case requesting, draining, uncertain, incomplete
    }

    enum SwitchTarget: Equatable { case picker, tab(String) }
    @Published var pendingSwitch: SwitchTarget?
    @Published private(set) var endState: EndState?
    var canReconnect: Bool { phase == .disconnected && socket == nil && !updating }
    private var receivingAfterEnd: Bool { endState == .uncertain && socket != nil }
    @Published private var renaming = false
    var updating: Bool { renaming || endState == .requesting || endState == .draining }
    var acceptsInput: Bool { phase == .live && endState == nil }
    enum ActionError: String, Identifiable {
        case rename, end
        var id: String { rawValue }
    }
    @Published var actionError: ActionError?
    private var action: Task<Void, Never>?
    private var parked: [String: (cursor: CodeCursor, endState: EndState?)] = [:]
    // Move the renderer together with its cursor, before opening the new socket.
    var showBuffer: ((String?) -> Void)?
    var discardBuffer: ((String) -> Void)?
    private var generation = 0
    private var visible = false
    private var socket: CodeSocket?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var queue: [String] = []
    private var cursor = CodeCursor()
    private var size: (columns: Int, rows: Int)?
    var draw: ((Data) -> Void)?

    init(host: CodeHost) { self.host = host }

    func activate(_ active: Bool) {
        guard active != visible else { return }
        visible = active
        if active {
            if !cursor.exited { resume() }
        } else {
            stop()
            if !cursor.exited { phase = .idle }
        }
    }

    func detach() {
        guard !updating, let id = selected?.id else { return }
        park()
        tabs.removeAll { $0.id == id }
        parked[id] = nil
        discardBuffer?(id)
        resume()
    }

    private func park() {
        stop()
        if let selected { parked[selected.id] = (cursor, endState) }
        endState = nil
        cursor = CodeCursor()
        selected = nil
        size = nil
        showBuffer?(nil)
    }

    func showPicker(allowOutputLoss: Bool = false) {
        guard visible, host.current, selected != nil, !updating else { return }
        if receivingAfterEnd && !allowOutputLoss { pendingSwitch = .picker; return }
        park()
        resume()
    }

    func switchTab(_ id: String, allowOutputLoss: Bool = false) {
        guard visible, host.current, selected?.id != id, !updating,
              let row = tabs.first(where: { $0.id == id }) else { return }
        if receivingAfterEnd && !allowOutputLoss { pendingSwitch = .tab(id); return }
        park()
        select(row)
        if cursor.exited { phase = .ended } else { resume() }
    }

    private func select(_ row: CodeShell) {
        if let index = tabs.firstIndex(where: { $0.id == row.id }) { tabs[index] = row }
        else { tabs.append(row) }
        selected = row
        let saved = parked.removeValue(forKey: row.id)
        cursor = saved?.cursor ?? CodeCursor()
        endState = saved?.endState
        showBuffer?(row.id)
    }

    func moveTab(_ id: String, by offset: Int) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs.indices.contains(i + offset) else { return }
        tabs.swapAt(i, i + offset)
    }

    func rename(_ id: String, to raw: String) {
        guard visible, host.current, !updating, acceptsInput, let title = CodeShell.validTitle(raw),
              let row = selected, row.id == id, row.matches(host.workspace) else { return }
        let visit = generation
        renaming = true
        action = Task { [weak self, host] in
            defer { if self?.generation == visit { self?.renaming = false } }
            do {
                guard !Task.isCancelled, host.current else { throw CodeFailure.changed }
                let result = try await host.rename(row, title: title)
                guard let self, self.generation == visit, host.current else { return }
                guard result.id == id, result.matches(host.workspace),
                      let i = self.tabs.firstIndex(where: { $0.id == id }) else { throw CodeFailure.invalid }
                self.tabs[i] = result
                self.selected = result
            } catch {
                if self?.generation == visit { self?.actionError = .rename }
            }
        }
    }

    // A confirmed End belongs to this shell even if the viewer disappears.
    // Keep the read side open. The host removes the shell from its registry
    // before sending the last bytes, so reattaching cannot recover them.
    func end(_ id: String) {
        guard visible, host.current, !updating, acceptsInput,
              let row = selected, row.id == id, row.matches(host.workspace) else { return }
        let visit = generation
        endState = .requesting
        queue.removeAll()
        Task { [weak self, host] in
            guard self?.generation == visit, host.current else {
                self?.endFailed(id, refused: true)
                return
            }
            do {
                try await host.end(row)
            } catch {
                self?.endFailed(id, refused: error as? CodeFailure == .refused)
                return
            }
            // An ordered exit can arrive before the HTTP response.
            guard let self, self.selected?.id == id, self.endState == .requesting else { return }
            guard self.socket != nil else { self.finish(incomplete: true); return }
            self.endState = .draining
            self.waitForExit()
        }
    }

    private func endFailed(_ id: String, refused: Bool) {
        guard selected?.id == id, endState == .requesting else { return }
        endState = refused ? nil : .uncertain
        if socket == nil && visible && host.current { resume() }
        if refused { actionError = .end }
    }

    private func waitForExit() {
        let visit = generation
        action = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.generation == visit, self.endState == .draining else { return }
            self.finish(incomplete: true)
        }
    }

    private func finish(incomplete: Bool) {
        endState = incomplete ? .incomplete : nil
        cursor.finish()
        stop()
        phase = .ended
    }

    func choose(_ shell: CodeShell) {
        guard visible, host.current, phase == .choosing, shells.contains(shell),
              shell.matches(host.workspace), !shell.exited else { return }
        select(shell)
        if cursor.exited { phase = .ended } else { resume() }
    }

    func newTerminal() {
        guard visible, host.current, phase == .choosing else { return }
        run(create: true)
    }

    func resume() {
        // Never replace a reader that may still deliver the last output.
        guard visible, socket == nil, !cursor.exited, !updating else { return }
        run(create: false)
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
                }
                guard let shell = self?.selected else {
                    let rows = try await host.list()
                    guard self?.generation == visit else { return }
                    guard host.current else { throw CodeFailure.changed }
                    self?.shells = rows
                    if let self {
                        self.tabs = self.tabs.map { tab in rows.first { $0.id == tab.id } ?? tab }
                    }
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
                        self.finish(incomplete: frame.end != self.cursor.end)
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
                        // The host looks up a socket independently of a pending
                        // DELETE. Even a live hello cannot settle an uncertain End.
                        // Keep this viewer read-only until exit or explicit detach.
                        if frame.terminal?.exited == true {
                            self.endState = .draining
                            self.waitForExit()
                            continue
                        }
                        self.phase = .live
                        if let size = self.size { self.resize(columns: size.columns, rows: size.rows) }
                    }
                }
            } catch {
                guard self?.generation == visit else { return }
                self?.connectionLost(error)
            }
        }
    }

    private func connectionLost(_ error: Error) {
        stop()
        if !cursor.exited {
            phase = endState == nil && error as? CodeFailure == .unavailable ? .unavailable : .disconnected
        }
    }

    private func stop() {
        pendingSwitch = nil
        if endState == .draining {
            endState = .incomplete
            cursor.finish()
            phase = .ended
        }
        generation &+= 1
        action?.cancel()
        action = nil
        renaming = false
        actionError = nil
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        queue.removeAll()
        socket?.cancel()
        socket = nil
        cursor.reconnect()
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
                do {
                    guard self.host.current else { throw CodeFailure.changed }
                    try await socket.send(self.queue.removeFirst())
                } catch {
                    guard visit == self.generation else { return }
                    self.connectionLost(error)
                    return
                }
            }
        }
    }
}
