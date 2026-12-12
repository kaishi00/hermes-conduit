//
//  ProviderPicture.swift
//  Conduit
//
//  A picture another app hands over as an image object rather than a file
//  (the screenshot editor's Share, a paste, a drag): read as a UIImage and
//  written as PNG. Shared by the share sheet, the composer's paste and a
//  drop on a chat (issue 1747).
//

import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum ProviderPicture {
    /// Reads a provider's picture as a `UIImage`, with the reason when it
    /// can't.
    static func loadImage(_ provider: NSItemProvider) async -> (image: UIImage?, error: Error?) {
        guard provider.canLoadObject(ofClass: UIImage.self) else { return (nil, nil) }
        return await withCheckedContinuation { continuation in
            // The explicit closure type picks the NSItemProviderReading
            // overload (see ComposerPasteTextView's image paste).
            _ = provider.loadObject(ofClass: UIImage.self) { (object: NSItemProviderReading?, error: Error?) in
                continuation.resume(returning: (object as? UIImage, error))
            }
        }
    }

    /// The largest bitmap a redraw may allocate (~48 MB uncompressed RGBA),
    /// kept well inside the Share Extension's ~120 MB Jetsam ceiling.
    static let maximumRedrawPixels: CGFloat = 12_000_000

    /// The largest header dimensions `decodes(_:)` accepts for compressed
    /// image bytes (e.g. a 48 MP photo), since `decodes` only decodes a
    /// tiny 64 px thumbnail and never allocates a full bitmap.
    static let maximumDecodePixels: CGFloat = 64_000_000

    /// Target pixel dimensions for `width × height`, scaled down uniformly
    /// if needed so `width * height <= maxPixels`.
    static func boundedPixelSize(width: CGFloat, height: CGFloat, maxPixels: CGFloat = maximumRedrawPixels) -> CGSize? {
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              maxPixels.isFinite, maxPixels > 0 else { return nil }
        let pixels = width * height
        guard pixels.isFinite else { return nil }
        if pixels <= maxPixels {
            return CGSize(width: max(1, width.rounded()), height: max(1, height.rounded()))
        }
        let ratio = sqrt(maxPixels / pixels)
        return CGSize(
            width: max(1, floor(width * ratio)),
            height: max(1, floor(height * ratio))
        )
    }

    /// Writes `image` straight to `destination` as PNG via ImageIO without
    /// buffering an intermediate PNG `Data` in memory. Oversized or rotated
    /// images (or `CIImage`-backed images without a bitmap) are drawn once
    /// into a bitmap bounded to `maxPixels` pixels.
    @discardableResult
    static func writePNG(_ image: UIImage, to destination: URL, maxPixels: CGFloat = maximumRedrawPixels) -> Bool {
        autoreleasepool {
            guard let cgImage = renderableCGImage(from: image, maxPixels: maxPixels),
                  let target = CGImageDestinationCreateWithURL(
                      destination as CFURL,
                      UTType.png.identifier as CFString,
                      1,
                      nil
                  ) else { return false }
            CGImageDestinationAddImage(target, cgImage, nil)
            return CGImageDestinationFinalize(target)
        }
    }

    /// Downsamples encoded image `data` with `CGImageSourceCreateThumbnailAtIndex`
    /// and streams the PNG straight to `destination` via `CGImageDestinationCreateWithURL`,
    /// avoiding a full-resolution RGBA decode and PNG `Data` double-buffer.
    @discardableResult
    static func writeDownsampledPNG(from data: Data, to destination: URL, maxPixelSize: Int) -> Bool {
        guard maxPixelSize > 0 else { return false }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  width > 0, height > 0, width * height <= Double(maximumDecodePixels) else { return false }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let target = CGImageDestinationCreateWithURL(
                      destination as CFURL,
                      UTType.png.identifier as CFString,
                      1,
                      nil
                  ) else { return false }
            CGImageDestinationAddImage(target, thumbnail, nil)
            return CGImageDestinationFinalize(target)
        }
    }

    /// The image as PNG data, bounded to `maxPixels` pixels so a huge image
    /// never allocates an unbounded RGBA bitmap and PNG buffer together.
    static func pngData(_ image: UIImage, maxPixels: CGFloat = maximumRedrawPixels) -> Data? {
        autoreleasepool {
            guard let cgImage = renderableCGImage(from: image, maxPixels: maxPixels) else { return nil }
            let output = NSMutableData()
            guard let target = CGImageDestinationCreateWithData(
                output as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else { return nil }
            CGImageDestinationAddImage(target, cgImage, nil)
            guard CGImageDestinationFinalize(target), output.length > 0 else { return nil }
            return output as Data
        }
    }

    private static func renderableCGImage(from image: UIImage, maxPixels: CGFloat) -> CGImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        if let cgImage = image.cgImage {
            let pixels = CGFloat(cgImage.width) * CGFloat(cgImage.height)
            guard pixels.isFinite, pixels > 0, pixels <= maximumDecodePixels else { return nil }
            if pixels <= maxPixels, image.imageOrientation == .up {
                return cgImage
            }
            guard let targetSize = boundedPixelSize(
                width: image.size.width * image.scale,
                height: image.size.height * image.scale,
                maxPixels: maxPixels
            ) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            return rendered.cgImage
        }
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        let pixels = width * height
        guard pixels.isFinite, pixels > 0, pixels <= maximumDecodePixels,
              let targetSize = boundedPixelSize(width: width, height: height, maxPixels: maxPixels) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }

    /// Whether bytes handed over as a picture decode as one. The pixel
    /// count is read from the header first, as for a remote picture
    /// (BoundedRemoteImage): one over `maximumDecodePixels` is refused
    /// unread, and the first frame is proved with a small thumbnail, so a
    /// small file claiming a huge picture never decodes at full size.
    static func decodes(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0, width * height <= Double(maximumDecodePixels) else { return false }
        // A source and a frame count can still hold a frame that won't
        // decode (a corrupt HEIC); only a first image proves it.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil
    }
}
