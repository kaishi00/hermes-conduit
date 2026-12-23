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
    /// Authoritative durable chat ID when known, used to reject rebound
    /// runtime aliases that Hermes later assigns to a different chat.
    var durableSessionID: String?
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
    /// Returns whether the currently floated card belongs to a biometric-locked
    /// dashboard (which must never hand over to system PiP over other apps).
    var isBiometricLockRequired: () -> Bool = { false }
    /// Resolves a runtime session ID to its authoritative durable chat ID on
    /// `(dashboardID, profile)` so rebound runtime aliases cannot hijack a
    /// floated card or mark another chat's card as floating.
    var canonicalDurableID: ((_ sessionID: String, _ dashboardID: UUID?, _ profile: String) -> String?)?
    /// Looks up the catalog row's durable ID owning `sessionID` on
    /// `(dashboardID, profile)` so even a card floated before its durable ID
    /// was known rejects runtime aliases owned by a different catalog chat.
    var catalogDurableOwner: ((_ sessionID: String, _ dashboardID: UUID?, _ profile: String) -> String?)?

    /// The durable chat a runtime ID was made for, when Hermes itself named
    /// it first and no other chat has claimed it since
    /// (`ConversationIdentityIndex.firstNamedDurableID`).
    var firstNamedDurableID: ((_ sessionID: String, _ dashboardID: UUID?, _ profile: String) -> String?)?

    /// Held update while `isPaused == true`, flushed on resume.
    private var pendingWhilePaused: RichCard?
    private var throttle = FloatingLiveCardThrottle()
    private var scheduledPiPRender: Task<Void, Never>?
    private var pipImagePrefetchTasks: [String: Task<Void, Never>] = [:]
    private var inFlightImagePrefetchTokens: [String: UUID] = [:]
    private var failedImagePrefetchAt: [String: Date] = [:]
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
        durableSessionID: String? = nil,
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil,
        checklistContext: RichChecklistContext? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        let rawIDs = ([sessionID] + sessionIDs).filter { !$0.isEmpty }
        let resolvedDurable: String? = {
            if let durableSessionID, !durableSessionID.isEmpty { return durableSessionID }
            for id in rawIDs {
                if let durable = canonicalDurableID?(id, dashboardID, profile), !durable.isEmpty {
                    return durable
                }
            }
            return nil
        }()
        let ids = Array(Set(rawIDs + (resolvedDurable.map { [$0] } ?? [])))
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
            durableSessionID: resolvedDurable,
            primarySessionID: sessionID,
            chatTitle: chatTitle
        )
        isPaused = false
        pendingWhilePaused = nil
        if canUseSystemPiP {
            preparePiPIfSupported()
            // Do not acquire an audio lease while merely floating in the foreground
            // (avoids ducking music or stealing Now Playing). The lease is acquired
            // on explicit `startPiP()` or when the scene leaves active for handover.
            if !isSceneActive {
                activatePiPAudioSessionIfNeeded()
            }
            schedulePiPFrame(from: previous, to: card, urgent: true)
        } else {
            teardownPiP()
        }
    }

    /// Floats `card`, or closes it if the exact same live card is already floating.
    func toggleFloat(
        _ card: RichCard,
        dashboardID: UUID?,
        profile: String,
        workspaceProfile: String? = nil,
        sessionID: String,
        sessionIDs: [String] = [],
        durableSessionID: String? = nil,
        chatTitle: String? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil,
        checklistContext: RichChecklistContext? = nil,
        sameChat: ((String, String) -> Bool)? = nil
    ) {
        guard let liveName = card.live, !liveName.isEmpty else { return }
        let incoming = [sessionID] + sessionIDs + (durableSessionID.map { [$0] } ?? [])
        if isFloating(liveName: liveName, dashboardID: dashboardID, profile: profile, sessionIDs: incoming, sameChat: sameChat) {
            dismiss()
        } else {
            float(
                card,
                dashboardID: dashboardID,
                profile: profile,
                workspaceProfile: workspaceProfile,
                sessionID: sessionID,
                sessionIDs: sessionIDs,
                durableSessionID: durableSessionID,
                chatTitle: chatTitle,
                gatewayResolver: gatewayResolver,
                checklistContext: checklistContext
            )
        }
    }

    /// Arms the PiP audio lease only when Conduit is leaving the foreground
    /// with an unprotected floated card so automatic PiP handover works without
    /// ducking other apps' audio while floating inside Conduit or leaking a
    /// biometric-locked dashboard's card over other apps.
    func noteSceneActive(_ sceneActive: Bool) {
        isSceneActive = sceneActive
        if sceneActive {
            if !isPiPActive {
                deactivatePiPAudioSessionIfOwned()
            }
            if active != nil {
                if canUseSystemPiP {
                    preparePiPIfSupported()
                } else {
                    teardownPiP()
                }
            }
        } else if active != nil {
            if canUseSystemPiP {
                preparePiPIfSupported()
                activatePiPAudioSessionIfNeeded()
            } else {
                teardownPiP()
            }
        }
    }

    /// `state`'s durable chat ID: the one it was floated with or has learned,
    /// or, for a card floated before its chat had one, the one Hermes named
    /// for its runtime since (issue 5239). A runtime ID that another chat was
    /// opened under names nothing.
    func durableID(of state: FloatingLiveCardState) -> String? {
        func named(_ id: String) -> String? {
            firstNamedDurableID?(id, state.dashboardID, state.profile).flatMap { $0.isEmpty ? nil : $0 }
        }
        if let durable = state.durableSessionID, !durable.isEmpty {
            // A chat listed by its runtime ID alone floats bound to that.
            return named(durable) ?? durable
        }
        let owners = Set(state.sessionIDs.compactMap { named($0) })
        return owners.count == 1 ? owners.first : nil
    }

    private struct ChatMatchResult {
        let matched: Bool
        let validKnownIDs: [String]
        let learnedDurableID: String?
        let incomingOwners: Set<String>
    }

    private func matchChat(
        active: FloatingLiveCardState,
        incomingIDs: Set<String>,
        sameChat: ((String, String) -> Bool)?
    ) -> ChatMatchResult {
        // Only treat a durable ID already bound to `active` as authoritative;
        // never infer `activeDurable` from a catalog row via a runtime alias,
        // because Hermes may have rebound that runtime alias to a different
        // chat whose live catalog row now has `id == runtime, storedSessionId == otherDurable`.
        // The chat's own first durable ID counts (`durableID(of:)`).
        let activeDurable = durableID(of: active)
        let validKnownIDs: [String] = active.sessionIDs.filter { known in
            guard let activeDurable,
                  let owner = canonicalDurableID?(known, active.dashboardID, active.profile),
                  !owner.isEmpty else {
                return true
            }
            return owner == activeDurable
        }
        let validKnownSet = Set(validKnownIDs + (activeDurable.map { [$0] } ?? []))
        let incomingOwners = Set(incomingIDs.compactMap { id -> String? in
            guard let owner = canonicalDurableID?(id, active.dashboardID, active.profile), !owner.isEmpty else {
                return nil
            }
            return owner
        })
        if let activeDurable, !incomingOwners.isEmpty, !incomingOwners.contains(activeDurable) {
            return ChatMatchResult(matched: false, validKnownIDs: Array(validKnownSet), learnedDurableID: activeDurable, incomingOwners: incomingOwners)
        }
        // When the floated chat still has no durable ID (`activeDurable == nil`),
        // reject any incoming update whose runtime ID is now claimed by a durable owner
        // (via `canonicalDurableID` or a catalog row) that was NOT already among the
        // floated chat's retained IDs — even if that catalog row now carries the
        // rebound runtime ID as its live `row.id`.
        if activeDurable == nil {
            let catalogOwners = Set(incomingIDs.compactMap { id -> String? in
                guard let owner = catalogDurableOwner?(id, active.dashboardID, active.profile), !owner.isEmpty else {
                    return nil
                }
                return owner
            })
            let allClaimedOwners = incomingOwners.union(catalogOwners)
            let conflictingOwner = allClaimedOwners.contains { owner in
                !active.sessionIDs.contains(owner)
                    && (catalogDurableOwner?(owner, active.dashboardID, active.profile) != nil || catalogOwners.contains(owner))
            }
            if conflictingOwner {
                return ChatMatchResult(matched: false, validKnownIDs: Array(validKnownSet), learnedDurableID: nil, incomingOwners: incomingOwners)
            }
        }
        let expandedIncoming = incomingIDs.union(incomingOwners)
        let matchesDirectly = !expandedIncoming.isDisjoint(with: validKnownSet)
        let matchesByAlias = !matchesDirectly && (sameChat.map { check in
            validKnownSet.contains { known in incomingIDs.contains { check(known, $0) } }
        } ?? false)
        let learnedDurable = activeDurable ?? (incomingOwners.count == 1 ? incomingOwners.first : nil)
        return ChatMatchResult(
            matched: matchesDirectly || matchesByAlias,
            validKnownIDs: Array(validKnownSet),
            learnedDurableID: learnedDurable,
            incomingOwners: incomingOwners
        )
    }

    func isFloating(
        liveName: String,
        dashboardID: UUID?,
        profile: String? = nil,
        sessionIDs: [String],
        sameChat: ((String, String) -> Bool)? = nil
    ) -> Bool {
        guard let active, active.liveName == liveName, active.dashboardID == dashboardID else { return false }
        if let profile, !profile.isEmpty, active.profile != profile { return false }
        let incoming = Set(sessionIDs.filter { !$0.isEmpty })
        if incoming.isEmpty || active.sessionIDs.isEmpty { return true }
        return matchChat(active: active, incomingIDs: incoming, sameChat: sameChat).matched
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
        guard !incomingIDs.isEmpty else { return }
        let match = matchChat(active: current, incomingIDs: incomingIDs, sameChat: sameChat)
        guard match.matched else { return }
        guard let updated = cards.last(where: { $0.live == current.liveName }) else { return }

        // Keep only still-owned IDs (pruning rebound runtime aliases) plus the
        // newly observed IDs and authoritative durable owner for this chat.
        current.durableSessionID = match.learnedDurableID
        current.sessionIDs = Array(Set(match.validKnownIDs).union(incomingIDs).union(match.incomingOwners))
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
        for task in pipImagePrefetchTasks.values { task.cancel() }
        pipImagePrefetchTasks.removeAll()
        inFlightImagePrefetchTokens.removeAll()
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

    /// System PiP is never permitted for a biometric-locked dashboard's card,
    /// because the app-window privacy shield cannot cover an external PiP window.
    var canUseSystemPiP: Bool {
        Self.isSystemPiPSupported && !isBiometricLockRequired()
    }

    func startPiP() {
        guard active != nil, canUseSystemPiP else {
            if isBiometricLockRequired() { teardownPiP() }
            return
        }
        preparePiPIfSupported()
        renderAndEnqueueCurrentFrame()
        guard let pipController, pipController.isPictureInPicturePossible else {
            if isSceneActive && !isPiPActive {
                deactivatePiPAudioSessionIfOwned()
            }
            return
        }
        activatePiPAudioSessionIfNeeded()
        pipController.startPictureInPicture()
    }

    func stopPiP() {
        pipController?.stopPictureInPicture()
    }

    private func preparePiPIfSupported() {
        guard canUseSystemPiP else {
            teardownPiP()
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
        guard canUseSystemPiP else { return }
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
        guard let state = active, canUseSystemPiP else { return }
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

    struct PiPImagePrefetchTarget: Equatable {
        let source: RichCardImageSource
        let maxPixelSize: CGFloat

        var dedupeKey: String {
            switch source {
            case .remote(let url):
                return "remote|\(Int(maxPixelSize))|\(url.absoluteString)"
            case .gateway(let path, let mtime):
                return "gateway|\(Int(maxPixelSize))|\(path)|\(mtime.map(String.init) ?? "")"
            }
        }
    }

    /// Image targets for PiP prefetching (both remote https and gateway-local
    /// `MEDIA:` images across `media` cards and `composed` `image` elements),
    /// matching the exact `maxPixelSize` each `RichCardImage` view reads
    /// (`512` for audio artwork, `2048` for tiles and composed images).
    static func pipImagePrefetchTargets(for card: RichCard) -> [PiPImagePrefetchTarget] {
        var targets: [PiPImagePrefetchTarget] = card.media.compactMap { item in
            switch item.kind {
            case .image:
                guard let source = item.imageSource else { return nil }
                return PiPImagePrefetchTarget(source: source, maxPixelSize: BoundedRemoteImage.replyMaxPixelSize)
            case .video:
                guard let artwork = item.artwork else { return nil }
                return PiPImagePrefetchTarget(source: .remote(artwork), maxPixelSize: BoundedRemoteImage.replyMaxPixelSize)
            case .audio:
                guard let artwork = item.artwork else { return nil }
                return PiPImagePrefetchTarget(source: .remote(artwork), maxPixelSize: 512)
            }
        }
        for section in card.sections {
            for element in section.elements where element.kind == .image {
                if let source = element.imageSource {
                    targets.append(PiPImagePrefetchTarget(source: source, maxPixelSize: BoundedRemoteImage.replyMaxPixelSize))
                }
            }
        }
        return targets
    }

    /// Whether `card` draws the image a prefetch was keyed by.
    static func pipCard(_ card: RichCard, shows key: String) -> Bool {
        pipImagePrefetchTargets(for: card).contains { $0.dedupeKey == key }
    }

    private func isPiPImageCached(_ target: PiPImagePrefetchTarget) -> Bool {
        switch target.source {
        case .remote(let url):
            return BoundedRemoteImage.cachedImage(url, maxPixelSize: target.maxPixelSize) != nil
        case .gateway(let path, let mtime):
            guard let diskKey = gatewayResolver?.imageCacheKey(forCardMediaPath: path, mtime: mtime) else {
                return true
            }
            let memoryKey = RichCardImage<EmptyView>.memoryCacheKey(diskKey: diskKey, maxPixelSize: target.maxPixelSize)
            return TranscriptPictureMemory.image(for: memoryKey) != nil
        }
    }

    private func prefetchUncachedPiPImagesIfNeeded(for card: RichCard) {
        let now = Date()
        let targets = Self.pipImagePrefetchTargets(for: card).filter { target in
            if isPiPImageCached(target) { return false }
            let key = target.dedupeKey
            if inFlightImagePrefetchTokens[key] != nil { return false }
            if let failedAt = failedImagePrefetchAt[key],
               now.timeIntervalSince(failedAt) < Self.failedImagePrefetchBackoff {
                return false
            }
            return true
        }
        guard !targets.isEmpty else { return }

        for target in targets {
            let key = target.dedupeKey
            let token = UUID()
            inFlightImagePrefetchTokens[key] = token
            let resolver = gatewayResolver
            pipImagePrefetchTasks[key] = Task { @MainActor [weak self] in
                defer {
                    if self?.inFlightImagePrefetchTokens[key] == token {
                        self?.inFlightImagePrefetchTokens.removeValue(forKey: key)
                        self?.pipImagePrefetchTasks.removeValue(forKey: key)
                    }
                }
                let loaded: Bool
                switch target.source {
                case .remote(let url):
                    let outcome = await BoundedRemoteImage.load(url, maxPixelSize: target.maxPixelSize)
                    if case .image = outcome { loaded = true } else { loaded = false }
                case .gateway(let path, let mtime):
                    loaded = await Self.prefetchGatewayImage(
                        path: path,
                        mtime: mtime,
                        maxPixelSize: target.maxPixelSize,
                        resolver: resolver
                    )
                }
                guard let self, !Task.isCancelled else { return }
                if loaded {
                    self.failedImagePrefetchAt.removeValue(forKey: key)
                    // The card on show may be a newer one than the load was
                    // started for: a finished card's last frame drew without
                    // this image while it was loading (issue 5241).
                    if let current = self.active?.card, Self.pipCard(current, shows: key) {
                        self.renderAndEnqueueCurrentFrame()
                    }
                } else {
                    self.failedImagePrefetchAt[key] = Date()
                }
            }
        }
    }

    private static func prefetchGatewayImage(
        path: String,
        mtime: Int64?,
        maxPixelSize: CGFloat,
        resolver: GatewayMediaDataURLResolver?
    ) async -> Bool {
        guard let resolver,
              let diskKey = resolver.imageCacheKey(forCardMediaPath: path, mtime: mtime) else { return false }
        let memoryKey = RichCardImage<EmptyView>.memoryCacheKey(diskKey: diskKey, maxPixelSize: maxPixelSize)
        if TranscriptPictureMemory.image(for: memoryKey) != nil { return true }
        let generation = TranscriptImageCache.generation
        guard case .dataURL(let dataURL) = await resolver.cardImageRead(for: path),
              !Task.isCancelled else { return false }
        let decoded = await Task.detached(priority: .userInitiated) { () -> BoundedRemoteImage.Outcome in
            guard let data = DataURLLimits.decodeBase64DataURL(dataURL, prefix: "data:image/") else {
                return .unavailable
            }
            let outcome = BoundedRemoteImage.decode(data, maxPixelSize: maxPixelSize)
            if case .image = outcome {
                TranscriptImageCache.store(
                    data,
                    fileExtension: TranscriptImageCache.fileExtension(forDataURL: dataURL),
                    for: diskKey,
                    generation: generation
                )
            }
            return outcome
        }.value
        guard !Task.isCancelled, case .image(let image) = decoded else { return false }
        if generation == TranscriptImageCache.generation {
            TranscriptPictureMemory.remember(image, for: memoryKey)
        }
        return true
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
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID, self.active != nil else { return }
            self.setPaused(!playing)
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
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor [weak self] in
            guard let self, self.pipControllerID == controllerID, self.active != nil,
                  newRenderSize.width > 0, newRenderSize.height > 0 else { return }
            self.pipRenderSize = CGSize(width: CGFloat(newRenderSize.width), height: CGFloat(newRenderSize.height))
            self.renderAndEnqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
