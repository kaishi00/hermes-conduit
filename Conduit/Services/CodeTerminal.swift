import Foundation
import CryptoKit

/// The same host protocol as the desktop Workbench. No command, login
/// material, or host URL comes from a terminal row or from shell output.
struct CodeWorkspace: Hashable {
    let dashboard: UUID
    private let baseURLBytes: Data
    var baseURL: String { String(decoding: baseURLBytes, as: UTF8.self) }
    private let profileBytes: Data
    var profile: String { String(decoding: profileBytes, as: UTF8.self) }
    private let folderBytes: Data
    var folder: String { String(decoding: folderBytes, as: UTF8.self) }

    init?(dashboard: UUID, baseURL: String, profile: String, folder: String) {
        guard !profile.isEmpty, folder.hasPrefix("/"), !folder.utf8.contains(0),
              !folder.split(separator: "/").contains("..") else { return nil }
        self.dashboard = dashboard
        self.baseURLBytes = Data(baseURL.utf8)
        self.profileBytes = Data(profile.utf8)
        self.folderBytes = Data(folder.utf8)
    }

    static func shortcutPrefix(_ dashboard: UUID) -> String { "code.shortcuts.v1.\(dashboard.uuidString)." }
    /// Between a folder's key and the account it's for.
    static let ownerMark = ".owner."

