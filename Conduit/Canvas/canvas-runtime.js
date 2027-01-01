/*
 * Conduit Canvas Runtime: lightweight ELK-compatible vector graph layout +
 * SVG 2.0 renderer + interactive pan/zoom/pin controller + 2x PNG exporter.
 *
 * One self-contained, zero-watermark, zero-network file shared byte for byte
 * across hermes-conduit-notifier, hermes-conduit (iOS WKWebView), and
 * hermes-conduit-desktop (Electron). Tested directly with Node.js.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) {
    module.exports = factory();
  } else {
    root.ConduitCanvasRuntime = factory();
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  var TONE_PALETTE = {
    neutral: { fill: "#181C24", stroke: "#475569", text: "#F1F5F9", muted: "#94A3B8", badgeBg: "#263042" },
    accent: { fill: "#162033", stroke: "#3B82F6", text: "#EFF6FF", muted: "#93C5FD", badgeBg: "#1D3557" },
    good: { fill: "#112620", stroke: "#10B981", text: "#ECFDF5", muted: "#6EE7B7", badgeBg: "#143D30" },
    emerald: { fill: "#112620", stroke: "#10B981", text: "#ECFDF5", muted: "#6EE7B7", badgeBg: "#143D30" },
    warning: { fill: "#2B2112", stroke: "#F59E0B", text: "#FFFBEB", muted: "#FCD34D", badgeBg: "#423115" },
    amber: { fill: "#2B2112", stroke: "#F59E0B", text: "#FFFBEB", muted: "#FCD34D", badgeBg: "#423115" },
    bad: { fill: "#2D1519", stroke: "#EF4444", text: "#FEF2F2", muted: "#FCA5A5", badgeBg: "#471C22" },
    purple: { fill: "#211733", stroke: "#8B5CF6", text: "#F5F3FF", muted: "#C4B5FD", badgeBg: "#322052" },
    cyan: { fill: "#102630", stroke: "#06B6D4", text: "#ECFEFF", muted: "#67E8F9", badgeBg: "#153A4A" }
  };

  var LIGHT_PALETTE = {
    neutral: { fill: "#FFFFFF", stroke: "#64748B", text: "#0F172A", muted: "#475569", badgeBg: "#F1F5F9" },
    accent: { fill: "#EFF6FF", stroke: "#2563EB", text: "#1E3A8A", muted: "#3B82F6", badgeBg: "#DBEAFE" },
    good: { fill: "#ECFDF5", stroke: "#059669", text: "#064E3B", muted: "#047857", badgeBg: "#D1FAE5" },
    emerald: { fill: "#ECFDF5", stroke: "#059669", text: "#064E3B", muted: "#047857", badgeBg: "#D1FAE5" },
    warning: { fill: "#FFFBEB", stroke: "#D97706", text: "#78350F", muted: "#B45309", badgeBg: "#FEF3C7" },
    amber: { fill: "#FFFBEB", stroke: "#D97706", text: "#78350F", muted: "#B45309", badgeBg: "#FEF3C7" },
    bad: { fill: "#FEF2F2", stroke: "#DC2626", text: "#7F1D1D", muted: "#B91C1C", badgeBg: "#FEE2E2" },
    purple: { fill: "#F5F3FF", stroke: "#7C3AED", text: "#4C1D95", muted: "#6D28D9", badgeBg: "#EDE9FE" },
    cyan: { fill: "#ECFEFF", stroke: "#0891B2", text: "#164E63", muted: "#0E7490", badgeBg: "#CFFAFE" }
  };

  var ACTOR_HALO = {
    live: "#06B6D4",
    hermes: "#F59E0B",
    user: "#A855F7"
  };

  function esc(str) {
    return String(str == null ? "" : str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function safeColor(value, fallback) {
    if (typeof value !== "string") return fallback;
    var s = value.trim();
    if (/^#[0-9a-fA-F]{3,8}$/.test(s)) return s;
    if (/^rgba?\(\s*\d+\s*,\s*\d+\s*,\s*\d+(?:\s*,\s*[0-9.]+)?\s*\)$/.test(s)) return s;
    return fallback;
  }

  function clamp(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v));
  }

  function paletteFor(tone, light) {
    var map = light ? LIGHT_PALETTE : TONE_PALETTE;
    return map[tone] || map.neutral;
  }

  /** Estimate intrinsic node dimensions from label, subtitle, badges, kv rows, note. */
  function measureNode(node) {
    var label = String(node.label || node.id || "");
    var subtitle = String(node.subtitle || "");
    var info = node.info && typeof node.info === "object" ? node.info : {};
    var badges = Array.isArray(info.badges) ? info.badges : [];
    var kv = Array.isArray(info.kv) ? info.kv : [];
    var note = typeof info.note === "string" ? info.note.trim() : "";

    var shape = node.shape || (kv.length > 0 || badges.length > 0 ? "card" : "rect");
    var minW = shape === "diamond" ? 160 : shape === "pill" ? 130 : 176;
    var maxChar = Math.max(label.length, subtitle.length * 0.85);
    for (var i = 0; i < kv.length; i++) {
      var rowLen = String(kv[i].k || "").length + String(kv[i].v || "").length + 3;
      if (rowLen > maxChar) maxChar = rowLen;
    }
    var w = clamp(Math.round(44 + maxChar * 7.6), minW, 340);
    if (badges.length > 0) {
      var badgeW = 28;
      for (var b = 0; b < badges.length; b++) {
        badgeW += String(badges[b].text || "").length * 6.8 + 20;
      }
      w = clamp(Math.max(w, Math.round(badgeW)), minW, 360);
    }

    var h = 48;
    if (subtitle) h += 16;
    if (badges.length > 0) h += 26;
    if (kv.length > 0) h += 12 + kv.length * 20;
    if (note) h += 14 + Math.min(4, Math.ceil(note.length / 36)) * 15;
    if (shape === "diamond") {
      w = Math.max(w, 170);
      h = Math.max(h + 24, 108);
    } else if (shape === "cylinder") {
      h += 18;
    }
    return { w: w, h: h, shape: shape };
  }

  /**
   * Build an ELK-compatible JSON graph object from a Conduit Canvas document.
   * Can be handed directly to elkjs (`elk.layout(toElkGraph(doc))`) or to our
   * built-in deterministic layered/radial layout engine (`computeLayout(doc)`).
   */
  function toElkGraph(doc) {
    var layout = (doc && doc.layout) || "LR";
    var dirMap = { LR: "RIGHT", RL: "LEFT", TB: "DOWN", BT: "UP" };
    var algorithm = layout === "RADIAL" || layout === "MINDMAP" ? "radial" : layout === "FREE" ? "fixed" : "layered";
    var nodes = Array.isArray(doc && doc.nodes) ? doc.nodes : [];
    var edges = Array.isArray(doc && doc.edges) ? doc.edges : [];
    var groups = Array.isArray(doc && doc.groups) ? doc.groups : [];

    var groupMap = {};
    var children = [];
    for (var g = 0; g < groups.length; g++) {
      var grp = {
        id: groups[g].id,
        labels: [{ text: groups[g].label || groups[g].id }],
        layoutOptions: { "elk.padding": "[top=40,left=20,bottom=20,right=20]" },
        children: []
      };
      groupMap[grp.id] = grp;
      children.push(grp);
    }
    for (var i = 0; i < nodes.length; i++) {
      var n = nodes[i];
      var m = measureNode(n);
      var child = {
        id: n.id,
        width: m.w,
        height: m.h,
        labels: [{ text: n.label || n.id }]
      };
      if (n.pin && typeof n.pin.x === "number" && typeof n.pin.y === "number") {
        child.x = n.pin.x;
        child.y = n.pin.y;
      }
      if (n.group && groupMap[n.group]) {
        groupMap[n.group].children.push(child);
      } else {
        children.push(child);
      }
    }
    var elkEdges = [];
    for (var e = 0; e < edges.length; e++) {
      elkEdges.push({
        id: edges[e].id || ("e_" + e),
        sources: [edges[e].from],
        targets: [edges[e].to]
      });
    }
    return {
      id: (doc && doc.id) || "canvas",
      layoutOptions: {
        "elk.algorithm": algorithm,
        "elk.direction": dirMap[layout] || "RIGHT",
        "elk.spacing.nodeNode": "44",
        "elk.layered.spacing.nodeNodeBetweenLayers": "76",
        "elk.edgeRouting": "ORTHOGONAL"
      },
      children: children,
      edges: elkEdges
    };
  }

  /**
   * Deterministic lightweight Sugiyama layered + radial/mindmap + compound-group
   * layout engine. Respects pinned node coordinates (`node.pin = {x, y}`).
   */
  function computeLayout(doc) {
    var nodes = Array.isArray(doc && doc.nodes) ? doc.nodes : [];
    var edges = Array.isArray(doc && doc.edges) ? doc.edges : [];
    var groups = Array.isArray(doc && doc.groups) ? doc.groups : [];
    var layout = (doc && doc.layout) || "LR";

    var nodeById = {};
    var sizes = {};
    for (var i = 0; i < nodes.length; i++) {
      nodeById[nodes[i].id] = nodes[i];
      sizes[nodes[i].id] = measureNode(nodes[i]);
    }

    // Build adjacency for layering
    var outgoing = {};
    var incoming = {};
    for (var j = 0; j < nodes.length; j++) {
      outgoing[nodes[j].id] = [];
      incoming[nodes[j].id] = [];
    }
    for (var e = 0; e < edges.length; e++) {
      var ed = edges[e];
      if (nodeById[ed.from] && nodeById[ed.to] && ed.from !== ed.to) {
        outgoing[ed.from].push(ed.to);
        incoming[ed.to].push(ed.from);
      }
    }

    var positions = {};

    if (layout === "RADIAL" || layout === "MINDMAP") {
      // BFS radial rings from root(s)
      var roots = [];
      for (var r = 0; r < nodes.length; r++) {
        if (incoming[nodes[r].id].length === 0) roots.push(nodes[r].id);
      }
      if (roots.length === 0 && nodes.length > 0) roots.push(nodes[0].id);
      var depth = {};
      var queue = [];
      for (var rq = 0; rq < roots.length; rq++) {
        depth[roots[rq]] = 0;
        queue.push(roots[rq]);
      }
      while (queue.length > 0) {
        var cur = queue.shift();
        var outs = outgoing[cur] || [];
        for (var oi = 0; oi < outs.length; oi++) {
          if (depth[outs[oi]] === undefined) {
            depth[outs[oi]] = depth[cur] + 1;
            queue.push(outs[oi]);
          }
        }
      }
      var rings = {};
      for (var ni = 0; ni < nodes.length; ni++) {
        var nid = nodes[ni].id;
        var d = depth[nid] === undefined ? 1 : depth[nid];
        if (!rings[d]) rings[d] = [];
        rings[d].push(nid);
      }
      var ringKeys = Object.keys(rings).map(Number).sort(function (a, b) { return a - b; });
      for (var rk = 0; rk < ringKeys.length; rk++) {
        var ring = rings[ringKeys[rk]];
        var rad = ringKeys[rk] === 0 ? 0 : 210 + (ringKeys[rk] - 1) * 230;
        for (var ri = 0; ri < ring.length; ri++) {
          var id = ring[ri];
          var sz = sizes[id];
          var angle = ring.length === 1 ? 0 : (2 * Math.PI * ri) / ring.length - Math.PI / 2;
          var cx = ringKeys[rk] === 0 ? (ri - (ring.length - 1) / 2) * 240 : Math.cos(angle) * rad;
          var cy = ringKeys[rk] === 0 ? 0 : Math.sin(angle) * rad;
          positions[id] = { x: Math.round(cx - sz.w / 2), y: Math.round(cy - sz.h / 2), w: sz.w, h: sz.h };
        }
      }
    } else if (layout === "FREE") {
      var cols = Math.max(1, Math.ceil(Math.sqrt(nodes.length)));
      for (var fi = 0; fi < nodes.length; fi++) {
        var fn = nodes[fi];
        var fsz = sizes[fn.id];
        var col = fi % cols;
        var row = Math.floor(fi / cols);
        positions[fn.id] = { x: 80 + col * 280, y: 80 + row * 170, w: fsz.w, h: fsz.h };
      }
    } else {
      // Sugiyama longest-path layering with cycle break + barycenter ordering
      var rank = {};
      var inDeg = {};
      var q = [];
      for (var k = 0; k < nodes.length; k++) {
        var idK = nodes[k].id;
        inDeg[idK] = incoming[idK].length;
        rank[idK] = 0;
        if (inDeg[idK] === 0) q.push(idK);
      }
      var visited = {};
      var topo = [];
      while (q.length > 0) {
        var u = q.shift();
        visited[u] = true;
        topo.push(u);
        var nexts = outgoing[u];
        for (var nx = 0; nx < nexts.length; nx++) {
          var v = nexts[nx];
          if (rank[v] < rank[u] + 1) rank[v] = rank[u] + 1;
          inDeg[v] -= 1;
          if (inDeg[v] === 0) q.push(v);
        }
      }
      for (var rem = 0; rem < nodes.length; rem++) {
        if (!visited[nodes[rem].id]) topo.push(nodes[rem].id);
      }

      // Group into layers; cluster nodes sharing the same group near each other
      var layers = {};
      var maxLayer = 0;
      for (var ti = 0; ti < topo.length; ti++) {
        var tid = topo[ti];
        var lr = rank[tid] || 0;
        if (lr > maxLayer) maxLayer = lr;
        if (!layers[lr]) layers[lr] = [];
        layers[lr].push(tid);
      }

      // 2-pass barycenter crossing reduction + group cohesion
      var orderPos = {};
      for (var l0 = 0; l0 <= maxLayer; l0++) {
        var list0 = layers[l0] || [];
        list0.sort(function (a, b) {
          var ga = (nodeById[a].group || "");
          var gb = (nodeById[b].group || "");
          if (ga !== gb) return ga < gb ? -1 : 1;
          return a < b ? -1 : 1;
        });
        for (var idx0 = 0; idx0 < list0.length; idx0++) orderPos[list0[idx0]] = idx0;
      }
      for (var pass = 0; pass < 2; pass++) {
        for (var l = 1; l <= maxLayer; l++) {
          var arr = layers[l] || [];
          arr.sort(function (a, b) {
            var ba = barycenter(incoming[a], orderPos, orderPos[a]);
            var bb = barycenter(incoming[b], orderPos, orderPos[b]);
            if (Math.abs(ba - bb) > 0.01) return ba - bb;
            var ga = (nodeById[a].group || "");
            var gb = (nodeById[b].group || "");
            return ga < gb ? -1 : ga > gb ? 1 : 0;
          });
          for (var ai = 0; ai < arr.length; ai++) orderPos[arr[ai]] = ai;
        }
      }

      var horiz = layout === "LR" || layout === "RL";
      var reverse = layout === "RL" || layout === "BT";
      var gapMain = 88;
      var gapCross = 46;
      var cursorMain = 80;

      var layerIndices = [];
      for (var li = 0; li <= maxLayer; li++) layerIndices.push(li);
      if (reverse) layerIndices.reverse();

      for (var step = 0; step < layerIndices.length; step++) {
        var layerNodes = layers[layerIndices[step]] || [];
        if (layerNodes.length === 0) continue;
        var layerThick = 0;
        var totalCross = 0;
        for (var ln = 0; ln < layerNodes.length; ln++) {
          var s = sizes[layerNodes[ln]];
          layerThick = Math.max(layerThick, horiz ? s.w : s.h);
          totalCross += (horiz ? s.h : s.w) + (ln > 0 ? gapCross : 0);
        }
        var cursorCross = Math.round(-totalCross / 2);
        for (var ln2 = 0; ln2 < layerNodes.length; ln2++) {
          var id2 = layerNodes[ln2];
          var s2 = sizes[id2];
          var x = horiz ? cursorMain + Math.round((layerThick - s2.w) / 2) : cursorCross;
          var y = horiz ? cursorCross : cursorMain + Math.round((layerThick - s2.h) / 2);
          positions[id2] = { x: x, y: y, w: s2.w, h: s2.h };
          cursorCross += (horiz ? s2.h : s2.w) + gapCross;
        }
        cursorMain += layerThick + gapMain;
      }
    }

    // Respect explicit user or model pin coordinates
    for (var pi = 0; pi < nodes.length; pi++) {
      var pn = nodes[pi];
      if (pn.pin && typeof pn.pin.x === "number" && typeof pn.pin.y === "number") {
        positions[pn.id] = {
          x: Math.round(pn.pin.x),
          y: Math.round(pn.pin.y),
          w: sizes[pn.id].w,
          h: sizes[pn.id].h
        };
      }
    }

    // Compute compound group bounding boxes from member nodes
    var groupBoxes = {};
    for (var gi = 0; gi < groups.length; gi++) {
      var gDef = groups[gi];
      var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
      var count = 0;
      for (var nIdx = 0; nIdx < nodes.length; nIdx++) {
        if (nodes[nIdx].group === gDef.id && positions[nodes[nIdx].id]) {
          var p = positions[nodes[nIdx].id];
          minX = Math.min(minX, p.x);
          minY = Math.min(minY, p.y);
          maxX = Math.max(maxX, p.x + p.w);
          maxY = Math.max(maxY, p.y + p.h);
          count++;
        }
      }
      if (count > 0) {
        groupBoxes[gDef.id] = {
          x: minX - 24,
          y: minY - 46,
          w: (maxX - minX) + 48,
          h: (maxY - minY) + 70
        };
      } else {
        groupBoxes[gDef.id] = { x: 80 + gi * 260, y: 80, w: 220, h: 140 };
      }
    }

    // Overall content bounding box
    var bMinX = Infinity, bMinY = Infinity, bMaxX = -Infinity, bMaxY = -Infinity;
    var allBoxes = Object.values(positions).concat(Object.values(groupBoxes));
    for (var bi = 0; bi < allBoxes.length; bi++) {
      var bx = allBoxes[bi];
      bMinX = Math.min(bMinX, bx.x);
      bMinY = Math.min(bMinY, bx.y);
      bMaxX = Math.max(bMaxX, bx.x + bx.w);
      bMaxY = Math.max(bMaxY, bx.y + bx.h);
    }
    if (!isFinite(bMinX)) {
      bMinX = 0; bMinY = 0; bMaxX = 800; bMaxY = 500;
    }

    return {
      nodes: positions,
      groups: groupBoxes,
      bounds: { x: bMinX - 48, y: bMinY - 48, w: (bMaxX - bMinX) + 96, h: (bMaxY - bMinY) + 96 }
    };
  }

  function barycenter(neighbors, orderPos, fallback) {
    if (!neighbors || neighbors.length === 0) return fallback;
    var sum = 0;
    var cnt = 0;
    for (var i = 0; i < neighbors.length; i++) {
      if (orderPos[neighbors[i]] !== undefined) {
        sum += orderPos[neighbors[i]];
        cnt++;
      }
    }
    return cnt > 0 ? sum / cnt : fallback;
  }

  /** Compute smooth orthogonal or curved SVG edge path between two node boxes. */
  function routeEdge(src, dst, layout) {
    var horiz = layout === "LR" || layout === "RL";
    var sx, sy, tx, ty;
    if (horiz) {
      var goRight = (dst.x + dst.w / 2) >= (src.x + src.w / 2);
      sx = goRight ? src.x + src.w : src.x;
      sy = src.y + src.h / 2;
      tx = goRight ? dst.x : dst.x + dst.w;
      ty = dst.y + dst.h / 2;
      var dx = Math.max(36, Math.abs(tx - sx) * 0.48);
      var c1x = goRight ? sx + dx : sx - dx;
      var c2x = goRight ? tx - dx : tx + dx;
      return {
        d: "M " + sx + " " + sy + " C " + c1x + " " + sy + ", " + c2x + " " + ty + ", " + tx + " " + ty,
        mx: Math.round((sx + tx) / 2),
        my: Math.round((sy + ty) / 2) - 8
      };
    }
    var goDown = (dst.y + dst.h / 2) >= (src.y + src.h / 2);
    sx = src.x + src.w / 2;
    sy = goDown ? src.y + src.h : src.y;
    tx = dst.x + dst.w / 2;
    ty = goDown ? dst.y : dst.y + dst.h;
    var dy = Math.max(32, Math.abs(ty - sy) * 0.48);
    var c1y = goDown ? sy + dy : sy - dy;
    var c2y = goDown ? ty - dy : ty + dy;
    return {
      d: "M " + sx + " " + sy + " C " + sx + " " + c1y + ", " + tx + " " + c2y + ", " + tx + " " + ty,
      mx: Math.round((sx + tx) / 2),
      my: Math.round((sy + ty) / 2) - 6
    };
  }

  function renderShapeSvg(shape, x, y, w, h, fill, stroke, strokeWidth, dash, opacity, sketch) {
    var sw = clamp(Number(strokeWidth) || 1.6, 0.5, 8);
    var op = clamp(opacity == null ? 1 : Number(opacity), 0.1, 1);
    var dashAttr = dash ? ' stroke-dasharray="' + esc(dash) + '"' : "";
    var rx = sketch ? 14 : 10;
    if (shape === "pill") {
      return '<rect x="' + x + '" y="' + y + '" width="' + w + '" height="' + h + '" rx="' + Math.round(h / 2) +
        '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw + '"' + dashAttr + ' opacity="' + op + '"/>';
    }
    if (shape === "diamond") {
      var cx = x + w / 2, cy = y + h / 2;
      var pts = cx + "," + y + " " + (x + w) + "," + cy + " " + cx + "," + (y + h) + " " + x + "," + cy;
      return '<polygon points="' + pts + '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw +
        '"' + dashAttr + ' stroke-linejoin="round" opacity="' + op + '"/>';
    }
    if (shape === "hexagon") {
      var inset = 18;
      var hpts = (x + inset) + "," + y + " " + (x + w - inset) + "," + y + " " + (x + w) + "," + (y + h / 2) +
        " " + (x + w - inset) + "," + (y + h) + " " + (x + inset) + "," + (y + h) + " " + x + "," + (y + h / 2);
      return '<polygon points="' + hpts + '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw +
        '"' + dashAttr + ' stroke-linejoin="round" opacity="' + op + '"/>';
    }
    if (shape === "cylinder") {
      var ry = 10;
      var d = "M " + x + " " + (y + ry) + " A " + (w / 2) + " " + ry + " 0 0 1 " + (x + w) + " " + (y + ry) +
        " L " + (x + w) + " " + (y + h - ry) + " A " + (w / 2) + " " + ry + " 0 0 1 " + x + " " + (y + h - ry) + " Z";
      var top = '<ellipse cx="' + (x + w / 2) + '" cy="' + (y + ry) + '" rx="' + (w / 2) + '" ry="' + ry +
        '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw + '" opacity="' + op + '"/>';
      return '<path d="' + d + '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw + '"' +
        dashAttr + ' opacity="' + op + '"/>' + top;
    }
    if (shape === "cloud") {
      return '<rect x="' + x + '" y="' + y + '" width="' + w + '" height="' + h + '" rx="26" ry="26" fill="' +
        fill + '" stroke="' + stroke + '" stroke-width="' + sw + '" stroke-dasharray="6 3" opacity="' + op + '"/>';
    }
    if (shape === "note") {
      var fold = 14;
      var nd = "M " + x + " " + y + " L " + (x + w - fold) + " " + y + " L " + (x + w) + " " + (y + fold) +
        " L " + (x + w) + " " + (y + h) + " L " + x + " " + (y + h) + " Z";
      return '<path d="' + nd + '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw +
        '"' + dashAttr + ' opacity="' + op + '"/>' +
        '<path d="M ' + (x + w - fold) + " " + y + " L " + (x + w - fold) + " " + (y + fold) + " L " + (x + w) + " " + (y + fold) +
        '" fill="none" stroke="' + stroke + '" stroke-width="1.2" opacity="' + op + '"/>';
    }
    return '<rect x="' + x + '" y="' + y + '" width="' + w + '" height="' + h + '" rx="' + rx + '" fill="' +
      fill + '" stroke="' + stroke + '" stroke-width="' + sw + '"' + dashAttr + ' opacity="' + op + '"/>';
  }

  /**
   * Render a Conduit Canvas document to a complete standalone SVG string.
   * Works identically in Node.js (headless export/tests) and in browsers.
   */
  function renderSvg(doc, options) {
    var opts = options || {};
    var light = !!opts.light;
    var sketch = (doc && doc.theme) === "sketch";
    var laid = opts.layoutResult || computeLayout(doc);
    var bounds = laid.bounds;
    var width = opts.width || Math.max(640, Math.round(bounds.w));
    var height = opts.height || Math.max(400, Math.round(bounds.h));
    var bg = light ? "#F8FAFC" : "#0B0F17";
    var gridDot = light ? "#CBD5E1" : "#1E293B";
    var font = sketch
      ? "'Comic Sans MS', 'Bradley Hand', ui-rounded, system-ui, sans-serif"
      : "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Inter', system-ui, sans-serif";

    var parts = [];
    parts.push('<svg xmlns="http://www.w3.org/2000/svg" viewBox="' + bounds.x + " " + bounds.y + " " +
      bounds.w + " " + bounds.h + '" width="' + width + '" height="' + height + '" data-canvas-id="' +
      esc(doc.id || "") + '" data-rev="' + esc(doc.rev || 0) + '">');
    parts.push("<defs>" +
      '<pattern id="cc-grid" width="24" height="24" patternUnits="userSpaceOnUse">' +
      '<circle cx="1.5" cy="1.5" r="1" fill="' + gridDot + '"/>' +
      "</pattern>" +
      '<marker id="cc-arrow" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">' +
      '<path d="M 1 1.5 L 8.5 5 L 1 8.5 z" fill="context-stroke"/>' +
      "</marker>" +
      '<style>' +
      "@keyframes cc-flow { from { stroke-dashoffset: 24; } to { stroke-dashoffset: 0; } }" +
      ".cc-anim { stroke-dasharray: 8 4; animation: cc-flow 1.1s linear infinite; }" +
      ".cc-node { cursor: grab; }" +
      ".cc-node:active { cursor: grabbing; }" +
      "text { font-family: " + font + "; user-select: none; }" +
      "</style></defs>");

    parts.push('<rect x="' + bounds.x + '" y="' + bounds.y + '" width="' + bounds.w + '" height="' + bounds.h + '" fill="' + bg + '"/>');
    parts.push('<rect x="' + bounds.x + '" y="' + bounds.y + '" width="' + bounds.w + '" height="' + bounds.h + '" fill="url(#cc-grid)"/>');

    // Groups
    var groups = Array.isArray(doc.groups) ? doc.groups : [];
    for (var gi = 0; gi < groups.length; gi++) {
      var g = groups[gi];
      var gb = laid.groups[g.id];
      if (!gb) continue;
      var gp = paletteFor(g.tone || (g.style && g.style.tone) || "neutral", light);
      var gStroke = safeColor(g.style && g.style.stroke, gp.stroke);
      var gFill = safeColor(g.style && g.style.fill, gp.fill);
      var gOp = clamp(g.style && g.style.opacity != null ? Number(g.style.opacity) : 0.45, 0.06, 0.95);
      parts.push('<g class="cc-group" data-group-id="' + esc(g.id) + '">');
      parts.push('<rect x="' + gb.x + '" y="' + gb.y + '" width="' + gb.w + '" height="' + gb.h +
        '" rx="14" fill="' + gFill + '" fill-opacity="' + gOp + '" stroke="' + gStroke +
        '" stroke-width="1.4" stroke-dasharray="6 4"/>');
      parts.push('<text x="' + (gb.x + 14) + '" y="' + (gb.y + 24) + '" fill="' + gp.muted +
        '" font-size="12" font-weight="600" letter-spacing="0.04em">' + esc(g.label || g.id) + "</text>");
      parts.push("</g>");
    }

    // Edges
    var edges = Array.isArray(doc.edges) ? doc.edges : [];
    for (var ei = 0; ei < edges.length; ei++) {
      var ed = edges[ei];
      var sBox = laid.nodes[ed.from];
      var tBox = laid.nodes[ed.to];
      if (!sBox || !tBox) continue;
      var ep = paletteFor(ed.tone || (ed.style && ed.style.tone) || "neutral", light);
      var eStroke = safeColor(ed.style && ed.style.stroke, ep.stroke);
      var eWidth = clamp(Number(ed.style && ed.style.strokeWidth) || 1.8, 0.8, 6);
      var eOp = clamp(ed.style && ed.style.opacity != null ? Number(ed.style.opacity) : 0.92, 0.1, 1);
      var eStyleName = ed.edgeStyle || (ed.style && ed.style.edgeStyle) || "solid";
      var cls = eStyleName === "animated" ? ' class="cc-anim"' : "";
      var dash = eStyleName === "dashed" ? ' stroke-dasharray="7 5"' : eStyleName === "dotted" ? ' stroke-dasharray="2 4"' : "";
      var route = routeEdge(sBox, tBox, doc.layout || "LR");
      parts.push('<g class="cc-edge" data-edge-id="' + esc(ed.id || ("e_" + ei)) + '">');
      parts.push('<path d="' + route.d + '" fill="none" stroke="' + eStroke + '" stroke-width="' + eWidth +
        '" opacity="' + eOp + '"' + cls + dash + ' marker-end="url(#cc-arrow)"/>');
      if (ed.label) {
        var lw = Math.round(String(ed.label).length * 6.4 + 14);
        parts.push('<rect x="' + (route.mx - lw / 2) + '" y="' + (route.my - 12) + '" width="' + lw +
          '" height="18" rx="6" fill="' + bg + '" stroke="' + eStroke + '" stroke-width="0.9" opacity="0.94"/>');
        parts.push('<text x="' + route.mx + '" y="' + (route.my + 1) + '" text-anchor="middle" fill="' +
          ep.text + '" font-size="10.5" font-weight="500">' + esc(ed.label) + "</text>");
      }
      parts.push("</g>");
    }

    // Nodes
    var nodes = Array.isArray(doc.nodes) ? doc.nodes : [];
    var recentActors = (doc && doc.recent_actors) || {};
    for (var ni = 0; ni < nodes.length; ni++) {
      var n = nodes[ni];
      var box = laid.nodes[n.id];
      if (!box) continue;
      var np = paletteFor(n.tone || (n.style && n.style.tone) || "neutral", light);
      var fill = safeColor(n.style && n.style.fill, np.fill);
      var stroke = safeColor(n.style && n.style.stroke, np.stroke);
      var textColor = safeColor(n.style && n.style.color, np.text);
      var sw = (n.style && n.style.strokeWidth) || 1.7;
      var dashN = n.style && n.style.dash;
      var opN = n.style && n.style.opacity != null ? Number(n.style.opacity) : 1;
      var info = n.info && typeof n.info === "object" ? n.info : {};
      var badges = Array.isArray(info.badges) ? info.badges : [];
      var kv = Array.isArray(info.kv) ? info.kv : [];
      var note = typeof info.note === "string" ? info.note.trim() : "";
      var shape = n.shape || (kv.length > 0 || badges.length > 0 ? "card" : "rect");

      parts.push('<g class="cc-node" data-node-id="' + esc(n.id) + '">');
      var haloActor = recentActors[n.id];
      if (haloActor && ACTOR_HALO[haloActor]) {
        parts.push('<rect x="' + (box.x - 4) + '" y="' + (box.y - 4) + '" width="' + (box.w + 8) +
          '" height="' + (box.h + 8) + '" rx="14" fill="none" stroke="' + ACTOR_HALO[haloActor] +
          '" stroke-width="2.2" opacity="0.72"/>');
      }
      parts.push(renderShapeSvg(shape, box.x, box.y, box.w, box.h, fill, stroke, sw, dashN, opN, sketch));

      var ty = box.y + (shape === "diamond" ? Math.round(box.h / 2 - (n.subtitle ? 4 : -4)) : shape === "cylinder" ? 34 : 26);
      var centered = shape === "diamond" || shape === "pill" || (kv.length === 0 && badges.length === 0 && !note);
      var tx = centered ? box.x + box.w / 2 : box.x + 14;
      var anchor = centered ? "middle" : "start";
      parts.push('<text x="' + tx + '" y="' + ty + '" text-anchor="' + anchor + '" fill="' + textColor +
        '" font-size="13.5" font-weight="600" opacity="' + opN + '">' + esc(n.label || n.id) + "</text>");
      if (n.subtitle) {
        ty += 16;
        parts.push('<text x="' + tx + '" y="' + ty + '" text-anchor="' + anchor + '" fill="' + np.muted +
          '" font-size="11" opacity="' + opN + '">' + esc(n.subtitle) + "</text>");
      }
      if (badges.length > 0) {
        ty += 12;
        var bxCursor = box.x + 12;
        for (var bi2 = 0; bi2 < badges.length; bi2++) {
          var bItem = badges[bi2];
          var bp = paletteFor(bItem.tone || "neutral", light);
          var bText = String(bItem.text || "");
          var bw = Math.round(bText.length * 6.4 + 14);
          if (bxCursor + bw > box.x + box.w - 8) break;
          parts.push('<rect x="' + bxCursor + '" y="' + ty + '" width="' + bw + '" height="18" rx="9" fill="' +
            bp.badgeBg + '" stroke="' + bp.stroke + '" stroke-width="0.9"/>');
          parts.push('<text x="' + (bxCursor + bw / 2) + '" y="' + (ty + 12.5) + '" text-anchor="middle" fill="' +
            bp.text + '" font-size="10" font-weight="600">' + esc(bText) + "</text>");
          bxCursor += bw + 6;
        }
        ty += 18;
      }
      if (kv.length > 0) {
        ty += 10;
        parts.push('<line x1="' + (box.x + 10) + '" y1="' + ty + '" x2="' + (box.x + box.w - 10) + '" y2="' + ty +
          '" stroke="' + stroke + '" stroke-width="0.8" opacity="0.35"/>');
        for (var ki = 0; ki < kv.length; ki++) {
          ty += 18;
          var row = kv[ki];
          var kp = paletteFor(row.tone || "neutral", light);
          parts.push('<text x="' + (box.x + 12) + '" y="' + ty + '" fill="' + np.muted +
            '" font-size="11">' + esc(row.k || "") + "</text>");
          parts.push('<text x="' + (box.x + box.w - 12) + '" y="' + ty + '" text-anchor="end" fill="' + kp.text +
            '" font-size="11" font-weight="500">' + esc(row.v || "") + "</text>");
        }
      }
      if (note) {
        ty += 16;
        parts.push('<text x="' + (box.x + 12) + '" y="' + ty + '" fill="' + np.muted +
          '" font-size="10.5">' + esc(note.slice(0, 48)) + "</text>");
      }
      parts.push("</g>");
    }

    parts.push("</svg>");
    return parts.join("");
  }

  /**
   * Mount an interactive pan/zoom/drag-pin SVG Canvas inside a DOM container.
   * Returns a controller `{ update(doc), applyCamera(cam), exportPng(), exportSvg(), destroy() }`.
   */
  function mount(container, options) {
    var opts = options || {};
    var onPin = typeof opts.onPin === "function" ? opts.onPin : null;
    var onSelect = typeof opts.onSelect === "function" ? opts.onSelect : null;
    var light = !!opts.light;
    var currentDoc = null;
    var currentLayout = null;
    var cam = { x: 0, y: 0, zoom: 1 };
    var hasFitted = false;
    var lastCameraKey = null;
    var drag = null;
    var activePointers = {};
    var pinchStart = null;

    container.style.position = "relative";
    container.style.overflow = "hidden";
    container.style.touchAction = "none";
    container.style.background = light ? "#F8FAFC" : "#0B0F17";
    if (!container.hasAttribute("tabindex")) container.setAttribute("tabindex", "0");
    container.setAttribute("role", "application");
    container.setAttribute("aria-label", opts.label || "Conduit Canvas");

    var stage = document.createElement("div");
    stage.style.width = "100%";
    stage.style.height = "100%";
    stage.style.transformOrigin = "0 0";
    stage.style.transition = "transform 280ms cubic-bezier(0.22, 1, 0.36, 1)";
    container.innerHTML = "";
    container.appendChild(stage);

    function applyTransform(instant) {
      stage.style.transition = instant ? "none" : "transform 280ms cubic-bezier(0.22, 1, 0.36, 1)";
      stage.style.transform = "translate(" + cam.x + "px, " + cam.y + "px) scale(" + cam.zoom + ")";
    }

    function fitBounds(box) {
      if (!box) return;
      var cw = container.clientWidth || 800;
      var ch = container.clientHeight || 500;
      var scale = clamp(Math.min((cw - 32) / Math.max(1, box.w), (ch - 32) / Math.max(1, box.h)), 0.2, 2.2);
      cam.zoom = scale;
      cam.x = Math.round((cw - box.w * scale) / 2);
      cam.y = Math.round((ch - box.h * scale) / 2);
      applyTransform(false);
    }

    function applyCamera(camera) {
      if (!camera || !currentLayout) return;
      var mode = camera.mode || "fit";
      if (mode === "fit") {
        fitBounds({ x: 0, y: 0, w: currentLayout.bounds.w, h: currentLayout.bounds.h });
      } else if (mode === "focus" && Array.isArray(camera.targets) && camera.targets.length > 0) {
        var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
        for (var i = 0; i < camera.targets.length; i++) {
          var t = currentLayout.nodes[camera.targets[i]] || currentLayout.groups[camera.targets[i]];
          if (!t) continue;
          minX = Math.min(minX, t.x - currentLayout.bounds.x);
          minY = Math.min(minY, t.y - currentLayout.bounds.y);
          maxX = Math.max(maxX, t.x + t.w - currentLayout.bounds.x);
          maxY = Math.max(maxY, t.y + t.h - currentLayout.bounds.y);
        }
        if (isFinite(minX)) {
          var cw = container.clientWidth || 800;
          var ch = container.clientHeight || 500;
          var bw = Math.max(120, maxX - minX + 80);
          var bh = Math.max(90, maxY - minY + 80);
          cam.zoom = clamp(Math.min(cw / bw, ch / bh), 0.3, 2.0);
          cam.x = Math.round(cw / 2 - ((minX + maxX) / 2) * cam.zoom);
          cam.y = Math.round(ch / 2 - ((minY + maxY) / 2) * cam.zoom);
          applyTransform(false);
        }
      } else if (mode === "pan") {
        cam.x -= Number(camera.dx) || 0;
        cam.y -= Number(camera.dy) || 0;
        applyTransform(false);
      } else if (mode === "zoom" && typeof camera.zoom === "number") {
        cam.zoom = clamp(camera.zoom, 0.2, 3.0);
        applyTransform(false);
      }
    }

    function update(doc) {
      var prevId = currentDoc ? currentDoc.id : null;
      var prevBounds = currentLayout ? currentLayout.bounds : null;
      currentDoc = doc;
      currentLayout = computeLayout(doc);
      if (doc && doc.title) container.setAttribute("aria-label", "Conduit Canvas: " + doc.title);
      var svgStr = renderSvg(doc, { light: light, layoutResult: currentLayout, width: Math.round(currentLayout.bounds.w), height: Math.round(currentLayout.bounds.h) });
      stage.innerHTML = svgStr;
      var camKey = doc && doc.camera ? JSON.stringify(doc.camera) : null;
      if (!hasFitted || (doc && doc.id !== prevId)) {
        hasFitted = true;
        lastCameraKey = camKey;
        if (doc && doc.camera) applyCamera(doc.camera);
        else fitBounds({ x: 0, y: 0, w: currentLayout.bounds.w, h: currentLayout.bounds.h });
      } else if (camKey && camKey !== lastCameraKey) {
        lastCameraKey = camKey;
        applyCamera(doc.camera);
      } else {
        if (prevBounds) {
          cam.x += Math.round((currentLayout.bounds.x - prevBounds.x) * cam.zoom);
          cam.y += Math.round((currentLayout.bounds.y - prevBounds.y) * cam.zoom);
        }
        applyTransform(true);
      }
    }

    function pinchMetrics() {
      var ids = Object.keys(activePointers);
      if (ids.length < 2) return null;
      var a = activePointers[ids[0]], b = activePointers[ids[1]];
      var dx = b.x - a.x, dy = b.y - a.y;
      return { dist: Math.max(1, Math.hypot(dx, dy)), cx: (a.x + b.x) / 2, cy: (a.y + b.y) / 2 };
    }

    function onPointerDown(ev) {
      activePointers[ev.pointerId] = { x: ev.clientX, y: ev.clientY };
      var count = Object.keys(activePointers).length;
      if (count === 2) {
        drag = null;
        var m = pinchMetrics();
        if (m) pinchStart = { dist: m.dist, cx: m.cx, cy: m.cy, zoom: cam.zoom, x: cam.x, y: cam.y };
        return;
      }
      if (count > 2 || drag) return;
      var nodeEl = ev.target && ev.target.closest ? ev.target.closest(".cc-node") : null;
      if (nodeEl && currentLayout) {
        var nid = nodeEl.getAttribute("data-node-id");
        if (onSelect) onSelect(nid);
        var box = currentLayout.nodes[nid];
        if (box) {
          drag = { kind: "node", pointerId: ev.pointerId, id: nid, startX: ev.clientX, startY: ev.clientY, origX: box.x, origY: box.y, moved: false };
          return;
        }
      }
      drag = { kind: "pan", pointerId: ev.pointerId, startX: ev.clientX, startY: ev.clientY, origX: cam.x, origY: cam.y, moved: false };
    }

    function onPointerMove(ev) {
      if (activePointers[ev.pointerId]) {
        activePointers[ev.pointerId] = { x: ev.clientX, y: ev.clientY };
      }
      if (pinchStart && Object.keys(activePointers).length >= 2) {
        var m = pinchMetrics();
        if (m) {
          var rect = container.getBoundingClientRect();
          var nextZoom = clamp(pinchStart.zoom * (m.dist / pinchStart.dist), 0.2, 3.0);
          var ratio = nextZoom / pinchStart.zoom;
          var px = pinchStart.cx - rect.left;
          var py = pinchStart.cy - rect.top;
          cam.zoom = nextZoom;
          cam.x = Math.round(px - (px - pinchStart.x) * ratio + (m.cx - pinchStart.cx));
          cam.y = Math.round(py - (py - pinchStart.y) * ratio + (m.cy - pinchStart.cy));
          applyTransform(true);
        }
        return;
      }
      if (!drag || drag.pointerId !== ev.pointerId) return;
      var dx = ev.clientX - drag.startX;
      var dy = ev.clientY - drag.startY;
      if (Math.abs(dx) > 3 || Math.abs(dy) > 3) drag.moved = true;
      if (drag.kind === "pan") {
        cam.x = drag.origX + dx;
        cam.y = drag.origY + dy;
        applyTransform(true);
      }
    }

    function onPointerUp(ev) {
      delete activePointers[ev.pointerId];
      if (Object.keys(activePointers).length < 2) pinchStart = null;
      if (!drag || drag.pointerId !== ev.pointerId) return;
      if (drag.kind === "node" && drag.moved && onPin) {
        var nx = Math.round(drag.origX + (ev.clientX - drag.startX) / cam.zoom);
        var ny = Math.round(drag.origY + (ev.clientY - drag.startY) / cam.zoom);
        onPin(drag.id, nx, ny);
      }
      drag = null;
    }

    function onWheel(ev) {
      ev.preventDefault();
      var factor = ev.deltaY < 0 ? 1.09 : 0.92;
      var nextZoom = clamp(cam.zoom * factor, 0.2, 3.0);
      var ratio = nextZoom / cam.zoom;
      var rect = container.getBoundingClientRect();
      var px = ev.clientX - rect.left;
      var py = ev.clientY - rect.top;
      cam.x = Math.round(px - (px - cam.x) * ratio);
      cam.y = Math.round(py - (py - cam.y) * ratio);
      cam.zoom = nextZoom;
      applyTransform(true);
    }

    function onKeyDown(ev) {
      if (ev.metaKey || ev.ctrlKey || ev.altKey) return;
      var step = ev.shiftKey ? 90 : 40;
      if (ev.key === "ArrowLeft") { cam.x += step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowRight") { cam.x -= step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowUp") { cam.y += step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowDown") { cam.y -= step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "+" || ev.key === "=") { cam.zoom = clamp(cam.zoom * 1.15, 0.2, 3.0); applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "-") { cam.zoom = clamp(cam.zoom / 1.15, 0.2, 3.0); applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "0" || ev.key === "Enter") { applyCamera({ mode: "fit" }); ev.preventDefault(); }
    }

    container.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("pointermove", onPointerMove);
    window.addEventListener("pointerup", onPointerUp);
    window.addEventListener("pointercancel", onPointerUp);
    container.addEventListener("wheel", onWheel, { passive: false });
    container.addEventListener("keydown", onKeyDown);

    function exportSvg() {
      return currentDoc ? renderSvg(currentDoc, { light: light, layoutResult: currentLayout }) : "";
    }

    function exportPng(scale) {
      var baseW = Math.max(640, Math.round(currentLayout ? currentLayout.bounds.w : 800));
      var baseH = Math.max(400, Math.round(currentLayout ? currentLayout.bounds.h : 500));
      var dpr = scale || 2;
      var maxArea = 16000000;
      if (baseW * dpr * baseH * dpr > maxArea) {
        dpr = Math.sqrt(maxArea / (baseW * baseH));
      }
      var targetW = Math.max(1, Math.round(baseW * dpr));
      var targetH = Math.max(1, Math.round(baseH * dpr));
      var svg = currentDoc ? renderSvg(currentDoc, { light: light, layoutResult: currentLayout, width: baseW, height: baseH }) : "";
      if (!svg) return Promise.reject(new Error("empty_canvas"));
      return new Promise(function (resolve, reject) {
        var blob = new Blob([svg], { type: "image/svg+xml;charset=utf-8" });
        var url = URL.createObjectURL(blob);
        var img = new Image();
        img.onload = function () {
          try {
            var c = document.createElement("canvas");
            c.width = targetW;
            c.height = targetH;
            var ctx = c.getContext("2d");
            if (!ctx) {
              URL.revokeObjectURL(url);
              reject(new Error("canvas_context_unavailable"));
              return;
            }
            ctx.drawImage(img, 0, 0, targetW, targetH);
            URL.revokeObjectURL(url);
            var out = c.toDataURL("image/png");
            if (!out || out.indexOf("data:image/png") !== 0) {
              reject(new Error("raster_empty"));
              return;
            }
            resolve(out);
          } catch (err) {
            URL.revokeObjectURL(url);
            reject(err);
          }
        };
        img.onerror = function () {
          URL.revokeObjectURL(url);
          reject(new Error("raster_failed"));
        };
        img.src = url;
      });
    }

    function destroy() {
      container.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("pointermove", onPointerMove);
      window.removeEventListener("pointerup", onPointerUp);
      window.removeEventListener("pointercancel", onPointerUp);
      container.removeEventListener("wheel", onWheel);
      container.removeEventListener("keydown", onKeyDown);
    }

    return { update: update, applyCamera: applyCamera, exportSvg: exportSvg, exportPng: exportPng, destroy: destroy };
  }

  return {
    measureNode: measureNode,
    toElkGraph: toElkGraph,
    computeLayout: computeLayout,
    renderSvg: renderSvg,
    mount: mount
  };
});
