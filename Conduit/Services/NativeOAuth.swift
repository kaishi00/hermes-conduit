//
//  NativeOAuth.swift
//  Conduit
//
//  Hermes brokered OAuth for native iOS clients: ASWebAuthenticationSession,
//  loopback callback, PKCE, Keychain tokens, refresh, and bearer REST.
//

import AuthenticationServices
import CryptoKit
import Foundation
import Network
import OSLog
import os
import Security
import SwiftUI
import UIKit

/// Marks a request whose send-time checks passed, for accepted-after-switch handling.
final class NativeOAuthSendMark: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var sent: Bool {
        lock.lock(); defer { lock.unlock() }; return value
    }
    func markSent() {
        lock.lock(); value = true; lock.unlock()
    }
}

struct NativeOAuthTokenSet: Codable, Equatable {
    let accessToken: String
    let refreshToken: String
    let expiresAt: TimeInterval
    let provider: String
    let userID: String
    /// The Hermes Cloud agent this grant was minted for (HermesCloudPortal),
    /// renewed by asking the portal again rather than the dashboard. Only
    /// Conduit sets it: a dashboard's own token answer never carries it
    /// (`NativeOAuthAPIClient.tokenRequest` drops it).
    var cloudAgent: String? = nil

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case provider
        case userID = "user_id"
        case cloudAgent = "conduit_cloud_agent"
    }

    func needsRefresh(now: Date = Date(), skewSeconds: TimeInterval = 60) -> Bool {
        expiresAt <= 0 || now.timeIntervalSince1970 >= expiresAt - skewSeconds
    }

    // MARK: Session token sign-in (issue 2442)

    /// Hermes' provider for its deployment session token
    /// (`HERMES_DASHBOARD_SESSION_TOKEN`), as `/api/status` names it.
    static let sessionTokenProvider = "session-token"
    /// The header Hermes takes that token in. It takes a native sign-in's
    /// tokens only as `Authorization: Bearer`.
    static let sessionTokenHeader = "X-Hermes-Session-Token"

    /// A sign-in with Hermes' session token: no refresh token, and nothing
    /// to refresh before Hermes itself refuses it (2100-01-01).
    static func sessionToken(_ token: String) -> NativeOAuthTokenSet {
        NativeOAuthTokenSet(
            accessToken: token,
            refreshToken: "",
            expiresAt: 4_102_444_800,
            provider: sessionTokenProvider,
            userID: "deployment-token"
        )
    }

    var isSessionToken: Bool { provider == Self.sessionTokenProvider }

    /// Whether `other` belongs to the same signed-in account (same provider
    /// and user ID). A session may only adopt a newer Keychain grant from the
    /// same account, never silently replay an in-flight request under another
    /// user's token after an interactive sign-in.
    func isSameAccount(as other: NativeOAuthTokenSet) -> Bool {
        provider == other.provider && userID == other.userID
    }

    /// The header this sign-in's requests carry: `Authorization: Bearer`
    /// for a native sign-in's access token, Hermes' own header for its
    /// session token, which leaves `Authorization` to a proxy in front of
    /// the dashboard.
    var requestHeader: (name: String, value: String) {
        isSessionToken ? (Self.sessionTokenHeader, accessToken) : ("Authorization", "Bearer \(accessToken)")
    }

    /// Puts `requestHeader` on `request`. A session token replaces no
    /// `Authorization` header already there (a proxy's extra header).
    func authorize(_ request: inout URLRequest) {
        let header = requestHeader
        request.setValue(header.value, forHTTPHeaderField: header.name)
    }

    /// The access token `request` was sent with, when it carried this kind
    /// of sign-in's header.
    func sentAccessToken(in request: URLRequest?) -> String? {
        if isSessionToken { return request?.value(forHTTPHeaderField: Self.sessionTokenHeader) }
        guard let header = request?.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else {
            return nil
        }
        return String(header.dropFirst("Bearer ".count))
    }
}

struct NativeOAuthLoginResult {
    let tokens: NativeOAuthTokenSet
    let ticket: String
    /// Snapshot replaced when the authorization code was redeemed. Repair
    /// activation uses it to roll back atomically if the new socket cannot
    /// become authoritative.
    let previousTokens: NativeOAuthTokenSet?

    init(tokens: NativeOAuthTokenSet, ticket: String, previousTokens: NativeOAuthTokenSet? = nil) {
        self.tokens = tokens
        self.ticket = ticket
        self.previousTokens = previousTokens
    }
}

enum NativeOAuthError: LocalizedError, Equatable {
    case invalidURL
    case randomGenerationFailed
    case listenerFailed
    case callbackMalformed
    case callbackRejected
    case stateMismatch
    case tokenResponseMalformed
    case tokenStorageFailed
    case timedOut
    case browserFailed
    case requestFailed(status: Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return AppLocalization.string("The dashboard returned an invalid sign-in URL.", table: .connection)
        case .randomGenerationFailed: return AppLocalization.string("Could not prepare a secure sign-in request.", table: .connection)
        case .listenerFailed: return AppLocalization.string("Could not start the secure sign-in callback.", table: .connection)
        case .callbackMalformed: return AppLocalization.string("The dashboard returned an invalid sign-in response.", table: .connection)
        case .callbackRejected: return AppLocalization.string("The identity provider did not complete sign-in.", table: .connection)
        case .stateMismatch: return AppLocalization.string("The sign-in response failed its security check.", table: .connection)
        case .tokenResponseMalformed: return AppLocalization.string("The dashboard returned invalid authentication tokens.", table: .connection)
        case .tokenStorageFailed: return AppLocalization.string("Could not save this dashboard.", table: .connection)
        case .timedOut: return AppLocalization.string("Sign-in timed out. Please try again.", table: .connection)
        case .browserFailed: return AppLocalization.string("The sign-in page couldn’t open. Please try again.", table: .connection)
        case .requestFailed(let status): return AppLocalization.string("Dashboard sign-in failed (HTTP \(String(status))).", table: .connection)
        }
    }
}

enum NativeOAuthHTTPReadError: Error, Equatable {
    case incomplete
    case tooLarge
}

struct NativeOAuthHTTPRequestAccumulator {
    let maximumBytes: Int
    private(set) var data = Data()

    init(maximumBytes: Int = 64 * 1024) {
        self.maximumBytes = maximumBytes
    }

    mutating func append(_ chunk: Data) throws -> Bool {
        data.append(chunk)
        guard data.count <= maximumBytes else { throw NativeOAuthHTTPReadError.tooLarge }
        return data.range(of: Data("\r\n\r\n".utf8)) != nil
    }
}

enum NativeOAuthFlow {
    struct PKCEPair: Equatable {
        let verifier: String
        let challenge: String
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomURLSafe(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NativeOAuthError.randomGenerationFailed
        }
        return base64URL(Data(bytes))
    }

    static func pkceChallenge(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    static func generatePKCE() throws -> PKCEPair {
        let verifier = try randomURLSafe(byteCount: 32)
        return PKCEPair(verifier: verifier, challenge: pkceChallenge(verifier: verifier))
    }

    static func authorizeURL(
        baseURL: String,
        challenge: String,
        redirectURI: String,
        state: String,
        provider: String? = nil
    ) throws -> URL {
        guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              var components = URLComponents(string: "\(normalized)/auth/native/authorize") else {
            throw NativeOAuthError.invalidURL
        }
        var items = [
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
        ]
        if let provider, !provider.isEmpty {
            items.append(URLQueryItem(name: "provider", value: provider))
        }
        components.queryItems = items
        guard let url = components.url else { throw NativeOAuthError.invalidURL }
        return url
    }

    static func callbackCode(
        requestTarget: String,
        expectedState: String,
        expectedPort: UInt16
    ) throws -> String {
        guard var components = URLComponents(string: "http://127.0.0.1:\(expectedPort)\(requestTarget)"),
              components.path == "/callback" else {
            throw NativeOAuthError.callbackMalformed
        }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard values[item.name] == nil else { throw NativeOAuthError.callbackMalformed }
            values[item.name] = item.value ?? ""
        }
        guard values["state"] == expectedState else { throw NativeOAuthError.stateMismatch }
        if values["error"]?.isEmpty == false { throw NativeOAuthError.callbackRejected }
        guard let code = values["code"], !code.isEmpty else { throw NativeOAuthError.callbackMalformed }
        components.query = nil
        return code
    }

    /// A relayed callback's parameters (MCP sign-in, where Hermes holds the
    /// PKCE secret and Conduit only carries the redirect back): the right
    /// path and state, and a `code` or an `error`.
    static func callbackValues(
        requestTarget: String,
        expectedState: String,
        expectedPort: UInt16
    ) throws -> [String: String] {
        guard let components = URLComponents(string: "http://127.0.0.1:\(expectedPort)\(requestTarget)"),
              components.path == "/callback" else {
            throw NativeOAuthError.callbackMalformed
        }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard values[item.name] == nil else { throw NativeOAuthError.callbackMalformed }
            values[item.name] = item.value ?? ""
        }
        guard values["state"] == expectedState else { throw NativeOAuthError.stateMismatch }
        guard values["code"]?.isEmpty == false || values["error"]?.isEmpty == false else {
            throw NativeOAuthError.callbackMalformed
        }
        return values
    }

    /// `values` as one string, the form a relayed callback travels in.
    static func encodedQuery(_ values: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// `encodedQuery`'s values back.
    static func queryValues(_ query: String) -> [String: String] {
        (try? JSONSerialization.jsonObject(with: Data(query.utf8))) as? [String: String] ?? [:]
    }
}

