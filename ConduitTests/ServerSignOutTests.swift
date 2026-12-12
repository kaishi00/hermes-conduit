//
//  ServerSignOutTests.swift
//  ConduitTests
//
//  Sign Out and Remove Dashboard end the sign-in on the Hermes server (#889):
//  the refresh token goes to Hermes' POST /auth/logout as its session cookie,
//  stays in a "revoke pending" record until Hermes answers, and is retried
//  until then or until it is past its lifetime. Synthetic hosts only.
//

import Foundation
import UIKit
import XCTest
@testable import Conduit

@MainActor
final class ServerSignOutTests: XCTestCase {
    private let baseURL = "https://hermes.example.test"

    private func grant(refresh: String = "refresh-native") -> NativeOAuthTokenSet {
        NativeOAuthTokenSet(accessToken: "access", refreshToken: refresh, expiresAt: 4_000_000_000, provider: "self-hosted", userID: "user")
    }

    private func cookie(_ name: String, _ value: String, domain: String = "hermes.example.test") -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
    }

    // MARK: - Which tokens

    func testTheNativeGrantAndTheCookieSessionAreBothRevokedOnce() {
        let tokens = ServerSignOut.refreshTokens(
            native: grant(),
            cookies: [
                cookie("__Host-hermes_session_rt", "refresh-cookie"),
                cookie("hermes_session_rt", "refresh-native"), // the same token again
                cookie("hermes_session_at", "access-cookie"),
                cookie("hermes_session_rt", "someone-elses", domain: "other.example.test"),
            ],
            baseURL: baseURL
        )
        XCTAssertEqual(tokens, ["refresh-native", "refresh-cookie"])
    }

    func testNoSignInHasNothingToRevoke() {
        XCTAssertEqual(ServerSignOut.refreshTokens(native: nil, cookies: [], baseURL: baseURL), [])
    }

    func testATokenThatCannotTravelAsACookieIsNotSent() {
        XCTAssertFalse(ServerSignOut.isSendable("a;b"))
        XCTAssertFalse(ServerSignOut.isSendable("a b"))
        XCTAssertFalse(ServerSignOut.isSendable(""))
        XCTAssertTrue(ServerSignOut.isSendable("1//0gAbc-_.~+/="))
    }

    // MARK: - The request

    func testTheRequestIsHermesLogoutWithTheRefreshCookie() throws {
        let headers = CustomHeaderStore(load: { [:] }, persist: { _ in })
        let request = try XCTUnwrap(ServerSignOut.request(
            baseURL: "\(baseURL)/hermes/",
            refreshToken: "refresh-native",
            cloudflare: CloudflareAccessCredentials(clientID: "id", clientSecret: "secret"),
            headers: headers
        ))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "\(baseURL)/hermes/auth/logout")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Cookie"),
            "__Secure-hermes_session_rt=refresh-native; hermes_session_rt=refresh-native"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Id"), "id")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "The access token is already gone")
    }

    func testRequestUsesHostPrefixAtRootSecureBehindPathBareOverHTTPAndPreservesGatewayCookies() throws {
        let headers = CustomHeaderStore(load: { [:] }, persist: { _ in })

        let httpsRoot = try XCTUnwrap(ServerSignOut.request(
            baseURL: "\(baseURL)/",
            refreshToken: "rt-root",
            accessToken: "at-root",
            cloudflare: nil,
            headers: headers
        ))
        XCTAssertEqual(
            httpsRoot.value(forHTTPHeaderField: "Cookie"),
            "__Host-hermes_session_rt=rt-root; hermes_session_rt=rt-root; __Host-hermes_session_at=at-root; hermes_session_at=at-root"
        )

        let httpsPrefixed = try XCTUnwrap(ServerSignOut.request(
            baseURL: "\(baseURL)/hermes/",
            refreshToken: "rt-path",
            accessToken: "at-path",
            cloudflare: nil,
            headers: headers
        ))
        XCTAssertEqual(
            httpsPrefixed.value(forHTTPHeaderField: "Cookie"),
            "__Secure-hermes_session_rt=rt-path; hermes_session_rt=rt-path; __Secure-hermes_session_at=at-path; hermes_session_at=at-path"
        )

        let plainHTTP = try XCTUnwrap(ServerSignOut.request(
            baseURL: "http://127.0.0.1:9119",
            refreshToken: "rt-http",
            accessToken: "at-http",
            cloudflare: nil,
            headers: headers
        ))
        XCTAssertEqual(
            plainHTTP.value(forHTTPHeaderField: "Cookie"),
            "hermes_session_rt=rt-http; hermes_session_at=at-http"
        )

        let webappCookie = try XCTUnwrap(ServerSignOut.request(
            baseURL: baseURL,
            refreshToken: "rt-gw",
            cookieName: "__Host-hermes_session_rt_gw42",
            accessToken: "at-gw",
            accessCookieName: "__Host-hermes_session_at_gw42",
            cloudflare: nil,
            headers: headers
        ))
        XCTAssertEqual(
            webappCookie.value(forHTTPHeaderField: "Cookie"),
            "__Host-hermes_session_rt_gw42=rt-gw; __Host-hermes_session_at_gw42=at-gw"
        )
    }

    func testCredentialsPreserveGatewayCookieNamesAccessCookiesAndGrantModeHandles() {
        let hfrGrant = NativeOAuthTokenSet(
            accessToken: "hna1.access",
            refreshToken: "hfr1.sealed.mac",
            expiresAt: 4_000_000_000,
            provider: "nous",
            userID: "u1"
        )
        let credentials = ServerSignOut.credentials(
            native: hfrGrant,
            cookies: [
                cookie("__Host-hermes_session_rt_gw1", "rt-gw1"),
                cookie("__Host-hermes_session_at_gw1", "at-gw1"),
                cookie("__Secure-hermes_session_rt_gw2", "rt-gw2"),
                cookie("__Secure-hermes_session_at_gw2", "at-gw2"),
                cookie("hermes_session_rt_", "bad-empty-suffix"),
                cookie("hermes_session_rt_gw1", "rt-other-host", domain: "other.example.test"),
            ],
            baseURL: baseURL
        )
        XCTAssertEqual(credentials, [
            ServerSignOut.Credential(
                refreshToken: "hfr1.sealed.mac",
                cookieName: nil,
                accessToken: "hna1.access",
                accessCookieName: nil,
                isNativeGrant: true
            ),
            ServerSignOut.Credential(
                refreshToken: "rt-gw1",
                cookieName: "__Host-hermes_session_rt_gw1",
                accessToken: "at-gw1",
                accessCookieName: "__Host-hermes_session_at_gw1",
                isNativeGrant: false
            ),
            ServerSignOut.Credential(
                refreshToken: "rt-gw2",
                cookieName: "__Secure-hermes_session_rt_gw2",
                accessToken: "at-gw2",
                accessCookieName: "__Secure-hermes_session_at_gw2",
                isNativeGrant: false
            ),
        ])

        // Deployment session tokens have no refresh token and emit nothing.
        XCTAssertEqual(
            ServerSignOut.credentials(native: .sessionToken("secret"), cookies: [], baseURL: baseURL),
            []
        )
    }

    func testCookiePrefixAndSecureTransportGuardsInCredentialsAndRequest() throws {
        // 1. Over plain HTTP, Secure cookies and __Host-/__Secure- prefixed
        // cookies are rejected by credentials(...).
        let secureCookie = HTTPCookie(properties: [
            .name: "hermes_session_rt",
            .value: "rt-secure-only",
            .domain: "127.0.0.1",
            .path: "/",
            .secure: "TRUE",
        ])!
        let httpCredentials = ServerSignOut.credentials(
            native: nil,
            cookies: [
                secureCookie,
                cookie("__Host-hermes_session_rt", "rt-host-on-http", domain: "127.0.0.1"),
                cookie("__Secure-hermes_session_rt", "rt-secure-prefix-on-http", domain: "127.0.0.1"),
                cookie("hermes_session_rt", "rt-plain-http", domain: "127.0.0.1"),
            ],
            baseURL: "http://127.0.0.1:9119"
        )
        XCTAssertEqual(httpCredentials.map(\.refreshToken), ["rt-plain-http"])

        // 2. Over HTTPS, __Host- cookies require an exact host-only match
        // (never a leading-dot or parent-domain match).
        let subdomainCredentials = ServerSignOut.credentials(
            native: nil,
            cookies: [
                cookie("__Host-hermes_session_rt", "rt-parent-domain", domain: ".example.test"),
                cookie("__Host-hermes_session_rt", "rt-leading-dot-same", domain: ".hermes.example.test"),
                cookie("__Secure-hermes_session_rt", "rt-secure-parent", domain: ".example.test"),
                cookie("__Host-hermes_session_rt_gw1", "rt-exact-host", domain: "hermes.example.test"),
            ],
            baseURL: baseURL
        )
        XCTAssertEqual(subdomainCredentials.map(\.refreshToken), ["rt-exact-host", "rt-secure-parent"])

        // 3. request(...) never emits __Host- or __Secure- prefixes over HTTP.
        let headers = CustomHeaderStore(load: { [:] }, persist: { _ in })
        let stripped = try XCTUnwrap(ServerSignOut.request(
            baseURL: "http://127.0.0.1:9119",
            refreshToken: "rt-http",
            cookieName: "__Host-hermes_session_rt_gw1",
            accessToken: "at-http",
            accessCookieName: "__Secure-hermes_session_at_gw1",
            cloudflare: nil,
            headers: headers
        ))
        XCTAssertEqual(
            stripped.value(forHTTPHeaderField: "Cookie"),
            "hermes_session_rt_gw1=rt-http; hermes_session_at_gw1=at-http"
        )
    }

    // MARK: - Hermes' answer

    func testHermesRedirectToItsOwnSignInPageEndsIt() throws {
        let url = try XCTUnwrap(URL(string: "\(baseURL)/hermes/auth/logout"))
        XCTAssertEqual(ServerSignOut.outcome(status: 302, location: "/hermes/login", requestURL: url), .ended)
        XCTAssertEqual(ServerSignOut.outcome(status: 302, location: "\(baseURL)/hermes/login", requestURL: url), .ended)
        XCTAssertEqual(ServerSignOut.outcome(status: 200, location: nil, requestURL: url), .ended)
        XCTAssertEqual(ServerSignOut.outcome(status: 404, location: nil, requestURL: url), .ended, "No logout route: nothing more to do")
    }

    func testAnAuthEdgeOrAServerErrorIsTriedAgain() throws {
        let url = try XCTUnwrap(URL(string: "\(baseURL)/auth/logout"))
        XCTAssertEqual(ServerSignOut.outcome(status: 302, location: "https://sso.example.test/authorize", requestURL: url), .retryLater)
        XCTAssertEqual(ServerSignOut.outcome(status: 302, location: "/oauth2/start?rd=%2F", requestURL: url), .retryLater)
        XCTAssertEqual(ServerSignOut.outcome(status: 302, location: nil, requestURL: url), .retryLater)
        XCTAssertEqual(ServerSignOut.outcome(status: 403, location: nil, requestURL: url), .retryLater)
        XCTAssertEqual(ServerSignOut.outcome(status: 503, location: nil, requestURL: url), .retryLater)
    }

    // MARK: - The queue

    private final class Harness {
        var stored: [PendingServerSignOut] = []
        var sent: [URLRequest] = []
        var answer: (status: Int, location: String?)? = (302, "/login")
        var now = Date(timeIntervalSince1970: 2_000_000_000)
    }

    private func makeQueue(_ harness: Harness) -> ServerSignOutQueue {
        ServerSignOutQueue(
            send: { request in
                harness.sent.append(request)
                return harness.answer
            },
            now: { harness.now },
            load: { harness.stored },
            save: { harness.stored = $0 }
        )
    }

    func testSignOutSendsAndForgetsTheTokenOnceHermesAnswers() async {
        let harness = Harness()
        let queue = makeQueue(harness)

        queue.signOut(dashboardID: UUID(), baseURL: baseURL, credentials: [ServerSignOut.Credential(refreshToken: "refresh-native")], cloudflare: nil)
        await queue.retryPending().value

        XCTAssertEqual(harness.sent.count, 1)
        XCTAssertEqual(
            harness.sent.first?.value(forHTTPHeaderField: "Cookie"),
            "__Host-hermes_session_rt=refresh-native; hermes_session_rt=refresh-native"
        )
        XCTAssertTrue(harness.stored.isEmpty, "Revoked: nothing kept")
    }

    func testOfflineKeepsTheTokenPendingAndALaterTryEndsIt() async {
        let harness = Harness()
        harness.answer = nil
        let queue = makeQueue(harness)

        queue.signOut(dashboardID: UUID(), baseURL: baseURL, credentials: [ServerSignOut.Credential(refreshToken: "refresh-native")], cloudflare: nil)
        await queue.retryPending().value
        XCTAssertEqual(harness.stored.map(\.refreshToken), ["refresh-native"], "Kept, marked pending")

        harness.answer = (302, "/login")
        await queue.retryPending().value
        XCTAssertEqual(harness.sent.count, 2)
        XCTAssertTrue(harness.stored.isEmpty)
    }

    func testAnOfflineTryKeepsTheHeadersBuiltAtSignOut() async {
        let harness = Harness()
        harness.answer = nil
        let queue = makeQueue(harness)

        queue.signOut(
            dashboardID: UUID(),
            baseURL: baseURL,
            credentials: [ServerSignOut.Credential(refreshToken: "refresh-native")],
            cloudflare: CloudflareAccessCredentials(clientID: "id", clientSecret: "secret")
        )
        await queue.retryPending().value
        harness.answer = (302, "/login")
        await queue.retryPending().value

        XCTAssertEqual(harness.sent.map { $0.value(forHTTPHeaderField: "CF-Access-Client-Id") }, ["id", "id"])
        XCTAssertTrue(harness.stored.isEmpty)
    }

    func testAnEdgeThatKeepsTurningTheRequestAwayIsGivenUpOn() async {
        let harness = Harness()
        harness.answer = (403, nil)
        let queue = makeQueue(harness)

        queue.signOut(dashboardID: UUID(), baseURL: baseURL, credentials: [ServerSignOut.Credential(refreshToken: "refresh-native")], cloudflare: nil)
        await queue.retryPending().value
        XCTAssertEqual(harness.stored.first?.refusals, 1)

        for _ in 1..<ServerSignOut.maximumRefusals {
            await queue.retryPending().value
        }
        XCTAssertEqual(harness.sent.count, ServerSignOut.maximumRefusals)
        XCTAssertTrue(harness.stored.isEmpty, "The edge won't pass it")
    }

    func testAServerErrorIsNotCountedAsARefusal() async {
        let harness = Harness()
        harness.answer = (503, nil)
        let queue = makeQueue(harness)

        queue.signOut(dashboardID: UUID(), baseURL: baseURL, credentials: [ServerSignOut.Credential(refreshToken: "refresh-native")], cloudflare: nil)
        await queue.retryPending().value

        XCTAssertEqual(harness.stored.first?.refusals, 0)
    }

    func testATokenPastItsLifetimeIsDroppedWithoutSending() async {
        let harness = Harness()
        harness.stored = [PendingServerSignOut(
            id: UUID(), dashboardID: UUID(), baseURL: baseURL, refreshToken: "old",
            signedOutAt: harness.now.addingTimeInterval(-ServerSignOut.pendingLifetime - 1)
        )]
        let queue = makeQueue(harness)

        await queue.retryPending().value

        XCTAssertTrue(harness.sent.isEmpty)
        XCTAssertTrue(harness.stored.isEmpty)
    }

    func testPendingRecordsSurviveInTheKeychain() {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        defer { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let entry = PendingServerSignOut(id: UUID(), dashboardID: UUID(), baseURL: baseURL, refreshToken: "r", signedOutAt: Date(timeIntervalSince1970: 1))

        KeychainHelper.savePendingServerSignOuts([entry])
        XCTAssertEqual(KeychainHelper.loadPendingServerSignOuts(), [entry])
        KeychainHelper.savePendingServerSignOuts([])
        XCTAssertEqual(KeychainHelper.loadPendingServerSignOuts(), [])
    }

    func testPendingServerSignOutDecodesLegacyJSONWithoutNewFields() throws {
        let id = UUID()
        let dashboardID = UUID()
        let json = """
        {"id":"\(id.uuidString)","dashboardID":"\(dashboardID.uuidString)","baseURL":"\(baseURL)","refreshToken":"rt-old","signedOutAt":1,"refusals":2}
        """
        let decoded = try JSONDecoder().decode(PendingServerSignOut.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.dashboardID, dashboardID)
        XCTAssertEqual(decoded.refreshToken, "rt-old")
        XCTAssertEqual(decoded.refusals, 2)
        XCTAssertNil(decoded.cookieName)
        XCTAssertNil(decoded.accessToken)
        XCTAssertNil(decoded.accessCookieName)
        XCTAssertFalse(decoded.isNativeGrant)
        XCTAssertFalse(decoded.skippedNativeRevoke)
    }

    func testFarmGrantHandleCallsNativeRevokeFirstAndEndsOn200Or204() async throws {
        for status in [200, 204] {
            let harness = Harness()
            harness.answer = (status, nil)
            let queue = makeQueue(harness)

            queue.signOut(
                dashboardID: UUID(),
                baseURL: baseURL,
                credentials: [ServerSignOut.Credential(
                    refreshToken: "hfr1.sealed.mac",
                    accessToken: "hna1.access",
                    isNativeGrant: true
                )],
                cloudflare: CloudflareAccessCredentials(clientID: "cf-id", clientSecret: "cf-secret")
            )
            await queue.retryPending().value

            XCTAssertEqual(harness.sent.count, 1, "status \(status) must end without calling /auth/logout")
            let sent = try XCTUnwrap(harness.sent.first)
            XCTAssertEqual(sent.httpMethod, "POST")
            XCTAssertEqual(sent.url?.absoluteString, "\(baseURL)/auth/native/revoke")
            XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(sent.value(forHTTPHeaderField: "CF-Access-Client-Id"), "cf-id")
            let body = try JSONSerialization.jsonObject(with: try XCTUnwrap(sent.httpBody)) as? [String: String]
            XCTAssertEqual(body, ["refresh_token": "hfr1.sealed.mac"])
            XCTAssertTrue(harness.stored.isEmpty, "status \(status) marks grant revoked")
        }
    }

    func testNativeRevoke401KeepsRecordPendingAndPreservesPreparedRequests() async throws {
        // A 401 on POST /auth/native/revoke may come from a Cloudflare/auth proxy
        // in front of Hermes rather than Farm itself. Treat it as a refusal retry
        // (matching /auth/logout) while keeping both prepared authenticated
        // nativeRevoke and logout requests intact.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        defer { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }

        let harness = Harness()
        var responses: [(status: Int, location: String?)?] = [
            (401, nil),      // Drain 1: proxy/auth 401 -> retryLater + refusal
            (404, nil),      // Drain 2: retried /auth/native/revoke with CF headers -> fallback to logout
            (302, "/login"), // Drain 2: prepared /auth/logout with CF headers -> ended
        ]
        let queue = ServerSignOutQueue(
            send: { request in
                harness.sent.append(request)
                return responses.isEmpty ? nil : responses.removeFirst()
            },
            now: { harness.now },
            load: { harness.stored },
            save: { harness.stored = $0 }
        )

        queue.signOut(
            dashboardID: UUID(),
            baseURL: baseURL,
            credentials: [ServerSignOut.Credential(
                refreshToken: "hfr1.sealed.mac",
                accessToken: "hna1.access",
                isNativeGrant: true
            )],
            cloudflare: CloudflareAccessCredentials(clientID: "cf-id", clientSecret: "cf-secret")
        )
        await queue.retryPending().value

        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            ["\(baseURL)/auth/native/revoke"],
            "401 on /auth/native/revoke must not abandon revocation or fall back to /auth/logout"
        )
        XCTAssertEqual(harness.stored.count, 1)
        XCTAssertEqual(harness.stored.first?.refusals, 1)

        await queue.retryPending().value
        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            [
                "\(baseURL)/auth/native/revoke",
                "\(baseURL)/auth/native/revoke",
                "\(baseURL)/auth/logout",
            ]
        )
        for (index, request) in harness.sent.enumerated() {
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "CF-Access-Client-Id"),
                "cf-id",
                "Request \(index) must keep CF-Access-Client-Id after a 401 refusal"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "CF-Access-Client-Secret"),
                "cf-secret",
                "Request \(index) must keep CF-Access-Client-Secret after a 401 refusal"
            )
        }
        XCTAssertTrue(harness.stored.isEmpty)
    }

    func testFarmGrantHandleFallsBackToLogoutOnlyOn404Or405() async throws {
        for fallbackStatus in [404, 405] {
            let harness = Harness()
            var responses: [(status: Int, location: String?)] = [
                (fallbackStatus, nil),
                (302, "/login"),
            ]
            let queue = ServerSignOutQueue(
                send: { request in
                    harness.sent.append(request)
                    return responses.isEmpty ? nil : responses.removeFirst()
                },
                now: { harness.now },
                load: { harness.stored },
                save: { harness.stored = $0 }
            )

            queue.signOut(
                dashboardID: UUID(),
                baseURL: baseURL,
                credentials: [ServerSignOut.Credential(
                    refreshToken: "hfr1.sealed.mac",
                    accessToken: "hna1.access",
                    isNativeGrant: true
                )],
                cloudflare: nil
            )
            await queue.retryPending().value

            XCTAssertEqual(
                harness.sent.map(\.url?.absoluteString),
                ["\(baseURL)/auth/native/revoke", "\(baseURL)/auth/logout"],
                "status \(fallbackStatus) must fall back to /auth/logout"
            )
            XCTAssertTrue(harness.stored.isEmpty)
        }

        // 503 or 403 must NOT fall back to /auth/logout.
        for noFallbackStatus in [503, 403] {
            let harness = Harness()
            harness.answer = (noFallbackStatus, nil)
            let queue = makeQueue(harness)

            queue.signOut(
                dashboardID: UUID(),
                baseURL: baseURL,
                credentials: [ServerSignOut.Credential(refreshToken: "hfr1.sealed.mac", isNativeGrant: true)],
                cloudflare: nil
            )
            await queue.retryPending().value

            XCTAssertEqual(
                harness.sent.map(\.url?.absoluteString),
                ["\(baseURL)/auth/native/revoke"],
                "status \(noFallbackStatus) must retry native revoke, never fall back"
            )
            XCTAssertEqual(harness.stored.count, 1)
            XCTAssertEqual(harness.stored.first?.refusals, noFallbackStatus == 403 ? 1 : 0)
        }
    }

    func testNativeRevoke404FollowedByOfflineLogoutRetriesPreparedLogoutDirectly() async throws {
        // After Remove Dashboard deletes Cloudflare credentials from Keychain,
        // a 404 on /auth/native/revoke followed by an offline /auth/logout must
        // remember the logout fallback and retry the already-prepared
        // authenticated /auth/logout directly instead of rebuilding an
        // unauthenticated /auth/native/revoke request.
        let harness = Harness()
        var responses: [(status: Int, location: String?)?] = [
            (404, nil),      // Drain 1: /auth/native/revoke not mounted -> fall back
            nil,             // Drain 1: /auth/logout offline -> keep prepared logout
            (302, "/login"), // Drain 2: /auth/logout retried directly -> ended
        ]
        let queue = ServerSignOutQueue(
            send: { request in
                harness.sent.append(request)
                return responses.isEmpty ? nil : responses.removeFirst()
            },
            now: { harness.now },
            load: { harness.stored },
            save: { harness.stored = $0 }
        )

        queue.signOut(
            dashboardID: UUID(),
            baseURL: baseURL,
            credentials: [ServerSignOut.Credential(
                refreshToken: "hfr1.sealed.mac",
                accessToken: "hna1.access",
                isNativeGrant: true
            )],
            cloudflare: CloudflareAccessCredentials(clientID: "cf-id", clientSecret: "cf-secret")
        )
        await queue.retryPending().value

        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            ["\(baseURL)/auth/native/revoke", "\(baseURL)/auth/logout"]
        )
        XCTAssertEqual(harness.stored.count, 1)
        XCTAssertEqual(harness.stored.first?.skippedNativeRevoke, true)

        // Drain 2: must NOT call /auth/native/revoke again, and must keep the
        // Cloudflare proxy header from the prepared logout request.
        await queue.retryPending().value

        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            ["\(baseURL)/auth/native/revoke", "\(baseURL)/auth/logout", "\(baseURL)/auth/logout"]
        )
        XCTAssertEqual(
            harness.sent.last?.value(forHTTPHeaderField: "CF-Access-Client-Id"),
            "cf-id",
            "Prepared authenticated logout request must survive an offline retry"
        )
        XCTAssertTrue(harness.stored.isEmpty)
    }

    func testNativeRevoke503PreservesBothPreparedNativeRevokeAndLogoutAcrossRetries() async throws {
        // If /auth/native/revoke transiently returns 503 after Remove Dashboard
        // deletes Cloudflare proxy credentials from Keychain, subsequent drains
        // must reuse BOTH the prepared /auth/native/revoke request (with its
        // captured proxy headers) AND the prepared /auth/logout request if a
        // later drain returns 404 and falls back to logout.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        defer { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }

        let harness = Harness()
        var responses: [(status: Int, location: String?)?] = [
            (503, nil),      // Drain 1: /auth/native/revoke transient 503 -> retryLater
            (503, nil),      // Drain 2: /auth/native/revoke retried with CF headers -> retryLater
            (404, nil),      // Drain 3: /auth/native/revoke retried with CF headers -> fallback to logout
            (302, "/login"), // Drain 3: prepared /auth/logout with CF headers -> ended
        ]
        let queue = ServerSignOutQueue(
            send: { request in
                harness.sent.append(request)
                return responses.isEmpty ? nil : responses.removeFirst()
            },
            now: { harness.now },
            load: { harness.stored },
            save: { harness.stored = $0 }
        )

        queue.signOut(
            dashboardID: UUID(),
            baseURL: baseURL,
            credentials: [ServerSignOut.Credential(
                refreshToken: "hfr1.sealed.mac",
                accessToken: "hna1.access",
                isNativeGrant: true
            )],
            cloudflare: CloudflareAccessCredentials(clientID: "cf-id", clientSecret: "cf-secret")
        )
        await queue.retryPending().value
        XCTAssertEqual(harness.sent.map(\.url?.absoluteString), ["\(baseURL)/auth/native/revoke"])
        XCTAssertEqual(harness.stored.count, 1)

        await queue.retryPending().value
        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            ["\(baseURL)/auth/native/revoke", "\(baseURL)/auth/native/revoke"]
        )
        let secondSent = try XCTUnwrap(harness.sent.dropFirst().first)
        XCTAssertEqual(
            secondSent.value(forHTTPHeaderField: "CF-Access-Client-Id"),
            "cf-id",
            "Prepared native revoke request must keep its Cloudflare proxy headers across transient 503 retries"
        )
        XCTAssertEqual(secondSent.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "cf-secret")
        XCTAssertEqual(harness.stored.count, 1)

        await queue.retryPending().value
        XCTAssertEqual(
            harness.sent.map(\.url?.absoluteString),
            [
                "\(baseURL)/auth/native/revoke",
                "\(baseURL)/auth/native/revoke",
                "\(baseURL)/auth/native/revoke",
                "\(baseURL)/auth/logout",
            ]
        )
        for (index, request) in harness.sent.enumerated() {
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "CF-Access-Client-Id"),
                "cf-id",
                "Request \(index) (\(request.url?.path ?? "")) must retain CF-Access-Client-Id across retries"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "CF-Access-Client-Secret"),
                "cf-secret",
                "Request \(index) (\(request.url?.path ?? "")) must retain CF-Access-Client-Secret across retries"
            )
        }
        XCTAssertTrue(harness.stored.isEmpty)
    }

    // MARK: - Sign Out and Remove Dashboard

    private func makeAppState(_ registry: SavedDashboardRegistry, defaults: UserDefaults, scratch: URL) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )
    }

    private func withAppState(_ body: (AppState, SavedDashboard, SavedDashboard, Harness) async throws -> Void) async rethrows {
        let suite = "ServerSignOutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        defer {
            KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example.test")
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: baseURL)
        let appState = makeAppState(
            SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            defaults: defaults,
            scratch: scratch
        )
        let harness = Harness()
        appState.serverSignOutQueue = makeQueue(harness)
        try await body(appState, mac, vps, harness)
    }

    func testSigningOutAnotherDashboardEndsItsServerSignIn() async {
        await withAppState { appState, _, vps, harness in
            KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: vps.id)

            appState.signOutDashboard(vps.id)
            await appState.serverSignOutQueue.retryPending().value

            XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: vps.id), "The access token goes at once")
            XCTAssertEqual(harness.sent.map(\.url?.absoluteString), ["\(baseURL)/auth/logout"])
            XCTAssertEqual(
                harness.sent.first?.value(forHTTPHeaderField: "Cookie"),
                "__Host-hermes_session_rt=refresh-native; hermes_session_rt=refresh-native; __Host-hermes_session_at=access; hermes_session_at=access"
            )
        }
    }

    func testRemovingTheActiveDashboardEndsItsServerSignIn() async {
        await withAppState { appState, mac, _, harness in
            KeychainHelper.saveNativeOAuthTokens(grant(refresh: "refresh-mac"), dashboardID: mac.id)
            KeychainHelper.saveCloudflareAccess(
                CloudflareAccessCredentials(clientID: "id", clientSecret: "secret"),
                origin: mac.normalizedURL,
                dashboardID: mac.id
            )

            appState.removeDashboard(mac.id)
            await appState.serverSignOutQueue.retryPending().value

            XCTAssertEqual(harness.sent.map(\.url?.absoluteString), ["https://mac.example.test/auth/logout"])
            XCTAssertEqual(
                harness.sent.first?.value(forHTTPHeaderField: "Cookie"),
                "__Host-hermes_session_rt=refresh-mac; hermes_session_rt=refresh-mac; __Host-hermes_session_at=access; hermes_session_at=access"
            )
            XCTAssertEqual(
                harness.sent.first?.value(forHTTPHeaderField: "CF-Access-Client-Id"), "id",
                "Built before Remove Dashboard deletes the Cloudflare token"
            )
        }
    }

    func testLogout503And429AfterRemoveDashboardPreservePreparedCloudflareHeadersAcrossRetries() async {
        await withAppState { appState, mac, _, harness in
            var responses: [(status: Int, location: String?)?] = [
                (503, nil),      // Drain 1: transient 503 -> retryLater, keep prepared logout
                (429, nil),      // Drain 2: transient 429 -> retryLater, keep prepared logout
                (302, "/login"), // Drain 3: /auth/logout succeeds -> ended
            ]
            appState.serverSignOutQueue = ServerSignOutQueue(
                send: { request in
                    harness.sent.append(request)
                    return responses.isEmpty ? nil : responses.removeFirst()
                },
                now: { harness.now },
                load: { harness.stored },
                save: { harness.stored = $0 }
            )

            KeychainHelper.saveNativeOAuthTokens(grant(refresh: "refresh-mac"), dashboardID: mac.id)
            KeychainHelper.saveCloudflareAccess(
                CloudflareAccessCredentials(clientID: "cf-id", clientSecret: "cf-secret"),
                origin: mac.normalizedURL,
                dashboardID: mac.id
            )

            appState.removeDashboard(mac.id)
            XCTAssertNil(
                KeychainHelper.loadCloudflareAccess(dashboardID: mac.id, for: mac.normalizedURL),
                "Remove Dashboard deletes Cloudflare credentials from Keychain"
            )

            await appState.serverSignOutQueue.retryPending().value
            XCTAssertEqual(harness.sent.count, 1)
            XCTAssertEqual(harness.stored.count, 1)
            XCTAssertEqual(harness.stored.first?.refusals, 0)

            await appState.serverSignOutQueue.retryPending().value
            XCTAssertEqual(harness.sent.count, 2)
            XCTAssertEqual(harness.stored.count, 1)
            XCTAssertEqual(harness.stored.first?.refusals, 0)

            await appState.serverSignOutQueue.retryPending().value
            XCTAssertEqual(
                harness.sent.map(\.url?.absoluteString),
                [
                    "https://mac.example.test/auth/logout",
                    "https://mac.example.test/auth/logout",
                    "https://mac.example.test/auth/logout",
                ]
            )
            for (index, request) in harness.sent.enumerated() {
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "CF-Access-Client-Id"),
                    "cf-id",
                    "Retried /auth/logout #\(index) must keep CF-Access-Client-Id"
                )
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "CF-Access-Client-Secret"),
                    "cf-secret",
                    "Retried /auth/logout #\(index) must keep CF-Access-Client-Secret"
                )
            }
            XCTAssertTrue(harness.stored.isEmpty)
        }
    }

    func testSigningOutWithoutAServerSignInSendsNothing() async {
        await withAppState { appState, _, vps, harness in
            appState.signOutDashboard(vps.id)
            await appState.serverSignOutQueue.retryPending().value
            XCTAssertTrue(harness.sent.isEmpty)
        }
    }
}