    var shortcutKey: String {
        Self.shortcutPrefix(dashboard) + [baseURL, profile, folder].map(CodeShortcuts.digest).joined(separator: ".")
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

/// A resume request names an already-authorized dashboard and profile. It
/// intentionally has no chat, folder, new command, or shareable link.
struct CodeResumeScope: Hashable {
    let dashboard: UUID
    let baseURL: String
    let profile: String
    // Local account identity only; never used as a request parameter.
    let account: String?

    init(dashboard: UUID, baseURL: String, profile: String, account: String? = nil) {
        self.dashboard = dashboard
        self.baseURL = baseURL
        self.profile = profile
        self.account = account
    }

    var listPath: String {
        DashboardPath.withExplicitProfile(CodeWorkspace.path, profile: profile,
                                          parameter: DashboardPath.conduitProfileParameter)
    }

    func targets(_ rows: [CodeShell]) -> [CodeResumeTarget] {
        let counts = Dictionary(grouping: rows, by: \.id)
        return rows.compactMap { row in
            guard counts[row.id]?.count == 1, !row.exited, !row.id.isEmpty,
                  let workspace = CodeWorkspace(dashboard: dashboard, baseURL: baseURL,
                                                profile: profile, folder: row.root)
            else { return nil }
            return CodeResumeTarget(scope: self, workspace: workspace, shell: row)
        }
    }
}

struct CodeResumeTarget: Identifiable {
    let scope: CodeResumeScope
    let workspace: CodeWorkspace
    let shell: CodeShell

    var id: String { shell.id }

    /// Whether the mounted resumed viewer, whose session shows `shown`, can
    /// take `other` without a new session: the same dashboard, profile and
    /// folder, and `other`'s shell is the one on screen (it may differ from
    /// the shell first picked after an in-page switch).
    func canReuseViewer(for other: CodeResumeTarget, showing shown: String?) -> Bool {
        scope == other.scope && workspace == other.workspace && shown == other.shell.id
    }
}

enum CodeFailure: Error { case invalid, unavailable, changed, disconnected }

enum CodeResumeDiscoveryStatus {
    case loading, running([CodeResumeTarget]), unavailable, disconnected

    init(failure: Error) {
        self = failure as? CodeFailure == .unavailable ? .unavailable : .disconnected
    }
}

/// What the resume picker can do right now: discover terminals, wait out the
/// connection fence for a moment (the same host and profile are still owned,
/// a chat is opening under it), or say it is disconnected. A fenced-off host
/// and profile are not a disconnect, so the picker never offers a Retry that
/// can't work and never reads "Disconnected" while the fence is about to lift.
enum CodeResumePickerAvailability: Equatable {
    case ready, fenced, disconnected

    init(ownsScope: Bool, fencedOff: Bool, connected: Bool) {
        if !ownsScope { self = .disconnected }
        else if fencedOff { self = .fenced }
        else if !connected { self = .disconnected }
        else { self = .ready }
    }
}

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

    /// The same shell in the same folder, whatever its name is now.
    func isSame(as other: CodeShell) -> Bool {
        !id.isEmpty && id == other.id && root.utf8.elementsEqual(other.root.utf8)
    }
}

extension CodeWorkspace {
    /// The rows of the host's answer for this folder that are its shells. The
    /// host names a folder by its real path, which isn't the path asked for
    /// when that goes through a link or ends in a slash. So the one folder it
    /// answers with is this one; of several, only the exact path is.
    func shells(_ rows: [CodeShell]) -> [CodeShell] {
        let oneFolder = Set(rows.map { Data($0.root.utf8) }).count == 1
        return rows.filter { $0.matches(self) || (oneFolder && !$0.id.isEmpty && $0.root.hasPrefix("/")) }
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

    mutating func reconnect() { ready = false }

    mutating func consume(_ frame: CodeFrame, shell: CodeShell) throws -> Data? {
        guard !exited, frame.end >= 0 else { throw CodeFailure.invalid }
        switch frame.type {
        case "hello":
            guard !ready, let row = frame.terminal, row.isSame(as: shell),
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

/// What a new sign-in says about its account, for `CodeAccounts`.
enum CodeSignIn {
    /// Hermes just accepted this user's password.
    case password(String)
    /// A browser session, which can be anyone's. What is still saved from an
    /// earlier sign-in (a password, a native grant) says nothing about it.
    case browser
}

/// Whose tabs, pins and saved commands a dashboard's Code page shows. Kept per
/// dashboard, so a reconnect, a relaunch or a return to a kept dashboard finds
/// them again. Only a new sign-in moves on to another account's. It holds
/// digests, never a name, token or password.
struct CodeAccounts {
    let defaults: UserDefaults
    var directory = URL.applicationSupportDirectory

    private static let unnamed = "sign-in."
    private func key(_ dashboard: UUID) -> String { "code.account.v1." + dashboard.uuidString }
    /// Unnamed accounts a later sign-in left behind. Nobody can be told to be
    /// one of them again, so `signInSucceeded` deletes what they saved.
    private func leftKey(_ dashboard: UUID) -> String { "code.account.left.v1." + dashboard.uuidString }
    private func left(_ dashboard: UUID) -> [String] { defaults.stringArray(forKey: leftKey(dashboard)) ?? [] }
    private func setLeft(_ accounts: [String], _ dashboard: UUID) {
        if accounts.isEmpty { defaults.removeObject(forKey: leftKey(dashboard)) }
        else { defaults.set(accounts, forKey: leftKey(dashboard)) }
    }

    subscript(dashboard: UUID) -> String? { defaults.string(forKey: key(dashboard)) }

    /// Someone is signing in, maybe as another account: `connected` names the
    /// account again, and one it can't name starts empty.
    func signInStarted(_ dashboard: UUID) { change(dashboard, to: nil) }

    /// The sign-in failed and the one before it is back, `account` with it.
    func signInFailed(_ dashboard: UUID, backTo account: String?) { change(dashboard, to: account) }

    private func change(_ dashboard: UUID, to account: String?) {
        let current = self[dashboard]
        guard current != account else { return }
        var left = left(dashboard).filter { $0 != account }
        if let current, current.hasPrefix(Self.unnamed), !left.contains(current) { left.append(current) }
        // Before the account itself, so a stop in between forgets neither.
        setLeft(left, dashboard)
        if let account { defaults.set(account, forKey: key(dashboard)) }
        else { defaults.removeObject(forKey: key(dashboard)) }
    }

    /// A new sign-in worked for good, so no earlier one comes back. Only
    /// accounts that had no name go: a named one finds its shortcuts again.
    /// What can't be deleted now is tried again after the next sign-in.
    func signInSucceeded(_ dashboard: UUID) {
        var kept: [String] = []
        for account in left(dashboard) where account != self[dashboard] {
            if !erase(account, of: dashboard) { kept.append(account) }
        }
        setLeft(kept, dashboard)
    }

    private func erase(_ account: String, of dashboard: UUID) -> Bool {
        let owner = CodeWorkspace.ownerMark + CodeShortcuts.digest(account)
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(CodeWorkspace.shortcutPrefix(dashboard)) }
        // A file's name can't be read back, so try each folder known here.
        let folders = Set(keys.compactMap { key in key.range(of: CodeWorkspace.ownerMark).map { String(key[..<$0.lowerBound]) } })
        do {
            for folder in folders {
                try CodeCommandStore(dashboard: dashboard, scope: folder + owner, directory: directory).delete()
            }
        } catch { return false }
        for key in keys where folders.contains(where: { key == $0 + owner || key.hasPrefix($0 + owner + ".") }) {
            defaults.removeObject(forKey: key)
        }
        return true
    }

    /// `provider` and `user` come from the native grant in use, and
    /// `passwordUser` from a password Hermes just accepted. With neither (a
    /// browser session, a deployment token, a connection taken up again), the
    /// account stays the one last signed in here.
    func connected(_ dashboard: UUID, provider: String? = nil, user: String? = nil,
                   agent: String? = nil, passwordUser: String? = nil) {
        func named(_ kind: String, _ fields: [String]) -> String {
            ([kind] + fields.map(CodeShortcuts.digest)).joined(separator: ".")
        }
        func present(_ value: String?) -> String? {
            value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? value : nil
        }
        let account: String
        if let provider = present(provider), let user = present(user) {
            account = named("oauth", [provider, user, agent ?? ""])
        } else if provider == nil, let passwordUser = present(passwordUser) {
            account = named("password", [passwordUser])
        } else if self[dashboard] == nil {
            account = Self.unnamed + UUID().uuidString
        } else {
            return
        }
        defaults.set(account, forKey: key(dashboard))
    }

    /// The dashboard was removed: nothing of Code's stays on this device.
    func forget(_ dashboard: UUID) {
        defaults.removeObject(forKey: key(dashboard))
        setLeft([], dashboard)
        let saved = CodeWorkspace.shortcutPrefix(dashboard)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(saved) {
            defaults.removeObject(forKey: key)
        }
    }
}

@MainActor
protocol CodeHost: AnyObject {
    var workspace: CodeWorkspace { get }
    var shortcutAccount: String? { get }
    /// Whether that account is still the dashboard's. An answer that comes
    /// after another sign-in saves nothing for the one before it.
    var ownsShortcuts: Bool { get }
    /// Notes the folders with saved commands, so an account's can be found.
    var shortcutDefaults: UserDefaults? { get }
    var current: Bool { get }
    var connectionIdentity: ObjectIdentifier? { get }
    /// The rows the host answers for the folder: `CodeWorkspace.shells` picks.
    func list() async throws -> [CodeShell]
    func create() async throws -> CodeShell
    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell
    func end(_ shell: CodeShell) async throws
    func open(id: String, since: Int) async throws -> CodeSocket
    /// Shared across pages so a confirmed End and its refusal outlive the page that asked for it.
    var endGate: CodeEndGate? { get }
}

@MainActor
extension CodeHost {
    var shortcutAccount: String? { nil }
    var ownsShortcuts: Bool { true }
    var shortcutDefaults: UserDefaults? { nil }
    var shortcutScope: String {
        workspace.shortcutKey + (shortcutAccount.map { CodeWorkspace.ownerMark + CodeShortcuts.digest($0) } ?? "")
    }
    private func noteCommands(_ saved: Bool) {
        let key = shortcutScope + ".commands"
        if !saved { shortcutDefaults?.removeObject(forKey: key) }
        else if shortcutDefaults?.bool(forKey: key) == false { shortcutDefaults?.set(true, forKey: key) }
    }
    private var commandStore: CodeCommandStore {
        CodeCommandStore(dashboard: workspace.dashboard, scope: shortcutScope)
    }

    /// Read without a connection too, so a command can still be copied.
    func readCommands() throws -> [CodeCommand] { try commandStore.read() }

    /// Build 316 saved commands without noting them: opening the folder does.
    func noteSavedCommands() {
        if ownsShortcuts, FileManager.default.fileExists(atPath: commandStore.file.path) { noteCommands(true) }
    }

    func saveCommands(_ commands: [CodeCommand]) throws {
        guard current else { throw CodeFailure.changed }
        // Noted first, so no file is ever saved without its note.
        if !commands.isEmpty { noteCommands(true) }
        try commandStore.save(commands)
        if commands.isEmpty { noteCommands(false) }
    }
    var endGate: CodeEndGate? { nil }
    var connectionIdentity: ObjectIdentifier? { nil }
}

/// Saved IDs never become connection parameters. Only a current listing
/// supplies real IDs and titles. Defaults contain no folder names or output.
struct CodeShortcuts: Codable, Equatable {
    var recent: [String] = []
    var pinned: Set<String> = []
    var hidden: Set<String> = []

    static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    mutating func record(_ id: String) {
        let key = Self.digest(id)
        recent.removeAll { $0 == key }
        recent.insert(key, at: 0)
        recent = Array(recent.prefix(10))
    }

    mutating func forget(_ id: String) {
        let key = Self.digest(id)
        recent.removeAll { $0 == key }
        pinned.remove(key)
        hidden.remove(key)
    }

    mutating func reconcile(_ rows: [CodeShell]) {
        let valid = Set(rows.map { Self.digest($0.id) })
        recent.removeAll { !valid.contains($0) }
        pinned.formIntersection(valid)
        hidden.formIntersection(valid)
    }
}

struct CodeCommand: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var text = ""

    static let presets = ["claude --resume", "claude --continue", "tmux ls", "tmux attach", "tmux attach -t "]
        .map { CodeCommand(name: $0, text: $0) }
        + [CodeCommand(name: "tmux new-session -A -s <name>", text: "tmux new-session -A -s ")]

    var valid: Bool {
        CodeShell.validTitle(name) != nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= CodeCursor.maxInputBytes
            && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

struct CodeCommandStore {
    let file: URL

    init(workspace: CodeWorkspace, directory: URL = URL.applicationSupportDirectory) {
        self.init(dashboard: workspace.dashboard, scope: workspace.shortcutKey, directory: directory)
    }

    init(dashboard: UUID, scope: String, directory: URL = URL.applicationSupportDirectory) {
        let name = CodeShortcuts.digest(scope).replacingOccurrences(of: "/", with: "_")
        file = Self.folder(dashboard, in: directory).appending(path: name + ".json")
    }

    private static func folder(_ dashboard: UUID, in directory: URL) -> URL {
        directory.appending(path: "TerminalShortcuts", directoryHint: .isDirectory)
            .appending(path: dashboard.uuidString, directoryHint: .isDirectory)
    }

    /// The dashboard was removed, and its saved commands with it.
    static func forget(_ dashboard: UUID, in directory: URL = URL.applicationSupportDirectory) {
        try? FileManager.default.removeItem(at: folder(dashboard, in: directory))
    }

    func read() throws -> [CodeCommand] {
        do {
            let commands = try JSONDecoder().decode([CodeCommand].self, from: Data(contentsOf: file))
            guard commands.allSatisfy(\.valid) else { throw CodeFailure.invalid }
            return commands
        } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    func delete() throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }

    func save(_ commands: [CodeCommand]) throws {
        guard commands.allSatisfy(\.valid) else { throw CodeFailure.invalid }
        if commands.isEmpty { return try delete() }
        var directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try JSONEncoder().encode(commands).write(to: file, options: [.atomic, .completeFileProtection])
    }
}
