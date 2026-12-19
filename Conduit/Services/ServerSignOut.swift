//
//  ServerSignOut.swift
//  Conduit
//
//  Sign Out and Remove Dashboard end the sign-in on the Hermes server too
//  (#889). Deleting the tokens from the Keychain alone left the refresh token
//  valid at the identity provider until it expired (30 days with common
//  settings), so a lost or sold phone kept a working sign-in.
//
//  Hermes' POST /auth/logout already revokes a refresh token with every
//  provider. It reads the token from the session cookie and is public, so the
//  app sends the native grant's refresh token (or the cookie session's own)
//  as that cookie. The access token is deleted with the rest of the dashboard's
//  sign-in at once; the refresh token is kept only in a separate "revoke
//  pending" record nothing signs in with, retried on launch and on returning to
//  the app until Hermes answers or the token is past its lifetime.
//

import Foundation
import OSLog

/// A refresh token waiting for Hermes to revoke it.
struct PendingServerSignOut: Codable, Equatable {
    let id: UUID
    let dashboardID: UUID
    let baseURL: String
    let refreshToken: String
    let signedOutAt: Date
    /// Answers that were an auth edge turning the request away, not Hermes.
    var refusals = 0
    /// Exact original refresh cookie name when read from a cookie jar
    /// (for example `__Host-hermes_session_rt_<gw>` on a gateway Webapp).
    /// Nil for a bare native token or a record saved by an older Conduit.
    var cookieName: String? = nil
    /// Paired access token, when available, so `/auth/logout` can also revoke
    /// long-TTL access sessions on upstream Hermes 1.0.x.
    var accessToken: String? = nil
    /// Exact original access cookie name when read from a cookie jar.
    var accessCookieName: String? = nil
    /// Whether this record came from a native OAuth grant handle that should
    /// try `POST /auth/native/revoke` before falling back to `/auth/logout`.
    var isNativeGrant: Bool = false
    /// True once `POST /auth/native/revoke` answered `404`/`405` so later
    /// retries go straight to `/auth/logout` with the already-prepared request
    /// instead of rebuilding native revoke without deleted proxy credentials.
    var skippedNativeRevoke: Bool = false

    init(
        id: UUID,
        dashboardID: UUID,
        baseURL: String,
        refreshToken: String,
        signedOutAt: Date,
        refusals: Int = 0,
        cookieName: String? = nil,
        accessToken: String? = nil,
        accessCookieName: String? = nil,
        isNativeGrant: Bool = false,
        skippedNativeRevoke: Bool = false
    ) {
        self.id = id
        self.dashboardID = dashboardID
        self.baseURL = baseURL
        self.refreshToken = refreshToken
        self.signedOutAt = signedOutAt
        self.refusals = refusals
        self.cookieName = cookieName
        self.accessToken = accessToken
        self.accessCookieName = accessCookieName
        self.isNativeGrant = isNativeGrant
        self.skippedNativeRevoke = skippedNativeRevoke
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        dashboardID = try container.decode(UUID.self, forKey: .dashboardID)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        refreshToken = try container.decode(String.self, forKey: .refreshToken)
        signedOutAt = try container.decode(Date.self, forKey: .signedOutAt)
        refusals = try container.decodeIfPresent(Int.self, forKey: .refusals) ?? 0
        cookieName = try container.decodeIfPresent(String.self, forKey: .cookieName)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
        accessCookieName = try container.decodeIfPresent(String.self, forKey: .accessCookieName)
        isNativeGrant = try container.decodeIfPresent(Bool.self, forKey: .isNativeGrant) ?? false
        skippedNativeRevoke = try container.decodeIfPresent(Bool.self, forKey: .skippedNativeRevoke) ?? false
    }

    var usesNativeRevoke: Bool {
        !skippedNativeRevoke && (isNativeGrant || ServerSignOut.isNativeGrantHandle(refreshToken))
    }
}

