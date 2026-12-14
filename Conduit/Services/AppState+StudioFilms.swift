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
            }
        )
    }
}
