import Foundation
import XCTest
@testable import Conduit

/// Stands in for the Nous portal and a dashboard.
private final class HermesCloudURLProtocolStub: URLProtocol {
    /// (status, body, extra headers) for each request.
    static var handler: ((URLRequest) throws -> (Int, [String: Any], [String: String]))?
    static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var seen = request
        if seen.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            seen.httpBody = data
        }
        Self.requests.append(seen)
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, body, headers) = try handler(seen)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"].merging(headers) { $1 }
                  ) else { throw URLError(.badURL) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: body))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func hermesCloudBody(_ request: URLRequest) -> [String: Any] {
    request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
}

private let hermesCloudAgents: [String: Any] = [
    "agents": [
        ["id": "agent-1", "name": "Furina", "status": "RUNNING", "dashboardUrl": "https://furina.agents.test/?x=1"],
        ["id": "agent-2", "name": "Asleep", "status": "RUNNING", "isSleeping": true, "dashboardUrl": "https://asleep.agents.test/"],
        ["id": "agent-3", "name": "", "status": "PROVISIONING"],
        ["id": "agent-4", "name": "Plain", "status": "RUNNING", "dashboardUrl": "http://plain.agents.test"],
    ],
    "org": ["name": "Team Teyvat", "isPersonal": false],
]

