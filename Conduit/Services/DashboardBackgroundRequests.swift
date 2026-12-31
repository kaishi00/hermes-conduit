//
//  DashboardBackgroundRequests.swift
//  Conduit
//
//  Dashboard requests while the phone app is in the background (#378).
//
//  The ticket bridge normally runs every dashboard request inside its hidden
//  WebKit page, so the HttpOnly session cookie never leaves WebKit. WebKit
//  suspends that page once Conduit's phone screen leaves the foreground, and
//  never runs it when CarPlay launched the app without one. Ticket mints and
//  live-call starts then hung, and CarPlay kept trying to connect until the
//  phone app was opened. Without the page, the same request goes out through
//  URLSession carrying the page's cookies, the way the page's fetch would.
//

import Foundation
import OSLog
import WebKit

private let backgroundRequestLogger = Logger(subsystem: "com.milim.relay", category: "DashboardBridge")

extension DashboardTicketBridge {
    /// A request whose JSON body is already encoded (a file upload's),
    /// always through URLSession: the page's path would copy the whole body
    /// into a script literal on the main actor and again inside WebKit.
    func requestEncodedJSON(
        path: String,
        method: String = "POST",
        encodedBody: Data,
        timeoutMilliseconds: Int = 12_000
    ) async throws -> [String: Any] {
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        noteWriteStarted()
        defer { noteWriteEnded() }
        return try await DashboardTicketBridgeError.explainingPluginRefusal(path: path) { () async throws -> [String: Any] in
            if let nativeOAuthSession {
                return try await nativeOAuthSession.requestJSON(
                    path: path,
                    method: method,
                    encodedBody: encodedBody,
                    timeoutMilliseconds: timeoutMilliseconds
                )
            }
            return try await requestJSONWithoutPage(
                path: path,
                method: method,
                encodedBody: encodedBody,
                timeoutMilliseconds: timeoutMilliseconds
            )
        }
    }

    /// A read that never goes through the page, so it neither waits for the
    /// page nor loads it: with the native sign-in's token, else with the
    /// page's cookies (`.notReady` while no store holds one). For reads sent
    /// as a connection starts (StartupReads).
    func readWithoutPage(path: String) async throws -> [String: Any] {
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        return try await DashboardTicketBridgeError.explainingPluginRefusal(path: path) { () async throws -> [String: Any] in
            if let nativeOAuthSession {
                return try await nativeOAuthSession.requestJSON(
                    path: path,
                    method: "GET",
                    body: nil,
                    timeoutMilliseconds: 12_000,
                    maxResponseBytes: DataURLLimits.maxJSONResponseBytes
                )
            }
            return try await requestJSONWithoutPage(path: path)
        }
    }

