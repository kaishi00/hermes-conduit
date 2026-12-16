//
//  DashboardStream.swift
//  Conduit
//
//  Videos and sounds from the dashboard play as they arrive (Eric,
//  2026-12-16: "videos should stream everywhere"). A dashboard file is
//  signed the way its download is (the native sign-in token, or the
//  dashboard's cookies, with any proxy headers), which AVPlayer can't send
//  by itself, so the player asks this loader for each stretch it needs and
//  the loader fetches that stretch with an HTTP range request. Seeking asks
//  for a new stretch; nothing is downloaded whole first.
//

import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// What a dashboard route said when asked for its first two bytes.
struct DashboardStreamProbe: Equatable, Sendable {
    /// The whole file's size.
    let length: Int64
    let mimeType: String?

    /// `Content-Range: bytes 0-1/1234` of a 206; nil when the route
    /// answered whole (no ranges) or didn't say the size.
    nonisolated static func length(status: Int, contentRange: String?) -> Int64? {
        guard status == 206, let contentRange else { return nil }
        let parts = contentRange.trimmingCharacters(in: .whitespaces).split(separator: "/")
        guard parts.count == 2, parts[0].lowercased().hasPrefix("bytes"),
              let total = Int64(parts[1].trimmingCharacters(in: .whitespaces)), total > 0 else { return nil }
        return total
    }

    /// The `Range` header asking for `count` bytes from `offset`, stopping at the file's end.
    nonisolated static func range(offset: Int64, count: Int64, length: Int64) -> String? {
        guard offset >= 0, offset < length, count > 0 else { return nil }
        let end = min(length - 1, offset + count - 1)
        return "bytes=\(offset)-\(end)"
    }

    /// The type AVFoundation is told the file is: from the route's own
    /// type when it names a media one, else the file's extension, else an
    /// MPEG-4 movie (what Studio's previews and most generated videos are).
    nonisolated static func contentType(mimeType: String?, filename: String) -> String {
        if let mimeType, let type = UTType(mimeType: mimeType),
           type.conforms(to: .audiovisualContent) {
            return type.identifier
        }
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .audiovisualContent) {
            return type.identifier
        }
        return UTType.mpeg4Movie.identifier
    }
}

