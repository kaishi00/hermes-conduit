//
//  LocalLiveVideoCapture.swift
//  Conduit
//
//  1 fps live camera streaming for Local Live calls on vision-capable
//  backends (MiniCPM-o 5.5 map.realtime and omni front models). Capture uses
//  a video-only AVCaptureSession that explicitly leaves the application's
//  AVAudioSession untouched, preserving .voiceChat hardware echo cancellation.
//

import AVFoundation
import Combine
import SwiftUI
import UIKit

@MainActor
final class LocalLiveVideoController: ObservableObject {
    @Published private(set) var isStreaming = false
    @Published private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var latestFrameJPEG: Data?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isFreezingSnapshot = false
    /// The camera takes a moment to turn around: a second tap waits for it.
    @Published private(set) var isSwitchingCamera = false

    var onStateChanged: (@MainActor (_ active: Bool, _ source: String, _ label: String?) -> Void)?
    var mayStart: @MainActor () -> Bool = { true }
    var onFrame: (@MainActor (_ jpeg: Data, _ source: String) -> Void)?
    var onFreezeSnapshot: (@MainActor (_ image: UIImage) async -> String?)?

    var canFreezeSnapshot: Bool {
        isStreaming && previewImage != nil && !isFreezingSnapshot
    }

    var cameraLabel: String {
        cameraPosition == .front ? "Front Camera" : "Back Camera"
    }

    private var latestHighResImage: UIImage?

    private let forceSyntheticCapture: Bool
    private var worker: LocalLiveCameraWorker?
    private var startTask: Task<Void, Never>?
    private var simulatorTimer: Task<Void, Never>?
    private var backgroundObserver: NSObjectProtocol?
    private var captureGeneration: UInt64 = 0
    private var syntheticTick = 0

    init(forceSyntheticCapture: Bool = false) {
        self.forceSyntheticCapture = forceSyntheticCapture
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        startTask?.cancel()
        simulatorTimer?.cancel()
        worker?.stop()
    }

