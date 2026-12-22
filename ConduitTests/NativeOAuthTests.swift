import Foundation
import Network
import XCTest
@testable import Conduit

private final class NativeOAuthURLProtocolStub: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: Any]))?
    static var rawResponse: ((URLRequest) -> (Int, [String: String], Data))?
    /// The `Location` a response to this request carries, for a redirect.
    static var location: ((URLRequest) -> String?)?
    /// The address a response says it came from, as after a redirect; the request's own when nil.
    static var finalURL: ((URLRequest) -> URL?)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (status, headers, data): (Int, [String: String], Data)
            if let rawResponse = Self.rawResponse {
                (status, headers, data) = rawResponse(request)
            } else {
                guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                let (code, body) = try handler(request)
                (status, headers, data) = (code, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: body))
            }
            guard let url = Self.finalURL?(request) ?? request.url,
                  let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
                    .merging(Self.location?(request).map { ["Location": $0] } ?? [:]) { $1 }
            ) else { throw URLError(.badURL) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Native-token writes fail while `failWrites` is set, as when the
/// Keychain refuses to write over an item.
private final class WriteFailingKeychainBackend: KeychainHelper.Backend {
    private let storage = InMemoryKeychainBackend()
    var failWrites = false
    private(set) var failedWrites = 0

    func data(for query: [String: Any]) -> Data? { storage.data(for: query) }

    func update(_ data: Data, for query: [String: Any]) -> Int32 {
        guard !failWrites else { failedWrites += 1; return errSecInteractionNotAllowed }
        return storage.update(data, for: query)
    }

    func add(_ query: [String: Any]) -> Int32 {
        guard !failWrites else { failedWrites += 1; return errSecInteractionNotAllowed }
        return storage.add(query)
    }

    func delete(_ query: [String: Any]) { storage.delete(query) }

    func setAccessibility(_ accessibility: CFString, for query: [String: Any]) -> Int32 {
        storage.setAccessibility(accessibility, for: query)
    }
}

final class NativeOAuthTests: XCTestCase {
    private var backend: InMemoryKeychainBackend!

    /// Hermes' own sentence beats a coded `detail` when a body has both:
    /// the code reads as the plain failure anywhere but the screen that
    /// sent the request (issue 4255).
    func testAnErrorOrMessageStringComesBeforeAStructuredDetail() {
        let both = Data(#"{"error":"Your quota is exhausted","detail":{"code":"quota","profile":"work"}}"#.utf8)
        XCTAssertEqual(NativeOAuthAPIClient.errorDetail(both), "Your quota is exhausted")
        XCTAssertEqual(NativeOAuthAPIClient.errorDetail(Data(#"{"error":"forbidden","detail":"Not yours"}"#.utf8)), "Not yours")
        // Alone, the coded detail is kept as its JSON.
        XCTAssertEqual(NativeOAuthAPIClient.errorDetail(Data(#"{"detail":{"code":"plugin_off","profile":"work"}}"#.utf8)),
                       #"{"code":"plugin_off","profile":"work"}"#)
    }

    override func setUp() {
        super.setUp()
        backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        NativeOAuthURLProtocolStub.handler = nil
        NativeOAuthURLProtocolStub.rawResponse = nil
        NativeOAuthURLProtocolStub.finalURL = nil
    }

    override func tearDown() {
        KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
        NativeOAuthURLProtocolStub.handler = nil
        NativeOAuthURLProtocolStub.location = nil
        NativeOAuthURLProtocolStub.rawResponse = nil
        NativeOAuthURLProtocolStub.finalURL = nil
        backend = nil
        super.tearDown()
    }

    func testPKCEChallengeMatchesRFC7636Vector() {
        XCTAssertEqual(
            NativeOAuthFlow.pkceChallenge(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    func testGeneratedPKCEUsesRequiredVerifierLengthAndS256() throws {
        let pair = try NativeOAuthFlow.generatePKCE()
        XCTAssertEqual(pair.verifier.count, 43)
        XCTAssertEqual(pair.challenge, NativeOAuthFlow.pkceChallenge(verifier: pair.verifier))
        XCTAssertFalse(pair.challenge.contains("="))
    }

    func testAuthorizeURLPreservesPathPrefixAndEncodesBrokerParameters() throws {
        let url = try NativeOAuthFlow.authorizeURL(
            baseURL: "https://hermes.example/team/hermes/",
            challenge: "challenge-value",
            redirectURI: "http://127.0.0.1:49152/callback",
            state: "state-value",
            provider: "google"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let values = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        XCTAssertEqual(components.path, "/team/hermes/auth/native/authorize")
        XCTAssertEqual(try XCTUnwrap(values["code_challenge"]), "challenge-value")
        XCTAssertEqual(try XCTUnwrap(values["code_challenge_method"]), "S256")
        XCTAssertEqual(try XCTUnwrap(values["redirect_uri"]), "http://127.0.0.1:49152/callback")
        XCTAssertEqual(try XCTUnwrap(values["state"]), "state-value")
        XCTAssertEqual(try XCTUnwrap(values["provider"]), "google")
    }

    func testAuthorizeURLOmitsProviderForServerChooser() throws {
        let url = try NativeOAuthFlow.authorizeURL(
            baseURL: "https://hermes.example",
            challenge: "challenge",
            redirectURI: "http://127.0.0.1:49152/callback",
            state: "state"
        )
        XCTAssertFalse(try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            .contains { $0.name == "provider" })
    }

    func testCallbackRequiresExactPathMatchingStateAndCode() throws {
        XCTAssertEqual(
            try NativeOAuthFlow.callbackCode(
                requestTarget: "/callback?code=one-time-code&state=expected",
                expectedState: "expected",
                expectedPort: 49152
            ),
            "one-time-code"
        )
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/other?code=one-time-code&state=expected",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .callbackMalformed) }
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/callback?code=one-time-code&state=attacker",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .stateMismatch) }
    }

    func testARelayedCallbackKeepsAnErrorForHermes() throws {
        let values = try NativeOAuthFlow.callbackValues(
            requestTarget: "/callback?error=access_denied&state=expected&iss=https%3A%2F%2Fidp",
            expectedState: "expected",
            expectedPort: 49152
        )
        XCTAssertEqual(values["error"], "access_denied")
        XCTAssertEqual(NativeOAuthFlow.queryValues(NativeOAuthFlow.encodedQuery(values)), values)
        XCTAssertThrowsError(try NativeOAuthFlow.callbackValues(
            requestTarget: "/callback?code=c&state=attacker",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .stateMismatch) }
        XCTAssertThrowsError(try NativeOAuthFlow.callbackValues(
            requestTarget: "/favicon.ico",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .callbackMalformed) }
    }

    func testCallbackRejectsProviderErrorMissingCodeAndDuplicateState() {
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/callback?error=access_denied&state=expected",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .callbackRejected) }
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/callback?state=expected",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .callbackMalformed) }
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/callback?code=value&state=expected&state=attacker",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .callbackMalformed) }
        XCTAssertThrowsError(try NativeOAuthFlow.callbackCode(
            requestTarget: "/callback?error=access_denied&state=attacker",
            expectedState: "expected",
            expectedPort: 49152
        )) { XCTAssertEqual($0 as? NativeOAuthError, .stateMismatch) }
    }

    func testTokenResponseDecodesAndRefreshBoundaryIsEarly() throws {
        let data = Data(#"{"access_token":"access","refresh_token":"refresh","expires_at":2000,"provider":"google","user_id":"luc"}"#.utf8)
        let tokens = try JSONDecoder().decode(NativeOAuthTokenSet.self, from: data)
        XCTAssertEqual(tokens.accessToken, "access")
        XCTAssertEqual(tokens.refreshToken, "refresh")
        XCTAssertEqual(tokens.provider, "google")
        XCTAssertFalse(tokens.needsRefresh(now: Date(timeIntervalSince1970: 1939)))
        XCTAssertTrue(tokens.needsRefresh(now: Date(timeIntervalSince1970: 1940)))
    }

    func testNativeTokenKeychainRecordsAreDashboardScopedAndClearIndependently() {
        let a = UUID()
        let b = UUID()
        let tokensA = NativeOAuthTokenSet(accessToken: "a", refreshToken: "ra", expiresAt: 2_000, provider: "google", userID: "a-user")
        let tokensB = NativeOAuthTokenSet(accessToken: "b", refreshToken: "rb", expiresAt: 3_000, provider: "google", userID: "b-user")
        KeychainHelper.saveNativeOAuthTokens(tokensA, dashboardID: a)
        KeychainHelper.saveNativeOAuthTokens(tokensB, dashboardID: b)

        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: a), tokensA)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: b), tokensB)
        KeychainHelper.clearNativeOAuthTokens(dashboardID: a)
        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: a))
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: b), tokensB)
    }

    func testCommittingPasswordCookiesMakesCookieAuthenticationAuthoritative() {
        let dashboardID = UUID()
        KeychainHelper.saveNativeOAuthTokens(
            NativeOAuthTokenSet(
                accessToken: "stale-access",
                refreshToken: "stale-refresh",
                expiresAt: 3_000,
                provider: "google",
                userID: "user"
            ),
            dashboardID: dashboardID
        )

        NativeAuthConnection.debugStub(ticket: "password-ticket").commitCookies(dashboardID: dashboardID)

        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
    }

    func testProviderClassificationSupportsOAuthOnlyAndMixedDashboards() {
        let password: [String: Any] = ["name": "basic", "supports_password": true, "supports_session": true]
        let google: [String: Any] = ["name": "google", "supports_password": false, "supports_session": true]
        XCTAssertTrue(HermesProviderCheck.hasNativeOAuthProvider([google]))
        XCTAssertEqual(HermesProviderCheck.nativeOAuthProvider([google]), "google")
        XCTAssertTrue(HermesProviderCheck.supportsPassword([password, google]))
        XCTAssertTrue(HermesProviderCheck.hasNativeOAuthProvider([password, google]))
    }

    func testProviderClassificationUsesHermesSessionProviderEndpointContract() {
        // Hermes' `/api/auth/providers` lists session providers and currently
        // emits no `supports_session` key. A non-password entry is therefore
        // an interactive OAuth provider, not an ambiguous legacy provider.
        let google: [String: Any] = ["name": "google", "supports_password": false]
        XCTAssertTrue(HermesProviderCheck.hasNativeOAuthProvider([google]))
        XCTAssertEqual(HermesProviderCheck.nativeOAuthProvider([google]), "google")
    }

    func testProviderClassificationRequiresExplicitNonPasswordSignal() {
        let ambiguous: [String: Any] = ["name": "legacy"]
        let disabled: [String: Any] = ["name": "disabled", "supports_password": false, "supports_session": false]
        XCTAssertFalse(HermesProviderCheck.hasNativeOAuthProvider([ambiguous, disabled]))
        XCTAssertNil(HermesProviderCheck.nativeOAuthProvider([ambiguous, disabled]))
    }

    func testHTTPRequestAccumulatorHandlesSplitHeadersAndEnforcesBound() throws {
        var accumulator = NativeOAuthHTTPRequestAccumulator(maximumBytes: 128)
        XCTAssertFalse(try accumulator.append(Data("GET /callback?code=abc".utf8)))
        XCTAssertFalse(try accumulator.append(Data("&state=expected HTTP/1.1\r\nHost:".utf8)))
        XCTAssertTrue(try accumulator.append(Data(" 127.0.0.1\r\n\r\n".utf8)))
        XCTAssertTrue(String(data: accumulator.data, encoding: .utf8)?.contains("code=abc") == true)

        var oversized = NativeOAuthHTTPRequestAccumulator(maximumBytes: 3)
        XCTAssertThrowsError(try oversized.append(Data("four".utf8))) {
            XCTAssertEqual($0 as? NativeOAuthHTTPReadError, .tooLarge)
        }
    }

    func testCancellationDuringListenerStartupPreservesCancellation() async {
        let server = NativeOAuthLoopbackServer(expectedState: "expected")
        // Both operations serialize on the server queue, making this a
        // deterministic cancellation-before-readiness test rather than a
        // race against Network.framework's listener startup.
        server.stop()
        do {
            _ = try await server.start(timeout: 5)
            XCTFail("Cancellation before readiness must not look like success")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testLoopbackStopCancelsClientWithWithheldHeaders() async throws {
        let server = NativeOAuthLoopbackServer(expectedState: "expected")
        let port = try await server.start(timeout: 5)
        let connection = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)),
            using: .tcp
        )
        let ready = expectation(description: "loopback client ready")
        connection.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        connection.start(queue: DispatchQueue(label: "NativeOAuthTests.partial-client"))
        await fulfillment(of: [ready], timeout: 2)
        connection.send(
            content: Data("GET /callback?code=incomplete HTTP/1.1\r\nHost:".utf8),
            completion: .contentProcessed { _ in }
        )

        for _ in 0..<20 {
            if await server.debugActiveConnectionCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let activeBeforeStop = await server.debugActiveConnectionCount()
        XCTAssertEqual(activeBeforeStop, 1)

        server.stop()
        do {
            _ = try await server.waitForCallback()
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let activeAfterStop = await server.debugActiveConnectionCount()
        XCTAssertEqual(activeAfterStop, 0)
        connection.cancel()
    }

    func testMultipleOAuthProvidersDelegateChoiceToHermes() {
        let google: [String: Any] = ["name": "google", "supports_password": false]
        let oidc: [String: Any] = ["name": "corporate", "supports_password": false]
        XCTAssertTrue(HermesProviderCheck.hasNativeOAuthProvider([google, oidc]))
        XCTAssertNil(HermesProviderCheck.nativeOAuthProvider([google, oidc]))
    }

    private func makeClient() -> NativeOAuthAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        return NativeOAuthAPIClient(baseURL: "https://hermes.example", sessionConfiguration: configuration)
    }

    private func tokens(access: String = "old-access", expiresAt: TimeInterval = 4_000_000_000) -> NativeOAuthTokenSet {
        NativeOAuthTokenSet(
            accessToken: access,
            refreshToken: "refresh-token",
            expiresAt: expiresAt,
            provider: "google",
            userID: "user"
        )
    }

    /// Hermes' session token goes in Hermes' own header, so an
    /// `Authorization` header stays free for a proxy (issue 2442).
    func testASessionTokenGoesInHermesOwnHeaderNotAuthorization() async throws {
        var seen: [URLRequest] = []
        NativeOAuthURLProtocolStub.handler = { request in
            seen.append(request)
            return (200, ["ticket": "ticket-1"])
        }
        let client = makeClient()
        let ticket = try await client.mintTicket(accessToken: "deployment-token", asSessionToken: true)
        XCTAssertEqual(ticket, "ticket-1")
        XCTAssertEqual(seen.last?.value(forHTTPHeaderField: "X-Hermes-Session-Token"), "deployment-token")
        XCTAssertNil(seen.last?.value(forHTTPHeaderField: "Authorization"))

        _ = try await client.mintTicket(accessToken: "native-access")
        XCTAssertEqual(seen.last?.value(forHTTPHeaderField: "Authorization"), "Bearer native-access")
        XCTAssertNil(seen.last?.value(forHTTPHeaderField: "X-Hermes-Session-Token"))
    }

    @MainActor
    func testASessionTokenSignInNeverRefreshesAndKeepsAProxysAuthorization() {
        let session = NativeOAuthTokenSet.sessionToken("deployment-token")
        XCTAssertTrue(session.isSessionToken)
        XCTAssertFalse(session.needsRefresh())
        XCTAssertTrue(session.refreshToken.isEmpty)
        var request = URLRequest(url: URL(string: "https://hermes.example/api/status")!)
        request.setValue("Basic cHJveHk6cHJveHk=", forHTTPHeaderField: "Authorization")
        session.authorize(&request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic cHJveHk6cHJveHk=")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Hermes-Session-Token"), "deployment-token")
        XCTAssertEqual(session.sentAccessToken(in: request), "deployment-token")

        let native = tokens()
        XCTAssertFalse(native.isSessionToken)
        native.authorize(&request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer old-access")
        XCTAssertEqual(native.sentAccessToken(in: request), "old-access")
        XCTAssertNil(native.sentAccessToken(in: URLRequest(url: URL(string: "https://hermes.example")!)))

        XCTAssertNil(SessionTokenSignInForm.problem(with: "deployment-token"))
        XCTAssertNotNil(SessionTokenSignInForm.problem(with: "two words"))
    }

    /// A session-token sign-in cancelled while Hermes checked the token
    /// (issue 2462): nothing connects, and Keychain holds the grant the
    /// token replaced, or nothing when there was none.
    @MainActor
    func testACancelledSessionTokenSignInPutsBackThePreviousGrant() {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let previous = tokens()
        let token = tokens(access: "typed-token")
        let replacing = NativeOAuthLoginResult(tokens: token, ticket: "ticket", previousTokens: previous)

        KeychainHelper.saveNativeOAuthTokens(token, dashboardID: dashboardID)
        XCTAssertNotNil(SessionTokenSignInForm.keep(replacing, cancelled: false, dashboardID: dashboardID), "not cancelled: it connects")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.accessToken, "typed-token")

        XCTAssertNil(SessionTokenSignInForm.keep(replacing, cancelled: true, dashboardID: dashboardID), "cancelled: nothing connects")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.accessToken, previous.accessToken)

        KeychainHelper.saveNativeOAuthTokens(token, dashboardID: dashboardID)
        let first = NativeOAuthLoginResult(tokens: token, ticket: "ticket")
        XCTAssertNil(SessionTokenSignInForm.keep(first, cancelled: true, dashboardID: dashboardID))
        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), "no grant before: none after")
    }

    @MainActor
    func testBridgeAuthModeReflectsDashboardScopedTokens() {
        let dashboardID = UUID()
        KeychainHelper.saveNativeOAuthTokens(tokens(), dashboardID: dashboardID)
        let bearerBridge = DashboardTicketBridge(baseURL: "https://hermes.example", dashboardID: dashboardID)
        XCTAssertTrue(bearerBridge.usesNativeOAuth)
        bearerBridge.invalidate()

        KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        let cookieBridge = DashboardTicketBridge(baseURL: "https://hermes.example", dashboardID: dashboardID)
        XCTAssertFalse(cookieBridge.usesNativeOAuth)
        cookieBridge.invalidate()
    }

    /// A refresh Task can start after `NativeOAuthSession.invalidate()`
    /// cancelled it. Its request must fail as cancelled: a task made on an
    /// invalidated URLSession raised an Objective-C exception and aborted
    /// the app (tokenRequest, builds 223 and 244).
    func testAClientInvalidatedBeforeARefreshStartsCancelsItWithoutRaising() async {
        var calls = 0
        NativeOAuthURLProtocolStub.handler = { _ in
            calls += 1
            return (200, ["access_token": "new", "refresh_token": "r", "expires_at": 4_000_000_000, "provider": "google", "user_id": "user"])
        }
        let client = makeClient()
        client.invalidate()
        XCTAssertTrue(client.isInvalidated)

        do {
            _ = try await client.refresh(tokens())
            XCTFail("An invalidated client must not send the refresh")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        } catch {
            XCTFail("Expected URLError.cancelled, got \(error)")
        }
        do {
            _ = try await client.requestJSON(path: "/api/status", accessToken: "token")
            XCTFail("An invalidated client must not send a request")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        } catch {
            XCTFail("Expected URLError.cancelled, got \(error)")
        }
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testInvalidatedSessionCannotTouchReplacementTokens() async {
        let dashboardID = UUID()
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: dashboardID, client: makeClient())
        session.invalidate()
        let replacement = tokens(access: "replacement-access")
        KeychainHelper.saveNativeOAuthTokens(replacement, dashboardID: dashboardID)

        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("An invalidated session must not perform transport work")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), replacement)
    }

    /// acceptAfterSwitch accepts only a post-send cancellation: a request its
    /// own beforeSend stopped before anything went out is a plain cancellation,
    /// never an accepted write.
    @MainActor
    func testAPreSendCancellationIsNotAnAcceptedWriteAfterASwitch() async {
        let dashboardID = UUID()
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: dashboardID, client: makeClient())
        do {
            _ = try await session.requestJSON(
                path: "/api/sessions/s", method: "DELETE",
                beforeSend: { session.invalidate() },
                acceptAfterSwitch: true
            )
            XCTFail("a send its own gate stopped must not read as accepted")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    /// A session invalidated while its refresh is out (a reconnect, a
    /// dashboard switch) still keeps the grant the server rotated: the
    /// Keychain's copy was spent by that refresh (#3427).
    @MainActor
    func testARefreshOutWhenItsSessionIsInvalidatedStillSavesTheRotatedGrant() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let refreshSent = expectation(description: "refresh sent")
        let release = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshSent.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let request = Task { @MainActor in try? await session.requestJSON(path: "/api/status") }

        await fulfillment(of: [refreshSent], timeout: 5)
        session.invalidate()
        release.signal()
        _ = await request.value

        for _ in 0..<200 where KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken != "new-refresh" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// A Keychain left behind by this session's own failed save is behind,
    /// not moved on: an invalidated refresh still writes its grant over it.
    @MainActor
    func testARefreshOutWhenItsSessionIsInvalidatedHealsAKeychainAFailedSaveLeftBehind() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        let failing = WriteFailingKeychainBackend()
        KeychainHelper.useBackendForTesting(failing)
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        failing.failWrites = true
        let secondRefreshSent = expectation(description: "second refresh sent")
        let release = DispatchSemaphore(value: 0)
        var refreshCalls = 0
        var apiCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                if refreshCalls == 2 {
                    secondRefreshSent.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
                return (200, [
                    "access_token": "access-\(refreshCalls)", "refresh_token": "refresh-\(refreshCalls)",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                // The first call and the third find their token expired.
                if apiCalls == 1 || apiCalls == 3 { return (401, ["detail": "expired"]) }
                return (200, ["ok": true])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        // The first refresh rotates, and its save fails: the Keychain keeps the retired grant.
        _ = try await session.requestJSON(path: "/api/status")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)

        failing.failWrites = false
        let request = Task { @MainActor in try? await session.requestJSON(path: "/api/status") }
        await fulfillment(of: [secondRefreshSent], timeout: 5)
        session.invalidate()
        release.signal()
        _ = await request.value

        for _ in 0..<200 where KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken != "refresh-2" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "refresh-2")
    }

    /// A sign-out or a new sign-in meanwhile wins over the late grant.
    @MainActor
    func testALateRefreshNeverWritesOverAGrantThatMovedOn() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let refreshSent = expectation(description: "refresh sent")
        let release = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshSent.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let request = Task { @MainActor in try? await session.requestJSON(path: "/api/status") }

        await fulfillment(of: [refreshSent], timeout: 5)
        session.invalidate()
        KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        release.signal()
        _ = await request.value
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
    }

    @MainActor
    func testLivePageHTMLThroughNativeSignIn() async throws {
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: UUID(), client: makeClient())
        defer {
            NativeOAuthURLProtocolStub.rawResponse = nil
            NativeOAuthURLProtocolStub.finalURL = nil
            session.invalidate()
        }
        let pages = PagesClient(profile: "work") { path, method, body in
            try await session.requestJSON(path: path, method: method, body: body)
        }
        let minimal = "<h1>Grüße</h1><p>Test</p>"
        let board = "<style>p{color:red}</style><p>Board</p><script>var n=2;</script>"
        NativeOAuthURLProtocolStub.rawResponse = { request in
            let pinned = request.url?.query == "v=1&profile=work"
            return (200, ["Content-Type": "text/html; charset=utf-8", "X-Conduit-Page-Version": pinned ? "1" : "2"],
                    Data((pinned ? minimal : board).utf8))
        }
        let current = try await pages.html("board-1")
        let first = try await pages.html("board-1", version: 1)
        XCTAssertEqual(current, board)
        XCTAssertEqual(first, minimal)

        do {
            _ = try await pages.html("board-1", version: 3)
            XCTFail("A different version must not be displayed as the requested one")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
        do {
            _ = try await session.requestJSON(path: PagesClient.path + "/board-1/data/html")
            XCTFail("A storage key named html must still require JSON")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
        // Another page of the same dashboard, marked as a page: a redirect's answer, not the one asked for.
        NativeOAuthURLProtocolStub.finalURL = { request in
            request.url.flatMap { URL(string: "/api/plugins/conduit_push/pages/other/html", relativeTo: $0)?.absoluteURL }
        }
        do {
            _ = try await pages.html("board-1")
            XCTFail("A redirected page must not be displayed as the requested one")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
        NativeOAuthURLProtocolStub.finalURL = nil
        NativeOAuthURLProtocolStub.rawResponse = { _ in
            (200, ["Content-Type": "text/html"], Data("<p>Sign in</p>".utf8))
        }
        do {
            _ = try await pages.html("board-1")
            XCTFail("A proxy login must not become page content")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
        NativeOAuthURLProtocolStub.rawResponse = nil
        NativeOAuthURLProtocolStub.handler = { _ in (200, ["html": minimal]) }
        let wrapped = try await pages.html("board-1")
        XCTAssertEqual(wrapped, minimal)
    }

    @MainActor
    func testBearerResponseStopsAtConfiguredByteLimitWithoutContentLength() async {
        NativeOAuthURLProtocolStub.handler = { _ in
            (200, ["payload": String(repeating: "x", count: 128)])
        }
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: UUID(), client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status", maxResponseBytes: 32)
            XCTFail("An oversized streamed response must be rejected")
        } catch DashboardTicketBridgeError.oversizedResponse(let limit) {
            XCTAssertEqual(limit, 32)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        session.invalidate()
    }

    @MainActor
    func test401RefreshesAndReplaysSafeRequestOnce() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        var apiCalls = 0
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                if apiCalls == 1 { return (401, ["detail": "expired"]) }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
                return (200, ["ok": true])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        let response = try await session.requestJSON(path: "/api/status")

        XCTAssertTrue(session.matchesStoredTokens(try XCTUnwrap(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))))
        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(apiCalls, 2)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.accessToken, "new-access")
        session.invalidate()
    }

    /// A refresh keeps Conduit running until its answer is saved, and one
    /// whose answer was lost on the way goes once more, within the identity
    /// provider's grace for the spent token, so the rotated grant reaches
    /// the Keychain (issue 4597).
    @MainActor
    func testARefreshHoldsBackgroundTimeAndSendsAgainWhenItsAnswerIsLost() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var holds: [String] = []
        var heldNow = 0
        let savedHold = NativeOAuthSession.holdBackgroundTime
        let savedDelay = NativeOAuthSession.refreshRetryDelay
        NativeOAuthSession.holdBackgroundTime = { name in
            holds.append(name)
            heldNow += 1
            return { heldNow -= 1 }
        }
        NativeOAuthSession.refreshRetryDelay = .zero
        defer {
            NativeOAuthSession.holdBackgroundTime = savedHold
            NativeOAuthSession.refreshRetryDelay = savedDelay
        }
        var refreshCalls = 0
        var apiCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                XCTAssertEqual(heldNow, 1, "the refresh is sent under a background hold")
                if refreshCalls == 1 { throw URLError(.networkConnectionLost) }
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                if apiCalls == 1 { return (401, ["detail": "expired"]) }
                return (200, ["ok": true])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        let response = try await session.requestJSON(path: "/api/status")

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(refreshCalls, 2)
        XCTAssertEqual(holds, ["conduit.oauth.refresh"])
        XCTAssertEqual(heldNow, 0, "the hold ends once the refresh settled")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
        session.invalidate()
    }

    /// A refresh the server refused is never sent again: only a lost
    /// answer is.
    @MainActor
    func testARefusedRefreshIsNotSentAgain() async {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let savedDelay = NativeOAuthSession.refreshRetryDelay
        NativeOAuthSession.refreshRetryDelay = .zero
        defer { NativeOAuthSession.refreshRetryDelay = savedDelay }
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (400, ["detail": "invalid_grant"])
            case "/api/status":
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("a refused refresh asks for a new sign-in")
        } catch {}

        XCTAssertEqual(refreshCalls, 1)
        session.invalidate()
    }

    /// A refresh whose rotated tokens can't be written keeps them: the
    /// server has retired the stored refresh token, so the session keeps
    /// serving the new grant, retries the write once, and still counts as
    /// matching the (stale) Keychain copy so no bridge is rebuilt from it.
    @MainActor
    func testRefreshThatCannotSaveKeepsTheRotatedTokens() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        let failing = WriteFailingKeychainBackend()
        KeychainHelper.useBackendForTesting(failing)
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        failing.failWrites = true
        var apiCalls = 0
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                let access = refreshCalls == 1 ? "new-access" : "newer-access"
                return (200, [
                    "access_token": access, "refresh_token": "\(access)-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                // The first and fourth calls find their token expired.
                if apiCalls == 1 || apiCalls == 4 { return (401, ["detail": "expired"]) }
                let expected = apiCalls < 4 ? "Bearer new-access" : "Bearer newer-access"
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), expected)
                return (200, ["ok": true])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        let response = try await session.requestJSON(path: "/api/status")
        _ = try await session.requestJSON(path: "/api/status")

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(apiCalls, 3, "the second request uses the rotated token, not the stored one")
        XCTAssertEqual(failing.failedWrites, 2, "the save is retried once")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)
        XCTAssertTrue(
            session.matchesStoredTokens(initial),
            "the stale Keychain copy must not make the bridge rebuild from the retired grant"
        )

        // The next refresh that saves ends the exception.
        failing.failWrites = false
        _ = try await session.requestJSON(path: "/api/status")
        let stored = try XCTUnwrap(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        XCTAssertEqual(stored.accessToken, "newer-access")
        XCTAssertTrue(session.matchesStoredTokens(stored))
        XCTAssertFalse(session.matchesStoredTokens(initial))
        session.invalidate()
    }

    @MainActor
    func testConcurrentRejectedRefreshCallersBothRequireSignIn() async {
        let id = UUID()
        let expired = tokens(expiresAt: 1)
        KeychainHelper.saveNativeOAuthTokens(expired, dashboardID: id)
        let refreshStarted = expectation(description: "refresh is in flight")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { _ in
            refreshStarted.fulfill()
            guard releaseRefresh.wait(timeout: .now() + 5) == .success else {
                throw URLError(.timedOut)
            }
            return (401, ["detail": "rejected"])
        }
        let session = NativeOAuthSession(tokens: expired, dashboardID: id, client: makeClient())
        func request() async -> Bool {
            do {
                _ = try await session.requestJSON(path: "/api/status")
                return false
            } catch DashboardTicketBridgeError.signInRequired {
                return true
            } catch {
                return false
            }
        }
        let first = Task { await request() }
        await fulfillment(of: [refreshStarted], timeout: 2)
        let waiterStarted = expectation(description: "second caller joined")
        let second = Task { @MainActor in
            waiterStarted.fulfill()
            return await request()
        }
        // The main-actor waiter reaches its suspension before this test can
        // resume and release the deliberately pending refresh response.
        await fulfillment(of: [waiterStarted], timeout: 2)
        releaseRefresh.signal()
        let outcomes = await (first.value, second.value)
        XCTAssertTrue(outcomes.0)
        XCTAssertTrue(outcomes.1)
        XCTAssertTrue(KeychainHelper.loadNativeOAuthTokens(dashboardID: id) == nil)
        session.invalidate()
    }

    @MainActor
    func test401RefreshDoesNotReplayMutation() async throws {
        let dashboardID = UUID()
        var mutationCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            if request.url?.path == "/auth/native/refresh" {
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            }
            mutationCalls += 1
            return (401, ["detail": "expired"])
        }
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/mutate", method: "POST", body: ["value": 1])
            XCTFail("A non-idempotent request must require an explicit retry")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(mutationCalls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.accessToken, "new-access")
        session.invalidate()
    }

    /// A 401 behind a proxy reads the same as Hermes' own: the session
    /// token is kept, the request fails as sign-in required, and nothing
    /// is refreshed (issue 2481). A native grant with no refresh token is
    /// still cleared.
    @MainActor
    func testASessionToken401KeepsTheSavedToken() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let token = NativeOAuthTokenSet.sessionToken("deployment-token")
        XCTAssertTrue(KeychainHelper.saveNativeOAuthTokens(token, dashboardID: dashboardID))
        var calls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            calls += 1
            XCTAssertNotEqual(request.url?.path, "/auth/native/refresh")
            return (401, ["detail": "proxy"])
        }
        let session = NativeOAuthSession(tokens: token, dashboardID: dashboardID, client: makeClient())
        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("A 401 must fail the request")
        } catch DashboardTicketBridgeError.signInRequired {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), token)
        session.invalidate()

        let noRefresh = NativeOAuthTokenSet(
            accessToken: "old-access", refreshToken: "", expiresAt: 4_000_000_000, provider: "google", userID: "user"
        )
        XCTAssertTrue(KeychainHelper.saveNativeOAuthTokens(noRefresh, dashboardID: dashboardID))
        let native = NativeOAuthSession(tokens: noRefresh, dashboardID: dashboardID, client: makeClient())
        _ = try? await native.requestJSON(path: "/api/status")
        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        native.invalidate()

        XCTAssertNotEqual(
            SessionTokenSignInForm.refusalProblem(behindProxy: true),
            SessionTokenSignInForm.refusalProblem(behindProxy: false)
        )
    }

    /// Location's host pass copies the access token; it's saved again on
    /// this notice, which comes only once the rotated tokens are stored
    /// (issue 2028).
    @MainActor
    func testSavedRefreshPostsTheRotationOnlyForItsDashboard() async throws {
        let dashboardID = UUID()
        final class Rotations: @unchecked Sendable { var ids: [UUID] = [] }
        let rotated = Rotations()
        let observer = NotificationCenter.default.addObserver(forName: .nativeOAuthTokensRotated, object: nil, queue: nil) { note in
            if let id = note.userInfo?["dashboardID"] as? UUID, id == dashboardID { rotated.ids.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var refreshed = false
        NativeOAuthURLProtocolStub.handler = { request in
            if request.url?.path == "/auth/native/refresh" {
                refreshed = true
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            }
            return refreshed ? (200, ["ok": true]) : (401, ["detail": "expired"])
        }
        let session = NativeOAuthSession(tokens: tokens(), dashboardID: dashboardID, client: makeClient())

        _ = try await session.requestJSON(path: "/api/status")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.accessToken, "new-access")
        XCTAssertEqual(rotated.ids, [dashboardID])

        // A refused refresh stores nothing, so nothing is taken again.
        rotated.ids = []
        refreshed = false
        NativeOAuthURLProtocolStub.handler = { request in
            request.url?.path == "/auth/native/refresh" ? (401, ["error": "session_expired"]) : (401, ["detail": "expired"])
        }
        _ = try? await session.requestJSON(path: "/api/status")
        XCTAssertEqual(rotated.ids, [])
        session.invalidate()
    }

    /// Two sessions of one dashboard (a combined dashboard's runtime beside
    /// the selected one's bridge): after one renews the grant, the other's
    /// refresh token is spent. It takes the renewed grant from the Keychain
    /// and goes again with it, instead of renewing with the spent token,
    /// being refused and signing the dashboard out.
    @MainActor
    func testASecondSessionTakesTheGrantAnotherSessionRenewed() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var refreshCalls = 0
        var apiCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                guard refreshCalls == 1 else { return (401, ["error": "refresh_token_reused"]) }
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                let header = request.value(forHTTPHeaderField: "Authorization")
                return header == "Bearer new-access" ? (200, ["ok": true]) : (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        let first = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let second = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        _ = try await first.requestJSON(path: "/api/status")
        let response = try await second.requestJSON(path: "/api/status")

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(refreshCalls, 1, "the second session never renews with the spent refresh token")
        let stored = try XCTUnwrap(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        XCTAssertEqual(stored.accessToken, "new-access")
        XCTAssertTrue(second.matchesStoredTokens(stored))
        first.invalidate()
        second.invalidate()
    }

    /// A route that answers 401 again right after Hermes renewed the
    /// sign-in is refusing for its own reasons: the request fails with the
    /// route's answer and the renewed grant stays in the Keychain. It was
    /// deleted there, so the app ran on the copy in memory and its next
    /// launch found no sign-in, with no refresh ever refused (issue 4217).
    @MainActor
    func testARouteRefusedAgainAfterARenewalKeepsTheGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var apiCalls = 0
        var refreshCalls = 0
        var bearers: [String?] = []
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                apiCalls += 1
                bearers.append(request.value(forHTTPHeaderField: "Authorization"))
                return (401, ["detail": "This route needs its own key"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("A route refused twice must fail the request")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(detail, "This route needs its own key")
        } catch {
            XCTFail("Expected the route's own 401, got \(error)")
        }

        XCTAssertEqual(apiCalls, 2)
        XCTAssertEqual(refreshCalls, 1)
        // The request sent again carries the renewed sign-in, not the refused one.
        XCTAssertEqual(bearers, ["Bearer old-access", "Bearer new-access"])
        let stored = try XCTUnwrap(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        XCTAssertEqual(stored.refreshToken, "new-refresh")
        XCTAssertTrue(session.matchesStoredTokens(stored))
        session.invalidate()
    }

    /// A socket ticket Hermes still refuses to the sign-in it just renewed
    /// is Hermes not taking the sign-in: sign-in is required and the grant
    /// goes, as before.
    @MainActor
    func testATicketRefusedAgainAfterARenewalClearsTheGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/auth/ws-ticket":
                return (401, ["detail": "Unauthorized"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.mintTicket()
            XCTFail("A ticket refused twice must require sign-in")
        } catch DashboardTicketBridgeError.signInRequired {
        } catch {
            XCTFail("Expected sign-in required, got \(error)")
        }

        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        session.invalidate()
    }

    /// A download refused again after the renewal keeps the grant too.
    @MainActor
    func testADownloadRefusedAgainAfterARenewalKeepsTheGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var downloads = 0
        var refreshCalls = 0
        var bearers: [String?] = []
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/fs/download":
                downloads += 1
                bearers.append(request.value(forHTTPHeaderField: "Authorization"))
                return (401, ["detail": "This path needs its own key"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let bridge = DashboardTicketBridge(
            baseURL: "https://hermes.example",
            dashboardID: dashboardID,
            requestAuthorizer: DashboardRequestAuthorizer(
                baseURL: "https://hermes.example",
                dashboardID: dashboardID,
                cloudflareAccess: nil,
                nativeSession: session
            )
        )
        defer { bridge.invalidate() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            _ = try await bridge.downloadFile(
                path: "/api/fs/download?path=%2Froot%2Fclip.mp4",
                filename: "clip.mp4",
                into: root,
                session: URLSession(configuration: configuration)
            )
            XCTFail("A refused file must not download")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(detail, "This path needs its own key")
        } catch {
            XCTFail("Expected the route's own 401, got \(error)")
        }

        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(bearers, ["Bearer old-access", "Bearer new-access"])
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// The download sent again with the renewed sign-in and redirected to a
    /// sign-in page reads as sign-in required, and the renewed grant stays:
    /// the redirect says nothing about the grant Hermes just gave (issue
    /// 4217).
    @MainActor
    func testADownloadSentToSignInAfterARenewalRequiresSignInAndKeepsTheGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var downloads = 0
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/fs/download":
                downloads += 1
                // Refused once; then, with the renewed sign-in, a proxy in
                // front of Hermes sends the request to its sign-in page.
                return downloads == 1 ? (401, ["detail": "Unauthorized"]) : (302, [:])
            default:
                throw URLError(.badURL)
            }
        }
        NativeOAuthURLProtocolStub.location = { request in
            request.url?.path == "/api/fs/download"
                && request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access" ? "/login?next=%2F" : nil
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let bridge = DashboardTicketBridge(
            baseURL: "https://hermes.example",
            dashboardID: dashboardID,
            requestAuthorizer: DashboardRequestAuthorizer(
                baseURL: "https://hermes.example",
                dashboardID: dashboardID,
                cloudflareAccess: nil,
                nativeSession: session
            )
        )
        defer { bridge.invalidate() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            _ = try await bridge.downloadFile(
                path: "/api/fs/download?path=%2Froot%2Fclip.mp4",
                filename: "clip.mp4",
                into: root,
                session: URLSession(configuration: configuration)
            )
            XCTFail("A download sent to a sign-in page must not download")
        } catch DashboardTicketBridgeError.signInRequired {
        } catch {
            XCTFail("Expected sign-in required, got \(error)")
        }

        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// A file upload (Studio's film uploads) is a POST of the file itself
    /// to the route, signed as a download is: refused once with a token the
    /// server revoked, it renews and goes again with the new bearer.
    @MainActor
    func testAnUploadRefusedOnceRenewsAndGoesAgainWithTheNewBearer() async throws {
        let (bridge, file, session, dashboardID) = try uploadFixture()
        defer {
            bridge.invalidate()
            try? FileManager.default.removeItem(at: file)
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        }
        var uploads: [(method: String?, type: String?, bearer: String?)] = []
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/plugins/conduit_push/studio/films/a1/upload":
                uploads.append((request.httpMethod, request.value(forHTTPHeaderField: "Content-Type"),
                                request.value(forHTTPHeaderField: "Authorization")))
                return uploads.count == 1 ? (401, ["detail": "Unauthorized"]) : (200, ["ok": true, "kept": "own.mov"])
            default:
                throw URLError(.badURL)
            }
        }

        let answer = try await bridge.uploadFile(
            path: "/api/plugins/conduit_push/studio/films/a1/upload?name=own.mov", file: file, session: session
        )

        XCTAssertEqual(answer["kept"] as? String, "own.mov")
        XCTAssertEqual(uploads.map(\.bearer), ["Bearer old-access", "Bearer new-access"])
        XCTAssertEqual(uploads.map(\.method), ["POST", "POST"])
        XCTAssertEqual(uploads.last?.type, "application/octet-stream")
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// Refused again after the renewal, the 401 is the route's own answer,
    /// said with its words, and the renewed grant stays.
    @MainActor
    func testAnUploadRefusedAgainAfterARenewalIsTheRoutesAnswer() async throws {
        let (bridge, file, session, dashboardID) = try uploadFixture()
        defer {
            bridge.invalidate()
            try? FileManager.default.removeItem(at: file)
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        }
        var uploads = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/plugins/conduit_push/studio/films/a1/upload":
                uploads += 1
                return (401, ["detail": "This film needs its own key"])
            default:
                throw URLError(.badURL)
            }
        }

        do {
            _ = try await bridge.uploadFile(
                path: "/api/plugins/conduit_push/studio/films/a1/upload?name=own.mov", file: file, session: session
            )
            XCTFail("A refused upload must not read as sent")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(detail, "This film needs its own key")
        } catch {
            XCTFail("Expected the route's own 401, got \(error)")
        }

        XCTAssertEqual(uploads, 2)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// Sent again with the renewed sign-in and redirected to a sign-in page,
    /// an upload reads as sign-in required, as a download does.
    @MainActor
    func testAnUploadSentToSignInAfterARenewalRequiresSignIn() async throws {
        let (bridge, file, session, dashboardID) = try uploadFixture()
        defer {
            bridge.invalidate()
            try? FileManager.default.removeItem(at: file)
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)
        }
        var uploads = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/plugins/conduit_push/studio/films/a1/upload":
                uploads += 1
                return uploads == 1 ? (401, ["detail": "Unauthorized"]) : (302, [:])
            default:
                throw URLError(.badURL)
            }
        }
        NativeOAuthURLProtocolStub.location = { request in
            request.url?.path == "/api/plugins/conduit_push/studio/films/a1/upload"
                && request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access" ? "/login?next=%2F" : nil
        }
        defer { NativeOAuthURLProtocolStub.location = nil }

        do {
            _ = try await bridge.uploadFile(
                path: "/api/plugins/conduit_push/studio/films/a1/upload?name=own.mov", file: file, session: session
            )
            XCTFail("An upload sent to a sign-in page must not read as sent")
        } catch DashboardTicketBridgeError.signInRequired {
        } catch {
            XCTFail("Expected sign-in required, got \(error)")
        }

        XCTAssertEqual(uploads, 2)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
    }

    /// A bridge signed in with the old tokens, a small file to send, and a
    /// session that answers from the stub.
    @MainActor
    private func uploadFixture() throws -> (DashboardTicketBridge, URL, URLSession, UUID) {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let bridge = DashboardTicketBridge(
            baseURL: "https://hermes.example",
            dashboardID: dashboardID,
            requestAuthorizer: DashboardRequestAuthorizer(
                baseURL: "https://hermes.example",
                dashboardID: dashboardID,
                cloudflareAccess: nil,
                nativeSession: session
            )
        )
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).mov")
        try Data("clip".utf8).write(to: file)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        return (bridge, file, URLSession(configuration: configuration), dashboardID)
    }

    /// A HEAD is sent again as a GET is, and refused again keeps the grant.
    @MainActor
    func testAHeadRefusedAgainAfterARenewalKeepsTheGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var apiCalls = 0
        var bearers: [String?] = []
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                XCTAssertEqual(request.httpMethod, "HEAD")
                apiCalls += 1
                bearers.append(request.value(forHTTPHeaderField: "Authorization"))
                return (401, ["detail": "Unauthorized"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status", method: "HEAD")
            XCTFail("A route refused twice must fail the request")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("Expected the route's own 401, got \(error)")
        }

        XCTAssertEqual(apiCalls, 2)
        XCTAssertEqual(bearers, ["Bearer old-access", "Bearer new-access"])
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "new-refresh")
        session.invalidate()
    }

    /// A route refused again after a renewal whose save failed leaves the
    /// Keychain's spent copy alone (it was cleared there, #3093): the
    /// session keeps the renewed grant for this run, and the next launch's
    /// refresh, refused, is what clears the copy.
    @MainActor
    func testARouteRefusedAgainAfterAnUnsavedRenewalLeavesTheKeychainCopy() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        let failing = WriteFailingKeychainBackend()
        KeychainHelper.useBackendForTesting(failing)
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        failing.failWrites = true
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                return (401, ["detail": "Unauthorized"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("A route refused twice must fail the request")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("Expected the route's own 401, got \(error)")
        }

        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)
        XCTAssertTrue(session.matchesStoredTokens(initial))
        session.invalidate()
    }

    /// A refresh refused because another session renewed the grant while it
    /// was out keeps the renewed grant: nothing is cleared, and the request
    /// goes again with it.
    @MainActor
    func testARefusedRefreshKeepsAGrantAnotherSessionSavedMeanwhile() async throws {
        let dashboardID = UUID()
        let initial = tokens(expiresAt: 1)
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let renewed = NativeOAuthTokenSet(
            accessToken: "renewed-access", refreshToken: "renewed-refresh",
            expiresAt: 4_000_000_100, provider: "google", userID: "user"
        )
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                // The other session's renewal lands while this one is out.
                KeychainHelper.saveNativeOAuthTokens(renewed, dashboardID: dashboardID)
                return (401, ["error": "refresh_token_reused"])
            case "/api/status":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer renewed-access")
                return (200, ["ok": true])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        let response = try await session.requestJSON(path: "/api/status")

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), renewed)
        session.invalidate()
    }

    @MainActor
    func testRejectedRefreshClearsOnlyThisDashboardTokens() async throws {
        let dashboardID = UUID()
        let otherID = UUID()
        let expired = tokens(expiresAt: 1)
        KeychainHelper.saveNativeOAuthTokens(expired, dashboardID: dashboardID)
        KeychainHelper.saveNativeOAuthTokens(tokens(access: "other"), dashboardID: otherID)
        NativeOAuthURLProtocolStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/auth/native/refresh")
            return (401, ["error": "session_expired"])
        }
        let session = NativeOAuthSession(tokens: expired, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/status")
            XCTFail("Rejected refresh must require sign-in")
        } catch DashboardTicketBridgeError.signInRequired {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: otherID)?.accessToken, "other")
        session.invalidate()
    }

    @MainActor
    func testPermission403DoesNotRefreshOrClearTokens() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var calls = 0
        NativeOAuthURLProtocolStub.handler = { _ in
            calls += 1
            return (403, ["detail": "forbidden"])
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())

        do {
            _ = try await session.requestJSON(path: "/api/admin")
            XCTFail("A permission failure must propagate")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 403)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)
        session.invalidate()
    }

    /// Hermes refuses a sensitive or unreadable file with 403, its sign-in
    /// still good. The download reports Hermes' reason and leaves the grant
    /// alone: no refresh, nothing cleared from the Keychain.
    @MainActor
    func testRefusedFileDownloadDoesNotRefreshOrClearTokens() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var downloads = 0
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/fs/download":
                downloads += 1
                return (403, ["detail": "Access to sensitive files is not allowed"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let bridge = DashboardTicketBridge(
            baseURL: "https://hermes.example",
            dashboardID: dashboardID,
            requestAuthorizer: DashboardRequestAuthorizer(
                baseURL: "https://hermes.example",
                dashboardID: dashboardID,
                cloudflareAccess: nil,
                nativeSession: session
            )
        )
        defer { bridge.invalidate() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            _ = try await bridge.downloadFile(
                path: "/api/fs/download?path=%2Froot%2F.env",
                filename: ".env",
                into: root,
                session: URLSession(configuration: configuration)
            )
            XCTFail("A refused file must not download")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(detail, "Access to sensitive files is not allowed")
        } catch {
            XCTFail("Expected Hermes' refusal, got \(error)")
        }
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(refreshCalls, 0)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)
        XCTAssertTrue(session.matchesStoredTokens(initial))
    }

    /// A download's error body is read as a JSON request's is: Hermes'
    /// reason under `error` or `message` shows too, not only `detail`.
    @MainActor
    func testAFileDownloadsErrorReadsTheKeysTheJSONRequestsRead() async throws {
        let dashboardID = UUID()
        let initial = tokens()
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        var downloads = 0
        var refreshCalls = 0
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshCalls += 1
                return (200, [
                    "access_token": "new-access", "refresh_token": "new-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/fs/download":
                downloads += 1
                return (404, ["error": "No such file"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        let bridge = DashboardTicketBridge(
            baseURL: "https://hermes.example",
            dashboardID: dashboardID,
            requestAuthorizer: DashboardRequestAuthorizer(
                baseURL: "https://hermes.example",
                dashboardID: dashboardID,
                cloudflareAccess: nil,
                nativeSession: session
            )
        )
        defer { bridge.invalidate() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeOAuthURLProtocolStub.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            _ = try await bridge.downloadFile(
                path: "/api/fs/download?path=%2Froot%2Fgone.mp4",
                filename: "gone.mp4",
                into: root,
                session: URLSession(configuration: configuration)
            )
            XCTFail("A refused file must not download")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(detail, "No such file")
        } catch {
            XCTFail("Expected Hermes' refusal, got \(error)")
        }
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(refreshCalls, 0)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), initial)
        XCTAssertTrue(session.matchesStoredTokens(initial))
    }

    /// An active (non-invalidated) session whose in-flight refresh returns after
    /// an interactive sign-in or another session already wrote a newer grant to
    /// Keychain keeps that newer grant in Keychain and adopts it instead of
    /// overwriting it with the refresh's rotated tokens.
    @MainActor
    func testAnActiveSessionsRefreshPreservesANewerGrantSavedMeanwhile() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let initial = tokens(access: "old-access")
        KeychainHelper.saveNativeOAuthTokens(initial, dashboardID: dashboardID)
        let newer = NativeOAuthTokenSet(
            accessToken: "newer-access",
            refreshToken: "newer-refresh",
            expiresAt: 4_000_000_200,
            provider: "google",
            userID: "user"
        )
        final class Rotations: @unchecked Sendable { var ids: [UUID] = [] }
        let rotated = Rotations()
        let observer = NotificationCenter.default.addObserver(forName: .nativeOAuthTokensRotated, object: nil, queue: nil) { note in
            if let id = note.userInfo?["dashboardID"] as? UUID, id == dashboardID { rotated.ids.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let refreshSent = expectation(description: "refresh in flight")
        let release = DispatchSemaphore(value: 0)
        var statusAuthHeaders: [String?] = []
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshSent.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "rotated-access", "refresh_token": "rotated-refresh",
                    "expires_at": 4_000_000_100, "provider": "google", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                statusAuthHeaders.append(header)
                return header == "Bearer newer-access" ? (200, ["ok": true]) : (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        let session = NativeOAuthSession(tokens: initial, dashboardID: dashboardID, client: makeClient())
        defer { session.invalidate() }

        let requestTask = Task { @MainActor in
            try await session.requestJSON(path: "/api/status")
        }

        await fulfillment(of: [refreshSent], timeout: 5)
        // Session is NOT invalidated; a newer grant arrives in Keychain while refresh is in flight.
        XCTAssertTrue(KeychainHelper.saveNativeOAuthTokens(newer, dashboardID: dashboardID))
        release.signal()

        let response = try await requestTask.value
        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(statusAuthHeaders, ["Bearer old-access", "Bearer newer-access"])
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), newer)
        XCTAssertTrue(session.matchesStoredTokens(newer))
        XCTAssertEqual(rotated.ids, [], "discarded rotated grant must not post rotation notification")
    }

    /// When a DIFFERENT account (`userID` or `provider` differs) moves into
    /// Keychain, an outgoing session must preserve the new account's grant in
    /// Keychain and cancel its pending request instead of adopting the new
    /// account's token and replaying under it.
    @MainActor
    func testRefreshWithDifferentAccountInKeychainPreservesNewAccountAndCancelsOutgoingRequest() async throws {
        // 1. In-flight refresh of `alice` when `bob` moves into Keychain.
        do {
            let dashboardID = UUID()
            defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
            let aliceInitial = NativeOAuthTokenSet(
                accessToken: "alice-old-access",
                refreshToken: "alice-old-refresh",
                expiresAt: 4_000_000_000,
                provider: "google",
                userID: "alice"
            )
            let bobGrant = NativeOAuthTokenSet(
                accessToken: "bob-access",
                refreshToken: "bob-refresh",
                expiresAt: 4_000_000_200,
                provider: "google",
                userID: "bob"
            )
            KeychainHelper.saveNativeOAuthTokens(aliceInitial, dashboardID: dashboardID)

            let refreshSent = expectation(description: "alice refresh in flight")
            let release = DispatchSemaphore(value: 0)
            var statusAuthHeaders: [String?] = []
            NativeOAuthURLProtocolStub.handler = { request in
                switch request.url?.path {
                case "/auth/native/refresh":
                    refreshSent.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                    return (200, [
                        "access_token": "alice-rotated-access", "refresh_token": "alice-rotated-refresh",
                        "expires_at": 4_000_000_100, "provider": "google", "user_id": "alice",
                    ])
                case "/api/status":
                    let header = request.value(forHTTPHeaderField: "Authorization")
                    statusAuthHeaders.append(header)
                    return (401, ["detail": "expired"])
                default:
                    throw URLError(.badURL)
                }
            }
            defer { release.signal() }

            let session = NativeOAuthSession(tokens: aliceInitial, dashboardID: dashboardID, client: makeClient())
            defer { session.invalidate() }

            let requestTask = Task { @MainActor in
                try await session.requestJSON(path: "/api/status")
            }

            await fulfillment(of: [refreshSent], timeout: 5)
            XCTAssertTrue(KeychainHelper.saveNativeOAuthTokens(bobGrant, dashboardID: dashboardID))
            release.signal()

            do {
                _ = try await requestTask.value
                XCTFail("Outgoing session for alice must cancel instead of replaying as bob")
            } catch is CancellationError {
                // Expected: outgoing request cancelled rather than replayed under bob's token.
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            XCTAssertEqual(statusAuthHeaders, ["Bearer alice-old-access"], "Must never replay request under bob's token")
            XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), bobGrant)
            XCTAssertFalse(session.matchesStoredTokens(bobGrant))
        }

        // 2. Pre-refresh adoption when a different provider moved into Keychain.
        do {
            let dashboardID = UUID()
            defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
            let aliceGoogle = NativeOAuthTokenSet(
                accessToken: "alice-google-access",
                refreshToken: "alice-google-refresh",
                expiresAt: 1, // expired -> triggers refresh before sending
                provider: "google",
                userID: "alice"
            )
            let aliceGithub = NativeOAuthTokenSet(
                accessToken: "alice-github-access",
                refreshToken: "alice-github-refresh",
                expiresAt: 4_000_000_200,
                provider: "github",
                userID: "alice"
            )
            KeychainHelper.saveNativeOAuthTokens(aliceGithub, dashboardID: dashboardID)

            var requestsMade = 0
            NativeOAuthURLProtocolStub.handler = { _ in
                requestsMade += 1
                return (200, ["ok": true])
            }
            let session = NativeOAuthSession(tokens: aliceGoogle, dashboardID: dashboardID, client: makeClient())
            defer { session.invalidate() }

            do {
                _ = try await session.requestJSON(path: "/api/status")
                XCTFail("Pre-refresh adoption must reject a different provider")
            } catch is CancellationError {
                // Expected.
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            XCTAssertEqual(requestsMade, 0, "Must neither refresh nor send under the other provider's grant")
            XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), aliceGithub)
        }

        // 3. 401 refresh refusal when a different user moved into Keychain.
        do {
            let dashboardID = UUID()
            defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
            let aliceInitial = NativeOAuthTokenSet(
                accessToken: "alice-old-access",
                refreshToken: "alice-old-refresh",
                expiresAt: 4_000_000_000,
                provider: "google",
                userID: "alice"
            )
            let bobGrant = NativeOAuthTokenSet(
                accessToken: "bob-access",
                refreshToken: "bob-refresh",
                expiresAt: 4_000_000_200,
                provider: "google",
                userID: "bob"
            )
            KeychainHelper.saveNativeOAuthTokens(aliceInitial, dashboardID: dashboardID)

            let refreshSent = expectation(description: "alice refresh 401 in flight")
            let release = DispatchSemaphore(value: 0)
            var statusAuthHeaders: [String?] = []
            NativeOAuthURLProtocolStub.handler = { request in
                switch request.url?.path {
                case "/auth/native/refresh":
                    refreshSent.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                    return (401, ["detail": "revoked"])
                case "/api/status":
                    statusAuthHeaders.append(request.value(forHTTPHeaderField: "Authorization"))
                    return (401, ["detail": "expired"])
                default:
                    throw URLError(.badURL)
                }
            }
            defer { release.signal() }

            let session = NativeOAuthSession(tokens: aliceInitial, dashboardID: dashboardID, client: makeClient())
            defer { session.invalidate() }

            let requestTask = Task { @MainActor in
                try await session.requestJSON(path: "/api/status")
            }

            await fulfillment(of: [refreshSent], timeout: 5)
            XCTAssertTrue(KeychainHelper.saveNativeOAuthTokens(bobGrant, dashboardID: dashboardID))
            release.signal()

            do {
                _ = try await requestTask.value
                XCTFail("401 refresh refusal with bob in Keychain must cancel instead of replaying as bob")
            } catch is CancellationError {
                // Expected.
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            XCTAssertEqual(statusAuthHeaders, ["Bearer alice-old-access"])
            XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), bobGrant)
        }
    }

    /// If an in-flight refresh rotates the Keychain grant from A to A1 while
    /// `NativeOAuthLoginModel.run` is suspended inside `client.exchange(...)`,
    /// `previousTokens` captures the live A1 grant rather than the stale A
    /// that existed before the exchange started.
    @MainActor
    func testExchangeCapturesGrantRotatedByInFlightRefreshAsPreviousTokens() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let exchangeInFlight = expectation(description: "exchange request in flight")
        let releaseExchange = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPServer.start { request in
            switch (request.method, request.path) {
            case ("POST", "/auth/native/token"):
                exchangeInFlight.fulfill()
                _ = releaseExchange.wait(timeout: .now() + 5)
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-b","refresh_token":"refresh-b","expires_at":4000000200,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("POST", "/auth/native/refresh"):
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-a1","refresh_token":"refresh-a1","expires_at":4000000100,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("GET", "/api/status"):
                if request.headers["authorization"] == "Bearer access-a1" {
                    return .json(status: 200, body: #"{"ok":true}"#)
                }
                return .json(status: 401, body: #"{"detail":"expired"}"#)
            case ("POST", "/api/auth/ws-ticket"):
                return .json(status: 200, body: #"{"ticket":"ticket-b"}"#)
            default:
                return .json(status: 404, body: #"{"detail":"Not Found"}"#)
            }
        }
        defer {
            releaseExchange.signal()
            server.stop()
        }
        let baseURL = "http://127.0.0.1:\(server.port)"

        let loginModel = NativeOAuthLoginModel()
        let loginTask = Task { @MainActor in
            try await loginModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: false
            )
        }

        for _ in 0..<200 where loginModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizeURL = try XCTUnwrap(loginModel.authorizeURL)
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        let redirectURI = try XCTUnwrap(query["redirect_uri"])
        let state = try XCTUnwrap(query["state"])
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=one-time-code&state=\(state)"))

        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackSession.data(from: callbackURL)
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)

        await fulfillment(of: [exchangeInFlight], timeout: 5)

        // While exchange is suspended, an active session completes a refresh A -> A1.
        let existingSession = NativeOAuthSession(
            tokens: grantA,
            dashboardID: dashboardID,
            client: NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: nil)
        )
        defer { existingSession.invalidate() }
        let status = try await existingSession.requestJSON(path: "/api/status")
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "refresh-a1")

        releaseExchange.signal()
        let result = try await loginTask.value
        XCTAssertEqual(result.ticket, "ticket-b")
        XCTAssertEqual(result.tokens.accessToken, "access-b")
        XCTAssertEqual(result.tokens.refreshToken, "refresh-b")
        XCTAssertEqual(result.previousTokens?.accessToken, "access-a1")
        XCTAssertEqual(result.previousTokens?.refreshToken, "refresh-a1")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), result.tokens)
    }

    /// When `mintTicket()` fails transiently with HTTP 503 during an explicit
    /// Sign In Again (`reuseExistingGrant: false`), the existing Keychain grant
    /// `A` must remain untouched instead of being overwritten by the unverified
    /// grant `B`.
    @MainActor
    func testMintTicket503DuringSignInAgainLeavesExistingGrantUntouched() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let server = try LoopbackHTTPServer.start { request in
            switch (request.method, request.path) {
            case ("POST", "/auth/native/token"):
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-b","refresh_token":"refresh-b","expires_at":4000000200,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("POST", "/api/auth/ws-ticket"):
                return .json(status: 503, body: #"{"detail":"Service Unavailable"}"#)
            default:
                return .json(status: 404, body: #"{"detail":"Not Found"}"#)
            }
        }
        defer { server.stop() }
        let baseURL = "http://127.0.0.1:\(server.port)"

        let loginModel = NativeOAuthLoginModel()
        let loginTask = Task { @MainActor in
            try await loginModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: false
            )
        }

        for _ in 0..<200 where loginModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizeURL = try XCTUnwrap(loginModel.authorizeURL)
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        let redirectURI = try XCTUnwrap(query["redirect_uri"])
        let state = try XCTUnwrap(query["state"])
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=one-time-code&state=\(state)"))

        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackSession.data(from: callbackURL)
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)

        do {
            _ = try await loginTask.value
            XCTFail("Expected HTTP 503 from ws-ticket to fail login")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 503)
        } catch {
            XCTFail("Expected DashboardTicketBridgeError.http(503), got \(error)")
        }

        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantA,
            "Transient 503 during mintTicket must leave existing grant A untouched in Keychain"
        )
    }

    /// If an active session refreshes `A -> A1` while `NativeOAuthLoginModel.run`
    /// is suspended inside `session.mintTicket()`, `previousTokens` must capture
    /// the live rotated grant `A1` (not the spent grant `A`) atomically when
    /// committing `B` to Keychain.
    @MainActor
    func testMintTicketInFlightRefreshRotationCapturesRotatedGrantAsPreviousTokens() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let mintInFlight = expectation(description: "ws-ticket request in flight")
        let releaseMint = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPServer.start { request in
            switch (request.method, request.path) {
            case ("POST", "/auth/native/token"):
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-b","refresh_token":"refresh-b","expires_at":4000000200,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("POST", "/auth/native/refresh"):
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-a1","refresh_token":"refresh-a1","expires_at":4000000100,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("GET", "/api/status"):
                if request.headers["authorization"] == "Bearer access-a1" {
                    return .json(status: 200, body: #"{"ok":true}"#)
                }
                return .json(status: 401, body: #"{"detail":"expired"}"#)
            case ("POST", "/api/auth/ws-ticket"):
                XCTAssertEqual(request.headers["authorization"], "Bearer access-b")
                mintInFlight.fulfill()
                _ = releaseMint.wait(timeout: .now() + 5)
                return .json(status: 200, body: #"{"ticket":"ticket-b"}"#)
            default:
                return .json(status: 404, body: #"{"detail":"Not Found"}"#)
            }
        }
        defer {
            releaseMint.signal()
            server.stop()
        }
        let baseURL = "http://127.0.0.1:\(server.port)"

        let loginModel = NativeOAuthLoginModel()
        let loginTask = Task { @MainActor in
            try await loginModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: false
            )
        }

        for _ in 0..<200 where loginModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizeURL = try XCTUnwrap(loginModel.authorizeURL)
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        let redirectURI = try XCTUnwrap(query["redirect_uri"])
        let state = try XCTUnwrap(query["state"])
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=one-time-code&state=\(state)"))

        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackSession.data(from: callbackURL)
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)

        await fulfillment(of: [mintInFlight], timeout: 5)

        // Keychain must still hold grant A while ws-ticket is in flight, so the
        // active session's refresh rotates A -> A1 cleanly into Keychain.
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantA)
        let existingSession = NativeOAuthSession(
            tokens: grantA,
            dashboardID: dashboardID,
            client: NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: nil)
        )
        defer { existingSession.invalidate() }
        let status = try await existingSession.requestJSON(path: "/api/status")
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)?.refreshToken, "refresh-a1")

        releaseMint.signal()
        let result = try await loginTask.value
        XCTAssertEqual(result.ticket, "ticket-b")
        XCTAssertEqual(result.tokens.accessToken, "access-b")
        XCTAssertEqual(result.tokens.refreshToken, "refresh-b")
        XCTAssertEqual(
            result.previousTokens?.accessToken,
            "access-a1",
            "previousTokens must capture rotated grant A1 rather than spent grant A"
        )
        XCTAssertEqual(result.previousTokens?.refreshToken, "refresh-a1")
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), result.tokens)
    }

    /// If a newer grant replaces `result.tokens` while activation is suspended
    /// and later fails, rollback must leave the newer grant untouched.
    @MainActor
    func testFailedActivationRollbackNeverOverwritesANewerStoredGrant() async throws {
        let suite = "NativeOAuthTests.rollback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: baseURL)
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        let grantC = NativeOAuthTokenSet(
            accessToken: "access-c",
            refreshToken: "refresh-c",
            expiresAt: 4_000_000_300,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantB, dashboardID: dashboard.id)
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboard.id) }

        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    // Another sign-in commits grant C before this activation fails.
                    KeychainHelper.saveNativeOAuthTokens(grantC, dashboardID: dashboard.id)
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let outcome = await appState.performConnectionRepair(.nativeOAuth(
            result: NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA1),
            baseURL: baseURL,
            configuration: ConnectionSetupResult(serverURL: baseURL, username: "", password: "")
        ))
        guard case .failed = outcome else {
            return XCTFail("Expected failed activation, got \(outcome)")
        }
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboard.id),
            grantC,
            "Rollback must restore previousTokens only if Keychain still holds candidate grant B"
        )
    }

    /// When a refresh on grant `A` is still in flight as `NativeOAuthLoginModel.run`
    /// finishes `session.mintTicket()`, commit must wait for the in-flight refresh
    /// to finish so `previousTokens` captures `A1` (not spent `A`), and a subsequent
    /// activation failure restores `A1`.
    @MainActor
    func testSignInAgainWaitsForInFlightRefreshBeforeCapturingPreviousTokens() async throws {
        let suite = "NativeOAuthTests.inFlightBeforeCommit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "existing refresh in flight")
        let mintCompleted = expectation(description: "candidate ws-ticket minted")
        let releaseRefresh = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPServer.start { request in
            switch (request.method, request.path) {
            case ("POST", "/auth/native/token"):
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-b","refresh_token":"refresh-b","expires_at":4000000200,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("POST", "/auth/native/refresh"):
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return .json(
                    status: 200,
                    body: #"{"access_token":"access-a1","refresh_token":"refresh-a1","expires_at":4000000100,"provider":"self-hosted","user_id":"user"}"#
                )
            case ("GET", "/api/status"):
                if request.headers["authorization"] == "Bearer access-a1" {
                    return .json(status: 200, body: #"{"ok":true}"#)
                }
                return .json(status: 401, body: #"{"detail":"expired"}"#)
            case ("POST", "/api/auth/ws-ticket"):
                XCTAssertEqual(request.headers["authorization"], "Bearer access-b")
                mintCompleted.fulfill()
                return .json(status: 200, body: #"{"ticket":"ticket-b"}"#)
            default:
                return .json(status: 404, body: #"{"detail":"Not Found"}"#)
            }
        }
        defer {
            releaseRefresh.signal()
            server.stop()
        }
        let baseURL = "http://127.0.0.1:\(server.port)"

        // Start a refresh on grant A and hold it in flight across the entire Sign In Again flow.
        let existingSession = NativeOAuthSession(
            tokens: grantA,
            dashboardID: dashboardID,
            client: NativeOAuthAPIClient(baseURL: baseURL, cloudflareAccess: nil)
        )
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let loginModel = NativeOAuthLoginModel()
        let loginTask = Task { @MainActor in
            try await loginModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: false
            )
        }

        for _ in 0..<200 where loginModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizeURL = try XCTUnwrap(loginModel.authorizeURL)
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        let redirectURI = try XCTUnwrap(query["redirect_uri"])
        let state = try XCTUnwrap(query["state"])
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=one-time-code&state=\(state)"))

        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackSession.data(from: callbackURL)
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)

        await fulfillment(of: [mintCompleted], timeout: 5)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantA,
            "Commit must wait for the in-flight refresh before snapshotting previousTokens"
        )

        releaseRefresh.signal()
        let status = try await existingRequestTask.value
        XCTAssertEqual(status["ok"] as? Bool, true)
        let result = try await loginTask.value
        XCTAssertEqual(result.tokens, grantB)
        XCTAssertEqual(result.previousTokens, grantA1)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB)

        // Now fail socket activation and verify rollback restores A1, never spent A.
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in throw URLError(.cannotConnectToHost) }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )
        let outcome = await appState.performConnectionRepair(.nativeOAuth(
            result: result,
            baseURL: baseURL,
            configuration: ConnectionSetupResult(serverURL: baseURL, username: "", password: "")
        ))
        guard case .failed = outcome else {
            return XCTFail("Expected failed activation, got \(outcome)")
        }
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantA1,
            "Rollback must restore rotated grant A1 rather than spent grant A"
        )
    }

    /// Even if a refresh on grant `A` started before grant `B` was committed and
    /// lands AFTER `B` is already in Keychain (so the refresh preserves `B` and
    /// discards `A1`), a subsequent activation failure must substitute `A1` for
    /// spent `A` instead of restoring the spent grant over `B`.
    @MainActor
    func testPostCommitRefreshCompletionSubstitutesRotatedGrantOnActivationRollback() async throws {
        let suite = "NativeOAuthTests.postCommitRefresh.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "refresh in flight before commit")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "access-a1", "refresh_token": "refresh-a1",
                    "expires_at": 4_000_000_100, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                if header == "Bearer access-b" || header == "Bearer access-a1" {
                    return (200, ["ok": true])
                }
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { releaseRefresh.signal() }

        let existingSession = NativeOAuthSession(tokens: grantA, dashboardID: dashboardID, client: makeClient())
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    // Grant B is now committed while the pre-commit refresh for A is still in flight.
                    XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB)
                    // Let the refresh complete AFTER commit B: it sees stored (B) != current (A),
                    // preserves B in Keychain, and records A -> A1 for rollback.
                    releaseRefresh.signal()
                    let status = try await existingRequestTask.value
                    XCTAssertEqual(status["ok"] as? Bool, true)
                    XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB)
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let outcome = await appState.performConnectionRepair(.nativeOAuth(
            result: NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
            baseURL: baseURL,
            configuration: ConnectionSetupResult(serverURL: baseURL, username: "", password: "")
        ))
        guard case .failed = outcome else {
            return XCTFail("Expected failed activation, got \(outcome)")
        }
        let finalGrant = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        XCTAssertNotEqual(finalGrant, grantA, "Rollback must never restore spent grant A")
        XCTAssertEqual(finalGrant, grantA1, "Rollback must substitute rotated grant A1")
    }

    /// If activation fails while a pre-commit refresh for `A` is STILL in flight,
    /// rollback waits for that refresh to settle and restores rotated `A1`
    /// rather than writing spent `A`.
    @MainActor
    func testRollbackWaitsForStillInFlightRefreshAndRestoresRotatedGrant() async throws {
        let suite = "NativeOAuthTests.rollbackWaitsRefresh.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "refresh in flight across rollback")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "access-a1", "refresh_token": "refresh-a1",
                    "expires_at": 4_000_000_100, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                if header == "Bearer access-b" || header == "Bearer access-a1" {
                    return (200, ["ok": true])
                }
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { releaseRefresh.signal() }

        let existingSession = NativeOAuthSession(tokens: grantA, dashboardID: dashboardID, client: makeClient())
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    // Release the in-flight refresh slightly after activation fails so
                    // rollback enters while refresh(A) is still running.
                    Task.detached {
                        try? await Task.sleep(for: .milliseconds(40))
                        releaseRefresh.signal()
                    }
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let outcome = await appState.performConnectionRepair(.nativeOAuth(
            result: NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
            baseURL: baseURL,
            configuration: ConnectionSetupResult(serverURL: baseURL, username: "", password: "")
        ))
        guard case .failed = outcome else {
            return XCTFail("Expected failed activation, got \(outcome)")
        }
        let status = try await existingRequestTask.value
        XCTAssertEqual(status["ok"] as? Bool, true)
        let finalGrant = KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID)
        XCTAssertNotEqual(finalGrant, grantA, "Rollback must never restore spent grant A")
        XCTAssertEqual(finalGrant, grantA1, "Rollback must wait for the in-flight refresh and restore rotated grant A1")
    }

    /// If the failed candidate grant `B` itself rotates `B -> B1` during
    /// activation before socket connection fails, rollback must still recognize
    /// `B1` as part of `B`'s lineage and restore `previousTokens` (`A`), while
    /// still leaving unrelated newer sign-ins (`C`) untouched.
    @MainActor
    func testFailedActivationRollbackRestoresPreviousGrantWhenCandidateRotatedDuringActivation() async throws {
        let suite = "NativeOAuthTests.candidateRotatedRollback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB1 = NativeOAuthTokenSet(
            accessToken: "access-b1",
            refreshToken: "refresh-b1",
            expiresAt: 4_000_000_300,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                return (200, [
                    "access_token": "access-b1", "refresh_token": "refresh-b1",
                    "expires_at": 4_000_000_300, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                return header == "Bearer access-b1" ? (200, ["ok": true]) : (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }

        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    // Candidate B is committed in Keychain; a startup read rotates B -> B1
                    // before the WebSocket upgrade fails.
                    XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB)
                    let candidateSession = NativeOAuthSession(tokens: grantB, dashboardID: dashboardID, client: self.makeClient())
                    defer { candidateSession.invalidate() }
                    let status = try await candidateSession.requestJSON(path: "/api/status")
                    XCTAssertEqual(status["ok"] as? Bool, true)
                    XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB1)
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let outcome = await appState.performConnectionRepair(.nativeOAuth(
            result: NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
            baseURL: baseURL,
            configuration: ConnectionSetupResult(serverURL: baseURL, username: "", password: "")
        ))
        guard case .failed = outcome else {
            return XCTFail("Expected failed activation, got \(outcome)")
        }
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantA,
            "Rollback must recognize candidate rotation B -> B1 and restore previous grant A"
        )
    }

    /// On a fresh sign-in (no existing Keychain grant), a transient 503 during
    /// `mintTicket()` persists the exchanged grant to Keychain so the next
    /// ordinary sign-in (`reuseExistingGrant: true`) mints a ticket without
    /// reopening the browser; a confirmed `signInRequired` rejection still
    /// persists nothing.
    @MainActor
    func testFreshSignInMintTicket503RetainsExchangedGrantForNextOrdinarySignIn() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID)

        var mintAttempts = 0
        var exchangeAttempts = 0
        let server = try LoopbackHTTPServer.start { request in
            switch (request.method, request.path) {
            case ("POST", "/auth/native/token"):
                exchangeAttempts += 1
                return .json(
                    status: 200,
                    body: #"{"access_token":"fresh-access","refresh_token":"fresh-refresh","expires_at":4000000200,"provider":"self-hosted","user_id":"alice"}"#
                )
            case ("POST", "/api/auth/ws-ticket"):
                mintAttempts += 1
                if mintAttempts == 1 {
                    return .json(status: 503, body: #"{"detail":"Service Unavailable"}"#)
                }
                return .json(status: 200, body: #"{"ticket":"fresh-ticket"}"#)
            default:
                return .json(status: 404, body: #"{"detail":"Not Found"}"#)
            }
        }
        defer { server.stop() }
        let baseURL = "http://127.0.0.1:\(server.port)"

        let firstModel = NativeOAuthLoginModel()
        let firstTask = Task { @MainActor in
            try await firstModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: true
            )
        }
        for _ in 0..<200 where firstModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizeURL = try XCTUnwrap(firstModel.authorizeURL)
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        let redirectURI = try XCTUnwrap(query["redirect_uri"])
        let state = try XCTUnwrap(query["state"])
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=fresh-code&state=\(state)"))
        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let (_, callbackResponse) = try await callbackSession.data(from: callbackURL)
        XCTAssertEqual((callbackResponse as? HTTPURLResponse)?.statusCode, 200)

        do {
            _ = try await firstTask.value
            XCTFail("Expected HTTP 503 from ws-ticket")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 503)
        } catch {
            XCTFail("Expected DashboardTicketBridgeError.http(503), got \(error)")
        }

        let savedAfter503 = try XCTUnwrap(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID))
        XCTAssertEqual(savedAfter503.accessToken, "fresh-access")
        XCTAssertEqual(savedAfter503.refreshToken, "fresh-refresh")

        // Next ordinary sign-in reuses the persisted grant without opening the browser.
        let retryModel = NativeOAuthLoginModel()
        let result = try await retryModel.run(
            baseURL: baseURL,
            cloudflareAccess: nil,
            provider: "self-hosted",
            dashboardID: dashboardID,
            reuseExistingGrant: true
        )
        XCTAssertNil(retryModel.authorizeURL, "Retry must reuse the durable grant without opening the browser")
        XCTAssertEqual(result.ticket, "fresh-ticket")
        XCTAssertEqual(exchangeAttempts, 1)
        XCTAssertEqual(mintAttempts, 2)
    }

    /// Rolling back a failed `connectWithNativeOAuth` must cancel any reconnect
    /// timer armed by the failed `connect` BEFORE awaiting in-flight refresh
    /// settlement, so a scheduled retry cannot fire mid-rollback against the
    /// candidate grant still sitting in Keychain.
    @MainActor
    func testConnectWithNativeOAuthRollbackCancelsScheduledReconnectBeforeSettlingRefreshes() async throws {
        let suite = "NativeOAuthTests.rollbackCancelsReconnect.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "pre-commit refresh in flight")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "access-a1", "refresh_token": "refresh-a1",
                    "expires_at": 4_000_000_100, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                if header == "Bearer access-b" || header == "Bearer access-a1" {
                    return (200, ["ok": true])
                }
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { releaseRefresh.signal() }

        let existingSession = NativeOAuthSession(tokens: grantA, dashboardID: dashboardID, client: makeClient())
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let reconnectCancelled = expectation(description: "scheduled reconnect cancelled before settle completes")
        var scheduledCount = 0
        var cancelledCount = 0
        var reconnectExecutions = 0

        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            reconnectScheduler: { _, _ in
                scheduledCount += 1
                var isCancelled = false
                return {
                    if !isCancelled {
                        isCancelled = true
                        cancelledCount += 1
                        if cancelledCount == 1 {
                            reconnectCancelled.fulfill()
                        }
                    }
                }
            },
            reconnectExecutor: { _ in
                reconnectExecutions += 1
            },
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let connectTask = Task { @MainActor in
            await appState.connectWithNativeOAuth(
                NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
                baseURL: baseURL
            )
        }

        // The reconnect timer armed by the failed connect() must be cancelled
        // while the pre-commit refresh is still held in flight.
        await fulfillment(of: [reconnectCancelled], timeout: 5)
        XCTAssertEqual(scheduledCount, 1)
        XCTAssertEqual(cancelledCount, 1)
        XCTAssertEqual(reconnectExecutions, 0)

        releaseRefresh.signal()
        let connected = await connectTask.value
        let status = try await existingRequestTask.value
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertFalse(connected, "Failed activation must report false")
        XCTAssertFalse(appState.isConnected, "No live connection should exist after rollback")
        XCTAssertEqual(reconnectExecutions, 0)
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantA1,
            "Keychain must end on the rotated previous grant A1"
        )
    }

    /// If an external reconnect (for example, foreground recovery or a manual
    /// retry) succeeds on the candidate grant while `restoreNativeOAuthTokens`
    /// is awaiting in-flight refresh settlement, rollback must skip overwriting
    /// Keychain and `connectWithNativeOAuth` must return `true` so sign-in
    /// result, live connection, and Keychain all agree.
    @MainActor
    func testConnectWithNativeOAuthRollbackKeepsCandidateWhenReconnectSucceedsDuringSettleWait() async throws {
        let suite = "NativeOAuthTests.rollbackLiveCandidate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "pre-commit refresh in flight")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "access-a1", "refresh_token": "refresh-a1",
                    "expires_at": 4_000_000_100, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                if header == "Bearer access-b" || header == "Bearer access-a1" {
                    return (200, ["ok": true])
                }
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { releaseRefresh.signal() }

        let existingSession = NativeOAuthSession(tokens: grantA, dashboardID: dashboardID, client: makeClient())
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let rollbackEntered = expectation(description: "rollback cancelled scheduled reconnect and entered settle wait")
        var cancelledOnce = false
        var connectAttempts = 0

        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            profileDiscoveryLoader: { ["profiles": [["name": "default"]]] },
            reconnectScheduler: { _, _ in
                return {
                    if !cancelledOnce {
                        cancelledOnce = true
                        rollbackEntered.fulfill()
                    }
                }
            },
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    connectAttempts += 1
                    if connectAttempts == 1 {
                        throw URLError(.cannotConnectToHost)
                    }
                },
                loadCatalog: { _, _ in [] },
                mintTicket: { _ in "ticket-b-reconnected" }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let connectTask = Task { @MainActor in
            await appState.connectWithNativeOAuth(
                NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
                baseURL: baseURL
            )
        }

        // Wait until rollback has entered its settle wait while refresh(A) is still held.
        await fulfillment(of: [rollbackEntered], timeout: 5)
        XCTAssertFalse(appState.isConnected)

        // Fire an explicit reconnect during the settle wait; it succeeds using
        // the candidate grant B currently in Keychain.
        await appState.reconnect()
        XCTAssertTrue(appState.isConnected)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantB)

        // Release the held refresh and let rollback resume.
        releaseRefresh.signal()
        let connected = await connectTask.value
        let status = try await existingRequestTask.value
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertTrue(connected, "Sign-in result must return true when the candidate grant became live during rollback settle")
        XCTAssertTrue(appState.isConnected, "Live connection on candidate grant must stay connected")
        XCTAssertEqual(
            KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID),
            grantB,
            "Rollback must keep live candidate grant B in Keychain rather than overwriting with A1"
        )
    }

    /// `restoreSupersededGrant` notifies `.nativeOAuthTokensRotated` only when
    /// the Keychain write succeeds and actually changes the stored grant.
    @MainActor
    func testRestoreSupersededGrantNotifiesOnlyWhenSavedGrantChanges() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )

        var notifiedDashboardIDs: [UUID] = []
        let token = NotificationCenter.default.addObserver(
            forName: .nativeOAuthTokensRotated,
            object: nil,
            queue: nil
        ) { note in
            if let id = note.userInfo?["dashboardID"] as? UUID {
                notifiedDashboardIDs.append(id)
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        KeychainHelper.saveNativeOAuthTokens(grantB, dashboardID: dashboardID)
        // Restoring grantA over grantB changes the stored value -> notifies once.
        XCTAssertTrue(NativeOAuthSession.restoreSupersededGrant(grantA, dashboardID: dashboardID))
        XCTAssertEqual(notifiedDashboardIDs, [dashboardID])

        // Restoring grantA again when grantA is already stored -> no duplicate notification.
        XCTAssertTrue(NativeOAuthSession.restoreSupersededGrant(grantA, dashboardID: dashboardID))
        XCTAssertEqual(notifiedDashboardIDs, [dashboardID])
    }

    /// Cancelling a session-token sign-in (`SessionTokenSignInForm.keep`) uses
    /// `restoreSupersededGrant` so restoring a superseded rotation notifies
    /// `.nativeOAuthTokensRotated` for downstream consumers like the location
    /// host pass.
    @MainActor
    func testSessionTokenCancelKeepPostsRotationNotificationWhenRestoringSupersededGrant() async throws {
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let sessionTokens = NativeOAuthTokenSet.sessionToken("st-cancel")
        NativeOAuthSession.recordSupersededGrant(
            dashboardID: dashboardID,
            previousRefreshToken: grantA.refreshToken,
            replacement: grantA1
        )
        KeychainHelper.saveNativeOAuthTokens(sessionTokens, dashboardID: dashboardID)

        var notifiedDashboardIDs: [UUID] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .nativeOAuthTokensRotated,
            object: nil,
            queue: nil
        ) { note in
            if let id = note.userInfo?["dashboardID"] as? UUID {
                notifiedDashboardIDs.append(id)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let cancelledResult = NativeOAuthLoginResult(
            tokens: sessionTokens,
            ticket: "ticket-st",
            previousTokens: grantA
        )
        XCTAssertNil(SessionTokenSignInForm.keep(cancelledResult, cancelled: true, dashboardID: dashboardID))
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantA1)
        XCTAssertEqual(notifiedDashboardIDs, [dashboardID])
    }

    /// The superseded-grant recovery cache is scoped per dashboard and pins
    /// each dashboard's still-stored Keychain predecessor (compressing its
    /// chain to the latest replacement), so rotations on other dashboards or
    /// long chains while Keychain writes fail never evict the recovery record.
    @MainActor
    func testSupersededGrantCachePreservesKeychainPredecessorAcrossOtherDashboardsAndManyRotations() async throws {
        let dashboardA = UUID()
        let dashboardB = UUID()
        defer {
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardA)
            KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardB)
        }

        let grantA0 = NativeOAuthTokenSet(
            accessToken: "a-0",
            refreshToken: "r-a-0",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "alice"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "a-1",
            refreshToken: "r-a-1",
            expiresAt: 4_000_000_001,
            provider: "self-hosted",
            userID: "alice"
        )
        // Simulate Keychain stuck on A0 while A0 -> A1 rotated.
        KeychainHelper.saveNativeOAuthTokens(grantA0, dashboardID: dashboardA)
        NativeOAuthSession.recordSupersededGrant(
            dashboardID: dashboardA,
            previousRefreshToken: grantA0.refreshToken,
            replacement: grantA1
        )

        // 80 rotations on another dashboard must not evict dashboardA's record.
        for idx in 0..<80 {
            let nextB = NativeOAuthTokenSet(
                accessToken: "b-\(idx + 1)",
                refreshToken: "r-b-\(idx + 1)",
                expiresAt: Double(4_000_000_000 + idx),
                provider: "self-hosted",
                userID: "bob"
            )
            NativeOAuthSession.recordSupersededGrant(
                dashboardID: dashboardB,
                previousRefreshToken: "r-b-\(idx)",
                replacement: nextB
            )
        }
        XCTAssertEqual(
            NativeOAuthSession.latestGrantSuperseding(grantA0, dashboardID: dashboardA),
            grantA1,
            "Rotations on other dashboards must not evict dashboardA's recovery record"
        )

        // 45 further chained rotations on dashboardA while Keychain stays stuck on A0
        // exceed the per-dashboard cap (32) yet keep A0 resolving directly to A46.
        var previous = grantA1
        for idx in 2...46 {
            let next = NativeOAuthTokenSet(
                accessToken: "a-\(idx)",
                refreshToken: "r-a-\(idx)",
                expiresAt: Double(4_000_000_000 + idx),
                provider: "self-hosted",
                userID: "alice"
            )
            NativeOAuthSession.recordSupersededGrant(
                dashboardID: dashboardA,
                previousRefreshToken: previous.refreshToken,
                replacement: next
            )
            previous = next
        }
        XCTAssertEqual(
            NativeOAuthSession.latestGrantSuperseding(grantA0, dashboardID: dashboardA),
            previous,
            "Keychain predecessor A0 must stay pinned and compressed to the latest grant across long chains"
        )
    }

    /// Rolling back a background dashboard must not invalidate/replace
    /// `dashboardTicketBridge` when a live connection to another (even
    /// unregistered) URL is active with `activeDashboardID == nil`.
    @MainActor
    func testRollbackDoesNotTearDownUnregisteredLiveConnectionBridge() async throws {
        let suite = "NativeOAuthTests.rollbackPreserveOtherBridge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: scratch)
        }
        let dashboardID = UUID()
        defer { KeychainHelper.clearNativeOAuthTokens(dashboardID: dashboardID) }
        let grantA = NativeOAuthTokenSet(
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: 4_000_000_000,
            provider: "self-hosted",
            userID: "user"
        )
        let grantA1 = NativeOAuthTokenSet(
            accessToken: "access-a1",
            refreshToken: "refresh-a1",
            expiresAt: 4_000_000_100,
            provider: "self-hosted",
            userID: "user"
        )
        let grantB = NativeOAuthTokenSet(
            accessToken: "access-b",
            refreshToken: "refresh-b",
            expiresAt: 4_000_000_200,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(grantA, dashboardID: dashboardID)

        let refreshInFlight = expectation(description: "pre-commit refresh in flight")
        let releaseRefresh = DispatchSemaphore(value: 0)
        NativeOAuthURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/auth/native/refresh":
                refreshInFlight.fulfill()
                _ = releaseRefresh.wait(timeout: .now() + 5)
                return (200, [
                    "access_token": "access-a1", "refresh_token": "refresh-a1",
                    "expires_at": 4_000_000_100, "provider": "self-hosted", "user_id": "user",
                ])
            case "/api/status":
                let header = request.value(forHTTPHeaderField: "Authorization")
                if header == "Bearer access-b" || header == "Bearer access-a1" {
                    return (200, ["ok": true])
                }
                return (401, ["detail": "expired"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { releaseRefresh.signal() }

        let existingSession = NativeOAuthSession(tokens: grantA, dashboardID: dashboardID, client: makeClient())
        defer { existingSession.invalidate() }
        let existingRequestTask = Task { @MainActor in
            try await existingSession.requestJSON(path: "/api/status")
        }
        await fulfillment(of: [refreshInFlight], timeout: 5)

        let rollbackEntered = expectation(description: "rollback entered settle wait")
        var cancelledOnce = false
        let baseURL = "https://hermes.example.test"
        let dashboard = SavedDashboard(id: dashboardID, label: "VPS", normalizedURL: baseURL)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: nil, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            reconnectScheduler: { _, _ in
                return {
                    if !cancelledOnce {
                        cancelledOnce = true
                        rollbackEntered.fulfill()
                    }
                }
            },
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    throw URLError(.cannotConnectToHost)
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: ProfileAppearanceStore(
                defaults: defaults,
                avatarsRoot: scratch.appendingPathComponent("profile-avatars", isDirectory: true),
                legacyAvatarDirectories: []
            )
        )

        let connectTask = Task { @MainActor in
            await appState.connectWithNativeOAuth(
                NativeOAuthLoginResult(tokens: grantB, ticket: "ticket-b", previousTokens: grantA),
                baseURL: baseURL
            )
        }

        await fulfillment(of: [rollbackEntered], timeout: 5)
        // Simulate another live connection on an unregistered URL while
        // `activeDashboardID` is nil during the settle wait.
        let otherURL = "https://other-unregistered.example.test"
        appState.connection = HermesConnection(baseUrl: otherURL, ticket: "other-ticket")
        appState.isConnected = true
        appState.prepareDashboardBridge(for: otherURL)
        let otherBridge = try XCTUnwrap(appState.dashboardTicketBridge)

        releaseRefresh.signal()
        let connected = await connectTask.value
        let status = try await existingRequestTask.value
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertFalse(connected)
        XCTAssertEqual(KeychainHelper.loadNativeOAuthTokens(dashboardID: dashboardID), grantA1)
        XCTAssertTrue(
            appState.dashboardTicketBridge === otherBridge,
            "Rolling back another dashboard must not invalidate a live unregistered connection's bridge"
        )
    }
}

