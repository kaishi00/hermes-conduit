//
//  CardRuntime.swift
//  Conduit
//
//  Where an interactive card's code runs (docs/FEATURE_MAP.md: Cards Hermes
//  shows, stage 1c): one hidden web view, kept in the window so WebKit
//  doesn't pause it, whose page starts one Web Worker per card from the
//  notifier's cards/runtime.js (card-runtime.js beside this file, copied byte
//  for byte; scripts/check-card-schema.py). The page's policy lets a worker
//  eval the card's code and reach nothing: no network (default-src 'none',
//  and a content rule list that blocks every load), no storage (a data store
//  that keeps nothing); the worker inherits it, and the runtime takes away
//  what's left (fetch, sockets, other workers) before any card loads. Conduit
//  for desktop runs the same file the same way, in a sandboxed frame
//  (Eric, 2026-12-19: one execution model on every platform).
//
//  A worker that takes too long is stopped (terminate ends even a loop in
//  native code); a card that runs the web process out of memory takes the
//  page down, not the app, and every card then starts again from the state
//  this side kept (CardProgram). Proven on iOS 27.4 before it was built
//  (the card sandbox spike, 2026-12-19).
//

import CryptoKit
import Foundation
import UIKit
import WebKit

/// What a card's program needs of the runtime (CardProgram.swift); tests
/// play it themselves.
@MainActor
protocol CardRuntimeHosting: AnyObject {
    /// Makes the page, or waits for the one being made; false when it can't start.
    func prepare() async -> Bool
    func listen(_ card: String, _ reply: @escaping (CardRuntime.Reply) -> Void)
    func forget(_ card: String)
    func post(_ card: String, message: [String: Any]) async -> Bool
}

@MainActor
final class CardRuntime: NSObject, CardRuntimeHosting {
    static let shared = CardRuntime()

    /// What a card's worker said: its answer (as the runtime sent it), that
    /// it failed and is gone, or that the page went down with every worker.
    enum Reply {
        case answer([String: Any])
        case failed
        case pageLost
    }

    private var webView: WKWebView?
    private var ready = false
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    private var listeners: [String: (Reply) -> Void] = [:]
    private static let handlerName = "conduitCard"
    /// An answer larger than this is the card misbehaving: it fails. The page
    /// checks it, so the app never holds a larger one.
    static let maxAnswerBytes = 2 * 1024 * 1024