enum ServerSignOut {
    /// Hermes' session refresh cookie; /auth/logout reads the bare name, its
    /// `__Host-` / `__Secure-` variants, and gateway-scoped `_<gateway>` names.
    static let refreshCookieName = "hermes_session_rt"
    /// Hermes' session access cookie, sent alongside the refresh cookie when
    /// available so upstream 1.0.x revokes long-TTL access sessions too.
    static let accessCookieName = "hermes_session_at"
    static let logoutPath = "/auth/logout"
    /// Farm 0.21.x grant-mode native revocation route (`hfr1...` handles).
    static let nativeRevokePath = "/auth/native/revoke"
    /// Prefix of Hermes Farm native grant-mode refresh handles.
    static let nativeGrantHandlePrefix = "hfr1"
    /// A refresh token outlives no common provider setting past this, so a
    /// record still pending then has nothing left to revoke.
    static let pendingLifetime: TimeInterval = 30 * 24 * 60 * 60
    /// Records kept at most; the oldest go first.
    static let maximumPending = 32
    /// An edge that turned the request away this often won't pass it (Remove
    /// Dashboard deleted the Cloudflare token a retry would need).
    static let maximumRefusals = 5

    /// One sign-in's server-side revocation payload extracted before sign-out.
    struct Credential: Equatable {
        let refreshToken: String
        let cookieName: String?
        let accessToken: String?
        let accessCookieName: String?
        let isNativeGrant: Bool

        init(
            refreshToken: String,
            cookieName: String? = nil,
            accessToken: String? = nil,
            accessCookieName: String? = nil,
            isNativeGrant: Bool = false
        ) {
            self.refreshToken = refreshToken
            self.cookieName = cookieName
            self.accessToken = accessToken
            self.accessCookieName = accessCookieName
            self.isNativeGrant = isNativeGrant
        }
    }

    enum Outcome: Equatable {
        /// Hermes answered: the token is revoked, or the server has no logout
        /// route and nothing more can be done.
        case ended
        /// Not reached (offline, an auth edge, a server error): try again.
        case retryLater
    }

    enum NativeRevokeOutcome: Equatable {
        /// Revoked (`200`/`204`).
        case ended
        /// Route not mounted (`404`/`405`): fall back to `/auth/logout`.
        case fallbackToLogout
        /// Transient error or edge/auth refusal (including `401`): try again later.
        case retryLater
    }

    static func isNativeGrantHandle(_ token: String) -> Bool {
        token.hasPrefix(nativeGrantHandlePrefix)
    }

    /// The refresh tokens a dashboard's sign-in holds: the native grant's and
    /// the cookie session's own, without repeats.
    static func refreshTokens(
        native: NativeOAuthTokenSet?,
        cookies: [HTTPCookie],
        baseURL: String
    ) -> [String] {
        credentials(native: native, cookies: cookies, baseURL: baseURL).map(\.refreshToken)
    }

    /// The revocation credentials a dashboard's sign-in holds, preserving
    /// exact cookie names (including `__Host-`/`__Secure-` and Webapp
    /// `_<gateway>` suffixes), paired access tokens, and grant-mode handles.
    static func credentials(
        native: NativeOAuthTokenSet?,
        cookies: [HTTPCookie],
        baseURL: String
    ) -> [Credential] {
        var result: [Credential] = []
        var seen = Set<String>()
        if let native, !native.isSessionToken, isSendable(native.refreshToken),
           seen.insert(native.refreshToken).inserted {
            let access = isSendable(native.accessToken) ? native.accessToken : nil
            result.append(Credential(
                refreshToken: native.refreshToken,
                cookieName: nil,
                accessToken: access,
                accessCookieName: nil,
                isNativeGrant: isNativeGrantHandle(native.refreshToken)
            ))
        }
        let parsedBase = URL(string: baseURL)
        let host = parsedBase?.host?.lowercased()
        let isHTTPS = parsedBase?.scheme?.lowercased() == "https"
        let hostCookies = cookies
            .filter { cookieMatchesTarget($0, host: host, isHTTPS: isHTTPS) }
            .sorted { cookiePrefixRank($0.name) < cookiePrefixRank($1.name) }

        // Index access cookies by their gateway suffix ("" or "_<gateway>")
        // so each refresh cookie carries its matching access cookie.
        var accessBySuffix: [String: HTTPCookie] = [:]
        for cookie in hostCookies {
            guard let suffix = cookieSuffix(of: cookie.name, bareBase: accessCookieName),
                  isSendable(cookie.name),
                  isSendable(cookie.value) else { continue }
            if accessBySuffix[suffix] == nil {
                accessBySuffix[suffix] = cookie
            }
        }

        for cookie in hostCookies {
            guard let suffix = cookieSuffix(of: cookie.name, bareBase: refreshCookieName),
                  isSendable(cookie.name),
                  isSendable(cookie.value),
                  seen.insert(cookie.value).inserted else { continue }
            let accessCookie = accessBySuffix[suffix]
            result.append(Credential(
                refreshToken: cookie.value,
                cookieName: cookie.name,
                accessToken: accessCookie?.value,
                accessCookieName: accessCookie?.name,
                isNativeGrant: false
            ))
        }
        return result
    }