    static var isSupportedOnDevice: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
            || AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil
        #endif
    }

    func toggle() {
        if isStreaming {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard mayStart(), !isStreaming else { return }
        errorMessage = nil
        startTask?.cancel()
        startTask = nil
        captureGeneration &+= 1
        let generation = captureGeneration
        if forceSyntheticCapture {
            startSyntheticFeed(generation: generation)
            return
        }
        #if targetEnvironment(simulator)
        startSyntheticFeed(generation: generation)
        #else
        if !Self.isSupportedOnDevice {
            startSyntheticFeed(generation: generation)
            return
        }
        startTask = Task { @MainActor [weak self] in
            await self?.startHardwareCapture(generation: generation)
        }
        #endif
    }

    func stop() {
        captureGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        simulatorTimer?.cancel()
        simulatorTimer = nil
        worker?.stop()
        worker = nil
        let wasStreaming = isStreaming
        isStreaming = false
        isSwitchingCamera = false
        previewImage = nil
        latestHighResImage = nil
        latestFrameJPEG = nil
        errorMessage = nil
        if wasStreaming {
            onStateChanged?(false, "camera", cameraLabel)
        }
    }

    /// Captures the latest full-resolution frame without interrupting 1 fps capture.
    func captureHighResImage() -> UIImage? {
        guard isStreaming else { return nil }
        return latestHighResImage ?? previewImage
    }

    func freezeAndSendSnapshot() {
        guard canFreezeSnapshot, let image = captureHighResImage(), let onFreezeSnapshot else { return }
        let generation = captureGeneration
        errorMessage = nil
        isFreezingSnapshot = true
        Task { @MainActor [weak self] in
            guard self?.captureGeneration == generation else {
                self?.isFreezingSnapshot = false
                return
            }
            let err = await onFreezeSnapshot(image)
            guard let self else { return }
            self.isFreezingSnapshot = false
            if let err, !err.isEmpty, self.captureGeneration == generation {
                self.errorMessage = err
                UIAccessibility.post(notification: .announcement, argument: err)
            }
        }
    }

    /// Delivers a captured hardware frame (full-res image for Freeze, 320 px preview, and 1 fps JPEG).
    func receiveHardwareFrame(fullImage: UIImage, previewImage: UIImage, jpeg: Data) {
        self.previewImage = previewImage
        self.latestHighResImage = fullImage
        self.latestFrameJPEG = jpeg
        self.onFrame?(jpeg, "camera")
    }

    func flipCamera() {
        guard !isSwitchingCamera else { return }
        let targetPosition: AVCaptureDevice.Position = (cameraPosition == .back) ? .front : .back
        guard isStreaming else {
            cameraPosition = targetPosition
            return
        }
        let generation = captureGeneration
        if forceSyntheticCapture {
            cameraPosition = targetPosition
            onStateChanged?(true, "camera", cameraLabel)
            emitSyntheticFrame(generation: generation)
            return
        }
        #if targetEnvironment(simulator)
        cameraPosition = targetPosition
        onStateChanged?(true, "camera", cameraLabel)
        emitSyntheticFrame(generation: generation)
        #else
        if let worker {
            errorMessage = nil
            isSwitchingCamera = true
            worker.switchCamera(to: targetPosition) { [weak self] succeeded in
                Task { @MainActor [weak self] in
                    guard let self, self.isStreaming, self.captureGeneration == generation else { return }
                    self.isSwitchingCamera = false
                    guard succeeded else {
                        let failure = AppLocalization.string("Couldn't switch the camera.", table: .voice)
                        self.errorMessage = failure
                        UIAccessibility.post(notification: .announcement, argument: failure)
                        return
                    }
                    self.cameraPosition = targetPosition
                    self.onStateChanged?(true, "camera", self.cameraLabel)
                }
            }
        } else {
            cameraPosition = targetPosition
            onStateChanged?(true, "camera", cameraLabel)
            emitSyntheticFrame(generation: generation)
        }
        #endif
    }

    // MARK: Hardware capture

    private func startHardwareCapture(generation: UInt64) async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, self.captureGeneration == generation else { return }
            guard granted else {
                errorMessage = AppLocalization.string("Camera access is off in Settings.", table: .voice)
                return
            }
        case .denied, .restricted:
            errorMessage = AppLocalization.string("Camera access is off in Settings.", table: .voice)
            return
        @unknown default:
            return
        }

        guard !Task.isCancelled, self.captureGeneration == generation, !isStreaming else { return }
        let position = cameraPosition
        let captureWorker = LocalLiveCameraWorker(
            position: position,
            onFrame: { [weak self] fullImage, preview, jpeg in
                Task { @MainActor [weak self] in
                    guard let self, self.isStreaming, self.captureGeneration == generation else { return }
                    self.receiveHardwareFrame(fullImage: fullImage, previewImage: preview, jpeg: jpeg)
                }
            },
            onSetupFailed: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.worker?.stop()
                    self.worker = nil
                    let wasStreaming = self.isStreaming
                    self.isStreaming = false
                    self.isSwitchingCamera = false
                    self.previewImage = nil
                    self.latestHighResImage = nil
                    self.latestFrameJPEG = nil
                    self.errorMessage = AppLocalization.string("Could not start the camera.", table: .voice)
                    if wasStreaming {
                        self.onStateChanged?(false, "camera", self.cameraLabel)
                    }
                }
            }
        )
        worker = captureWorker
        isStreaming = true
        onStateChanged?(true, "camera", cameraLabel)
        captureWorker.start()
    }

    // MARK: Deterministic 1 fps synthetic camera (Simulator & headless verification)

    private func startSyntheticFeed(generation: UInt64) {
        isStreaming = true
        syntheticTick = 0
        onStateChanged?(true, "camera", cameraLabel)
        emitSyntheticFrame(generation: generation)
        simulatorTimer?.cancel()
        simulatorTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isStreaming, self.captureGeneration == generation else { return }
                self.emitSyntheticFrame(generation: generation)
            }
        }
    }

    private func emitSyntheticFrame(generation: UInt64) {
        syntheticTick &+= 1
        let lens = cameraPosition == .front ? "FRONT" : "REAR"
        let tick = syntheticTick
        Task.detached(priority: .userInitiated) { [weak self] in
            let image = Self.renderSyntheticCameraImage(lens: lens, tick: tick)
            guard let jpeg = LiveVoicePhotoFrame.jpeg(from: image) else { return }
            await MainActor.run {
                guard let self, self.isStreaming, self.captureGeneration == generation else { return }
                self.previewImage = image
                self.latestHighResImage = image
                self.latestFrameJPEG = jpeg
                self.onFrame?(jpeg, "camera")
            }
        }
    }

    nonisolated static func renderSyntheticCameraImage(lens: String, tick: Int) -> UIImage {
        let size = CGSize(width: 640, height: 480)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let colors = [
                UIColor(red: 0.09, green: 0.14, blue: 0.24, alpha: 1).cgColor,
                UIColor(red: 0.16, green: 0.27, blue: 0.38, alpha: 1).cgColor,
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            } else {
                UIColor.darkGray.setFill()
                ctx.fill(rect)
            }
            UIColor.white.withAlphaComponent(0.16).setStroke()
            let grid = UIBezierPath()
            for x in stride(from: CGFloat(80), to: size.width, by: 80) {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: CGFloat(80), to: size.height, by: 80) {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            grid.lineWidth = 1
            grid.stroke()

            let pulseX = CGFloat(120 + ((tick * 56) % 400))
            let marker = CGRect(x: pulseX - 28, y: 200, width: 56, height: 56)
            UIColor.systemTeal.withAlphaComponent(0.85).setFill()
            UIBezierPath(ovalIn: marker).fill()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: UIColor.white,
            ]
            let label = "CONDUIT LIVE 1 FPS · \(lens) · #\(tick)"
            label.draw(at: CGPoint(x: 28, y: 28), withAttributes: attrs)
        }
    }
}

