//
//  MarkdownDocumentSheet.swift
//  Conduit
//
//  A Markdown artifact, drawn by the same renderer as the Folder's reader:
//  formatted by default, its source a tap away, and a system handoff to
//  another reader (MDReader on the user's iPad) from the toolbar.
//

import SwiftUI
import UIKit

/// The small decisions a Markdown artifact makes before it is drawn, kept
/// apart from the view so they can be tested without a window.
enum MarkdownArtifact {
    /// True for the names the Folder's reader draws as Markdown, on a
    /// Windows or a Mac host: the path's last component is the same.
    static func isMarkdown(_ name: String) -> Bool {
        let withoutQuery = name.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? name
        return WorkspaceFileKind(name: withoutQuery) == .markdown
    }

    /// The file's UTF-8 text from the dashboard's data URL, or nil when it
    /// is empty, not UTF-8, or larger than the reader's ceiling.
    static func text(from dataURL: String, maxBytes: Int = DataURLLimits.maxDecodedBytes) -> String? {
        guard let text = completeText(from: dataURL, maxBytes: maxBytes),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func completeText(from dataURL: String, maxBytes: Int = DataURLLimits.maxDecodedBytes) -> String? {
        guard let comma = dataURL.firstIndex(of: ",") else { return nil }
        let encoded = dataURL[dataURL.index(after: comma)...]
        if encoded.isEmpty { return DataURLLimits.isBoundedBase64DataURL(dataURL) ? "" : nil }
        guard encoded.utf8.count <= ((maxBytes + 2) / 3) * 4,
              let data = DataURLLimits.decodeBase64DataURL(dataURL),
              data.count <= maxBytes, !data.contains(0) else { return nil }
        return String(validating: data, as: UTF8.self)
    }

    /// Preserve the viewer for non-text and active content, and leave files
    /// with a known over-limit size to the streaming download.
    static func loadPlainText(path: String, dataURL: (String) async -> String?) async -> String? {
        guard let data = await dataURL(path), !Task.isCancelled,
              MediaPreviewPresenter.isPreviewable(filename: path, mimeType: MediaPreviewPresenter.mimeType(ofDataURL: data))
        else { return nil }
        return await Task.detached(priority: .userInitiated) { completeText(from: data) }.value
    }

    /// The Markdown file's text from the host, or nil when the reader can't
    /// draw it (too large, not UTF-8, gone) and the file's usual viewer
    /// should open it instead. A file known to be over the ceiling isn't
    /// fetched at all, so the fallback downloads it once.
    static func load(path: String, knownSize: Int64? = nil, allowEmpty: Bool = false,
                     dataURL: (String) async -> String?) async -> String? {
        if let knownSize, knownSize > Int64(DataURLLimits.maxDecodedBytes) { return nil }
        guard let url = await dataURL(path), !Task.isCancelled else { return nil }
        // Up to 16 MB of base64 to decode: off the main actor.
        return await Task.detached(priority: .userInitiated) {
            allowEmpty ? completeText(from: url) : text(from: url)
        }.value
    }

    /// The name the Open In and Share copy is staged under: the title when
    /// it names a Markdown file, else the host path's own name, so a file
    /// card labelled "Report" still hands over `PLAN.md` and the system
    /// offers Markdown readers for it.
    static func handoffName(title: String, path: String) -> String {
        isMarkdown(title) ? title : MediaPreviewPresenter.sanitizedFilename(path)
    }
}

/// What a Markdown sheet opens on: the file's name and text, and where its
/// own pictures load from.
struct MarkdownDocument: Identifiable {
    let id = UUID()
    let name: String
    /// The file's path on the host, for the handoff copy's name.
    let path: String
    let text: String
    let gatewayMediaDataURL: ((String) async -> String?)?
    let gatewayMediaFiles: GatewayMediaDataURLResolver?
    var editor: WorkspaceDocumentEditing?
    var line: Int?
    var resolvedPath: String?
    var revealFallback: (() async -> Bool)?
}

/// A Markdown file from Artifacts. The reader is `MarkdownText`, so the
/// file gets the chat's headings, tables, code, task lists and callouts
/// rather than Quick Look's plain text. The staged copy in the toolbar is
/// what `Open` hands to another app and `Share` sends on.
struct MarkdownDocumentSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let name: String
    let path: String
    @State private var text: String
    @State private var resolvedPath: String?
    /// Where the file's own `MEDIA:` pictures and file cards load from.
    let gatewayMediaDataURL: ((String) async -> String?)?
    /// Downloads a large file card's file; nil keeps cards on data URLs.
    let gatewayMediaFiles: GatewayMediaDataURLResolver?
    let editor: WorkspaceDocumentEditing?
    let line: Int?
    let revealFallback: (() async -> Bool)?