    static let runtimeSource: String? = Bundle.main.url(forResource: "card-runtime", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// The page's one script: a worker per card from the runtime's source,
    /// and the messages between this side and it. A message names its card;
    /// `stop` ends that card's worker. A worker that fails says so, and is
    /// gone; one that answers more than the app takes failed. Each ask gets one
    /// answer: anything else a card's code posts goes no further.
    static func pageScript(runtime: String) -> String {
        let source = jsonString(runtime).replacingOccurrences(of: "<", with: "\\u003c")
        return "(()=>{const SOURCE=\(source);const MAX=\(maxAnswerBytes);"
            + "const url=URL.createObjectURL(new Blob([SOURCE],{type:\"text/javascript\"}));const workers=new Map();"
            + "const post=text=>webkit.messageHandlers.\(handlerName).postMessage(text);"
            + "const tell=(card,data)=>post(JSON.stringify(Object.assign({card},data)));"
            + "const stop=card=>{const held=workers.get(card);if(held){held.w.terminate();workers.delete(card)}};"
            + "const fail=card=>{stop(card);tell(card,{failed:true})};"
            + "const answer=(card,held,data)=>{if(workers.get(card)!==held||!data||!held.asked.delete(data.id))return;"
            + "let text=\"\";try{text=JSON.stringify({card,answer:data})}catch(e){return fail(card)}"
            + "if(text.length>MAX||new TextEncoder().encode(text).length>MAX)return fail(card);post(text)};"
            + "window.conduitCard=text=>{const m=JSON.parse(text);if(!m||typeof m.card!==\"string\")return;"
            + "if(m.op===\"stop\")return stop(m.card);let held=workers.get(m.card);"
            + "if(!held){const made={w:new Worker(url),asked:new Set()};held=made;"
            + "made.w.onmessage=ev=>answer(m.card,made,ev.data);"
            + "made.w.onerror=ev=>{ev.preventDefault();if(workers.get(m.card)===made)fail(m.card)};workers.set(m.card,made)}"
            + "held.asked.add(m.message.id);held.w.postMessage(m.message)};tell(\"\",{ready:true})})()"
    }

    /// Only the page's own script runs, and the card code it evals in a
    /// worker started from a blob. Nothing is fetched, framed, shown or kept.
    static func pagePolicy(script: String) -> String {
        let hash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        return [
            "default-src 'none'",
            "script-src 'sha256-\(hash)' 'unsafe-eval'",
            "worker-src blob:",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }

    static func pageHTML(script: String) -> String {
        "<!doctype html><meta charset=\"utf-8\">"
            + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(pagePolicy(script: script))\">"
            + "<title>Card runtime</title><script>\(script)</script>"
    }

    /// Where the page says it is: an origin of its own that nothing serves.
    static let pageURL = URL(string: "https://card-runtime.invalid/")!

    /// Every load the page could make, blocked, but the page itself (a
    /// worker's blob: script is no load from anywhere, so it still starts).
    /// One rule per scheme: WebKit refuses a list whose filter has `|`, and
    /// with no list the page never loads, so no card's code runs.
    static let blockEverything = """
    [{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^https://card-runtime\\\\.invalid/$","resource-type":["document"]},
      "action":{"type":"ignore-previous-rules"}}]
    """

    private static func jsonString(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
    }

    // MARK: Asking

    /// Hears a card's replies; replaces what heard it before.
    func listen(_ card: String, _ reply: @escaping (Reply) -> Void) {
        listeners[card] = reply
    }

    func forget(_ card: String) {
        listeners[card] = nil
        guard ready, let webView else { return }
        send(["card": card, "op": "stop"], to: webView)
    }

    /// Sends a card's worker a message, once the page is ready; false when it
    /// can't start (no window, no runtime).
    func post(_ card: String, message: [String: Any]) async -> Bool {
        // A card stopped while the page started has no listener left: its
        // load would start a worker nothing stops.
        guard await prepare(), let webView, listeners[card] != nil else { return false }
        send(["card": card, "message": message], to: webView)
        return true
    }

    private func send(_ message: [String: Any], to webView: WKWebView) {
        webView.callAsyncJavaScript("conduitCard(text)", arguments: ["text": Self.jsonString(message)],
                                    in: nil, in: .page, completionHandler: nil)
    }

    // MARK: The page

    func prepare() async -> Bool {
        // A card can be drawn a moment before its window is up (a scene
        // connecting): the page waits for one.
        for _ in 0..<20 {
            if webView != nil || Self.window != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if ready, webView != nil { return true }
        if webView == nil {
            guard makePage() else { return false }
        }
        return await withCheckedContinuation { waiting.append($0) }
    }

    /// The window the page is kept in: the key one, else any on screen (none
    /// is key while a scene connects, or while another app has the keyboard).
    private static var window: UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow)
            ?? windows.first { !$0.isHidden && $0.windowScene?.activationState != .background }
    }

    private func makePage() -> Bool {
        guard let runtime = Self.runtimeSource, let window = Self.window else { return false }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(CardRuntimeHandler(runtime: self), name: Self.handlerName)
        let view = WKWebView(frame: CGRect(x: -100, y: 0, width: 1, height: 1), configuration: configuration)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.isOpaque = false
        view.alpha = 0.01
        view.navigationDelegate = self
        webView = view
        // Kept in the window, off its edge: a web view out of one is paused.
        window.addSubview(view)
        let script = Self.pageScript(runtime: runtime)
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "conduit-card-runtime", encodedContentRuleList: Self.blockEverything
        ) { [weak self, weak view] list, _ in
            Task { @MainActor in
                guard let self, let view, self.webView === view else { return }
                guard let list else { return self.lose() }
                view.configuration.userContentController.add(list)
                view.loadHTMLString(Self.pageHTML(script: script), baseURL: Self.pageURL)
            }
        }
        // A page that never says it's ready (it didn't load, or its script
        // was refused) is lost, so the cards waiting on it stop.
        Task { @MainActor [weak self, weak view] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let view, self.webView === view, !self.ready else { return }
            self.lose()
        }
        return true
    }

    fileprivate func received(_ body: Any) {
        guard let text = body as? String, text.utf8.count <= Self.maxAnswerBytes,
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let card = object["card"] as? String else { return }
        if card.isEmpty, object["ready"] as? Bool == true {
            ready = true
            let resumed = waiting
            waiting = []
            resumed.forEach { $0.resume(returning: true) }
            return
        }
        guard let listener = listeners[card] else { return }
        if object["failed"] as? Bool == true {
            listeners[card] = nil
            listener(.failed)
        } else if let answer = object["answer"] as? [String: Any] {
            listener(.answer(answer))
        }
    }

    /// The page is gone (its process ran out of memory, or never loaded):
    /// every card hears it, and the next ask makes a new page.
    fileprivate func lose() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        webView?.removeFromSuperview()
        webView = nil
        ready = false
        let resumed = waiting
        waiting = []
        resumed.forEach { $0.resume(returning: false) }
        let heard = listeners
        listeners = [:]
        heard.values.forEach { $0(.pageLost) }
    }
}

extension CardRuntime: WKNavigationDelegate {
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        lose()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, !ready else { return }
        lose()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, !ready else { return }
        lose()
    }

    /// The page is the string it was given: it goes nowhere.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let url = navigationAction.request.url
        decisionHandler(isMainFrame && (url == Self.pageURL || url?.scheme == "about") ? .allow : .cancel)
    }
}

/// Holds the runtime weakly: a content controller keeps its handlers.
private final class CardRuntimeHandler: NSObject, WKScriptMessageHandler {
    weak var runtime: CardRuntime?

    init(runtime: CardRuntime) {
        self.runtime = runtime
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { runtime?.received(body) }
    }
}
