//
//  ComposerCameraCaptureTests.swift
//  ConduitTests
//
//  The composer's Camera item: a taken photo goes up as a JPEG image and
//  obeys the attachment size limit.
//

import AVFoundation
import UIKit
import XCTest
@testable import Conduit

extension ComposerAttachmentPolicyTests {
    func testCameraPhotoIsStagedAsJPEGImage() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let outcome = ComposerBar.stageCapturedPhoto(image, limitMegabytes: 16)
        guard case .staged(let attachment) = outcome else {
            return XCTFail("expected a staged photo, got \(outcome)")
        }
        let url = try XCTUnwrap(URL(string: attachment.uri))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(attachment.kind, .image)
        XCTAssertEqual(attachment.name, "photo.jpg")
        XCTAssertEqual(attachment.mimeType, "image/jpeg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// A call's model gets a small copy of a voice screen's photo: under
    /// Qwen's size limit, no longer than 1280 on its longest side.
    func testALiveCallsCopyOfAPhotoFitsTheProvidersLimits() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4_032, height: 3_024), format: format).image { context in
            for row in 0..<48 {
                for column in 0..<64 {
                    UIColor(hue: CGFloat((row * 64 + column) % 97) / 97, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                    context.fill(CGRect(x: column * 63, y: row * 63, width: 63, height: 63))
                }
            }
        }
        let jpeg = try XCTUnwrap(LiveVoicePhotoFrame.jpeg(from: image))
        XCTAssertLessThanOrEqual(jpeg.count, LiveVoicePhotoFrame.maximumBytes)
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertLessThanOrEqual(max(decoded.size.width * decoded.scale, decoded.size.height * decoded.scale), 1_280)
        XCTAssertEqual(decoded.size.width / decoded.size.height, 4 / 3, accuracy: 0.01, "the shape is kept")
    }
}

/// The composer's Camera recording a video: kept out of the photo library,
/// staged like a picked video, within the attachment size limit.
extension ComposerAttachmentPolicyTests {
    func testTheCamerasRecordingCapFitsTheLimitOnceCompressed() {
        let cap = ComposerVideoCapture.maximumDuration(limitMegabytes: 16)
        XCTAssertEqual(cap, 111, "about 1 min 50 s at the default 16 MB")
        XCTAssertLessThanOrEqual(
            cap * ComposerVideoCapture.compressedBytesPerSecond,
            Double(AttachmentSizeLimit.byteLimit(megabytes: 16))
        )
        XCTAssertEqual(ComposerVideoCapture.maximumDuration(limitMegabytes: 256), 600, "never past the camera's own 10 minutes")
        XCTAssertEqual(ComposerVideoCapture.maximumDuration(limitMegabytes: 1), 15, "never under 15 seconds")
    }

    func testARecordingIsMovedIntoStagingAndStagedAsAVideo() async throws {
        // The picker's own temporary copy.
        let recorded = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-\(UUID().uuidString).MOV")
        try Data(repeating: 7, count: 4_096).write(to: recorded)
        let kept = try XCTUnwrap(ComposerVideoCapture.takeRecording(at: recorded))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path), "moved, not copied")
        XCTAssertEqual(kept.deletingLastPathComponent().standardizedFileURL, AttachmentStaging.directory.standardizedFileURL)

        let outcome = await ComposerVideoCapture.stage(recordingAt: kept, limitMegabytes: 16)
        guard case .staged(let attachment) = outcome else {
            return XCTFail("expected a staged video, got \(outcome)")
        }
        let url = try XCTUnwrap(URL(string: attachment.uri))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(attachment.kind, .video)
        XCTAssertEqual(attachment.name, "video.mov")
        XCTAssertEqual(attachment.mimeType, "video/quicktime")
    }

    /// Over the limit it's compressed; a file no reader takes can't be,
    /// and is named as too large, its copy removed.
    func testARecordingOverTheLimitThatCantBeCompressedIsLeftOut() async throws {
        let recorded = try AttachmentStaging.destination(for: "video.mov")
        try Data(repeating: 7, count: 2 * 1024 * 1024).write(to: recorded)
        let outcome = await ComposerVideoCapture.stage(recordingAt: recorded, limitMegabytes: 1)
        guard case .tooLarge(let name) = outcome else {
            return XCTFail("expected a too-large video, got \(outcome)")
        }
        XCTAssertEqual(name, "video.mov")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path))
    }
}

/// A recording over the limit goes as its Medium Quality copy.
extension ComposerAttachmentPolicyTests {
    func testARecordingOverTheLimitGoesAsItsCompressedCopy() async throws {
        let recorded = try AttachmentStaging.destination(for: "video.mov")
        defer { try? FileManager.default.removeItem(at: recorded) }
        try await Self.writeNoisyMovie(to: recorded, seconds: 1, attempts: 2)
        let size = try XCTUnwrap(AttachmentSizeLimit.fileSize(at: recorded))
        try XCTSkipIf(size <= AttachmentSizeLimit.byteLimit(megabytes: 1), "the encoder wrote a recording under 1 MB")

        let outcome = await ComposerVideoCapture.stage(recordingAt: recorded, limitMegabytes: 1)
        guard case .staged(let attachment) = outcome else {
            return XCTFail("expected the compressed copy staged, got \(outcome)")
        }
        let url = try XCTUnwrap(URL(string: attachment.uri))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(attachment.kind, .video)
        XCTAssertEqual(attachment.name, "video.mp4")
        XCTAssertEqual(attachment.mimeType, "video/mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path), "the original recording is removed")
        let copySize = try XCTUnwrap(AttachmentSizeLimit.fileSize(at: url))
        XCTAssertLessThan(copySize, size)
    }

    private struct NoisyMovieFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// A 720p movie of random pixels at a high bitrate, so a second of it
    /// is several megabytes. A writer that stops taking frames, or fails,
    /// throws at once rather than hanging the run (issue 3708).
    /// The fixture, written again once if the writer fails: on a loaded
    /// hosted simulator it failed on its own with "couldn't be removed"
    /// (Nightly 2026-12-16), which says nothing about the code under test.
    private static func writeNoisyMovie(to url: URL, seconds: Int, attempts: Int) async throws {
        for attempt in 1...attempts {
            do {
                return try await writeNoisyMovie(to: url, seconds: seconds)
            } catch where attempt < attempts {
                print("The noisy movie fixture failed (\(error)); writing it again")
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func writeNoisyMovie(to url: URL, seconds: Int) async throws {
        let width = 1_280, height = 720, fps = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 60_000_000],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        func failure(_ what: String) -> NoisyMovieFailure {
            if writer.status == .writing { writer.cancelWriting() }
            return NoisyMovieFailure(description: "\(what): \(String(describing: writer.error))")
        }
        guard writer.startWriting() else { throw failure("the writer didn't start") }
        writer.startSession(atSourceTime: .zero)
        var generator = SystemRandomNumberGenerator()
        for frame in 0..<(seconds * fps) {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else {
                    throw failure("the writer stopped taking frames at frame \(frame)")
                }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            guard let address = CVPixelBufferGetBaseAddress(pixels) else {
                CVPixelBufferUnlockBaseAddress(pixels, [])
                throw failure("frame \(frame)'s pixel buffer has no base address")
            }
            let base = address.assumingMemoryBound(to: UInt64.self)
            let words = CVPixelBufferGetBytesPerRow(pixels) * height / 8
            for index in 0..<words { base[index] = generator.next() }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
                throw failure("frame \(frame) wasn't appended")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw NoisyMovieFailure(description: "the writer didn't finish: \(String(describing: writer.error))")
        }
    }
}