final class NativeOAuthAPIClient {
    let baseURL: String
    let cloudflareAccess: CloudflareAccessCredentials?
    private let session: URLSession
    private let redirectDelegate: SecureRedirectDelegate
    /// Set by `invalidate()`. The URLSession itself is invalidated only in
    /// deinit: a task created on an invalidated URLSession raises an
    /// Objective-C exception, and a refresh Task that started after
    /// `invalidate()` cancelled it still reaches `session.bytes(for:)`
    /// (TestFlight crash reports, tokenRequest abort on builds 223 and 244).
    private let invalidated = OSAllocatedUnfairLock(initialState: false)

    init(
        baseURL: String,
        cloudflareAccess: CloudflareAccessCredentials? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.baseURL = (try? ConnectionURLPolicy.normalizedBaseURL(baseURL))
            ?? baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.cloudflareAccess = cloudflareAccess
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.httpCookieAcceptPolicy = .never
        sessionConfiguration.httpCookieStorage = nil
        let redirectDelegate = SecureRedirectDelegate(passwordLoginURL: nil)
        self.redirectDelegate = redirectDelegate
        self.session = URLSession(configuration: sessionConfiguration, delegate: redirectDelegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Stops every request: those in flight are cancelled, and later ones
    /// fail with `URLError(.cancelled)` before they reach the URLSession.
    func invalidate() {
        invalidated.withLock { $0 = true }
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    var isInvalidated: Bool { invalidated.withLock { $0 } }

    /// `session.bytes(for:)`, unless the client was invalidated.
    /// `beforeSend` runs on the main actor and the send after it doesn't, so
    /// a gate that closes in between (consent turned off mid-hop) still lets
    /// that one request out. Read callers pass it (automatic memory recall),
    /// and their answer is checked against the gate again before use, so the
    /// window costs a read, never a write (issue 3938). End's DELETE passes it
    /// deliberately too: its send-time check authorizes that one write, and
    /// the shell's End is not retried or accepted unless that check passed
    /// (`DashboardCodeHost.end`, `NativeOAuthSendMark`).
    private func bytes(
        for request: URLRequest,
        beforeSend: (@MainActor @Sendable () throws -> Void)? = nil,
        sent: NativeOAuthSendMark? = nil
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await beforeSend?()
        guard !isInvalidated else { throw URLError(.cancelled) }
        // From here the request can reach the dashboard: a cancellation now
        // is a post-send one (invalidation killed the task), not a pre-send stop.
        sent?.markSent()
        let result = try await session.bytes(for: request)
        // A request that slipped in beside `invalidate()` missed its
        // getAllTasks sweep; cancel it here instead.
        guard !isInvalidated else { result.0.task.cancel(); throw URLError(.cancelled) }
        return result
    }

    func exchange(code: String, verifier: String) async throws -> NativeOAuthTokenSet {
        try await tokenRequest(path: "/auth/native/token", body: [
            "code": code,
            "code_verifier": verifier,
        ])
    }

    func refresh(_ tokens: NativeOAuthTokenSet) async throws -> NativeOAuthTokenSet {
        try await tokenRequest(path: "/auth/native/refresh", body: [
            "refresh_token": tokens.refreshToken,
            "provider": tokens.provider,
        ])
    }

    func requestJSON(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        encodedBody: Data? = nil,
        accessToken: String,
        asSessionToken: Bool = false,
        timeoutMilliseconds: Int = 12_000,
        maxResponseBytes: Int = DataURLLimits.maxJSONResponseBytes,
        // True for a request sent again with a sign-in Hermes just renewed:
        // a 401 is then the route's own answer, with its detail, not a
        // sign-in that ran out.
        unauthorizedIsTheRoutesAnswer: Bool = false,
        beforeSend: (@MainActor @Sendable () throws -> Void)? = nil,
        sent: NativeOAuthSendMark? = nil
    ) async throws -> [String: Any] {
        var request = try endpointRequest(path: path)
        request.httpMethod = method
        request.timeoutInterval = TimeInterval(max(1_000, timeoutMilliseconds)) / 1_000
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if asSessionToken {
            // Hermes' own header: an `Authorization` extra header for a
            // proxy stays on the request.
            request.setValue(accessToken, forHTTPHeaderField: NativeOAuthTokenSet.sessionTokenHeader)
        } else {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let encodedBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = encodedBody
        } else if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (bytes, response) = try await self.bytes(for: request, beforeSend: beforeSend, sent: sent)
        guard let http = response as? HTTPURLResponse else {
            throw DashboardTicketBridgeError.http(status: 0, detail: "No response from the dashboard.")
        }
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init), length > maxResponseBytes {
            throw DashboardTicketBridgeError.oversizedResponse(limit: maxResponseBytes)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxResponseBytes else {
                throw DashboardTicketBridgeError.oversizedResponse(limit: maxResponseBytes)
            }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401, !unauthorizedIsTheRoutesAnswer {
                throw DashboardTicketBridgeError.signInRequired
            }
            throw DashboardTicketBridgeError.http(
                status: http.statusCode,
                detail: Self.errorDetail(data) ?? AppLocalization.string("Dashboard request failed (\(String(http.statusCode))).", table: .connection)
            )
        }
        guard !data.isEmpty else { return [:] }
        // Live Pages serves the document itself. Require the notifier's
        // version marker too: a proxy's HTML sign-in page isn't a Live Page.
        if method == "GET", http.url == request.url, http.mimeType?.lowercased() == "text/html",
           let version = http.value(forHTTPHeaderField: "X-Conduit-Page-Version").flatMap(Int.init), version > 0,
           PagesClient.isHTMLRoute(path, serving: version), let html = String(data: data, encoding: .utf8) {
            return ["value": html]
        }
        let value = try JSONSerialization.jsonObject(with: data)
        if let object = value as? [String: Any] { return object }
        if let array = value as? [Any] { return ["_array": array] }
        return ["value": value]
    }

    func mintTicket(
        accessToken: String,
        asSessionToken: Bool = false,
        timeoutMilliseconds: Int = 12_000
    ) async throws -> String {
        let response = try await requestJSON(
            path: "/api/auth/ws-ticket",
            method: "POST",
            accessToken: accessToken,
            asSessionToken: asSessionToken,
            timeoutMilliseconds: timeoutMilliseconds
        )
        guard let ticket = response["ticket"] as? String, !ticket.isEmpty else {
            throw DashboardTicketBridgeError.requestFailed(DashboardTicketBridgeError.noSessionTicketDetail)
        }
        return ticket
    }

    private func tokenRequest(path: String, body: [String: String]) async throws -> NativeOAuthTokenSet {
        var request = try endpointRequest(path: path)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await self.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw NativeOAuthError.requestFailed(status: 0) }
        let maximumTokenResponseBytes = 64 * 1024
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           length > maximumTokenResponseBytes {
            throw NativeOAuthError.tokenResponseMalformed
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumTokenResponseBytes else {
                throw NativeOAuthError.tokenResponseMalformed
            }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            throw NativeOAuthError.requestFailed(status: http.statusCode)
        }
        guard var tokens = try? JSONDecoder().decode(NativeOAuthTokenSet.self, from: data),
              !tokens.accessToken.isEmpty else {
            throw NativeOAuthError.tokenResponseMalformed
        }
        // Which Cloud agent a grant belongs to is Conduit's to say, never
        // the dashboard's.
        tokens.cloudAgent = nil
        return tokens
    }

    func endpointRequest(path: String) throws -> URLRequest {
        guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL),
              let url = URL(string: "\(normalized)\(path)"),
              ConnectionURLPolicy.originMatches(url, expected: URL(string: normalized)) else {
            throw NativeOAuthError.invalidURL
        }
        return URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflareAccess)
    }

    /// Hermes' reason from a JSON error body: `detail`, `error` or
    /// `message` as text, or a structured `detail` kept as its JSON. The
    /// text comes first on purpose: a coded detail is for the screen that
    /// sent the request to word, and everywhere else it reads as the plain
    /// "Dashboard request failed", so Hermes' own sentence beats it when
    /// both are there (the page's requests read theirs the same way). The
    /// file download reads its error body the same way.
    static func errorDetail(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["detail"] as? String ?? json["error"] as? String ?? json["message"] as? String
            ?? DashboardTicketBridgeError.structuredDetail(json["detail"])
    }
}

@MainActor
final class NativeOAuthSession {
    private struct SupersededGrantKey: Hashable {
        let dashboardID: UUID
        let refreshToken: String
    }

    @MainActor
    private final class RefreshWaiter {
        private var continuation: CheckedContinuation<Void, Error>?
        private var finished = false

