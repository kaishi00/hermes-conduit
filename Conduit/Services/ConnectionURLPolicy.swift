import Foundation

enum ConnectionURLPolicyError: LocalizedError, Equatable {
    case invalidURL
    case insecureTransport

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return AppLocalization.string("Enter a valid dashboard URL.", table: .connection)
        case .insecureTransport:
            return AppLocalization.string("Remote dashboards must use HTTPS; HTTP is allowed only for local networks (localhost, private LAN, and Tailscale).", table: .connection)
        }
    }
}

enum ConnectionURLPolicy {
    static func isAllowedTransport(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil else { return false }
        return scheme == "https" || (scheme == "http" && isInsecureTransportAllowed(host, port: url.port))
    }

    /// The `about:` documents Cloudflare's Turnstile WebView requirements
    /// call out ("Allow connections to `about:blank` and `about:srcdoc`").
    /// Allowed only in SUBframes. Those documents inherit the parent page's
    /// origin, so script inside them could attempt a top-level navigation —
    /// but any such navigation is evaluated as a MAIN frame against the
    /// strict transport/dashboard-origin rules, so this allowance never
    /// widens the top-level boundary.
    static func isTurnstileRequiredSubframeDocument(_ url: URL?) -> Bool {
        // Classify from the absolute string: WebKit's own URL objects for
        // these subframe navigations do not necessarily expose the document
        // tail through `path`/`host` the way a string-constructed URL does
        // (observed directly in the boundary tests).
        guard var raw = url?.absoluteString.lowercased() else { return false }
        guard raw.hasPrefix("about:") else { return false }
        raw.removeFirst("about:".count)
        // Strip any trailing slashes WebKit may append to about: URLs.
        while raw.hasSuffix("/") { raw.removeLast() }
        return raw == "blank" || raw == "srcdoc"
    }

    /// Transport policy for WebView SUBFRAME navigations: ordinary HTTP(S)
    /// (identity providers, challenges.cloudflare.com) plus the about:
    /// documents Turnstile requires. Everything else (custom schemes,
    /// other about: variants, data:) is denied.
    static func isAllowedWebViewSubframeTransport(_ url: URL?) -> Bool {
        isAllowedTransport(url) || isTurnstileRequiredSubframeDocument(url)
    }

