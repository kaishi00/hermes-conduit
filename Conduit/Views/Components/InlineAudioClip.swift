//
//  InlineAudioClip.swift
//  Conduit
//
//  Inline playback for audio in a chat (#439): an agent's `MEDIA:` clip
//  (Hermes text-to-speech, a generated recording) or an audio file the user
//  attached. Images preview inline; audio used to be a card that only
//  opened full screen, so a voice reply took two taps and a modal to hear.
//  Now the row has play/pause and a scrubber, and the expand button still
//  opens Quick Look for save/share.
//
//  One clip plays at a time across the app, through `ChatAudioClipPlayer`.
//  The bytes are fetched on the first play (never while scrolling past)
//  and dropped when the clip stops, so a transcript full of clips holds no
//  audio in memory. Ogg Opus is remuxed to CAF for CoreAudio; a format
//  AVFoundation still can't decode (such as Ogg Vorbis) says so on the row,
//  and the expand button still opens the file.
//

import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ChatAudioClipPlayer: NSObject, ObservableObject {
    static let shared = ChatAudioClipPlayer()

    enum Phase: Equatable {
        case loading
        case playing
        case paused
    }

    struct Clip: Equatable {
        let id: String
        var phase: Phase
        var duration: TimeInterval
    }

    /// The playing clip's position, published apart from `clip` so the
    /// 250 ms ticks only redraw the one scrubber that shows it, not every
    /// audio row observing the player.
    final class Progress: ObservableObject {
        @Published var currentTime: TimeInterval = 0
    }

    /// Outcome of fetching bytes for inline playback.
    enum LoadResult: Sendable {
        case loaded(Data)
        case tooLarge
        case unavailable
        /// The read was abandoned because the list moved to another server or
        /// profile: not the row's failure, so it records no problem.
        case discarded
    }

    /// Why a clip has no playback, kept so its row can say so.
    enum Problem: Equatable {
        /// The bytes could not be fetched (missing on the host, network error).
        case unavailable
        /// The clip is larger than the phone's inline playback cap.
        case tooLarge
        /// The bytes arrived but AVFoundation can't decode them here.
        case unsupported

        var localizedDescription: String {
            switch self {
            case .unavailable:
                return AppLocalization.string("Couldn't open this file")
            case .tooLarge:
                return AppLocalization.string("Too large to open on this phone")
            case .unsupported:
                return AppLocalization.string("Can't play this format here. Open it full screen instead.", table: .voice)
            }
        }
    }

    static let defaultMaxProblems = 64

    /// The clip that is loading, playing or paused, if any.
    @Published private(set) var clip: Clip?
    @Published private(set) var problems: [String: Problem] = [:]
    let progress = Progress()

    private var views: [String: Set<UUID>] = [:]
    private var problemOrder: [String] = []
    private let maxProblems: Int
    private var player: AVAudioPlayer?
    private var lease: VoiceAudioLease?
    private var loadTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private let coordinator: VoiceAudioSessionCoordinator

    /// Optional rather than defaulted: a default argument is evaluated
    /// outside the main actor, where `.shared` can't be read.
    init(coordinator: VoiceAudioSessionCoordinator? = nil, maxProblems: Int = defaultMaxProblems) {
        self.coordinator = coordinator ?? .shared
        self.maxProblems = max(0, maxProblems)
        super.init()
        // A phone call or alarm pauses the player underneath us; mirror it
        // so the row shows Play rather than a frozen Pause.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: .audioSessionInterruption,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Play, pause or resume `id`, stopping any other clip first. `load`
    /// returns the file's bytes; it runs only when the clip is not loaded.
    func toggle(id: String, filename: String, load: @escaping () async -> Data?) {
        toggle(id: id, filename: filename, loadResult: {
            if let data = await load() { return .loaded(data) }
            return .unavailable
        })
    }

    /// Play, pause or resume `id`, preserving whether a missing clip was too
    /// large for inline playback vs unavailable.
    func toggle(id: String, filename: String, loadResult: @escaping () async -> LoadResult) {
        if let clip, clip.id == id {
            switch clip.phase {
            case .playing: pause()
            case .paused: resume()
            case .loading: stop()
            }
            return
        }
        stop()
        clearProblem(for: id)
        clip = Clip(id: id, phase: .loading, duration: 0)
        progress.currentTime = 0
        let hint = Self.fileTypeHint(for: filename)
        loadTask = Task { [weak self] in
            let outcome = await loadResult()
            guard let self, !Task.isCancelled, self.clip?.id == id else { return }
            let data: Data
            switch outcome {
            case .loaded(let bytes):
                data = bytes
            case .tooLarge:
                self.loadTask = nil
                self.clip = nil
                self.recordProblem(.tooLarge, for: id)
                return
            case .unavailable:
                self.loadTask = nil
                self.clip = nil
                self.recordProblem(.unavailable, for: id)
                return
            case .discarded:
                // The list moved while the read was in flight: the row is
                // still readable, so it keeps its detail and takes a new tap.
                self.loadTask = nil
                self.clip = nil
                return
            }
            let remux: OggOpusCAFRemuxer.RemuxAttempt
            if OggOpusCAFRemuxer.isOgg(data) {
                remux = await Task.detached(priority: .userInitiated) {
                    OggOpusCAFRemuxer.remux(data)
                }.value
                guard !Task.isCancelled, self.clip?.id == id else { return }
            } else {
                remux = .notOgg
            }
            self.loadTask = nil
            guard let player = OggOpusCAFRemuxer.makePlayer(data: data, fileTypeHint: hint, remux: remux) else {
                self.clip = nil
                self.recordProblem(.unsupported, for: id)
                return
            }
            player.delegate = self
            self.player = player
            self.clip = Clip(id: id, phase: .paused, duration: player.duration)
            self.resume()
        }
    }

    func seek(id: String, to time: TimeInterval) {
        guard let player, clip?.id == id else { return }
        player.currentTime = min(max(0, time), player.duration)
        progress.currentTime = player.currentTime
    }

    /// Stops `id` if it is the current clip.
    func stop(id: String) {
        guard clip?.id == id else { return }
        stop()
    }

    /// `view` shows `id`'s controls: a sent file and a reply's card of the
    /// same file are one clip, drawn twice.
    func shown(id: String, by view: UUID) {
        views[id, default: []].insert(view)
    }

    /// `view` left the screen. The last one showing `id` stops it, so
    /// nothing plays without a visible control.
    func hidden(id: String, by view: UUID) {
        views[id]?.remove(view)
        guard views[id]?.isEmpty ?? true else { return }
        views[id] = nil
        stop(id: id)
    }

    /// Stops and forgets the current clip, releasing its audio.
    func stop() {
        loadTask?.cancel()
        loadTask = nil
        progressTask?.cancel()
        progressTask = nil
        player?.stop()
        player?.delegate = nil
        player = nil
        clip = nil
        releaseLease()
    }

    private func pause() {
        player?.pause()
        progressTask?.cancel()
        progressTask = nil
        if let player { progress.currentTime = player.currentTime }
        clip?.phase = .paused
        releaseLease()
    }

    private func resume() {
        guard let player else { return }
        if lease == nil {
            // Playback still starts if the session can't be claimed: the
            // clip then plays under whatever category is already active.
            // Dictation or a voice message taking the microphone pauses it,
            // so the recording never hears it (issue 1770).
            lease = try? coordinator.acquire(.standalonePlayback) { [weak self] in
                guard self?.clip?.phase == .playing else { return }
                self?.pause()
            }
        }
        guard player.play() else {
            releaseLease()
            clip?.phase = .paused
            return
        }
        clip?.phase = .playing
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, let player = self.player else { return }
                self.progress.currentTime = player.currentTime
            }
        }
    }

    private func releaseLease() {
        guard let lease else { return }
        self.lease = nil
        coordinator.release(lease)
    }

    private func finished(_ finishedPlayer: AVAudioPlayer) {
        guard finishedPlayer === player else { return }
        // Keep the clip loaded at its start, so Play replays it at once.
        progressTask?.cancel()
        progressTask = nil
        finishedPlayer.currentTime = 0
        progress.currentTime = 0
        clip?.phase = .paused
        releaseLease()
    }

    /// A file that stops decoding partway is reported like one that never
    /// decoded, rather than looking like an ordinary paused clip.
    private func failedDecoding(_ failedPlayer: AVAudioPlayer) {
        guard failedPlayer === player, let id = clip?.id else { return }
        stop()
        recordProblem(.unsupported, for: id)
    }

    private func recordProblem(_ problem: Problem, for id: String) {
        guard maxProblems > 0 else { return }
        problems[id] = problem
        problemOrder.removeAll { $0 == id }
        problemOrder.append(id)
        while problemOrder.count > maxProblems {
            let evicted = problemOrder.removeFirst()
            problems.removeValue(forKey: evicted)
        }
    }

    /// Removes any recorded problem for `id` (when retrying playback or resetting row state).
    func clearProblem(for id: String) {
        guard problems.removeValue(forKey: id) != nil else { return }
        problemOrder.removeAll { $0 == id }
    }

    @objc nonisolated private func handleInterruption(_ notification: Notification) {
        guard AudioSessionInterruption(notification) == .began else { return }
        Task { @MainActor [weak self] in
            guard let self, self.clip?.phase == .playing else { return }
            self.pause()
        }
    }

    nonisolated static func fileTypeHint(for filename: String) -> String? {
        let ext = (MediaPreviewPresenter.sanitizedFilename(filename) as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)?.identifier
    }

    /// "1:05", or "1:02:05" past an hour.
    nonisolated static func timeLabel(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

extension ChatAudioClipPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in self?.finished(player) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in self?.failedDecoding(player) }
    }
}

