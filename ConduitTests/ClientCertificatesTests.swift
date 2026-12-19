import Foundation
import Security
import XCTest
@testable import Conduit

/// Client certificates (mTLS): reading a PKCS #12 file, keeping it per
/// server origin, and answering only that server's client-certificate
/// challenge. The fixture is a throwaway test identity made for this file
/// (CN Conduit Test Client, issued by Conduit Test Root, valid to 2126,
/// password "conduit"); it opens nothing anywhere.
final class ClientCertificatesTests: XCTestCase {
    static let pkcs12 = Data(base64Encoded: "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")!
    private static let leafDER = Data(base64Encoded: String(decoding: Data(base64Encoded: "LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0tCk1JSUN3ekNDQWFzQ0ZHN3dFc1o1Qy9yMWpYKyt5bjlPUVRDb2p5VXpNQTBHQ1NxR1NJYjNEUUVCQ3dVQU1Cd3gKR2pBWUJnTlZCQU1NRVVOdmJtUjFhWFFnVkdWemRDQlNiMjkwTUNBWERUSTJNVEl4TnpJek5ETTFObG9ZRHpJeApNall4TVRJek1qTTBNelUyV2pBZU1Sd3dHZ1lEVlFRRERCTkRiMjVrZFdsMElGUmxjM1FnUTJ4cFpXNTBNSUlCCklqQU5CZ2txaGtpRzl3MEJBUUVGQUFPQ0FROEFNSUlCQ2dLQ0FRRUEyZzIvOGs0MzJiU1ZtMTB6VGo4NnFPenMKdjZWdnQvVjcvenhvVTQyS25tRFFPK1pheUNPSklFbitOQUxFU1JWQk91bXBQZWNtY2RSYWFPNWJrTnBaRjczagpWRlA0S3FaU2NMZzVjc0k1M2VkNW45NVdYL3Q0bVVJM2FLYU8zL215Z2thWGt5dGxFZ0gybE9YR3hKTFFHYTIvClZLWEl5bVc0NncyN3BjOUQwNjl5bVg0UmRrUGZoNGJwQnI3eGdZcCszeVl5ME03RkM4dVY3czhONiswWDgvRXIKUENybU1Xb091cXlrcHp5UjQrUEUvYTJMTi9lcHNUNWluU0xFY1JZZ0FaeC80ejc1VnhvK2htTU94ZDBibWtDYQpTbFBtdEJzQ2Z5TnpmV1ZLQWJZMzJOWVhTTCszSzVQTU5zeUNkQ2gxLytyVk1pL2hxQ2VLMkZFTzIzdzRud0lECkFRQUJNQTBHQ1NxR1NJYjNEUUVCQ3dVQUE0SUJBUUN5TVhscDZsSjZQdXlWR3MwMytOR0o3NnhhS2oyQ3o3bE0KTGtpQkl2V2VENGZrUW1aeE4wTnF6U2NVOGV5WVEzMTVNaGRXVWpLV3kySDZ3NmM1UEZrbVl6cjRrdkFCeXBsNgpUUm41ZFpYM21hUDNVUDg4MXdJY1h4MVlWZVQwbnFMcnd3WmxEYWdVOC91Uzc1K3M1VEs5NTk5dllUeC9oWHpCClJrOGJYNnNVRUliblNRUVpFZEtsODZ6NnpRaUlUYy9DS0tKVVB1aEJWZzc1bjBKV1Q1ZDhHcEZlUEZRL0ZXS1MKV000SWd4NnYyQndMcDhTTGhuQ1h2TC83VUZrTGd6QXo5MzJJVTNaUUFEZTdoSU11cEZmSjQyT21CblJQZ2FuRgpUcy9pc2hoNXUydHlFVVJBZUdHekJwN2thSUJlWE93Zkx1dEFYbGwrZWRuMlZHQUlBUURkCi0tLS0tRU5EIENFUlRJRklDQVRFLS0tLS0K")!, as: UTF8.self)
        .components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined())!

