#if DEBUG
import SwiftUI

/// The Folder tab's file sheet on a made-up host whose saves wait for
/// Finish Save, for driving edits made while one runs with no Hermes signed
/// in (`-conduitWorkspaceDraftFixture`). DEBUG only.
struct WorkspaceDraftFixtureView: View {
    static let launchArgument = "-conduitWorkspaceDraftFixture"
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains(launchArgument) }

    @StateObject private var host = Host()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { host.finishSave() } label: { Text(verbatim: "Finish Save") }
                    .accessibilityIdentifier("fixture.finishSave")
                Text(verbatim: host.saves.joined(separator: "|"))
                    .accessibilityIdentifier("fixture.saves")
            }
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
        private var waiting: CheckedContinuation<Void, Never>?
        /// Finish Save tapped before the save reached the host.
        private var finishesNext = false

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
                let data = try JSONSerialization.data(withJSONObject: answer)
                guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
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

        func finishSave() {
            guard let waiting else {
                finishesNext = true
                return
            }
            self.waiting = nil
            waiting.resume()
        }

        private var entry: [String: Any] {
            ["name": "notes.txt", "path": Self.path, "isDirectory": false, "size": text.utf8.count, "mtime": mtime]
        }

        private func answer(_ path: String, body: Data?) async -> [String: Any] {
            if path.hasSuffix("/workspace/list") { return ["ok": true, "path": Self.root, "entries": [entry]] }
            if path.hasSuffix("/fs/read-text") {
                return ["path": Self.path, "text": text, "byteSize": text.utf8.count, "language": "text"]
            }
            if path.hasSuffix("/fs/stat") { return ["path": Self.path] }
            guard path.hasSuffix("/workspace/save"), let body,
                  let sent = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let content = sent["content"] as? String else { return ["ok": true, "entries": [Any]()] }
            saves.append(content)
            if finishesNext {
                finishesNext = false
            } else {
                await withCheckedContinuation { waiting = $0 }
            }
            text = content
            mtime += 1
            return ["ok": true, "entry": entry]
        }
    }
}
#endif