        func wait(for task: Task<NativeOAuthTokenSet, Error>) async throws {
            try Task.checkCancellation()
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled || self.finished {
                        self.finished = true
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    Task { @MainActor in
                        _ = try? await task.value
                        self.resume(with: .success(()))
                    }
                }
            }, onCancel: {
                Task { @MainActor in
                    self.resume(with: .failure(CancellationError()))
                }
            })
        }

        private func resume(with result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            let pending = continuation
            continuation = nil
            pending?.resume(with: result)
        }
    }

    /// Tracks Keychain-persisted refresh tasks currently in flight per
    /// dashboard so sign-in commits and rollbacks wait for any active
    /// rotation to settle before snapshotting or restoring `previousTokens`.
    private static var activeRefreshes: [UUID: [UUID: Task<NativeOAuthTokenSet, Error>]] = [:]

    /// Maps `(dashboardID, spentRefreshToken)` to the newer grant Hermes
    /// returned when that refresh token rotated, so a rollback that captured
    /// `previousTokens` before a concurrent refresh completed never restores
    /// a spent refresh token over a live grant. Eviction is scoped per
    /// dashboard and pins the dashboard's currently stored Keychain
    /// predecessor (compressing its chain to the latest replacement) so
    /// rotations on other dashboards — or many rotations while Keychain
    /// writes fail — never evict a needed recovery record.
    private static var supersededGrants: [SupersededGrantKey: NativeOAuthTokenSet] = [:]
    private static var supersededGrantOrderByDashboard: [UUID: [String]] = [:]
    private static var supersededDashboardOrder: [UUID] = []
    private static let maxSupersededGrantEntriesPerDashboard = 32
    private static let maxSupersededDashboards = 64

    private let dashboardID: UUID
    private let client: NativeOAuthAPIClient
    private let persistsToKeychain: Bool
    /// Where a Hermes Cloud agent's grant is renewed (tests stand one in).
    private let cloudPortal: HermesCloudPortal
    private var tokens: NativeOAuthTokenSet
    private var refreshTask: Task<NativeOAuthTokenSet, Error>?
    private var isInvalidated = false
    /// The Keychain copy a refresh couldn't overwrite. The server has
    /// rotated past it, so the live tokens stay the session's grant.
    private var unsavedOver: NativeOAuthTokenSet?

    init?(baseURL: String, dashboardID: UUID, cloudflareAccess: CloudflareAccessCredentials?) {
        guard let tokens = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) else { return nil }
        self.dashboardID = dashboardID
        self.tokens = tokens
        self.client = NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: cloudflareAccess)
        self.persistsToKeychain = true
        self.cloudPortal = .shared
    }

    init(
        tokens: NativeOAuthTokenSet,
        dashboardID: UUID,
        client: NativeOAuthAPIClient,
        persistsToKeychain: Bool = true,
        cloudPortal: HermesCloudPortal? = nil
    ) {
        self.dashboardID = dashboardID
        self.tokens = tokens
        self.client = client
        self.persistsToKeychain = persistsToKeychain
        self.cloudPortal = cloudPortal ?? .shared
    }

    /// The session's live grant, including any in-memory rotation performed
    /// when `persistsToKeychain` is false (pre-commit candidate verification).
    var currentTokens: NativeOAuthTokenSet { tokens }

    private static func registerActiveRefresh(
        dashboardID: UUID,
        id: UUID,
        task: Task<NativeOAuthTokenSet, Error>
    ) {
        activeRefreshes[dashboardID, default: [:]][id] = task
    }

    private static func unregisterActiveRefresh(dashboardID: UUID, id: UUID) {
        activeRefreshes[dashboardID]?[id] = nil
        if activeRefreshes[dashboardID]?.isEmpty == true {
            activeRefreshes.removeValue(forKey: dashboardID)
        }
    }

    static func recordSupersededGrant(
        dashboardID: UUID,
        previousRefreshToken: String,
        replacement: NativeOAuthTokenSet
    ) {
        guard !previousRefreshToken.isEmpty else { return }
        if let existingDashIndex = supersededDashboardOrder.firstIndex(of: dashboardID) {
            supersededDashboardOrder.remove(at: existingDashIndex)
        }
        supersededDashboardOrder.append(dashboardID)

        let key = SupersededGrantKey(dashboardID: dashboardID, refreshToken: previousRefreshToken)
        var order = supersededGrantOrderByDashboard[dashboardID] ?? []
        if supersededGrants[key] == nil {
            order.append(previousRefreshToken)
        }
        supersededGrants[key] = replacement

        let stored = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        let storedRefresh = stored?.refreshToken
        if let stored, let storedRefresh, !storedRefresh.isEmpty {
            let storedKey = SupersededGrantKey(dashboardID: dashboardID, refreshToken: storedRefresh)
            if supersededGrants[storedKey] != nil {
                // Keep a direct edge from the still-stored Keychain predecessor
                // to the latest replacement so evicting intermediate hops never
                // breaks recovery when Keychain writes fail repeatedly.
                supersededGrants[storedKey] = latestGrantSuperseding(stored, dashboardID: dashboardID)
            }
        }

        while order.count > maxSupersededGrantEntriesPerDashboard {
            guard let evictIndex = order.firstIndex(where: { $0 != storedRefresh }) else { break }
            let evictedToken = order.remove(at: evictIndex)
            supersededGrants.removeValue(
                forKey: SupersededGrantKey(dashboardID: dashboardID, refreshToken: evictedToken)
            )
        }
        supersededGrantOrderByDashboard[dashboardID] = order

        while supersededDashboardOrder.count > maxSupersededDashboards {
            guard let evictDashIndex = supersededDashboardOrder.firstIndex(where: { candidateID in
                guard candidateID != dashboardID,
                      activeRefreshes[candidateID]?.isEmpty != false else { return false }
                guard let candidateStored = KeychainHelper.loadNativeOAuthTokens(dashboardID: candidateID),
                      !candidateStored.refreshToken.isEmpty else {
                    return true
                }
                let pinnedKey = SupersededGrantKey(
                    dashboardID: candidateID,
                    refreshToken: candidateStored.refreshToken
                )
                return supersededGrants[pinnedKey] == nil
            }) else {
                break
            }
            let evictedDash = supersededDashboardOrder.remove(at: evictDashIndex)
            if let evictedTokens = supersededGrantOrderByDashboard.removeValue(forKey: evictedDash) {
                for token in evictedTokens {
                    supersededGrants.removeValue(
                        forKey: SupersededGrantKey(dashboardID: evictedDash, refreshToken: token)
                    )
                }
            }
        }
    }

    /// Waits for any in-flight Keychain-persisted refresh for `dashboardID`
    /// to finish before snapshotting `previousTokens` and committing a new
    /// grant. Honors caller cancellation without cancelling the background
    /// refresh.
    static func awaitInFlightRefreshes(dashboardID: UUID) async throws {
        while let tasks = activeRefreshes[dashboardID], !tasks.isEmpty {
            try Task.checkCancellation()
            for task in Array(tasks.values) {
                try await RefreshWaiter().wait(for: task)
            }
        }
    }

    /// Waits for any in-flight Keychain-persisted refresh for `dashboardID`
    /// to settle during rollback, even if the caller's task was cancelled, so
    /// rollback sees any post-commit rotation before restoring Keychain state.
    static func settleInFlightRefreshes(dashboardID: UUID) async {
        while let tasks = activeRefreshes[dashboardID], !tasks.isEmpty {
            for task in Array(tasks.values) {
                _ = try? await task.value
            }
        }
    }

    /// Resolves `tokens` through any recorded rotations for `dashboardID`
    /// (including transitive chains `A -> A1 -> A2`) so rollback restores a
    /// live grant instead of a spent refresh token.
    static func latestGrantSuperseding(
        _ tokens: NativeOAuthTokenSet,
        dashboardID: UUID
    ) -> NativeOAuthTokenSet {
        var current = tokens
        var visited: Set<String> = []
        while !current.refreshToken.isEmpty,
              visited.insert(current.refreshToken).inserted,
              let next = supersededGrants[SupersededGrantKey(
                  dashboardID: dashboardID,
                  refreshToken: current.refreshToken
              )] {
            current = next
        }
        return current
    }

    /// Saves the latest grant superseding `tokens` into Keychain for
    /// `dashboardID`, posting `.nativeOAuthTokensRotated` only when the write
    /// succeeds and changes the stored grant (so consumers such as location's
    /// host pass pick up a rotation that had not previously reached Keychain).
    @discardableResult
    static func restoreSupersededGrant(
        _ tokens: NativeOAuthTokenSet,
        dashboardID: UUID
    ) -> Bool {
        let existing = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        let restored = latestGrantSuperseding(tokens, dashboardID: dashboardID)
        guard KeychainHelper.saveNativeOAuthTokens(restored, dashboardID: dashboardID) else {
            return false
        }
        if restored != existing {
            NotificationCenter.default.post(
                name: .nativeOAuthTokensRotated,
                object: nil,
                userInfo: ["dashboardID": dashboardID]
            )
        }
        return true
    }

    /// Whether `candidate` equals `origin` or any rotation recorded in
    /// `origin`'s supersession chain (`origin -> B1 -> B2 ...`) for
    /// `dashboardID`. Used by activation rollback so a failed activation's own
    /// rotation still rolls back while an unrelated newer sign-in is left
    /// untouched.
    static func isGrant(
        _ candidate: NativeOAuthTokenSet?,
        inLineageOf origin: NativeOAuthTokenSet,
        dashboardID: UUID
    ) -> Bool {
        guard let candidate else { return false }
        var current = origin
        if candidate == current { return true }
        // A Hermes Cloud agent's grant has no refresh token to chain by: a
        // grant the portal minted again for the same agent is its renewal.
        if let agent = origin.cloudAgent, candidate.cloudAgent == agent, candidate.isSameAccount(as: origin) {
            return true
        }
        var visited: Set<String> = []
        while !current.refreshToken.isEmpty,
              visited.insert(current.refreshToken).inserted,
              let next = supersededGrants[SupersededGrantKey(
                  dashboardID: dashboardID,
                  refreshToken: current.refreshToken
              )] {
            if candidate == next { return true }
            current = next
        }
        return false
    }

    /// Compares the live grant without exposing it to callers or diagnostics.
    /// A Keychain copy left behind by a refresh whose save failed still
    /// matches: rebuilding from it would bring back a retired grant.
    func matchesStoredTokens(_ storedTokens: NativeOAuthTokenSet) -> Bool {
        !isInvalidated && (tokens == storedTokens || unsavedOver == storedTokens)
    }

    func invalidate() {
        isInvalidated = true
        guard let refreshTask else {
            client.invalidate()
            return
        }
        // A refresh already sent rotates the grant on the server whether or
        // not its answer is read: it lands first, so the new grant reaches
        // the Keychain, then the client closes (#3427).
        self.refreshTask = nil
        let client = client
        Task { @MainActor in
            _ = try? await refreshTask.value
            client.invalidate()
        }
    }

    func requestJSON(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        encodedBody: Data? = nil,
        timeoutMilliseconds: Int = 12_000,
        maxResponseBytes: Int = DataURLLimits.maxJSONResponseBytes,
        beforeSend: (@MainActor @Sendable () throws -> Void)? = nil,
        // For a write whose caller checks the accepted 2xx answer's ok flag:
        // returns the answer to that check after invalidation, and counts a
        // post-send cancellation (the task was killed by invalidate()) as
        // accepted only once the send-time authorization passed.
        acceptAfterSwitch: Bool = false
    ) async throws -> [String: Any] {
        guard !isInvalidated else { throw CancellationError() }
        let mark = NativeOAuthSendMark()
        let authorized: @MainActor @Sendable () throws -> Void = { try beforeSend?() }
        if tokens.needsRefresh() { try await refresh() }
        let rejectedAccessToken = tokens.accessToken
        do {
            let response = try await client.requestJSON(
                path: path,
                method: method,
                body: body,
                encodedBody: encodedBody,
                accessToken: tokens.accessToken,
                asSessionToken: tokens.isSessionToken,
                timeoutMilliseconds: timeoutMilliseconds,
                maxResponseBytes: maxResponseBytes,
                beforeSend: authorized,
                sent: mark
            )
            guard !isInvalidated else {
                if acceptAfterSwitch { return response }
                throw CancellationError()
            }
            return response
        } catch DashboardTicketBridgeError.signInRequired {
            try await refresh(rejectedAccessToken: rejectedAccessToken)
            let normalizedMethod = method.uppercased()
            let replayIsSafe = normalizedMethod == "GET"
                || normalizedMethod == "HEAD"
                || (normalizedMethod == "POST" && path == "/api/auth/ws-ticket")
            guard replayIsSafe else {
                throw DashboardTicketBridgeError.http(
                    status: 401,
                    detail: DashboardTicketBridgeError.signInRefreshedDetail
                )
            }
            // The grant the replay carries: another request may renew it
            // while this one is out, and a refusal clears only this one.
            let replayed = tokens
            // Hermes just renewed this sign-in, so only a socket ticket it
            // still refuses says Hermes won't take it. Any other route's
            // second 401 is that route's own answer (a proxy rule on its
            // path, a route that takes no bearer): the request fails with
            // it and the grant stays. Forgetting the grant there left the
            // app running on the copy in memory and signed out at its next
            // launch, with no refresh ever refused (issue 4217).
            let mintsTicket = path == "/api/auth/ws-ticket"
            do {
                let response = try await client.requestJSON(
                    path: path,
                    method: method,
                    body: body,
                    encodedBody: encodedBody,
                    accessToken: replayed.accessToken,
                    asSessionToken: replayed.isSessionToken,
                    timeoutMilliseconds: timeoutMilliseconds,
                    maxResponseBytes: maxResponseBytes,
                    unauthorizedIsTheRoutesAnswer: !mintsTicket,
                    beforeSend: authorized,
                    sent: mark
                )
                guard !isInvalidated else {
                    if acceptAfterSwitch { return response }
                    throw CancellationError()
                }
                return response
            } catch DashboardTicketBridgeError.signInRequired {
                if !isInvalidated { forgetStoredGrant(replayed) }
                throw DashboardTicketBridgeError.signInRequired
            } catch let error as URLError where error.code == .cancelled && isInvalidated {
                if acceptAfterSwitch, mark.sent { return ["ok": true] }
                throw CancellationError()
            }
        } catch let error as URLError where error.code == .cancelled && isInvalidated {
            if acceptAfterSwitch, mark.sent { return ["ok": true] }
            throw CancellationError()
        } catch is CancellationError {
            if acceptAfterSwitch, mark.sent, isInvalidated { return ["ok": true] }
            throw CancellationError()
        }
    }

    /// A GET for `path` carrying the current access token, refreshed first
    /// when it is about to expire, for a response that is not JSON (a file
    /// download, #569). Pass the request the server just rejected to
    /// refresh past that token, as `requestJSON` does on a 401.
    func authorizedRequest(path: String, replacing rejected: URLRequest? = nil) async throws -> URLRequest {
        guard !isInvalidated else { throw CancellationError() }
        if let rejectedAccessToken = tokens.sentAccessToken(in: rejected) {
            try await refresh(rejectedAccessToken: rejectedAccessToken)
        } else if tokens.needsRefresh() {
            try await refresh()
        }
        guard !isInvalidated else { throw CancellationError() }
        var request = try client.endpointRequest(path: path)
        tokens.authorize(&request)
        return request
    }

    /// The access token a dashboard WebSocket upgrade presents, refreshed
    /// first once it has expired. Not earlier, unlike a REST request: the
    /// upgrade's ticket was minted a moment ago (refreshing first if
    /// needed) with the current token, and a server may bind the ticket to
    /// it. The caller sends it only to this dashboard.
    func upgradeBearer() async throws -> String {
        guard !isInvalidated else { throw CancellationError() }
        if tokens.needsRefresh(skewSeconds: 0) { try await refresh() }
        guard !isInvalidated else { throw CancellationError() }
        return tokens.accessToken
    }

    /// `upgradeBearer`, put on a dashboard WebSocket upgrade the way this
    /// sign-in's requests carry it: `Authorization: Bearer` in place of any
    /// Authorization header already there, or, for a session token, Hermes'
    /// own header beside a proxy's.
    func authorizeUpgrade(_ request: inout URLRequest) async throws {
        _ = try await upgradeBearer()
        tokens.authorize(&request)
    }

    private enum StoredGrantAdoption {
        case unchanged
        case adopted
        case supersededByDifferentAccount
    }

    /// Takes the Keychain's grant when another session of this dashboard
    /// rotated or replaced it for the SAME account (`provider` and `userID`)
    /// since this one read it: a combined dashboard's runtime, or a bridge
    /// built before a refresh. A rotated refresh token is spent, so renewing
    /// from this session's own copy would be refused and sign the dashboard
    /// out. A copy a failed save left behind (`unsavedOver`) is the retired
    /// grant, never taken. When a different account moved into the Keychain,
    /// preserves it in Keychain and reports `.supersededByDifferentAccount` so
    /// this outgoing session cancels instead of replaying as the other user.
    private func adoptNewerStoredGrant() -> StoredGrantAdoption {
        guard persistsToKeychain else { return .unchanged }
        guard let stored = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
              stored != tokens, stored != unsavedOver else { return .unchanged }
        guard stored.isSameAccount(as: tokens) else { return .supersededByDifferentAccount }
        tokens = stored
        unsavedOver = nil
        return .adopted
    }

    /// Deletes the Keychain grant after the server refused `rejected`,
    /// unless the Keychain has moved on to another grant (another session
    /// renewed it, or a new sign-in replaced it): that one is still good.
    /// A session token is kept through a refusal (issue 2481).
    private func forgetStoredGrant(_ rejected: NativeOAuthTokenSet) {
        guard persistsToKeychain else { return }
        guard !rejected.isSessionToken else { return }
        if let stored = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
           stored != rejected, stored != unsavedOver {
            return
        }
        KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
    }

    func mintTicket() async throws -> String {
        let response = try await requestJSON(path: "/api/auth/ws-ticket", method: "POST")
        guard let ticket = response["ticket"] as? String, !ticket.isEmpty else {
            throw DashboardTicketBridgeError.requestFailed(DashboardTicketBridgeError.noSessionTicketDetail)
        }
        return ticket
    }

    /// What keeps Conduit running while a refresh is out; tests count it.
    static var holdBackgroundTime: @MainActor (String) -> () -> Void = { BackgroundTaskHold.begin($0) }
    /// How long a refresh whose answer was lost waits before it goes again.
    static var refreshRetryDelay: Duration = .seconds(1)

    /// `client.refresh`, sent once more when its answer was lost on the way
    /// (the connection dropped, the request timed out). The server may have
    /// rotated the grant already, and an identity provider takes the spent
    /// refresh token again for a short grace (Pocket ID: 60 s), answering
    /// with a fresh pair; waiting for the next refresh, minutes later, finds
    /// it refused and signs the dashboard out (issue 4597). An answer the
    /// server gave, a refusal included, is never sent again.
    private func sendRefresh(_ current: NativeOAuthTokenSet) async throws -> NativeOAuthTokenSet {
        if let agent = current.cloudAgent {
            // A Hermes Cloud agent's grant has no refresh token: the portal
            // mints a new one. A portal that no longer lets this sign-in
            // reach the agent is a refused grant, like a dashboard's 401.
            do {
                return try await cloudPortal.agentGrant(agent: agent, dashboardURL: client.baseURL)
            } catch let error as HermesCloudError where error.endsSignIn {
                nativeOAuthLogger.notice("OAuth refresh: Hermes Cloud refused the agent grant")
                throw NativeOAuthError.requestFailed(status: 401)
            } catch HermesCloudError.cancelled {
                // A portal sign-out or sign-in cut the renewal short: the
                // request ends as cancelled, not with the portal's sign-in
                // wording. The grant stays for the next try.
                throw CancellationError()
            }
        }
        do {
            return try await client.refresh(current)
        } catch let error as URLError where error.code != .cancelled {
            guard !isInvalidated || persistsToKeychain else { throw error }
            nativeOAuthLogger.notice("OAuth refresh: answer lost (\(error.code.rawValue, privacy: .public)); sending again")
            try? await Task.sleep(for: Self.refreshRetryDelay)
            return try await client.refresh(current)
        }
    }

    private func refresh(rejectedAccessToken: String? = nil) async throws {
        guard !isInvalidated else { throw CancellationError() }
        // Another request may already have refreshed the grant after this
        // request left with the rejected token. In that case reuse the newer
        // access token rather than rotating the refresh grant again.
        if let rejectedAccessToken, rejectedAccessToken != tokens.accessToken {
            return
        }
        if let refreshTask {
            // Every waiter observes the same normalized result and persistence
            // boundary, including rejected grants and invalidation.
            _ = try await refreshTask.value
            guard !isInvalidated else { throw CancellationError() }
            return
        }
        // Another session of this dashboard may have renewed the grant: its
        // refresh token is the only one the server still takes. A fresh one
        // needs no renewal; the request goes again with it. If a different
        // account took over Keychain, cancel this outgoing session instead of
        // replaying its request under the other account's token.
        switch adoptNewerStoredGrant() {
        case .adopted:
            if !tokens.needsRefresh() {
                return
            }
        case .supersededByDifferentAccount:
            throw CancellationError()
        case .unchanged:
            break
        }
        guard !tokens.refreshToken.isEmpty || tokens.cloudAgent != nil else {
            // A session token is kept through a 401 (issue 2481): Conduit
            // can't tell Hermes' refusal from a proxy's in front of it, the
            // token never rotates and the host's environment is the only
            // other copy. The next connect mints a ticket with it again.
            forgetStoredGrant(tokens)
            throw DashboardTicketBridgeError.signInRequired
        }
        let current = tokens
        let refreshID = UUID()
        let task = Task { @MainActor in
            defer {
                self.refreshTask = nil
                if self.persistsToKeychain {
                    Self.unregisterActiveRefresh(dashboardID: self.dashboardID, id: refreshID)
                }
            }
            let signposter = ResponsivenessSignposts.signposter
            let refreshing = signposter.beginInterval("OAuth refresh", id: signposter.makeSignpostID())
            defer { signposter.endInterval("OAuth refresh", refreshing) }
            // The server rotates the grant the moment the refresh lands, so
            // its answer must be read and saved even if Conduit goes to the
            // background meanwhile: a refresh cut off there left the spent
            // token in the Keychain and the next one was refused (issue 4597).
            let endBackgroundTime = Self.holdBackgroundTime("conduit.oauth.refresh")
            defer { endBackgroundTime() }
            do {
                let refreshed = try await self.sendRefresh(current)
                if self.persistsToKeychain, !current.refreshToken.isEmpty {
                    Self.recordSupersededGrant(
                        dashboardID: self.dashboardID,
                        previousRefreshToken: current.refreshToken,
                        replacement: refreshed
                    )
                }
                guard !self.isInvalidated else {
                    // Defensive invariant: non-persisting candidate sessions
                    // must never read or overwrite the authoritative Keychain.
                    guard self.persistsToKeychain else { throw CancellationError() }
                    // The server retired the grant this refresh spent, so
                    // the Keychain keeps the new one, unless it moved on
                    // meanwhile (a sign-out, a new sign-in, another
                    // session's renewal), which wins (#3427). A copy an
                    // earlier failed save left behind (`unsavedOver`) is
                    // behind, not moved on: it's written over.
                    let stored = KeychainHelper.loadNativeOAuthTokens(dashboardID: self.dashboardID)
                    if let stored, stored == current || stored == self.unsavedOver,
                       KeychainHelper.saveNativeOAuthTokens(refreshed, dashboardID: self.dashboardID) {
                        NotificationCenter.default.post(
                            name: .nativeOAuthTokensRotated, object: nil, userInfo: ["dashboardID": self.dashboardID]
                        )
                    }
                    throw CancellationError()
                }
                guard self.persistsToKeychain else {
                    self.tokens = refreshed
                    return refreshed
                }
                // If an interactive sign-in (e.g. Settings › Sign In Again) or
                // another session already replaced the stored Keychain grant
                // while this refresh was in flight, preserve that newer grant
                // rather than overwriting it with this outgoing session's
                // rotated tokens. Adopt it only for the same account; when a
                // different account moved in, cancel this outgoing session's
                // pending request so it never replays under the other account.
                let stored = KeychainHelper.loadNativeOAuthTokens(dashboardID: self.dashboardID)
                if let stored, stored != current && stored != self.unsavedOver {
                    guard stored.isSameAccount(as: current) else {
                        throw CancellationError()
                    }
                    self.tokens = stored
                    self.unsavedOver = nil
                    return stored
                }
                // The server rotated the grant: the new tokens are the only
                // live ones whether or not they reach the Keychain.
                self.tokens = refreshed
                if KeychainHelper.saveNativeOAuthTokens(refreshed, dashboardID: self.dashboardID)
                    || KeychainHelper.saveNativeOAuthTokens(refreshed, dashboardID: self.dashboardID) {
                    self.unsavedOver = nil
                    // Copies of the access token kept elsewhere (location's
                    // host pass) are taken again from the Keychain.
                    NotificationCenter.default.post(
                        name: .nativeOAuthTokensRotated, object: nil, userInfo: ["dashboardID": self.dashboardID]
                    )
                } else {
                    self.unsavedOver = self.unsavedOver ?? current
                    nativeOAuthLogger.error("OAuth refresh: rotated tokens not saved; kept for this run")
                }
                return refreshed
            } catch NativeOAuthError.requestFailed(let status) where status == 400 || status == 401 {
                guard !self.isInvalidated else { throw CancellationError() }
                // Another session renewed the grant while this refresh was
                // out: the server refused the spent token, and the new
                // grant stands. If a different account moved into Keychain,
                // preserve that grant and cancel this outgoing session.
                switch self.adoptNewerStoredGrant() {
                case .adopted:
                    return self.tokens
                case .supersededByDifferentAccount:
                    throw CancellationError()
                case .unchanged:
                    self.forgetStoredGrant(current)
                    throw DashboardTicketBridgeError.signInRequired
                }
            } catch let error as URLError where error.code == .cancelled && self.isInvalidated {
                throw CancellationError()
            }
        }
        refreshTask = task
        if persistsToKeychain {
            Self.registerActiveRefresh(dashboardID: dashboardID, id: refreshID, task: task)
        }
        _ = try await task.value
        guard !isInvalidated else { throw CancellationError() }
    }
}

