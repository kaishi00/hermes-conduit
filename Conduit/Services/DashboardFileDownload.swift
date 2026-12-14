//
//  DashboardFileDownload.swift
//  Conduit
//
//  Gateway files too large for a data URL (#569). `/api/fs/read-data-url`
//  stops at 16 MB on both ends, so a generated video or a long recording
//  could never open on the phone. Those files stream from `/api/fs/download`
//  straight to a file on disk instead, signed in the way the dashboard's
//  JSON requests are: the native sign-in token, or the dashboard's cookies.
//

import Foundation

/// A gateway file downloaded into a directory of its own. Whoever receives
/// it owns `directory` and removes it when done.
struct DashboardDownloadedFile: Sendable {
    let directory: URL
    let file: URL
    let mimeType: String?
}

enum DashboardFileDownloadLimits {
    /// The largest gateway file the phone downloads. It streams to disk, so
    /// this bounds storage and waiting, not memory.
    static let maxBytes = 512 * 1024 * 1024
    /// Inline audio plays from memory (`AVAudioPlayer(data:)`), so a clip
    /// past this opens full screen instead.
    static let maxInlineAudioBytes = 32 * 1024 * 1024
}

extension DashboardTicketBridge {
    /// Downloads the dashboard file at `path` (a dashboard API path with its
    /// query) into a new directory under `root`, named after `filename`.
    /// Same error contract as `requestJSON`; a file over `maxBytes` is
    /// `.oversizedResponse`.
    func downloadFile(
        path: String,
        filename: String,
        into root: URL,
        maxBytes: Int = DashboardFileDownloadLimits.maxBytes,
        session: URLSession = DashboardBackgroundSession.shared
    ) async throws -> DashboardDownloadedFile {
        let request = try await fileDownloadRequest(path: path)
        do {
            return try await Self.download(request, filename: filename, into: root, maxBytes: maxBytes, session: session)
        } catch DashboardTicketBridgeError.signInRequired {
            // A token the server revoked before its stored expiry: refresh
            // past it and try once more, as `requestJSON` does.
            guard let nativeOAuthSession, !isInvalidated else { throw DashboardTicketBridgeError.signInRequired }
            let retry = try await nativeOAuthSession.authorizedRequest(path: path, replacing: request)
            // Refused again with a sign-in Hermes just renewed: a 401 is
            // the route's own answer, with its detail, and a redirect to a
            // sign-in page still reads as sign-in required. Neither is a
            // reason to forget the grant (issue 4217).
            return try await Self.download(
                retry, filename: filename, into: root, maxBytes: maxBytes, session: session,
                unauthorizedIsTheRoutesAnswer: true
            )
        }
    }

    /// A signed request for `path` sent without the page (the native token or the dashboard's cookies); uploads use it too.
    func fileDownloadRequest(path: String) async throws -> URLRequest {
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        if let nativeOAuthSession {
            return try await nativeOAuthSession.authorizedRequest(path: path)
        }
        guard let url = Self.pageRequestURL(path: path, baseURL: baseURL) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("Could not encode dashboard request.", table: .connection))
        }
        // The page's own fetch would buffer the whole body inside WebKit and
        // hand it over as one string, so the file comes through URLSession
        // with the page's cookies, as requests sent without the page do.
        let cookies = await cookiesForRequestsWithoutPage()
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        let cookieHeader = NativeAuthCookiePolicy.headerFields(for: cookies, url: url)
        guard !cookieHeader.isEmpty else { throw DashboardTicketBridgeError.notReady }
        var request = URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflareAccess)
        for (name, value) in cookieHeader {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// Streams `request`'s body to `<root>/<uuid>/<filename>`, abandoning it
    /// (and removing the directory) once it passes `maxBytes`. Runs off the
    /// main actor.
    nonisolated static func download(
        _ request: URLRequest,
        filename: String,
        into root: URL,
        maxBytes: Int,
        session: URLSession = DashboardBackgroundSession.shared,
        // True for a request sent again with a sign-in Hermes just renewed:
        // a 401 then fails as the route's own answer, with its detail.
        unauthorizedIsTheRoutesAnswer: Bool = false
    ) async throws -> DashboardDownloadedFile {
        var request = request
        request.httpMethod = "GET"
        // Limits the wait between bytes; a large file may take a while in
        // total.
        request.timeoutInterval = 30
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        let result: (URLSession.AsyncBytes, URLResponse)
        do {
            result = try await session.bytes(for: request)
        } catch {
            throw mappedTransportError(error)
        }
        let (bytes, response) = result
        guard let http = response as? HTTPURLResponse else {
            throw DashboardTicketBridgeError.http(status: 0, detail: "No response from the dashboard.")
        }
        // The background session follows only same-origin redirects to
        // ordinary pages. One that comes back is judged as everywhere else:
        // to another origin or a sign-in page, sign-in is required.
        if (300...399).contains(http.statusCode),
           let requestURL = request.url,
           DashboardSignInRedirect.redirectIsSignIn(
            location: http.value(forHTTPHeaderField: "Location"),
            from: http.url ?? requestURL,
            // Only the origin is compared: the file's URL stands for the
            // dashboard it was requested from.
            forDashboard: requestURL
           ) {
            throw DashboardTicketBridgeError.signInRequired
        }
        // Only 401 is a sign-in, as for every other native request. Hermes
        // answers 403 to a caller who is signed in when it won't serve the
        // file (a sensitive or unreadable path): refreshing can't change
        // that, and the grant stays.
        if http.statusCode == 401, !unauthorizedIsTheRoutesAnswer {
            throw DashboardTicketBridgeError.signInRequired
        }
        guard (200...299).contains(http.statusCode) else {
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: await errorDetail(bytes)
                    ?? AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw DashboardTicketBridgeError.oversizedResponse(limit: maxBytes)
        }

        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = directory.appendingPathComponent(MediaPreviewPresenter.sanitizedFilename(filename))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            // Gather into a fixed chunk and write in bulk, as
            // `MediaPreviewPresenter.boundedDownload` does.
            let chunkSize = 256 * 1024
            var chunk = [UInt8]()
            chunk.reserveCapacity(chunkSize)
            var written = 0
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == chunkSize {
                    written += chunk.count
                    guard written <= maxBytes else {
                        throw DashboardTicketBridgeError.oversizedResponse(limit: maxBytes)
                    }
                    try handle.write(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            written += chunk.count
            guard written <= maxBytes else {
                throw DashboardTicketBridgeError.oversizedResponse(limit: maxBytes)
            }
            try handle.write(contentsOf: chunk)
            guard written > 0 else {
                throw DashboardTicketBridgeError.http(status: http.statusCode, detail: "The dashboard sent an empty file.")
            }
            return DashboardDownloadedFile(directory: directory, file: file, mimeType: http.mimeType)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw mappedTransportError(error)
        }
    }

    /// Hermes' reason from the start of an error body, if it fits in a few
    /// KB of JSON, read as the JSON requests read theirs.
    private nonisolated static func errorDetail(_ bytes: URLSession.AsyncBytes) async -> String? {
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < 4 * 1024 else { return nil }
                data.append(byte)
            }
        } catch {
            return nil
        }
        return NativeOAuthAPIClient.errorDetail(data)
    }

    /// A cancelled caller hears cancellation; a network failure is status 0,
    /// as the page's fetch reports it. Anything else passes through.
    nonisolated static func mappedTransportError(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        guard let urlError = error as? URLError else { return error }
        if urlError.code == .cancelled { return CancellationError() }
        return DashboardTicketBridgeError.http(status: 0, detail: urlError.localizedDescription)
    }
}