    private static func cookiePrefixRank(_ name: String) -> Int {
        if name.hasPrefix("__Host-") { return 0 }
        if name.hasPrefix("__Secure-") { return 1 }
        return 2
    }

    private static func cookiePrefix(of name: String) -> String {
        if name.hasPrefix("__Host-") { return "__Host-" }
        if name.hasPrefix("__Secure-") { return "__Secure-" }
        return ""
    }

    /// Returns the gateway suffix (`""` or `"_<gateway>"`) if `name` is
    /// `bareBase` or `bareBase_<gateway>` with optional `__Host-`/`__Secure-`
    /// prefix; nil otherwise.
    private static func cookieSuffix(of name: String, bareBase: String) -> String? {
        let prefix = cookiePrefix(of: name)
        let unprefixed = String(name.dropFirst(prefix.count))
        if unprefixed == bareBase { return "" }
        guard unprefixed.hasPrefix("\(bareBase)_"),
              unprefixed.count > bareBase.count + 1 else { return nil }
        return String(unprefixed.dropFirst(bareBase.count))
    }

    private static func cookieMatchesTarget(_ cookie: HTTPCookie, host: String?, isHTTPS: Bool) -> Bool {
        guard let host else { return false }
        let prefix = cookiePrefix(of: cookie.name)
        if (cookie.isSecure || !prefix.isEmpty) && !isHTTPS {
            return false
        }
        let rawDomain = cookie.domain.lowercased()
        if prefix == "__Host-" {
            // RFC 6265bis: __Host- cookies are host-only (never Domain-scoped).
            return !rawDomain.hasPrefix(".") && host == rawDomain
        }
        let domain = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == domain || host.hasSuffix(".\(domain)")
    }

    /// Strips `__Host-` / `__Secure-` over plain HTTP so prefixed cookies are
    /// never emitted on an insecure transport.
    private static func effectiveCookieName(_ name: String, isHTTPS: Bool) -> String {
        guard !isHTTPS else { return name }
        let prefix = cookiePrefix(of: name)
        return prefix.isEmpty ? name : String(name.dropFirst(prefix.count))
    }

    /// Whether the token can travel as a cookie value unchanged.
    static func isSendable(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy { scalar in
            scalar.value > 0x20 && scalar.value < 0x7F && !"\";,\\".unicodeScalars.contains(scalar)
        }
    }