extension Notification.Name {
    /// A native sign-in's refresh rotated its tokens and saved them; the
    /// userInfo's "dashboardID" is the dashboard's UUID.
    static let nativeOAuthTokensRotated = Notification.Name("conduit.nativeOAuth.tokensRotated")
}

final class NativeOAuthLoopbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.milim.conduit.native-oauth-loopback")
    /// Nil until a relayed flow learns it from Hermes' authorization URL;
    /// a callback before then is turned away.
    private var expectedState: String?
    /// MCP sign-in: the callback's parameters are the result (as
    /// `NativeOAuthFlow.encodedQuery`), an `error` included, for Hermes to
    /// finish the flow with.
    private let relaysCallback: Bool
    private var listener: NWListener?
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<String, Error>?
    private var port: UInt16?
    private var terminalResult: Result<String, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    /// Every accepted local connection is queue-confined here until its
    /// response owns cancellation. Finishing the login cancels any client
    /// withholding the end of its headers, which also releases its read Task.
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    init(expectedState: String?, relaysCallback: Bool = false) {
        self.expectedState = expectedState
        self.relaysCallback = relaysCallback
    }

    /// The state the callback must carry, once known.
    func expect(state: String) {
        queue.async { self.expectedState = state }
    }

    func start(timeout: TimeInterval = 5 * 60) async throws -> UInt16 {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    if let result = self.terminalResult {
                        switch result {
                        case .failure(let error): continuation.resume(throwing: error)
                        case .success: continuation.resume(throwing: NativeOAuthError.listenerFailed)
                        }
                        return
                    }
                    do {
                        let parameters = NWParameters.tcp
                        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                        let listener = try NWListener(using: parameters)
                        self.listener = listener
                        self.startContinuation = continuation
                        listener.stateUpdateHandler = { [weak self] state in self?.handle(state: state) }
                        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection: connection) }
                        listener.start(queue: self.queue)
                        let timeoutItem = DispatchWorkItem { [weak self] in self?.finish(.failure(NativeOAuthError.timedOut)) }
                        self.timeoutWorkItem = timeoutItem
                        self.queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
                    } catch {
                        continuation.resume(throwing: NativeOAuthError.listenerFailed)
                    }
                }
            }
        }, onCancel: { self.stop() })
    }

    func waitForCallback() async throws -> String {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.terminalResult {
                        continuation.resume(with: result)
                    } else {
                        self.callbackContinuation = continuation
                    }
                }
            }
        }, onCancel: { self.stop() })
    }

    func stop() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

