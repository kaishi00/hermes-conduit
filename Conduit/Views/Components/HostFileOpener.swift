//
//  HostFileOpener.swift
//  Conduit
//
//  Opens a file on the Hermes host as a chat's file card does: text, a
//  Markdown file and a table in the document sheet, a video or a sound as it
//  arrives, anything else downloaded into Quick Look (or the share sheet for
//  active content). A chat's file card and a Live Page's
//  `window.hermes.openFile` share it.
//

import SwiftUI

@MainActor
struct HostFileOpener {
    enum Outcome {
        /// Quick Look, the player or the share sheet is showing it.
        case presented
        /// The caller shows it in a MarkdownDocumentSheet.
        case document(MarkdownDocument)
        case tooLarge
        case failed
    }

    let path: String
    let name: String
    let kind: GatewayMediaKind
    /// The data URL read the caller was handed; the resolver's own without one.
    var dataURL: ((String) async -> String?)?
    let files: GatewayMediaDataURLResolver?
    /// False for a file the user sent: it's shown as it is, never edited,
    /// and its own `MEDIA:` lines load nothing, as in Artifacts.
    var trusted = true

    private var read: ((String) async -> String?)? {
        if let dataURL { return dataURL }
        guard let files else { return nil }
        return { path in await files.dataURL(for: path) }
    }

    /// The file itself, downloaded to disk, so a video over the 16 MB data
    /// URL ceiling still opens (#569); the data URL when the download is
    /// unavailable (an older Hermes, or no sign-in yet).
    func open() async -> Outcome {
        let fileKind = WorkspaceFileKind(name: AppState.workspaceName(path))
        let hermesText = kind == .document && (fileKind == .text || fileKind == .markdown)
            && files?.source == .hermes && !GroupRoomFilesClient.isStoredFile(at: path)
        var resolvedPath: String?
        if hermesText, !WorkspaceDocumentPolicy.isEnvironmentFile(path) {
            resolvedPath = await files?.resolvedDocumentPath(for: path)
            guard resolvedPath != nil, !Task.isCancelled else { return .failed }
        }
        if files?.source == .hermes,
           WorkspaceDocumentPolicy.isEnvironmentFile(path, resolvedPath: resolvedPath) {
            return .document(MarkdownDocument(name: name, path: path, text: "", gatewayMediaDataURL: nil,
                                              gatewayMediaFiles: nil, resolvedPath: resolvedPath))
        }
        if kind == .document, let document = await textDocument(resolvedPath: resolvedPath) {
            guard !Task.isCancelled else { return .failed }
            return .document(document)
        }
        guard !Task.isCancelled else { return .failed }
        if kind == .document, files?.source == .hermes,
           WorkspaceDocumentPolicy.isConfiguration(path, resolvedPath: resolvedPath) {
            return .document(MarkdownDocument(name: name, path: path, text: "",
                                              gatewayMediaDataURL: nil, gatewayMediaFiles: nil, resolvedPath: resolvedPath,
                                              revealFallback: {
                if case .presented = await openAsFile() { return true }
                return false
            }))
        }
        return await openAsFile()
    }

    private func openAsFile() async -> Outcome {
        if let files {
            // A video or a sound plays as it arrives, never downloaded whole first.
            if await files.openStreamed(path) { return Task.isCancelled ? .failed : .presented }
            guard !Task.isCancelled else { return .failed }
            switch await files.file(for: path) {
            case .downloaded(let download):
                let table = await DelimitedDocument.read(fileAt: download.file, name: name, filename: path)
                guard !Task.isCancelled else {
                    MediaPreviewPresenter.removeDirectory(download.directory)
                    return .failed
                }
                if let table {
                    MediaPreviewPresenter.removeDirectory(download.directory)
                    return .document(table)
                }
                return MediaPreviewPresenter.shared.present(downloaded: download) ? .presented : .failed
            case .tooLarge:
                return .tooLarge
            case .unavailable:
                break
            }
        }
        guard !Task.isCancelled, let read,
              let dataURL = await read(path), !Task.isCancelled else { return .failed }
        if let table = await DelimitedDocument.read(dataURL: dataURL, name: name, filename: path) {
            return .document(table)
        }
        guard !Task.isCancelled else { return .failed }
        return await MediaPreviewPresenter.shared.present(dataURL: dataURL, filename: path) ? .presented : .failed
    }

    /// The file's text for the document sheet, or nil for the usual viewer.
    private func textDocument(resolvedPath: String?) async -> MarkdownDocument? {
        guard let read else { return nil }
        let formatted = MarkdownArtifact.isMarkdown(path)
        let plain = WorkspaceFileKind(name: AppState.workspaceName(path)) == .text
        let editor = trusted && (formatted || plain) ? files?.documentEditor(for: path) : nil
        let readOriginal = { (path: String) in
            if let editor { return await editor.dataURL() }
            return await read(path)
        }
        let text: String?
        if formatted {
            text = await MarkdownArtifact.load(path: path, allowEmpty: editor != nil, dataURL: readOriginal)
        } else if plain && files?.source == .hermes && (editor != nil || WorkspaceDocumentPolicy.isConfiguration(path, resolvedPath: resolvedPath)) {
            text = await MarkdownArtifact.loadPlainText(path: path, dataURL: readOriginal)
        } else {
            return nil
        }
        guard let text else { return nil }
        return MarkdownDocument(name: name, path: path, text: text,
                                gatewayMediaDataURL: formatted && trusted ? read : nil,
                                gatewayMediaFiles: formatted && trusted ? files : nil, editor: editor, resolvedPath: resolvedPath)
    }
}
