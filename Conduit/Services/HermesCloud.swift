//
//  HermesCloud.swift
//  Conduit
//
//  Hermes Cloud: signing in to the Nous portal once and connecting to the
//  agents it hosts for you, as Hermes Desktop does (and Conduit for desktop,
//  desktop#2033).
//
//  - Sign-in opens the system browser at the portal's `/oauth/authorize` as
//    its public client `hermes-desktop` (RFC 8252 loopback + PKCE S256,
//    scopes `agents:read agents:connect`). The code goes to
//    `POST /api/oauth/token`, which answers with an access token and a
//    rotating refresh token, kept in the Keychain on this device only.
//  - `GET /api/agents` with that token lists the team's agents and their
//    dashboard addresses. That list is the only authority for which address
//    is which agent: a token minted for an agent goes only to the address
//    the portal listed for it within the last five minutes, read again
//    otherwise.
//  - An agent's dashboard takes a bearer the portal mints for it by token
//    exchange (RFC 8693, audience `agent:<id>`). It has no refresh token and
//    renews by exchanging again (NativeOAuthSession.sendRefresh). It is kept
//    as the dashboard's native sign-in, with `cloudAgent` naming its agent,
//    so every request, socket ticket and file goes as a native sign-in's.
//

import CryptoKit
import Foundation
import OSLog

private let hermesCloudLogger = Logger(subsystem: "com.milim.relay", category: "hermes-cloud")

struct HermesCloudAgent: Identifiable, Equatable {
    let id: String
    let name: String
    /// The portal's word for its state (RUNNING, STOPPED, …).
    let status: String
    /// Its dashboard address, or nil while it has none to open.
    let url: String?
    /// Asleep, and woken by opening it.
    let sleeping: Bool

    /// The agent's state in words, or nil when it's running.
    var stateText: String? {
        if url == nil { return AppLocalization.string("This agent has no dashboard to open yet.", table: .connection) }
        if sleeping { return AppLocalization.string("Asleep, wakes when you open it", table: .connection) }
        switch status.uppercased() {
        case "", "RUNNING", "READY", "ACTIVE": return nil
        case "ERROR", "FAILED": return AppLocalization.string("Not working", table: .connection)
        default: return status.prefix(1).uppercased() + status.dropFirst().lowercased()
        }
    }
}

struct HermesCloudListing: Equatable {
    /// The team the sign-in chose, when it isn't a personal account.
    let team: String?
    let agents: [HermesCloudAgent]
}

enum HermesCloudError: LocalizedError, Equatable {
    /// There is no portal sign-in (any more).
    case signInEnded
    /// The portal says this sign-in may not reach that agent.
    case accessLost
    /// The portal no longer lists this agent at this address.
    case notListed
    /// Cloud dashboards are https.
    case insecureAddress
    /// The portal asked to wait this many seconds.
    case wait(seconds: Int)
    case unreachable
    case http(status: Int)
    case unreadable
    case cancelled

    /// Whether the agent's grant is gone: sign in to it again. A wait or a
    /// failed request keeps it for the next try.
    var endsSignIn: Bool {
        switch self {
        case .signInEnded, .accessLost, .notListed, .insecureAddress: return true
        case .wait, .unreachable, .http, .unreadable, .cancelled: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .signInEnded:
            return AppLocalization.string("Your Hermes Cloud sign-in has ended. Sign in to Hermes Cloud again.", table: .connection)
        case .accessLost:
            return AppLocalization.string("Your Hermes Cloud account can no longer reach this agent.", table: .connection)
        case .notListed:
            return AppLocalization.string("Hermes Cloud no longer lists this agent at this address. Sign in to it again from Hermes Cloud.", table: .connection)
        case .insecureAddress:
            return AppLocalization.string("Hermes Cloud dashboards are reached over HTTPS.", table: .connection)
        case .wait(let seconds):
            return AppLocalization.string("Hermes Cloud asked Conduit to wait \(String(seconds)) s before connecting again.", table: .connection)
        case .unreachable:
            return AppLocalization.string("Couldn’t reach Hermes Cloud. Check your connection and try again.", table: .connection)
        case .http(let status):
            return AppLocalization.string("Hermes Cloud couldn’t answer (HTTP \(String(status))). Try again in a moment.", table: .connection)
        case .unreadable:
            return AppLocalization.string("Hermes Cloud sent an answer Conduit can’t read.", table: .connection)
        case .cancelled:
            return AppLocalization.string("Sign-in was cancelled.", table: .connection)
        }
    }
}

