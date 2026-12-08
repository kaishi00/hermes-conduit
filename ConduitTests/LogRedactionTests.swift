import XCTest
@testable import Conduit

/// Errors logged with `privacy: .public` go through LogRedaction, so the
/// addresses inside them never reach the system log.
final class LogRedactionTests: XCTestCase {
    func testURLErrorDescriptionKeepsItsCodeAndDropsTheAddress() {
        let url = URL(string: "https://dash.example.com:9119/api/sessions?token=secret")!
        let error = URLError(.cannotConnectToHost, userInfo: [
            NSURLErrorFailingURLErrorKey: url,
            NSURLErrorFailingURLStringErrorKey: url.absoluteString,
        ])
        let text = LogRedaction.describing(error)
        XCTAssertTrue(text.contains("-1004"), text)
        XCTAssertFalse(text.contains("dash.example.com"), text)
        XCTAssertFalse(text.contains("secret"), text)
        XCTAssertTrue(text.contains("<url>"), text)
    }

    func testMessageRedactsAnAddressInTheLocalizedDescription() {
        let error = NSError(domain: "Test", code: 7, userInfo: [
            NSLocalizedDescriptionKey: "Couldn't reach ws://192.168.1.20:8765/v1/realtime, giving up",
        ])
        XCTAssertEqual(LogRedaction.message(error), "Couldn't reach <url>, giving up")
    }

    func testEverySchemeIsRedactedAndPlainTextIsKept() {
        XCTAssertEqual(
            LogRedaction.redactingURLs("a http://h/x b wss://h:1/y?z=1 c conduit://connect?url=u d"),
            "a <url> b <url> c <url> d"
        )
        XCTAssertEqual(LogRedaction.redactingURLs("The operation couldn’t be completed. (Code 3)"),
                       "The operation couldn’t be completed. (Code 3)")
    }

    func testATLSErrorLosesTheHostItDistrusts() {
        let error = NSError(domain: NSURLErrorDomain, code: -1202, userInfo: [
            NSLocalizedDescriptionKey: "The certificate for this server is invalid. You might be connecting to a server that is pretending to be “dash.example.com” which could put your confidential information at risk.",
        ])
        let text = LogRedaction.message(error)
        XCTAssertFalse(text.contains("example.com"), text)
        XCTAssertTrue(text.contains("pretending to be “<host>”"), text)
        XCTAssertEqual(LogRedaction.redactingURLs("pretending to be “localhost” which"), "pretending to be “<host>” which")
    }

    func testBareHostsAndAddressesAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redactingURLs("Could not connect to agriass-air.local:9119, then Mac.Local:80."),
            "Could not connect to <host>, then <host>."
        )
        XCTAssertEqual(
            LogRedaction.redactingURLs("192.168.1.20:8765 refused; [fe80::1%25en0]:9119 and 100.64.0.1."),
            "<host> refused; <host> and <host>."
        )
        XCTAssertEqual(LogRedaction.redactingURLs("foo.tail1234.ts.net timed out"), "<host> timed out")
        XCTAssertEqual(
            LogRedaction.redactingURLs("GET backup.example.com/dump?token=abc failed (retry)."),
            "GET <host> failed (retry)."
        )
        XCTAssertEqual(LogRedaction.redactingURLs("backup.example.com/dump.json"), "<host>")
        XCTAssertEqual(LogRedaction.redactingURLs("example.com?token=abc and my_host.lan"), "<host> and <host>")
        XCTAssertEqual(
            LogRedaction.redactingURLs("Could not reach mac-mini:9119/api/sessions or localhost:9120 (Localhost:80)."),
            "Could not reach <host> or <host> (<host>)."
        )
        XCTAssertEqual(
            LogRedaction.redactingURLs("Gateway at localhost:9120/api?token=secret refused"),
            "Gateway at <host> refused"
        )
    }

    func testALongTextIsCutBeforeItIsScanned() {
        let long = String(repeating: "a", count: 50_000) + " example.com"
        XCTAssertEqual(LogRedaction.redactingURLs(long), "…")
        // A cut that falls inside an address drops the unfinished word.
        let prose = String(repeating: "x ", count: 495) // 990 characters
        let cutAddress = LogRedaction.redactingURLs(prose + "192.168.12.34 refused")
        XCTAssertFalse(cutAddress.contains("192.168"), cutAddress)
        XCTAssertTrue(cutAddress.hasSuffix(" …"), cutAddress)
        XCTAssertLessThanOrEqual(cutAddress.count, LogRedaction.longestScannedText + 2)
        XCTAssertEqual(LogRedaction.redactingURLs("see example.com"), "see <host>")
    }

    func testTypeNamesVersionsAndFileNamesAreKept() {
        for text in [
            "HermesClientError.invalidResponse(statusCode: 500)",
            "Swift.DecodingError.keyNotFound(CodingKeys(stringValue: \"session_id\", intValue: nil))",
            "The file “config.yaml” couldn’t be opened.",
            "Version 1.2.3 at 12:30, item [0], e.g. this.",
            "Retry at 12:30/45, status:500 and code:2.",
            "Could not read data.xml or Base.xcconfig",
            "Error Domain=NSURLErrorDomain Code=-1200 UserInfo={_kCFStreamErrorCodeKey=-9813}",
        ] {
            XCTAssertEqual(LogRedaction.redactingURLs(text), text)
        }
    }

    func testAnAbsentErrorReadsNil() {
        let none: Error? = nil
        XCTAssertEqual(LogRedaction.describing(none), "nil")
        let some: Error? = URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://h/p"])
        XCTAssertFalse(LogRedaction.describing(some).contains("https://"))
    }

    func testPunctuationInsideAURLIsRedactedButNotAfterIt() {
        XCTAssertEqual(
            LogRedaction.redactingURLs("see https://h/api/a,b;c?token=secret (retry)."),
            "see <url> (retry)."
        )
        XCTAssertEqual(
            LogRedaction.redactingURLs("(at https://h/p). Next: http://[fe80::1%25en0]:9119/api?token=x]"),
            "(at <url>). Next: <url>]"
        )
    }

    func testUserInfoEntriesStaySeparated() {
        XCTAssertEqual(
            LogRedaction.redactingURLs("{NSErrorFailingURLStringKey=https://h/a, NSErrorFailingURLKey=https://h/a}"),
            "{NSErrorFailingURLStringKey=<url>, NSErrorFailingURLKey=<url>}"
        )
    }

    /// Static source contract: nothing named like a session id is logged
    /// .public, an error's own text is logged .public only through
    /// LogRedaction (issue 4190), and every logger uses the app's one
    /// subsystem. The error check is best-effort: it knows a value named
    /// like an error (`error`, `lastError`, `err`) written on one line, not
    /// an error under another name or an interpolation split across lines.
    func testSourcesLogSessionIdsHashedOnOneSubsystem() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ConduitTests
            .deletingLastPathComponent() // repo root
        let publicSessionID = try NSRegularExpression(
            pattern: #"(?i)session_?id[^,)\n]*, privacy: \.public\)"#
        )
        let publicErrorText = try NSRegularExpression(
            pattern: #"\\\((?:\w*[Ee]rror(?:\.localizedDescription|\.message|\.description)?|String\(describing: \w*[Ee]rror\)|err|\w*[Ee]rror as NSError), privacy: \.public\)"#
        )
        var offenders: [String] = []
        var scanned = 0
        for folder in ["Conduit", "Shared", "ConduitWatch", "ConduitNotificationService", "ConduitLocationPush"] {
            let enumerator = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            while let file = enumerator?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let source = try String(contentsOf: file, encoding: .utf8)
                scanned += 1
                let range = NSRange(source.startIndex..., in: source)
                if publicSessionID.firstMatch(in: source, range: range) != nil {
                    offenders.append("\(file.lastPathComponent): a session id logged .public")
                }
                if publicErrorText.firstMatch(in: source, range: range) != nil {
                    offenders.append("\(file.lastPathComponent): error text logged .public without LogRedaction")
                }
                if source.contains(#"subsystem: "com.milim.conduit""#) {
                    offenders.append("\(file.lastPathComponent): subsystem com.milim.conduit")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the sources were not found from \(root.path)")
        XCTAssertEqual(offenders, [])
    }
}
