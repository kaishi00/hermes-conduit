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

  var MIN_ZOOM = 0.01;
  var ICONS = {
    "user": "M16 7a4 4 0 1 1-8 0 4 4 0 1 1 8 0ZM4 21v-1a7 6 0 0 1 7-6h2a7 6 0 0 1 7 6v1Z",
    "users": "M13 7a3.5 3.5 0 1 1-7 0 3.5 3.5 0 1 1 7 0ZM2 20q0-7 7.5-7T17 20ZM16 4q6 3 0 6m2 4q4 1 4 6",
    "computer": "M2 4h20v13H2ZM12 17v4m-5 0h10",
    "phone": "M6 2h12v20H6ZM10 19h4",
    "server": "M3 3h18v7H3ZM3 14h18v7H3ZM6 6.5h1M6 17.5h1",
    "database": "M3 6a9 3.5 0 1 0 18 0 9 3.5 0 1 0-18 0v12a9 3.5 0 0 0 18 0V6M3 12a9 3.5 0 0 0 18 0",
    "router": "M2 13h20v7H2ZM5 13V4m14 9V4M6 16.5h1m3 0h1M9 8q3-3 6 0M11 10h2",
    "firewall": "M2 4h20v16H2ZM2 9h20M2 15h20M8 4v5m8-5v5m-4 0v6m-4 0v5m8-5v5",
    "browser": "M2 4h20v16H2ZM2 9h20M5 6.5h.5m2.5 0h.5",
    "cloud": "M7 19a5 5 0 0 1-1-10 7 7 0 0 1 13 2 4 4 0 0 1-1 8Z",
    "lock": "M5 10h14v11H5ZM8 10V7a4 4 0 0 1 8 0v3m-4 4v3",
    "agent": "M3 7h18v13H3ZM12 7V3m-2 0h4M8 12v2m8-2v2m-6 3h4"
  };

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
    if (/^#(?:[0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(s)) return s;
    if (/^rgba?\(\s*\d+\s*,\s*\d+\s*,\s*\d+(?:\s*,\s*(?:\d*\.)?\d+)?\s*\)$/.test(s)) return s;
    return fallback;
  }

  // Match the palette shown in the editor. For explicit fills, choose the more
  // legible foreground by relative luminance unless the author chose their own.
  function nodeColors(node, light) {
    var st = node.style || {};
    var palette = paletteFor(node.tone || st.tone || "neutral", light);
    var fill = safeColor(st.fill, palette.fill);
    var stroke = safeColor(st.stroke, palette.stroke);
    var fg = palette.text, muted = palette.muted;
    if (st.fill && node.shape !== "text" && node.shape !== "line" && node.shape !== "path") {
      var rgb = fill[0] === "#" ? fill.slice(1) : "";
      if (rgb.length === 3 || rgb.length === 4) rgb = rgb.replace(/./g, "$&$&");
      var channels = rgb ? rgb.match(/../g).map(function (c) { return parseInt(c, 16); })
        : (fill.match(/(?:\d*\.)?\d+/g) || []).map(Number);
      if (channels.length >= 3) {
        // The contrast target is the fill as composited on the grid background.
        var alpha = channels.length === 4 ? clamp(channels[3] / (rgb ? 255 : 1), 0, 1) : 1;
        var background = light ? [248, 250, 252] : [11, 15, 23];
        var v = channels.slice(0, 3).map(function (c, i) {
          var s = (clamp(c, 0, 255) * alpha + background[i] * (1 - alpha)) / 255;
          return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
        });
        fg = 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2] > 0.179 ? "#000000" : "#FFFFFF";
        muted = fg;
      }
    }
    return { fill: fill, stroke: stroke, text: safeColor(st.color, fg), muted: muted };
  }

  function clamp(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v));
  }

  function paletteFor(tone, light) {
    var map = light ? LIGHT_PALETTE : TONE_PALETTE;
    return map[tone] || map.neutral;
  }

  // Use the same measurements for placement and drawing. A fixed 88px
  // channel used to put protocol and port labels underneath the nodes.
  function edgeCaption(label) {
    var words = String(label).trim().split(/\s+/);
    var lines = [];
    var current = "";
    var longest = 0;
    function flush() {
      if (!current) return;
      lines.push(current);
      longest = Math.max(longest, current.length);
      current = "";
    }
    for (var i = 0; i < words.length; i++) {
      var word = words[i];
      if (current && (current.length + word.length >= 20 || word === "·")) flush();
      if (word === "·" && !current && i < words.length - 1) continue;
      if (current) current += " ";
      for (var ch of word) {
        if (current.length >= 20) flush();
        current += ch;
      }
    }
    flush();
    return { lines: lines, w: Math.ceil(longest * 6.5 + 18), h: lines.length * 14 + 8 };
  }

  // Share line breaking between SVG export and layout, including long tokens.
  function noteLines(note, width, limit) {
    var text = Array.from(note.replace(/\s+/g, " ").trim());
    var rows = [];
    while (text.length && rows.length < limit) {
      var used = 0, end = 0, space = -1;
      while (end < text.length) {
        var ch = text[end];
        used += /[^\x00-\xff]/.test(ch) ? 11 : /[MW@%]/.test(ch) ? 10 :
          /[il.,;:!| ']/.test(ch) ? 3.6 : /[A-Z]/.test(ch) ? 7.8 : 6.4;
        if (used > width - 26) break;
        if (ch === " ") space = end;
        end++;
      }
      if (end < text.length && space > 0) end = space + 1;
      var row = text.splice(0, Math.max(1, end)).join("").trim();
      if (rows.length + 1 === limit && text.length) row = row.slice(0, -2) + "…";
      rows.push(row);
    }
    return rows;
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
    // A compact box can acquire details after it was sized by a caller.
    // Treat its dimensions as a minimum while a note needs more space.
    var fitNote = note && (shape === "rect" || shape === "card" || shape === "annotation" || shape === "note");
    if (note) {
      w = Math.max(w, Math.min(248, 32 + note.length * 6));
      h += noteLines(note, fitNote ? Math.max(Number(node.width) || 0, w) : Number(node.width) || w, 5).length * 15;
    }
    if (shape === "diamond") {
      w = Math.max(w, 170);
      h = Math.max(h + 24, 108);
    } else if (shape === "cylinder") {
      h += 18;
    }
    if (shape === "icon") { w = Math.max(88, 20 + label.length * 8); h = 84; }
    if (shape === "image") { w = 180; h = 130; }
    if (shape === "text") { w = 16 + label.length * 8; h = 28; }
    if (shape === "circle") { w = h = Math.max(88, 24 + label.length * 8); }
    w = clamp(Number(node.width) || w, fitNote ? w : 1, 2048);
    h = clamp(Number(node.height) || h, fitNote ? h : 1, 2048);
    if (shape === "circle") w = h = Number(node.width) || Number(node.height) || w;
    if (Array.isArray(node.points) && node.points.length) {
      w = h = 1;
      node.points.forEach(function (p) { w = Math.max(w, +p[0]); h = Math.max(h, +p[1]); });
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
  // Kinship diagrams use generation rows. Partnership is symmetric and
  // contributes no generation. Non-family and inconsistent graphs keep
  // their normal layout. There are no person-specific coordinates.
  function familyRows(nodes, edges, sizes) {
    if (!nodes.length || !nodes.every(n => n.id.startsWith("p-") && ["card","image"].includes(n.shape)) ||
        !edges.every(e => ["parent", "co-parent", "partner", "sibling"].includes(e.label))) return null;
    var levels = new Map(), order = new Map(), placed = Object.create(null);
    nodes.forEach(function (n, index) {
      order.set(n.id, index);
      if (levels.has(n.id)) return;
      levels.set(n.id, 0);
      var queue = [n.id];
      while (queue.length) {
        var cur = queue.shift();
        edges.forEach(function (e) {
          if (e.from !== cur && e.to !== cur) return;
          var other = e.from === cur ? e.to : e.from;
          var depth = levels.get(cur) + (e.label !== "parent" ? 0 : e.from === cur ? 1 : -1);
          if (!levels.has(other)) { levels.set(other, depth); queue.push(other); }
        });
      }
    });
    if (edges.some(e => levels.get(e.to) - levels.get(e.from) !== (e.label === "parent" ? 1 : 0))) return null;
    edges.forEach(function (e) {
      if (e.label !== "parent") order.set(e.to, order.get(e.from) + (e.label === "partner" ? 0.5 : -0.5));
    });
    var rows = new Map();
    nodes.forEach(function (n) {
      var row = levels.get(n.id);
      if (!rows.has(row)) rows.set(row, []);
      rows.get(row).push(n);
    });
    // Keep parents together above their own children, even when a second
    // branch is added later. Only change order above a row of children.
    Array.from(rows.keys()).sort((a,b) => b-a).forEach(function (level) {
      var row = rows.get(level);
      var children = row.map(n => edges.filter(e => e.label === "parent" && e.from === n.id)
        .map(e => order.get(e.to)));
      if (children.every(group => group.length)) {
        row.forEach((n,i) => order.set(n.id, Math.min(...children[i]) + i / (row.length + 1) * 0.01));
        row.slice().sort((a,b) => order.get(a.id) - order.get(b.id)).forEach((n,i) => order.set(n.id,i));
      }
      row.forEach(n => { sizes[n.id] = measureNode(Object.assign({},n,{shape:"card"})); });
    });
    var y = 0;
    Array.from(rows.keys()).sort((a,b) => a-b).forEach(function (depth) {
      var row = rows.get(depth).sort((a,b) => order.get(a.id) - order.get(b.id));
      var h = Math.max(68, ...row.map(n => sizes[n.id].h));
      var widths = row.map(n => Math.max(198, sizes[n.id].w + 24));
      var gaps = row.map((n,i) => i === 0 ? 0 : edges.some(e => e.label !== "parent" &&
        [e.from,e.to].includes(n.id) && [e.from,e.to].includes(row[i-1].id)) ? 104 : 32);
      var x = -widths.concat(gaps).reduce((a,b) => a+b,0) / 2;
      row.forEach(function (n,i) {
        x += gaps[i];
        placed[n.id] = { x:x, y:y, w:widths[i], h:h };
        x += widths[i];
      });
      y += h + 58;
    });
    return placed;
  }

  function computeLayout(doc) {
    var nodes = Array.isArray(doc && doc.nodes) ? doc.nodes : [];
    var edges = Array.isArray(doc && doc.edges) ? doc.edges : [];
    var groups = Array.isArray(doc && doc.groups) ? doc.groups : [];
    var layout = (doc && doc.layout) || "LR";

    // Pinned overlays must not move the graph under the user's pen.
    var allNodes = nodes;
    nodes = nodes.filter(function (node) {
      // A lone pinned family member still needs the same card measurements.
      if (layout === "TB" && node.id.startsWith("p-") && ["card", "image"].includes(node.shape)) return true;
      return !node.pin || node.group || edges.some(function (e) { return e.from === node.id || e.to === node.id; });
    });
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
          // Stable ties preserve author order. Generated element IDs are random.
          return ga < gb ? -1 : ga > gb ? 1 : 0;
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
      var channel = {};
      edges.forEach(function (edge) {
        if (!edge.label) return;
        var index = (reverse ? Math.max : Math.min)(rank[edge.from], rank[edge.to]);
        var caption = edgeCaption(edge.label);
        channel[index] = Math.max(channel[index] || 88, (horiz ? caption.w : caption.h) + 44);
      });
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
        cursorMain += layerThick + (channel[layerIndices[step]] || 88);
      }
    }

    var family = layout === "TB" && familyRows(nodes, edges, sizes);
    if (family) positions = family;
    nodes = allNodes;
    // Respect explicit user or model pin coordinates
    for (var pi = 0; pi < nodes.length; pi++) {
      var pn = nodes[pi];
      if (pn.pin && typeof pn.pin.x === "number" && typeof pn.pin.y === "number") {
        var dimensions = positions[pn.id] || sizes[pn.id] || measureNode(pn);
        positions[pn.id] = {
          x: Math.round(pn.pin.x),
          y: Math.round(pn.pin.y),
          w: dimensions.w,
          h: dimensions.h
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
      family: !!family,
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
      if (laid.family) {
        if (ed.label === "parent") {
          var sx = sBox.x + sBox.w / 2, sy = sBox.y + sBox.h;
          var fx = tBox.x + tBox.w / 2, fy = tBox.y;
          // Each set of parents has a distinct junction. A single
          // horizontal line across the generation implies false kinship.
          var sources = edges.filter(e => e.label === "parent" && e.to === ed.to && laid.nodes[e.from])
            .map(e => laid.nodes[e.from]).map(b => b.x + b.w/2);
          var join = (Math.min(...sources) + Math.max(...sources))/2;
          var top = sy + (fy-sy)*0.24, bottom = fy - (fy-sy)*0.24;
          var siblings = edges.some(e => e.label === "parent" && e.from === ed.from && e.to !== ed.to);
          route.d = "M " + sx + " " + sy + " V " + top + " H " + join +
            (siblings ? " V " + bottom + " H " + fx :
             " C " + join + " " + bottom + " " + fx + " " + top + " " + fx + " " + bottom) + " V " + fy;
        } else {
          var left = sBox.x < tBox.x ? sBox : tBox, right = left === sBox ? tBox : sBox;
          route.mx = (left.x + left.w + right.x) / 2;
          route.my = left.y + left.h / 2;
          route.d = "M " + (left.x + left.w) + " " + route.my + " L " + right.x + " " + (right.y + right.h / 2);
        }
      }
      parts.push('<g class="cc-edge" data-edge-id="' + esc(ed.id || ("e_" + ei)) + '">');
      parts.push('<path d="' + route.d + '" fill="none" stroke="' + eStroke + '" stroke-width="' + eWidth +
        '" opacity="' + eOp + '"' + cls + dash + (laid.family ? '/>' : ' marker-end="url(#cc-arrow)"/>'));
      if (ed.label && !(laid.family && ed.label === "parent")) {
        var cap = edgeCaption(ed.label);
        var cy = route.my + (doc.layout === "LR" || doc.layout === "RL" || !doc.layout ? 8 : 0);
        parts.push('<rect x="' + (route.mx - cap.w / 2) + '" y="' + (cy - cap.h / 2) + '" width="' + cap.w +
          '" height="' + cap.h + '" rx="6" fill="' + bg + '" stroke="' + eStroke + '" stroke-width="0.9"/>');
        for (var li = 0; li < cap.lines.length; li++) {
          var baseline = cy + 4 + (li - (cap.lines.length - 1) / 2) * 14;
          parts.push('<text x="' + route.mx + '" y="' + baseline + '" text-anchor="middle" fill="' +
            ep.text + '" font-size="11" font-weight="500">' + esc(cap.lines[li]) + "</text>");
        }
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
      var np = nodeColors(n, light);
      var fill = np.fill;
      var stroke = np.stroke;
      var textColor = np.text;
      var painted = n.style && (n.style.fill || n.style.stroke);
      var sw = n.style && n.style.strokeWidth;
      sw = Number.isFinite(sw) ? clamp(sw, 0.5, 8) : 1.7;
      var dashN = n.style && n.style.dash;
      var opN = n.style && n.style.opacity != null ? Number(n.style.opacity) : 1;
      var info = n.info && typeof n.info === "object" ? n.info : {};
      var badges = Array.isArray(info.badges) ? info.badges : [];
      var kv = Array.isArray(info.kv) ? info.kv : [];
      var note = typeof info.note === "string" ? info.note.trim() : "";
      var shape = laid.family ? "card" : n.shape || (kv.length > 0 || badges.length > 0 ? "card" : "rect");

      parts.push('<g class="cc-node" data-node-id="' + esc(n.id) + '">');
      var haloActor = recentActors[n.id];
      var cx = box.x + box.w / 2, mid = box.y + box.h / 2;
      if (n.created_by || n.updated_by) {
        parts.push("<title>" + esc((n.label || n.id) + " · Created by " + (n.created_by || "unknown") +
          " · Edited by " + n.updated_by + " (r" + n.updated_rev + ")") + "</title>");
      }
      if (!laid.family && !painted && haloActor && ACTOR_HALO[haloActor] && !n.points && shape !== "text" && shape !== "circle") {
        parts.push('<rect x="' + (box.x - 4) + '" y="' + (box.y - 4) + '" width="' + (box.w + 8) +
          '" height="' + (box.h + 8) + '" rx="14" fill="none" stroke="' + ACTOR_HALO[haloActor] +
          '" stroke-width="2.2" opacity="0.72"/>');
      }
      if (shape === "icon" || shape === "image" || shape === "text" || shape === "circle" || n.points) {
        var caption = n.label || "";
        var space = Math.max(1, box.h - (caption ? 24 : 0));
        var baselineY = mid + 5;
        parts.push('<g opacity="' + opN + '">');
        if (painted && (shape === "icon" || shape === "image")) {
          parts.push(renderShapeSvg("rect", box.x, box.y, box.w, box.h, fill, stroke, sw, dashN, 1, sketch));
        }
        if (shape === "icon" && Object.prototype.hasOwnProperty.call(ICONS, n.icon)) {
          var side = Math.min(box.w, space) * 0.82;
          parts.push('<path transform="translate(' + (cx - side / 2) + ' ' + (box.y + (space - side) / 2) +
            ') scale(' + side / 24 + ')" d="' + ICONS[n.icon] + '" stroke="' +
            textColor + '" fill="none" stroke-width="' + sw +
            '" stroke-linejoin="round" stroke-linecap="round"/>');
          baselineY = box.y + box.h - 8;
        } else if (shape === "image") {
          var src = doc._assets && doc._assets[n.image_id];
          if (typeof src === "string" && /^data:image\/png;base64,[A-Za-z0-9+/]+=*$/.test(src)) {
            parts.push('<image href="' + src + '" x="' + box.x + '" y="' + box.y + '" width="' +
              box.w + '" height="' + space + '" preserveAspectRatio="xMidYMid meet"/>');
            baselineY = box.y + box.h - 8;
          } else caption = "Image unavailable";
        } else if (shape === "circle") {
          parts.push('<circle cx="' + cx + '" cy="' + mid + '" r="' + box.w / 2 +
            '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw + '"/>');
        } else if (n.points) {
          var tag = shape === "polygon" ? "polygon" : "polyline";
          var coords = n.points.map(function (p) { return (box.x + Number(p[0])) + "," + (box.y + Number(p[1])); });
          parts.push('<' + tag + ' points="' + coords.join(" ") + '" fill="' + (tag === "polygon" ? fill : "none") +
            '" stroke="' + safeColor(n.style && n.style.stroke, textColor) + '" stroke-width="' + sw +
            '" stroke-linecap="round" stroke-linejoin="round"/>');
        }
        if (caption) parts.push('<text x="' + cx + '" y="' + baselineY + '" text-anchor="middle" fill="' +
          textColor + '" font-size="14" font-weight="600">' + esc(caption) + "</text>");
        parts.push("</g></g>");
        continue;
      }
      parts.push(renderShapeSvg(shape === "annotation" ? "note" : shape, box.x, box.y, box.w, box.h,
        fill, stroke, sw, shape === "annotation" ? "4 3" : dashN, opN, sketch));

      if (laid.family && !kv.length && badges.length <= 1 && note.length <= 28) {
        var initials = String(n.label || "").split(/\s+/).filter(Boolean);
        var monogram = initials.length ? initials[0][0] + (initials.length > 1 ? initials[initials.length - 1][0] : "") : "";
        var portrait = doc._assets && doc._assets[n.image_id];
        var disc = '<circle cx="' + (box.x+29) + '" cy="' + mid + '" r="21"/>';
        if (typeof portrait === "string" && /^data:image\/png;base64,[A-Za-z0-9+/]+=*$/.test(portrait)) {
          parts.push('<clipPath id="cc-portrait-' + ni + '">' + disc + '</clipPath>');
          parts.push('<image href="' + portrait + '" x="' + (box.x+8) + '" y="' + (mid-21) + '" width="42" height="42" preserveAspectRatio="xMidYMid slice" clip-path="url(#cc-portrait-' + ni + ')"/>');
        } else {
          parts.push('<g fill="' + stroke + '" fill-opacity=".15">' + disc + '</g>');
          parts.push('<text x="' + (box.x+29) + '" y="' + (mid+4) + '" text-anchor="middle" fill="' + np.muted + '" font-size="12" font-weight="700">' + esc(monogram) + '</text>');
        }
        var role = badges.length ? badges[0].text : n.subtitle;
        var lines = [n.label,role,note].filter(Boolean);
        lines.forEach(function (line,i) {
          var ink = i === 0 ? textColor : line === role ? stroke : np.muted;
          parts.push('<text x="' + (box.x+58) + '" y="' + (mid+5+(i-(lines.length-1)/2)*19) + '" fill="' + ink + '" font-size="' + (i ? 13 : 14) + '" font-weight="' + (i ? 500 : 650) + '">' + esc(line) + '</text>');
        });
        parts.push("</g>");
        continue;
      }
      var ty = box.y + ((shape === "rect" && !kv.length && !badges.length && !note && !n.subtitle) ? box.h / 2 + 4 : shape === "diamond" ? Math.round(box.h / 2 - (n.subtitle ? 4 : -4)) : shape === "cylinder" ? 34 : 26);
      var centered = shape === "diamond" || shape === "pill" || (kv.length === 0 && badges.length === 0 && !note);
      var tx = centered ? box.x + box.w / 2 : box.x + 14;
      var anchor = centered ? "middle" : "start";
      parts.push('<text x="' + tx + '" y="' + ty + '" text-anchor="' + anchor + '" fill="' + textColor +
        '" font-size="13.5" font-weight="600" opacity="' + opN + '">' + esc(n.label == null ? n.id : n.label) + "</text>");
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
          var kp = n.style && n.style.fill ? np : paletteFor(row.tone || "neutral", light);
          parts.push('<text x="' + (box.x + 12) + '" y="' + ty + '" fill="' + np.muted +
            '" font-size="11">' + esc(row.k || "") + "</text>");
          parts.push('<text x="' + (box.x + box.w - 12) + '" y="' + ty + '" text-anchor="end" fill="' + kp.text +
            '" font-size="11" font-weight="500">' + esc(row.v || "") + "</text>");
        }
      }
      if (note && box.w >= 48 && shape !== "diamond" && shape !== "circle") {
        var available = Math.min(5, Math.floor((box.y + box.h - ty - 9) / 15));
        noteLines(note, box.w, available).forEach(function (row) {
          ty += 15;
          parts.push('<text x="' + (box.x + 12) + '" y="' + ty + '" fill="' + np.muted +
            '" font-size="10.5">' + esc(row) + "</text>");
        });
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
    var manualView = false;
    var drawing = false;
    var laser = false;
    var pointed = null;
    var selected = null;
    var selectedRev = 0;
    var markers = [], selection = [], multiple = false;
    var dot = null;
    var editable = !!(onSelect || opts.onLaser || opts.onRemove);
    var stroke = null;
    var resize = null;
    var viewTimer = null;
    function reportView() {
      if (!currentLayout || !opts.onView || !container.clientWidth || !container.clientHeight) return;
      opts.onView({
        width: container.clientWidth, height: container.clientHeight, fit: !manualView, laser: pointed,
        x: currentLayout.bounds.x - cam.x / cam.zoom, y: currentLayout.bounds.y - cam.y / cam.zoom, zoom: cam.zoom
      });
    }
    function reportSoon() {
      if (!opts.onView) return;
      clearTimeout(viewTimer);
      viewTimer = setTimeout(reportView, 550);
    }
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
      reportSoon();
      stage.style.transition = instant ? "none" : "transform 280ms cubic-bezier(0.22, 1, 0.36, 1)";
      stage.style.transform = "translate(" + cam.x + "px, " + cam.y + "px) scale(" + cam.zoom + ")";
    }

    function fitBounds(box) {
      if (!box) return;
      var cw = container.clientWidth || 800;
      var ch = container.clientHeight || 500;
      var scale = clamp(Math.min((cw - 32) / Math.max(1, box.w), (ch - 32) / Math.max(1, box.h)), MIN_ZOOM, 2.2);
      cam.zoom = scale;
      cam.x = Math.round((cw - box.w * scale) / 2);
      cam.y = Math.round((ch - box.h * scale) / 2);
      applyTransform(false);
    }

    function applyCamera(camera) {
      if (!camera || !currentLayout) return;
      var mode = camera.mode || "fit";
      manualView = mode !== "fit";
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
          cam.zoom = clamp(Math.min(cw / bw, ch / bh), MIN_ZOOM, 2.0);
          cam.x = Math.round(cw / 2 - ((minX + maxX) / 2) * cam.zoom);
          cam.y = Math.round(ch / 2 - ((minY + maxY) / 2) * cam.zoom);
          applyTransform(false);
        }
      } else if (mode === "pan") {
        cam.x -= Number(camera.dx) || 0;
        cam.y -= Number(camera.dy) || 0;
        applyTransform(false);
      } else if (mode === "step" && Number.isFinite(camera.factor)) {
        var next = clamp(cam.zoom * camera.factor, MIN_ZOOM, 3);
        var halfW = container.clientWidth/2, halfH = container.clientHeight/2;
        cam.x = halfW - (halfW - cam.x) * next / cam.zoom;
        cam.y = halfH - (halfH - cam.y) * next / cam.zoom;
        cam.zoom = next;
        applyTransform(false);
      } else if (mode === "zoom" && typeof camera.zoom === "number") {
        cam.zoom = clamp(camera.zoom, MIN_ZOOM, 3.0);
        applyTransform(false);
      }
    }

    // Interaction decorations exist only in the mounted DOM. Neither PNG/SVG
    // export nor the shared graph includes a cursor, selection or laser glow.
    function hitElement(kind, id) {
      var groups = stage.querySelectorAll(".cc-" + kind);
      for (var i = 0; i < groups.length; i++) {
        if (groups[i].getAttribute("data-" + kind + "-id") === id) return groups[i];
      }
      return null;
    }

    function paintTarget() {
      markers.forEach(function (marker) { marker.remove(); });
      markers = [];
      if (pointed) mark(pointed);
      else selection.forEach(function (id) { mark({kind: hitElement("node", id) ? "node" : "edge", id:id}); });
    }

    function mark(target) {
      var marker;
      if (!target) return;
      var group = hitElement(target.kind, target.id);
      if (!group) return;
      var line = group.querySelector(target.kind === "edge" ? "path" : "polyline");
      if (line) {
        marker = line.cloneNode(false);
        marker.removeAttribute("marker-end");
        marker.removeAttribute("stroke-dasharray");
        marker.removeAttribute("opacity");
      } else {
        var box = currentLayout.nodes[target.id];
        var margin = 6 + 4 / cam.zoom;
        marker = document.createElementNS("http://www.w3.org/2000/svg", "rect");
        marker.setAttribute("x", box.x - margin);
        marker.setAttribute("y", box.y - margin);
        marker.setAttribute("width", box.w + margin * 2);
        marker.setAttribute("height", box.h + margin * 2);
        marker.setAttribute("rx", "15");
      }
      markers.push(marker);
      marker.setAttribute("class", pointed ? "cc-laser-target" : "cc-selected");
      marker.setAttribute("pointer-events", "none");
      marker.setAttribute("fill", "none");
      marker.setAttribute("vector-effect", "non-scaling-stroke");
      marker.setAttribute("stroke", pointed ? "#ff385d" : "#55dfff");
      marker.setAttribute("stroke-width", pointed ? "4" : "2");
      marker.setAttribute("stroke-linecap", "round");
      if (line) group.insertBefore(marker, line.nextSibling);
      else group.appendChild(marker);
    }

    function setSelection(ids) {
      selection = ids;
      selected = ids[ids.length-1] || null;
      selectedRev = currentDoc ? currentDoc.rev : 0;
      if (!selected) multiple = false;
      paintTarget();
      if (onSelect) onSelect(selected, ids.slice());
    }

    function select(id, toggle) {
      if (toggle && id && (!selected || hitElement("node", selected))) {
        setSelection(selection.includes(id) ? selection.filter(key => key !== id) : selection.concat(id));
      } else if (selected !== id || selection.length > 1) setSelection(id ? [id] : []);
    }

    function point(target) {
      if ((!target && !pointed) || (target && pointed && target.id === pointed.id && target.kind === pointed.kind)) return;
      pointed = target;
      paintTarget();
      if (opts.onLaser) opts.onLaser(target);
      reportView();
    }

    function clearTarget() {
      select(null);
      point(null);
    }

    function removeSelection() {
      if (!selected || selection.length !== 1 || drag || !opts.onRemove || drawing || laser) return;
      opts.onRemove(selected, selectedRev);
    }

    function setTool(tool) {
      if (tool !== "select") select(null);
      if (tool !== "laser") point(null);
      laser = tool === "laser";
      setDrawing(tool === "draw");
      if (dot) dot.hidden = true;
      container.setAttribute("data-tool", tool);
    }

    function moveLaser(ev) {
      if (!laser || !dot) return;
      var rect = container.getBoundingClientRect();
      dot.hidden = false;
      dot.style.transform = "translate(" + (ev.clientX - rect.left) + "px," + (ev.clientY - rect.top) + "px)";
    }

    function hideLaser() { if (dot) dot.hidden = true; }

    function decorate() {
      if (!editable) return;
      // A thin line or the empty interior of an actor icon should be easy to target.
      stage.querySelectorAll(".cc-edge > path, .cc-node polyline").forEach(function (line) {
        var hit = line.cloneNode(false);
        hit.setAttribute("class", "cc-hit");
        hit.setAttribute("stroke", "transparent");
        hit.setAttribute("stroke-width", "16");
        hit.setAttribute("vector-effect", "non-scaling-stroke");
        hit.setAttribute("pointer-events", "stroke");
        hit.removeAttribute("marker-end");
        hit.removeAttribute("stroke-dasharray");
        line.parentNode.appendChild(hit);
      });
      stage.querySelectorAll(".cc-node").forEach(function (el) {
        if (!el.querySelector("polyline,polygon")) el.setAttribute("pointer-events", "bounding-box");
      });
      var kept = selection.filter(key => hitElement("node", key) || hitElement("edge", key));
      if (kept.length !== selection.length) setSelection(kept);
      if (pointed && !hitElement(pointed.kind, pointed.id)) point(null);
      paintTarget();
    }

    // Preview only the moved node and incident paths until one pin is committed.
    function previewMove(dx, dy) {
      var box = currentLayout.nodes[drag.id];
      if (!box || !drag.el.isConnected) return;
      drag.el.setAttribute("transform", "translate(" + dx + " " + dy + ")");
      var moved = { x: box.x + dx, y: box.y + dy, w: box.w, h: box.h };
      drag.links.forEach(function (link) {
        var edge = link.edge;
        var next = routeEdge(edge.from === drag.id ? moved : currentLayout.nodes[edge.from],
          edge.to === drag.id ? moved : currentLayout.nodes[edge.to], currentDoc.layout || "LR");
        link.el.querySelectorAll("path").forEach(function (p) { p.setAttribute("d", next.d); });
        link.el.querySelectorAll("rect,text").forEach(function (label) {
          label.setAttribute("transform", "translate(" + (next.mx - link.route.mx) + " " + (next.my - link.route.my) + ")");
        });
      });
    }

    function cancelDrag() {
      if (drag && drag.kind === "node" && drag.moved) previewMove(0, 0);
      drag = null;
    }

    function update(doc) {
      var prevId = currentDoc ? currentDoc.id : null;
      var prevBounds = currentLayout ? currentLayout.bounds : null;
      if (prevId !== doc.id) clearTarget();
      if (drag && drag.kind === "node") cancelDrag();
      currentDoc = doc;
      currentLayout = computeLayout(doc);
      if (doc && doc.title) container.setAttribute("aria-label", "Conduit Canvas: " + doc.title);
      var svgStr = renderSvg(doc, { light: light, layoutResult: currentLayout, width: Math.round(currentLayout.bounds.w), height: Math.round(currentLayout.bounds.h) });
      stage.innerHTML = svgStr;
      setDrawing(drawing);
      if (editable) stage.firstChild.style.overflow = "visible";
      if (stroke) stage.firstChild.appendChild(stroke.line);
      var camKey = doc && doc.camera ? JSON.stringify(doc.camera) : null;
      if (!hasFitted || (doc && doc.id !== prevId)) {
        hasFitted = true;
        lastCameraKey = camKey;
        if (doc && doc.camera) applyCamera(doc.camera);
        else fitBounds({ x: 0, y: 0, w: currentLayout.bounds.w, h: currentLayout.bounds.h });
      } else if (!drawing && !manualView && (!doc.camera || doc.camera.mode === "fit") &&
                 (prevBounds.w !== currentLayout.bounds.w || prevBounds.h !== currentLayout.bounds.h)) {
        applyCamera({ mode: "fit" });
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
      // A poll can shift the origin underneath the user's fingers.
      if (pinchStart || (drag && drag.kind === "pan")) rebaseGesture();
      decorate();
      if (selected) selectedRev = doc.rev;
    }

    function pinchMetrics() {
      var ids = Object.keys(activePointers);
      if (ids.length < 2) return null;
      var a = activePointers[ids[0]], b = activePointers[ids[1]];
      var dx = b.x - a.x, dy = b.y - a.y;
      return { dist: Math.max(1, Math.hypot(dx, dy)), cx: (a.x + b.x) / 2, cy: (a.y + b.y) / 2 };
    }

    function rebaseGesture() {
      var m = pinchMetrics();
      pinchStart = m && { dist: m.dist, cx: m.cx, cy: m.cy, zoom: cam.zoom, x: cam.x, y: cam.y };
      if (m) return;
      var id = Object.keys(activePointers)[0];
      var p = activePointers[id];
      drag = p ? { kind: "pan", pointerId: Number(id), startX: p.x, startY: p.y,
        origX: cam.x, origY: cam.y, moved: !!(drag && drag.moved) } : null;
    }

    function setDrawing(enabled) {
      drawing = !!enabled;
      container.style.cursor = drawing ? "crosshair" : "";
      if (stage.firstChild) stage.firstChild.style.pointerEvents = drawing ? "none" : "";
    }

    function inkPoint(ev) {
      var svg = stage.firstChild;
      var matrix = svg && svg.getScreenCTM();
      if (!matrix) return;
      var pt = new DOMPoint(ev.clientX, ev.clientY).matrixTransform(matrix.inverse());
      var prev = stroke.points[stroke.points.length - 1];
      if (prev && Math.hypot(pt.x - prev[0], pt.y - prev[1]) * cam.zoom < 1.5) return;
      stroke.points.push([pt.x, pt.y]);
      if (stroke.points.length > 512) stroke.points = stroke.points.filter(function (_, i) { return i % 2 === 0; });
      stroke.line.setAttribute("points", stroke.points.join(" "));
    }

    function onPointerDown(ev) {
      if (ev.button !== 0 || !currentLayout) return;
      if (editable) {
        container.focus({ preventScroll: true });
        if (laser) {
          ev.preventDefault();
          moveLaser(ev);
          var hit = ev.target.closest(".cc-node,.cc-edge");
          var edge = hit && hit.hasAttribute("data-edge-id");
          point(hit ? { kind: edge ? "edge" : "node", id: hit.getAttribute(edge ? "data-edge-id" : "data-node-id") } : null);
          return;
        }
      }
      if (drawing && opts.onStroke && currentLayout) {
        if (stroke || ev.button !== 0) return;
        ev.preventDefault();
        var line = document.createElementNS("http://www.w3.org/2000/svg", "polyline");
        line.setAttribute("stroke", "#67e8f9");
        line.setAttribute("fill", "none");
        line.setAttribute("stroke-width", String(Math.min(8, 2.5 / cam.zoom)));
        line.setAttribute("stroke-linecap", "round");
        stage.firstChild.appendChild(line);
        stroke = { pointerId: ev.pointerId, points: [], line: line };
        manualView = true;
        if (opts.onStrokeStart) opts.onStrokeStart();
        inkPoint(ev);
        return;
      }
      activePointers[ev.pointerId] = { x: ev.clientX, y: ev.clientY };
      var count = Object.keys(activePointers).length;
      if (count >= 2) {
        cancelDrag();
        rebaseGesture();
        return;
      }
      if (drag) return;
      var nodeEl = ev.target && ev.target.closest ? ev.target.closest(".cc-node") : null;
      if (nodeEl && currentLayout) {
        var nid = nodeEl.getAttribute("data-node-id");
        if (editable) {
          var toggle = multiple || ev.shiftKey || ev.metaKey || ev.ctrlKey;
          select(nid, toggle);
          if (toggle) return;
        }
        var box = currentLayout.nodes[nid];
        if (box) {
          var links = [];
          (currentDoc.edges || []).forEach(function (item) {
            if (item.from !== nid && item.to !== nid) return;
            var el = hitElement("edge", item.id);
            if (el) links.push({ edge: item, el: el,
              route: routeEdge(currentLayout.nodes[item.from], currentLayout.nodes[item.to], currentDoc.layout || "LR") });
          });
          drag = { kind: "node", pointerId: ev.pointerId, id: nid, rev: currentDoc.rev, el: nodeEl, links: links,
            startX: ev.clientX, startY: ev.clientY, origX: box.x, origY: box.y, moved: false };
          return;
        }
      }
      var connector = editable && ev.target.closest(".cc-edge");
      select(connector ? connector.getAttribute("data-edge-id") : null);
      rebaseGesture();
    }

    function onPointerMove(ev) {
      if (stroke && stroke.pointerId === ev.pointerId) { inkPoint(ev); return; }
      if (pinchStart) manualView = true;
      if (activePointers[ev.pointerId]) {
        activePointers[ev.pointerId] = { x: ev.clientX, y: ev.clientY };
      }
      if (pinchStart && Object.keys(activePointers).length >= 2) {
        var m = pinchMetrics();
        if (m) {
          var rect = container.getBoundingClientRect();
          var nextZoom = clamp(pinchStart.zoom * (m.dist / pinchStart.dist), MIN_ZOOM, 3.0);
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
      if (!drag.moved) return;
      manualView = true;
      if (drag.kind === "node" && onPin) previewMove(dx / cam.zoom, dy / cam.zoom);
      if (drag.kind === "pan") {
        cam.x = drag.origX + dx;
        cam.y = drag.origY + dy;
        applyTransform(true);
      }
    }

    function onPointerUp(ev) {
      if (stroke && stroke.pointerId === ev.pointerId) {
        if (ev.type !== "pointercancel") inkPoint(ev);
        var finished = stroke;
        stroke = null;
        finished.line.remove();
        opts.onStroke(ev.type === "pointercancel" ? [] : finished.points, Math.min(8, 2.5 / cam.zoom));
        return;
      }
      if (!activePointers[ev.pointerId]) return;
      delete activePointers[ev.pointerId];
      // A third finger may replace one of the original pair. With only
      // one left, continue panning from that finger without a second tap.
      if (pinchStart) { rebaseGesture(); return; }
      if (!drag || drag.pointerId !== ev.pointerId) return;
      if (ev.type === "pointercancel") { cancelDrag(); return; }
      if (drag.kind === "node" && drag.moved && onPin) {
        var nx = Math.round(drag.origX + (ev.clientX - drag.startX) / cam.zoom);
        var ny = Math.round(drag.origY + (ev.clientY - drag.startY) / cam.zoom);
        onPin(drag.id, nx, ny, drag.rev);
      }
      drag = null;
    }

    function onWheel(ev) {
      manualView = true;
      ev.preventDefault();
      var factor = ev.deltaY < 0 ? 1.09 : 0.92;
      var nextZoom = clamp(cam.zoom * factor, MIN_ZOOM, 3.0);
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
      if (ev.metaKey || ev.ctrlKey || ev.altKey || ev.isComposing || ev.target !== container) return;
      if (onSelect && currentDoc && !drawing && !drag && !pinchStart && (ev.key === "]" || ev.key === "[")) {
        var nodes = currentDoc.nodes || [];
        var choices = nodes.concat(currentDoc.edges || []).map(function (item) { return item.id; });
        if (!choices.length) return;
        var pos = choices.indexOf(laser && pointed ? pointed.id : selected);
        var index = ev.key === "]" ? (pos + 1) % choices.length : (pos < 1 ? choices.length : pos) - 1;
        if (laser) point({ kind: index < nodes.length ? "node" : "edge", id: choices[index] });
        else select(choices[index]);
        ev.preventDefault();
        return;
      }
      if (onPin && ev.shiftKey && !drawing && !laser && !drag && !pinchStart &&
          selection.length === 1 && /^Arrow(Left|Right|Up|Down)$/.test(ev.key) &&
          Object.prototype.hasOwnProperty.call(currentLayout.nodes, selected)) {
        ev.preventDefault();
        ev.stopPropagation();
        if (ev.repeat) return;
        manualView = true;
        var box = currentLayout.nodes[selected];
        var dx = ev.key === "ArrowRight" ? 10 : ev.key === "ArrowLeft" ? -10 : 0;
        var dy = ev.key === "ArrowDown" ? 10 : ev.key === "ArrowUp" ? -10 : 0;
        onPin(selected, Math.round(box.x + dx), Math.round(box.y + dy), selectedRev);
        return;
      }
      if (ev.key === "Escape" && (selected || pointed || drag)) {
        ev.preventDefault();
        ev.stopPropagation();
        cancelDrag();
        clearTarget();
        return;
      }
      if ((ev.key === "Delete" || ev.key === "Backspace") && selected && opts.onRemove) {
        ev.preventDefault();
        ev.stopPropagation();
        if (!ev.repeat && !ev.shiftKey) removeSelection();
        return;
      }
      if (ev.key.indexOf("Arrow") === 0 || "+=-".indexOf(ev.key) >= 0) manualView = true;
      var step = ev.shiftKey ? 90 : 40;
      if (ev.key === "ArrowLeft") { cam.x += step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowRight") { cam.x -= step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowUp") { cam.y += step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "ArrowDown") { cam.y -= step; applyTransform(true); ev.preventDefault(); }
      else if (ev.key === "+" || ev.key === "=" || ev.key === "-") {
        applyCamera({ mode: "step", factor: ev.key === "-" ? 1 / 1.15 : 1.15 });
        ev.preventDefault();
      }
      else if (ev.key === "0" || ev.key === "Enter") { applyCamera({ mode: "fit" }); ev.preventDefault(); }
    }

    if (opts.onLaser) {
      dot = document.createElement("div");
      dot.className = "cc-laser-dot";
      dot.hidden = true;
      dot.setAttribute("aria-hidden", "true");
      container.appendChild(dot);
      container.addEventListener("pointermove", moveLaser);
      container.addEventListener("pointerleave", hideLaser);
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

    if (typeof ResizeObserver !== "undefined" && opts.onView) {
      resize = new ResizeObserver(function () {
        if (!manualView && !drawing && currentLayout) applyCamera({mode: "fit"});
        else reportSoon();
      });
      resize.observe(container);
    }
    function destroy() {
      if (resize) resize.disconnect();
      clearTimeout(viewTimer);
      container.removeEventListener("pointermove", moveLaser);
      container.removeEventListener("pointerleave", hideLaser);
      if (dot) dot.remove();
      container.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("pointermove", onPointerMove);
      window.removeEventListener("pointerup", onPointerUp);
      window.removeEventListener("pointercancel", onPointerUp);
      container.removeEventListener("wheel", onWheel);
      container.removeEventListener("keydown", onKeyDown);
    }

    return { update: update, setMultiple: function (value) { multiple = value; }, setDrawing: setDrawing, setTool: setTool, clearTarget: clearTarget,
      removeSelection: removeSelection, applyCamera: applyCamera, exportSvg: exportSvg, exportPng: exportPng, destroy: destroy };
  }

  return {
    nodeColors: nodeColors,
    measureNode: measureNode,
    toElkGraph: toElkGraph,
    computeLayout: computeLayout,
    renderSvg: renderSvg,
    mount: mount
  };
});
