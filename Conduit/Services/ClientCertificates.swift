//
//  ClientCertificates.swift
//  Conduit
//
//  Client certificates (mTLS) for a dashboard behind a proxy that asks for
//  one: Caddy's or nginx's client auth, Traefik's mTLS, a company gateway.
//  The person imports a PKCS #12 file (.p12, .pfx) for one server; Conduit
//  answers that server's client-certificate challenge with it on every
//  session and socket that reaches the dashboard, and never anywhere else.
//
//  Like the extra headers (CustomHeaders.swift) the certificate is bound to
//  the server ORIGIN it was chosen for (host and port, HTTPS/WSS only), not
//  to a dashboard UUID: a proxy guards a host. The file and its password
//  stay in the Keychain, readable after first unlock so a background
//  reconnect still passes the proxy; nothing is installed system-wide.
//
//  Conduit for desktop has the same (desktop/src/main/clientCertificates.ts).
//

import Foundation
import Security

/// What a certificate says, for Settings and the sign-in screen.
struct ClientCertificateSummary: Codable, Equatable, Hashable {
    var subject: String
    var issuer: String
    var expires: Date?

    var isExpired: Bool { expires.map { $0 < Date() } ?? false }
}

/// A PKCS #12 file and the password that opens it, as the Keychain keeps it.
struct StoredClientCertificate: Codable, Equatable {
    var pkcs12: Data
    var password: String
    var summary: ClientCertificateSummary
    /// Set when the last saved dashboard on its origin was removed or moved
    /// to another origin: forgotten once nothing uses the origin (its
    /// sign-out has reached the server).
    /// A certificate chosen on the sign-in screen has none, so a sweep never
    /// takes one whose dashboard isn't saved yet.
    var retired: Bool? = nil
}

enum ClientCertificateIssue: Error, Equatable {
    /// The file needs a password, or the one given doesn't open it.
    case wrongPassword(triedPassword: Bool)
    /// The file opened but holds no certificate with its private key.
    case noIdentity
    /// Not a PKCS #12 file Conduit can read.
    case unreadable

    var message: String {
        switch self {
        case .wrongPassword(let tried):
            return tried
                ? AppLocalization.string("That password doesn’t open this certificate.", table: .connection)
                : AppLocalization.string("Enter the certificate’s password.", table: .connection)
        case .noIdentity:
            return AppLocalization.string("This file has no private key. Choose a .p12 or .pfx file that holds the certificate and its key.", table: .connection)
        case .unreadable:
            return AppLocalization.string("Conduit couldn’t read this certificate. Choose a .p12 or .pfx file.", table: .connection)
        }
    }
}

enum ClientCertificateReader {
    /// The identity in a PKCS #12 file, with the certificates that came with it.
    struct Identity {
        let identity: SecIdentity
        let chain: [SecCertificate]
    }

    static func identity(pkcs12: Data, password: String) -> Result<Identity, ClientCertificateIssue> {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(pkcs12 as CFData, options, &items)
        switch status {
        case errSecSuccess:
            break
        case errSecAuthFailed, errSecPkcs12VerifyFailure:
            return .failure(.wrongPassword(triedPassword: !password.isEmpty))
        default:
            return .failure(.unreadable)
        }
        guard let entries = items as? [[String: Any]], let first = entries.first,
              let entry = first[kSecImportItemIdentity as String],
              CFGetTypeID(entry as CFTypeRef) == SecIdentityGetTypeID() else { return .failure(.noIdentity) }
        let identity = entry as! SecIdentity
        let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        return .success(Identity(identity: identity, chain: chain))
    }

    /// Reads a file the person chose: the stored copy, or why it can't be one.
    static func read(pkcs12: Data, password: String) -> Result<StoredClientCertificate, ClientCertificateIssue> {
        // A PKCS #12 file with an empty password opens on the first try, without asking.
        let opened = identity(pkcs12: pkcs12, password: password)
        let used = password
        switch opened {
        case .failure(let issue):
            return .failure(issue)
        case .success(let found):
            return .success(StoredClientCertificate(pkcs12: pkcs12, password: used, summary: summary(of: found)))
        }
    }

    static func summary(of found: Identity) -> ClientCertificateSummary {
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(found.identity, &certificate)
        let subject = certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? ""
        let issuer = found.chain.dropFirst().first.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? ""
        return ClientCertificateSummary(
            subject: subject.isEmpty ? AppLocalization.string("Client certificate") : subject,
            issuer: issuer,
            expires: certificate.flatMap(notValidAfter)
        )
    }