#if DEBUG
    func debugActiveConnectionCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.activeConnections.count) }
        }
    }
#endif

    private func handle(state: NWListener.State) {
        switch state {
        case .ready:
            guard let rawPort = listener?.port?.rawValue else {
                finish(.failure(NativeOAuthError.listenerFailed))
                return
            }
            port = rawPort
            startContinuation?.resume(returning: rawPort)
            startContinuation = nil
        case .failed:
            if let continuation = startContinuation {
                continuation.resume(throwing: NativeOAuthError.listenerFailed)
                startContinuation = nil
            }
            finish(.failure(NativeOAuthError.listenerFailed))
        default:
            break
        }
    }

    private func handle(connection: NWConnection) {
        guard terminalResult == nil else {
            connection.cancel()
            return
        }
        activeConnections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        Task { [weak self] in
            guard let self else { return }
            do {
                let request = try await self.readRequest(from: connection)
                self.queue.async { self.processRequest(request, on: connection) }
            } catch NativeOAuthHTTPReadError.tooLarge {
                self.queue.async {
                    self.sendResponse(on: connection, status: "431 Request Header Fields Too Large", message: AppLocalization.string("The sign-in response was too large.", table: .connection))
                }
            } catch {
                self.queue.async {
                    self.sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response was incomplete.", table: .connection))
                }
            }
        }
    }

    private func readRequest(from connection: NWConnection) async throws -> Data {
        var accumulator = NativeOAuthHTTPRequestAccumulator()
        while true {
            let (chunk, isComplete) = try await receiveChunk(from: connection)
            if let chunk, try accumulator.append(chunk) { return accumulator.data }
            if isComplete { throw NativeOAuthHTTPReadError.incomplete }
        }
    }

    private func receiveChunk(from connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private func processRequest(_ request: Data, on connection: NWConnection) {
        guard let requestText = String(data: request, encoding: .utf8),
              let requestLine = requestText.components(separatedBy: "\r\n").first else {
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response was invalid.", table: .connection))
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[0] == "GET" else {
            sendResponse(on: connection, status: "405 Method Not Allowed", message: AppLocalization.string("Only GET callbacks are accepted.", table: .connection))
            return
        }
        guard let port else {
            sendResponse(on: connection, status: "503 Service Unavailable", message: AppLocalization.string("The sign-in callback is not ready.", table: .connection))
            finish(.failure(NativeOAuthError.listenerFailed))
            return
        }
        guard let expectedState else {
            sendResponse(on: connection, status: "503 Service Unavailable", message: AppLocalization.string("The sign-in callback is not ready.", table: .connection))
            return
        }
        if relaysCallback {
            processRelayedCallback(target: String(parts[1]), expectedState: expectedState, port: port, on: connection)
            return
        }
        do {
            let code = try NativeOAuthFlow.callbackCode(
                requestTarget: String(parts[1]),
                expectedState: expectedState,
                expectedPort: port
            )
            sendResponse(on: connection, status: "200 OK", message: AppLocalization.string("✓ Signed in to Hermes. You can close this window and return to Conduit.", table: .connection))
            finish(.success(code))
        } catch NativeOAuthError.callbackRejected {
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("Sign-in was not completed. You can return to Conduit.", table: .connection))
            finish(.failure(NativeOAuthError.callbackRejected))
        } catch NativeOAuthError.stateMismatch {
            // A different local process must not be able to terminate the
            // pending login without knowing the high-entropy state value.
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response failed its security check.", table: .connection))
        } catch {
            // Ignore malformed probes and keep listening for the real browser
            // callback until cancellation or the bounded timeout.
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response was invalid.", table: .connection))
        }
    }

    private func processRelayedCallback(target: String, expectedState: String, port: UInt16, on connection: NWConnection) {
        do {
            let values = try NativeOAuthFlow.callbackValues(
                requestTarget: target,
                expectedState: expectedState,
                expectedPort: port
            )
            if values["error"]?.isEmpty == false {
                sendResponse(on: connection, status: "200 OK", message: AppLocalization.string("Sign-in was not completed. You can return to Conduit.", table: .connection))
            } else {
                sendResponse(on: connection, status: "200 OK", message: AppLocalization.string("Finishing the sign-in. You can return to Conduit.", table: .connection))
            }
            finish(.success(NativeOAuthFlow.encodedQuery(values)))
        } catch NativeOAuthError.stateMismatch {
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response failed its security check.", table: .connection))
        } catch {
            // A favicon or other probe: keep listening.
            sendResponse(on: connection, status: "400 Bad Request", message: AppLocalization.string("The sign-in response was invalid.", table: .connection))
        }
    }

    private func sendResponse(on connection: NWConnection, status: String, message: String) {
        activeConnections.removeValue(forKey: ObjectIdentifier(connection))
        let escaped = message
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let html = "<!doctype html><meta charset=\"utf-8\"><title>\(AppLocalization.string("Hermes sign-in", table: .connection))</title><body style=\"font:15px system-ui;margin:3rem;text-align:center\"><p>\(escaped)</p>"
        let body = Data(html.utf8)
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var response = Data(headers.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func finish(_ result: Result<String, Error>) {
        guard terminalResult == nil else { return }
        terminalResult = result
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        listener?.cancel()
        listener = nil
        for connection in activeConnections.values { connection.cancel() }
        activeConnections.removeAll()
        if let continuation = startContinuation {
            startContinuation = nil
            switch result {
            case .failure(let error): continuation.resume(throwing: error)
            case .success: continuation.resume(throwing: NativeOAuthError.listenerFailed)
            }
        }
        if let continuation = callbackContinuation {
            callbackContinuation = nil
            continuation.resume(with: result)
        }
    }
}

private let nativeOAuthLogger = Logger(subsystem: "com.milim.relay", category: "native-oauth")

@MainActor
final class NativeOAuthLoginModel: ObservableObject {
    @Published private(set) var authorizeURL: URL?
    private var server: NativeOAuthLoopbackServer?

    func run(
        baseURL: String,
        cloudflareAccess: CloudflareAccessCredentials?,
        provider: String?,
        dashboardID: UUID,
        reuseExistingGrant: Bool = true
    ) async throws -> NativeOAuthLoginResult {
        // A previous exchange may already have succeeded while its first
        // ticket mint failed transiently. Reuse that durable grant before
        // opening the browser and only reauthorize after confirmed rejection —
        // unless the caller explicitly asked to sign in again (`reuseExistingGrant: false`).
        // Private sign-in page alone still reuses a saved grant per #1329.
        if reuseExistingGrant,
           let existing = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
           let existingSession = NativeOAuthSession(
            baseURL: baseURL,
            dashboardID: dashboardID,
            cloudflareAccess: cloudflareAccess
           ) {
            do {
                let ticket = try await existingSession.mintTicket()
                let current = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) ?? existing
                return NativeOAuthLoginResult(
                    tokens: current,
                    ticket: ticket,
                    // Ticket minting may have rotated the refresh token. Any
                    // later activation rollback must retain this newest usable
                    // generation, not restore the rejected predecessor.
                    previousTokens: current
                )
            } catch DashboardTicketBridgeError.signInRequired {
                // The session cleared the rejected grant. Continue into a new
                // external-browser authorization below.
            }
        }
        let pkce = try NativeOAuthFlow.generatePKCE()
        let state = try NativeOAuthFlow.randomURLSafe(byteCount: 24)
        let server = NativeOAuthLoopbackServer(expectedState: state)
        self.server = server
        defer {
            server.stop()
            self.server = nil
        }
        let port = try await server.start()
        nativeOAuthLogger.notice("OAuth stage: listener ready")
        let redirectURI = "http://127.0.0.1:\(port)/callback"
        authorizeURL = try NativeOAuthFlow.authorizeURL(
            baseURL: baseURL,
            challenge: pkce.challenge,
            redirectURI: redirectURI,
            state: state,
            provider: provider
        )
        let code = try await server.waitForCallback()
        nativeOAuthLogger.notice("OAuth stage: callback validated")
        // The browser has done its part; let the sheet close it now rather
        // than leave the loopback page up through the token exchange.
        authorizeURL = nil
        let client = NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: cloudflareAccess)
        let exchangedTokens = try await client.exchange(code: code, verifier: pkce.verifier)
        nativeOAuthLogger.notice("OAuth stage: token exchange succeeded")
        // Keep any existing Keychain grant authoritative until ticket minting
        // succeeds: the candidate session is isolated from Keychain so a
        // transient mint failure (e.g. 503 during Sign In Again) leaves the
        // existing grant untouched, and any in-flight refresh on the active
        // session is captured in `previousTokens` right before committing with
        // no suspension in between. On a fresh sign-in (no existing grant in
        // Keychain), a transient mint failure persists the exchanged grant to
        // Keychain so the next ordinary sign-in reuses it without reopening
        // the browser.
        let session = NativeOAuthSession(
            tokens: exchangedTokens,
            dashboardID: dashboardID,
            client: client,
            persistsToKeychain: false
        )
        defer { session.invalidate() }
        let ticket: String
        do {
            ticket = try await session.mintTicket()
        } catch DashboardTicketBridgeError.signInRequired {
            throw DashboardTicketBridgeError.signInRequired
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !Task.isCancelled,
               KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) == nil {
                KeychainHelper.saveNativeOAuthTokens(session.currentTokens, dashboardID: dashboardID)
            }
            throw error
        }
        nativeOAuthLogger.notice("OAuth stage: ticket minted")
        // Wait for any in-flight refresh on the outgoing grant to finish before
        // snapshotting `previousTokens` and committing `finalTokens`, so
        // `previousTokens` captures `A1` rather than the spent `A`.
        try await NativeOAuthSession.awaitInFlightRefreshes(dashboardID: dashboardID)
        try Task.checkCancellation()
        let finalTokens = session.currentTokens
        let previousTokens = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        KeychainHelper.saveNativeOAuthTokens(finalTokens, dashboardID: dashboardID)
        guard KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) == finalTokens else {
            if let previousTokens {
                NativeOAuthSession.restoreSupersededGrant(previousTokens, dashboardID: dashboardID)
            } else {
                KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
            }
            throw NativeOAuthError.tokenStorageFailed
        }
        return NativeOAuthLoginResult(tokens: finalTokens, ticket: ticket, previousTokens: previousTokens)
    }

    func cancel() {
        server?.stop()
    }

    /// Signs in with Hermes' session token (issue 2442): a ticket minted
    /// with it proves Hermes takes it, then it is kept as this dashboard's
    /// sign-in the way a native sign-in's tokens are. A token Hermes refuses
    /// throws `DashboardTicketBridgeError.signInRequired` and keeps nothing.
    static func signIn(
        sessionToken: String,
        baseURL: String,
        cloudflareAccess: CloudflareAccessCredentials?,
        dashboardID: UUID
    ) async throws -> NativeOAuthLoginResult {
        let client = NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: cloudflareAccess)
        let ticket = try await client.mintTicket(accessToken: sessionToken, asSessionToken: true)
        return try await keep(NativeOAuthTokenSet.sessionToken(sessionToken), ticket: ticket, dashboardID: dashboardID)
    }

    /// Signs in to one of this account's Hermes Cloud agents: the portal
    /// mints the agent's grant (HermesCloudPortal.agentGrant), a ticket
    /// minted with it proves the dashboard takes it, then it is kept as this
    /// dashboard's sign-in. An agent asleep wakes for that first ticket, so
    /// it gets a minute.
    static func signIn(
        cloudAgent: String,
        baseURL: String,
        cloudflareAccess: CloudflareAccessCredentials?,
        dashboardID: UUID
    ) async throws -> NativeOAuthLoginResult {
        let tokens = try await HermesCloudPortal.shared.agentGrant(agent: cloudAgent, dashboardURL: baseURL)
        let client = NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: cloudflareAccess)
        let ticket = try await client.mintTicket(accessToken: tokens.accessToken, timeoutMilliseconds: 60_000)
        return try await keep(tokens, ticket: ticket, dashboardID: dashboardID)
    }

    /// Keeps a sign-in Hermes just took as this dashboard's, unless it was
    /// cancelled meanwhile.
    private static func keep(
        _ tokens: NativeOAuthTokenSet,
        ticket: String,
        dashboardID: UUID
    ) async throws -> NativeOAuthLoginResult {
        // A sign-in cancelled while Hermes checked the token keeps nothing.
        try await NativeOAuthSession.awaitInFlightRefreshes(dashboardID: dashboardID)
        try Task.checkCancellation()
        let previousTokens = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        KeychainHelper.saveNativeOAuthTokens(tokens, dashboardID: dashboardID)
        guard KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) == tokens else {
            if let previousTokens {
                NativeOAuthSession.restoreSupersededGrant(previousTokens, dashboardID: dashboardID)
            } else {
                KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
            }
            throw NativeOAuthError.tokenStorageFailed
        }
        return NativeOAuthLoginResult(tokens: tokens, ticket: ticket, previousTokens: previousTokens)
    }
}

