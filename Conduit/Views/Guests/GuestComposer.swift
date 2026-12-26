//
//  GuestComposer.swift
//  Conduit
//
//  A guest chat's composer (Chat mockup): the words, Send or Stop while a reply
//  runs, and for an owner whose plugin takes files (stage 3) the + menu
//  (Photos, Camera, File), the staged files with a remove each, and the mic,
//  held to record a voice message. A paste too long for a guest's message
//  goes as a text file there, and is left out with a notice elsewhere.
//  A refused message's words go back in the box, or wait above it when the
//  next message was begun meanwhile.
//

import PhotosUI
import UniformTypeIdentifiers
import SwiftUI

struct GuestComposer: View {
    @ObservedObject var model: GuestChatModel
    @ObservedObject var uploads: GuestUploads
    @ObservedObject private var recorder = VoiceMessageRecorder.shared
    @Binding var draft: String
    @State private var photos: [PhotosPickerItem] = []
    /// The mic is held. Ends on a lift and on a system cancel (an alert, a call), which skip `onEnded`.
    @GestureState private var holdingMic = false
    /// The session id this composer started its take with. The recorder is shared with the full
    /// app's composers, so a take this chat didn't start is never stopped, sent or thrown away here.
    @State private var takeSession: String?
    @State private var choosingPhotos = false
    @State private var choosingFile = false
    @State private var usingCamera = false
    /// Photos still being received from the picker: Send waits for them, as for a file still copying.
    @State private var importingPhotos = 0
    /// Dropped words still loading: Send waits for them too, so they go with this message.
    @State private var loadingDrops = 0
    @State private var isFocused = false
    /// What this chat's box held when it was closed is taken once, as it opens.
    @State private var openedOnce = false
    @State private var fieldRef = ReturnKeyFieldRef()

    init(model: GuestChatModel, draft: Binding<String>) {
        self.model = model
        self.uploads = model.uploads
        _draft = draft
    }

    /// Send waits for a file still being copied or sent.
    static func canSend(draft: String, items: [GuestUploadItem], sending: Bool, importing: Bool = false) -> Bool {
        guard !sending, !importing else { return false }
        if items.contains(where: { if case .sending = $0.state { return true } else { return false } }) { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !items.isEmpty
    }

    /// The microphone is offered in an empty box only: a recording that was refused waits there, so a newer one
    /// can't be made beside it, and the next text never takes along one the guest has replaced (issue 5441).
    static func offersMic(draft: String, items: [GuestUploadItem], importing: Bool = false) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && items.isEmpty && !importing
    }

