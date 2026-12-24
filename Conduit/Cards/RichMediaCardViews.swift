//
//  RichMediaCardViews.swift
//  Conduit
//
//  How media, contact and status cards look. Media plays in Conduit itself:
//  photos open full screen, video in the system player, audio in a row
//  with its own controls. A contact offers what its details allow (call,
//  message, email, the website, add to Contacts) and says when it's
//  someone the user shared with Hermes. A text Hermes wrote for them shows
//  with Send text, which opens Messages filled in: the user taps Send
//  there, so nothing is sent for them. A status shows where something
//  stands, and Hermes replaces it as it changes (its live name).
//

import AVKit
import Combine
import Contacts
import ContactsUI
import MessageUI
import SwiftUI

/// Card pictures share the bounded download and decode used by Markdown, and
/// load gateway-local `MEDIA:<path>` images through `/api/media` (with
/// `/api/fs/read-data-url` fallback), cached by path and host mtime
/// (hermes-conduit#4701).
struct RichCardImage<Content: View>: View {
    let source: RichCardImageSource
    var maxPixelSize: CGFloat = 2048
    /// Optional `live` card slot (e.g. `"agent-screen#0"`): keeps the prior
    /// frame visible while a live update fetches the next screenshot.
    var liveSlot: String? = nil
    @ViewBuilder let content: (AsyncImagePhase) -> Content

    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    @Environment(\.richCardActions) private var cardActions
    @Environment(\.pictureLoads) private var pictureLoads
    @State private var phase: AsyncImagePhase = .empty
    @State private var loadedIdentity: String?

    init(url: URL, maxPixelSize: CGFloat = 2048, liveSlot: String? = nil,
         @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.source = .remote(url)
        self.maxPixelSize = maxPixelSize
        self.liveSlot = liveSlot
        self.content = content
    }

    init(source: RichCardImageSource, maxPixelSize: CGFloat = 2048, liveSlot: String? = nil,
         @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.source = source
        self.maxPixelSize = maxPixelSize
        self.liveSlot = liveSlot
        self.content = content
    }

    private var gatewayDiskCacheKey: String? {
        guard case .gateway(let path, let mtime) = source else { return nil }
        return gatewayMediaFiles?.imageCacheKey(forCardMediaPath: path, mtime: mtime)
    }

    /// Memory cache key includes `maxPixelSize` when it differs from the default
    /// tile decode (2048px) so full-screen viewers (4096px) re-decode sharply
    /// from the shared disk cache instead of stopping at the tile's decode.
    static func memoryCacheKey(diskKey: String, maxPixelSize: CGFloat) -> String {
        let pixels = Int(maxPixelSize)
        return pixels == 2048 ? diskKey : "\(diskKey)@\(pixels)"
    }

    private var gatewayMemoryCacheKey: String? {
        guard let diskKey = gatewayDiskCacheKey else { return nil }
        return Self.memoryCacheKey(diskKey: diskKey, maxPixelSize: maxPixelSize)
    }

    private var liveFrameKey: String? {
        guard let liveSlot else { return nil }
        return gatewayMediaFiles?.liveCardFrameKey(for: liveSlot, chat: cardActions?.chat)
    }

    private var loadIdentity: String {
        switch source {
        case .remote(let url):
            return "remote|\(url.absoluteString)|\(Int(maxPixelSize))"
        case .gateway(let path, let mtime):
            return "gateway|\(path)|\(mtime.map(String.init) ?? "")|\(gatewayDiskCacheKey ?? "")|\(Int(maxPixelSize))"
        }
    }

    /// Synchronous first-frame lookup: cached image if already in memory, else
    /// a smaller tile decode while full-screen decodes at higher resolution,
    /// else the live card's previous frame while the next frame loads.
    private var displayedPhase: AsyncImagePhase {
        if loadedIdentity == loadIdentity { return phase }
        switch source {
        case .remote(let url):
            if let cached = BoundedRemoteImage.cachedImage(url, maxPixelSize: maxPixelSize) {
                return .success(Image(uiImage: cached))
            }
        case .gateway:
            if let key = gatewayMemoryCacheKey, let cached = TranscriptPictureMemory.image(for: key) {
                return .success(Image(uiImage: cached))
            }
            if let diskKey = gatewayDiskCacheKey, diskKey != gatewayMemoryCacheKey,
               let fallback = TranscriptPictureMemory.image(for: diskKey) {
                return .success(Image(uiImage: fallback))
            }
            if let liveKey = liveFrameKey, let previous = TranscriptPictureMemory.liveCardFrame(for: liveKey) {
                return .success(Image(uiImage: previous))
            }
        }
        return .empty
    }