    @State private var revealsConfiguration = false
    @State private var draft: WorkspaceDocumentEditing.Draft?
    @State private var openingEditor = false
    @State private var openTask: Task<Void, Never>?
    @State private var saving = false
    @State private var confirmsSave = false
    @State private var confirmsConflictReplacement = false
    @State private var confirmsDiscard = false
    @State private var editFailure: String?

    private var formatted: Bool { MarkdownArtifact.isMarkdown(path) }
    /// A CSV or TSV file's text as a table; nil shows the text.
    private var table: DelimitedTable? { tables.table(path: path, text: text) }
    private var isEnvironmentFile: Bool { WorkspaceDocumentPolicy.isEnvironmentFile(path, resolvedPath: resolvedPath) }
    private var isConfiguration: Bool { WorkspaceDocumentPolicy.isConfiguration(path, resolvedPath: resolvedPath) }
    private var isHidden: Bool { isConfiguration && !revealsConfiguration }
    private var shareText: String? { isEnvironmentFile || isHidden || draft != nil || revealFallback != nil ? nil : text }

    /// The file's pictures, which a tapped one pages through, rather than
    /// the chat's the sheet was opened over.
    @State private var imageGallery = ImageGallerySource()
    @State private var showsSource = false
    @State private var tables = DelimitedTableReader()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shareURL: URL?
    @State private var shareDirectory: URL?
    @State private var shareFailed = false
    @State private var saveFailed = false
    /// The copy Save is making for the Files picker: one at a time, and
    /// cancelled if the reader closes first, so no picker opens after it.
    @State private var saveTask: Task<Void, Never>?

    init(document: MarkdownDocument) {
        name = document.name
        path = document.path
        _text = State(initialValue: document.text)
        _resolvedPath = State(initialValue: document.resolvedPath)
        gatewayMediaDataURL = document.gatewayMediaDataURL
        gatewayMediaFiles = document.gatewayMediaFiles
        editor = document.editor
        line = document.line
        revealFallback = document.revealFallback
        _showsSource = State(initialValue: document.line != nil)
    }

