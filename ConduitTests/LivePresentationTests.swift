import WebKit
import XCTest
@testable import Conduit

@MainActor
final class LivePresentationTests: XCTestCase {
    private let deck = """
    <!doctype html>
    <!-- conduit:slides-v1 -->
    <html><head></head><body>
    <main data-conduit-deck>
      <section data-conduit-slide><h1>One</h1></section>
      <section data-conduit-slide><h1>Two</h1><input id="notes"></section>
      <section data-conduit-slide><h1>Three</h1></section>
    </main>
    </body></html>
    """

    func testOnlyExplicitlyMarkedPagesPresent() {
        XCTAssertTrue(LivePresentation.recognizes(deck))
        XCTAssertTrue(LivePresentation.recognizes("<!DOCTYPE HTML><!-- conduit:slides-v1 --><html>"))
        XCTAssertFalse(LivePresentation.recognizes("<!doctype html><!-- other --><!-- conduit:slides-v1 -->"))
        XCTAssertFalse(LivePresentation.recognizes("<!doctype html><p><!-- conduit:slides-v1 --></p>"))
        XCTAssertFalse(LivePresentation.recognizes("<!doctype html><html><h1>Ordinary page</h1></html>"))
        XCTAssertFalse(LivePresentation.recognizes("<!doctype html>\n<!-- conduit:slides-v2 -->"))
        // A republish that compacts the two lines still presents.
        XCTAssertTrue(LivePresentation.recognizes("<!doctype html><!-- conduit:slides-v1 --><html></html>"))
    }

    func testPresenterEscapesLocalizedLabelsForAnHTMLScript() {
        let prelude = LivePresentation.prelude(previous: "</script><img>", next: "Next", countLabel: "Slide", navigationLabel: "Slide navigation")
        XCTAssertFalse(prelude.contains("</script><img>"))
        XCTAssertTrue(prelude.contains("\\u003c"))
    }

    func testPresentationControlsNavigateWithoutLosingTheOriginalDeck() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        let prelude = LivePresentation.prelude(previous: "Previous", next: "Next", countLabel: "Slide", navigationLabel: "Slide navigation", controlFontSize: 32)
        // The document full screen builds (PresentedLivePage), so the theme
        // prelude, CSP and bridge scripts are in it too.
        let page = HTMLPreviewPage.framed(
            deck, theme: HTMLPreviewTheme(light: true),
            presentation: .fullScreen, headAddition: prelude
        )
        view.loadHTMLString(page, baseURL: nil)

        var ready = false
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("!!document.querySelector('#conduit-slide-controls')")) as? Bool == true {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard ready else { return XCTFail("Presentation controls never appeared") }
        let barLabel = try await view.evaluateJavaScript(
            "document.querySelector('#conduit-slide-controls').getAttribute('aria-label')"
        ) as? String
        XCTAssertEqual(barLabel, "Slide navigation", "the bar has its own name, not the counter's word")

        func visibleSlide() async throws -> String? {
            try await view.evaluateJavaScript("document.querySelector('[data-conduit-slide]:not([hidden]) h1').textContent") as? String
        }
        let font = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#conduit-slide-controls')).fontSize") as? String
        XCTAssertEqual(font, "32px")
        let first = try await visibleSlide()
        XCTAssertEqual(first, "One")
        _ = try await view.evaluateJavaScript("document.querySelector('#conduit-slide-controls button:last-child').click()")
        let second = try await visibleSlide()
        XCTAssertEqual(second, "Two")
        _ = try await view.evaluateJavaScript("""
        document.querySelector('#notes').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}))
        """)
        let stillSecond = try await visibleSlide()
        XCTAssertEqual(stillSecond, "Two")
        _ = try await view.evaluateJavaScript("""
        document.dispatchEvent(new KeyboardEvent('keydown',{key:'End',bubbles:true}))
        """)
        let last = try await visibleSlide()
        XCTAssertEqual(last, "Three")
        let disabled = try await view.evaluateJavaScript("document.querySelector('#conduit-slide-controls button:last-child').disabled") as? Bool
        XCTAssertEqual(disabled, true)
        _ = try await view.evaluateJavaScript("""
        document.dispatchEvent(new KeyboardEvent('keydown',{key:'Home',bubbles:true}))
        """)
        let backToFirst = try await visibleSlide()
        XCTAssertEqual(backToFirst, "One")
        _ = try await view.evaluateJavaScript("""
        (() => {
          const deck = document.querySelector('[data-conduit-deck]');
          const start = new Event('touchstart');
          Object.defineProperty(start, 'touches', {value: [{clientX: 180, clientY: 80}]});
          deck.dispatchEvent(start);
          const end = new Event('touchend');
          Object.defineProperty(end, 'changedTouches', {value: [{clientX: 55, clientY: 82}]});
          Object.defineProperty(end, 'touches', {value: []});
          deck.dispatchEvent(end);
        })()
        """)
        let afterSwipe = try await visibleSlide()
        XCTAssertEqual(afterSwipe, "Two")
        let total = try await view.evaluateJavaScript("document.querySelectorAll('[data-conduit-slide]').length") as? Int
        XCTAssertEqual(total, 3)
    }
}