    var body: some View {
        content(displayedPhase)
            .task(id: loadIdentity) {
                pictureLoads?.begin()
                defer { pictureLoads?.end() }
                await load()
            }
    }

    private func load() async {
        let identity = loadIdentity
        switch source {
        case .remote(let url):
            if let cached = BoundedRemoteImage.cachedImage(url, maxPixelSize: maxPixelSize) {
                phase = .success(Image(uiImage: cached))
                loadedIdentity = identity
                return
            }
            phase = .empty
            let outcome = await BoundedRemoteImage.load(url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .image(let image):
                phase = .success(Image(uiImage: image))
            case .tooLarge, .unavailable:
                phase = .failure(URLError(.cannotDecodeContentData))
            }
            loadedIdentity = identity

        case .gateway(let path, _):
            let diskKey = gatewayDiskCacheKey
            let memoryKey = gatewayMemoryCacheKey
            let liveKey = liveFrameKey
            if let memoryKey, let cached = TranscriptPictureMemory.image(for: memoryKey) {
                if let liveKey { TranscriptPictureMemory.rememberLiveCardFrame(cached, for: liveKey) }
                phase = .success(Image(uiImage: cached))
                loadedIdentity = identity
                return
            }
            let maxPixels = maxPixelSize
            let keptGeneration = TranscriptImageCache.generation
            if let diskKey,
               let kept = await Self.keptGatewayImage(diskKey, maxPixelSize: maxPixels) {
                guard !Task.isCancelled else { return }
                if keptGeneration == TranscriptImageCache.generation {
                    if let memoryKey { TranscriptPictureMemory.remember(kept, for: memoryKey) }
                    if let liveKey { TranscriptPictureMemory.rememberLiveCardFrame(kept, for: liveKey) }
                }
                phase = .success(Image(uiImage: kept))
                loadedIdentity = identity
                return
            }
            guard !Task.isCancelled else { return }
            let generation = TranscriptImageCache.generation
            guard let gatewayMediaFiles,
                  case .dataURL(let dataURL) = await CardPictureWait.read(path, read: { await gatewayMediaFiles.cardImageRead(for: path) }),
                  !Task.isCancelled else {
                guard !Task.isCancelled else { return }
                phase = .failure(URLError(.cannotLoadFromNetwork))
                loadedIdentity = identity
                return
            }
            let decoded = await Task.detached(priority: .userInitiated) { () -> BoundedRemoteImage.Outcome in
                guard let data = DataURLLimits.decodeBase64DataURL(dataURL, prefix: "data:image/") else {
                    return .unavailable
                }
                let outcome = BoundedRemoteImage.decode(data, maxPixelSize: maxPixels)
                if let diskKey, case .image = outcome {
                    TranscriptImageCache.store(
                        data,
                        fileExtension: TranscriptImageCache.fileExtension(forDataURL: dataURL),
                        for: diskKey,
                        generation: generation
                    )
                }
                return outcome
            }.value
            guard !Task.isCancelled else { return }
            switch decoded {
            case .image(let image):
                if generation == TranscriptImageCache.generation {
                    if let memoryKey { TranscriptPictureMemory.remember(image, for: memoryKey) }
                    if let liveKey { TranscriptPictureMemory.rememberLiveCardFrame(image, for: liveKey) }
                }
                phase = .success(Image(uiImage: image))
            case .tooLarge, .unavailable:
                phase = .failure(URLError(.cannotDecodeContentData))
            }
            loadedIdentity = identity
        }
    }

    private static func keptGatewayImage(_ cacheKey: String, maxPixelSize: CGFloat) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let file = TranscriptImageCache.cachedFile(for: cacheKey, touch: true),
                  let data = try? Data(contentsOf: file),
                  case .image(let image) = BoundedRemoteImage.decode(data, maxPixelSize: maxPixelSize) else {
                return nil
            }
            return image
        }.value
    }
}

// MARK: - Media

struct RichMediaCard: View {
    let card: RichCard

    @State private var opened: RichMedia?
    @State private var selectedFrameID: String?

    private var visual: [RichMedia] { card.media.filter { $0.kind != .audio } }
    private var audio: [RichMedia] { card.media.filter { $0.kind == .audio } }

