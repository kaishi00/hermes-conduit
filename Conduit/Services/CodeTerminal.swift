import Foundation

/// The same host protocol as the desktop Workbench. No command, login
/// material, or host URL comes from a terminal row or from shell output.
struct CodeWorkspace: Hashable {
    let dashboard: UUID
    let baseURL: String
    let profile: String
    @HostPath private(set) var folder: String

    init?(dashboard: UUID, baseURL: String, profile: String, folder: String) {
        // The host strips surrounding whitespace before resolving a path.
        // Never let New Terminal start in a different, trimmed directory.
        guard !profile.isEmpty, folder.hasPrefix("/"), !folder.utf8.contains(0),
              let last = folder.unicodeScalars.last, !last.properties.isWhitespace,
              !(0x1c...0x1f).contains(last.value),
              !folder.split(separator: "/").contains("..") else { return nil }
        self.dashboard = dashboard
        self.baseURL = baseURL
        self.profile = profile
        self.folder = folder
    }

    static let path = "/api/plugins/conduit_push/terminals"
    var createPath: String {
        DashboardPath.withExplicitProfile(Self.path, profile: profile, parameter: DashboardPath.conduitProfileParameter)
    }
    var renamePath: String {
        DashboardPath.withExplicitProfile(Self.path + "/rename", profile: profile, parameter: DashboardPath.conduitProfileParameter)
    }

    func endPath(id: String) throws -> String {
        guard !id.isEmpty, let value = DashboardPath.encodedQueryComponent(id) else { throw CodeFailure.invalid }
        return createPath + "&id=" + value
    }

    var defaultTitle: String {
        // A valid folder can contain tabs, line breaks or only whitespace.
        // Sanitize before applying the host's Unicode scalar limit.
        let base = String(folder.split(separator: "/").last ?? "/")
        let clean = base.components(separatedBy: .controlCharacters)
            .filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return CodeShell.validTitle(String(clean.unicodeScalars.prefix(80))) ?? "Terminal"
    }

    func listPath() throws -> String {
        guard let root = DashboardPath.encodedQueryComponent(folder) else { throw CodeFailure.invalid }
        return createPath + "&root=" + root
    }
    func socketQuery(ticket: String, id: String, since: Int) -> [URLQueryItem] {
        [URLQueryItem(name: "ticket", value: ticket),
         URLQueryItem(name: DashboardPath.conduitProfileParameter, value: profile),
         URLQueryItem(name: "id", value: id), URLQueryItem(name: "since", value: String(since))]
    }
}

enum CodeFailure: Error { case invalid, unavailable, changed, disconnected, refused, notSent }

struct CodeShell: Decodable, Equatable, Identifiable {
    let id: String
    let root: String
    let title: String
    let exited: Bool

    static func validTitle(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 80,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    func matches(_ workspace: CodeWorkspace) -> Bool {
        !id.isEmpty && root.utf8.elementsEqual(workspace.folder.utf8)
    }
}

struct CodeFrame: Decodable {
    let type: String
    let terminal: CodeShell?
    let start: Int?
    let end: Int
    let b64: Data?
}

/// Offsets count raw PTY bytes, not Swift characters. Hello describes
/// the replay window but never advances the cursor past undrawn output.
struct CodeCursor {
    private(set) var end = 0
    private(set) var ready = false
    private(set) var exited = false

    mutating func finish() { exited = true }
    mutating func reconnect() { ready = false }

    mutating func consume(_ frame: CodeFrame, shell: CodeShell, workspace: CodeWorkspace) throws -> Data? {
        guard !exited, frame.end >= 0 else { throw CodeFailure.invalid }
        switch frame.type {
        case "hello":
            guard !ready, let row = frame.terminal, row.id == shell.id, row.matches(workspace),
                  let start = frame.start, start >= 0, start <= frame.end, frame.end >= end
            else { throw CodeFailure.invalid }
            ready = true
            // The host may have discarded the oldest scrollback.
            if start > end {
                end = start
                return Data("\u{1b}c".utf8)
            }
        case "output":
            guard ready, let bytes = frame.b64, frame.end >= bytes.count,
                  frame.end - bytes.count <= end else { throw CodeFailure.invalid }
            guard frame.end > end else { return nil }
            let count = frame.end - end
            end = frame.end
            return bytes.suffix(count)
        case "exit":
            guard ready else { throw CodeFailure.invalid }
            exited = true
        default:
            throw CodeFailure.invalid
        }
        return nil
    }

    static let maxInputBytes = 16_384

    static func paste(_ text: String, bracketed: Bool) -> String? {
        // Limit a paste to one frame. Never let pasted escapes terminate
        // a bracketed paste or let an unbracketed newline submit a command.
        guard !text.isEmpty, text.utf8.count <= maxInputBytes else { return nil }
        let clean = String(text.unicodeScalars.map { scalar -> Character in
            if scalar == "\n" && bracketed { return "\n" }
            return CharacterSet.controlCharacters.contains(scalar) ? " " : Character(scalar)
        })
        return bracketed ? "\u{1b}[200~\(clean)\u{1b}[201~" : clean
    }
}

@MainActor
protocol CodeSocket: AnyObject {
    func read() async throws -> Data
    func send(_ text: String) async throws
    func cancel()
}

@MainActor
protocol CodeHost: AnyObject {
    var workspace: CodeWorkspace { get }
    var current: Bool { get }
    func list() async throws -> [CodeShell]
    func create() async throws -> CodeShell
    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell
    func end(_ shell: CodeShell) async throws
    func open(id: String, since: Int) async throws -> CodeSocket
}