    private final class Sender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    private func challenge(host: String, port: Int = 443, method: String = NSURLAuthenticationMethodClientCertificate) -> URLAuthenticationChallenge {
        let space = URLProtectionSpace(host: host, port: port, protocol: NSURLProtectionSpaceHTTPS, realm: nil, authenticationMethod: method)
        return URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
    }

    private func makeStore(saves: Bool = true, persisted: (([String: StoredClientCertificate]) -> Void)? = nil) -> ClientCertificateStore {
        ClientCertificateStore(load: { [:] }, persist: { persisted?($0); return saves })
    }

    func testAnUnreadKeychainIsNeverOverwritten() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        var reads = 0
        var writes = 0
        let store = ClientCertificateStore(load: { reads += 1; return nil }, persist: { _ in writes += 1; return true })
        XCTAssertNil(store.summary(forServerURL: "https://hermes.example"))
        XCTAssertFalse(store.setCertificate(stored, forServerURL: "https://hermes.example"))
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(reads, 2, "an unread Keychain is read again, not cached as empty")
    }

    func testUnusedOriginsAreForgottenAndUsedOnesKept() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        var persisted: [String: StoredClientCertificate] = [:]
        let store = makeStore { persisted = $0 }
        store.setCertificate(stored, forServerURL: "https://kept.example")
        store.setCertificate(stored, forServerURL: "https://gone.example:8443")
        XCTAssertTrue(store.forgetRetiredCertificates(exceptFor: []), "nothing retired, nothing forgotten")
        XCTAssertEqual(persisted.count, 2)
        XCTAssertTrue(store.retireCertificate(forServerURL: "https://kept.example"))
        XCTAssertTrue(store.retireCertificate(forServerURL: "https://gone.example:8443"))
        XCTAssertTrue(store.forgetRetiredCertificates(exceptFor: ["https://kept.example"]))
        XCTAssertEqual(Set(persisted.keys), ["https://kept.example"])
        XCTAssertNotNil(store.summary(forServerURL: "https://kept.example"))
        XCTAssertNil(store.credential(for: challenge(host: "gone.example", port: 8443)))
    }

    func testARefusedSweepWriteKeepsTheCertificate() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        var saves = true
        let store = ClientCertificateStore(load: { [:] }, persist: { _ in saves })
        store.setCertificate(stored, forServerURL: "https://gone.example")
        store.retireCertificate(forServerURL: "https://gone.example")
        saves = false
        XCTAssertFalse(store.forgetRetiredCertificates(exceptFor: []))
        XCTAssertNotNil(store.credential(for: challenge(host: "gone.example")), "kept until a sweep's write lands")
    }

    func testARefusedRetireWriteIsStillSweptThisLaunch() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        var saves = true
        let store = ClientCertificateStore(load: { [:] }, persist: { _ in saves })
        store.setCertificate(stored, forServerURL: "https://gone.example")
        saves = false
        XCTAssertFalse(store.retireCertificate(forServerURL: "https://gone.example"))
        saves = true
        XCTAssertTrue(store.forgetRetiredCertificates(exceptFor: []))
        XCTAssertNil(store.summary(forServerURL: "https://gone.example"))
    }

    func testChoosingTheCertificateAgainTakesItOffTheRetiredList() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        let store = makeStore()
        store.setCertificate(stored, forServerURL: "https://back.example")
        store.retireCertificate(forServerURL: "https://back.example")
        store.setCertificate(stored, forServerURL: "https://back.example")
        store.forgetRetiredCertificates(exceptFor: [])
        XCTAssertNotNil(store.summary(forServerURL: "https://back.example"))
    }

    func testARefusedKeychainDeleteOfTheLastCertificateIsReported() {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        XCTAssertTrue(KeychainHelper.saveClientCertificates(["https://hermes.example": stored]))
        XCTAssertEqual(KeychainHelper.loadClientCertificates()?.count, 1)
        backend.failingDeletes = [KeychainHelper.clientCertificatesKey]
        XCTAssertFalse(KeychainHelper.saveClientCertificates([:]), "the record is still there")
        backend.failingDeletes = []
        XCTAssertTrue(KeychainHelper.saveClientCertificates([:]))
        XCTAssertEqual(KeychainHelper.loadClientCertificates()?.count, 0)
    }

    func testARefusedKeychainWriteKeepsNothing() {
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        let store = makeStore(saves: false)
        XCTAssertFalse(store.setCertificate(stored, forServerURL: "https://hermes.example"))
        XCTAssertNil(store.summary(forServerURL: "https://hermes.example"))
        XCTAssertNil(store.credential(for: challenge(host: "hermes.example")))
    }

    func testAPKCS12FileOpensWithItsPasswordAndSaysWhoItNames() throws {
        let read = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit")
        guard case .success(let stored) = read else { return XCTFail("\(read)") }
        XCTAssertEqual(stored.summary.subject, "Conduit Test Client")
        XCTAssertEqual(stored.summary.issuer, "Conduit Test Root")
        let expires = try XCTUnwrap(stored.summary.expires)
        XCTAssertEqual(Calendar(identifier: .gregorian).component(.year, from: expires), 2126)
        XCTAssertFalse(stored.summary.isExpired)
    }

    func testAMissingOrWrongPasswordIsSaidAsSuch() {
        guard case .failure(let missing) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "") else { return XCTFail() }
        XCTAssertEqual(missing, .wrongPassword(triedPassword: false))
        guard case .failure(let wrong) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "nope") else { return XCTFail() }
        XCTAssertEqual(wrong, .wrongPassword(triedPassword: true))
        guard case .failure(let junk) = ClientCertificateReader.read(pkcs12: Data("not a certificate".utf8), password: "x") else { return XCTFail() }
        XCTAssertNotEqual(junk, .wrongPassword(triedPassword: true))
    }

    func testTheValidityIsReadFromTheCertificate() throws {
        let validity = try XCTUnwrap(ClientCertificateReader.validity(in: [UInt8](Self.leafDER)))
        XCTAssertLessThan(validity.notBefore, validity.notAfter)
        XCTAssertNil(ClientCertificateReader.validity(in: [0x30, 0x03, 0x02, 0x01, 0x00]))
    }

    /// UTCTime years run 1950-2049 (RFC 5280): a certificate good until 2049 isn't read as expired in 1949.
    func testAUTCTimeExpiryIn2049StaysIn2049() throws {
        let der = try XCTUnwrap(Data(base64Encoded: "MIIBezCCASGgAwIBAgIUIrPaoY9togzaxjeaCfNAy1hfvk0wCgYIKoZIzj0EAwIwEzERMA8GA1UEAwwIVVRDIDIwNDkwHhcNMjYxMjE4MDAwNjM2WhcNNDkxMjE3MDAwNjM2WjATMREwDwYDVQQDDAhVVEMgMjA0OTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABOYYrrEd1Cv353HpkzIDlFFn02lrMeXSN6ZC/L2SNaH8n8e/8zxXaioQqDGH7WbYTs54coYkHJu+etwZdgMxARijUzBRMB0GA1UdDgQWBBTZzMoQ3/lDD/w8l3RZJkaX2KvYezAfBgNVHSMEGDAWgBTZzMoQ3/lDD/w8l3RZJkaX2KvYezAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQCqoj+nLBu0GGFa44uoBNsmp6dmDI3Sz3CxWznwVgJCWgIgZ1zIt/I6fAGpG/yMYJXRVeBIzSlv49daoa0VpvMwHpE="))
        let validity = try XCTUnwrap(ClientCertificateReader.validity(in: [UInt8](der)))
        let calendar = Calendar(identifier: .gregorian)
        XCTAssertEqual(calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: validity.notAfter).year, 2049)
        XCTAssertEqual(calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: validity.notBefore).year, 2026)
    }

    func testOnlyTheServersOwnClientCertificateChallengeIsAnswered() throws {
        var persisted: [String: StoredClientCertificate] = [:]
        let store = makeStore { persisted = $0 }
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        XCTAssertTrue(store.setCertificate(stored, forServerURL: "https://hermes.example:8443/"))
        XCTAssertEqual(Array(persisted.keys), ["https://hermes.example:8443"])

        let credential = try XCTUnwrap(store.credential(for: challenge(host: "HERMES.example", port: 8443)))
        XCTAssertNotNil(credential.identity)
        XCTAssertEqual(credential.persistence, .none, "never kept by the session, so a removal takes effect at the next handshake")
        XCTAssertNil(store.credential(for: challenge(host: "hermes.example", port: 443)))
        XCTAssertNil(store.credential(for: challenge(host: "relay.example", port: 8443)))
        XCTAssertNil(store.credential(for: challenge(host: "hermes.example", port: 8443, method: NSURLAuthenticationMethodServerTrust)))
        XCTAssertEqual(store.summary(forServerURL: "https://HERMES.example:8443/dashboard")?.subject, "Conduit Test Client")
    }

    func testPlainHTTPHasNoCertificateAndRemovingOneTakesItOff() {
        let store = makeStore()
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: Self.pkcs12, password: "conduit") else { return XCTFail() }
        XCTAssertFalse(store.setCertificate(stored, forServerURL: "http://hermes.example"))
        store.setCertificate(stored, forServerURL: "https://hermes.example")
        XCTAssertNotNil(store.credential(for: challenge(host: "hermes.example")))
        store.setCertificate(nil, forServerURL: "https://hermes.example")
        XCTAssertNil(store.credential(for: challenge(host: "hermes.example")))
        XCTAssertNil(store.summary(forServerURL: "https://hermes.example"))
    }

    func testOtherChallengesAreLeftToTheSystem() {
        let store = makeStore()
        var answered: URLSession.AuthChallengeDisposition?
        XCTAssertFalse(ClientCertificateChallenge.answer(challenge(host: "a.example", method: NSURLAuthenticationMethodServerTrust), store: store) { d, _ in answered = d })
        XCTAssertNil(answered)
        XCTAssertTrue(ClientCertificateChallenge.answer(challenge(host: "a.example"), store: store) { d, _ in answered = d })
        XCTAssertEqual(answered, .performDefaultHandling)
        XCTAssertEqual(ClientCertificateChallenge.resolution(for: challenge(host: "a.example"), store: store).disposition, .performDefaultHandling)
    }

    /// `bytes(for:)` and `upload(for:)` ask a task's delegate for the client
    /// certificate and never the session-level method: a session (iOS 27.2)
    /// answering only there sent none, and the proxy refused the handshake
    /// before any request (an mTLS dashboard's reads all failed, 2026-12-19).
    /// Every session that reaches the dashboard answers at the task level too.
    func testEveryDashboardSessionAnswersTheCertificatePerTask() {
        let taskLevel = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))
        let delegates: [(String, AnyObject?)] = [
            ("page-free reads, files, streams", DashboardBackgroundSession.shared.delegate),
            ("shared dashboard session", URLSession.dashboardShared.delegate),
            ("readiness probe", ClientCertificateSessionDelegate.shared),
            ("sign-in and native OAuth", SecureRedirectDelegate(passwordLoginURL: nil)),
            ("WebSocket", DashboardWebSocketDelegate()),
            ("server sign-out", ServerSignOutQueue.NoRedirects()),
            ("Check this server's certificate", ServerCertificateInspector.TrustReader()),
        ]
        for (name, delegate) in delegates {
            XCTAssertTrue(delegate?.responds(to: taskLevel) == true, "\(name) answers the certificate per task")
        }
    }

    func testTheTaskLevelAnswerLeavesOtherChallengesToTheSystem() {
        let task = URLSession.shared.dataTask(with: URL(string: "https://a.example")!)
        var answered: URLSession.AuthChallengeDisposition?
        ClientCertificateSessionDelegate.shared.urlSession(.shared, task: task, didReceive: challenge(host: "a.example", method: NSURLAuthenticationMethodServerTrust)) { d, _ in answered = d }
        XCTAssertEqual(answered, .performDefaultHandling)
    }
}