    var body: some View {
        VStack(spacing: 6) {
            if !model.unsent.isEmpty { notSent(model.unsent) }
            if model.takesFiles, !uploads.items.isEmpty { staged }
            HStack(alignment: .bottom, spacing: 10) {
                if model.takesFiles { plus }
                field
                if model.runningTurn != nil {
                    Button {
                        Task { await model.stop() }
                    } label: {
                        Image(systemName: "stop.circle.fill").scaledFont(.title)
                    }
                    .accessibilityLabel(Text(AppLocalization.string("Stop")))
                    .accessibilityIdentifier("guest.stop")
                } else if model.takesFiles, Self.offersMic(draft: draft, items: uploads.items, importing: importingPhotos > 0),
                          loadingDrops == 0 || (ownsTake && recorder.phase != .idle) {
                    mic
                } else {
                    send
                }
            }
        }
        .tint(.conduitAccent)
        .animation(.easeOut(duration: 0.2), value: model.unsent)
        .onAppear {
            guard !openedOnce else { return }
            openedOnce = true
            if draft.isEmpty { draft = model.boxWords }
            takeRefusedWords()
        }
        .onChange(of: draft) { _, words in model.boxWords = words }
        .onChange(of: model.unsent.count) { before, now in
            if now > before { takeRefusedWords() }
        }
        // A recording this chat left unsent goes with it, so the shared microphone is free again.
        .onDisappear { if ownsTake, recorder.phase != .idle { recorder.cancel() } }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, maxSelectionCount: max(1, GuestFilesProtocol.maxFilesPerSend - uploads.items.count),
                      matching: .any(of: [.images, .videos, .screenshots]))
        .onChange(of: photos) { _, picked in
            guard !picked.isEmpty else { return }
            photos = []
            importingPhotos += 1
            Task {
                await stagePhotos(picked)
                importingPhotos -= 1
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { @MainActor in
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    await model.stage(url, name: url.lastPathComponent)
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
            }
        }
        .fullScreenCover(isPresented: $usingCamera) {
            CameraCapture { image in
                guard let data = image.jpegData(compressionQuality: 0.9) else { return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
                guard (try? data.write(to: url)) != nil else { return }
                Task { @MainActor in
                    await model.stage(url, name: "Photo.jpg")
                    try? FileManager.default.removeItem(at: url)
                }
            }
            .ignoresSafeArea()
        }
    }

    /// The shared composer field, which checks what a paste or drop brings before laying it out.
    private var field: some View {
        let placeholder = String(format: AppLocalization.string("Message %@", table: .rooms), model.bot.name)
        return ReturnKeyTextEditor(
            text: $draft,
            isFocused: $isFocused,
            accessibilityLabel: placeholder,
            accessibilityIdentifier: "guest.composer",
            maxLines: 6,
            // In UTF-16 units, where the owner counts scalars: what fits here always fits a message,
            // and an emoji, two units, is what costs the field most (20,000 froze it for seconds).
            fieldLimit: GuestSession.maxText,
            canSubmitFromReturn: canSendNow,
            onSubmitFromReturn: {
                guard canSendNow else { return false }
                sendDraft()
                return true
            },
            onLongTextPaste: { text, fitsField in fitsField ? .field : model.takeLongPaste(text) },
            onDropLoading: { loading in loadingDrops += loading ? 1 : -1 },
            fieldRef: fieldRef
        )
        .background(alignment: .topLeading) {
            if draft.isEmpty {
                ComposerPlaceholderText(text: placeholder)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var canSendNow: Bool {
        model.runningTurn == nil
            && Self.canSend(draft: draft, items: uploads.items, sending: model.sending,
                             importing: importingPhotos > 0 || loadingDrops > 0)
    }

    private func sendDraft() {
        let text = draft
        draft = ""
        // Now, not with the next redraw: a chat closed at once must not open with words it sent.
        model.boxWords = ""
        Task {
            // Refused (busy, too long, a file the owner didn't take, unreachable): the words come back.
            if !(await model.send(text)) { model.keepUnsent(text) }
        }
    }

    /// Refused words go back in an empty box. One with the next message begun is left alone, its
    /// words, cursor and half-typed characters too: the refused ones wait above it.
    private func takeRefusedWords() {
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let text = model.takeUnsent(newest: true) else { return }
        draft = text
        model.boxWords = text
    }

    private func putBack() {
        guard let text = model.takeUnsent() else { return }
        draft = GuestSession.joined(fieldRef.settledText() ?? draft, text)
        isFocused = true
    }

    /// Words that didn't go, waiting while the box holds newer ones: one row, however many were
    /// refused. Nothing here is ever sent by itself.
    private func notSent(_ words: [String]) -> some View {
        // Long ones are only shown by their start.
        let start = String(words.map { $0.prefix(200) }.joined(separator: "\n").prefix(200))
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: AppLocalization.string("Not sent", table: .rooms))
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
                Text(verbatim: start).scaledFont(.caption).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(AppLocalization.string("Put back")) { putBack() }
                .scaledFont(.caption.weight(.semibold))
                .accessibilityIdentifier("guest.unsent.putBack")
            Button {
                model.takeUnsent()
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: String(format: AppLocalization.string("Remove %@"), start)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .transition(.opacity)
    }

    private var send: some View {
        Button {
            sendDraft()
        } label: {
            Image(systemName: "arrow.up.circle.fill").scaledFont(.title)
        }
        .disabled(!canSendNow)
        .accessibilityLabel(Text(AppLocalization.string("Send")))
        .accessibilityIdentifier("guest.send")
    }

    private var plus: some View {
        Menu {
            Button { choosingPhotos = true } label: {
                Label(AppLocalization.string("Photo Library"), systemImage: "photo.on.rectangle")
            }
            if CameraCapture.isAvailable {
                Button { usingCamera = true } label: {
                    Label(AppLocalization.string("Camera"), systemImage: "camera")
                }
            }
            Button { choosingFile = true } label: {
                Label(AppLocalization.string("Document"), systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus.circle.fill").scaledFont(.title)
        }
        .disabled(uploads.items.count >= GuestFilesProtocol.maxFilesPerSend || model.sending)
        .accessibilityLabel(Text(AppLocalization.string("Attach")))
        .accessibilityIdentifier("guest.attach")
    }

    /// Held to record; let go to send. A recording too short to be a message is thrown away.
    private var mic: some View {
        let recording = ownsTake && (recorder.phase == .recording || recorder.phase == .starting)
        return Image(systemName: recording ? "waveform.circle.fill" : "mic.circle.fill")
            .scaledFont(.title)
            .foregroundStyle(recording ? Color.red : Color.conduitAccent)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($holdingMic) { _, holding, _ in holding = true }
                .onChanged { _ in
                    guard recorder.phase == .idle, !model.sending else { return }
                    let session = "guest:" + (model.chat ?? "new") + ":" + UUID().uuidString
                    takeSession = session
                    Task { await recorder.start(sessionID: session) }
                })
            .onChange(of: holdingMic) { _, holding in
                if !holding { Task { await finishRecording() } }
            }
            .accessibilityLabel(Text(AppLocalization.string("Hold to record a voice message", table: .rooms)))
            .accessibilityIdentifier("guest.mic")
            .overlay(alignment: .top) {
                if showsRecorderError, let error = recorder.errorMessage {
                    Text(verbatim: error).scaledFont(.caption2).foregroundStyle(.secondary).fixedSize().offset(y: -22)
                }
            }
    }

    private var staged: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(uploads.items) { item in
                    HStack(spacing: 6) {
                        Image(systemName: item.kind == .image ? "photo" : item.kind == .audio ? "waveform" : "doc")
                        Text(verbatim: PastedText.shownName(item.name)).lineLimit(1).frame(maxWidth: 140)
                        if case .sending(let sent, let of) = item.state, of > 0 {
                            ProgressView(value: Double(sent), total: Double(of)).frame(width: 36)
                        }
                        Button {
                            uploads.remove(item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(item.state != .staged && item.state != .stored && !Self.failed(item.state))
                        .accessibilityLabel(Text(verbatim: String(format: AppLocalization.string("Remove %@"), PastedText.shownName(item.name))))
                    }
                    .scaledFont(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                }
            }
        }
    }

    private static func failed(_ state: GuestUploadItem.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// The recorder's take is the one this composer started.
    private var ownsTake: Bool {
        takeSession != nil && recorder.sessionID == takeSession
    }

    /// Why this composer's take didn't start or was lost: a failed start resets the recorder's
    /// session before it says why, so a take this chat asked for that left no session still shows it.
    private var showsRecorderError: Bool {
        takeSession != nil && (ownsTake || recorder.sessionID == nil)
    }

    /// The longest a recording waits for its words, or for a drop still loading.
    private static let settleSeconds = 30.0

    /// Waits while something is `busy`, up to `seconds`.
    private static func wait(upTo seconds: Double, while busy: () -> Bool) async {
        var ticks = Int(seconds * 50)
        while busy(), ticks > 0 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            ticks -= 1
        }
    }

    private func finishRecording() async {
        // The take this hold asked for may not have begun yet: let its start run first.
        guard takeSession != nil else { return }
        await Task.yield()
        guard ownsTake else { return }
        // Let go while the microphone was still coming up: wait for it (up to 3 s), so the
        // recording it starts is stopped here and never outlasts the hold.
        await Self.wait(upTo: 3) { recorder.phase == .starting }
        // Each wait gives other chats a turn: the take is checked again before it's touched.
        guard ownsTake else { return }
        if recorder.phase == .starting {
            recorder.cancel()
            return
        }
        // Stopped already (a call, Siri, the length limit) and its words still settling: wait for
        // them (up to 30 s), so the take is sent as it lands rather than left on the recorder.
        await Self.wait(upTo: Self.settleSeconds) { recorder.phase == .finishing }
        // Still settling past that: the take stays kept. The next hold starts nothing (the recorder
        // isn't idle), and letting go comes back here, which sends it once it's `.recorded`.
        if recorder.phase == .finishing { return }
        // A call, Siri or the length limit may have stopped it already (`.recorded`): it's sent as it is.
        guard ownsTake, [.recording, .paused, .recorded].contains(recorder.phase) else { return }
        guard let recording = await recorder.stop() else {
            // A write that failed has said so and reset the recorder already: its words stay on screen.
            if ownsTake, recorder.errorMessage == nil { recorder.cancel() }
            return
        }
        let words = recording.transcriptIsComplete && !recording.transcript.isEmpty ? recording.transcript : nil
        let name = "Voice message." + (recording.url.pathExtension.isEmpty ? "m4a" : recording.url.pathExtension)
        guard let item = await model.stage(recording.url, name: name, voice: true, words: words) else {
            recorder.cancel()
            return
        }
        // The staged copy is the message now; the recorder's own goes, and so does this chat's claim on it.
        recorder.finishSending()
        takeSession = nil
        // A drop still loading may become a file, which goes with it: wait for that (up to 30 s).
        // Dropped words short enough for the box stay there, for the next message.
        await Self.wait(upTo: Self.settleSeconds) { loadingDrops > 0 }
        // Taken off the draft while it waited: there's no message left to send.
        guard uploads.items.contains(where: { $0.id == item.id }) else { return }
        let others = uploads.items.filter { !$0.voice }.map(\.id)
        if !(await model.send(text: "", uploads: others, voice: (id: item.id, name: item.name, words: words))) {
            // Kept on the draft to send again by hand.
            return
        }
    }

    private func stagePhotos(_ picked: [PhotosPickerItem]) async {
        for item in picked {
            // Received as a file: a long video is never read into memory before the 16 MB check.
            guard let picked = try? await item.loadTransferable(type: PickedMediaFile.self) else { continue }
            let source = picked.url
            defer { try? FileManager.default.removeItem(at: source) }
            let ext = source.pathExtension.isEmpty ? "jpg" : source.pathExtension
            let type = UTType(filenameExtension: ext) ?? item.supportedContentTypes.first
            // A picture the owner can't hand the model as one goes as JPEG; HEIC goes as it is (a file reference).
            if type?.conforms(to: .image) == true, !GuestFilesProtocol.pictureExtensions.contains(ext.lowercased()) {
                let jpeg = source.deletingPathExtension().appendingPathExtension("jpg")
                defer { try? FileManager.default.removeItem(at: jpeg) }
                if AttachmentStaging.writeJPEG(from: source, to: jpeg) {
                    await model.stage(jpeg, name: "Photo.jpg")
                    continue
                }
            }
            let name = type?.conforms(to: .movie) == true ? "Video." + ext : "Photo." + ext
            await model.stage(source, name: name)
        }
    }
}
