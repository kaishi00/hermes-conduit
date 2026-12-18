//
//  AppState+StudioFilms.swift
//  Conduit
//
//  Conduit Studio on the phone (StudioFilmsClient): the films Conduit for
//  desktop keeps a copy of on the dashboard on screen's host, opened from
//  Bots Home.
//

import Foundation

extension AppState {
    /// Whether the host's notifier plugin keeps Studio's films.
    var supportsStudioFilms: Bool {
        notifierPlugin.reports(StudioFilmsClient.capability)
    }

    /// Where the phone keeps the previews it plays; Studio removes it when it closes.
    static var studioPreviewsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("StudioPreviews", isDirectory: true)
    }

    /// Lets every preview go: the folder is moved aside at once, so a download from here on lands in a fresh one
    /// that no earlier visit's clearing can reach, and what was moved aside (this time's, and any a close left
    /// behind) is removed off the main actor.
    static func clearStudioPreviews() async {
        let temp = FileManager.default.temporaryDirectory
        let aside = temp.appendingPathComponent("\(studioPreviewsGonePrefix)\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.moveItem(at: studioPreviewsDirectory, to: aside)
        let prefix = studioPreviewsGonePrefix
        await Task.detached(priority: .utility) {
            let gone = (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? []
            for url in gone where url.lastPathComponent.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: url)
            }
        }.value
    }

    nonisolated static let studioPreviewsGonePrefix = "StudioPreviews-gone-"

    /// The films on the dashboard on screen's host.
    var studioFilmsClient: StudioFilmsClient {
        let visit = dashboardSwitchGeneration
        let bridge: @MainActor () throws -> DashboardTicketBridge = { [weak self] in
            // A request a switch outdated would read or write another host's film of the same id.
            guard let self, visit == self.dashboardSwitchGeneration, let bridge = self.dashboardTicketBridge else {
                throw DashboardTicketBridgeError.notReady
            }
            return bridge
        }
        return StudioFilmsClient(
            request: { path, method, body in
                try await bridge().requestJSON(path: path, method: method, body: body,
                                               timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
            },
            download: { path, filename, maxBytes in
                let root = Self.studioPreviewsDirectory
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                return try await bridge().downloadFile(path: path, filename: filename, into: root, maxBytes: maxBytes).file
            },
            upload: { path, file in
                try await bridge().uploadFile(path: path, file: file)
            },
            stream: { path, filename in
                try await bridge().streamedAsset(path: path, filename: filename)
            }
        )
    }
}