    private var activeFrame: RichCardFrame? {
        guard card.frames.count > 1, selectedFrameID != nil else { return nil }
        let idx = RichCardFrameScrubber.resolvedIndex(for: selectedFrameID, in: card.frames)
        guard card.frames.indices.contains(idx), idx < card.frames.count - 1 else { return nil }
        return card.frames[idx]
    }

    private func displayedVisualItem(_ item: RichMedia, at index: Int) -> RichMedia {
        guard index == 0, item.kind == .image, let activeFrame else { return item }
        return item.replacingImageSource(activeFrame.source, caption: activeFrame.label)
    }

    private func liveSlot(for index: Int) -> String? {
        // Historical frame scrubs must not overwrite the live card's previous-frame
        // continuity cache (`TranscriptPictureMemory.rememberLiveCardFrame`).
        if index == 0, activeFrame != nil { return nil }
        return card.live.map { "\($0)#\(index)" }
    }

    var body: some View {
        RichInfoCardFrame(title: card.title, source: card.source) {
            VStack(alignment: .leading, spacing: 12) {
                if visual.count == 1, let first = visual.first {
                    let shown = displayedVisualItem(first, at: 0)
                    RichMediaTile(item: shown, wide: true, liveSlot: liveSlot(for: 0)) { opened = shown }
                } else if !visual.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(visual.enumerated()), id: \.offset) { index, item in
                                let shown = displayedVisualItem(item, at: index)
                                RichMediaTile(item: shown, wide: false, liveSlot: liveSlot(for: index)) { opened = shown }
                            }
                        }
                    }
                }
                if card.frames.count > 1 {
                    RichCardFrameScrubber(frames: card.frames, selectedFrameID: $selectedFrameID)
                }
                ForEach(Array(audio.enumerated()), id: \.offset) { _, item in
                    RichAudioRow(item: item)
                }
            }
        }
        .sheet(item: $opened) { item in
            RichMediaViewer(item: item)
        }
    }
}

/// Interactive scrubber over a `live` card's host-maintained ring of recent
/// local screenshot frames (hermes-conduit#4701 follow-up). Stays pinned to
/// the newest ("Live") frame until the user scrubs back, and anchors to the
/// inspected frame's ID as new frames arrive.
struct RichCardFrameScrubber: View {
    let frames: [RichCardFrame]
    @Binding var selectedFrameID: String?

    /// Produces unique anchor IDs for `frames` counted from the newest (right)
    /// edge so duplicate frames remain distinct within a window AND a retained
    /// duplicate keeps its exact anchor when an earlier duplicate is evicted
    /// from the left edge of the ring.
    static func anchorIDs(for frames: [RichCardFrame]) -> [String] {
        var counts: [String: Int] = [:]
        var reversed: [String] = []
        reversed.reserveCapacity(frames.count)
        for frame in frames.reversed() {
            let base = frame.id
            let occurrence = counts[base, default: 0]
            counts[base] = occurrence + 1
            reversed.append(occurrence == 0 ? base : "\(base)#dup\(occurrence)")
        }
        return reversed.reversed()
    }

    /// Resolves `selectedID` to an index in `frames`, defaulting to the latest
    /// frame (`frames.count - 1`) when `selectedID` is nil or was evicted.
    static func resolvedIndex(for selectedID: String?, in frames: [RichCardFrame]) -> Int {
        guard !frames.isEmpty else { return 0 }
        let anchors = anchorIDs(for: frames)
        if let selectedID, let idx = anchors.firstIndex(of: selectedID) {
            return idx
        }
        return frames.count - 1
    }

    private var currentIndex: Int {
        Self.resolvedIndex(for: selectedFrameID, in: frames)
    }

    private var isLive: Bool {
        currentIndex >= frames.count - 1
    }

    private var currentFrame: RichCardFrame? {
        frames.indices.contains(currentIndex) ? frames[currentIndex] : nil
    }