    /// The certificate's notValidAfter, read from its DER (the last UTCTime
    /// or GeneralizedTime of its validity). iOS has no public API for it.
    static func notValidAfter(_ certificate: SecCertificate) -> Date? {
        let der = [UInt8](SecCertificateCopyData(certificate) as Data)
        return validity(in: der)?.notAfter
    }

    /// Walks TBSCertificate to its Validity: version (optional), serial,
    /// signature algorithm, issuer, then Validity's two times.
    static func validity(in der: [UInt8]) -> (notBefore: Date, notAfter: Date)? {
        var reader = DERReader(bytes: der)
        guard var certificate = reader.enter(tag: 0x30), var tbs = certificate.enter(tag: 0x30) else { return nil }
        if tbs.peek == 0xA0 { _ = tbs.skip() }
        guard tbs.skip(), tbs.skip(), tbs.skip(), var validity = tbs.enter(tag: 0x30),
              let notBefore = validity.time(), let notAfter = validity.time() else { return nil }
        return (notBefore, notAfter)
    }
}

/// Just enough DER for a certificate's validity.
private struct DERReader {
    let bytes: [UInt8]
    var index = 0

    init(bytes: [UInt8]) { self.bytes = bytes }
    init(bytes: [UInt8], range: Range<Int>) {
        self.bytes = Array(bytes[range])
    }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func header() -> (tag: UInt8, body: Range<Int>)? {
        guard index + 2 <= bytes.count else { return nil }
        let tag = bytes[index]
        var length = Int(bytes[index + 1])
        var start = index + 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, start + count <= bytes.count else { return nil }
            length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
            start += count
        }
        guard start + length <= bytes.count else { return nil }
        index = start + length
        return (tag, start..<(start + length))
    }

    mutating func skip() -> Bool { header() != nil }

    mutating func enter(tag: UInt8) -> DERReader? {
        guard let element = header(), element.tag == tag else { return nil }
        return DERReader(bytes: bytes, range: element.body)
    }

    mutating func time() -> Date? {
        guard let element = header(), let text = String(bytes: bytes[element.body], encoding: .ascii) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        switch element.tag {
        case 0x17:
            // UTCTime's two-digit year is 1950-2049 (RFC 5280), not DateFormatter's sliding century.
            guard let year = Int(text.prefix(2)) else { return nil }
            return formatter.date(from: (year < 50 ? "20" : "19") + text)
        case 0x18:
            return formatter.date(from: text)
        default:
            return nil
        }
    }
}

/// Process-wide, origin-keyed store of client certificates. Sessions answer
/// challenges on their own queues, so reads are lock-protected and
/// synchronous; the Keychain is read once, lazily, and written through.
final class ClientCertificateStore: @unchecked Sendable {
    static let shared = ClientCertificateStore(
        load: { KeychainHelper.loadClientCertificates() },
        persist: { KeychainHelper.saveClientCertificates($0) }
    )

    private let lock = NSLock()
    private let load: () -> [String: StoredClientCertificate]?
    private let persist: ([String: StoredClientCertificate]) -> Bool
    private var cache: [String: StoredClientCertificate]?
    /// Identities opened from the stored files, so a challenge doesn't import the file each time.
    private var identities: [String: ClientCertificateReader.Identity] = [:]

    init(
        load: @escaping () -> [String: StoredClientCertificate]?,
        persist: @escaping ([String: StoredClientCertificate]) -> Bool
    ) {
        self.load = load
        self.persist = persist
    }

    /// The saved map, read once; nil while the Keychain can't be read, so a
    /// later call reads it again instead of trusting an empty map. Call with
    /// the lock held.
    private func current() -> [String: StoredClientCertificate]? {
        if cache == nil { cache = load() }
        return cache
    }

    private func withStored<T>(_ body: ([String: StoredClientCertificate]) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(current() ?? [:])
    }

    func summary(forServerURL serverURL: String) -> ClientCertificateSummary? {
        guard let origin = CustomHeaderPolicy.origin(forServerURL: serverURL) else { return nil }
        return withStored { $0[origin]?.summary }
    }

    /// Keeps `certificate` for this server, or takes its certificate off for
    /// nil. False when the address has no secure origin to bind to, or the
    /// Keychain refused the write; then nothing changes, so an import never
    /// looks saved and is gone after a relaunch.
    @discardableResult
    func setCertificate(_ certificate: StoredClientCertificate?, forServerURL serverURL: String) -> Bool {
        guard let origin = CustomHeaderPolicy.origin(forServerURL: serverURL) else { return false }
        lock.lock()
        defer { lock.unlock() }
        // An unread Keychain isn't an empty one: writing now would drop every other server's certificate.
        guard var next = current() else { return false }
        next[origin] = certificate
        guard persist(next) else { return false }
        cache = next
        identities[origin] = nil
        return true
    }