    /// The request the page's `fetch` would send, without the page: same
    /// path (resolved against the page's origin), method, JSON body and
    /// proxy headers, with the dashboard's cookies attached. Same error
    /// contract as `requestJSON`, except that having no cookies at all is
    /// `.notReady`: nothing proves the sign-in expired.
    func requestJSONWithoutPage(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        encodedBody: Data? = nil,
        timeoutMilliseconds: Int = 12_000,
        maxResponseBytes: Int = DataURLLimits.maxJSONResponseBytes,
        beforeSend: (@MainActor @Sendable () throws -> Void)? = nil,
        raisesUnansweredRead: Bool = false,
        // Lets the caller read an accepted 2xx answer whose body decides ok.
        acceptAfterSwitch: Bool = false
    ) async throws -> [String: Any] {
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        guard let url = Self.pageRequestURL(path: path, baseURL: baseURL) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("Could not encode dashboard request.", table: .connection))
        }
        let cookies = await cookiesForRequestsWithoutPage()
        guard !isInvalidated else { throw DashboardTicketBridgeError.notReady }
        let cookieHeader = NativeAuthCookiePolicy.headerFields(for: cookies, url: url)
        guard !cookieHeader.isEmpty else { throw DashboardTicketBridgeError.notReady }

        var request = URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflareAccess)
        request.httpMethod = method
        request.timeoutInterval = TimeInterval(max(1_000, timeoutMilliseconds)) / 1_000
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in cookieHeader {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // No Origin: this isn't a page, and Hermes admits a cookie write
        // without one as a native client's. With one and no Fetch Metadata,
        // the gateway's Webapp compares it to webapp.public_url (or its own
        // URL, http behind a TLS proxy), so a phone on any other address
        // was refused ("must come from the Webapp's own origin").
        if let encodedBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = encodedBody
        } else if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let result: (data: Data, response: URLResponse, oversized: Bool)
        do {
            if let loadWithoutPageForTesting {
                try beforeSend?()
                let (data, response) = try await loadWithoutPageForTesting(request)
                result = (data, response, false)
            } else {
                result = try await Self.load(
                    request,
                    deadline: .milliseconds(max(1_000, timeoutMilliseconds)),
                    maxResponseBytes: maxResponseBytes,
                    beforeSend: beforeSend
                )
            }
        } catch let error as URLError {
            // A cancelled caller hears cancellation, as from the page path.
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            // What the page's fetch reports for a network failure or its
            // abort: status 0.
            let failure = DashboardTicketBridgeError.http(status: 0, detail: error.localizedDescription)
            // A read learns what failed by its code, which every locale and
            // host keeps; the caller still hears the same words (#4845).
            if raisesUnansweredRead {
                throw DashboardUnansweredRead(failure: failure, code: error.code)
            }
            throw failure
        }
        // invalidate() doesn't cancel this request: an answer that lands
        // after a dashboard switch is the old dashboard's, as on the page.
        if isInvalidated {
            let status = (result.response as? HTTPURLResponse)?.statusCode
            let accepted = status.map { (200...299).contains($0) } ?? false
            if accepted, !acceptAfterSwitch { throw DashboardTicketBridgeError.answeredAfterSwitch }
            if !accepted {
                if acceptAfterSwitch, status == 404 {
                    throw DashboardTicketBridgeError.http(
                        status: 404,
                        detail: AppLocalization.string("Dashboard request failed (\(String(404))).", table: .connection))
                }
                throw DashboardTicketBridgeError.notReady
            }
        }
        let (data, response, oversized) = result
        guard let http = response as? HTTPURLResponse else {
            throw DashboardTicketBridgeError.http(status: 0, detail: "No response from the dashboard.")
        }
        let issued = NativeAuthCookiePolicy.acceptedCookies(from: http)
        if !issued.isEmpty, !isInvalidated {
            backgroundIssuedCookies = NativeAuthCookiePolicy.merged(backgroundIssuedCookies + issued)
            // The page picks the new cookies up when it runs again.
            let store = webView.configuration.websiteDataStore.httpCookieStore
            for cookie in issued {
                store.setCookie(cookie, completionHandler: nil)
            }
        }
        if (300...399).contains(http.statusCode) {
            // Same-origin redirects are followed, as the page's fetch does.
            // One that comes back is to sign-in or another origin. Either
            // means the session is gone, as the page landing on sign-in
            // does: an auth proxy sends a request without its session to
            // its own sign-in host or the identity provider.
            if let dashboardURL = URL(string: baseURL),
               DashboardSignInRedirect.redirectIsSignIn(
                location: http.value(forHTTPHeaderField: "Location"),
                from: http.url ?? url,
                forDashboard: dashboardURL
               ) {
                throw DashboardTicketBridgeError.signInRequired
            }
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            // Hermes' own 403 (a session write it refuses, a file it won't
            // serve) is a verdict on the request, not an expired sign-in (as
            // in the page's response handler).
            if http.statusCode == 403, !oversized,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = Self.errorDetail(object),
               !DashboardTicketBridgeError.meansSignIn(
                   status: 403,
                   hermesDetail: object["detail"] as? String ?? DashboardTicketBridgeError.structuredDetail(object["detail"]))
                || SessionMutationIdentity.isRefusalDetail(detail) {
                throw DashboardTicketBridgeError.http(status: 403, detail: detail)
            }
            throw DashboardTicketBridgeError.signInRequired
        }
        guard !oversized else {
            throw DashboardTicketBridgeError.oversizedResponse(limit: maxResponseBytes)
        }
        let value: Any?
        if data.count > Self.inlineAnswerLimit {
            // A big answer (a file's text, a long chat list) is parsed off
            // the main thread, as the page's answers are (issues 2355,
            // 2357); a switch meanwhile drops it, as above.
            value = await Self.parsedOffMain(data)
            if isInvalidated {
                if (200...299).contains(http.statusCode) {
                    if !acceptAfterSwitch { throw DashboardTicketBridgeError.answeredAfterSwitch }
                } else if acceptAfterSwitch, http.statusCode == 404 {
                    throw DashboardTicketBridgeError.http(
                        status: 404,
                        detail: AppLocalization.string("Dashboard request failed (\(String(404))).", table: .connection))
                } else {
                    throw DashboardTicketBridgeError.notReady
                }
            }
        } else {
            value = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        guard (200...299).contains(http.statusCode) else {
            let object = value as? [String: Any]
            let detail = Self.errorDetail(object)
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: detail ?? AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        // Shaped as the page's response: objects as they are, arrays under
        // `_array`, anything else under `value`.
        if let object = value as? [String: Any] { return object }
        if let array = value as? [Any] { return ["_array": array] }
        if data.isEmpty { return [:] }
        return ["value": value ?? String(decoding: data, as: UTF8.self)]
    }

    /// An answer as JSON, or nil, parsed off the main thread.
    private static func parsedOffMain(_ data: Data) async -> Any? {
        await Task.detached(priority: .userInitiated) {
            ParsedAnswer(value: try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
        }.value.value
    }

    /// Unchecked because JSON objects aren't Sendable; made off the main
    /// thread and read only on it.
    private struct ParsedAnswer: @unchecked Sendable { let value: Any? }

    /// The error text a failed response carries, as the page reads it.
    private static func errorDetail(_ object: [String: Any]?) -> String? {
        let raw = object?["error"] ?? object?["message"] ?? object?["detail"]
        return raw as? String ?? DashboardTicketBridgeError.structuredDetail(raw)
    }

    /// The response, or `URLError(.timedOut)` once `deadline` passes in
    /// total, as the page's AbortController does. A request's own timeout
    /// only limits the wait between bytes. The body is read as it arrives
    /// and no further than `maxResponseBytes` (`oversized` past it), so an
    /// oversized one is never held whole: this runs in the background and
    /// from CarPlay, where the memory limit is tightest.
    static func load(
        _ request: URLRequest,
        deadline: Duration,
        maxResponseBytes: Int,
        session: URLSession = DashboardBackgroundSession.shared,
        beforeSend: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> (data: Data, response: URLResponse, oversized: Bool) {
        try await withThrowingTaskGroup(of: (data: Data, response: URLResponse, oversized: Bool).self) { group in
            group.addTask {
                try await beforeSend?()
                let (bytes, response) = try await session.bytes(for: request)
                if let length = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
                   length > maxResponseBytes {
                    bytes.task.cancel()
                    return (Data(), response, true)
                }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < maxResponseBytes else {
                        // The rest isn't wanted: stop the download.
                        bytes.task.cancel()
                        return (data, response, true)
                    }
                    data.append(byte)
                }
                return (data, response, false)
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw URLError(.unknown) }
            return first
        }
    }

    /// Where the page's `fetch(path)` goes: `path` resolved against the
    /// page the bridge loads.
    nonisolated static func pageRequestURL(path: String, baseURL: String) -> URL? {
        guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              let page = URL(string: "\(normalized)/api/status"),
              let url = URL(string: path, relativeTo: page)?.absoluteURL,
              ConnectionURLPolicy.originMatches(url, expected: page) else { return nil }
        return url
    }

    /// The dashboard's cookies from every store that holds them: the
    /// Keychain mirror, WebKit's own store (when it answers in time), the
    /// native sign-in jar (a silent re-sign-in lands there), and cookies
    /// issued to requests sent without the page.
    func cookiesForRequestsWithoutPage() async -> [HTTPCookie] {
        let dashboardID = dashboardID
        // The Keychain read and its decode, and the native jar, off the main
        // thread: on it they cost a pop back to Bots ~45 ms of its work
        // reads (a device trace, 2026-11-24).
        var cookies = await Task.detached(priority: .userInitiated) {
            DashboardCookiePersistence.mirroredCookies(dashboardID: dashboardID)
        }.value
        // WebKit's store may hold a newer cookie than the mirror, but on
        // screen, when the mirror already holds one, a slow store mustn't hold
        // the request up long: it answers in milliseconds there, and a 401 goes
        // on to the page. Off screen nothing can retry through the page, so it
        // gets the full wait.
        let webKitWait: Duration = cookies.isEmpty || !webViewCanRun() ? .seconds(2) : .milliseconds(500)
        let askedAt = Date()
        let webKit = await webKitCookies(timeout: webKitWait)
        let waited = Int(Date().timeIntervalSince(askedAt) * 1_000)
        if waited >= 100 {
            // A request without the page waits on WebKit's cookie store first;
            // a slow one holds every such request, so the console says so.
            backgroundRequestLogger.notice("WebKit cookies for a request without the page took \(waited) ms\(webKit == nil ? ", timed out" : "", privacy: .public)")
        }
        if let webKit {
            cookies += webKit
        }
        // The native jar after WebKit's answer, never before: a silent
        // re-sign-in landing while WebKit's store was asked is in this
        // request (issue 3262). The mirror, read first, copies WebKit's own
        // store, so a cookie the page changed meanwhile comes with WebKit's
        // answer.
        cookies += await Task.detached(priority: .userInitiated) {
            DashboardCookiePersistence.nativeCookieStorage(for: dashboardID).cookies ?? []
        }.value
        cookies += backgroundIssuedCookies
        return Self.freshestCookies(cookies)
    }

    /// One copy of each cookie (name, domain, path): the one that expires
    /// last, since a newer sign-in or a renewed session runs longer. A
    /// session cookie (no expiry, the usual live dashboard session) counts
    /// as never expiring, so a dated copy never displaces it. Ties go to
    /// the later source.
    nonisolated static func freshestCookies(_ cookies: [HTTPCookie]) -> [HTTPCookie] {
        var order: [String] = []
        var chosen: [String: HTTPCookie] = [:]
        for cookie in cookies {
            let key = [
                cookie.name,
                cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                cookie.path.isEmpty ? "/" : cookie.path,
            ].joined(separator: "\u{0}")
            guard let current = chosen[key] else {
                order.append(key)
                chosen[key] = cookie
                continue
            }
            let held = current.expiresDate ?? .distantFuture
            let offered = cookie.expiresDate ?? .distantFuture
            if offered < held { continue }
            chosen[key] = cookie
        }
        return order.compactMap { chosen[$0] }
    }

    /// WebKit's cookie store, or nil when it doesn't answer within
    /// `timeout` (its process may be suspended too).
    private func webKitCookies(timeout: Duration) async -> [HTTPCookie]? {
        if let webKitCookiesForTesting { return await webKitCookiesForTesting(timeout) }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let once = DashboardCookieAnswer()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            store.getAllCookies { cookies in
                // A hop rather than assuming the main queue: a wrong-queue
                // callback must not trap in a car.
                Task { @MainActor in once.resume(cookies) }
            }
            once.timeout = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                once.resume(nil)
            }
        }
    }
}

