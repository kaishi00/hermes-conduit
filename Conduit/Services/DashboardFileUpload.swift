//
//  DashboardFileUpload.swift
//  Conduit
//
//  A file sent whole as a request's body, for routes that stream it to disk
//  (Studio's film uploads). It goes through URLSession from the file on
//  disk, signed as downloads are, so a long video is never read into memory
//  or copied into the page.
//

import Foundation

extension DashboardTicketBridge {
    /// POSTs the file at `file` as the raw body of `path` (a dashboard API
    /// path with its query) and reads the JSON answer. Same error contract as
    /// `requestJSON`.
    func uploadFile(
        path: String,
        file: URL,
        contentType: String = "application/octet-stream",
        session: URLSession = DashboardBackgroundSession.shared
    ) async throws -> [String: Any] {
        let request = try await fileDownloadRequest(path: path)
        do {
            return try await Self.upload(request, file: file, contentType: contentType, session: session)
        } catch DashboardTicketBridgeError.signInRequired {
            // A token the server revoked before its stored expiry: refresh
            // past it and try once more, as downloads do.
            guard let nativeOAuthSession, !isInvalidated else { throw DashboardTicketBridgeError.signInRequired }
            let retry = try await nativeOAuthSession.authorizedRequest(path: path, replacing: request)
            return try await Self.upload(retry, file: file, contentType: contentType, session: session,
                                         unauthorizedIsTheRoutesAnswer: true)
        }
    }

    /// Sends `file` as `request`'s body. Runs off the main actor.
    nonisolated static func upload(
        _ request: URLRequest,
        file: URL,
        contentType: String,
        session: URLSession = DashboardBackgroundSession.shared,
        unauthorizedIsTheRoutesAnswer: Bool = false
    ) async throws -> [String: Any] {
        var request = request
        request.httpMethod = "POST"
        // Limits the wait between bytes; a large file may take a while in total.
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let result: (Data, URLResponse)
        do {
            result = try await session.upload(for: request, fromFile: file)
        } catch {
            throw mappedTransportError(error)
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else {
            throw DashboardTicketBridgeError.http(status: 0, detail: "No response from the dashboard.")
        }
        if (300...399).contains(http.statusCode),
           let requestURL = request.url,
           DashboardSignInRedirect.redirectIsSignIn(
            location: http.value(forHTTPHeaderField: "Location"),
            from: http.url ?? requestURL,
            forDashboard: requestURL
           ) {
            throw DashboardTicketBridgeError.signInRequired
        }
        if http.statusCode == 401, !unauthorizedIsTheRoutesAnswer {
            throw DashboardTicketBridgeError.signInRequired
        }
        guard (200...299).contains(http.statusCode) else {
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: NativeOAuthAPIClient.errorDetail(data)
                    ?? AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        guard let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DashboardTicketBridgeError.http(status: http.statusCode, detail: "The dashboard's answer wasn't readable.")
        }
        return answer
    }
}