    static func normalizedBaseURL(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.url != nil else {
            throw ConnectionURLPolicyError.invalidURL
        }

        guard scheme == "https" || scheme == "http" else {
            throw ConnectionURLPolicyError.invalidURL
        }
        if scheme == "http" && !isInsecureTransportAllowed(host, port: components.port) {
            throw ConnectionURLPolicyError.insecureTransport
        }

        var normalized = trimmed
        while normalized.count > scheme.count + 3, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    static func webSocketURL(
        baseURL: String,
        path: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URL {
        let normalized = try normalizedBaseURL(baseURL)
        guard var components = URLComponents(string: normalized),
              let baseScheme = components.scheme?.lowercased() else {
            throw ConnectionURLPolicyError.invalidURL
        }

        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let routePath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let joinedPath = [basePath, routePath].filter { !$0.isEmpty }.joined(separator: "/")
        components.scheme = baseScheme == "https" ? "wss" : "ws"
        components.path = "/\(joinedPath)"
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        components.fragment = nil
        guard let url = components.url else { throw ConnectionURLPolicyError.invalidURL }
        return url
    }

    static func originMatches(_ url: URL?, expected: URL?) -> Bool {
        guard let url,
              let expected,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              let expectedScheme = expected.scheme?.lowercased(),
              let expectedHost = expected.host?.lowercased() else {
            return false
        }
        return originMatches(
            scheme: scheme,
            host: host,
            port: url.port,
            expectedScheme: expectedScheme,
            expectedHost: expectedHost,
            expectedPort: expected.port
        )
    }

    static func originMatches(
        scheme: String,
        host: String,
        port: Int,
        expected: URL?
    ) -> Bool {
        guard let expected,
              let expectedScheme = expected.scheme?.lowercased(),
              let expectedHost = expected.host?.lowercased() else {
            return false
        }
        return originMatches(
            scheme: scheme,
            host: host,
            port: port,
            expectedScheme: expectedScheme,
            expectedHost: expectedHost,
            expectedPort: expected.port
        )
    }

    private static func originMatches(
        scheme: String,
        host: String,
        port: Int?,
        expectedScheme: String,
        expectedHost: String,
        expectedPort: Int?
    ) -> Bool {
        guard scheme.lowercased() == expectedScheme,
              host.lowercased() == expectedHost else { return false }
        return effectivePort(scheme: scheme, port: port) == effectivePort(scheme: expectedScheme, port: expectedPort)
    }

    private static func effectivePort(scheme: String, port: Int?) -> Int? {
        // WKSecurityOrigin may report port 0 for default-port connections.
        // Treat 0 the same as nil so the default scheme port is used.
        if let port, port > 0 { return port }
        switch scheme.lowercased() {
        case "http", "ws": return 80
        case "https", "wss": return 443
        default: return nil
        }
    }

    /// Plain HTTP goes to local addresses, and to an address the user
    /// approved after Conduit's warning (`PlainHTTPApprovals`).
    private static func isInsecureTransportAllowed(_ value: String, port: Int?) -> Bool {
        isLocalPlainHTTPHost(value) || PlainHTTPApprovals.shared.isApproved(host: value, port: port)
    }

    /// Whether what's sent to `address` can be read on the way: plain HTTP,
    /// except to this device or over Tailscale, which encrypts by itself.
    /// A Tailscale name without its .ts.net ending can't be told from any other,
    /// so it counts as readable.
    static func isReadableOnTheWay(_ address: String) -> Bool {
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "http", let name = parts.host else { return false }
        let host = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return !isLoopbackHost(host) && !isTailscaleHost(host) && !host.hasPrefix("fd7a:115c:a1e0:")
    }

    /// The hosts plain HTTP always reaches: loopback, private IPv4, Tailscale
    /// and private IPv6. Another address needs the user's approval.
    static func isLocalPlainHTTPHost(_ value: String) -> Bool {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return isLoopbackHost(host) || isPrivateLANHost(host) || isTailscaleHost(host)
            || isPrivateIPv6Host(host)
    }

    /// An IPv6 literal on a local network: unique local fc00::/7 (home and
    /// office networks' own prefix, Tailscale's fd7a:115c:a1e0::/48
    /// included), link-local fe80::/10 (with or without its %zone), the
    /// loopback ::1, and an IPv4-mapped ::ffff:a.b.c.d whose IPv4 address
    /// the other rules accept. A global address (2000::/3) is never taken:
    /// nothing in it says the network is private (issue 4269).
    private static func isPrivateIPv6Host(_ value: String) -> Bool {
        guard value.contains(":") else { return false }
        var address = value
        var zone: Substring?
        // A link-local address carries its interface after %, which a URL
        // spells %25.
        if let percent = address.firstIndex(of: "%") {
            zone = address[address.index(after: percent)...]
            address = String(address[..<percent])
        }
        guard let bytes = ipv6Bytes(address) else { return false }
        let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
        if let zone {
            let name = zone.hasPrefix("25") ? zone.dropFirst(2) : zone
            guard isLinkLocal, !name.isEmpty,
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") })
            else { return false }
            return true
        }
        if isLinkLocal || (bytes[0] & 0xfe) == 0xfc { return true }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        // ::ffff:a.b.c.d reaches that IPv4 address.
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            let mapped = bytes[12..<16].map { String($0) }.joined(separator: ".")
            return isLoopbackHost(mapped) || isPrivateLANHost(mapped) || isTailscaleHost(mapped)
        }
        return false
    }

    /// The 16 bytes of an IPv6 literal, or nil when it isn't one.
    private static func ipv6Bytes(_ value: String) -> [UInt8]? {
        var storage = in6_addr()
        guard inet_pton(AF_INET6, value, &storage) == 1 else { return nil }
        return withUnsafeBytes(of: &storage) { Array($0) }
    }

    private static func isLoopbackHost(_ value: String) -> Bool {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private static func isTailscaleHost(_ value: String) -> Bool {
        let host = value.lowercased()
        // Tailscale MagicDNS: <machine>.ts.net
        if host.hasSuffix(".ts.net") { return true }
        // Tailscale CGNAT range: 100.64.0.0/10 (100.64.0.0 – 100.127.255.255)
        // Require a well-formed IPv4 address to prevent label-based bypasses
        // like 100.64.attacker.example being accepted.
        guard let octets = ipv4Octets(host) else { return false }
        return octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127
    }

    private static func isPrivateLANHost(_ value: String) -> Bool {
        // RFC1918 private ranges: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
        guard let octets = ipv4Octets(value) else { return false }
        switch octets[0] {
        case 10:
            return true
        case 172:
            return (16...31).contains(octets[1])
        case 192:
            return octets[1] == 168
        default:
            return false
        }
    }

    private static func ipv4Octets(_ value: String) -> [Int]? {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4,
              components.allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy({ (48...57).contains($0) })
                      // inet_aton and WebKit's URL parser read a leading
                      // zero as octal: 010.0.0.1 dials 8.0.0.1, a public
                      // host, while Int() reads it as private 10.0.0.1.
                      && (component.count == 1 || component.first != "0")
              }) else { return nil }
        let octets = components.compactMap { Int($0) }
        guard octets.count == 4,
              octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return octets
    }
}
