import XCTest
@testable import Conduit

/// Sign-in codes (`conduit://connect`), scanned or tapped: what they fill
/// in, and what they refuse.
extension LoginFieldNavigationTests {
    func testConnectLinkReadsTheAddressUsernameAndPassword() throws {
        let url = try XCTUnwrap(URL(string: "conduit://connect?url=https%3A%2F%2Fmac.tailnet.ts.net&username=%20eric%20&password=p%40ss%20word%2B1"))
        let link = try XCTUnwrap(DashboardConnectLink(url: url))
        XCTAssertEqual(link.address, "https://mac.tailnet.ts.net")
        XCTAssertEqual(link.username, "eric")
        // The password is used exactly as given, a literal "+" included.
        XCTAssertEqual(link.password, "p@ss word+1")
    }

    func testConnectLinkNeedsOnlyTheAddress() throws {
        let bare = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "CONDUIT://Connect/?url=192.168.1.28:9119"))))
        XCTAssertEqual(bare.address, "192.168.1.28:9119")
        XCTAssertNil(bare.username)
        XCTAssertNil(bare.password)

        let blanks = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "conduit://connect?url=hermes.example&username=&password="))))
        XCTAssertNil(blanks.username)
        XCTAssertNil(blanks.password)
    }

    func testConnectLinkRefusesOtherShapes() throws {
        for raw in [
            "conduit://connect",
            "conduit://connect?url=%20",
            "conduit://connect?username=eric&password=p",
            "conduit://connect?url=a.example&url=b.example",
            "conduit://connect?url=a.example&password=one&password=two",
            "conduit://connect/extra?url=a.example",
            "conduit://session/abc?url=a.example",
            "https://connect?url=a.example",
        ] {
            XCTAssertNil(DashboardConnectLink(url: try XCTUnwrap(URL(string: raw))), raw)
        }
    }

    func testConnectLinkReadsAnOptionalName() throws {
        let named = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "conduit://connect?url=https://192.168.1.20:9119&name=%20Kitchen%20Mac%20"))))
        XCTAssertEqual(named.address, "https://192.168.1.20:9119")
        XCTAssertEqual(named.name, "Kitchen Mac")

        let unnamed = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "conduit://connect?url=192.168.1.20:9119"))))
        XCTAssertNil(unnamed.name)
        let blank = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "conduit://connect?url=192.168.1.20:9119&name=%20%0A%E2%80%AE"))))
        XCTAssertNil(blank.name, "Nothing but spaces and controls is no name")

        // A name given twice is as unreadable as any other field given twice.
        XCTAssertNil(DashboardConnectLink(url: try XCTUnwrap(URL(string: "conduit://connect?url=a.example&name=One&name=Two"))))
    }

    func testConnectLinkNamesAreCleanedUpAndCut() {
        // Line breaks read as spaces; a right-to-left override and other
        // invisible formatting go; an emoji's joiner stays.
        XCTAssertEqual(DashboardConnectLink.displayName("Kitchen\nMac\u{202E}\t 2"), "Kitchen Mac 2")
        XCTAssertEqual(DashboardConnectLink.displayName("Den \u{1F468}\u{200D}\u{1F4BB}"), "Den \u{1F468}\u{200D}\u{1F4BB}")
        XCTAssertEqual(DashboardConnectLink.displayName("a\u{2028}b\u{0000}c"), "a b c")
        XCTAssertNil(DashboardConnectLink.displayName(nil))
        XCTAssertNil(DashboardConnectLink.displayName("\u{200D}"), "A lone joiner shows nothing")
        XCTAssertEqual(DashboardConnectLink.displayName("\u{200D} Den \u{200D}"), "Den")

        // Cut to the longest name Rename keeps, whole characters only.
        let long = String(repeating: "\u{1F1E8}\u{1F1E6}", count: 50)
        let cut = DashboardConnectLink.displayName(long)
        XCTAssertEqual(cut?.count, SavedDashboardLabel.maxLength)
        XCTAssertEqual(cut, String(repeating: "\u{1F1E8}\u{1F1E6}", count: SavedDashboardLabel.maxLength))
    }

    func testAComputersNameForItsDashboardReachesTheCode() {
        let host = ComputerSignIn.Host(url: "https://192.168.1.20:9119", method: "address", name: " Kitchen\nMac ")
        XCTAssertEqual(host.connectLink.name, "Kitchen Mac")
        XCTAssertNil(ComputerSignIn.Host(url: "https://192.168.1.20:9119", method: "address").connectLink.name)
    }

    func testConnectLinkDescriptionLeavesOutThePassword() throws {
        let link = try XCTUnwrap(DashboardConnectLink(url: XCTUnwrap(URL(string: "conduit://connect?url=hermes.example&username=eric&password=hunter2"))))
        XCTAssertFalse(String(describing: link).contains("hunter2"))
        XCTAssertFalse(String(reflecting: link).contains("hunter2"))
    }

    func testScanTellsCodesAddressesAndEverythingElseApart() {
        guard case .link(let link) = DashboardConnectLink.scan(" conduit://connect?url=mac.tailnet.ts.net:9119&username=eric ") else {
            return XCTFail("A sign-in code must read as a link")
        }
        XCTAssertEqual(link.address, "mac.tailnet.ts.net:9119")
        guard case .address(let address) = DashboardConnectLink.scan("mac.tailnet.ts.net:9119") else {
            return XCTFail("A bare dashboard address must read as an address")
        }
        XCTAssertEqual(address, "mac.tailnet.ts.net:9119")
        for text in ["", "hello world", "ftp://hermes.example", "conduit://session/abc", "conduit://connect?username=eric", "http://203.0.113.10:9119"] {
            guard case .unreadable = DashboardConnectLink.scan(text) else {
                return XCTFail("\(text) must not read as a dashboard")
            }
        }
    }

    func testOnlyLoopbackAddressesAreRefusedAsHermesOwn() {
        XCTAssertTrue(LoginAddress.isOnlyOnHermesComputer("localhost:9119"))
        XCTAssertTrue(LoginAddress.isOnlyOnHermesComputer("http://127.0.0.1:9119"))
        XCTAssertTrue(LoginAddress.isOnlyOnHermesComputer("127.0.1.1:9119"))
        XCTAssertFalse(LoginAddress.isOnlyOnHermesComputer("mac.tailnet.ts.net:9119"))
        XCTAssertFalse(LoginAddress.isOnlyOnHermesComputer("192.168.1.28:9119"))
        XCTAssertFalse(LoginAddress.isOnlyOnHermesComputer("https://hermes.example"))
    }

    func testSignInCodePromptDescribesTheLink() {
        let prompt = ConnectionSetupPrompt.signInCode.text
        XCTAssertTrue(prompt.contains("conduit://connect?url="), prompt)
        XCTAssertTrue(prompt.contains("localhost"), "The prompt must steer Hermes away from localhost: \(prompt)")
    }
}
