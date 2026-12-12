import Foundation
import XCTest
@testable import Conduit

final class SecurityBoundaryTests: XCTestCase {
    func testAppTransportSecurityAllowsLocalNetworkingAndTailscale() throws {
        let appInfo = try XCTUnwrap(Bundle(identifier: "com.milim.relay")?.infoDictionary)
        let appTransportSecurity = try XCTUnwrap(
            appInfo["NSAppTransportSecurity"] as? [String: Any]
        )
        XCTAssertEqual(appTransportSecurity["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNotEqual(appTransportSecurity["NSAllowsArbitraryLoads"] as? Bool, true)
        let exceptionDomains = try XCTUnwrap(
            appTransportSecurity["NSExceptionDomains"] as? [String: Any]
        )
        XCTAssertEqual(Set(exceptionDomains.keys), ["100.64.0.0/10", "ts.net"])
        // Local networking doesn't cover Tailscale's 100.64.0.0/10 addresses,
        // and ATS does honour this range key: build 213 shipped without it and
        // plain http to http://100.x.x.x never left the phone, while build 212
        // with it connected at once. Keep it.
        let cgnat = try XCTUnwrap(exceptionDomains["100.64.0.0/10"] as? [String: Any])
        XCTAssertEqual(cgnat["NSExceptionAllowsInsecureHTTPLoads"] as? Bool, true)
        let tailnet = try XCTUnwrap(exceptionDomains["ts.net"] as? [String: Any])
        XCTAssertEqual(tailnet["NSExceptionAllowsInsecureHTTPLoads"] as? Bool, true)
        XCTAssertEqual(tailnet["NSIncludesSubdomains"] as? Bool, true)
    }

    func testRemoteDashboardMustUseHTTPSButLoopbackAndTailscaleMayUseHTTP() throws {
        XCTAssertThrowsError(try ConnectionURLPolicy.normalizedBaseURL("http://gateway.example"))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://gateway.example")))
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://127.0.0.1:9120")))
        XCTAssertEqual(
            try ConnectionURLPolicy.normalizedBaseURL("http://localhost:9120/"),
            "http://localhost:9120"
        )
        XCTAssertEqual(
            try ConnectionURLPolicy.normalizedBaseURL("https://gateway.example/"),
            "https://gateway.example"
        )
        // Tailscale MagicDNS
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://my-server.tailnet-name.ts.net:9121")))
        XCTAssertEqual(
            try ConnectionURLPolicy.normalizedBaseURL("http://my-server.tailnet-name.ts.net:9121/"),
            "http://my-server.tailnet-name.ts.net:9121"
        )
        // Tailscale CGNAT IP (100.64.0.0/10)
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.85.1.2:9121")))
        XCTAssertEqual(
            try ConnectionURLPolicy.normalizedBaseURL("http://100.85.1.2:9121"),
            "http://100.85.1.2:9121"
        )
        // Outside CGNAT range still rejected
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.63.0.1:9121")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.128.0.1:9121")))
        // Non-IPv4 label-based bypass attempts must be rejected
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.attacker.example")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.not-an-ip")))
        // 3-octet partial addresses should not match (not a valid IPv4)
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.1")))
        // A leading zero is octal to the resolver: these dial public hosts
        // (8.0.0.1, 64.64.0.1), not the private ones Int() would read.
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://010.0.0.1")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://0100.64.0.1")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.168.01.1")))
        // A lone zero octet is still an ordinary address.
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://10.0.0.1")))
    }

    func testPrivateLANHTTPIsAllowed() {
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.168.1.42:9119")))
        XCTAssertEqual(
            try? ConnectionURLPolicy.normalizedBaseURL("http://192.168.1.42:9119/"),
            "http://192.168.1.42:9119"
        )
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://10.0.0.1")))
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://172.16.0.1")))
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://172.31.255.254")))
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.168.255.254")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://172.15.255.255")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://172.32.0.1")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.167.0.1")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.168.1.999")))
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://192.168.attacker.1")))
    }

    func testPlainHTTPAllowsPrivateIPv6Literals() {
        // Issue 4269: an IPv6-only network reaches Hermes over its own
        // prefix, so a private IPv6 address is a private LAN address.
        for allowed in [
            "http://[fd12:3456:789a::5]:9119",      // unique local fc00::/7
            "http://[FC00::1]",
            "http://[fd7a:115c:a1e0::1234]:9119",   // Tailscale's IPv6
            "http://[fe80::1]:9119",                // link-local
            "http://[febf::1]",
            "http://[::1]:9119",
            "http://[::ffff:192.168.1.5]:9119",     // IPv4-mapped private
            "http://[::ffff:100.64.0.1]",
        ] {
            XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: allowed)), allowed)
            XCTAssertNoThrow(try ConnectionURLPolicy.normalizedBaseURL(allowed), allowed)
        }
        XCTAssertEqual(
            try ConnectionURLPolicy.normalizedBaseURL("http://[fd00::5]:9119/"),
            "http://[fd00::5]:9119"
        )
        XCTAssertEqual(
            try ConnectionURLPolicy.webSocketURL(baseURL: "http://[fd00::5]:9119", path: "/api/ws").absoluteString,
            "ws://[fd00::5]:9119/api/ws"
        )
    }

    func testPlainHTTPRefusesPublicAndMalformedIPv6() {
        for refused in [
            "http://[2001:db8::1]:9119",            // global unicast
            "http://[2606:4700::1111]",
            "http://[fec0::1]",                     // past fe80::/10
            "http://[fb00::1]",                     // just below fc00::/7
            "http://[fc::1]",                       // 00fc::, not fc00::/7
            "http://[ff02::1]",                     // multicast
            "http://[::]",
            "http://[::ffff:8.8.8.8]",              // IPv4-mapped public
            "http://[fd00::1%25en0]",               // a zone only on link-local
            "http://[fe80::1%25]",
            "http://[fd00::g]",
            "http://[fd00:::1]",
            "http://fd00.attacker.example",
        ] {
            XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: refused)), refused)
            XCTAssertThrowsError(try ConnectionURLPolicy.normalizedBaseURL(refused), refused)
        }
        // HTTPS to any IPv6 address is unchanged.
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "https://[2001:db8::1]:9119")))
    }

    func testTypedPrivateIPv6AddressTriesPlainHTTPFirst() {
        XCTAssertEqual(
            LoginAddress.candidates("[fd00::5]:9119"),
            ["http://[fd00::5]:9119", "https://[fd00::5]:9119"]
        )
        XCTAssertEqual(LoginAddress.candidates("[2001:db8::1]:9119"), ["https://[2001:db8::1]:9119"])
    }

    func testPlainHTTPApprovalsKeepOnlyApprovableOrigins() {
        let approvals = PlainHTTPApprovals(defaults: UserDefaults(suiteName: "PlainHTTPApprovalsTests-\(UUID().uuidString)")!)
        XCTAssertTrue(approvals.approve("http://[2001:db8::5]:9119"))
        XCTAssertTrue(approvals.isApproved(host: "2001:db8::5", port: 9119))
        XCTAssertTrue(approvals.isApproved(host: "[2001:DB8::5]", port: 9119))
        XCTAssertFalse(approvals.isApproved(host: "2001:db8::5", port: 9120), "an approval is for its port")
        XCTAssertTrue(approvals.approve("http://203.0.113.7"))
        XCTAssertTrue(approvals.isApproved(host: "203.0.113.7", port: nil))
        XCTAssertTrue(approvals.isApproved(host: "203.0.113.7", port: 80))
        XCTAssertTrue(approvals.approve("http://hermes.local:9119"))
        XCTAssertTrue(approvals.approve("http://nas:9119"))
        // App Transport Security refuses plain HTTP to a DNS name, so the
        // warning can't open one.
        XCTAssertFalse(approvals.approve("http://hermes.example.com:9119"))
        XCTAssertFalse(approvals.approve("http://hermes.home.arpa"))
        XCTAssertFalse(approvals.approve("https://[2001:db8::5]:9119"))
        XCTAssertFalse(approvals.approve("http://user@203.0.113.8"))
        XCTAssertFalse(approvals.approve("http://010.0.0.1"))
        XCTAssertFalse(approvals.approve("http://203.0.113.07"), "a part with a leading zero")
        XCTAssertTrue(approvals.approve("http://203.0.113.0"), "a lone zero is a part")
        approvals.revoke("http://[2001:db8::5]:9119/")
        XCTAssertFalse(approvals.isApproved(host: "2001:db8::5", port: 9119))
    }

    func testAnApprovalGoesWithTheLastDashboardThatLeavesItsOrigin() {
        let approvals = PlainHTTPApprovals(defaults: UserDefaults(suiteName: "PlainHTTPApprovalsTests-\(UUID().uuidString)")!)
        let id = UUID()
        let onHTTP = SavedDashboard(id: id, label: "Home", normalizedURL: "http://[2001:db8::7]:9119")
        let twin = SavedDashboard(id: UUID(), label: "Twin", normalizedURL: "http://[2001:db8::7]:9119/hermes")
        XCTAssertTrue(approvals.approve(onHTTP.normalizedURL))
        XCTAssertTrue(approvals.approve("http://203.0.113.9"), "a sign-in under way, saved nowhere yet")

        // Another dashboard still at the origin keeps it.
        approvals.revokeOrigins(leftBy: [onHTTP, twin], keeping: [twin])
        XCTAssertTrue(approvals.isApproved(host: "2001:db8::7", port: 9119))

        // Moved to https: the old origin is left.
        var moved = onHTTP
        moved.normalizedURL = "https://[2001:db8::7]:9119"
        approvals.revokeOrigins(leftBy: [onHTTP], keeping: [moved])
        XCTAssertFalse(approvals.isApproved(host: "2001:db8::7", port: 9119))
        XCTAssertTrue(approvals.isApproved(host: "203.0.113.9", port: nil), "an unsaved approval stays")

        // A pending address counts as saved.
        XCTAssertTrue(approvals.approve("http://203.0.113.10"))
        var pending = moved
        pending.pendingURL = "http://203.0.113.10"
        approvals.revokeOrigins(leftBy: [pending], keeping: [pending])
        XCTAssertTrue(approvals.isApproved(host: "203.0.113.10", port: nil))
        approvals.revokeOrigins(leftBy: [pending], keeping: [])
        XCTAssertFalse(approvals.isApproved(host: "203.0.113.10", port: nil))
    }

    func testApprovedPlainHTTPAddressPassesThePolicyUntilRevoked() {
        let address = "http://[2001:db8::4269]:9119"
        // The policy reads the shared store: start and end without this one.
        PlainHTTPApprovals.shared.revoke(address)
        defer { PlainHTTPApprovals.shared.revoke(address) }
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: address)))
        XCTAssertEqual(LoginAddress.plainHTTPOffer("[2001:db8::4269]:9119"), address)
        XCTAssertEqual(LoginAddress.plainHTTPOffer(address + "/"), address)
        XCTAssertTrue(PlainHTTPApprovals.shared.approve(address))
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: address)))
        XCTAssertEqual(try ConnectionURLPolicy.normalizedBaseURL(address + "/"), address)
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://[2001:db8::4269]:9120")))
        XCTAssertNil(LoginAddress.plainHTTPOffer(address), "an approved address needs no offer")
        XCTAssertEqual(LoginAddress.candidates("[2001:db8::4269]:9119").first, address)
        PlainHTTPApprovals.shared.revoke(address)
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: address)))
    }

    func testTheWarningBracketsAnIPv6Host() {
        XCTAssertEqual(LoginAddress.warningHost("http://[2001:db8::5]:9119"), "[2001:db8::5]:9119")
        XCTAssertEqual(LoginAddress.warningHost("http://203.0.113.7"), "203.0.113.7")
        XCTAssertEqual(LoginAddress.warningHost("http://hermes.local:9119"), "hermes.local:9119")
        XCTAssertEqual(LoginAddress.warningHost("http://[2001:db8::5]"), "[2001:db8::5]")
        // The lists show an IPv6 host the same way, its path after it.
        XCTAssertEqual(LoginAddress.displayHost("http://[2001:db8::5]:9119"), "[2001:db8::5]:9119")
        XCTAssertEqual(LoginAddress.displayHost("http://[2001:db8::5]:9119/hermes/"), "[2001:db8::5]:9119/hermes")
    }

    func testPlainHTTPOfferOnlyForRefusedApprovableAddresses() {
        XCTAssertNil(LoginAddress.plainHTTPOffer("http://192.168.1.5:9119"), "already allowed")
        XCTAssertNil(LoginAddress.plainHTTPOffer("[fd00::5]:9119"), "already allowed")
        XCTAssertNil(LoginAddress.plainHTTPOffer("https://203.0.113.7"))
        XCTAssertNil(LoginAddress.plainHTTPOffer("hermes.example.com"))
        XCTAssertNil(LoginAddress.plainHTTPOffer(""))
        XCTAssertEqual(LoginAddress.plainHTTPOffer("203.0.113.7:9119"), "http://203.0.113.7:9119")
        XCTAssertEqual(LoginAddress.plainHTTPOffer("hermes.local:9119"), "http://hermes.local:9119")
    }

    func testInsecureTransportErrorExplainsAllowedLocalNetworks() {
        XCTAssertEqual(
            ConnectionURLPolicyError.insecureTransport.errorDescription,
            "Remote dashboards must use HTTPS; HTTP is allowed only for local networks (localhost, private LAN, and Tailscale)."
        )
    }

    func testCGNATOctetBoundaryRejectsInvalidValues() {
        // Octet > 255 is not a valid IPv4 octet
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.256.1")))
        // Negative octets are invalid
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.-1.0.1")))
        // Non-numeric octets
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64 abc.1")))
        // 5 octets is not valid IPv4
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.1.2.3")))
        // Boundary: 100.63.x.x is NOT CGNAT (below range)
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.63.255.255")))
        // Boundary: 100.128.x.x is NOT CGNAT (above range)
        XCTAssertFalse(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.128.0.0")))
        // Boundary: 100.64.0.0 IS CGNAT (start of range)
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.64.0.0")))
        // Boundary: 100.127.255.255 IS CGNAT (end of range)
        XCTAssertTrue(ConnectionURLPolicy.isAllowedTransport(URL(string: "http://100.127.255.255")))
    }

    func testWebSocketURLUsesSecureTransportAndPreservesGatewayPath() throws {
        let url = try ConnectionURLPolicy.webSocketURL(
            baseURL: "https://gateway.example/hermes",
            path: "/api/ws",
            queryItems: [URLQueryItem(name: "ticket", value: "one")]
        )
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "gateway.example")
        XCTAssertEqual(url.path, "/hermes/api/ws")
        XCTAssertEqual(url.query, "ticket=one")
    }

    func testProfilePathJoinsExistingQueryAndEscapesSeparators() {
        XCTAssertEqual(DashboardPath.encodedQueryComponent("/tmp/a&b"), "%2Ftmp%2Fa%26b")
        XCTAssertEqual(
            DashboardPath.withProfile("/api/fs/list?path=%2Ftmp", profile: "secondary&unsafe"),
            "/api/fs/list?path=%2Ftmp&profile=secondary%26unsafe"
        )
    }

    func testSessionPatchBodyCarriesNamedProfile() {
        let named = DashboardPath.bodyWithProfile(["title": "Plan"], profile: "builder")
        XCTAssertEqual(named["title"] as? String, "Plan")
        XCTAssertEqual(named["profile"] as? String, "builder")
        XCTAssertNil(DashboardPath.bodyWithProfile(["archived": true], profile: "default")["profile"])
        XCTAssertNil(DashboardPath.bodyWithProfile(["archived": true], profile: "")["profile"])
    }

    func testInlineScriptSerializationEscapesScriptTerminators() {
        let value = MarkupHTML.jsonString("</script>\u{2028}\u{2029}")
        XCTAssertTrue(value.contains("\\u003c/script>"))
        XCTAssertTrue(value.contains("\\u2028"))
        XCTAssertTrue(value.contains("\\u2029"))
    }

    func testDataURLLimitRejectsOversizedBase64BeforeDecoding() {
        XCTAssertFalse(DataURLLimits.isBase64CharacterCountWithinLimit(DataURLLimits.maxBase64Characters + 1))
        XCTAssertTrue(DataURLLimits.isBoundedBase64DataURL("data:image/png;base64,AAAA", prefix: "data:image/"))
    }

    func testPlainHTTPApprovalsPersistsOutsideLockWithoutDeadlockingObservers() throws {
        let suite = "PlainHTTPApprovalsLockTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let approvals = PlainHTTPApprovals(defaults: defaults)
        let observerSawApproved = LockedValue(false)
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            // Re-entering PlainHTTPApprovals synchronously during defaults.set
            // would deadlock if the lock were still held across defaults.set.
            observerSawApproved.set(approvals.isApproved(host: "192.168.1.50", port: 8080))
        }
        defer { NotificationCenter.default.removeObserver(token) }

        XCTAssertTrue(approvals.approve("http://192.168.1.50:8080"))
        XCTAssertTrue(approvals.isApproved(host: "192.168.1.50", port: 8080))
        XCTAssertTrue(observerSawApproved.value)
    }

    func testPlainHTTPApprovalsConcurrentApproveAndRevokeNeverPersistsStaleSnapshot() async throws {
        let suite = "PlainHTTPApprovalsRaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let approvals = PlainHTTPApprovals(defaults: defaults)
        let hosts = (1...12).map { "192.168.1.\($0)" }

        await withTaskGroup(of: Void.self) { group in
            for round in 0..<20 {
                for host in hosts {
                    let address = "http://\(host):8080"
                    group.addTask {
                        _ = approvals.approve(address)
                        if round.isMultiple(of: 2) {
                            approvals.revoke(address)
                        }
                        _ = approvals.isApproved(host: host, port: 8080)
                    }
                }
            }
        }

        // Reload from UserDefaults: persisted state must match live in-memory state for every host.
        let reloaded = PlainHTTPApprovals(defaults: defaults)
        for host in hosts {
            XCTAssertEqual(
                reloaded.isApproved(host: host, port: 8080),
                approvals.isApproved(host: host, port: 8080),
                "persisted UserDefaults state must match in-memory cache for \(host)"
            )
        }
    }
}