@MainActor
final class NativeOAuthPresentationTaskTests: XCTestCase {
    private func result() -> NativeOAuthLoginResult {
        NativeOAuthLoginResult(
            tokens: NativeOAuthTokenSet(accessToken: "test-access", refreshToken: "test-refresh",
                                       expiresAt: 0, provider: "test", userID: "test"),
            ticket: "test-ticket", previousTokens: nil
        )
    }

    func testRepeatedPresentationUpdatesDoNotRestartSignIn() async {
        let owner = NativeOAuthPresentationTask()
        let completed = expectation(description: "one sign-in completed")
        var starts = 0
        for _ in 0..<3 {
            owner.start(operation: {
                starts += 1
                await Task.yield()
                return self.result()
            }, onSuccess: { _ in completed.fulfill() }, onError: { _ in XCTFail("Unexpected failure") })
        }
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(starts, 1)
    }

    func testDismantlingCancelsTheWaitingLoopbackOperation() async {
        let owner = NativeOAuthPresentationTask()
        let server = NativeOAuthLoopbackServer(expectedState: "test-state")
        let listening = expectation(description: "listener ready")
        let cancelled = expectation(description: "listener wait cancelled")
        owner.start(operation: {
            _ = try await server.start()
            listening.fulfill()
            do {
                _ = try await server.waitForCallback()
                XCTFail("Unexpected callback")
                return self.result()
            } catch is CancellationError {
                cancelled.fulfill()
                throw CancellationError()
            }
        }, onSuccess: { _ in XCTFail("Cancelled flow must not succeed") },
           onError: { _ in XCTFail("Cancellation must not display an error") })
        await fulfillment(of: [listening], timeout: 2)
        owner.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testCancellationSuppressesLateCompletion() async {
        let owner = NativeOAuthPresentationTask()
        let started = expectation(description: "operation started")
        let returned = expectation(description: "operation returned after cancellation")
        var continuation: CheckedContinuation<Void, Never>?
        var delivered = false
        owner.start(operation: {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
            returned.fulfill()
            return self.result()
        }, onSuccess: { _ in delivered = true }, onError: { _ in delivered = true })
        await fulfillment(of: [started], timeout: 2)
        owner.cancel()
        continuation?.resume()
        await fulfillment(of: [returned], timeout: 2)
        await Task.yield()
        XCTAssertFalse(delivered)
    }

    func testNativeOAuthLoginModelSkipsExistingGrantOnlyWhenReuseDisabled() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        defer { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let previousPrivateSignIn = UserDefaults.standard.object(forKey: NativeOAuthBrowserPreference.privateSignInKey)
        UserDefaults.standard.set(false, forKey: NativeOAuthBrowserPreference.privateSignInKey)
        defer {
            if let previousPrivateSignIn {
                UserDefaults.standard.set(previousPrivateSignIn, forKey: NativeOAuthBrowserPreference.privateSignInKey)
            } else {
                UserDefaults.standard.removeObject(forKey: NativeOAuthBrowserPreference.privateSignInKey)
            }
        }

        let dashboardID = UUID()
        let saved = NativeOAuthTokenSet(
            accessToken: "valid-access",
            refreshToken: "valid-refresh",
            expiresAt: Date().timeIntervalSince1970 + 3600,
            provider: "self-hosted",
            userID: "user"
        )
        KeychainHelper.saveNativeOAuthTokens(saved, dashboardID: dashboardID)

        let server = try LoopbackHTTPServer.start { request in
            if request.method == "POST", request.path == "/api/auth/ws-ticket" {
                return .json(status: 200, body: #"{"ticket":"reused-ticket"}"#)
            }
            return .json(status: 404, body: #"{"detail":"Not Found"}"#)
        }
        defer { server.stop() }
        let baseURL = "http://127.0.0.1:\(server.port)"

        // 1. Default reuseExistingGrant: true reuses the valid grant without opening the browser.
        let reusingModel = NativeOAuthLoginModel()
        let reused = try await reusingModel.run(
            baseURL: baseURL,
            cloudflareAccess: nil,
            provider: "self-hosted",
            dashboardID: dashboardID,
            reuseExistingGrant: true
        )
        XCTAssertEqual(reused.ticket, "reused-ticket")
        XCTAssertNil(reusingModel.authorizeURL)
        XCTAssertEqual(server.receivedRequests.filter { $0.path == "/api/auth/ws-ticket" }.count, 1)

        // 2. Per #1329 ruling, privateSignIn alone still reuses a saved grant
        // when reuseExistingGrant is true.
        UserDefaults.standard.set(true, forKey: NativeOAuthBrowserPreference.privateSignInKey)
        let privateReusingModel = NativeOAuthLoginModel()
        let privateReused = try await privateReusingModel.run(
            baseURL: baseURL,
            cloudflareAccess: nil,
            provider: "self-hosted",
            dashboardID: dashboardID,
            reuseExistingGrant: true
        )
        XCTAssertEqual(privateReused.ticket, "reused-ticket")
        XCTAssertNil(privateReusingModel.authorizeURL)
        XCTAssertEqual(server.receivedRequests.filter { $0.path == "/api/auth/ws-ticket" }.count, 2)

        // 3. reuseExistingGrant: false (Settings › Connection Setup › Sign In Again)
        // skips the existing grant and starts interactive browser OAuth.
        let forcedModel = NativeOAuthLoginModel()
        let forcedTask = Task {
            try await forcedModel.run(
                baseURL: baseURL,
                cloudflareAccess: nil,
                provider: "self-hosted",
                dashboardID: dashboardID,
                reuseExistingGrant: false
            )
        }
        for _ in 0..<200 where forcedModel.authorizeURL == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let forcedURL = try XCTUnwrap(forcedModel.authorizeURL, "reuseExistingGrant: false must publish authorizeURL")
        XCTAssertTrue(forcedURL.absoluteString.hasPrefix("\(baseURL)/auth/native/authorize?"))
        forcedModel.cancel()
        forcedTask.cancel()
        _ = try? await forcedTask.value
        XCTAssertEqual(server.receivedRequests.filter { $0.path == "/api/auth/ws-ticket" }.count, 2, "must not mint a ticket from the existing grant")
    }
}