/// Whether the native sign-in browser starts private (ephemeral) each time.
/// A remembered identity-provider session can show only a re-authentication
/// page (Pocket ID offers just the passkey there); a private page shows the
/// full sign-in page, with a login code for example.
enum NativeOAuthBrowserPreference {
    static let privateSignInKey = "conduit.nativeOAuth.privateSignIn"

    static var privateSignIn: Bool {
        UserDefaults.standard.bool(forKey: privateSignInKey)
    }
}

struct NativeOAuthSignInSheet: View {
    let baseURL: String
    let cloudflareAccess: CloudflareAccessCredentials?
    let provider: String?
    let dashboardID: UUID
    let onSuccess: (NativeOAuthLoginResult) -> Void
    let onError: (Error) -> Void
    /// Hermes' session token a computer sent, for the session token's form.
    var sessionToken: String? = nil
    /// Whether to reuse an already-valid Keychain grant before opening the
    /// interactive system browser. False for explicit Settings › Connection
    /// Setup › "Sign In Again" so the user always gets a fresh browser sign-in.
    var reuseExistingGrant: Bool = true
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NativeOAuthLoginModel()
    /// Whether Hermes takes its session token, asked only for a server with
    /// an `Authorization` extra header; nil until it answers.
    @State private var offersSessionToken: Bool? = nil
    /// The Hermes Cloud agent the portal lists at this address, once asked
    /// (only while signed in to Hermes Cloud); nil inside: none.
    @State private var cloudAgent: String?? = nil