/// Answers AVPlayer's asks for a dashboard file with range requests.
final class DashboardStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// The address AVPlayer is given: a scheme of Conduit's own, so every
    /// ask comes here instead of going out unsigned.
    static let scheme = "conduit-stream"
    /// The most one answer holds before it's handed to the player.
    private static let chunkBytes = 64 * 1024

    /// Signs a request for the file; given the request the server just
    /// refused (a 401), it signs past that sign-in instead.
    typealias Sign = @Sendable (_ rejected: URLRequest?) async throws -> URLRequest

    /// Whether AVPlayer opens a file of this name as it is: a WebM, MKV,
    /// Ogg or FLAC doesn't, so those keep their download (and Quick Look).
    nonisolated static func playsOnPhone(_ name: String) -> Bool {
        let path = name.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        return ["mp4", "mov", "m4v", "3gp", "m4a", "mp3", "aac", "wav", "caf", "aiff", "aif"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    let queue = DispatchQueue(label: "app.conduit.dashboard-stream")
    private let sign: Sign
    private let session: URLSession
    private let probe: DashboardStreamProbe
    private let contentType: String
    private let lock = NSLock()
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(sign: @escaping Sign, session: URLSession, probe: DashboardStreamProbe, filename: String) {
        self.sign = sign
        self.session = session
        self.probe = probe
        contentType = DashboardStreamProbe.contentType(mimeType: probe.mimeType, filename: filename)
    }

    deinit {
        for task in running.values { task.cancel() }
    }

    /// The route's answer to its first two bytes: nil when it sends the
    /// file whole, so the caller downloads it as before.
    static func probe(_ sign: Sign, session: URLSession) async throws -> DashboardStreamProbe? {
        let (bytes, http) = try await ranged("bytes=0-1", sign: sign, session: session)
        // never read the rest: a route that ignored the range would send the whole file
        defer { bytes.task.cancel() }
        if http.statusCode == 401 { throw DashboardTicketBridgeError.signInRequired }
        if http.statusCode == 200 { return nil }
        guard let length = DashboardStreamProbe.length(status: http.statusCode,
                                                       contentRange: http.value(forHTTPHeaderField: "Content-Range")) else {
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        return DashboardStreamProbe(length: length, mimeType: http.mimeType)
    }

    /// One ranged ask, signed. A 401 (a token the server revoked before
    /// its stored expiry) is signed past and sent once more, as
    /// `downloadFile` does; the answer to that is the caller's to read.
    static func ranged(_ range: String, sign: Sign, session: URLSession) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        func send(_ rejected: URLRequest?) async throws -> (URLSession.AsyncBytes, HTTPURLResponse, URLRequest) {
            var request = try await sign(rejected)
            request.httpMethod = "GET"
            request.timeoutInterval = 30
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue(range, forHTTPHeaderField: "Range")
            let (bytes, response): (URLSession.AsyncBytes, URLResponse)
            do {
                (bytes, response) = try await session.bytes(for: request)
            } catch {
                throw DashboardTicketBridge.mappedTransportError(error)
            }
            guard let http = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw DashboardTicketBridgeError.http(status: 0, detail: "No response from the dashboard.")
            }
            return (bytes, http, request)
        }
        let (bytes, http, request) = try await send(nil)
        guard http.statusCode == 401 else { return (bytes, http) }
        bytes.task.cancel()
        let (again, answer, _) = try await send(request)
        return (again, answer)
    }

    /// An asset AVPlayer plays through this loader; it holds the loader.
    func asset(filename: String) -> AVURLAsset {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = "media"
        let name = MediaPreviewPresenter.sanitizedFilename(filename)
        parts.path = "/\(UUID().uuidString)/\(name.isEmpty ? "media" : name)"
        let asset = AVURLAsset(url: parts.url ?? URL(string: "\(Self.scheme)://media/\(UUID().uuidString)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        // the resource loader holds its delegate weakly: the asset keeps it
        objc_setAssociatedObject(asset, &Self.heldKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return asset
    }

    private nonisolated(unsafe) static var heldKey: UInt8 = 0

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = probe.length
            info.isByteRangeAccessSupported = true
        }
        guard let ask = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let offset = ask.currentOffset > 0 ? ask.currentOffset : ask.requestedOffset
        let count = ask.requestsAllDataToEndOfResource ? probe.length - offset : Int64(ask.requestedLength) - (offset - ask.requestedOffset)
        guard let range = DashboardStreamProbe.range(offset: offset, count: count, length: probe.length) else {
            loadingRequest.finishLoading()
            return true
        }
        let key = ObjectIdentifier(loadingRequest)
        let held = Held(loadingRequest)
        // registered before its body can finish and forget it
        lock.lock()
        defer { lock.unlock() }
        running[key] = Task { [sign, session, weak self] in
            do {
                let (bytes, http) = try await Self.ranged(range, sign: sign, session: session)
                defer { bytes.task.cancel() }
                if http.statusCode == 401 { throw DashboardTicketBridgeError.signInRequired }
                guard http.statusCode == 206 else {
                    throw DashboardTicketBridgeError.http(status: http.statusCode,
                                                          detail: "The dashboard stopped sending this file in parts.")
                }
                var chunk = Data()
                chunk.reserveCapacity(Self.chunkBytes)
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count == Self.chunkBytes {
                        try Task.checkCancellation()
                        held.request.dataRequest?.respond(with: chunk)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                try Task.checkCancellation()
                if !chunk.isEmpty { held.request.dataRequest?.respond(with: chunk) }
                held.request.finishLoading()
            } catch {
                // a stretch the player gave up on (a seek, the sheet closed) is no failure
                if !Task.isCancelled, !held.request.isCancelled, !held.request.isFinished {
                    held.request.finishLoading(with: error)
                }
            }
            self?.forget(key)
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let task = lock.withLock { running.removeValue(forKey: ObjectIdentifier(loadingRequest)) }
        task?.cancel()
    }

    private func forget(_ key: ObjectIdentifier) {
        _ = lock.withLock { running.removeValue(forKey: key) }
    }

    /// A loading request carried into the task that answers it; AVFoundation
    /// lets it be answered from any thread.
    private struct Held: @unchecked Sendable {
        let request: AVAssetResourceLoadingRequest
        init(_ request: AVAssetResourceLoadingRequest) { self.request = request }
    }
}

extension DashboardTicketBridge {
    /// The dashboard file at `path` as an asset that plays while it
    /// arrives, signed as its download is. Nil when the route sends the
    /// file only whole (it answers no ranges), so the caller downloads it
    /// as before; throws as `downloadFile` does.
    func streamedAsset(
        path: String,
        filename: String,
        session: URLSession = DashboardBackgroundSession.shared
    ) async throws -> AVURLAsset? {
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        // each stretch is signed afresh, so a sign-in renewed while it plays is used
        let sign: DashboardStreamLoader.Sign = { [weak self] rejected in
            guard let self else { throw DashboardTicketBridgeError.notReady }
            return try await self.streamRequest(path: path, replacing: rejected)
        }
        guard let probe = try await DashboardStreamLoader.probe(sign, session: session) else { return nil }
        return DashboardStreamLoader(sign: sign, session: session, probe: probe, filename: filename).asset(filename: filename)
    }

    /// A stretch's signed request; after a 401 with a token not yet
    /// expired, signed past that token as `downloadFile`'s retry is.
    private func streamRequest(path: String, replacing rejected: URLRequest?) async throws -> URLRequest {
        if let rejected {
            guard let nativeOAuthSession, !isInvalidated else { throw DashboardTicketBridgeError.signInRequired }
            return try await nativeOAuthSession.authorizedRequest(path: path, replacing: rejected)
        }
        return try await fileDownloadRequest(path: path)
    }
}