/// The row for one audio clip: play/pause, a scrubber with times once it is
/// loaded, and an expand button that opens Quick Look (save/share).
struct InlineAudioClipView: View {
    enum Style {
        /// An agent reply: a bordered card on the transcript background.
        case card
        /// The user's own bubble: white on the accent gradient.
        case bubble
    }

    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject private var player = ChatAudioClipPlayer.shared
    /// This row's own, to the player (`shown`).
    @State private var view = UUID()
    let id: String
    let name: String
    let filename: String
    let style: Style
    /// True while the full-screen preview is being fetched.
    let opening: Bool
    /// True when the last full-screen open failed.
    var openFailed = false
    /// True when the last full-screen open failed because the file is too large.
    var openTooLarge = false
    let load: () async -> ChatAudioClipPlayer.LoadResult
    let openFull: () -> Void
    /// The expand button; a voice message still being previewed has no
    /// full-screen view.
    var showsOpenButton = true
    @ScaledMetric(relativeTo: .body) private var playSize: CGFloat = 40
    @ScaledMetric(relativeTo: .footnote) private var expandSize: CGFloat = 32

    init(
        id: String,
        name: String,
        filename: String,
        style: Style,
        opening: Bool,
        openFailed: Bool = false,
        openTooLarge: Bool = false,
        load: @escaping () async -> ChatAudioClipPlayer.LoadResult,
        openFull: @escaping () -> Void,
        showsOpenButton: Bool = true
    ) {
        self.id = id
        self.name = name
        self.filename = filename
        self.style = style
        self.opening = opening
        self.openFailed = openFailed
        self.openTooLarge = openTooLarge
        self.load = load
        self.openFull = openFull
        self.showsOpenButton = showsOpenButton
    }