    private enum Step: Equatable { case checkingCloud, cloud(String), checking, sessionToken, browser }

    /// The session token's form when that is the sign-in discovery found, or
    /// when a proxy in front of this server needs the `Authorization` header
    /// a native sign-in would send its own in and Hermes takes the token
    /// instead (issue 2442). Every other sign-in opens the browser at once,
    /// as before.
    private var step: Step {
        if provider == NativeOAuthTokenSet.sessionTokenProvider { return .sessionToken }
        // One of this account's Hermes Cloud agents: the portal mints its
        // grant, with no browser.
        if HermesCloudPortal.shared.signedIn {
            guard let checked = cloudAgent else { return .checkingCloud }
            if let agent = checked { return .cloud(agent) }
        }
        guard CustomHeaderStore.shared.sendsAuthorization(toServerURL: baseURL) else { return .browser }
        switch offersSessionToken {
        case nil: return .checking
        case true?: return .sessionToken
        case false?: return .browser
        }
    }

    var body: some View {
        switch step {
        case .checkingCloud:
            progress(AppLocalization.string("Checking how this server signs in", table: .connection))
                .task {
                    cloudAgent = .some(await HermesCloudPortal.shared.agentListed(at: baseURL))
                }
        case .cloud(let agent):
            progress(AppLocalization.string("Signing in with Hermes Cloud…", table: .connection))
                .task {
                    do {
                        let result = try await NativeOAuthLoginModel.signIn(
                            cloudAgent: agent,
                            baseURL: baseURL,
                            cloudflareAccess: cloudflareAccess,
                            dashboardID: dashboardID
                        )
                        guard !Task.isCancelled else { return }
                        onSuccess(result)
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        onError(error)
                    }
                    dismiss()
                }
        case .checking:
            NavigationStack {
                ProgressView()
                    .accessibilityLabel(AppLocalization.string("Checking how this server signs in", table: .connection))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLocalization.string("Cancel")) { dismiss() }
                        }
                    }
            }
            .task {
                // A status that can't be read leaves the browser sign-in.
                let client = NativeAuthClient(baseURL: baseURL, cloudflareAccess: cloudflareAccess)
                offersSessionToken = (try? await client.supportsSessionToken()) ?? false
            }
        case .sessionToken:
            SessionTokenSignInForm(
                baseURL: baseURL,
                cloudflareAccess: cloudflareAccess,
                dashboardID: dashboardID,
                onSuccess: { result in
                    onSuccess(result)
                    dismiss()
                },
                onError: { error in
                    onError(error)
                    dismiss()
                },
                onCancel: { dismiss() },
                initialToken: sessionToken
            )
        case .browser:
            browserSignIn
        }
    }

    private func progress(_ label: String) -> some View {
        NavigationStack {
            ProgressView()
                .accessibilityLabel(label)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Cancel")) { dismiss() }
                    }
                }
        }
    }

    private var browserSignIn: some View {
        // Keep one representable alive while authorizeURL changes and the
        // browser covers this sheet. Visibility changes are not OAuth cancellation.
        WebAuthenticationView(
            url: model.authorizeURL,
            privateSignIn: NativeOAuthBrowserPreference.privateSignIn,
            operation: {
                try await model.run(
                    baseURL: baseURL,
                    cloudflareAccess: cloudflareAccess,
                    provider: provider,
                    dashboardID: dashboardID,
                    reuseExistingGrant: reuseExistingGrant
                )
            },
            onSuccess: { result in
                onSuccess(result)
                dismiss()
            },
            onError: { error in
                onError(error)
                dismiss()
            },
            onCancel: { dismiss() }
        )
        .ignoresSafeArea()
    }
}

/// Where Hermes' session token is typed (issue 2442). A token Hermes refuses
/// is said here and can be corrected; any other failure ends the sign-in
/// the way a native sign-in's does.
struct SessionTokenSignInForm: View {
    let baseURL: String
    let cloudflareAccess: CloudflareAccessCredentials?
    let dashboardID: UUID
    let onSuccess: (NativeOAuthLoginResult) -> Void
    let onError: (Error) -> Void
    let onCancel: () -> Void
    /// A token a computer sent: the form starts with it, and still waits for Sign In.
    var initialToken: String? = nil
    @State private var token = ""
    @State private var isWorking = false
    @State private var problem: String?
    /// The sign-in in flight. Cancelled when the form is cancelled or goes
    /// away, so an abandoned sign-in neither connects nor reports a failure.
    @State private var signInTask: Task<Void, Never>?

    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What a refused token says. Behind a proxy that checks
    /// `Authorization`, the proxy may be what refused it: its 401 reads the
    /// same as Hermes' (issue 2481).
    nonisolated static func refusalProblem(behindProxy: Bool) -> String {
        behindProxy
            ? AppLocalization.string("Hermes, or the proxy in front of it, refused this. Check the token, and the Authorization header in Extra headers.", table: .connection)
            : AppLocalization.string("Hermes didn’t accept this token. Check it and try again.", table: .connection)
    }