    private func select(index: Int) {
        guard !frames.isEmpty else { return }
        let clamped = min(max(0, index), frames.count - 1)
        let anchors = Self.anchorIDs(for: frames)
        selectedFrameID = clamped >= frames.count - 1 ? nil : anchors[clamped]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    select(index: currentIndex - 1)
                } label: {
                    Image(systemName: "chevron.left")
                        .scaledFont(.caption2.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(currentIndex > 0 ? Color.primary : Color.secondary.opacity(0.4))
                .disabled(currentIndex <= 0)
                .accessibilityLabel(Text("Previous frame"))

                GeometryReader { trackGeo in
                    let count = max(2, frames.count)
                    let fraction = CGFloat(currentIndex) / CGFloat(count - 1)
                    let width = max(1, trackGeo.size.width)
                    let thumbX = fraction * width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.22))
                            .frame(height: 4)
                        Capsule()
                            .fill(isLive ? Color.green : Color.conduitAccent)
                            .frame(width: max(4, thumbX), height: 4)
                        HStack(spacing: 0) {
                            ForEach(0..<count, id: \.self) { step in
                                Circle()
                                    .fill(step <= currentIndex ? (isLive ? Color.green : Color.conduitAccent) : Color.secondary.opacity(0.45))
                                    .frame(width: step == currentIndex ? 12 : 5, height: step == currentIndex ? 12 : 5)
                                    .overlay {
                                        if step == currentIndex {
                                            Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5)
                                        }
                                    }
                                if step < count - 1 {
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let ratio = min(max(0, value.location.x / width), 1)
                                select(index: Int((ratio * CGFloat(count - 1)).rounded()))
                            }
                    )
                }
                .frame(height: 24)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(currentIndex + 1)/\(frames.count)"))
                .accessibilityValue(Text(verbatim: currentFrame?.label ?? ""))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: select(index: currentIndex + 1)
                    case .decrement: select(index: currentIndex - 1)
                    @unknown default: break
                    }
                }

                Button {
                    select(index: currentIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(currentIndex < frames.count - 1 ? Color.primary : Color.secondary.opacity(0.4))
                .disabled(currentIndex >= frames.count - 1)
                .accessibilityLabel(Text("Next frame"))
            }

            HStack(spacing: 6) {
                Text(verbatim: "\(currentIndex + 1)/\(frames.count)")
                    .scaledFont(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isLive ? Color.secondary : Color.primary)

                if let label = currentFrame?.label, !label.isEmpty {
                    Text(verbatim: label)
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isLive {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text("Live")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                } else {
                    Button {
                        selectedFrameID = nil
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text("Live")
                                .scaledFont(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Jump to live frame"))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rich-card-frame-scrubber")
    }
}

extension RichMedia: Identifiable {
    var id: String { mediaID }
}

/// A photo or a video's still; a tap opens it.
private struct RichMediaTile: View {
    let item: RichMedia
    let wide: Bool
    var liveSlot: String? = nil
    let open: () -> Void

    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 190
    @ScaledMetric(relativeTo: .body) private var tileWidth: CGFloat = 220

    private var fitsUncropped: Bool { wide && item.kind == .image && item.gatewayPath != nil }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    Rectangle().fill(Color.secondary.opacity(0.12))
                    if let picture = item.imageSource {
                        RichCardImage(source: picture, liveSlot: liveSlot) { phase in
                            if case .success(let image) = phase {
                                if fitsUncropped {
                                    image.resizable().scaledToFit()
                                } else {
                                    image.resizable().scaledToFill()
                                }
                            } else {
                                Color.clear
                            }
                        }
                    }
                    if item.kind == .video {
                        Image(systemName: "play.circle.fill")
                            .scaledFont(.largeTitle)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.45))
                            .accessibilityHidden(true)
                    }
                }
                .frame(height: fitsUncropped ? nil : height)
                .frame(minHeight: fitsUncropped ? 120 : nil, maxHeight: fitsUncropped ? 240 : nil)
                .frame(maxWidth: wide ? .infinity : tileWidth)
                .frame(width: wide ? nil : tileWidth)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if let duration = item.duration {
                        Text(verbatim: RichMediaClock.text(duration))
                            .scaledFont(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
                if item.title != nil || item.by != nil || item.caption != nil {
                    RichMediaText(item: item)
                        .frame(maxWidth: wide ? .infinity : tileWidth, alignment: .leading)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: RichMediaText.spoken(item)))
        .accessibilityAddTraits(item.kind == .video ? .startsMediaSession : .isImage)
    }
}

