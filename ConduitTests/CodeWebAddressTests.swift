import UIKit
import XCTest
@testable import Conduit

/// Hermes writes a local app's address in inline code, which drew as plain
/// code, so a tap did nothing (desktop issue 2375).
final class CodeWebAddressTests: XCTestCase {
    func testCodeThatIsAWebAddressIsALink() {
        let cases: [(String, String)] = [
            ("http://localhost:3000", "http://localhost:3000"),
            ("http://localhost", "http://localhost"),
            ("http://192.168.1.20:8080/", "http://192.168.1.20:8080/"),
            ("http://[::1]:3000/a", "http://[::1]:3000/a"),
            ("https://example.com/docs?a=1#top", "https://example.com/docs?a=1#top"),
            ("HTTPS://example.com/a.md", "HTTPS://example.com/a.md"),
            (" https://example.com ", "https://example.com"),
            ("http://localhost:3000.", "http://localhost:3000"),
            ("https://example.com/a).", "https://example.com/a"),
            ("https://example.com/a_(b)", "https://example.com/a_(b)"),
            ("https://example.com/a。", "https://example.com/a"),
            ("http://localhost:3000！", "http://localhost:3000"),
            ("https://example.com/items?$filter=new", "https://example.com/items?$filter=new"),
            ("https://alice@example.com/", "https://alice@example.com/"),
        ]
        for (code, address) in cases {
            XCTAssertEqual(CodeWebAddress.url(forCode: code)?.absoluteString, address, code)
        }
    }

    func testOtherCodeStaysCode() {
        for code in [
            "pnpm build", "http", "http://", "http://.", "https://)", "see http://localhost:3000",
            "curl http://localhost:3000", "http://localhost:3000 -v", "http://localhost:PORT",
            "http://localhost:${PORT}", "https://<your-host>/x", "https://{host}/x", "https://*.example.com",
            "https://example.com/<path>", "https://example.com/${RESOURCE}", "https://example.com/users/{id}?a=1",
            "https://example.com/$RESOURCE", "https://example.com/users/:id", "http://<token>@10.0.0.5",
            "https://$USER@example.com/",
            "http://a.com,http://b.com", "localhost:3000", "example.com/a", "httpx.get", "ftp://example.com",
            "javascript:alert(1)",
        ] {
            XCTAssertNil(CodeWebAddress.url(forCode: code), code)
        }
    }

    /// The parentheses are counted once, so a long run of them costs no more
    /// than its length.
    func testALongRunOfParenthesesIsTrimmed() {
        let code = "http://x/" + String(repeating: ")", count: 20_000)
        XCTAssertEqual(CodeWebAddress.url(forCode: code)?.absoluteString, "http://x/")
    }

    func testAReplysCodeAddressIsDrawnAsALink() throws {
        let drawn = links(in: "Running at `http://localhost:3000`. Run `pnpm dev` or read `docs/guide.md`.")
        XCTAssertEqual(drawn.map(\.text), ["http://localhost:3000", "docs/guide.md"])
        XCTAssertEqual(drawn.first?.url.absoluteString, "http://localhost:3000")
        XCTAssertEqual(drawn.last.flatMap { ConduitAppLink(url: $0.url) }, .file(path: "docs/guide.md"))
    }

    /// The words of a link stay the link's, wherever they say they go.
    func testCodeInsideALinkKeepsTheLinksDestination() {
        let drawn = links(in: "[`http://localhost:3000`](https://example.com/page)")
        XCTAssertEqual(drawn.map(\.url.absoluteString), ["https://example.com/page"])
    }

    private func links(in source: String) -> [(text: String, url: URL)] {
        let bridged = SelectableTextView.bridge(
            InlineMarkdownContent.attributed(source: source, references: .empty),
            defaultFont: .systemFont(ofSize: 17),
            defaultColor: .label,
            linkColor: .link
        )
        var found: [(text: String, url: URL)] = []
        bridged.enumerateAttribute(.link, in: NSRange(location: 0, length: bridged.length)) { value, range, _ in
            if let url = value as? URL { found.append(((bridged.string as NSString).substring(with: range), url)) }
        }
        return found
    }
}