    /// A sign-in Hermes answered: the result to connect with, or nil when
    /// the form was cancelled meanwhile. Then the grant the token replaced
    /// goes back into Keychain (none: the slot is emptied), as a sign-in
    /// that never happened, and nothing connects or fails.
    @discardableResult
    static func keep(_ result: NativeOAuthLoginResult, cancelled: Bool, dashboardID: UUID) -> NativeOAuthLoginResult? {
        guard cancelled else { return result }
        guard KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID) == result.tokens else {
            return nil
        }
        if let previous = result.previousTokens {
            if !NativeOAuthSession.restoreSupersededGrant(previous, dashboardID: dashboardID) {
                // The new token stays in the slot; the next connect signs in
                // with it rather than the one it replaced (#2628's review).
                nativeOAuthLogger.error("Session token sign-in cancelled: the previous grant couldn't be put back")
            }
        } else {
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        }
        return nil
    }

    /// What can't go in a header value, or nil.
    nonisolated static func problem(with token: String) -> String? {
        guard token.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else {
            return AppLocalization.string("Enter the token exactly as it is set on the Hermes host, with no spaces or line breaks.", table: .connection)
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(AppLocalization.string("Session token", table: .connection), text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("session-token.field")
                } footer: {
                    Text(AppLocalization.string("The session token this Hermes was set up with (HERMES_DASHBOARD_SESSION_TOKEN). Conduit keeps it in Keychain and sends it only to this server.", table: .connection))
                }
                if let problem {
                    Section {
                        Text(problem)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("session-token.problem")
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Session token", table: .connection))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) {
                        signInTask?.cancel()
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        // Hermes is checking the token.
                        ProgressView()
                            .accessibilityLabel(AppLocalization.string("Checking the token", table: .connection))
                    } else {
                        Button(AppLocalization.string("Sign In")) {
                            // One sign-in at a time: a second tap before the
                            // first one marks itself working goes nowhere.
                            guard signInTask == nil else { return }
                            signInTask = Task {
                                await signIn()
                                signInTask = nil
                            }
                        }
                        .disabled(trimmedToken.isEmpty)
                        .accessibilityIdentifier("session-token.sign-in")
                    }
                }
            }
        }
        .onAppear {
            if token.isEmpty, let initialToken { token = initialToken }
        }
        .onDisappear { signInTask?.cancel() }
    }

    private func signIn() async {
        let sessionToken = trimmedToken
        guard !sessionToken.isEmpty, !isWorking else { return }
        if let invalid = Self.problem(with: sessionToken) {
            problem = invalid
            return
        }
        problem = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await NativeOAuthLoginModel.signIn(
                sessionToken: sessionToken,
                baseURL: baseURL,
                cloudflareAccess: cloudflareAccess,
                dashboardID: dashboardID
            )
            guard let kept = Self.keep(result, cancelled: Task.isCancelled, dashboardID: dashboardID) else { return }
            onSuccess(kept)
        } catch DashboardTicketBridgeError.signInRequired {
            guard !Task.isCancelled else { return }
            problem = Self.refusalProblem(behindProxy: CustomHeaderStore.shared.sendsAuthorization(toServerURL: baseURL))
        } catch {
            guard !Task.isCancelled else { return }
            onError(error)
        }
    }
}

/// Owns the operation until the representable is actually dismantled, not
/// merely covered by the browser or its password UI.
/// Generic over what the operation returns: a dashboard's sign-in or the
/// Hermes Cloud portal's (HermesCloudPortal).
@MainActor
final class WebAuthenticationTask<Output> {
    private var task: Task<Void, Never>?
    private var started = false
    private var cancelled = false

    func start(
        operation: @escaping @MainActor () async throws -> Output,
        onSuccess: @escaping @MainActor (Output) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) {
        guard !started, !cancelled else { return }
        started = true
        task = Task { [weak self] in
            do {
                let result = try await operation()
                guard !Task.isCancelled, self?.cancelled == false else { return }
                onSuccess(result)
            } catch is CancellationError {
                nativeOAuthLogger.notice("OAuth stage: cancelled")
            } catch {
                guard !Task.isCancelled, self?.cancelled == false else { return }
                onError(error)
            }
            self?.task = nil
        }
    }

    func cancel() {
        cancelled = true
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

typealias NativeOAuthPresentationTask = WebAuthenticationTask<NativeOAuthLoginResult>

/// The system browser for a loopback sign-in: a dashboard's (Hermes'
/// brokered sign-in) or the Hermes Cloud portal's.
struct WebAuthenticationView<Output>: UIViewControllerRepresentable {
    let url: URL?
    let privateSignIn: Bool
    let operation: @MainActor () async throws -> Output
    let onSuccess: @MainActor (Output) -> Void
    let onError: @MainActor (Error) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> WebAuthenticationTask<Output> {
        WebAuthenticationTask<Output>()
    }

    func makeUIViewController(context: Context) -> WebAuthenticationPresenterViewController {
        let controller = WebAuthenticationPresenterViewController(privateSignIn: privateSignIn, onCancel: {
            nativeOAuthLogger.notice("OAuth stage: user cancelled browser")
            context.coordinator.cancel()
            onCancel()
        }, onFailure: { error in
            context.coordinator.cancel()
            onError(error)
        })
        context.coordinator.start(operation: operation, onSuccess: onSuccess, onError: onError)
        return controller
    }

    func updateUIViewController(_ controller: WebAuthenticationPresenterViewController, context: Context) {
        controller.setAuthorizeURL(url)
    }

    static func dismantleUIViewController(
        _ controller: WebAuthenticationPresenterViewController,
        coordinator: WebAuthenticationTask<Output>
    ) {
        nativeOAuthLogger.notice("OAuth stage: sign-in view removed")
        coordinator.cancel()
        controller.closeBrowser()
    }
}

/// Shows the authorize URL in an ASWebAuthenticationSession. By default it
/// is not ephemeral, so it keeps the identity provider's session (shared
/// with Safari where iOS allows) and its passkeys work, unlike the
/// sign-in WebView; NativeOAuthBrowserPreference.privateSignIn makes it
/// ephemeral for a fresh page with every sign-in method. Hermes only
/// accepts a loopback redirect, so the code still arrives through NativeOAuthLoopbackServer;
/// the session's callback scheme never matches, and Conduit closes the
/// browser itself once the callback arrives or the sign-in sheet goes away.
final class WebAuthenticationPresenterViewController: UIViewController,
    ASWebAuthenticationPresentationContextProviding {
    /// A scheme Hermes never redirects to, so the session only finishes
    /// when the user cancels or Conduit closes it.
    static let unusedCallbackScheme = "conduit-native-oauth-loopback"

    private var url: URL?
    private let privateSignIn: Bool
    private let onCancel: () -> Void
    private let onFailure: (Error) -> Void
    private var session: ASWebAuthenticationSession?
    /// Set once the browser has closed for any reason (Conduit closed
    /// it, the user cancelled, or it failed), so a late update or
    /// appearance never opens a second one.
    private var ended = false

    init(privateSignIn: Bool, onCancel: @escaping () -> Void, onFailure: @escaping (Error) -> Void) {
        self.privateSignIn = privateSignIn
        self.onCancel = onCancel
        self.onFailure = onFailure
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        spinner.startAnimating()
    }

    func setAuthorizeURL(_ url: URL?) {
        guard let url else {
            // The model clears the URL once the loopback callback has
            // arrived: the browser is no longer needed.
            if self.url != nil { closeBrowser() }
            return
        }
        self.url = url
        startSessionIfReady()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startSessionIfReady()
    }

    func closeBrowser() {
        ended = true
        guard let session else { return }
        session.cancel()
        self.session = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        view.window ?? ASPresentationAnchor()
    }

    private func startSessionIfReady() {
        guard let url, viewIfLoaded?.window != nil, session == nil, !ended else { return }
        let session = ASWebAuthenticationSession(
            url: url,
            callbackURLScheme: Self.unusedCallbackScheme
        ) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                self.ended = true
                self.session = nil
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    self.onCancel()
                } else if let error {
                    nativeOAuthLogger.error("OAuth stage: browser session failed: \(LogRedaction.message(error), privacy: .public)")
                    self.onFailure(NativeOAuthError.browserFailed)
                } else {
                    // Hermes never redirects to the session's callback
                    // scheme, so an end without an error is the page
                    // going away: treat it as the user closing it.
                    self.onCancel()
                }
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = privateSignIn
        self.session = session
        if session.start() {
            nativeOAuthLogger.notice("OAuth stage: browser session presented")
        } else {
            nativeOAuthLogger.error("OAuth stage: browser session did not start")
            ended = true
            self.session = nil
            // This can run inside SwiftUI's update pass (setAuthorizeURL),
            // so report it on the next turn, as the completion does.
            DispatchQueue.main.async { [onFailure] in
                onFailure(NativeOAuthError.browserFailed)
            }
        }
    }
}
