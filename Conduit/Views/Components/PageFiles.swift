//
//  PageFiles.swift
//  Conduit
//
//  The files a Live Page opens with `window.hermes.openFile(path)`: only one
//  the page's profile lists in its Artifacts, asked of the host each time,
//  and shown as a chat's file card shows it (HostFileOpener). One at a time.
//  What stops one is said here too, since the page may say nothing.
//

import SwiftUI

@MainActor
final class PageFiles: ObservableObject {
    /// The codes the page's promise rejects with, as on the desktop.
    enum Refusal: String {
        case badRequest = "bad_request"
        /// No tap in the page asked for it.
        case notAllowed = "not_allowed"
        /// No chat of the profile's lists the file.
        case notListed = "not_listed"
        case gone
        case tooLarge = "too_large"
        /// Another file is still opening.
        case busy
        /// Hermes can't be asked, or its Conduit plugin is older.
        case unavailable
    }

    enum Shown: Identifiable {
        case document(MarkdownDocument)
        case page(id: UUID, name: String, html: String)

        var id: String {
            switch self {
            case .document(let document): return "\(document.id)"
            case .page(let id, _, _): return id.uuidString
            }
        }
    }

    @Published var shown: Shown?
    /// Why the last file didn't open, and whether the alert says so now.
    @Published private(set) var failure: Refusal?
    @Published var saysFailure = false
    private var opening: Task<Refusal?, Never>?

    /// Opens `path` for the page: nil once it's open, else the refusal's code.
    func open(_ path: String?, client: PagesClient, files: GatewayMediaDataURLResolver?) async -> String? {
        guard opening == nil, shown == nil else { return Refusal.busy.rawValue }
        let task = Task { await fetch(path, client: client, files: files) }
        opening = task
        let refusal = await task.value
        // The page has gone: nothing is said over what's there now.
        guard opening == task else { return Refusal.unavailable.rawValue }
        opening = nil
        if let refusal {
            failure = refusal
            saysFailure = true
        }
        return refusal?.rawValue
    }

    /// The page is no longer on screen: a file still on its way doesn't open
    /// over whatever is.
    func leave() {
        opening?.cancel()
        opening = nil
    }

    private func fetch(_ path: String?, client: PagesClient, files: GatewayMediaDataURLResolver?) async -> Refusal? {
        // Asked for to its last character: a name can end in a space.
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .badRequest }
        let listed: ArtifactItem?
        do {
            listed = try await client.file(path)
        } catch DashboardTicketBridgeError.http(let status, _) where status == 400 {
            return .badRequest
        } catch {
            // A 404 is a plugin without the route.
            return .unavailable
        }
        guard !Task.isCancelled, let files else { return .unavailable }
        guard let item = listed, let path = item.path else { return .notListed }
        guard item.exists else { return .gone }
        if item.kind == .page, let dataURL = await files.dataURL(for: path) {
            let html = await Task.detached(priority: .userInitiated) {
                HTMLPreviewPage.decodedDocument(fromDataURL: dataURL)
            }.value
            guard !Task.isCancelled else { return .unavailable }
            if let html {
                shown = .page(id: UUID(), name: item.name, html: html)
                return nil
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        let opener = HostFileOpener(path: path, name: item.name, kind: GatewayMediaKind(path: path), files: files,
                                    trusted: item.source != .attached)
        let outcome = await opener.open()
        guard !Task.isCancelled else { return .unavailable }
        switch outcome {
        case .presented:
            return nil
        case .document(let document):
            shown = .document(document)
            return nil
        case .tooLarge:
            return .tooLarge
        case .failed:
            return .unavailable
        }
    }

    /// What the alert says.
    static func message(_ refusal: Refusal) -> String {
        switch refusal {
        case .gone: return AppLocalization.string("This file is no longer on your Hermes host.")
        case .tooLarge: return AppLocalization.string("Too large to open on this phone")
        default: return AppLocalization.string("Couldn't open this file")
        }
    }
}

extension View {
    /// Shows what a page opened over it, and what stopped a file.
    func showsPageFiles(_ files: PageFiles) -> some View {
        modifier(PageFilesPresenter(files: files))
    }
}

private struct PageFilesPresenter: ViewModifier {
    @ObservedObject var files: PageFiles

    func body(content: Content) -> some View {
        content
            .sheet(item: $files.shown) { shown in
                switch shown {
                case .document(let document): MarkdownDocumentSheet(document: document)
                case .page(_, let name, let html): HTMLPreviewSheet(name: name, html: html)
                }
            }
            .alert(Text(verbatim: files.failure.map(PageFiles.message) ?? ""),
                   isPresented: $files.saysFailure) {
                Button("OK", role: .cancel) {}
            }
            .onDisappear { files.leave() }
    }
}