/// An item's title, who made it and its caption.
private struct RichMediaText: View {
    let item: RichMedia

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = item.title {
                Text(verbatim: title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(2)
            }
            if let by = item.by {
                Text(verbatim: by)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let caption = item.caption {
                Text(verbatim: caption)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
    }

    static func spoken(_ item: RichMedia) -> String {
        [item.title ?? item.displayFilename, item.by, item.caption].compactMap { $0 }.joined(separator: ", ")
    }
}

enum RichMediaClock {
    /// Like 3:05, or 1:02:09.
    static func text(_ seconds: Int) -> String {
        let total = max(seconds, 0)
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// A photo full screen, or a video in the system player.
private struct RichMediaViewer: View {
    let item: RichMedia

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var player: AVPlayer?
    @State private var resumes: AnyCancellable?
    @State private var itemFailure: AnyCancellable?

    /// An iPhone turned sideways: the video or photo fills the screen under
    /// the bar, its words wait for the phone to turn back, and the same
    /// player carries on throughout (issues 4641, 5184).
    private var sideways: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if item.kind == .video {
                    VideoPlayer(player: player)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .accessibilityLabel(Text(verbatim: RichMediaText.spoken(item)))
                        .accessibilityAddTraits(.startsMediaSession)
                } else if let source = item.imageSource {
                    RichCardImage(source: source, maxPixelSize: 4096) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFit()
                        case .failure:
                            Image(systemName: "photo")
                                .scaledFont(.largeTitle)
                                .foregroundStyle(.secondary)
                        case .empty:
                            ProgressView()
                        @unknown default:
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(Text(verbatim: RichMediaText.spoken(item)))
                }
                if !sideways {
                    RichMediaText(item: item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }
            }
            .padding(.vertical, sideways ? 0 : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if sideways { Color.black.ignoresSafeArea() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if let page = item.page {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            openURL(page)
                        } label: {
                            Image(systemName: "safari")
                        }
                        .accessibilityLabel(Text("Website"))
                    }
                }
            }
        }
        // Both turn with the phone (issues 4641, 5184).
        .turnsWithPhone()
        .onAppear {
            guard item.kind == .video, let videoURL = item.url, player == nil else { return }
            RichAudioPlayer.shared.stop(endingSession: false)
            RichAudioPlayer.preparePlayback()
            let player = AVPlayer(url: videoURL)
            self.player = player
            // The lease follows the video: playing (again, after a pause or
            // an interruption) takes it, and a pause, the end of the video
            // or a failed load hands the audio back while the sheet stays
            // up, so wake listening only steps aside while it plays.
            resumes = player.publisher(for: \.timeControlStatus)
                .dropFirst()
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { status in
                    MainActor.assumeIsolated {
                        switch status {
                        case .playing: RichAudioPlayer.preparePlayback()
                        case .paused: RichAudioPlayer.endPlayback()
                        default: break
                        }
                    }
                }
            // A load AVFoundation refuses outright may never leave
            // `.paused`, so the item failing hands the audio back too.
            itemFailure = player.currentItem?.publisher(for: \.status)
                .filter { $0 == .failed }
                .receive(on: DispatchQueue.main)
                .sink { _ in MainActor.assumeIsolated { RichAudioPlayer.endPlayback() } }
            player.play()
        }
        .onDisappear {
            resumes = nil
            itemFailure = nil
            guard let player else { return }
            player.pause()
            RichAudioPlayer.endPlayback()
        }
        // A call or Siri taking the audio pauses the video and lets its
        // lease go, as it ends the audio row's item, so wake listening
        // isn't held off while the sheet stays up.
        .onReceive(
            NotificationCenter.default.publisher(for: .audioSessionInterruption)
                .filter { AudioSessionInterruption($0) == .began }
                .receive(on: DispatchQueue.main)
        ) { _ in
            guard let player else { return }
            player.pause()
            RichAudioPlayer.endPlayback()
        }
    }
}

/// Plays one audio item at a time, from any card.
@MainActor
final class RichAudioPlayer: ObservableObject {
    static let shared = RichAudioPlayer()

    @Published private(set) var playing: URL?
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var length: Double = 0

    private var player: AVPlayer?
    private var observer: Any?
    /// A file that won't load, or a call or Siri taking the audio, ends
    /// the item, so its row doesn't stay on Pause.
    private var endings: Set<AnyCancellable> = []