/// What is kept between launches: the portal sign-in and the addresses it
/// last listed.
struct HermesCloudState: Codable, Equatable {
    struct Tokens: Codable, Equatable {
        let accessToken: String
        let refreshToken: String
        /// Unix seconds.
        let expiresAt: TimeInterval
    }

    struct Binding: Codable, Equatable {
        let agent: String
        let at: Date
    }

    var portal: String
    var tokens: Tokens?
    /// Dashboard address → the agent the portal last listed there.
    var bindings: [String: Binding] = [:]
}

/// Where the portal sign-in is kept: the Keychain, or memory in tests.
struct HermesCloudStorage {
    let load: () -> HermesCloudState?
    /// Whether the state was written.
    let save: (HermesCloudState) -> Bool
    /// Deletes the kept state: a sign-out whose write the Keychain refused
    /// leaves no sign-in for the next launch to read back (issue 4848).
    /// Whether none is kept now.
    let clear: () -> Bool

    init(
        load: @escaping () -> HermesCloudState?,
        save: @escaping (HermesCloudState) -> Bool,
        clear: @escaping () -> Bool = { false }
    ) {
        self.load = load
        self.save = save
        self.clear = clear
    }

    static let keychain = HermesCloudStorage(
        load: {
            KeychainHelper.loadHermesCloudState().flatMap { try? JSONDecoder().decode(HermesCloudState.self, from: $0) }
        },
        save: { state in
            guard let data = try? JSONEncoder().encode(state) else { return false }
            return KeychainHelper.saveHermesCloudState(data)
        },
        clear: {
            KeychainHelper.clearHermesCloudState()
            return KeychainHelper.loadHermesCloudState() == nil
        }
    )
}

/// The portal's answer as Conduit read it.
private struct PortalHTTPError: Error {
    let status: Int
    let code: String?
    let retryAfter: String?
}

/// Refuses every redirect: a portal answer that moves would carry a token
/// somewhere else.
private final class HermesCloudNoRedirects: NSObject, URLSessionTaskDelegate {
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

@MainActor
final class HermesCloudPortal: ObservableObject {
    static let clientID = "hermes-desktop"
    static let scope = "agents:read agents:connect"
    static let defaultPortal = "https://portal.nousresearch.com"
    /// The provider a Cloud agent's grant names.
    static let agentProvider = "hermes-cloud-agent"
    /// How long a listed address stays the agent's without listing again
    /// (Hermes Desktop's five minutes).
    static let bindingMaxAge: TimeInterval = 5 * 60
    private static let tokenExchange = "urn:ietf:params:oauth:grant-type:token-exchange"
    private static let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"
    /// A token answer without `expires_in` or a readable expiry lives this long.
    private static let fallbackTTL: TimeInterval = 300
    private static let maxResponseBytes = 256 * 1024

    static let shared = HermesCloudPortal()

    let portal: String
    private let storage: HermesCloudStorage
    private let session: URLSession
    private let now: () -> Date
    private var refreshing: Task<String?, Error>?
    /// Bumped on every sign-in and sign-out, so a refresh that lands after
    /// one keeps nothing.
    private var epoch = 0
    /// No exchange goes before this: the portal asked to wait.
    private var exchangeNotBefore = Date.distantPast
    /// The state as last written: the portal rotates its refresh token, so
    /// a pair the Keychain refused to save stays the live one for this run.
    private var current: HermesCloudState?

    @Published private(set) var signedIn = false

    init(
        portal: String = HermesCloudPortal.defaultPortal,
        storage: HermesCloudStorage = .keychain,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        now: @escaping () -> Date = Date.init
    ) {
        var trimmed = portal.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        self.portal = trimmed
        self.storage = storage
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.httpCookieAcceptPolicy = .never
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.urlCache = nil
        sessionConfiguration.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: sessionConfiguration, delegate: HermesCloudNoRedirects(), delegateQueue: nil)
        self.now = now
        signedIn = Self.hasSignIn(state(), at: now())
    }

    // MARK: State

    private func state() -> HermesCloudState {
        if let current { return current }
        // A sign-in kept for another portal isn't this one's.
        if let kept = storage.load(), kept.portal == portal {
            current = kept
            return kept
        }
        return HermesCloudState(portal: portal)
    }