    /// POST /auth/native/revoke carrying a Farm grant-mode refresh handle as
    /// JSON `{"refresh_token": token}`, with the dashboard's proxy headers.
    static func nativeRevokeRequest(
        baseURL: String,
        refreshToken: String,
        cloudflare: CloudflareAccessCredentials?,
        headers: CustomHeaderStore = .shared
    ) -> URLRequest? {
        guard !refreshToken.isEmpty,
              let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              let url = URL(string: "\(normalized)\(nativeRevokePath)"),
              ConnectionURLPolicy.originMatches(url, expected: URL(string: normalized)),
              let body = try? JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken]) else { return nil }
        var request = URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflare, store: headers)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func nativeRevokeOutcome(status: Int) -> NativeRevokeOutcome {
        switch status {
        case 200, 204:
            return .ended
        case 404, 405:
            return .fallbackToLogout
        default:
            return .retryLater
        }
    }

    /// POST /auth/logout carrying the refresh token as Hermes' session cookie,
    /// with the dashboard's proxy headers. Nil for an address Conduit would
    /// not connect to.
    ///
    /// Preserves exact original cookie names when known (`cookieName` /
    /// `accessCookieName`, including gateway Webapp `_<gateway>` suffixes).
    /// When built from a bare native refresh token over HTTPS, sends the
    /// matching cookie-prefix variant (`__Host-hermes_session_rt` at origin
    /// root, `__Secure-hermes_session_rt` behind a path prefix) AND bare
    /// `hermes_session_rt` for older/HTTP servers, plus the matching access
    /// cookie when available.
    static func request(
        baseURL: String,
        refreshToken: String,
        cookieName: String? = nil,
        accessToken: String? = nil,
        accessCookieName: String? = nil,
        cloudflare: CloudflareAccessCredentials?,
        headers: CustomHeaderStore = .shared
    ) -> URLRequest? {
        guard isSendable(refreshToken),
              let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              let base = URL(string: normalized),
              let url = URL(string: "\(normalized)\(logoutPath)"),
              ConnectionURLPolicy.originMatches(url, expected: base) else { return nil }
        var request = URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflare, store: headers)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false

        let isHTTPS = base.scheme?.lowercased() == "https"
        let hasPathPrefix = !base.path.isEmpty && base.path != "/"
        let httpsPrefix = hasPathPrefix ? "__Secure-" : "__Host-"

        var pairs: [(String, String)] = []
        var seenNames = Set<String>()
        func appendCookie(_ name: String, _ value: String) {
            guard isSendable(name), isSendable(value), seenNames.insert(name).inserted else { return }
            pairs.append((name, value))
        }

        if let cookieName, isSendable(cookieName) {
            appendCookie(effectiveCookieName(cookieName, isHTTPS: isHTTPS), refreshToken)
        } else {
            if isHTTPS {
                appendCookie("\(httpsPrefix)\(refreshCookieName)", refreshToken)
            }
            appendCookie(refreshCookieName, refreshToken)
        }

        if let accessToken, isSendable(accessToken) {
            if let accessCookieName, isSendable(accessCookieName) {
                appendCookie(effectiveCookieName(accessCookieName, isHTTPS: isHTTPS), accessToken)
            } else if let cookieName, let suffix = cookieSuffix(of: cookieName, bareBase: refreshCookieName) {
                let derivedPrefix = isHTTPS ? cookiePrefix(of: cookieName) : ""
                appendCookie("\(derivedPrefix)\(Self.accessCookieName)\(suffix)", accessToken)
            } else {
                if isHTTPS {
                    appendCookie("\(httpsPrefix)\(Self.accessCookieName)", accessToken)
                }
                appendCookie(Self.accessCookieName, accessToken)
            }
        }

        request.setValue(pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        return request
    }

    /// Hermes answers /auth/logout with a redirect to its own sign-in page.
    /// A redirect anywhere else is an auth edge in front of it, which never
    /// passed the request on.
    static func outcome(status: Int, location: String?, requestURL: URL) -> Outcome {
        switch status {
        case 200...299:
            return .ended
        case 300...399:
            guard let location,
                  requestURL.path.hasSuffix(logoutPath),
                  let target = URL(string: location, relativeTo: requestURL)?.absoluteURL,
                  ConnectionURLPolicy.originMatches(target, expected: requestURL) else { return .retryLater }
            let logoutPrefix = String(requestURL.path.dropLast(logoutPath.count))
            return target.path == "\(logoutPrefix)/login" ? .ended : .retryLater
        case 404, 405:
            // A server without the logout route has nothing to revoke with.
            // An edge answering 404 for a hidden origin lands here too.
            return .ended
        default:
            return .retryLater
        }
    }
}

