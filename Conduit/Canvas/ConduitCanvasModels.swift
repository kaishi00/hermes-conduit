//
//  ConduitCanvasModels.swift
//  Conduit
//
//  Conduit Canvas: shared live vector diagram models, `::canvas{id="…"}`
//  directive parsing, and bundled schema/runtime loaders (byte-identical to
//  hermes-conduit-notifier/canvas/{canvas-schema.json,runtime.js}).
//

import Foundation

struct ConduitCanvasWorld: Codable, Equatable {
    let width: Int
    let height: Int
}

struct ConduitCanvasSnapshot: Codable, Equatable, Identifiable {
    let name: String
    let rev: Int
    var id: String { "\(name)-\(rev)" }
}

struct ConduitCanvasDoc: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let rev: Int
    let layout: String
    let theme: String
    let world: ConduitCanvasWorld
    let sessionID: String
    let autoEnrich: Bool
    let snapshots: [ConduitCanvasSnapshot]
    let canUndo: Bool
    let canRedo: Bool
    let recentActors: [String: String]?
    /// Raw JSON string handed directly to `ConduitCanvasRuntime.update(doc)`.
    var rawJSON: String = "{}"

    enum CodingKeys: String, CodingKey {
        case id, title, rev, layout, theme, world, snapshots
        case sessionID = "session_id"
        case autoEnrich = "auto_enrich"
        case canUndo = "can_undo"
        case canRedo = "can_redo"
        case recentActors = "recent_actors"
    }

    static func decode(from data: Data) throws -> ConduitCanvasDoc {
        var doc = try JSONDecoder().decode(ConduitCanvasDoc.self, from: data)
        doc.rawJSON = String(data: data, encoding: .utf8) ?? "{}"
        return doc
    }
}

struct ConduitCanvasDirective: Equatable {
    let id: String

    private static let pattern = try! NSRegularExpression(
        pattern: #"(?:^|(?<=\s))::canvas\{\s*id="([a-z0-9][a-z0-9_-]{1,63})"\s*\}"#
    )

    static func extractIDs(in text: String) -> [String] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            return ns.substring(with: match.range(at: 1))
        }
    }
}

enum ConduitCanvasResources {
    static let toolName = "conduit_canvas"
    static let capability = "canvas-v1"
    static let basePath = "/api/plugins/conduit_push/canvas"

    static func loadRuntimeJS(bundle: Bundle = .main) -> String {
        guard let url = bundle.url(forResource: "canvas-runtime", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func loadToolSchemaData(bundle: Bundle = .main) -> Data? {
        guard let url = bundle.url(forResource: "canvas-schema", withExtension: "json") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    static let liveCallInstructions: String = """

    Conduit Canvas: the user has a live shared vector canvas in Conduit right beside this call. \
    Call conduit_canvas directly to open a blank canvas, sketch nodes/groups/edges, style colors/widths/opacity, \
    adjust the viewport (fit, focus, pan, zoom, resize), bookmark/restore snapshots, undo/redo, or export PNG/Live Page. \
    When deeper research is needed to fill node info boxes, keep driving the diagram live while escalating to Hermes — \
    both models share the same canvas concurrently via rev-based auto-rebased commits.
    """

    static func htmlShell(runtimeJS: String, light: Bool = false, selectable: Bool = false) -> String {
        let bg = light ? "#F8FAFC" : "#0B0F17"
        let pinHandler = selectable ? "null" : """
        function (id, x, y) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.conduitCanvas) {
            window.webkit.messageHandlers.conduitCanvas.postMessage({ type: 'pin', id: id, x: x, y: y });
          }
        }
        """
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>
          html, body, #stage { margin: 0; padding: 0; width: 100%; height: 100%; background: \(bg); overflow: hidden; }
        </style>
        </head>
        <body>
        <div id="stage"></div>
        <script>
        \(runtimeJS)
        </script>
        <script>
          window.__conduitCtrl = ConduitCanvasRuntime.mount(document.getElementById('stage'), {
            light: \(light ? "true" : "false"),
            onSelect: \(selectable ? "function(id) { window.webkit.messageHandlers.conduitCanvas.postMessage({ type: 'selection', id: id }); }" : "null"),
            // The shared renderer enables rotate-to-fit only for viewport observers.
            onView: function () {},
            onPin: \(pinHandler)
          });
          window.__conduitUpdate = function (doc) {
            if (window.__conduitCtrl) window.__conduitCtrl.update(doc);
          };
          window.__conduitCamera = function (cam) {
            if (window.__conduitCtrl) window.__conduitCtrl.applyCamera(cam);
          };
          window.__conduitExportPng = function () {
            if (!window.__conduitCtrl) return;
            window.__conduitCtrl.exportPng(2).then(function (dataUrl) {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.conduitCanvas) {
                window.webkit.messageHandlers.conduitCanvas.postMessage({ type: 'png', dataUrl: dataUrl });
              }
            });
          };
        </script>
        </body>
        </html>
        """
    }
}