/// Resumes a cookie read exactly once: with the cookies, or nil on timeout.
@MainActor
private final class DashboardCookieAnswer {
    var continuation: CheckedContinuation<[HTTPCookie]?, Never>?
    var timeout: Task<Void, Never>?

    func resume(_ cookies: [HTTPCookie]?) {
        continuation?.resume(returning: cookies)
        continuation = nil
        timeout?.cancel()
        timeout = nil
    }
}

/// The URLSession for requests sent without the page. Cookies are set by
/// hand from the dashboard's own stores, so the session keeps none.
/// Same-origin redirects are followed with the same headers, as the page's
/// fetch follows them; a redirect to sign-in or another origin comes back
/// as the response.
enum DashboardBackgroundSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
        /// A proxy in front of the dashboard that asks for a client certificate gets the one chosen for it (ClientCertificates.swift).
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            ClientCertificateChallenge.handle(challenge, completionHandler: completionHandler)
        }

        /// The async calls (`bytes(for:)`, `upload(for:)`) ask for the client
        /// certificate here, per task, and never at the session level above:
        /// without this their handshake fails before any request is sent.
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(DashboardBackgroundSession.redirect(
                from: task.originalRequest,
                to: request
            ))
        }
    }

    /// The redirect to follow, carrying the original request's headers
    /// (its cookies and proxy headers), or nil to return the redirect as
    /// the response: one to sign-in or to another origin.
    static func redirect(from original: URLRequest?, to proposed: URLRequest) -> URLRequest? {
        guard let original, let source = original.url, let destination = proposed.url,
              ConnectionURLPolicy.isAllowedTransport(destination),
              ConnectionURLPolicy.originMatches(destination, expected: source),
              !DashboardSignInRedirect.isSignInPath(destination.path) else { return nil }
        var followed = proposed
        for (name, value) in original.allHTTPHeaderFields ?? [:]
            where followed.value(forHTTPHeaderField: name) == nil {
            followed.setValue(value, forHTTPHeaderField: name)
        }
        return followed
    }
}

/// A read URLSession failed on the page-free path, raised only to
/// `sendJSON` (`raisesUnansweredRead`), which asks again when `code` says it
/// may, and hands on `failure`, the words every caller already hears, once
/// it gives up.
struct DashboardUnansweredRead: Error {
    let failure: DashboardTicketBridgeError
    let code: URLError.Code

    /// The code as the Connection timeline names it: no host, no text.
    var cause: String { ConnectionTimeline.summary(of: URLError(code)) }
}
