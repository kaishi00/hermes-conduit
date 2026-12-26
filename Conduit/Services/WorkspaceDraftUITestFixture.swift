#if DEBUG
import SwiftUI

/// The Folder tab's file sheet on a made-up host whose saves wait for
/// Finish Save, for driving edits made while one runs with no Hermes signed
/// in (`-conduitWorkspaceDraftFixture`). Refuse Save ends one as the host
/// does when the file changed, Time Out Save writes it but answers too late,
/// and Edit on Host changes the file meanwhile. DEBUG only.
struct WorkspaceDraftFixtureView: View {
    static let launchArgument = "-conduitWorkspaceDraftFixture"
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains(launchArgument) }

    @StateObject private var host = Host()

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 4) {
                HStack {
                    Button { host.end(.saved) } label: { Text(verbatim: "Finish Save") }
                        .accessibilityIdentifier("fixture.finishSave")
                    Button { host.end(.refused) } label: { Text(verbatim: "Refuse Save") }
                        .accessibilityIdentifier("fixture.refuseSave")
                    Button { host.end(.timedOut) } label: { Text(verbatim: "Time Out Save") }
                        .accessibilityIdentifier("fixture.timeOutSave")
                    Button { host.editOnHost() } label: { Text(verbatim: "Edit on Host") }
                        .accessibilityIdentifier("fixture.editOnHost")
                }
                Text(verbatim: host.saves.joined(separator: "|"))
                    .accessibilityIdentifier("fixture.saves")
            }
            .scaledFont(.caption2)
            .padding(8)
            if let file = host.file {
                WorkspaceFileSheet(explorer: host.explorer, entry: file)
                    .environmentObject(host.appState)
            }
            Spacer(minLength: 0)
        }
        .task { await host.open() }
    }

    @MainActor
    final class Host: ObservableObject {
        /// How a save ends: written; refused, the file having changed; or
        /// written with the answer too late (504).
        enum End { case saved, refused, timedOut }

        private static let root = "/fixture"
        private static let path = "/fixture/notes.txt"

        let appState: AppState
        let explorer = WorkspaceExplorer()
        private let bridge = DashboardTicketBridge(baseURL: "https://workspace-fixture.invalid", dashboardID: nil)
        @Published private(set) var file: WorkspaceEntry?
        /// The words each save sent, oldest first.
        @Published private(set) var saves: [String] = []
        private var text = "original"
        private var mtime = 100
        private var waiting: CheckedContinuation<End, Never>?
        /// The end tapped before the save reached the host.
        private var nextEnd: End?

        init() {
            let suite = "WorkspaceDraftFixture"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            appState = AppState(defaults: defaults, loadSavedConnection: false)
        }

        func open() async {
            guard file == nil else { return }
            // Requests go out as they do with the app in the background,
            // without the page, so this answers every one.
            bridge.webViewCanRun = { false }
            bridge.webKitCookiesForTesting = { _ in [] }
            if let cookie = HTTPCookie(properties: [.name: "session", .value: "fixture", .domain: "workspace-fixture.invalid", .path: "/"]) {
                bridge.backgroundIssuedCookies = [cookie]
            }
            bridge.loadWithoutPageForTesting = { [weak self] request in
                guard let self, let url = request.url else { throw URLError(.cancelled) }
                let answer = await self.answer(url.path, body: request.httpBody)
                let data = try JSONSerialization.data(withJSONObject: answer.body)
                guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil,
                                                     headerFields: ["Content-Type": "application/json"]) else {
                    throw URLError(.badServerResponse)
                }
                return (data, response)
            }
            appState.installDashboardTicketBridgeForTesting(bridge)
            appState.setNotifierPluginStateForTesting(.reported(version: "0.326.0", capabilities: [WorkspaceFilesClient.capability]))
            explorer.attach(appState)
            await explorer.open(root: Self.root, profile: appState.activeProfile)
            guard let entry = explorer.listed(Self.path) else { return }
            await explorer.view(entry)
            file = entry
        }

        func end(_ end: End) {
            guard let waiting else {
                nextEnd = end
                return
            }
            self.waiting = nil
            waiting.resume(returning: end)
        }

        /// Another app writes the file, and the folder is read again.
        func editOnHost() {
            text = "theirs"
            mtime += 1
            Task { await explorer.refresh() }
        }

        private var entry: [String: Any] {
            ["name": "notes.txt", "path": Self.path, "isDirectory": false, "size": text.utf8.count, "mtime": mtime]
        }

        private func answer(_ path: String, body: Data?) async -> (status: Int, body: [String: Any]) {
            if path.hasSuffix("/workspace/list") { return (200, ["ok": true, "path": Self.root, "entries": [entry]]) }
            if path.hasSuffix("/fs/read-text") {
                return (200, ["path": Self.path, "text": text, "byteSize": text.utf8.count, "language": "text"])
            }
            if path.hasSuffix("/fs/stat") { return (200, ["path": Self.path]) }
            guard path.hasSuffix("/workspace/save"), let body,
                  let sent = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let content = sent["content"] as? String else { return (200, ["ok": true, "entries": [Any]()]) }
            saves.append(content)
            // As the plugin does: a file newer than the one read is refused.
            if let expected = sent["expected_mtime"] as? Double, expected != Double(mtime) {
                return (409, ["detail": "The file changed on the host."])
            }
            let end: End
            if let next = nextEnd {
                nextEnd = nil
                end = next
            } else {
                end = await withCheckedContinuation { waiting = $0 }
            }
            if end == .refused { return (409, ["detail": "The file changed on the host."]) }
            text = content
            mtime += 1
            return end == .timedOut ? (504, ["detail": "The host took too long to answer."]) : (200, ["ok": true, "entry": entry])
        }
    }
}
#endif
