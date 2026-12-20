import Foundation

/// A confirmed End terminal outlives the Code page that asked for it.
///
/// While the host answers the DELETE, every viewer of that shell pauses input,
/// and a refusal is kept until the next viewer that shows the shell can say so.
/// Keys name a shell within its saved dashboard, host and profile: another
/// dashboard or profile is another host's shell.
@MainActor
final class CodeEndGate {
    private var pending: Set<String> = []
    private var refused: Set<String> = []
    private var watchers: [String: [UUID: @MainActor () -> Void]] = [:]

    static func key(_ shell: CodeShell, _ workspace: CodeWorkspace) -> String {
        "\(workspace.dashboard.uuidString)|\(workspace.baseURL)|\(workspace.profile)|\(shell.id)"
    }

    func isPending(_ key: String) -> Bool { pending.contains(key) }

    /// Tests only: how many watchers are registered across all shells.
    var watcherCount: Int { watchers.values.reduce(0) { $0 + $1.count } }

    /// Claims the shell for End; false when its End is already out.
    func begin(_ key: String) -> Bool {
        guard !pending.contains(key) else { return false }
        pending.insert(key)
        refused.remove(key)
        announce(key)
        return true
    }

    /// The host answered. A refusal stays for the next visible viewer to show once.
    func finish(_ key: String, refused didRefuse: Bool) {
        pending.remove(key)
        if didRefuse { refused.insert(key) }
        announce(key)
    }

    /// Reports a refusal once it has been shown.
    func takeRefusal(_ key: String) -> Bool {
        refused.remove(key) != nil
    }

    /// Calls `change` when the shell's End starts or settles.
    func watch(_ key: String, _ change: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        watchers[key, default: [:]][token] = change
        return token
    }

    func unwatch(_ key: String, _ token: UUID) {
        watchers[key]?[token] = nil
        if watchers[key]?.isEmpty == true { watchers[key] = nil }
    }

    private func announce(_ key: String) {
        guard let changes = watchers[key] else { return }
        for change in Array(changes.values) { change() }
    }
}