    /// Marks this server's certificate to be forgotten once nothing uses its
    /// origin (forgetRetiredCertificates). False when there's none to mark or
    /// the Keychain refused; a refused write's mark is still kept for this
    /// launch, so the sweep forgets the certificate and the next write saves
    /// the mark. A Keychain that couldn't be read leaves no mark.
    @discardableResult
    func retireCertificate(forServerURL serverURL: String) -> Bool {
        guard let origin = CustomHeaderPolicy.origin(forServerURL: serverURL) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard var next = current(), next[origin] != nil else { return false }
        guard next[origin]?.retired != true else { return true }
        next[origin]?.retired = true
        cache = next
        return persist(next)
    }

    /// Forgets each retired certificate whose origin isn't in `inUse`
    /// (origins as CustomHeaderPolicy.origin gives them). False when the
    /// Keychain couldn't be read or refused the write; the next sweep tries
    /// again.
    @discardableResult
    func forgetRetiredCertificates(exceptFor inUse: Set<String>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let all = current() else { return false }
        let kept = all.filter { $0.value.retired != true || inUse.contains($0.key) }
        guard kept.count != all.count else { return true }
        guard persist(kept) else { return false }
        cache = kept
        identities = identities.filter { kept[$0.key] != nil }
        return true
    }

    /// The credential for a client-certificate challenge from a server that
    /// has one, or nil (any other challenge, any other server).
    func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodClientCertificate else { return nil }
        // A client-certificate challenge only ever comes over TLS: its space names the host and port.
        var components = URLComponents()
        components.scheme = "https"
        components.host = space.host
        components.port = space.port
        guard let url = components.url, let origin = CustomHeaderPolicy.origin(for: url) else { return nil }
        return withStored { all -> URLCredential? in
            guard let stored = all[origin] else { return nil }
            if identities[origin] == nil, case .success(let opened) = ClientCertificateReader.identity(pkcs12: stored.pkcs12, password: stored.password) {
                identities[origin] = opened
            }
            guard let opened = identities[origin] else { return nil }
            // The chain without the leaf, which the identity already carries. Not
            // kept by the session (.none): every handshake asks the store, so a
            // removed or replaced certificate is never presented again.
            return URLCredential(identity: opened.identity, certificates: Array(opened.chain.dropFirst()), persistence: .none)
        }
    }
}

/// Every URLSession and web view delegate that reaches the dashboard hands its
/// challenges here first: a client-certificate challenge from a server with
/// a certificate is answered, and everything else is left as it was.
enum ClientCertificateChallenge {
    /// True when the challenge was answered here; false leaves it to the caller.
    @discardableResult
    static func answer(
        _ challenge: URLAuthenticationChallenge,
        store: ClientCertificateStore = .shared,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) -> Bool {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate else { return false }
        if let credential = store.credential(for: challenge) {
            completionHandler(.useCredential, credential)
        } else {
            // No certificate for this server: go on without one, as before, so the proxy's refusal is what the person sees.
            completionHandler(.performDefaultHandling, nil)
        }
        return true
    }

    /// The answer to any challenge, for a web view's delegate: client
    /// certificates here, everything else to the system.
    static func resolution(for challenge: URLAuthenticationChallenge, store: ClientCertificateStore = .shared) -> (disposition: URLSession.AuthChallengeDisposition, credential: URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
           let credential = store.credential(for: challenge) {
            return (.useCredential, credential)
        }
        return (.performDefaultHandling, nil)
    }

    /// A web view's challenge: a client certificate's first use opens the
    /// PKCS #12 file, a key derivation, so that runs off the main thread;
    /// every other challenge goes to the system at once.
    @MainActor
    static func answerWebView(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = resolution(for: challenge)
            Task { @MainActor in completionHandler(answer.disposition, answer.credential) }
        }
    }

    /// For a delegate with nothing else to decide: client certificates here, the rest to the system.
    static func handle(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if !answer(challenge, completionHandler: completionHandler) {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// A delegate for a session that had none: it answers client-certificate
/// challenges and leaves everything else to the system.
final class ClientCertificateSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = ClientCertificateSessionDelegate()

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
}

extension URLSession {
    /// `URLSession.shared` for requests that can reach the dashboard: the same
    /// default configuration, with a delegate that presents its client certificate.
    static let dashboardShared = URLSession(configuration: .default, delegate: ClientCertificateSessionDelegate.shared, delegateQueue: nil)
}
