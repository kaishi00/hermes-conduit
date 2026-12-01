//
//  ComposerVideoCapture.swift
//  Conduit
//
//  A video recorded with the composer's Camera, attached without saving it
//  to the photo library. It's staged like a picked video (a file end to
//  end, sent through `file.attach` with an `@file:` line), within the
//  attachment size limit: the camera records at high quality for no longer than
//  the limit allows once compressed, and a recording over the limit goes
//  as a smaller copy, as Messages sends one.
//

import AVFoundation
import UIKit
import UniformTypeIdentifiers

enum ComposerVideoCapture {
    /// What the camera records at: its best, so a short clip, or any clip
    /// under a raised limit, goes as sharp as it was filmed. Longer ones
    /// go as the Medium Quality copy below. (The picker has no plain
    /// 720p, only an I-frame 720p meant for editing, with far larger files.)
    static let recordingQuality: UIImagePickerController.QualityType = .typeHigh
    /// The system camera's own default.
    static let longestRecording: TimeInterval = 10 * 60
    /// No limit leaves less than this.
    static let shortestCap: TimeInterval = 15
    /// About what a Medium Quality copy takes a second, sound included
    /// (about 1.2 Mbit/s). Only sizes the camera's cap, so a recording it
    /// allows fits the limit once compressed; the limit itself is checked
    /// on the file.
    static let compressedBytesPerSecond: Double = 150_000

    /// The longest recording whose compressed copy fits `limitMegabytes`:
    /// about 1 min 50 s at the default 16 MB, the camera's 10 minutes from
    /// 128 MB.
    static func maximumDuration(limitMegabytes: Int) -> TimeInterval {
        let bytes = Double(AttachmentSizeLimit.byteLimit(megabytes: limitMegabytes))
        let seconds = (bytes / compressedBytesPerSecond).rounded(.down)
        return min(longestRecording, max(shortestCap, seconds))
    }

    /// Moves the picker's recording into the staging folder, where it stays
    /// until it's sent or removed. Nil when it can't be kept.
    static func takeRecording(at url: URL) -> URL? {
        let type = UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie
        let name = AttachmentTypePolicy.filename(suggested: nil, type: type)
        guard let destination = try? AttachmentStaging.destination(for: name) else { return nil }
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else { return nil }
        }
        return destination
    }

    /// The composer's rules for a recording already in the staging folder:
    /// kept as recorded when it fits the limit, otherwise compressed, and
    /// named "video" with its type's extension.
    static func stage(recordingAt url: URL, limitMegabytes: Int) async -> AttachmentStaging.StagedImport {
        let type = UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie
        let name = AttachmentTypePolicy.filename(suggested: nil, type: type)
        let size = AttachmentSizeLimit.fileSize(at: url)
        if let size, AttachmentSizeLimit.allows(byteCount: size, megabytes: limitMegabytes) {
            return AttachmentStaging.finishStaging(fileAt: url, name: name, type: type, limitMegabytes: limitMegabytes)
        }
        let smaller = await compressedCopy(of: url)
        try? FileManager.default.removeItem(at: url)
        // Known to be over the limit, a copy that failed leaves it too large.
        guard let smaller else { return size == nil ? .failed(name) : .tooLarge(name) }
        let smallerName = AttachmentTypePolicy.filename(suggested: nil, type: .mpeg4Movie)
        // Still over the limit, it's named as too large and removed.
        return AttachmentStaging.finishStaging(fileAt: smaller, name: smallerName, type: .mpeg4Movie, limitMegabytes: limitMegabytes)
    }

    /// A Medium Quality MP4 of the recording, in the staging folder.
    static func compressedCopy(of url: URL) async -> URL? {
        let asset = AVURLAsset(url: url)
        let name = AttachmentTypePolicy.filename(suggested: nil, type: .mpeg4Movie)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality),
              let output = try? AttachmentStaging.destination(for: name) else { return nil }
        session.shouldOptimizeForNetworkUse = true
        if #available(iOS 18, *) {
            do {
                try await session.export(to: output, as: .mp4)
            } catch {
                try? FileManager.default.removeItem(at: output)
                return nil
            }
        } else {
            // Before iOS 18 only the completion handler is there.
            session.outputURL = output
            session.outputFileType = .mp4
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { finished.resume() }
            }
            guard session.status == .completed else {
                try? FileManager.default.removeItem(at: output)
                return nil
            }
        }
        return output
    }
}
