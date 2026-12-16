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
        stop()
        cursor = CodeCursor()
        selected = nil
        size = nil
        resume()
    }

    func choose(_ shell: CodeShell) {
        guard visible, host.current, phase == .choosing, shells.contains(shell),
              shell.matches(host.workspace), !shell.exited else { return }
        selected = shell
        resume()
    }

    func newTerminal() {
        guard visible, host.current, phase == .choosing else { return }
        run(create: true)
    }

    func resume() {
        guard visible, !cursor.exited else { return }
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
                    self?.selected = row
                }
                guard let shell = self?.selected else {
                    let rows = try await host.list()
                    guard self?.generation == visit else { return }
                    guard host.current else { throw CodeFailure.changed }
                    self?.shells = rows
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
                        self.stop()
                        self.phase = .ended
                        return
                    }
                    if frame.type == "hello" {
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
        guard visible, phase == .live, let socket, host.current,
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
                    self.stop()
                    self.phase = .disconnected
                    return
                }
            }
        }
    }
}