    /// Keeps `state` for this run and writes it. `durable`: a state that
    /// must outlive the run even when the Keychain refuses the write (a
    /// sign-out), so the kept record is deleted instead and the next launch
    /// reads no sign-in back (issue 4848).
    private func write(_ state: HermesCloudState, durable: Bool = false) {
        current = state
        if !storage.save(state) {
            if durable {
                if storage.clear() {
                    hermesCloudLogger.error("Hermes Cloud: signed-out state not saved; no kept sign-in remains")
                } else {
                    hermesCloudLogger.fault("Hermes Cloud: signed-out state not saved and the kept sign-in not deleted; signed out for this run only")
                }
            } else {
                hermesCloudLogger.error("Hermes Cloud: sign-in not saved; kept for this run")
            }
        }
        signedIn = Self.hasSignIn(state, at: now())
    }

    private static func hasSignIn(_ state: HermesCloudState, at date: Date) -> Bool {
        guard let tokens = state.tokens else { return false }
        return !tokens.refreshToken.isEmpty || tokens.expiresAt > date.timeIntervalSince1970
    }

    /// The address a dashboard is saved under, for comparing the portal's
    /// list with saved dashboards: https only (plain http on loopback, a
    /// test portal), no credentials, query or fragment.
    nonisolated static func agentAddress(_ url: String) -> String? {
        guard var components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else { return nil }
        components.query = nil
        components.fragment = nil
        guard let joined = components.string else { return nil }
        return try? ConnectionURLPolicy.normalizedBaseURL(joined)
    }

    // MARK: Sign-in

