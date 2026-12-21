//
//  V2ProjectPins.swift
//  Conduit
//
//  A project page's Pinned section (FEATURE_MAP "Project pinboard"): the
//  notes, files and links pinned to the project's folder on the host, which
//  every new chat there starts with; the desktop's project page shows the
//  same ones. + pins a note, a link, a photo (Camera or Photo Library) or a
//  file; a row opens its note to edit, its file in Quick Look or its link,
//  and its menu and swipe have Edit and Unpin. Shown only on a plugin that
//  reports `project-pins`. stephenlthorn's desktop Project Knowledge
//  (desktop#2064) showed the need, kept on one Mac.
//

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct V2ProjectPins: View {
    let appState: AppState
    let board: ProjectPinActivity.Board
    let activity: ProjectPinActivity
    private var folder: String { board.folder }
    private var profile: String { board.profile }
    /// Changes when the page is pulled to refresh or reads itself again: the board is read again too.
    @Binding var refresh: Int

    private func active(_ lifetime: UUID) -> Bool {
        activity.canContinue(lifetime, board: board, dashboard: appState.activeDashboardID, connected: appState.isConnected)
    }

    @State private var pins: [ProjectPin]?
    @State private var failure: String?
    @State private var editing: PinDraft?
    @State private var importingFile = false
    @State private var takingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var pendingUnpin: ProjectPin?
    @State private var busy = false
    @State private var opening: String?
    @Environment(\.openURL) private var openURL

    private var client: ProjectPinsClient { appState.projectPinsClient }

    var body: some View {
        Group {
            header
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            if let pins, pins.isEmpty, failure == nil {
                Text("Pin notes, files and links every new chat in this project starts with.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 10, trailing: 16))
            }
            if let failure {
                Text(failure)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(pins ?? []) { pin in
                row(pin)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            }
        }
        .task(id: "\(folder)|\(profile)|\(appState.isConnected)|\(refresh)") { await reload() }
        .sheet(item: $editing) { draft in
            V2ProjectPinEditor(draft: draft) { fields in
                await save(draft, fields: fields)
            }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let lifetime = activity.lifetime
            Task { await pinFiles(urls, lifetime: lifetime) }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraCapture { image in
                guard let data = image.jpegData(compressionQuality: 0.85) else { return }
                let lifetime = activity.lifetime
                Task { await pinData(data, name: Self.photoName("jpg"), lifetime: lifetime) }
            }
            .ignoresSafeArea()
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            let lifetime = activity.lifetime
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    guard active(lifetime) else { return }
                    failure = AppLocalization.string("This file couldn't be opened.")
                    return
                }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                await pinData(data, name: Self.photoName(ext), lifetime: lifetime)
            }
        }
        .confirmationDialog(
            pendingUnpin.map { AppLocalization.string("Unpin \($0.title)?") } ?? "",
            isPresented: Binding(get: { pendingUnpin != nil }, set: { if !$0 { pendingUnpin = nil } }),
            titleVisibility: .visible
        ) {
            Button("Unpin", role: .destructive) {
                guard let pin = pendingUnpin else { return }
                pendingUnpin = nil
                Task { await change { try await client.remove(pin, folder: folder, profile: profile) } }
            }
            Button("Cancel", role: .cancel) { pendingUnpin = nil }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Label("Pinned", systemImage: "pin")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            if let count = pins?.count, count > 0 {
                Text(verbatim: "\(count)")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Menu {
                Button { editing = PinDraft(kind: .note) } label: { Label("Pin a note", systemImage: "note.text") }
                Button { editing = PinDraft(kind: .link) } label: { Label("Pin a link", systemImage: "link") }
                if CameraCapture.isAvailable {
                    Button { takingPhoto = true } label: { Label("Camera", systemImage: "camera") }
                }
                PhotosPicker(selection: $photo, matching: .any(of: [.images, .screenshots])) {
                    Label("Photo Library", systemImage: "photo.on.rectangle")
                }
                Button { importingFile = true } label: { Label("Pin a file", systemImage: "paperclip") }
            } label: {
                Image(systemName: "plus.circle")
                    .imageScale(.large)
            }
            .disabled(busy || !appState.isConnected)
            .accessibilityLabel(Text("Add"))
        }
    }

    private func row(_ pin: ProjectPin) -> some View {
        Button { open(pin) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: pin.systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: pin.title)
                        .scaledFont(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle = pin.subtitle {
                        Text(verbatim: subtitle)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if opening == pin.id { ProgressView() }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if pin.kind != .file {
                Button { editing = PinDraft(pin: pin) } label: { Label("Edit", systemImage: "pencil") }
            }
            Button(role: .destructive) { pendingUnpin = pin } label: { Label("Unpin", systemImage: "pin.slash") }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { pendingUnpin = pin } label: { Label("Unpin", systemImage: "pin.slash") }
        }
    }

    // MARK: - Reading and changing

    /// Reads the board; a change's failure stays shown through the read that follows it.
    private func reload(keeping kept: String? = nil) async {
        let lifetime = activity.lifetime
        guard active(lifetime) else { return }
        let token = activity.beginRead()
        do {
            let rows = try await client.list(folder: folder, profile: profile)
            guard activity.accepts(token), active(lifetime) else { return }
            pins = rows
            failure = kept
        } catch {
            // A read the next one replaced (a refresh, the 20 s tick) says nothing.
            guard activity.accepts(token), active(lifetime), !(error is CancellationError) else { return }
            failure = kept ?? Self.failureText(error)
        }
    }

    /// Runs one change, then reads the board again whatever happened; nil
    /// when it was made, else what went wrong.
    @discardableResult
    private func change(_ step: () async throws -> Void) async -> String? {
        let lifetime = activity.lifetime
        guard active(lifetime) else { return Self.failureText(DashboardTicketBridgeError.notReady) }
        busy = true
        defer { busy = false }
        var problem: String?
        do {
            try await step()
        } catch {
            problem = Self.failureText(error)
        }
        // A write may have reached the server during a reconnect. Ask the
        // current section to read again, but never resume the old queue.
        if lifetime == activity.lifetime {
            await reload(keeping: problem)
        } else if appState.activeDashboardID == board.dashboard {
            refresh += 1
        }
        return problem
    }

    private func save(_ draft: PinDraft, fields: [String: Any]) async -> String? {
        if let pin = draft.pin {
            return await change { try await client.edit(pin, fields: fields, folder: folder, profile: profile) }
        }
        var body = fields
        body["kind"] = draft.kind.rawValue
        body["by"] = Self.pinnedBy
        return await change { try await client.add(body, folder: folder, profile: profile) }
    }

    private func pinFiles(_ urls: [URL], lifetime: UUID) async {
        for url in urls {
            guard active(lifetime) else { return }
            // Its size first, inside the file's access scope: a file past the
            // host's limit (or one whose size can't be told) is never read.
            let read = await Task.detached(priority: .userInitiated) { () -> (tooLarge: Bool, data: Data?) in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // One whose size can't be told is treated as unreadable.
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return (false, nil) }
                guard size <= ProjectPinsClient.maxFileBytes else { return (true, nil) }
                return (false, try? Data(contentsOf: url))
            }.value
            guard active(lifetime) else { return }
            if read.tooLarge {
                failure = AppLocalization.string("Too large to open on this phone")
                return
            }
            guard let data = read.data else {
                failure = AppLocalization.string("This file couldn't be opened.")
                return
            }
            guard await pinData(data, name: url.lastPathComponent, lifetime: lifetime) else { return }
        }
    }

    @discardableResult
    private func pinData(_ data: Data, name: String, lifetime: UUID) async -> Bool {
        guard active(lifetime) else { return false }
        guard data.count <= ProjectPinsClient.maxFileBytes else {
            failure = AppLocalization.string("Too large to open on this phone")
            return false
        }
        let encoded = await Task.detached(priority: .userInitiated) { data.base64EncodedString() }.value
        guard active(lifetime) else { return false }
        let body: [String: Any] = ["kind": "file", "name": name, "data": encoded, "by": Self.pinnedBy]
        return await change { try await client.add(body, folder: folder, profile: profile) } == nil
    }

    private func open(_ pin: ProjectPin) {
        switch pin.kind {
        case .note, .link where pin.url == nil:
            editing = PinDraft(pin: pin)
        case .link:
            if let url = pin.url { openURL(url) }
        case .file:
            guard let path = pin.path, opening == nil else { return }
            opening = pin.id
            let resolver = GatewayMediaDataURLResolver(appState: appState, profile: profile)
            Task {
                defer { opening = nil }
                if await resolver.openStreamed(path, title: pin.title) { return }
                if case .downloaded(let download) = await resolver.file(for: path),
                   MediaPreviewPresenter.shared.present(downloaded: download) {
                    return
                }
                guard let dataURL = await resolver.dataURL(for: path),
                      await MediaPreviewPresenter.shared.present(dataURL: dataURL, filename: pin.title) else {
                    failure = AppLocalization.string("This file couldn't be opened.")
                    return
                }
            }
        }
    }

    // MARK: - Helpers

    private static var pinnedBy: String { UIDevice.current.localizedModel }

    static func photoName(_ ext: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Photo \(formatter.string(from: now)).\(ext)"
    }

    private static func failureText(_ error: Error) -> String {
        AppLocalization.string("Couldn’t update the pinboard: \(error.localizedDescription)")
    }
}

/// A note or a link being pinned or edited.
struct PinDraft: Identifiable {
    let id = UUID()
    var kind: ProjectPin.Kind
    var pin: ProjectPin?

    init(kind: ProjectPin.Kind) {
        self.kind = kind
    }

    init(pin: ProjectPin) {
        kind = pin.kind
        self.pin = pin
    }
}

/// A note's title and text, or a link's title, address and line.
struct V2ProjectPinEditor: View {
    let draft: PinDraft
    /// Saves; nil when saved, else what went wrong, which the sheet shows.
    let onSave: ([String: Any]) async -> String?
    @State private var problem: String?
    @State private var title: String
    @State private var text: String
    @State private var line: String
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(draft: PinDraft, onSave: @escaping ([String: Any]) async -> String?) {
        self.draft = draft
        self.onSave = onSave
        _title = State(initialValue: draft.pin?.title ?? "")
        _text = State(initialValue: (draft.kind == .note ? draft.pin?.text : draft.pin?.url?.absoluteString) ?? "")
        _line = State(initialValue: draft.pin?.line ?? "")
    }

    private var fields: [String: Any]? {
        ProjectPinsClient.fields(kind: draft.kind, title: title, text: text, line: line)
    }

    /// Why Save is off for a draft that has words in it.
    private var invalid: LocalizedStringKey? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, fields == nil else { return nil }
        if draft.kind == .note { return "A pinned note can be up to 8,000 characters." }
        return body.count > ProjectPinsClient.maxURL ? "A pinned link's address can be up to 2,048 characters."
            : "A link needs a valid http:// or https:// web address."
    }

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Text(verbatim: problem)
                        .foregroundStyle(.red)
                } else if let invalid {
                    Text(invalid)
                        .foregroundStyle(.secondary)
                }
                Section("Title") {
                    TextField("Title", text: $title)
                }
                if draft.kind == .note {
                    Section("Text") {
                        TextEditor(text: $text)
                            .frame(minHeight: 180)
                    }
                } else {
                    Section("Address") {
                        TextField(text: $text, prompt: Text(verbatim: "https://")) { Text("Address") }
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Section("Description") {
                        TextField("Description", text: $line)
                    }
                }
            }
            .navigationTitle(draft.kind == .note ? Text("Pin a note") : Text("Pin a link"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let fields else { return }
                        saving = true
                        Task {
                            problem = await onSave(fields)
                            saving = false
                            if problem == nil { dismiss() }
                        }
                    }
                    .disabled(fields == nil || saving)
                }
            }
        }
    }
}