    init(
        id: String,
        name: String,
        filename: String,
        style: Style,
        opening: Bool,
        openFailed: Bool = false,
        openTooLarge: Bool = false,
        load: @escaping () async -> Data?,
        openFull: @escaping () -> Void,
        showsOpenButton: Bool = true
    ) {
        self.init(
            id: id,
            name: name,
            filename: filename,
            style: style,
            opening: opening,
            openFailed: openFailed,
            openTooLarge: openTooLarge,
            load: {
                if let data = await load() { return .loaded(data) }
                return .unavailable
            },
            openFull: openFull,
            showsOpenButton: showsOpenButton
        )
    }

    private var clip: ChatAudioClipPlayer.Clip? {
        player.clip?.id == id ? player.clip : nil
    }

    private var problem: ChatAudioClipPlayer.Problem? { player.problems[id] }

    private var primary: Color { style == .bubble ? .white : .primary }
    private var secondary: Color { style == .bubble ? .white.opacity(0.78) : .secondary }
    private var tint: Color { style == .bubble ? .white : .conduitAccent }

    var body: some View {
        HStack(spacing: 10) {
            playButton
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if showsOpenButton {
                openButton
            }
        }
        .padding(10)
        .frame(maxWidth: 360, alignment: .leading)
        .background(background)
        .onAppear { player.shown(id: id, by: view) }
        .onChange(of: id) { old, new in
            player.shown(id: new, by: view)
            player.hidden(id: old, by: view)
        }
        .onDisappear { player.hidden(id: id, by: view) }
    }