    /// The portal's authorize page for a loopback sign-in.
    func authorizeURL(challenge: String, redirectURI: String, state: String) throws -> URL {
        guard var components = URLComponents(string: "\(portal)/oauth/authorize") else { throw HermesCloudError.unreadable }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: Self.scope),
        ]
        guard let url = components.url else { throw HermesCloudError.unreadable }
        return url
    }

    /// Redeems the browser's code, keeps the sign-in, then lists the agents.
    func finishSignIn(code: String, verifier: String, redirectURI: String) async throws -> HermesCloudListing {
        epoch += 1
        let epoch = self.epoch
        // The code goes to the same token endpoint: a wait it asked for holds it.
        try waitOutPortalLimit()
        let tokens: HermesCloudState.Tokens
        do {
            tokens = try portalTokens(await post([
                "grant_type": "authorization_code",
                "client_id": Self.clientID,
                "code": code,
                "code_verifier": verifier,
                "redirect_uri": redirectURI,
            ]))
        } catch let error as PortalHTTPError where error.status == 429 || error.code == "slow_down" {
            throw portalLimited(error, since: epoch)
        } catch {
            throw failure(error, since: epoch)
        }
        guard epoch == self.epoch else { throw HermesCloudError.cancelled }
        // Another team's sign-in lists other agents: what the last one
        // listed is no longer known.
        write(HermesCloudState(portal: portal, tokens: tokens))
        hermesCloudLogger.notice("Hermes Cloud: signed in")
        return try await listAgents()
    }

    /// Forgets the portal sign-in on this device. Dashboards already
    /// connected keep their grants until those run out.
    func signOut() {
        epoch += 1
        refreshing?.cancel()
        refreshing = nil
        write(HermesCloudState(portal: portal), durable: true)
    }

    // MARK: Portal token

    /// The portal's access token, renewed once across callers when it is
    /// near its end; nil once there is no sign-in.
    private func accessToken(force: Bool = false, rejected: String? = nil) async throws -> String? {
        guard let tokens = state().tokens else { return nil }
        if let rejected, tokens.accessToken != rejected { return tokens.accessToken }
        let nowSeconds = now().timeIntervalSince1970
        if !force, tokens.expiresAt > nowSeconds + 60 { return tokens.accessToken }
        guard !tokens.refreshToken.isEmpty else {
            if !force, tokens.expiresAt > nowSeconds { return tokens.accessToken }
            var cleared = state()
            cleared.tokens = nil
            write(cleared)
            return nil
        }
        if let refreshing { return try await refreshing.value }
        // The portal's token endpoint is one: a wait it asked for holds
        // the refresh too (issue 4849).
        try waitOutPortalLimit()
        let epoch = self.epoch
        let spent = tokens.refreshToken
        let task = Task { @MainActor () throws -> String? in
            defer { self.refreshing = nil }
            do {
                let next = try self.portalTokens(await self.post([
                    "grant_type": "refresh_token",
                    "client_id": Self.clientID,
                    "refresh_token": spent,
                ]))
                // A sign-in or sign-out meanwhile wins; the rotated pair is
                // kept before anyone uses it.
                var current = self.state()
                guard epoch == self.epoch, current.tokens?.refreshToken == spent else {
                    return current.tokens?.accessToken
                }
                current.tokens = next
                self.write(current)
                return next.accessToken
            } catch let error as PortalHTTPError
                where error.status == 401 || (error.status == 400 && (error.code == "invalid_grant" || error.code == "unauthorized_client")) {
                var current = self.state()
                if current.tokens?.refreshToken == spent {
                    current.tokens = nil
                    self.write(current)
                }
                return nil
            } catch let error as PortalHTTPError where error.status == 429 || error.code == "slow_down" {
                throw self.portalLimited(error, since: epoch)
            } catch {
                throw self.failure(error, since: epoch)
            }
        }
        refreshing = task
        return try await task.value
    }

    // MARK: Agents

    /// `GET /api/agents`: the team's agents, and the addresses kept as theirs.
    func listAgents() async throws -> HermesCloudListing {
        // A sign-in or sign-out while the list is out makes it another
        // account's (or nobody's): it is neither kept nor shown.
        let epoch = self.epoch
        guard var token = try await accessToken() else { throw ended(since: epoch) }
        guard epoch == self.epoch else { throw HermesCloudError.cancelled }
        var body: [String: Any]
        do {
            body = try await get("/api/agents", bearer: token)
        } catch let error as PortalHTTPError where error.status == 401 {
            guard epoch == self.epoch else { throw HermesCloudError.cancelled }
            guard let renewed = try await accessToken(force: true, rejected: token), renewed != token else {
                throw endSignIn(refused: token, epoch: epoch)
            }
            // Another account's token never answers this account's list.
            guard epoch == self.epoch else { throw HermesCloudError.cancelled }
            token = renewed
            do {
                body = try await get("/api/agents", bearer: token)
            } catch let retry as PortalHTTPError where retry.status == 401 {
                throw endSignIn(refused: token, epoch: epoch)
            } catch {
                throw failure(error, since: epoch)
            }
        } catch {
            throw failure(error, since: epoch)
        }
        guard epoch == self.epoch else { throw HermesCloudError.cancelled }
        let rows = body["agents"] as? [Any] ?? []
        var agents: [HermesCloudAgent] = []
        var bindings: [String: HermesCloudState.Binding] = [:]
        let at = now()
        for case let row as [String: Any] in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            let url = (row["dashboardUrl"] as? String).flatMap(Self.agentAddress)
            let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            agents.append(HermesCloudAgent(
                id: id,
                name: name?.isEmpty == false ? name! : id,
                status: row["status"] as? String ?? "",
                url: url,
                sleeping: row["isSleeping"] as? Bool == true
            ))
            if let url { bindings[url] = HermesCloudState.Binding(agent: id, at: at) }
        }
        // The list is a whole snapshot: an address it no longer lists is no
        // agent's.
        var current = state()
        if current.tokens != nil {
            current.bindings = bindings
            write(current)
        }
        let org = body["org"] as? [String: Any]
        let teamName = (org?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let team = teamName?.isEmpty == false && org?["isPersonal"] as? Bool != true ? teamName : nil
        return HermesCloudListing(team: team, agents: agents)
    }

    /// The agent the portal lists at `url`, read again when the last list
    /// is older than a few minutes; nil when signed out or not listed.
    func boundAgent(at url: String) async throws -> String? {
        guard let address = Self.agentAddress(url) else { return nil }
        if let kept = state().bindings[address], now().timeIntervalSince(kept.at) <= Self.bindingMaxAge {
            return kept.agent
        }
        guard signedIn else { return nil }
        _ = try await listAgents()
        return state().bindings[address]?.agent
    }

    /// Whether the portal lists `url` as one of this sign-in's agents, for
    /// a typed address: any failure says no, and the dashboard's own
    /// sign-in goes on.
    func agentListed(at url: String) async -> String? {
        guard signedIn else { return nil }
        return try? await boundAgent(at: url)
    }

    /// A grant for agent `agent`'s dashboard at `dashboardURL`: minted by
    /// the portal for that agent, and only when the portal lists that agent
    /// at that address. `invalid_grant` may be a token that just ran out, so
    /// it gets one renewed token; past that, the agent is out of reach.
    func agentGrant(agent: String, dashboardURL: String) async throws -> NativeOAuthTokenSet {
        guard let address = Self.agentAddress(dashboardURL) else { throw HermesCloudError.insecureAddress }
        try waitOutPortalLimit()
        let epoch = self.epoch
        guard try await boundAgent(at: address) == agent else { throw HermesCloudError.notListed }
        guard var subject = try await accessToken() else { throw ended(since: epoch) }
        // A sign-in meanwhile: another account's token never asks for this agent.
        guard epoch == self.epoch else { throw HermesCloudError.cancelled }
        var attempt = 0
        while true {
            // A wait another request took while this one read the list, or
            // while its token was renewed, holds it too.
            try waitOutPortalLimit()
            do {
                let body = try await post([
                    "grant_type": Self.tokenExchange,
                    "client_id": Self.clientID,
                    "subject_token": subject,
                    "subject_token_type": Self.accessTokenType,
                    "audience": "agent:\(agent)",
                ])
                guard let token = body["access_token"] as? String, Self.isBearerToken(token) else {
                    throw HermesCloudError.unreadable
                }
                // A grant answering a request sent before a sign-out or
                // sign-in is nobody's either, as finishSignIn's and
                // listAgents' answers are.
                guard epoch == self.epoch else { throw HermesCloudError.cancelled }
                return NativeOAuthTokenSet(
                    accessToken: token,
                    refreshToken: "",
                    expiresAt: Self.expiresAt(body, token: token, now: now()),
                    provider: Self.agentProvider,
                    userID: agent,
                    cloudAgent: agent
                )
            } catch let error as PortalHTTPError {
                // An answer to a request sent before a sign-out or sign-in
                // is nobody's, whatever it says.
                guard epoch == self.epoch else { throw HermesCloudError.cancelled }
                if error.status == 429 || error.code == "slow_down" {
                    throw portalLimited(error, since: epoch)
                }
                if error.code == "invalid_target" { throw HermesCloudError.accessLost }
                if error.code == "invalid_grant" || error.status == 401, attempt == 0 {
                    attempt += 1
                    guard let renewed = try await accessToken(force: true, rejected: subject) else {
                        throw ended(since: epoch)
                    }
                    guard epoch == self.epoch else { throw HermesCloudError.cancelled }
                    if renewed != subject {
                        subject = renewed
                        continue
                    }
                }
                if error.code == "invalid_grant" || error.status == 403 { throw HermesCloudError.accessLost }
                if error.status == 401 { throw endSignIn(refused: subject, epoch: epoch) }
                throw failure(error, since: epoch)
            } catch {
                throw failure(error, since: epoch)
            }
        }
    }

    /// A wait the portal asked for that hasn't run out yet.
    private func waitOutPortalLimit() throws {
        let wait = Int(exchangeNotBefore.timeIntervalSince(now()).rounded(.up))
        if wait > 0 { throw HermesCloudError.wait(seconds: wait) }
    }

    /// A 429 or `slow_down` from the token endpoint, on any exchange: its
    /// Retry-After is kept for all of them. One for a request sent before a
    /// sign-out or sign-in is nobody's: cancelled, and no wait is kept.
    private func portalLimited(_ error: PortalHTTPError, since epoch: Int) -> HermesCloudError {
        guard epoch == self.epoch else { return .cancelled }
        // A shorter answer never cuts a wait already asked for: the longer
        // one stands, and the person hears what's left of it.
        let asked = now().addingTimeInterval(TimeInterval(Self.retrySeconds(error.retryAfter, now: now())))
        exchangeNotBefore = max(exchangeNotBefore, asked)
        return .wait(seconds: max(Int(exchangeNotBefore.timeIntervalSince(now()).rounded(.up)), 1))
    }

    /// No portal token left to exchange: the sign-in ended, unless a
    /// sign-out or sign-in meanwhile took it, when the request is nobody's
    /// and the agent's grant stays.
    private func ended(since epoch: Int) -> HermesCloudError {
        epoch == self.epoch ? .signInEnded : .cancelled
    }

    /// The portal refused a token it had just renewed: the sign-in is
    /// over, so the sheet offers a new one. Only while the refused token is
    /// still the kept one: a sign-in meanwhile stands.
    private func endSignIn(refused token: String, epoch: Int) -> HermesCloudError {
        // A sign-out or sign-in meanwhile: this answer is nobody's, and no
        // grant is ended for it.
        guard epoch == self.epoch else { return .cancelled }
        var current = state()
        // Another request renewed past the refused token: the sign-in
        // stands, and this request ends as cancelled; the next one uses
        // the kept token.
        if let kept = current.tokens?.accessToken, kept != token { return .cancelled }
        // The refused token is the kept one, or a refused renewal already
        // dropped it: the sign-in is over, and so are its addresses and
        // anything still out under it.
        self.epoch += 1
        current.tokens = nil
        current.bindings = [:]
        write(current)
        return .signInEnded
    }

    // MARK: Requests

    /// A failure of a request sent under sign-in `epoch`: one that lands
    /// after a sign-out or sign-in is nobody's, so it ends as cancelled and
    /// shows nothing (issue 4850).
    private func failure(_ error: Error, since epoch: Int) -> HermesCloudError {
        guard epoch == self.epoch else { return .cancelled }
        return failure(error)
    }

    private func failure(_ error: Error) -> HermesCloudError {
        if let error = error as? HermesCloudError { return error }
        if let error = error as? PortalHTTPError { return .http(status: error.status) }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        return .unreachable
    }

    private func portalTokens(_ body: [String: Any]) throws -> HermesCloudState.Tokens {
        guard let access = body["access_token"] as? String, Self.isBearerToken(access),
              let refresh = body["refresh_token"] as? String,
              !refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HermesCloudError.unreadable
        }
        return HermesCloudState.Tokens(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Self.expiresAt(body, token: access, now: now())
        )
    }

    private func post(_ body: [String: String]) async throws -> [String: Any] {
        guard let url = URL(string: "\(portal)/api/oauth/token") else { throw HermesCloudError.unreadable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func get(_ path: String, bearer: String) async throws -> [String: Any] {
        guard let url = URL(string: "\(portal)\(path)") else { throw HermesCloudError.unreadable }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return try await send(request)
    }

    /// Cookieless JSON, never following a redirect, read up to a cap.
    private func send(_ request: URLRequest) async throws -> [String: Any] {
        var request = request
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw HermesCloudError.unreachable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxResponseBytes else {
                bytes.task.cancel()
                throw HermesCloudError.unreadable
            }
            data.append(byte)
        }
        let body = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200...299).contains(http.statusCode) else {
            throw PortalHTTPError(
                status: http.statusCode,
                code: body?["error"] as? String,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")
            )
        }
        guard let body else { throw HermesCloudError.unreadable }
        return body
    }

    nonisolated static func isBearerToken(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7e }
    }

    nonisolated static func expiresAt(_ body: [String: Any], token: String, now: Date) -> TimeInterval {
        let nowSeconds = now.timeIntervalSince1970.rounded(.down)
        if let expiresIn = (body["expires_in"] as? NSNumber)?.doubleValue, expiresIn.isFinite, expiresIn > 0 {
            return nowSeconds + expiresIn.rounded(.down)
        }
        if let exp = jwtExpiry(token), exp > 0 { return exp }
        return nowSeconds + fallbackTTL
    }

    nonisolated private static func jwtExpiry(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.doubleValue, exp.isFinite else { return nil }
        return exp
    }

    nonisolated static func retrySeconds(_ header: String?, now: Date) -> Int {
        let maxSeconds = 15 * 60
        if let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty {
            if let seconds = Double(header), !seconds.isNaN, seconds >= 0 {
                // Clamped before it becomes an Int: a huge header can't trap.
                return Int(min(max(seconds.rounded(.up), 1), Double(maxSeconds)))
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: header) {
                return Int(min(max(date.timeIntervalSince(now).rounded(.up), 1), Double(maxSeconds)))
            }
        }
        return 60
    }
}

/// Runs the portal's browser sign-in: a loopback listener for the code,
/// the authorize page for the browser, then the code's redemption.
@MainActor
final class HermesCloudSignInModel: ObservableObject {
    @Published private(set) var authorizeURL: URL?
    private var server: NativeOAuthLoopbackServer?

    func run(portal: HermesCloudPortal = .shared) async throws -> HermesCloudListing {
        let pkce = try NativeOAuthFlow.generatePKCE()
        let state = try NativeOAuthFlow.randomURLSafe(byteCount: 24)
        let server = NativeOAuthLoopbackServer(expectedState: state)
        self.server = server
        defer {
            server.stop()
            self.server = nil
            // A cancelled attempt's page never opens for the next one.
            authorizeURL = nil
        }
        let port = try await server.start()
        let redirectURI = "http://127.0.0.1:\(port)/callback"
        authorizeURL = try portal.authorizeURL(challenge: pkce.challenge, redirectURI: redirectURI, state: state)
        let code = try await server.waitForCallback()
        authorizeURL = nil
        return try await portal.finishSignIn(code: code, verifier: pkce.verifier, redirectURI: redirectURI)
    }
}