private final class LocalLiveCameraWorker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.milim.relay.localLiveVideo", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onFrame: @Sendable (UIImage, UIImage, Data) -> Void
    private let onSetupFailed: @Sendable () -> Void
    private var lastFrameTime: CFTimeInterval = 0
    private var currentPosition: AVCaptureDevice.Position

    init(
        position: AVCaptureDevice.Position,
        onFrame: @escaping @Sendable (UIImage, UIImage, Data) -> Void,
        onSetupFailed: @escaping @Sendable () -> Void
    ) {
        self.currentPosition = position
        self.onFrame = onFrame
        self.onSetupFailed = onSetupFailed
        super.init()
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            // Critical: never let AVCaptureSession reconfigure or touch AVAudioSession
            // while .voiceChat echo cancellation is active on the call.
            self.session.automaticallyConfiguresApplicationAudioSession = false
            self.session.usesApplicationAudioSession = false
            if self.session.canSetSessionPreset(.hd1280x720) {
                self.session.sessionPreset = .hd1280x720
            } else if self.session.canSetSessionPreset(.vga640x480) {
                self.session.sessionPreset = .vga640x480
            }
            let addedInput = self.installVideoInput(position: self.currentPosition)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.queue)
            let addedOutput: Bool
            if addedInput, self.session.canAddOutput(output) {
                self.session.addOutput(output)
                addedOutput = true
            } else {
                addedOutput = false
            }
            self.session.commitConfiguration()
            guard addedInput, addedOutput else {
                self.onSetupFailed()
                return
            }
            self.session.startRunning()
        }
    }

    func switchCamera(to position: AVCaptureDevice.Position, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            let previousPosition = self.currentPosition
            let previousInputs = self.session.inputs
            self.session.beginConfiguration()
            for input in previousInputs {
                self.session.removeInput(input)
            }
            let succeeded: Bool
            if self.installVideoInput(position: position) {
                self.currentPosition = position
                succeeded = true
            } else {
                self.currentPosition = previousPosition
                for input in previousInputs where self.session.canAddInput(input) {
                    self.session.addInput(input)
                }
                succeeded = false
            }
            self.session.commitConfiguration()
            completion(succeeded)
        }
    }

    func stop() {
        queue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    @discardableResult
    private func installVideoInput(position: AVCaptureDevice.Position) -> Bool {
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? AVCaptureDevice.default(for: .video)
        guard let device, let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return false }
        session.addInput(input)
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrameTime >= 0.95 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrameTime = now
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = LiveVoicePhotoFrame.jpeg(from: uiImage),
              let preview = LiveVoicePhotoFrame.scaled(uiImage, longestSide: 320) else { return }
        onFrame(uiImage, preview, jpeg)
    }
}

/// Compact live camera preview card shown on the call stage while 1 fps live
/// video is active.
struct LocalLiveVideoPreviewCard: View {
    @ObservedObject var controller: LocalLiveVideoController

    var body: some View {
        if controller.isStreaming {
            VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                ZStack(alignment: .topLeading) {
                    if let image = controller.previewImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 96, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.18))
                            .frame(width: 96, height: 72)
                            .overlay {
                                Image(systemName: "video.fill")
                                    .scaledFont(.body)
                                    .foregroundStyle(.secondary)
                            }
                    }
                    Text(AppLocalization.string("Live video", table: .voice))
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.red.opacity(0.88)))
                        .padding(5)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(AppLocalization.string("Live video", table: .voice))
                        .scaledFont(.subheadline.weight(.semibold))
                    Text(AppLocalization.string("Shares 1 frame per second from your camera during this Local Live call", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Button {
                    controller.freezeAndSendSnapshot()
                } label: {
                    Image(systemName: "camera.fill")
                        .scaledFont(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!controller.canFreezeSnapshot)
                .conduitGlassControl(cornerRadius: 22)
                .accessibilityLabel(Text(AppLocalization.string("Freeze & send to Hermes", table: .voice)))

                Button {
                    controller.flipCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .scaledFont(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isSwitchingCamera)
                .conduitGlassControl(cornerRadius: 22)
                .accessibilityLabel(Text(AppLocalization.string("Switch camera", table: .voice)))

                Button {
                    controller.stop()
                } label: {
                    Image(systemName: "video.slash.fill")
                        .scaledFont(.body.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .conduitGlassControl(cornerRadius: 22)
                .accessibilityLabel(Text(AppLocalization.string("Stop live video", table: .voice)))
            }
            .padding(10)
            .conduitGlassControl(cornerRadius: 18, interactive: false)
            .accessibilityIdentifier("voice.localLive.videoPreview")
            if let error = controller.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("voice.localLive.videoError")
            }
            }
        } else if let error = controller.errorMessage {
            Label(error, systemImage: "video.slash")
                .scaledFont(.footnote)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("voice.localLive.videoError")
        }
    }
}
