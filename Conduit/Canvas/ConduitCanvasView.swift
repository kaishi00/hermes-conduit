//
//  ConduitCanvasView.swift
//  Conduit
//
//  Progressive-web-app-like touch-first vector Canvas viewer for iOS & iPadOS.
//  Hosts the bundled zero-network `canvas-runtime.js` inside a sandboxed
//  WKWebView (`loadHTMLString`), supports 1-finger pan, pinch-zoom, node
//  drag-to-pin, Undo/Redo, Snapshots, optional Auto-Enrich toggle, and
//  2x Retina PNG rasterization back to the Hermes host.
//

import SwiftUI
import WebKit

struct ConduitCanvasWebView: UIViewRepresentable {
    let docJSON: String
    let light: Bool
    var onPin: ((String, Double, Double) -> Void)?
    var onExportedPng: ((String) -> Void)?
    @Binding var cameraTrigger: String?
    @Binding var exportTrigger: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onPin: onPin, onExportedPng: onExportedPng)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "conduitCanvas")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.navigationDelegate = context.coordinator
        context.coordinator.pendingJSON = docJSON
        let html = ConduitCanvasResources.htmlShell(
            runtimeJS: ConduitCanvasResources.loadRuntimeJS(),
            light: light
        )
        webView.loadHTMLString(html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onPin = onPin
        context.coordinator.onExportedPng = onExportedPng
        if context.coordinator.lastJSON != docJSON {
            context.coordinator.lastJSON = docJSON
            context.coordinator.pushDoc(docJSON, to: webView)
        }
        if let cam = cameraTrigger {
            webView.evaluateJavaScript("window.__conduitCamera && window.__conduitCamera(\(cam));", completionHandler: nil)
            DispatchQueue.main.async { cameraTrigger = nil }
        }
        if exportTrigger {
            webView.evaluateJavaScript("window.__conduitExportPng && window.__conduitExportPng();", completionHandler: nil)
            DispatchQueue.main.async { exportTrigger = false }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "conduitCanvas")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var onPin: ((String, Double, Double) -> Void)?
        var onExportedPng: ((String) -> Void)?
        var pendingJSON: String?
        var lastJSON: String?
        private var loaded = false

        init(onPin: ((String, Double, Double) -> Void)?, onExportedPng: ((String) -> Void)?) {
            self.onPin = onPin
            self.onExportedPng = onExportedPng
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            if let json = pendingJSON {
                pendingJSON = nil
                pushDoc(json, to: webView)
            }
        }

        func pushDoc(_ json: String, to webView: WKWebView) {
            guard loaded else {
                pendingJSON = json
                return
            }
            webView.evaluateJavaScript("window.__conduitUpdate && window.__conduitUpdate(\(json));", completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            if type == "pin",
               let id = body["id"] as? String,
               let x = body["x"] as? Double,
               let y = body["y"] as? Double {
                onPin?(id, x, y)
            } else if type == "png", let dataUrl = body["dataUrl"] as? String {
                onExportedPng?(dataUrl)
            }
        }
    }
}

struct ConduitCanvasSheet: View {
    let doc: ConduitCanvasDoc
    var activeActor: String?
    var onPin: (String, Double, Double) -> Void
    var onUndo: () -> Void
    var onRedo: () -> Void
    var onSnapshot: () -> Void
    var onToggleAutoEnrich: () -> Void
    var onSavePng: (String) -> Void
    var onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var cameraTrigger: String?
    @State private var exportTrigger = false

    private var actorLabel: (text: String, color: Color) {
        switch activeActor {
        case "hermes": return ("Hermes enriching", .orange)
        case "live": return ("Voice sketching", .cyan)
        default: return ("Interactive", .secondary)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(doc.title)
                        .scaledFont(.headline)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(verbatim: "rev \(doc.rev)")
                            .scaledFont(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(verbatim: actorLabel.text)
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(actorLabel.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .overlay(Capsule().stroke(actorLabel.color.opacity(0.7), lineWidth: 1))
                    }
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .scaledFont(.title3)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text(verbatim: "Close canvas"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)

            ConduitCanvasWebView(
                docJSON: doc.rawJSON,
                light: colorScheme == .light,
                onPin: onPin,
                onExportedPng: onSavePng,
                cameraTrigger: $cameraTrigger,
                exportTrigger: $exportTrigger
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 14) {
                Button(action: onUndo) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(!doc.canUndo)
                .accessibilityLabel(Text(verbatim: "Undo"))

                Button(action: onRedo) {
                    Image(systemName: "arrow.uturn.forward")
                }
                .disabled(!doc.canRedo)
                .accessibilityLabel(Text(verbatim: "Redo"))

                Button { cameraTrigger = "{\"mode\":\"fit\"}" } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel(Text(verbatim: "Fit canvas"))

                Button(action: onSnapshot) {
                    Image(systemName: "bookmark")
                }
                .accessibilityLabel(Text(verbatim: "Snapshot"))

                Button(action: onToggleAutoEnrich) {
                    Image(systemName: doc.autoEnrich ? "sparkles" : "sparkle")
                        .foregroundStyle(doc.autoEnrich ? .yellow : .primary)
                }
                .accessibilityLabel(Text(verbatim: doc.autoEnrich ? "Disable auto-enrich" : "Enable auto-enrich"))

                Button { exportTrigger = true } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel(Text(verbatim: "Save PNG"))
            }
            .scaledFont(.body.weight(.medium))
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 12)
        }
        .background(colorScheme == .light ? Color(red: 0.97, green: 0.98, blue: 0.99) : Color(red: 0.04, green: 0.06, blue: 0.09))
    }
}
