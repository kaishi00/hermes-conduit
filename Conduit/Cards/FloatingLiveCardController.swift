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
    let profile: String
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
    @Published private(set) var active: FloatingLiveCardState?
    @Published var corner: FloatingCardCorner = .bottomTrailing
    @Published var expanded: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var isPiPActive: Bool = false
    @Published private(set) var isPiPPossible: Bool = false

    /// Resolver kept alongside the active card so gateway-local images and
    /// profile-scoped views keep rendering when the user navigates away.
    private(set) var gatewayResolver: GatewayMediaDataURLResolver?

    /// Invoked when the user taps Restore UI in system PiP.
    var onRestoreFromPiP: (() -> Void)?

    /// Held update while `isPaused == true`, flushed on resume.
    private var pendingWhilePaused: RichCard?
    private var throttle = FloatingLiveCardThrottle()
    private var scheduledPiPRender: Task<Void, Never>?

    /// System PiP machinery (only attached while a live card is active).
    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipRenderSize = CGSize(width: 640, height: 420)
    private var ownsAudioSession = false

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
        sessionID: String,
        sessionIDs: [String] = [],
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        let ids = Array(Set(([sessionID] + sessionIDs).filter { !$0.isEmpty }))
        let previous = active?.card
        active = FloatingLiveCardState(
            liveName: liveName,
            card: card,
            dashboardID: dashboardID,
            profile: profile,
            sessionIDs: ids,
            primarySessionID: sessionID,
            chatTitle: chatTitle
        )
        self.gatewayResolver = gatewayResolver
        isPaused = false
        pendingWhilePaused = nil
        preparePiPIfSupported()
        schedulePiPFrame(from: previous, to: card, urgent: true)
    }

    /// Floats `card`, or closes it if the exact same live card is already floating.
    func toggleFloat(
        _ card: RichCard,
        dashboardID: UUID?,
        profile: String,
        sessionID: String,
        sessionIDs: [String] = [],
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        if isFloating(liveName: liveName, dashboardID: dashboardID, sessionIDs: [sessionID] + sessionIDs) {
            dismiss()
        } else {
            float(
                card,
                dashboardID: dashboardID,
                profile: profile,
                sessionID: sessionID,
                sessionIDs: sessionIDs,
                chatTitle: chatTitle,
                gatewayResolver: gatewayResolver
            )
        }
    }

    func isFloating(liveName: String, dashboardID: UUID?, sessionIDs: [String]) -> Bool {
        guard let active, active.liveName == liveName, active.dashboardID == dashboardID else { return false }
        let incoming = Set(sessionIDs.filter { !$0.isEmpty })
        if incoming.isEmpty || active.sessionIDs.isEmpty { return true }
        return !incoming.isDisjoint(with: active.sessionIDs)
    }

    /// Updates the floating card in place if `cards` contains a newer version
    /// for the same dashboard, profile, chat, and `live` name.
    func updateIfMatching(
        cards: [RichCard],
        dashboardID: UUID?,
        profile: String,
        sessionIDs: [String]
    ) {
        guard var current = active else { return }
        guard current.dashboardID == dashboardID, current.profile == profile else { return }
        let incomingIDs = Set(sessionIDs.filter { !$0.isEmpty })
        let knownIDs = Set(current.sessionIDs)
        guard !incomingIDs.isEmpty, !incomingIDs.isDisjoint(with: knownIDs) else { return }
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
        throttle.reset()
        pendingWhilePaused = nil
        isPaused = false
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        teardownPiP()
        active = nil
        gatewayResolver = nil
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
            controller.delegate = self
            controller.requiresLinearPlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                Task { @MainActor [weak self] in
                    self?.isPiPPossible = controller.isPictureInPicturePossible
                }
            }
            pipController = controller
        }
        isPiPPossible = pipController?.isPictureInPicturePossible ?? false
    }

    private func teardownPiP() {
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        isPiPActive = false
        isPiPPossible = false
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        deactivatePiPAudioSessionIfOwned()
    }

    /// iOS requires an active `.playback` audio session for PiP to detach over
    /// other apps. Only configures when no voice call owns the session.
    private func activatePiPAudioSessionIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        guard session.category != .playAndRecord else { return }
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            ownsAudioSession = true
        } catch {
            ownsAudioSession = false
        }
    }

    private func deactivatePiPAudioSessionIfOwned() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
                if self.throttle.consumeDue(at: Date()) {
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
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension FloatingLiveCardController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
            self?.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
            self?.pipController?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
            self?.deactivatePiPAudioSessionIfOwned()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
            self?.deactivatePiPAudioSessionIfOwned()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
            self?.onRestoreFromPiP?()
            completionHandler(true)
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
        MainActor.assumeIsolated { isPaused }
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