    func toggle(_ url: URL) {
        if playing == url {
            stop()
            return
        }
        stop(endingSession: false)
        Self.preparePlayback()
        let player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, let item = self.player?.currentItem else { return }
                self.elapsed = time.seconds
                let length = item.duration.seconds
                self.length = length.isFinite ? length : 0
                // Not from inside the observer's own callback.
                if self.length > 0, self.elapsed >= self.length - 0.25 {
                    let ended = self.playing
                    Task { @MainActor in if self.playing == ended { self.stop() } }
                }
            }
        }
        player.currentItem?.publisher(for: \.status)
            .filter { $0 == .failed }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { if self?.playing == url { self?.stop() } } }
            .store(in: &endings)
        // An interruption ends the item and lets its lease go, so nothing
        // keeps holding the session (wake listening waits on that).
        NotificationCenter.default.publisher(for: .audioSessionInterruption)
            .filter { AudioSessionInterruption($0) == .began }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { if self?.playing == url { self?.stop() } } }
            .store(in: &endings)
        self.player = player
        playing = url
        elapsed = 0
        length = 0
        player.play()
    }

    /// The card media's hold on the audio session, one for the audio row
    /// and the video player alike (one plays at a time). The coordinator
    /// decides: alone it pauses other apps' media, as a player does; under
    /// a call, a voice conversation or Read Aloud it plays within theirs and
    /// changes nothing (issue 826).
    private static var lease: VoiceAudioLease?

    /// Media plays even with the ringer switch off, as a player does.
    /// Dictation or a voice message taking the microphone stops the audio
    /// row, as it pauses a voice clip, so the recording never hears it.
    static func preparePlayback() {
        guard lease == nil else { return }
        lease = try? VoiceAudioSessionCoordinator.shared.acquire(.mediaPlayback) {
            RichAudioPlayer.shared.stop()
        }
    }

    /// Hands the audio back to whatever the card's media paused.
    static func endPlayback() {
        guard let lease else { return }
        Self.lease = nil
        VoiceAudioSessionCoordinator.shared.release(lease)
    }

    /// `endingSession` false: another item starts right away.
    func stop(endingSession: Bool = true) {
        let wasPlaying = player != nil
        endings.removeAll()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player?.pause()
        player = nil
        playing = nil
        elapsed = 0
        length = 0
        if endingSession, wasPlaying { Self.endPlayback() }
    }
}

private struct RichAudioRow: View {
    let item: RichMedia

    @ObservedObject private var player = RichAudioPlayer.shared
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 48

    private var isPlaying: Bool { item.url != nil && player.playing == item.url }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.conduitAccent.opacity(0.14))
                if let artwork = item.artwork {
                    RichCardImage(url: artwork, maxPixelSize: 512) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            Image(systemName: "waveform")
                                .foregroundStyle(Color.conduitAccent)
                        }
                    }
                } else {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.conduitAccent)
                }
            }
            .frame(width: artworkSize, height: artworkSize)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                RichMediaText(item: item)
                if isPlaying, player.length > 0 {
                    ProgressView(value: min(player.elapsed / player.length, 1))
                        .tint(Color.conduitAccent)
                        .accessibilityHidden(true)
                } else if let duration = item.duration {
                    Text(verbatim: RichMediaClock.text(duration))
                        .scaledFont(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if let audioURL = item.url { player.toggle(audioURL) }
            } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .scaledFont(.title)
                    .foregroundStyle(Color.conduitAccent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? Text("Pause") : Text("Play"))
            .accessibilityValue(Text(verbatim: RichMediaText.spoken(item)))
        }
    }
}

// MARK: - Contact

struct RichContactCard: View {
    let card: RichCard

    /// The people the user shared with Hermes, read once for the card.
    @State private var shared: [PhonePerson] = []

    var body: some View {
        RichInfoCardFrame(title: card.title, source: card.source) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(card.people.enumerated()), id: \.offset) { index, person in
                    if index > 0 { Divider() }
                    RichPersonRow(person: person, known: person.match(in: shared))
                        // A live card shown again with someone or a text that
                        // changed is a new row: Sent belongs to the old text.
                        .id(person)
                }
            }
        }
        .task(id: card) {
            shared = PhonePeopleStore.load(from: .standard)
        }
    }
}

private struct RichPersonRow: View {
    let person: RichPerson
    /// Who it is among the people the user shared with Hermes.
    let known: PhonePerson?