/// Holds refresh tokens until Hermes has revoked them. One send at a time.
@MainActor
final class ServerSignOutQueue {
    static let shared: ServerSignOutQueue = {
        // Unit tests never send a sign-out to an address or keep one in the
        // Keychain; the ones about it build their own queue.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            var stored: [PendingServerSignOut] = []
            return ServerSignOutQueue(send: { _ in nil }, load: { stored }, save: { stored = $0 })
        }
        return ServerSignOutQueue()
    }()

    /// The status and Location header Hermes answered with, or nil when the
    /// request never got an answer.
    typealias Send = @MainActor (URLRequest) async -> (status: Int, location: String?)?

    private let log = Logger(subsystem: "com.milim.relay", category: "ServerSignOut")
    private let send: Send
    private let now: () -> Date
    private let load: () -> [PendingServerSignOut]
    private let save: ([PendingServerSignOut]) -> Void
    private var drainTask: Task<Void, Never>?
    private var drainAgain = false
    private struct PreparedRequests {
        var nativeRevoke: URLRequest?
        var logout: URLRequest?
        var fellBackToLogout = false
    }

    /// Requests built at sign-out, while the dashboard's proxy headers still
    /// exist (Remove Dashboard deletes them next). Retries rebuild.
    private var preparedRequests: [UUID: PreparedRequests] = [:]

    init(
        send: Send? = nil,
        now: @escaping () -> Date = Date.init,
        load: @escaping () -> [PendingServerSignOut] = KeychainHelper.loadPendingServerSignOuts,
        save: @escaping ([PendingServerSignOut]) -> Void = KeychainHelper.savePendingServerSignOuts
    ) {
        self.send = send ?? ServerSignOutQueue.urlSessionSend
        self.now = now
        self.load = load
        self.save = save
    }

    var pending: [PendingServerSignOut] { load() }

    /// Records the sign-out credentials (preserving exact cookie names, paired
    /// access tokens, and grant-mode handles) before the dashboard's sign-in
    /// is deleted, then asks Hermes to revoke them.
    func signOut(
        dashboardID: UUID,
        baseURL: String,
        credentials: [ServerSignOut.Credential],
        cloudflare: CloudflareAccessCredentials?
    ) {
        let entries = credentials.map {
            PendingServerSignOut(
                id: UUID(),
                dashboardID: dashboardID,
                baseURL: baseURL,
                refreshToken: $0.refreshToken,
                signedOutAt: now(),
                cookieName: $0.cookieName,
                accessToken: $0.accessToken,
                accessCookieName: $0.accessCookieName,
                isNativeGrant: $0.isNativeGrant
            )
        }
        guard !entries.isEmpty else { return }
        for entry in entries {
            preparedRequests[entry.id] = PreparedRequests(
                nativeRevoke: entry.usesNativeRevoke ? ServerSignOut.nativeRevokeRequest(
                    baseURL: baseURL,
                    refreshToken: entry.refreshToken,
                    cloudflare: cloudflare
                ) : nil,
                logout: ServerSignOut.request(
                    baseURL: baseURL,
                    refreshToken: entry.refreshToken,
                    cookieName: entry.cookieName,
                    accessToken: entry.accessToken,
                    accessCookieName: entry.accessCookieName,
                    cloudflare: cloudflare
                )
            )
        }
        let tokens = Set(credentials.map(\.refreshToken))
        var stored = load().filter { !tokens.contains($0.refreshToken) }
        stored.append(contentsOf: entries)
        save(Array(stored.suffix(ServerSignOut.maximumPending)))
        retryPending()
    }

    /// Sends every pending revoke; called at sign-out, launch and return to
    /// the app.
    @discardableResult
    func retryPending() -> Task<Void, Never> {
        if let drainTask {
            drainAgain = true
            return drainTask
        }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.drainAgain = false
                await self.drain()
            } while self.drainAgain
            self.drainTask = nil
        }
        drainTask = task
        return task
    }

    private func drain() async {
        let cutoff = now().addingTimeInterval(-ServerSignOut.pendingLifetime)
        let current = load()
        let live = current.filter { $0.signedOutAt > cutoff }
        if live.count != current.count {
            log.notice("Server sign-out past its lifetime dropped")
            save(live)
        }
        let liveIDs = Set(live.map(\.id))
        preparedRequests = preparedRequests.filter { liveIDs.contains($0.key) }
        var ended = Set<UUID>()
        var refused = Set<UUID>()
        var fellBackToLogout = Set<UUID>()
        for entry in live {
            let alreadyFellBack = preparedRequests[entry.id]?.fellBackToLogout == true
            if entry.usesNativeRevoke && !alreadyFellBack {
                let revokeRequest = preparedRequests[entry.id]?.nativeRevoke ?? ServerSignOut.nativeRevokeRequest(
                    baseURL: entry.baseURL,
                    refreshToken: entry.refreshToken,
                    cloudflare: KeychainHelper.loadCloudflareAccess(dashboardID: entry.dashboardID, for: entry.baseURL)
                )
                if let revokeRequest {
                    guard let answer = await send(revokeRequest) else { continue }
                    switch ServerSignOut.nativeRevokeOutcome(status: answer.status) {
                    case .ended:
                        preparedRequests[entry.id] = nil
                        ended.insert(entry.id)
                        continue
                    case .fallbackToLogout:
                        // Route not mounted on this Hermes: remember the fallback
                        // stage so an offline retry reuses the prepared authenticated
                        // logout request directly instead of rebuilding native revoke.
                        preparedRequests[entry.id]?.nativeRevoke = nil
                        preparedRequests[entry.id]?.fellBackToLogout = true
                        fellBackToLogout.insert(entry.id)
                    case .retryLater:
                        // Keep both prepared requests (`nativeRevoke` and `logout`)
                        // intact across transient failures and 4xx refusals (such
                        // as a proxy 401) so subsequent drains reuse the Cloudflare
                        // proxy headers captured before Remove Dashboard deleted
                        // the Keychain token.
                        if answer.status < 500, answer.status != 429 {
                            refused.insert(entry.id)
                        }
                        continue
                    }
                }
            }

            // The prepared request stays until an answer ends the entry or
            // refuses it: offline tries and transient 5xx/429 responses must
            // not lose the headers Remove Dashboard deleted.
            let request = preparedRequests[entry.id]?.logout ?? ServerSignOut.request(
                baseURL: entry.baseURL,
                refreshToken: entry.refreshToken,
                cookieName: entry.cookieName,
                accessToken: entry.accessToken,
                accessCookieName: entry.accessCookieName,
                cloudflare: KeychainHelper.loadCloudflareAccess(dashboardID: entry.dashboardID, for: entry.baseURL)
            )
            guard let request, let url = request.url else {
                // Not an address Conduit can reach: nothing to send, ever.
                preparedRequests[entry.id] = nil
                ended.insert(entry.id)
                continue
            }
            guard let answer = await send(request) else { continue }
            if ServerSignOut.outcome(status: answer.status, location: answer.location, requestURL: url) == .ended {
                preparedRequests[entry.id] = nil
                ended.insert(entry.id)
            } else if answer.status < 500, answer.status != 429 {
                preparedRequests[entry.id] = nil
                refused.insert(entry.id)
            }
        }
        guard !ended.isEmpty || !refused.isEmpty || !fellBackToLogout.isEmpty else { return }
        // Re-read: a sign-out during the sends added its own records.
        let remaining: [PendingServerSignOut] = load().compactMap { entry in
            guard !ended.contains(entry.id) else { return nil }
            var entry = entry
            if fellBackToLogout.contains(entry.id) {
                entry.skippedNativeRevoke = true
            }
            guard refused.contains(entry.id) else { return entry }
            entry.refusals += 1
            guard entry.refusals < ServerSignOut.maximumRefusals else {
                log.notice("Server sign-out given up after repeated refusals")
                return nil
            }
            return entry
        }
        save(remaining)
    }

    private static func urlSessionSend(_ request: URLRequest) async -> (status: Int, location: String?)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let answer = try? await session.data(for: request),
              let http = answer.1 as? HTTPURLResponse else { return nil }
        return (http.statusCode, http.value(forHTTPHeaderField: "Location"))
    }

    /// The redirect itself is the answer; following it would ask the sign-in
    /// page, or an edge's identity provider, for nothing.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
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
            completionHandler(nil)
        }
    }
}