@MainActor
final class HermesCloudTests: XCTestCase {
    private var kept: HermesCloudState?
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        kept = nil
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        HermesCloudURLProtocolStub.handler = nil
        HermesCloudURLProtocolStub.requests = []
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HermesCloudURLProtocolStub.self]
        return configuration
    }

    private func portal(signedIn: Bool = true, tokens: HermesCloudState.Tokens? = nil) -> HermesCloudPortal {
        if signedIn {
            kept = HermesCloudState(
                portal: "https://portal.test",
                tokens: tokens ?? .init(accessToken: "portal-access", refreshToken: "portal-refresh", expiresAt: clock.timeIntervalSince1970 + 3600)
            )
        }
        return HermesCloudPortal(
            portal: "https://portal.test",
            storage: HermesCloudStorage(load: { [unowned self] in kept }, save: { [unowned self] in kept = $0; return true }),
            sessionConfiguration: configuration(),
            now: { [unowned self] in clock }
        )
    }

    func testAgentAddressesAreHTTPSWithoutQueryOrCredentials() {
        XCTAssertEqual(HermesCloudPortal.agentAddress("https://a.agents.test/?x=1#y"), "https://a.agents.test")
        XCTAssertEqual(HermesCloudPortal.agentAddress("https://a.agents.test/base/"), "https://a.agents.test/base")
        XCTAssertEqual(HermesCloudPortal.agentAddress("http://127.0.0.1:9119"), "http://127.0.0.1:9119")
        XCTAssertNil(HermesCloudPortal.agentAddress("http://a.agents.test"))
        XCTAssertNil(HermesCloudPortal.agentAddress("https://user:pass@a.agents.test"))
        XCTAssertNil(HermesCloudPortal.agentAddress("ftp://a.agents.test"))
    }

    func testTheAuthorizePageAsksForHermesDesktopsClientAndAgentScopes() throws {
        let url = try portal(signedIn: false).authorizeURL(challenge: "c", redirectURI: "http://127.0.0.1:5000/callback", state: "s")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.path, "/oauth/authorize")
        XCTAssertEqual(items["client_id"], "hermes-desktop")
        XCTAssertEqual(items["scope"], "agents:read agents:connect")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:5000/callback")
    }

    func testTheListNamesTheTeamAndKeepsOnlyListedAddresses() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/agents")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer portal-access")
            return (200, hermesCloudAgents, [:])
        }
        let listing = try await portal.listAgents()
        XCTAssertEqual(listing.team, "Team Teyvat")
        XCTAssertEqual(listing.agents.map(\.id), ["agent-1", "agent-2", "agent-3", "agent-4"])
        XCTAssertEqual(listing.agents[0].url, "https://furina.agents.test")
        XCTAssertNil(listing.agents[0].stateText)
        XCTAssertTrue(listing.agents[1].sleeping)
        XCTAssertEqual(listing.agents[2].name, "agent-3")
        XCTAssertNil(listing.agents[2].url)
        // A plain-http address is no agent's: no grant ever goes there.
        XCTAssertNil(listing.agents[3].url)
        XCTAssertEqual(Set(kept?.bindings.keys.map { $0 } ?? []), ["https://furina.agents.test", "https://asleep.agents.test"])
    }

    func testAnAgentsGrantIsMintedByExchangeForTheAddressThePortalListed() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            XCTAssertEqual(request.url?.path, "/api/oauth/token")
            let body = hermesCloudBody(request)
            XCTAssertEqual(body["grant_type"] as? String, "urn:ietf:params:oauth:grant-type:token-exchange")
            XCTAssertEqual(body["subject_token"] as? String, "portal-access")
            XCTAssertEqual(body["audience"] as? String, "agent:agent-1")
            XCTAssertEqual(body["client_id"] as? String, "hermes-desktop")
            return (200, ["access_token": "agent-bearer", "expires_in": 900], [:])
        }
        let grant = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test/")
        XCTAssertEqual(grant.accessToken, "agent-bearer")
        XCTAssertEqual(grant.refreshToken, "")
        XCTAssertEqual(grant.cloudAgent, "agent-1")
        XCTAssertEqual(grant.provider, HermesCloudPortal.agentProvider)
        XCTAssertEqual(grant.expiresAt, clock.timeIntervalSince1970 + 900)

        // Another agent's id at this address is refused before any exchange.
        HermesCloudURLProtocolStub.requests = []
        do {
            _ = try await portal.agentGrant(agent: "agent-2", dashboardURL: "https://furina.agents.test")
            XCTFail("An agent the portal doesn't list here got a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .notListed)
            XCTAssertTrue(error.endsSignIn)
        }
        XCTAssertTrue(HermesCloudURLProtocolStub.requests.isEmpty)
    }

    func testAStaleListingIsReadAgainBeforeAGrant() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            return (200, ["access_token": "agent-bearer"], [:])
        }
        _ = try await portal.listAgents()
        clock = clock.addingTimeInterval(HermesCloudPortal.bindingMaxAge + 1)
        HermesCloudURLProtocolStub.requests = []
        _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
        XCTAssertEqual(HermesCloudURLProtocolStub.requests.map { $0.url?.path }, ["/api/agents", "/api/oauth/token"])
    }

    func testThePortalsWaitIsHonouredWithoutAskingAgain() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            return (429, ["error": "slow_down"], ["Retry-After": "30"])
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("A refused exchange gave a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 30))
            XCTAssertFalse(error.endsSignIn)
        }
        HermesCloudURLProtocolStub.requests = []
        clock = clock.addingTimeInterval(10)
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("An exchange went out during the wait")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 20))
        }
        XCTAssertTrue(HermesCloudURLProtocolStub.requests.isEmpty)
    }

    func testARefusedRefreshEndsThePortalSignIn() async throws {
        let portal = portal(tokens: .init(accessToken: "portal-access", refreshToken: "portal-refresh", expiresAt: clock.timeIntervalSince1970 - 10))
        HermesCloudURLProtocolStub.handler = { request in
            XCTAssertEqual(hermesCloudBody(request)["grant_type"] as? String, "refresh_token")
            return (400, ["error": "invalid_grant"], [:])
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A refused refresh listed agents")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .signInEnded)
        }
        XCTAssertNil(kept?.tokens)
        XCTAssertFalse(portal.signedIn)
    }

    func testARotatedRefreshTokenIsKept() async throws {
        let portal = portal(tokens: .init(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: clock.timeIntervalSince1970 - 10))
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
                return (200, hermesCloudAgents, [:])
            }
            XCTAssertEqual(hermesCloudBody(request)["refresh_token"] as? String, "old-refresh")
            return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
        }
        _ = try await portal.listAgents()
        XCTAssertEqual(kept?.tokens?.refreshToken, "new-refresh")
        XCTAssertEqual(kept?.tokens?.accessToken, "new-access")
    }

    func testARotatedPairTheKeychainRefusedStaysLiveForThisRun() async throws {
        kept = HermesCloudState(
            portal: "https://portal.test",
            tokens: .init(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: clock.timeIntervalSince1970 - 10)
        )
        let portal = HermesCloudPortal(
            portal: "https://portal.test",
            storage: HermesCloudStorage(load: { [unowned self] in kept }, save: { _ in false }),
            sessionConfiguration: configuration(),
            now: { [unowned self] in clock }
        )
        var refreshes = 0
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            refreshes += 1
            return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
        }
        _ = try await portal.listAgents()
        _ = try await portal.listAgents()
        // The spent refresh token was never sent again.
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(HermesCloudURLProtocolStub.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
    }

    override func tearDown() {
        KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
        HermesCloudURLProtocolStub.handler = nil
        super.tearDown()
    }

    func testAListOutDuringASignOutIsNeitherKeptNorShown() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
            return (200, hermesCloudAgents, [:])
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A list from before the sign-out was shown")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertNil(kept?.tokens)
        XCTAssertEqual(kept?.bindings, [:])
    }

    func testAPortalRefusingATokenItJustRenewedEndsTheSignIn() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (401, ["error": "invalid_token"], [:]) }
            return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A refused list listed agents")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .signInEnded)
        }
        // The sheet offers a new sign-in.
        XCTAssertFalse(portal.signedIn)
        XCTAssertNil(kept?.tokens)
    }

    func testARetriedListOutDuringASignOutIsCancelled() async throws {
        let portal = portal()
        var lists = 0
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" {
                lists += 1
                if lists == 2 { DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } } }
                return (401, ["error": "invalid_token"], [:])
            }
            return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A list refused during a sign-out listed agents")
        } catch let error as HermesCloudError {
            // Nobody's answer: not the sheet's "sign-in has ended".
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testAPortalRefusingAnExchangeWithATokenItJustRenewedEndsTheSignIn() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            if hermesCloudBody(request)["grant_type"] as? String == "refresh_token" {
                return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
            }
            if request.url?.path == "/api/oauth/token" { return (401, ["error": "invalid_token"], [:]) }
            XCTFail("The dashboard was asked with no agent grant")
            return (500, [:], [:])
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("A refused exchange minted a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .signInEnded)
        }
        XCTAssertFalse(portal.signedIn)
        XCTAssertNil(kept?.tokens)
        XCTAssertEqual(kept?.bindings, [:])
    }

    private func cloudSession(portal: HermesCloudPortal) -> NativeOAuthSession {
        NativeOAuthSession(
            tokens: NativeOAuthTokenSet(
                // The session checks expiry against the real clock.
                accessToken: "agent-bearer-1", refreshToken: "", expiresAt: 0,
                provider: HermesCloudPortal.agentProvider, userID: "agent-1", cloudAgent: "agent-1"
            ),
            dashboardID: UUID(),
            client: NativeOAuthAPIClient(baseURL: "https://furina.agents.test", sessionConfiguration: configuration()),
            persistsToKeychain: false,
            cloudPortal: portal
        )
    }

    func testAnAgentsGrantRenewsByExchangeNotByTheDashboard() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/api/agents": return (200, hermesCloudAgents, [:])
            case "/api/oauth/token":
                XCTAssertEqual(hermesCloudBody(request)["audience"] as? String, "agent:agent-1")
                return (200, ["access_token": "agent-bearer-2", "expires_in": 900], [:])
            case "/api/auth/ws-ticket":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer agent-bearer-2")
                return (200, ["ticket": "ticket-1"], [:])
            default:
                XCTFail("Unexpected request \(request.url?.path ?? "")")
                return (404, [:], [:])
            }
        }
        let session = cloudSession(portal: portal)
        defer { session.invalidate() }
        let ticket = try await session.mintTicket()
        XCTAssertEqual(ticket, "ticket-1")
        XCTAssertEqual(session.currentTokens.accessToken, "agent-bearer-2")
        XCTAssertEqual(session.currentTokens.cloudAgent, "agent-1")
        XCTAssertFalse(HermesCloudURLProtocolStub.requests.contains { $0.url?.path == "/auth/native/refresh" })
    }

    func testAnAgentThePortalNoLongerLetsInEndsItsGrant() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            if request.url?.path == "/api/oauth/token" { return (400, ["error": "invalid_target"], [:]) }
            XCTFail("The dashboard was asked with a grant the portal refused")
            return (500, [:], [:])
        }
        let session = cloudSession(portal: portal)
        defer { session.invalidate() }
        do {
            _ = try await session.mintTicket()
            XCTFail("A refused agent grant minted a ticket")
        } catch DashboardTicketBridgeError.signInRequired {}
    }

    func testAPortalWaitKeepsTheAgentsGrant() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            return (429, ["error": "slow_down"], ["Retry-After": "30"])
        }
        let session = cloudSession(portal: portal)
        defer { session.invalidate() }
        do {
            _ = try await session.mintTicket()
            XCTFail("A ticket was minted during the portal's wait")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 30))
        }
        XCTAssertEqual(session.currentTokens.accessToken, "agent-bearer-1")
    }

    func testASignOutDuringAnAgentsRenewalKeepsItsGrant() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            if request.url?.path == "/api/oauth/token" {
                DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
                return (400, ["error": "invalid_grant"], [:])
            }
            XCTFail("The dashboard was asked during the sign-out")
            return (500, [:], [:])
        }
        let session = cloudSession(portal: portal)
        defer { session.invalidate() }
        do {
            _ = try await session.mintTicket()
            XCTFail("A ticket was minted with no portal sign-in")
        } catch is CancellationError {}
        XCTAssertEqual(session.currentTokens.accessToken, "agent-bearer-1")
    }

        func testARenewedAgentGrantIsInItsLineage() {
        let first = NativeOAuthTokenSet(accessToken: "a1", refreshToken: "", expiresAt: 1, provider: HermesCloudPortal.agentProvider, userID: "agent-1", cloudAgent: "agent-1")
        let renewed = NativeOAuthTokenSet(accessToken: "a2", refreshToken: "", expiresAt: 2, provider: HermesCloudPortal.agentProvider, userID: "agent-1", cloudAgent: "agent-1")
        let other = NativeOAuthTokenSet(accessToken: "b1", refreshToken: "", expiresAt: 2, provider: HermesCloudPortal.agentProvider, userID: "agent-2", cloudAgent: "agent-2")
        XCTAssertTrue(NativeOAuthSession.isGrant(renewed, inLineageOf: first, dashboardID: UUID()))
        XCTAssertFalse(NativeOAuthSession.isGrant(other, inLineageOf: first, dashboardID: UUID()))
    }

    func testSignOutForgetsTheSignInAndTheAddresses() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { _ in (200, hermesCloudAgents, [:]) }
        _ = try await portal.listAgents()
        portal.signOut()
        XCTAssertFalse(portal.signedIn)
        XCTAssertNil(kept?.tokens)
        XCTAssertEqual(kept?.bindings, [:])
        let listed = await portal.agentListed(at: "https://furina.agents.test")
        XCTAssertNil(listed)
    }

    /// Issue 4848: a sign-out the Keychain refuses to write deletes the kept
    /// sign-in, so the next launch reads none back.
    func testASignOutTheKeychainRefusesLeavesNoSignInForTheNextLaunch() async throws {
        kept = HermesCloudState(
            portal: "https://portal.test",
            tokens: .init(accessToken: "portal-access", refreshToken: "portal-refresh", expiresAt: clock.timeIntervalSince1970 + 3600)
        )
        var refusesWrites = false
        func launch() -> HermesCloudPortal {
            HermesCloudPortal(
                portal: "https://portal.test",
                storage: HermesCloudStorage(
                    load: { [unowned self] in kept },
                    save: { [unowned self] state in
                        if refusesWrites { return false }
                        kept = state
                        return true
                    },
                    clear: { [unowned self] in kept = nil; return true }
                ),
                sessionConfiguration: configuration(),
                now: { [unowned self] in clock }
            )
        }
        let portal = launch()
        XCTAssertTrue(portal.signedIn)
        refusesWrites = true
        portal.signOut()
        XCTAssertFalse(portal.signedIn)
        XCTAssertNil(kept, "the kept sign-in was deleted")
        XCTAssertFalse(launch().signedIn, "the next launch isn't signed in again")
    }

    /// Issue 4849: a 429 on the portal's refresh waits out its Retry-After
    /// and keeps it, as the agent exchange does: no refresh goes out during
    /// the wait, and neither does an exchange.
    func testARefreshThePortalRateLimitsWaitsAndKeepsTheWait() async throws {
        let portal = portal(tokens: .init(accessToken: "portal-access", refreshToken: "portal-refresh", expiresAt: clock.timeIntervalSince1970 - 10))
        HermesCloudURLProtocolStub.handler = { request in
            XCTAssertEqual(hermesCloudBody(request)["grant_type"] as? String, "refresh_token")
            return (429, ["error": "slow_down"], ["Retry-After": "30"])
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A rate-limited refresh listed agents")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 30))
            XCTAssertFalse(error.endsSignIn)
        }
        XCTAssertTrue(portal.signedIn, "a wait keeps the sign-in")
        HermesCloudURLProtocolStub.requests = []
        clock = clock.addingTimeInterval(10)
        do {
            _ = try await portal.listAgents()
            XCTFail("A refresh went out during the wait")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 20))
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("An exchange went out during the wait")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 20))
        }
        XCTAssertTrue(HermesCloudURLProtocolStub.requests.isEmpty)
    }

    /// Issue 4850: a list that fails after a sign-out is nobody's: it ends
    /// as cancelled, so the signed-out sheet shows no error for it.
    func testAListThatFailsAcrossASignOutIsCancelled() async throws {
        for status in [500, 429] {
            let portal = portal()
            HermesCloudURLProtocolStub.handler = { _ in
                DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
                return (status, ["error": "busy"], [:])
            }
            do {
                _ = try await portal.listAgents()
                XCTFail("A list failed across a sign-out listed agents")
            } catch let error as HermesCloudError {
                XCTAssertEqual(error, .cancelled, "HTTP \(status)")
            }
        }
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
            throw URLError(.timedOut)
        }
        do {
            _ = try await portal.listAgents()
            XCTFail("A list that timed out across a sign-out listed agents")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    /// Issue 4850: a 429 that lands after a sign-out is nobody's too: the
    /// refresh and the exchange end as cancelled, and no wait is kept for
    /// the next sign-in.
    func testARateLimitThatLandsAcrossASignOutIsCancelledAndKeepsNoWait() async throws {
        let refreshing = portal(tokens: .init(accessToken: "portal-access", refreshToken: "portal-refresh", expiresAt: clock.timeIntervalSince1970 - 10))
        HermesCloudURLProtocolStub.handler = { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { refreshing.signOut() } }
            return (429, ["error": "slow_down"], ["Retry-After": "30"])
        }
        do {
            _ = try await refreshing.listAgents()
            XCTFail("A refresh rate-limited across a sign-out listed agents")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }

        let exchanging = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            DispatchQueue.main.sync { MainActor.assumeIsolated { exchanging.signOut() } }
            return (429, ["error": "slow_down"], ["Retry-After": "30"])
        }
        do {
            _ = try await exchanging.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("An exchange rate-limited across a sign-out gave a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
        // No wait was kept: the next sign-in's code goes out.
        HermesCloudURLProtocolStub.requests = []
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            return (200, ["access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600], [:])
        }
        _ = try await exchanging.finishSignIn(code: "code", verifier: "verifier", redirectURI: "http://127.0.0.1:1/callback")
        XCTAssertTrue(exchanging.signedIn)
    }

    /// Issue 4849: the sign-in's code goes to the same token endpoint, so a
    /// wait the portal asked for holds it, and its own 429 keeps one.
    func testASignInsCodeWaitsOutThePortalsWait() async throws {
        let portal = portal(signedIn: false)
        HermesCloudURLProtocolStub.handler = { _ in (429, ["error": "slow_down"], ["Retry-After": "30"]) }
        do {
            _ = try await portal.finishSignIn(code: "code", verifier: "verifier", redirectURI: "http://127.0.0.1:1/callback")
            XCTFail("A rate-limited code signed in")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 30))
        }
        HermesCloudURLProtocolStub.requests = []
        clock = clock.addingTimeInterval(10)
        do {
            _ = try await portal.finishSignIn(code: "code", verifier: "verifier", redirectURI: "http://127.0.0.1:1/callback")
            XCTFail("A code went out during the wait")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .wait(seconds: 20))
        }
        XCTAssertTrue(HermesCloudURLProtocolStub.requests.isEmpty)
    }

    /// A grant the portal gives for an exchange sent before a sign-out is
    /// nobody's: the exchange ends as cancelled.
    func testAGrantGivenAcrossASignOutIsCancelled() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
            return (200, ["access_token": "agent-access", "expires_in": 3600], [:])
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("A grant given across a sign-out was kept")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    /// Issue 4850: an agent exchange that fails after a sign-out is
    /// cancelled too.
    func testAnExchangeThatFailsAcrossASignOutIsCancelled() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
            return (503, ["error": "busy"], [:])
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("An exchange failed across a sign-out gave a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    /// A 403 the portal sends for an exchange begun before a sign-out is
    /// nobody's either: cancelled, never "access lost" (from #4885's review).
    func testAnExchangeRefusedAcrossASignOutIsCancelled() async throws {
        let portal = portal()
        HermesCloudURLProtocolStub.handler = { request in
            if request.url?.path == "/api/agents" { return (200, hermesCloudAgents, [:]) }
            DispatchQueue.main.sync { MainActor.assumeIsolated { portal.signOut() } }
            return (403, ["error": "invalid_target"], [:])
        }
        do {
            _ = try await portal.agentGrant(agent: "agent-1", dashboardURL: "https://furina.agents.test")
            XCTFail("An exchange refused across a sign-out gave a grant")
        } catch let error as HermesCloudError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    /// A Retry-After too big for an Int is held to the longest wait, never a
    /// crash (from #4885's review).
    func testAHugeRetryAfterIsHeldToTheLongestWait() {
        let now = Date()
        XCTAssertEqual(HermesCloudPortal.retrySeconds("1e300", now: now), 15 * 60)
        XCTAssertEqual(HermesCloudPortal.retrySeconds("1e400", now: now), 15 * 60, "past what a Double holds")
        XCTAssertEqual(HermesCloudPortal.retrySeconds("0", now: now), 1)
        XCTAssertEqual(HermesCloudPortal.retrySeconds("2.1", now: now), 3)
    }

    /// Only Conduit says which Cloud agent a grant belongs to: a dashboard's
    /// token answer naming one is read without it.
    func testADashboardsTokenAnswerNeverNamesACloudAgent() async throws {
        HermesCloudURLProtocolStub.handler = { _ in
            (200, [
                "access_token": "dash-access", "refresh_token": "dash-refresh", "expires_at": 1_900_000_000,
                "provider": "nous", "user_id": "u1", "conduit_cloud_agent": "agent-1",
            ], [:])
        }
        let client = NativeOAuthAPIClient(baseURL: "https://furina.agents.test", sessionConfiguration: configuration())
        let tokens = try await client.exchange(code: "code", verifier: "verifier")
        XCTAssertEqual(tokens.accessToken, "dash-access")
        XCTAssertNil(tokens.cloudAgent)
    }

    func testACloudGrantKeepsItsAgentInTheKeychainCopy() throws {
        let grant = NativeOAuthTokenSet(
            accessToken: "a", refreshToken: "", expiresAt: 1, provider: HermesCloudPortal.agentProvider,
            userID: "agent-1", cloudAgent: "agent-1"
        )
        let decoded = try JSONDecoder().decode(NativeOAuthTokenSet.self, from: JSONEncoder().encode(grant))
        XCTAssertEqual(decoded, grant)
        // A grant saved before this change reads with no agent.
        let older = try JSONDecoder().decode(NativeOAuthTokenSet.self, from: Data(
            #"{"access_token":"a","refresh_token":"r","expires_at":1,"provider":"nous","user_id":"u"}"#.utf8
        ))
        XCTAssertNil(older.cloudAgent)
    }
}