    /// The editor's text. Cancel, Discard Draft and a finished Save set
    /// `draft` to nil while the editor's text view can still read its
    /// binding once more; a `Binding($draft)` unwrap traps there (SIGTRAP in
    /// ForceUnwrapping, builds 301-306), so this one reads empty and drops
    /// the write instead.
    private var draftText: Binding<String> {
        Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 })
    }

    var body: some View {
        NavigationStack {
            Group {
                if isEnvironmentFile {
                    WorkspaceEnvironmentFileNotice()
                } else if isHidden || revealFallback != nil {
                    ConfigurationFileNotice(reveal: revealContents)
                        .disabled(openingEditor)
                } else if draft != nil {
                    Group {
                        if formatted {
                            MarkdownDocumentEditor(text: draftText)
                        } else {
                            WorkspaceCodeEditor(text: draftText, language: "text")
                        }
                    }
                    .disabled(saving)
                } else if formatted && !showsSource {
                    reader
                } else if !showsSource, let table {
                    DelimitedTableView(table: table, model: tables.model(for: table, at: path))
                } else {
                    source
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle(Text(verbatim: name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        // Wide tables and code read better sideways (issue 5184).
        .turnsWithPhone()
        .interactiveDismissDisabled(openingEditor || saving || draft?.hasChanges == true)
        .task(id: shareText) {
            removeShareDirectory()
            if let shareText { await stageForSharing(shareText) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { revealsConfiguration = false }
        }
        .alert(AppLocalization.string("Replace this file?", table: .chat), isPresented: $confirmsSave) {
            Button(AppLocalization.string("Replace It", table: .chat), role: .destructive) { save() }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) {}
        }
        .alert(AppLocalization.string("This file changed on your Hermes host", table: .chat),
               isPresented: $confirmsConflictReplacement) {
            Button(AppLocalization.string("Replace It", table: .chat), role: .destructive) {
                save(replacingChangedFile: true)
            }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) {}
        } message: {
            Text("It changed after you opened it. Replace it with your version, or keep editing and copy what you need.")
        }
        .alert(AppLocalization.string("Discard unsaved changes?"), isPresented: $confirmsDiscard) {
            Button(AppLocalization.string("Discard Draft"), role: .destructive) { draft = nil }
            Button(AppLocalization.string("Keep Editing", table: .chat), role: .cancel) {}
        }
        .alert(draft == nil ? AppLocalization.string("Couldn't open this file") : AppLocalization.string("Couldn't save"),
               isPresented: Binding(
            get: { editFailure != nil }, set: { if !$0 { editFailure = nil } }
        )) {
            Button(AppLocalization.string("OK"), role: .cancel) {}
        } message: {
            Text(verbatim: editFailure ?? "")
        }
        .onDisappear {
            openTask?.cancel()
            saveTask?.cancel()
            saveTask = nil
            removeShareDirectory()
        }
        .alert(AppLocalization.string("Couldn't open the share sheet. Try again."), isPresented: $shareFailed) {
            Button(AppLocalization.string("OK"), role: .cancel) {}
        }
        .alert(AppLocalization.string("Couldn't save the file. Try again."), isPresented: $saveFailed) {
            Button(AppLocalization.string("OK"), role: .cancel) {}
        }
    }

    private var reader: some View {
        ScrollView {
            let _ = imageGallery.update { [text, gatewayMediaFiles, gatewayMediaDataURL] in
                ChatImageGallery.markdownItems(text, resolver: gatewayMediaFiles,
                                               recognizesGatewayMedia: gatewayMediaDataURL != nil,
                                               dataURL: gatewayMediaDataURL)
            }
            MarkdownText(source: text, gatewayMediaDataURL: gatewayMediaDataURL, keepsLineBreaks: false)
                .environment(\.gatewayMediaFiles, gatewayMediaFiles)
                .environment(\.imageGallery, imageGallery)
                // Opened from a chat kept beside, it isn't one of its rows:
                // its links, text and code take taps.
                .environment(\.markdownTapsCardsOnly, false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }

    private var source: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                WorkspaceCodeText(text: text, highlight: line)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .task {
                guard let line else { return }
                proxy.scrollTo(WorkspaceCodeText.lineID(line), anchor: .center)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if let draft {
                Button(AppLocalization.string("Cancel")) {
                    if draft.hasChanges { confirmsDiscard = true } else { self.draft = nil }
                }
                .disabled(saving)
            } else {
                Button(AppLocalization.string("Done")) { dismiss() }
                    .disabled(openingEditor)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if isConfiguration && revealsConfiguration {
                Button(AppLocalization.string("Hide Contents", table: .chat), systemImage: "eye.slash") {
                    revealsConfiguration = false
                }
                .labelStyle(.iconOnly)
            }
            if openingEditor || saving {
                ProgressView()
            } else if let draft, !isHidden {
                Button(AppLocalization.string("Save")) {
                    if isConfiguration { confirmsSave = true } else { save() }
                }
                .disabled(!draft.hasChanges)
                .keyboardShortcut("s", modifiers: .command)
            } else if editor != nil && text.utf8.count <= WorkspaceDocumentEditing.maxBytes && !isHidden {
                Button(AppLocalization.string("Edit"), action: beginEditing)
            }
            if !isHidden && !isEnvironmentFile && draft == nil && (formatted || table != nil) {
                Button {
                    withAnimation(formatted || reduceMotion ? nil : .easeOut(duration: 0.16)) { showsSource.toggle() }
                } label: {
                    Image(systemName: !showsSource ? "chevron.left.forwardslash.chevron.right"
                                      : formatted ? "doc.richtext" : "tablecells")
                }
                .accessibilityIdentifier("document.source")
                .accessibilityLabel(showsSource ? AppLocalization.string("Show Formatted", table: .chat) : AppLocalization.string("Show Source", table: .chat))
            }
            if let shareURL, shareText != nil {
                Menu {
                    // The system's Open In menu lists the apps that read
                    // Markdown, MDReader among them. Share is the fallback
                    // for a reader that only registers a Share extension.
                    Button {
                        if !MediaPreviewPresenter.shared.presentOpenIn(fileURL: shareURL) {
                            share(shareURL)
                        }
                    } label: {
                        Label(AppLocalization.string("Open"), systemImage: "arrow.up.forward.app")
                    }
                    // Not a ShareLink: inside a Menu on iPad its popover
                    // has nothing left to anchor to and never shows (2701).
                    Button {
                        share(shareURL)
                    } label: {
                        Label(AppLocalization.string("Share"), systemImage: "square.and.arrow.up")
                    }
                    // A copy saved straight to Files, without the share
                    // sheet (issue 1809). The picker gets its own copy: this
                    // sheet removes its staged file when it leaves the screen.
                    Button {
                        guard saveTask == nil else { return }
                        saveTask = Task {
                            let saved = await MediaPreviewPresenter.shared.presentSaveToFiles(copyOf: shareURL)
                            if !saved, !Task.isCancelled { saveFailed = true }
                            saveTask = nil
                        }
                    } label: {
                        Label(AppLocalization.string("Save to Files"), systemImage: "folder")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(AppLocalization.string("Share"))
            }
        }
    }

    private func revealContents() {
        guard let revealFallback else {
            revealsConfiguration = true
            return
        }
        guard !openingEditor else { return }
        openingEditor = true
        openTask = Task {
            defer {
                openingEditor = false
                openTask = nil
            }
            let shown = await revealFallback()
            if !shown, !Task.isCancelled {
                editFailure = AppLocalization.string("This file couldn't be opened.")
            }
        }
    }

    private func beginEditing() {
        guard let editor, !openingEditor else { return }
        openingEditor = true
        openTask = Task {
            defer {
                openingEditor = false
                openTask = nil
            }
            do {
                let fresh = try await editor.open()
                guard !Task.isCancelled else { return }
                guard let fresh else {
                    editFailure = AppLocalization.string("This file couldn't be opened for editing.", table: .chat)
                    return
                }
                // The preview may be older than the live file being edited.
                if resolvedPath != fresh.resolvedPath { revealsConfiguration = false }
                resolvedPath = fresh.resolvedPath
                text = fresh.original
                draft = fresh
            } catch {
                if !Task.isCancelled { editFailure = UserFacingError.message(for: error) }
            }
        }
    }

    private func save(replacingChangedFile: Bool = false) {
        guard let editor, let draft, draft.hasChanges, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let savedVersion: Date?
                var sent = false
                do {
                    savedVersion = try await editor.save(draft, replacingChangedFile: replacingChangedFile) { sent = true }
                } catch where sent && !WorkspaceSaveOutcome.refused(error) {
                    // The host may have written it all the same: the file is
                    // read again before a draft put back to the original
                    // counts as unchanged (issue 5372).
                    let now = await WorkspaceSaveOutcome.readBack { await editor.onHost() }
                    let outcome = WorkspaceSaveOutcome(sent: draft.text, before: draft.original, now: now?.text)
                    guard outcome == .landed else {
                        self.draft?.unsettled = outcome.unsettled(sent: draft.text, before: draft.original,
                                                                  earlier: draft.unsettled)
                        throw error
                    }
                    savedVersion = now?.version
                    editor.didSave()
                }
                text = draft.text
                guard let newerText = self.draft?.text, newerText != draft.text else {
                    self.draft = nil
                    return
                }
                // More was typed while the save ran. A host that took the
                // save without saying the file's date is asked for it, so the
                // next save isn't refused over this one (issue 4074).
                var version = savedVersion
                if version == nil { version = await editor.versionOnHost(holding: draft.text) }
                // Editing ended while the host was asked: nothing to keep.
                guard let typed = self.draft?.text else { return }
                self.draft = .init(original: draft.text, version: version ?? draft.version,
                                   resolvedPath: draft.resolvedPath, text: typed)
            } catch DashboardTicketBridgeError.http(status: 409, _) {
                confirmsConflictReplacement = true
            } catch {
                editFailure = UserFacingError.message(for: error)
            }
        }
    }

    /// The system share sheet for the staged copy, or an alert when it
    /// can't open (the copy is gone, or there's no screen to present from).
    private func share(_ url: URL) {
        if !MediaPreviewPresenter.shared.presentShare(fileURL: url) {
            shareFailed = true
        }
    }

    /// Writes the text to a temporary `.md` so Open and Share hand over a
    /// real file, named as the artifact was, rather than a bare string.
    @MainActor
    private func stageForSharing(_ text: String) async {
        // Touch the presenter first: its one-time sweep clears a previous
        // run's preview directories before this sheet adds one.
        _ = MediaPreviewPresenter.shared.stagingDirectory
        let name = formatted ? MarkdownArtifact.handoffName(title: name, path: path)
            : MediaPreviewPresenter.sanitizedFilename(path)
        let staged = await Task.detached(priority: .utility) {
            MediaPreviewPresenter.stage(text: text, filename: name)
        }.value
        guard !Task.isCancelled else {
            if let staged { MediaPreviewPresenter.removeDirectory(staged.directory) }
            return
        }
        guard let staged else { return }
        shareDirectory = staged.directory
        shareURL = staged.file
    }

    private func removeShareDirectory() {
        if let shareDirectory {
            try? FileManager.default.removeItem(at: shareDirectory)
        }
        shareDirectory = nil
        shareURL = nil
    }
}

struct ConfigurationFileNotice: View {
    let reveal: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(AppLocalization.string("Contents Hidden", table: .chat), systemImage: "eye.slash")
        } actions: {
            Button(AppLocalization.string("Reveal Contents", table: .chat), action: reveal)
        }
    }
}

struct WorkspaceEnvironmentFileNotice: View {
    var body: some View {
        ContentUnavailableView {
            Label(AppLocalization.string("Couldn't open this file"), systemImage: "lock")
        } description: {
            Text(AppLocalization.string("Hermes protects environment files. For a Hermes provider or tool key, use its settings in Conduit.", table: .chat))
        }
    }
}