    @Environment(\.openURL) private var openURL
    @State private var addsContact = false
    @State private var composesText = false
    /// The user tapped Send in Messages (for this showing of the card).
    @State private var textSent = false
    @State private var textCopied = false
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 46

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                avatar
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: person.name)
                        .scaledFont(.subheadline.weight(.semibold))
                    if let detail = person.detail {
                        Text(verbatim: detail)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let known {
                        Label {
                            if let relation = known.relation, !relation.isEmpty {
                                Text("In your contacts") + Text(verbatim: " · \(relation)")
                            } else {
                                Text("In your contacts")
                            }
                        } icon: {
                            Image(systemName: "person.crop.circle.badge.checkmark")
                                .accessibilityHidden(true)
                        }
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                        .labelStyle(RichCompactLabelStyle())
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let phone = person.phone {
                Text(verbatim: phone)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let email = person.email {
                Text(verbatim: email)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let address = person.address {
                Text(verbatim: address)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let note = person.note {
                Text(verbatim: note)
                    .scaledFont(.caption)
                    .italic()
            }
            if let message = person.message {
                Text(verbatim: message)
                    .scaledFont(.subheadline)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.conduitAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityLabel(Text("Text to send"))
                    .accessibilityValue(Text(verbatim: message))
            }
            actions
        }
        .sheet(isPresented: $addsContact) {
            RichNewContactSheet(person: person)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $composesText) {
            if let recipient = person.textRecipient, let message = person.message {
                RichTextComposeSheet(recipient: recipient, body: message) { result in
                    guard result == .sent else { return }
                    textSent = true
                    UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Sent"))
                }
                .ignoresSafeArea()
            }
        }
    }

    /// Messages filled in with Hermes' text, for the user to send. Without
    /// Messages here (an iPad with iMessage off), the text is copied and
    /// Messages opened for them to paste it.
    private func sendText(to recipient: String, message: String) {
        if MFMessageComposeViewController.canSendText() {
            composesText = true
        } else {
            UIPasteboard.general.string = message
            textCopied = true
            UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Copied"))
            if let url = RichPerson.smsURL(recipient) { openURL(url) }
        }
    }

    @ViewBuilder
    private var avatar: some View {
        ZStack {
            Circle().fill(Color.conduitAccent.opacity(0.16))
            Text(verbatim: initials)
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
            if let photo = person.photo {
                RichCardImage(url: photo.url, maxPixelSize: 512) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .frame(width: avatarSize, height: avatarSize)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: String {
        let words = person.name.split(separator: " ").prefix(2)
        return words.compactMap(\.first).map { String($0) }.joined().uppercased()
    }

    private var actions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let recipient = person.textRecipient, let message = person.message {
                    RichPersonAction(title: textSent ? Text("Sent") : textCopied ? Text("Copied") : Text("Send text"),
                                     symbol: textSent ? "checkmark" : "paperplane.fill", prominent: true) {
                        sendText(to: recipient, message: message)
                    }
                }
                if let dialable = person.dialable {
                    if let url = URL(string: "tel:\(dialable)") {
                        RichPersonAction(title: Text("Call"), symbol: "phone.fill") { openURL(url) }
                    }
                    if person.message == nil, let url = URL(string: "sms:\(dialable)") {
                        RichPersonAction(title: Text("Message"), symbol: "message.fill") { openURL(url) }
                    }
                }
                if let email = person.email, let url = RichPerson.mailtoURL(email) {
                    RichPersonAction(title: Text("Email"), symbol: "envelope.fill") { openURL(url) }
                }
                if let url = person.url {
                    RichPersonAction(title: Text("Website"), symbol: "safari.fill") { openURL(url) }
                }
                if known == nil, person.phone != nil || person.email != nil {
                    RichPersonAction(title: Text("Add to Contacts"), symbol: "person.crop.circle.badge.plus") { addsContact = true }
                }
            }
        }
    }
}

private struct RichPersonAction: View {
    let title: Text
    let symbol: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                title
            } icon: {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
            }
            .scaledFont(.caption.weight(.semibold))
            .labelStyle(RichCompactLabelStyle())
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(prominent ? Color.conduitBackgroundColor : Color.conduitAccent)
            .background(Color.conduitAccent.opacity(prominent ? 1 : 0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The system's Messages composer, filled in with the number (or the email,
/// for iMessage) and Hermes' text. Only the user's tap on Send sends it.
private struct RichTextComposeSheet: UIViewControllerRepresentable {
    let recipient: String
    let body: String
    let finished: (MessageComposeResult) -> Void

    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator { result in
            finished(result)
            dismiss()
        }
    }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.recipients = [recipient]
        controller.body = body
        controller.messageComposeDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let finish: (MessageComposeResult) -> Void

        init(finish: @escaping (MessageComposeResult) -> Void) {
            self.finish = finish
        }

        func messageComposeViewController(_ controller: MFMessageComposeViewController,
                                          didFinishWith result: MessageComposeResult) {
            finish(result)
        }
    }
}

/// The system's new-contact screen, filled in from the card. It runs
/// outside Conduit's process, so it needs no contacts permission.
private struct RichNewContactSheet: UIViewControllerRepresentable {
    let person: RichPerson

    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: { dismiss() }) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let contact = CNMutableContact()
        let parts = person.name.split(separator: " ", maxSplits: 1).map(String.init)
        contact.givenName = parts.first ?? person.name
        if parts.count > 1 { contact.familyName = parts[1] }
        if let detail = person.detail { contact.jobTitle = detail }
        if let phone = person.phone {
            contact.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: phone))]
        }
        if let email = person.email {
            contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: email as NSString)]
        }
        if let url = person.url {
            contact.urlAddresses = [CNLabeledValue(label: CNLabelURLAddressHomePage, value: url.absoluteString as NSString)]
        }
        let controller = CNContactViewController(forNewContact: contact)
        controller.delegate = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        let dismiss: () -> Void

        init(dismiss: @escaping () -> Void) {
            self.dismiss = dismiss
        }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            dismiss()
        }
    }
}