    private var openButton: some View {
        Button {
            // Quick Look has its own player; don't play underneath it.
            player.stop(id: id)
            openFull()
        } label: {
            Group {
                if opening {
                    ProgressView().tint(secondary)
                } else {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(.footnote.weight(.semibold))
                }
            }
            .foregroundStyle(secondary)
            .frame(width: expandSize, height: expandSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Open full screen"))
        .accessibilityHint(Text("Opens full screen with save and share"))
    }

    @ViewBuilder
    private var background: some View {
        switch style {
        case .card:
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
                }
        case .bubble:
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.13))
        }
    }

    private var playButton: some View {
        Button {
            player.toggle(id: id, filename: filename, loadResult: load)
        } label: {
            ZStack {
                Circle().fill(tint.opacity(style == .bubble ? 0.22 : 0.14))
                if clip?.phase == .loading {
                    ProgressView().tint(tint)
                } else {
                    Image(systemName: clip?.phase == .playing ? "pause.fill" : "play.fill")
                        .scaledFont(.body.weight(.semibold))
                        .foregroundStyle(tint)
                }
            }
            .frame(width: playSize, height: playSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(clip?.phase == .playing ? Text("Pause") : Text("Play"))
        .accessibilityValue(Text(verbatim: name))
    }

    @ViewBuilder
    private var detail: some View {
        if let clip, clip.duration > 0 {
            AudioClipScrubber(
                progress: player.progress,
                duration: clip.duration,
                tint: tint,
                secondary: secondary,
                seek: { player.seek(id: id, to: $0) }
            )
        } else {
            Text(verbatim: detailText)
                .scaledFont(.caption)
                .foregroundStyle(secondary)
                .lineLimit(2)
        }
    }

    private var detailText: String {
        if let problem {
            return problem.localizedDescription
        }
        if openTooLarge {
            return AppLocalization.string("Too large to open on this phone")
        }
        return openFailed ? AppLocalization.string("Couldn't open this file") : AppLocalization.string("Audio")
    }
}

/// Scrubber and times for the clip that is loaded. The only view that
/// observes the position, so playback ticks redraw just this.
struct AudioClipScrubber: View {
    @ObservedObject var progress: ChatAudioClipPlayer.Progress
    let duration: TimeInterval
    let tint: Color
    let secondary: Color
    let seek: (TimeInterval) -> Void

    private var timeText: String {
        "\(ChatAudioClipPlayer.timeLabel(progress.currentTime)) / \(ChatAudioClipPlayer.timeLabel(duration))"
    }

    var body: some View {
        HStack(spacing: 8) {
            Slider(
                value: Binding(get: { progress.currentTime }, set: seek),
                in: 0...duration
            )
            .tint(tint)
            .controlSize(.mini)
            .accessibilityLabel(Text("Playback position"))
            .accessibilityValue(Text(verbatim: timeText))
            Text(verbatim: timeText)
                .scaledFont(.caption2.monospacedDigit())
                .foregroundStyle(secondary)
                .fixedSize()
        }
    }
}
