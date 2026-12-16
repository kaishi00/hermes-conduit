//
//  FloatingLiveCardController.swift
//  Conduit
//
//  State, corner snapping, live update routing, pixel-buffer rendering, and
//  AVPictureInPictureController coordination for floating live cards
//  (hermes-conduit#4702).
//

import AVFoundation
import AVKit
import Combine
import CoreMedia
import CoreVideo
import os
import SwiftUI
import UIKit

/// Which corner of the viewport the in-app floating live card rests in.
enum FloatingCardCorner: String, CaseIterable, Equatable, Hashable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    /// Snaps a dragged card center (including projected velocity) to the
    /// nearest corner of `containerSize`.
    static func nearest(to point: CGPoint, in containerSize: CGSize) -> FloatingCardCorner {
        let isRight = point.x >= containerSize.width / 2
        let isBottom = point.y >= containerSize.height / 2
        switch (isBottom, isRight) {
        case (false, false): return .topLeading
        case (false, true): return .topTrailing
        case (true, false): return .bottomLeading
        case (true, true): return .bottomTrailing
        }
    }

    var alignment: Alignment {
        switch self {
        case .topLeading: return .topLeading
        case .topTrailing: return .topTrailing
        case .bottomLeading: return .bottomLeading
        case .bottomTrailing: return .bottomTrailing
        }
    }
}

/// Snapshot of the currently floated live card and the chat it came from.
struct FloatingLiveCardState: Equatable {
    let liveName: String
    var card: RichCard
    let dashboardID: UUID?
    /// Store profile used to match incoming `conduit_show` updates (for a Bot
    /// Chat this is the bot's own profile, while `workspaceProfile` holds the
    /// workspace profile to restore on jump-back).
    let profile: String
    let workspaceProfile: String
    /// All known IDs for the originating chat (runtime + durable), so live
    /// updates still match if a runtime ID rotates to its durable ID.
    var sessionIDs: [String]
    let primarySessionID: String
    let chatTitle: String?
}

/// Encodes a rendered UIImage into a hardware-backed CVPixelBuffer and
/// immediate-display CMSampleBuffer for AVSampleBufferDisplayLayer PiP.
enum FloatingLiveCardPixelBuffer {
    /// Creates an IOSurface-backed BGRA `CMSampleBuffer` from `image` with
    /// `kCMSampleAttachmentKey_DisplayImmediately = true`.
    static func makeSampleBuffer(from image: UIImage) -> CMSampleBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var bufferOut: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &bufferOut
        )
        guard createStatus == kCVReturnSuccess, let pixelBuffer = bufferOut else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sampleBuffer
    }
}

/// Manages the single currently floated live card, both as an in-app overlay
/// and through iOS system Picture in Picture (`AVPictureInPictureController`
/// backed by an `AVSampleBufferDisplayLayer`).
@MainActor
final class FloatingLiveCardController: NSObject, ObservableObject {
    @Published private(set) var active: FloatingLiveCardState? {
        didSet { onActiveChanged?(active) }
    }
    @Published var corner: FloatingCardCorner = .bottomTrailing
    @Published var expanded: Bool = false
    @Published private(set) var isPaused: Bool = false {
        didSet {
            let value = isPaused
            pausedLock.withLock { $0 = value }
        }
    }
    @Published private(set) var isPiPActive: Bool = false {
        didSet {
            if oldValue != isPiPActive { onPiPActiveChanged?(isPiPActive) }
        }
    }
    @Published private(set) var isPiPPossible: Bool = false

    /// Thread-safe mirror of `isPaused` read synchronously from AVKit's
    /// `AVPictureInPictureSampleBufferPlaybackDelegate`, which may invoke
    /// `pictureInPictureControllerIsPlaybackPaused` off the main thread.
    private let pausedLock = OSAllocatedUnfairLock(initialState: false)

    /// Resolver kept alongside the active card so gateway-local images and
    /// profile-scoped views keep rendering when the user navigates away.
    private(set) var gatewayResolver: GatewayMediaDataURLResolver?
    /// Checklist context captured from the source chat so ticks on a floated
    /// checklist card stay bound to the chat's store.
    private(set) var checklistContext: RichChecklistContext?

    /// Invoked when the user taps Restore UI in system PiP.
    var onRestoreFromPiP: ((FloatingLiveCardState) -> Void)?
    /// Notifies `AppState` when the active floating card changes without
    /// requiring callers to eagerly initialize this controller.
    var onActiveChanged: ((FloatingLiveCardState?) -> Void)?
    /// Notifies `AppState` when system PiP starts or stops so background
    /// transport recovery stays allowed while PiP is visible.
    var onPiPActiveChanged: ((Bool) -> Void)?