// MARK: - Status

struct RichStatusCard: View {
    let card: RichCard

    var body: some View {
        if let status = card.status {
            RichInfoCardFrame(title: card.title, source: card.source) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: status.state)
                            .scaledFont(.title3.weight(.semibold))
                        Spacer(minLength: 8)
                        RichPhaseBadge(phase: status.phase)
                    }
                    if let progress = status.shownProgress {
                        ProgressView(value: progress)
                            .tint(RichPhaseBadge.color(status.phase))
                            .accessibilityLabel(Text(verbatim: status.state))
                            .accessibilityValue(Text(verbatim: progress.formatted(.percent.precision(.fractionLength(0)).locale(AppLocalization.formattingLocale))))
                    }
                    if status.detail != nil || status.eta != nil {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let detail = status.detail {
                                Text(verbatim: detail)
                                    .scaledFont(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if let eta = status.eta {
                                Label {
                                    Text(verbatim: eta)
                                } icon: {
                                    Image(systemName: "clock")
                                        .accessibilityHidden(true)
                                }
                                .scaledFont(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .labelStyle(RichCompactLabelStyle())
                            }
                        }
                    }
                    if !status.milestones.isEmpty {
                        RichMilestones(milestones: status.milestones, tint: RichPhaseBadge.color(status.phase))
                    }
                }
            }
            .animation(.snappy, value: status)
        }
    }
}

private struct RichPhaseBadge: View {
    let phase: RichStatus.Phase

    static func color(_ phase: RichStatus.Phase) -> Color {
        switch phase {
        case .waiting: .secondary
        case .active: .conduitAccent
        case .done: .green
        case .problem: .orange
        }
    }

    var body: some View {
        Group {
            switch phase {
            case .waiting: Text("Not started")
            case .active: Text("In progress")
            case .done: Text("Done")
            case .problem: Text("Needs attention")
            }
        }
        .scaledFont(.caption2.weight(.bold))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(Self.color(phase))
        .background(Self.color(phase).opacity(0.14), in: Capsule())
    }
}

/// The stages in order, done ones filled in.
private struct RichMilestones: View {
    let milestones: [RichStatus.Milestone]
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(milestones.enumerated()), id: \.offset) { _, stage in
                HStack(spacing: 8) {
                    Image(systemName: stage.done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(stage.done ? tint : Color.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: stage.label)
                        .scaledFont(.subheadline)
                        .foregroundStyle(stage.done ? Color.primary : Color.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(stage.done ? Text("Done") : Text(verbatim: ""))
            }
        }
    }
}

/// Where a chat showed a live card that a later one brought up to date.
struct RichLiveUpdatedLine: View {
    let title: String?

    var body: some View {
        Label {
            if let title {
                Text(verbatim: title) + Text(verbatim: " · ") + Text("Updated below")
            } else {
                Text("Updated below")
            }
        } icon: {
            Image(systemName: "arrow.down.circle")
                .accessibilityHidden(true)
        }
        .scaledFont(.footnote)
        .foregroundStyle(.secondary)
        .padding(.vertical, 2)
    }
}