    /// Held update while `isPaused == true`, flushed on resume.
    private var pendingWhilePaused: RichCard?
    private var throttle = FloatingLiveCardThrottle()
    private var scheduledPiPRender: Task<Void, Never>?
    private var pipImagePrefetchTask: Task<Void, Never>?
    private var failedImagePrefetchAt: [URL: Date] = [:]
    private static let failedImagePrefetchBackoff: TimeInterval = 60

    /// System PiP machinery (only attached while a live card is active).
    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var pipControllerID: ObjectIdentifier?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipRenderSize = CGSize(width: 640, height: 420)
    private var audioLease: VoiceAudioLease?
    private var isSceneActive = true

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.secondarySystemBackground.cgColor
    }

    // MARK: - Floating lifecycle

    /// Floats a `live` card. Non-live cards are ignored.
    func float(
        _ card: RichCard,
        dashboardID: UUID?,
        profile: String,
        workspaceProfile: String? = nil,
        sessionID: String,
        sessionIDs: [String] = [],
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil,
        checklistContext: RichChecklistContext? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        let ids = Array(Set(([sessionID] + sessionIDs).filter { !$0.isEmpty }))
        let previous = active?.card
        self.gatewayResolver = gatewayResolver
        self.checklistContext = checklistContext
        active = FloatingLiveCardState(
            liveName: liveName,
            card: card,
            dashboardID: dashboardID,
            profile: profile,
            workspaceProfile: workspaceProfile ?? profile,
            sessionIDs: ids,
            primarySessionID: sessionID,
            chatTitle: chatTitle
        )
        isPaused = false
        pendingWhilePaused = nil
        preparePiPIfSupported()
        // Do not acquire an audio lease while merely floating in the foreground
        // (avoids ducking music or stealing Now Playing). The lease is acquired
        // on explicit `startPiP()` or when the scene leaves active for handover.
        if !isSceneActive, Self.isSystemPiPSupported {
            activatePiPAudioSessionIfNeeded()
        }
        schedulePiPFrame(from: previous, to: card, urgent: true)
    }

    /// Floats `card`, or closes it if the exact same live card is already floating.
    func toggleFloat(
        _ card: RichCard,
        dashboardID: UUID?,
        profile: String,
        workspaceProfile: String? = nil,
        sessionID: String,
        sessionIDs: [String] = [],
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil,
        checklistContext: RichChecklistContext? = nil,
        sameChat: ((String, String) -> Bool)? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        if isFloating(liveName: liveName, dashboardID: dashboardID, sessionIDs: [sessionID] + sessionIDs, sameChat: sameChat) {
            dismiss()
        } else {
            float(
                card,
                dashboardID: dashboardID,
                profile: profile,
                workspaceProfile: workspaceProfile,
                sessionID: sessionID,
                sessionIDs: sessionIDs,
                chatTitle: chatTitle,
                gatewayResolver: gatewayResolver,
                checklistContext: checklistContext
            )
        }
    }

    /// Arms the PiP audio lease only when Conduit is leaving the foreground
    /// with a floated card so automatic PiP handover works without ducking
    /// other apps' audio while floating inside Conduit.
    func noteSceneActive(_ sceneActive: Bool) {
        isSceneActive = sceneActive
        if sceneActive {
            if !isPiPActive {
                deactivatePiPAudioSessionIfOwned()
            }
        } else if active != nil, Self.isSystemPiPSupported {
            activatePiPAudioSessionIfNeeded()
        }
    }

    func isFloating(
        liveName: String,
        dashboardID: UUID?,
        sessionIDs: [String],
        sameChat: ((String, String) -> Bool)? = nil
    ) -> Bool {
        guard let active, active.liveName == liveName, active.dashboardID == dashboardID else { return false }
        let incoming = Set(sessionIDs.filter { !$0.isEmpty })
        if incoming.isEmpty || active.sessionIDs.isEmpty { return true }
        if !incoming.isDisjoint(with: active.sessionIDs) { return true }
        guard let sameChat else { return false }
        return active.sessionIDs.contains { known in incoming.contains { sameChat(known, $0) } }
    }

    /// Updates the floating card in place if `cards` contains a newer version
    /// for the same dashboard, profile, chat, and `live` name.
    func updateIfMatching(
        cards: [RichCard],
        dashboardID: UUID?,
        profile: String,
        sessionIDs: [String],
        sameChat: ((String, String) -> Bool)? = nil
    ) {
        guard var current = active else { return }
        guard current.dashboardID == dashboardID, current.profile == profile else { return }
        let incomingIDs = Set(sessionIDs.filter { !$0.isEmpty })
        let knownIDs = Set(current.sessionIDs)
        guard !incomingIDs.isEmpty else { return }
        let matchesDirectly = !incomingIDs.isDisjoint(with: knownIDs)
        let matchesByAlias = !matchesDirectly && (sameChat.map { check in
            knownIDs.contains { known in incomingIDs.contains { check(known, $0) } }
        } ?? false)
        guard matchesDirectly || matchesByAlias else { return }
        guard let updated = cards.last(where: { $0.live == current.liveName }) else { return }

        // Merge any newly learned runtime/durable IDs for this chat.
        current.sessionIDs = Array(knownIDs.union(incomingIDs))
        if isPaused {
            pendingWhilePaused = updated
            active = current
            return
        }
        let previous = current.card
        current.card = updated
        active = current
        let urgent = FloatingLiveCardThrottle.isUrgent(from: previous, to: updated)
        schedulePiPFrame(from: previous, to: updated, urgent: urgent)
    }

    /// Pauses or resumes live updates (also mapped to system PiP play/pause).
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if !paused, let pending = pendingWhilePaused, var current = active {
            let previous = current.card
            pendingWhilePaused = nil
            current.card = pending
            active = current
            schedulePiPFrame(from: previous, to: pending, urgent: true)
        } else if let current = active {
            schedulePiPFrame(from: current.card, to: current.card, urgent: true)
        }
        pipController?.invalidatePlaybackState()
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    /// Dismisses the floating card and stops system PiP if active.
    func dismiss() {
        scheduledPiPRender?.cancel()
        scheduledPiPRender = nil
        pipImagePrefetchTask?.cancel()
        pipImagePrefetchTask = nil
        failedImagePrefetchAt.removeAll()
        throttle.reset()
        pendingWhilePaused = nil
        isPaused = false
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        teardownPiP()
        active = nil
        gatewayResolver = nil
        checklistContext = nil
    }

    /// Clears the floating card on sign-out or when its dashboard disconnects.
    func clearForDashboard(_ dashboardID: UUID?) {
        guard let active else { return }
        if dashboardID == nil || active.dashboardID == dashboardID {
            dismiss()
        }
    }

    // MARK: - System Picture in Picture

    static var isSystemPiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func startPiP() {
        guard active != nil, Self.isSystemPiPSupported else { return }
        preparePiPIfSupported()
        activatePiPAudioSessionIfNeeded()
        renderAndEnqueueCurrentFrame()
        guard let pipController, pipController.isPictureInPicturePossible else { return }
        pipController.startPictureInPicture()
    }

    func stopPiP() {
        pipController?.stopPictureInPicture()
    }

    private func preparePiPIfSupported() {
        guard Self.isSystemPiPSupported else {
            isPiPPossible = false
            return
        }
        if pipController == nil {
            let contentSource = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: contentSource)
            let controllerID = ObjectIdentifier(controller)
            controller.delegate = self
            controller.requiresLinearPlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                let possible = controller.isPictureInPicturePossible
                Task { @MainActor [weak self] in
                    guard let self, self.pipControllerID == controllerID else { return }
                    self.isPiPPossible = possible
                }
            }
            pipController = controller
            pipControllerID = controllerID
        }
        isPiPPossible = pipController?.isPictureInPicturePossible ?? false
    }

    private func teardownPiP() {
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        pipControllerID = nil
        isPiPActive = false
        isPiPPossible = false
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        deactivatePiPAudioSessionIfOwned()
    }

    /// Acquires a `.standalonePlayback` lease through `VoiceAudioSessionCoordinator`
    /// so iOS permits system PiP without ever stepping on Read Aloud or voice calls.
    private func activatePiPAudioSessionIfNeeded() {
        guard audioLease == nil else { return }
        audioLease = try? VoiceAudioSessionCoordinator.shared.acquire(.standalonePlayback)
    }

    private func deactivatePiPAudioSessionIfOwned() {
        guard let lease = audioLease else { return }
        audioLease = nil
        VoiceAudioSessionCoordinator.shared.release(lease)
    }

    private func schedulePiPFrame(from previous: RichCard?, to next: RichCard, urgent: Bool) {
        guard Self.isSystemPiPSupported else { return }
        let now = Date()
        switch throttle.offer(at: now, urgent: urgent) {
        case .now:
            scheduledPiPRender?.cancel()
            scheduledPiPRender = nil
            renderAndEnqueueCurrentFrame()
        case .at(let dueDate):
            guard scheduledPiPRender == nil else { return }
            let delay = max(0.05, dueDate.timeIntervalSince(now))
            scheduledPiPRender = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                self.scheduledPiPRender = nil
                // Monotonic sleep already elapsed `delay`; mark rendered so a
                // backward wall-clock jump cannot strand the latest frame.
                if self.throttle.holdsPending {
                    self.throttle.markRendered(at: Date())
                    self.renderAndEnqueueCurrentFrame()
                }
            }
        }
    }

    /// Renders the active floating live card into a pixel buffer and enqueues
    /// it onto `displayLayer` for system Picture in Picture.
    func renderAndEnqueueCurrentFrame() {
        guard let state = active else { return }
        let targetWidth = max(320, min(pipRenderSize.width, 960))
        let targetHeight = max(200, min(pipRenderSize.height, 720))
        let canvas = FloatingLiveCardPiPCanvas(
            state: state,
            isPaused: isPaused,
            gatewayResolver: gatewayResolver,
            checklistContext: checklistContext,
            size: CGSize(width: targetWidth, height: targetHeight)
        )
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 2.0
        guard let image = renderer.uiImage,
              let sampleBuffer = FloatingLiveCardPixelBuffer.makeSampleBuffer(from: image) else { return }
        let bufferRenderer = displayLayer.sampleBufferRenderer
        if bufferRenderer.status == .failed {
            bufferRenderer.flush()
        }
        bufferRenderer.enqueue(sampleBuffer)
        prefetchUncachedPiPImagesIfNeeded(for: state.card)
    }

    /// Media image targets for PiP prefetching, using the exact `maxPixelSize`
    /// each `RichCardImage` view reads (`512` for audio artwork, `2048` for tiles).
    static func pipImagePrefetchTargets(for card: RichCard) -> [(url: URL, maxPixelSize: CGFloat)] {
        card.media.compactMap { item -> (URL, CGFloat)? in
            switch item.kind {
            case .image:
                return (item.url, BoundedRemoteImage.replyMaxPixelSize)
            case .video:
                guard let artwork = item.artwork else { return nil }
                return (artwork, BoundedRemoteImage.replyMaxPixelSize)
            case .audio:
                guard let artwork = item.artwork else { return nil }
                return (artwork, 512)
            }
        }
    }

    private func prefetchUncachedPiPImagesIfNeeded(for card: RichCard) {
        let now = Date()
        let targets = Self.pipImagePrefetchTargets(for: card).filter { target in
            if BoundedRemoteImage.cachedImage(target.url, maxPixelSize: target.maxPixelSize) != nil {
                return false
            }
            if let failedAt = failedImagePrefetchAt[target.url],
               now.timeIntervalSince(failedAt) < Self.failedImagePrefetchBackoff {
                return false
            }
            return true
        }
        guard !targets.isEmpty else {
            pipImagePrefetchTask?.cancel()
            pipImagePrefetchTask = nil
            return
        }
        pipImagePrefetchTask?.cancel()
        pipImagePrefetchTask = Task { @MainActor [weak self] in
            var loadedAny = false
            for target in targets {
                if Task.isCancelled { return }
                let outcome = await BoundedRemoteImage.load(target.url, maxPixelSize: target.maxPixelSize)
                guard let self, !Task.isCancelled else { return }
                switch outcome {
                case .image:
                    self.failedImagePrefetchAt.removeValue(forKey: target.url)
                    loadedAny = true
                case .tooLarge, .unavailable:
                    self.failedImagePrefetchAt[target.url] = Date()
                }
            }
            guard let self, !Task.isCancelled, loadedAny, self.active?.card == card else { return }
            self.renderAndEnqueueCurrentFrame()
        }
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension FloatingLiveCardController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID, self.active != nil else { return }
            self.isPiPActive = true
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID, self.active != nil else { return }
            self.isPiPActive = true
            self.pipController?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID else { return }
            self.isPiPActive = false
            if self.isSceneActive || self.active == nil {
                self.deactivatePiPAudioSessionIfOwned()
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID else { return }
            self.isPiPActive = false
            if self.isSceneActive || self.active == nil {
                self.deactivatePiPAudioSessionIfOwned()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID else {
                completionHandler(false)
                return
            }
            self.isPiPActive = false
            if let state = self.active {
                self.onRestoreFromPiP?(state)
                completionHandler(true)
            } else {
                completionHandler(false)
            }
        }
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension FloatingLiveCardController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor [weak self] in
            self?.setPaused(!playing)
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        pausedLock.withLock { $0 }
    }

    /// Nonisolated read of paused state for thread-safety testing and AVKit callbacks.
    nonisolated var isPlaybackPausedThreadSafe: Bool {
        pausedLock.withLock { $0 }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor [weak self] in
            guard let self, newRenderSize.width > 0, newRenderSize.height > 0 else { return }
            self.pipRenderSize = CGSize(width: CGFloat(newRenderSize.width), height: CGFloat(newRenderSize.height))
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
