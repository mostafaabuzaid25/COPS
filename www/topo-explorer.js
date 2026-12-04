/* =============================================================================
 * topo-explorer.js — hierarchical switch-fabric topology explorer.
 * Cytoscape canvas fed by the normalized graph over cops:topo-model /
 * cops:topo-view.  Progressive disclosure: the default view renders
 * fabrics/racks/switches only — host groups and hosts are lazy-expanded
 * per switch on demand.  State encodings are redundant: line STYLE +
 * badge glyphs carry verified/inferred/conflicting/stale, never color
 * alone.
 * ========================================================================== */
(function () {
  "use strict";

  var HANDLERS_BOUND = false;
  var state = {
    model: null, fingerprint: "", mode: "overview",
    fabric: "", group: "", rack: "",
    cy: null, bound: false,
    expanded: {},          // switch key -> switch payload
    expandedGroups: {},    // "swkey|group" -> true
    groupExpandAll: {},    // "swkey|group" -> show every member
    pal: null,             // theme-resolved palette (rebuilt on data-theme)
    hostDetail: {},        // host key -> host payload
    path: null,
    nonce: 0, lastNonce: 0,
    searchTimer: null
  };

  var VIEWS_WITH_CANVAS = { overview: 1, hierarchy: 1, rack: 1, switch: 1,
                            path: 1, health: 1 };
  var EXPAND_LIMIT = 40;

  function $(id) { return document.getElementById(id); }
  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;",
               "'": "&#39;" }[c];
    });
  }
  function status(msg, kind) {
    var el = $("cops-topo-status-msg");
    if (!el) return;
    el.textContent = msg;
    el.parentNode.setAttribute("data-state", kind || "info");
  }
  function prefsLoad() {
    try { return JSON.parse(localStorage.getItem("cops-topo.prefs") || "{}"); }
    catch (e) { return {}; }
  }
  function prefsSave() {
    try {
      localStorage.setItem("cops-topo.prefs", JSON.stringify({
        mode: state.mode, fabric: state.fabric, group: state.group }));
    } catch (e) { /* private mode — preferences are a nicety */ }
  }
  function send(name, val) {
    if (window.Shiny && Shiny.setInputValue)
      Shiny.setInputValue(name, val, { priority: "event" });
  }
  function nextNonce() { return String(++state.nonce) + ":" + Date.now(); }

  /* Shiny serializes custom messages with jsonlite auto_unbox — any
   * length-1 vector arrives as a bare scalar, not an array.  Every
   * array-typed payload field is normalized to an array at ingest so
   * consumers can forEach/indexOf/join unconditionally. */
  function arr(x) {
    if (Array.isArray(x)) return x;
    if (x == null) return [];
    /* a named R list arrives as a JSON object, not an array */
    if (typeof x === "object")
      return Object.keys(x).map(function (k) { return x[k]; });
    return [x];
  }
  var ARR_FIELDS = { fabrics: 1, evidence: 1, ports: 1, members: 1,
                     groups: 1, switches: 1, hosts: 1, racks: 1, links: 1,
                     hops: 1, interfaces: 1, ips: 1, cells: 1 };
  function deepArr(x) {
    if (Array.isArray(x)) {
      for (var i = 0; i < x.length; i++) deepArr(x[i]);
      return x;
    }
    if (!x || typeof x !== "object") return x;
    Object.keys(x).forEach(function (k) {
      if (ARR_FIELDS[k]) x[k] = arr(x[k]);
      deepArr(x[k]);
    });
    return x;
  }

  /* ---------- model helpers ------------------------------------------------ */

  function racks() { return (state.model && state.model.overview.racks) || []; }
  function fabrics() { return (state.model && state.model.overview.fabrics) || []; }
  function allSwitches() {
    var out = [];
    racks().forEach(function (r) {
      (r.switches || []).forEach(function (s) { out.push(s); });
    });
    return out;
  }
  function switchOf(key) {
    var hit = null;
    allSwitches().forEach(function (s) { if (s.key === key) hit = s; });
    return hit;
  }
  function edgeFabrics(l) {
    return (l.evidence || []).indexOf("ib_sm") >= 0 ? ["infiniband"]
                                                    : ["ethernet"];
  }
  function linkStateClass(l) {
    var c = [];
    if (l.conflicting) c.push("conflict");
    if (!l.verified) c.push("inferred");
    if (l.stale) c.push("stale");
    if (l.state === "down") c.push("down");
    return c.join(" ");
  }

  /* ---------- cytoscape ------------------------------------------------------ */

  /* The canvas renderer cannot evaluate CSS var() — every color must be
   * resolved from the live theme tokens here, and the stylesheet rebuilt
   * when data-theme flips (docs.js uses the same observer pattern). */
  function cssTok(name, fallback) {
    var v = getComputedStyle(document.documentElement).getPropertyValue(name);
    v = (v || "").trim();
    return v || fallback;
  }
  function palette() {
    return {
      fg:      cssTok("--cops-text", "#d7dbe4"),
      dim:     cssTok("--cops-text-dim", "#9aa3b5"),
      bg2:     cssTok("--cops-bg-2", "#121923"),
      bg3:     cssTok("--cops-bg-3", "#192330"),
      bg4:     cssTok("--cops-bg-4", "#1f2b3a"),
      surface: cssTok("--cops-surface", "#121923"),
      border:  cssTok("--cops-border", "#2b394a"),
      border2: cssTok("--cops-border-2", "#3a4b5f"),
      border3: cssTok("--cops-border-3", "#4f5d6f"),
      accent:  cssTok("--cops-accent", "#3b82f6"),
      good:    cssTok("--cops-good", "#2fb344"),
      warn:    cssTok("--cops-warn", "#ffb020"),
      bad:     cssTok("--cops-bad", "#f03e3e"),
      info:    cssTok("--cops-info", "#58a6ff"),
      /* fabric identity hues stay literal — they are a semantic encoding
       * (ethernet vs infiniband), not theme chrome */
      ib:      "#9a6ee8"
    };
  }
  function pal() { return state.pal || (state.pal = palette()); }

  function cyStyle() {
    var p = pal();
    return [
      { selector: "node", style: {
        "label": "data(label)", "font-size": 10, "color": p.fg,
        "text-valign": "bottom", "text-margin-y": 4,
        "text-wrap": "wrap", "text-max-width": "110px",
        "background-color": p.bg3, "border-width": 1,
        "border-color": p.border2, "min-zoomed-font-size": 7 } },
      { selector: "node[kind='fabric']", style: {
        "shape": "round-rectangle", "width": 130, "height": 44,
        "font-size": 12, "font-weight": "bold",
        "background-color": p.bg3, "border-width": 2,
        "border-color": "data(fabColor)" } },
      { selector: "node[kind='rack']", style: {
        "shape": "round-rectangle", "width": 110, "height": 36,
        "background-color": p.bg2, "border-style": "dashed",
        "border-color": p.border3 } },
      { selector: "node[kind='switch']", style: {
        "shape": "rectangle", "width": 96, "height": 30,
        "background-color": p.bg4, "border-width": 2,
        "border-color": p.accent } },
      { selector: "node[kind='switch'][?managed]", style: {
        "border-color": p.accent } },
      { selector: "node[kind='switch'][!managed]", style: {
        "border-color": p.ib, "border-style": "dashed" } },
      { selector: "node[kind='group']", style: {
        "shape": "round-rectangle", "width": "label", "height": 22,
        "padding": "6px", "font-size": 10,
        "background-color": p.bg2, "border-width": 1,
        "border-color": p.border2 } },
      { selector: "node[kind='host']", style: {
        "shape": "ellipse", "width": 22, "height": 22,
        "font-size": 8, "background-color": p.bg3,
        "border-color": p.border3 } },
      { selector: "node[kind='host'].stale", style: {
        "border-style": "dashed", "border-color": p.warn,
        "border-width": 2 } },
      { selector: "node[kind='host'].conflict", style: {
        "border-color": p.bad, "border-width": 2.5 } },
      { selector: "node[kind='more']", style: {
        "shape": "round-rectangle", "width": "label", "height": 18,
        "font-size": 9, "background-color": "transparent",
        "border-style": "dotted", "border-color": p.border3,
        "color": p.dim } },
      { selector: "edge", style: {
        "width": "data(w)", "curve-style": "bezier",
        "line-color": p.border2, "target-arrow-shape": "none",
        "label": "data(elabel)", "font-size": 8, "color": p.fg,
        "text-rotation": "autorotate", "min-zoomed-font-size": 6 } },
      { selector: "edge.member", style: {
        "curve-style": "bezier", "width": 1.2 } },
      { selector: "edge.agg", style: {
        "line-color": p.border3, "width": "data(w)" } },
      { selector: "edge.inferred", style: { "line-style": "dotted" } },
      { selector: "edge.stale", style: { "line-style": "dashed",
        "line-color": p.warn } },
      { selector: "edge.conflict", style: { "line-color": p.bad,
        "line-style": "solid", "width": 2.5,
        "source-arrow-shape": "triangle", "target-arrow-shape": "triangle",
        "source-arrow-color": p.bad, "target-arrow-color": p.bad } },
      { selector: "edge.down", style: { "line-style": "dashed",
        "line-color": p.bad } },
      { selector: "edge.ib", style: { "line-color": p.ib } },
      { selector: ".dim, .dimf", style: { "opacity": 0.15 } },
      { selector: ".hilite", style: { "border-width": 3,
        "border-color": p.warn, "line-color": p.warn,
        "width": 3, "z-index": 20 } },
      { selector: "node.path", style: { "border-width": 3,
        "border-color": p.warn } },
      { selector: "edge.path", style: { "line-color": p.warn,
        "width": 3 } }
    ];
  }

  /* Re-resolve tokens + restyle the live graph when the app theme flips. */
  function themeRefresh() {
    state.pal = palette();
    if (state.cy) { state.cy.style(cyStyle()); minimapDraw(); }
  }

  function ensureCy() {
    var el = $("cops-topo-canvas");
    if (!el || !window.cytoscape) return null;
    if (state.cy && state.cy.container() === el) return state.cy;
    if (state.cy) { try { state.cy.destroy(); } catch (e) {} state.cy = null; }
    state.cy = cytoscape({
      container: el,
      style: cyStyle(),
      wheelSensitivity: 0.25,
      minZoom: 0.15, maxZoom: 4,
      layout: { name: "preset" }
    });
    bindCyEvents();
    return state.cy;
  }

  function layeredRun(cy) {
    /* Deterministic tiered layout — nodes carry a numeric `tier` field
     * (fabric 0, rack 1, switch 2, group 3, host 4); tiers are drawn as
     * columns left→right.  A tall tier wraps into sub-columns so a
     * 40-switch column becomes a readable grid block instead of a
     * kilometre-tall strip; each tier's rows center on the tallest. */
    var ROW_H = 92, COL_GAP = 80, WRAP = 12;
    var COL_W = { 0: 150, 1: 130, 2: 120, 3: 170, 4: 110 };
    var perTier = {};
    cy.nodes().forEach(function (n) {
      var tier = n.data("tier"); if (tier == null || !isFinite(tier)) tier = 0;
      (perTier[tier] = perTier[tier] || []).push(n);
    });
    var tiers = Object.keys(perTier).sort(function (a, b) { return a - b; });
    var maxRows = 1;
    tiers.forEach(function (t) {
      var rows = Math.min(perTier[t].length, WRAP);
      if (rows > maxRows) maxRows = rows;
    });
    var x0 = 60;
    tiers.forEach(function (t) {
      var nodes = perTier[t], w = COL_W[t] || 130;
      var nCols = Math.ceil(nodes.length / WRAP);
      var rows = Math.min(nodes.length, WRAP);
      var off = (maxRows * ROW_H - rows * ROW_H) / 2;
      nodes.forEach(function (n, i) {
        n.position({ x: x0 + Math.floor(i / WRAP) * w,
                     y: 50 + off + (i % WRAP) * ROW_H });
      });
      x0 += nCols * w + COL_GAP;
    });
  }

  /* ---------- element builders ---------------------------------------------- */

  function fabColor(kind) {
    return kind === "infiniband" ? pal().ib : pal().info;
  }
  function fabricOfSwitch(sw) {
    return (sw.fabrics && sw.fabrics[0]) || "ethernet";
  }
  /* Rack fabric membership = union of its member switches' fabrics — used
   * for filtering so a dual-fabric rack stays lit under either filter. */
  function rackFabrics(r) {
    var set = {};
    (r.switches || []).forEach(function (sw) {
      (sw.fabrics || ["ethernet"]).forEach(function (f) { set[f] = 1; });
    });
    return Object.keys(set);
  }

  function buildOverview(cy) {
    var els = [];
    fabrics().forEach(function (f) {
      if (!f.link_count) return;
      els.push({ data: { id: f.id, kind: "fabric", tier: 0,
        label: f.name + "\n" + f.switch_count + " sw · " + f.host_count +
               " hosts · " + f.link_count + " links",
        fabColor: fabColor(f.kind), fab: f.kind } });
    });
    racks().forEach(function (r) {
      var rid = "rack:" + r.name;
      els.push({ data: { id: rid, kind: "rack", tier: 1,
        label: r.name + (r.inferred ? " (inferred)" : "") + "\n" +
               r.switch_count + " sw · " + r.host_count + " hosts",
        rack: r.name, fabs: rackFabrics(r) } });
      var rackEdgeDone = {};
      (r.switches || []).forEach(function (sw) {
        var sid = "sw:" + sw.key;
        els.push({ data: { id: sid, kind: "switch", tier: 2, key: sw.key,
          label: sw.name + "\n" + sw.n_links + " links" +
                 (sw.in_inventory ? "" : "  ◦ discovered"),
          managed: sw.in_inventory ? 1 : 0, rack: r.name,
          fab: fabricOfSwitch(sw), fabs: sw.fabrics || ["ethernet"],
          name: sw.name, sw: sw } });
        els.push({ data: { id: "e:" + rid + ":" + sid, source: rid,
          target: sid, w: 2 } });
        fabrics().forEach(function (f) {
          if ((sw.fabrics || []).indexOf(f.kind) < 0 || !f.link_count) return;
          /* one aggregate fabric→rack edge per rack, not per member
           * switch — duplicate ids abort the whole cy.add batch */
          var eid = "e:" + f.id + ":" + rid;
          if (rackEdgeDone[eid]) return;
          rackEdgeDone[eid] = 1;
          els.push({ data: { id: eid, source: f.id, target: rid, w: 1.5 } });
        });
      });
    });
    cy.add(els);
    layeredRun(cy);
  }

  function buildHierarchy(cy) {
    /* compounds: fabric > rack > switches — same data, explicit nesting */
    var els = [];
    fabrics().forEach(function (f) {
      if (!f.link_count) return;
      els.push({ data: { id: f.id, kind: "fabric",
        label: f.name, fabColor: fabColor(f.kind), fab: f.kind } });
    });
    racks().forEach(function (r) {
      var parent = "";
      fabrics().forEach(function (f) {
        if (!f.link_count) return;
        if ((r.switches || []).some(function (s) {
          return (s.fabrics || []).indexOf(f.kind) >= 0; })) parent = f.id;
      });
      els.push({ data: { id: "rack:" + r.name, kind: "rack",
        label: r.name, parent: parent || undefined, rack: r.name,
        fabs: rackFabrics(r) } });
      (r.switches || []).forEach(function (sw) {
        els.push({ data: { id: "sw:" + sw.key, kind: "switch", key: sw.key,
          label: sw.name, parent: "rack:" + r.name,
          managed: sw.in_inventory ? 1 : 0,
          fab: fabricOfSwitch(sw), fabs: sw.fabrics || ["ethernet"],
          name: sw.name, sw: sw } });
      });
    });
    cy.add(els);
    cy.layout({ name: "cose", animate: false, nodeRepulsion: 4000,
                idealEdgeLength: 90, padding: 30,
                componentSpacing: 80 }).run();
  }

  function switchStarEls(key, payload, expandedGroups) {
    var sw = payload.switch, els = [];
    els.push({ data: { id: "sw:" + sw.key, kind: "switch", key: sw.key,
      label: sw.name + "\n" + payload.stats.n_links + " links",
      managed: sw.in_inventory ? 1 : 0, name: sw.name, sw: sw,
      fab: fabricOfSwitch(sw), fabs: sw.fabrics || ["ethernet"] } });
    (payload.groups || []).forEach(function (g) {
      var gid = "grp:" + sw.key + "|" + g.name;
      els.push({ data: { id: gid, kind: "group", swkey: sw.key, tier: 2,
        label: g.name + " (" + g.count + ")",
        group: g.name } });
      els.push({ data: { id: "e:" + gid, source: "sw:" + sw.key,
        target: gid, w: Math.min(6, 1 + g.count / 4),
        elabel: String(g.count) }, classes: "agg" });
      if (!expandedGroups[sw.key + "|" + g.name]) return;
      var lim = state.groupExpandAll[sw.key + "|" + g.name]
        ? (g.members || []).length : EXPAND_LIMIT;
      (g.members || []).forEach(function (l, i) {
        if (i >= lim) return;
        var hid = "h:" + l.host_key + ":" + l.id;
        els.push({ data: { id: hid, kind: "host", key: l.host_key, tier: 3,
          label: l.host, name: l.host, group: g.name, link: l },
          classes: (l.stale ? "stale " : "") +
                   (l.conflicting ? "conflict" : "") });
        els.push({ data: { id: "le:" + l.id, source: gid, target: hid,
          w: 1.2, elabel: l.port || "",
          fab: edgeFabrics(l)[0], link: l },
          classes: "member " + linkStateClass(l) +
            (edgeFabrics(l)[0] === "infiniband" ? " ib" : "") });
      });
      var shown = Math.min(lim, (g.members || []).length);
      if ((g.members || []).length > shown)
        els.push({ data: { id: gid + ":more", kind: "more", swkey: sw.key,
          tier: 3, label: "+" + (g.count - shown) + " more",
          group: g.name } });
    });
    return els;
  }

  function buildSwitchView(cy, key) {
    var payload = state.expanded[key];
    if (!payload) { requestView("switch", { key: key }); return false; }
    cy.add(switchStarEls(key, payload, state.expandedGroups));
    cy.layout({ name: "concentric", animate: false, padding: 40,
      concentric: function (n) {
        var k = n.data("kind");
        return k === "switch" ? 3 : k === "group" ? 2 : 1; },
      levelWidth: function () { return 2; } }).run();
    return true;
  }

  function buildRackView(cy) {
    var r = null;
    racks().forEach(function (rr) { if (rr.name === state.rack) r = rr; });
    if (!r) r = racks()[0];
    if (!r) return;
    state.rack = r.name;
    var els = [];
    els.push({ data: { id: "rack:" + r.name, kind: "rack", tier: 0,
      label: r.name + (r.inferred ? " (inferred)" : "") + "\n" +
             r.switch_count + " sw · " + r.host_count + " hosts",
      rack: r.name } });
    (r.switches || []).forEach(function (sw, i) {
      els.push({ data: { id: "sw:" + sw.key, kind: "switch", tier: 1,
        key: sw.key, label: sw.name + "\n" + sw.n_links + " links",
        managed: sw.in_inventory ? 1 : 0, name: sw.name, sw: sw,
        fab: fabricOfSwitch(sw), fabs: sw.fabrics || ["ethernet"] } });
      els.push({ data: { id: "e:r" + i, source: "rack:" + r.name,
        target: "sw:" + sw.key, w: 2 } });
      if (state.expanded[sw.key])
        switchStarEls(sw.key, state.expanded[sw.key], state.expandedGroups)
          .slice(1).forEach(function (e) { els.push(e); });
    });
    cy.add(els);
    layeredRun(cy);
  }

  function buildPathView(cy, p) {
    var els = [], prev = null;
    var mk = function (id, kind, label, extra) {
      els.push({ data: Object.assign({ id: id, kind: kind, label: label },
                                     extra || {}),
                 classes: "path" });
    };
    var startId = p.start;
    var st = switchOf(startId.replace(/^sw:/, ""));
    if (/^sw:/.test(startId))
      mk(startId, "switch", st ? st.name : startId, { sw: st });
    else mk(startId, "host", startId.replace(/^h:/, ""), {});
    prev = startId;
    (p.hops || []).forEach(function (h, i) {
      var nid = h.node, sw = null;
      if (/^sw:/.test(nid)) sw = switchOf(nid.replace(/^sw:/, ""));
      mk(nid, /^sw:/.test(nid) ? "switch" : "host",
         sw ? sw.name : (h.via.host || nid.replace(/^h:/, "")),
         { sw: sw, key: nid.replace(/^h:/, "") });
      var via = h.via || {};
      els.push({ data: { id: "pe:" + i, source: prev, target: nid,
        w: 3, elabel: (via.port || "") + (via.nic ? " → " + via.nic : ""),
        fab: (via.evidence || []).indexOf("ib_sm") >= 0 ? "infiniband"
                                                       : "ethernet",
        link: via },
        classes: "path " + linkStateClass(via) +
          ((via.evidence || []).indexOf("ib_sm") >= 0 ? " ib" : "") });
      prev = nid;
    });
    cy.add(els);
    cy.layout({ name: "breadthfirst", animate: false, directed: true,
                spacingFactor: 1.4, padding: 40 }).run();
  }

  /* ---------- matrix / ports tables ------------------------------------------ */

  function renderMatrix(payload) {
    var box = $("cops-topo-matrix");
    if (!box) return;
    if (!payload || !payload.switches || !payload.switches.length) {
      box.innerHTML = '<div class="cops-topo-empty">No connectivity data.</div>';
      return;
    }
    var html = '<table class="cops-topo-table"><thead><tr><th>Switch \\ Group</th>';
    payload.groups.forEach(function (g) { html += "<th>" + esc(g) + "</th>"; });
    html += "</tr></thead><tbody>";
    payload.switches.forEach(function (sw) {
      html += "<tr><td class='cops-topo-td-sw' data-sw='" + esc(sw.key) + "'>" +
              esc(sw.name) + "</td>";
      sw.cells.forEach(function (c) {
        var cls = c.count ? "cops-topo-cell hit" : "cops-topo-cell";
        html += "<td class='" + cls + "' data-sw='" + esc(sw.key) + "'>" +
                (c.count || "") + "</td>";
      });
      html += "</tr>";
    });
    box.innerHTML = html + "</tbody></table>";
    box.querySelectorAll("td.cops-topo-cell.hit, td.cops-topo-td-sw")
      .forEach(function (td) {
        td.addEventListener("click", function () {
          setMode("switch"); focusSwitch(td.getAttribute("data-sw"));
        });
      });
  }

  function renderPorts(payload) {
    var box = $("cops-topo-ports");
    if (!box) return;
    if (!payload || !payload.length) {
      box.innerHTML = '<div class="cops-topo-empty">No port rows.</div>';
      return;
    }
    var html = '<table class="cops-topo-table"><thead><tr>' +
      "<th>Switch</th><th>Port</th><th>Host</th><th>NIC</th>" +
      "<th>Evidence</th><th>State</th><th>Flags</th></tr></thead><tbody>";
    payload.forEach(function (r) {
      var flags = [];
      if (r.conflicting) flags.push("conflict");
      if (r.stale) flags.push("stale");
      html += "<tr class='" + flags.join(" ") + "'><td>" + esc(r.switch) +
        "</td><td>" + esc(r.port) + "</td><td>" + esc(r.host) +
        "</td><td>" + esc(r.nic) + "</td><td>" + esc(r.evidence) +
        "</td><td>" + esc(r.state) + "</td><td>" + esc(flags.join(" ")) +
        "</td></tr>";
    });
    box.innerHTML = html + "</tbody></table>";
  }

  /* ---------- inspector -------------------------------------------------------- */

  function inspect(html) {
    var el = $("cops-topo-inspector");
    if (el) el.innerHTML = html;
  }
  function flagPills(l) {
    var p = [];
    if (l.verified) p.push("verified");
    if (l.inferred) p.push("inferred");
    if (l.corroborated) p.push("corroborated");
    if (l.conflicting) p.push("CONFLICT");
    if (l.stale) p.push("stale");
    if (l.state === "down") p.push("down");
    return p.map(function (x) {
      return '<span class="cops-topo-pill cops-topo-pill-' + esc(x) + '">' +
             esc(x) + "</span>"; }).join(" ");
  }
  function inspectSwitch(sw) {
    inspect('<div class="cops-topo-insp-title">' + esc(sw.name) + "</div>" +
      '<div class="cops-topo-insp-sub">' +
        (sw.in_inventory ? "INVENTORY" : "DISCOVERED") + " · role " +
        esc(sw.role || "unknown") + " (" + esc(sw.role_source || "n/a") + ")" +
      "</div>" +
      '<div class="cops-topo-insp-kv"><span>Rack</span><b>' +
        esc(sw.rack || "—") + (sw.rack_source === "inferred" ? " (inferred)" : "") +
      "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Links</span><b>' + sw.n_links +
      "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Hosts</span><b>' + (sw.n_hosts || "—") +
      "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Evidence</span><b>' +
        esc((sw.evidence || []).join("+") || "—") + "</b></div>" +
      '<div class="cops-topo-insp-actions">' +
        '<button class="cops-btn cops-btn-sm" id="cops-topo-open-switch">' +
        "Open switch explorer</button></div>");
    var b = $("cops-topo-open-switch");
    if (b) b.onclick = function () { setMode("switch"); focusSwitch(sw.key); };
  }
  function inspectLink(l) {
    inspect('<div class="cops-topo-insp-title">' + esc(l.host) + " ⇄ " +
      esc(l.switch) + "</div>" +
      '<div class="cops-topo-insp-kv"><span>Switch port</span><b>' +
        esc(l.port || "—") + "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Node NIC</span><b>' +
        esc(l.nic || "—") + "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Speed</span><b>' +
        esc(l.speed || "—") + "</b></div>" +
      '<div class="cops-topo-insp-kv"><span>Evidence</span><b>' +
        esc((l.evidence || []).join("+")) + "</b></div>" +
      '<div class="cops-topo-insp-flags">' + flagPills(l) + "</div>");
  }
  function inspectHost(key, label) {
    inspect('<div class="cops-topo-insp-title">' + esc(label) + "</div>" +
      '<div class="cops-topo-insp-sub">host · loading detail…</div>');
    requestView("host", { key: key });
  }
  function renderHostDetail(h) {
    var rows = (h.links || []).map(function (l) {
      return '<div class="cops-topo-insp-kv"><span>' + esc(l.nic) + "</span><b>" +
             esc(l.switch) + " " + esc(l.port || "") + "</b></div>";
    }).join("");
    var ips = (h.interfaces || []).map(function (i) {
      return '<div class="cops-topo-insp-kv"><span>' + esc(i.interface) +
        "</span><b>" + esc((i.ips || []).join(", ") || i.mac || "—") +
        "</b></div>";
    }).join("");
    inspect('<div class="cops-topo-insp-title">' + esc(h.host) + "</div>" +
      '<div class="cops-topo-insp-sub">' + esc(h.group || "host") + " · " +
      esc(h.rack || "") + (h.stale ? " · STALE" : "") + "</div>" +
      '<div class="cops-topo-insp-sec">Links</div>' +
      (rows || '<div class="cops-topo-insp-sub">none</div>') +
      '<div class="cops-topo-insp-sec">Interfaces</div>' +
      (ips || '<div class="cops-topo-insp-sub">no interface detail</div>'));
  }

  /* ---------- minimap ------------------------------------------------------------ */

  function minimapDraw() {
    var mm = $("cops-topo-minimap"), cy = state.cy;
    if (!mm || !cy || !mm.offsetParent) return;
    var ctx = mm.getContext("2d");
    var w = mm.width = mm.offsetWidth, h = mm.height = mm.offsetHeight;
    ctx.clearRect(0, 0, w, h);
    var bb = cy.elements().boundingBox();
    if (!isFinite(bb.w) || !bb.w) return;
    var s = Math.min(w / (bb.w + 40), h / (bb.h + 40));
    var ox = (w - bb.w * s) / 2 - bb.x1 * s, oy = (h - bb.h * s) / 2 - bb.y1 * s;
    cy.edges().forEach(function (e) {
      var p = e.source().position(), q = e.target().position();
      ctx.strokeStyle = pal().border2; ctx.globalAlpha = 0.55;
      ctx.lineWidth = 1;
      ctx.beginPath(); ctx.moveTo(p.x * s + ox, p.y * s + oy);
      ctx.lineTo(q.x * s + ox, q.y * s + oy); ctx.stroke();
    });
    ctx.globalAlpha = 1;
    cy.nodes().forEach(function (n) {
      var p = n.position();
      ctx.fillStyle = n.data("kind") === "switch" ? pal().accent
        : n.data("kind") === "rack" ? pal().border3
        : n.data("kind") === "fabric" ? pal().ib : pal().dim;
      ctx.beginPath(); ctx.arc(p.x * s + ox, p.y * s + oy, 2.4, 0, 7);
      ctx.fill();
    });
    var ext = cy.extent();
    ctx.strokeStyle = pal().warn; ctx.lineWidth = 1;
    ctx.strokeRect(ext.x1 * s + ox, ext.y1 * s + oy,
                   (ext.x2 - ext.x1) * s, (ext.y2 - ext.y1) * s);
    mm._scale = s; mm._ox = ox; mm._oy = oy;
  }
  function minimapJump(ev) {
    var mm = $("cops-topo-minimap"), cy = state.cy;
    if (!mm || !cy || !mm._scale) return;
    var r = mm.getBoundingClientRect();
    var x = (ev.clientX - r.left - mm._ox) / mm._scale;
    var y = (ev.clientY - r.top - mm._oy) / mm._scale;
    cy.center({ x: x, y: y }); minimapDraw();
  }

  /* ---------- focus / filters ---------------------------------------------------- */

  function applyFocus(node) {
    var cy = state.cy; if (!cy) return;
    cy.elements().removeClass("dim hilite");
    /* a node carried over from a previous render is detached — treating it
     * as live focus would dim the entire rebuilt graph */
    if (!node || (typeof node.removed === "function" && node.removed()) ||
        node.cy() !== cy) return;
    var nb = node.closedNeighborhood();
    cy.elements().difference(nb).addClass("dim");
    nb.addClass("hilite");
  }
  function applyFilters() {
    /* Filter dimming uses .dimf so it composes with focus .dim instead of
     * clobbering it — a focused neighborhood stays lit only when it also
     * passes the active fabric/group filters. */
    var cy = state.cy; if (!cy) return;
    cy.elements().removeClass("dimf");
    if (state.fabric)
      cy.elements().forEach(function (el) {
        if (el.data("kind") === "fabric") return;
        var fabs = el.data("fabs");
        if (fabs && fabs.length) {
          if (fabs.indexOf(state.fabric) < 0) el.addClass("dimf");
        } else {
          var fab = el.data("fab");
          if (fab && fab !== state.fabric) el.addClass("dimf");
        }
      });
    if (state.group)
      cy.nodes().forEach(function (n) {
        var g = n.data("group");
        if (g && g !== state.group) n.addClass("dimf");
      });
  }

  /* ---------- view plumbing -------------------------------------------------------- */

  function requestView(view, extra) {
    var req = Object.assign({ view: view, nonce: nextNonce() }, extra || {});
    state.lastNonce = req.nonce;
    send("net_topo_view", req);
  }
  function setMode(mode) {
    state.mode = mode;
    var sel = $("cops-topo-mode");
    if (sel && sel.value !== mode) sel.value = mode;
    prefsSave();
    render();
  }

  function focusSwitch(key) {
    state.currentSwitch = key;
    if (!state.cy) return;
    if (!state.expanded[key]) { requestView("switch", { key: key }); return; }
    render();
    var n = state.cy.$id("sw:" + key);
    if (n.length) { state.cy.center(n); applyFocus(n); }
  }

  function showPane(which) {
    [["cops-topo-canvas", "canvas"], ["cops-topo-matrix", "matrix"],
     ["cops-topo-ports", "ports"]].forEach(function (p) {
      var el = $(p[0]); if (!el) return;
      el.hidden = p[1] !== which;
    });
    var mm = $("cops-topo-minimap");
    if (mm) mm.style.display = which === "canvas" ? "" : "none";
    var pb = $("cops-topo-pathbar");
    if (pb) pb.hidden = state.mode !== "path";
  }

  function render() {
    /* render runs inside Shiny message dispatch and boot timeouts — an
     * exception there never reaches window.onerror visibly, so surface it
     * in the status bar instead of dying with a blank canvas */
    try { renderInner(); }
    catch (e) {
      status("Topology render failed — " + (e && e.message || e), "error");
    }
  }

  function renderInner() {
    var canvasModes = VIEWS_WITH_CANVAS;
    if (!state.model) { status("Requesting topology…", "loading"); return; }
    var ov = state.model.overview || {};
    var stats = ov.stats || {};
    if (state.mode === "matrix") {
      showPane("matrix");
      status(stats.links + " links · " + stats.switches +
             " switches · " + stats.hosts + " hosts", "info");
      if (!state._matrix) requestView("matrix", {});
      else renderMatrix(state._matrix);
      return;
    }
    if (state.mode === "ports") {
      showPane("ports");
      status("Physical port inventory — " + stats.links + " link rows",
             "info");
      if (!state._ports) requestView("ports", {});
      else renderPorts(state._ports);
      return;
    }
    showPane("canvas");
    var cy = ensureCy();
    if (!cy) { status("Graph engine unavailable", "error"); return; }
    cy.elements().remove();
    if (!stats.links) {
      status("No peer-verified links in the current snapshot.", "empty");
      return;
    }
    if (state.mode === "path" && state.path && state.path.found) {
      buildPathView(cy, state.path);
    } else if (state.mode === "switch") {
      var key = state.currentSwitch;
      if (!key || !switchOf(key))
        key = (allSwitches()[0] || {}).key;
      var built = key ? buildSwitchView(cy, key) : false;
      if (!built) status(key ? "Loading switch…" : "No switches discovered.",
                         key ? "loading" : "empty");
    } else if (state.mode === "rack") {
      buildRackView(cy);
    } else if (state.mode === "hierarchy") {
      buildHierarchy(cy);
    } else {
      buildOverview(cy);
    }
    cy.resize();
    if (state.mode === "overview" || state.mode === "rack")
      cy.fit(cy.elements(), 40);
    applyFilters();
    var extra = [];
    if (stats.conflicting) extra.push(stats.conflicting + " conflicting");
    if (stats.stale) extra.push(stats.stale + " stale");
    if (stats.inferred) extra.push(stats.inferred + " inferred-only");
    if (ov.inventory_only_count)
      extra.push(ov.inventory_only_count + " inventory-only switches");
    if (state.mode === "health") {
      cy.elements().addClass("dim");
      ["conflicting", "stale", "down"].forEach(function (k) {
        (state.model.health[k] || []).forEach(function (id) {
          var el = cy.$id("le:" + id);
          if (el.length) el.removeClass("dim").addClass("hilite");
        });
      });
      (state.model.health.unverified_hosts || []).forEach(function (n) {
        cy.nodes("[name='" + n.replace(/'/g, "") + "']")
          .removeClass("dim").addClass("hilite");
      });
      status("Health overlay — " + (extra.join(" · ") || "all clear"), "warn");
    } else {
      status(stats.links + " links · " + stats.switches + " switches · " +
             stats.hosts + " hosts" +
             (extra.length ? " — " + extra.join(" · ") : ""), "info");
    }
    setTimeout(minimapDraw, 30);
  }

  /* ---------- interactions ------------------------------------------------------------ */

  function bindCyEvents() {
    var cy = state.cy, tip = $("cops-topo-tip");
    cy.on("tap", "node", function (ev) {
      var n = ev.target, k = n.data("kind");
      if (k === "switch") {
        inspectSwitch(n.data("sw") || switchOf(n.data("key")) || n.data());
        applyFocus(n);
        /* rack view drills in place — fetch the star so it expands under
         * the tapped switch instead of forcing a mode change */
        var sk = n.data("key");
        if (state.mode === "rack" && sk && !state.expanded[sk])
          requestView("switch", { key: sk });
      } else if (k === "more") {
        /* "+N more" chips expand the group fully (payload members are
         * already fetched — the cap is display-only) */
        state.groupExpandAll[n.data("swkey") + "|" + n.data("group")] = true;
        render();
      } else if (k === "group") {
        var gkey = n.data("swkey") + "|" + n.data("group");
        state.expandedGroups[gkey] = !state.expandedGroups[gkey];
        render();
      } else if (k === "host") {
        applyFocus(n);
        inspectHost(n.data("key"), n.data("name"));
      } else if (k === "rack") {
        applyFocus(n);
      } else {
        applyFocus(null);
      }
    });
    cy.on("tap", "edge", function (ev) {
      var l = ev.target.data("link");
      if (l) { inspectLink(l); applyFocus(ev.target); }
    });
    cy.on("tap", function (ev) {
      if (ev.target === cy) applyFocus(null);
    });
    cy.on("mouseover", "edge", function (ev) {
      var l = ev.target.data("link"); if (!l || !tip) return;
      tip.innerHTML = "<b>" + esc(l.host) + " " + esc(l.nic) + "</b> → " +
        esc(l.switch) + " " + esc(l.port || "") +
        '<br><span class="cops-topo-tip-ev">' +
        esc((l.evidence || []).join("+")) +
        (l.stale ? " · stale" : "") + (l.conflicting ? " · CONFLICT" : "") +
        "</span>";
      tip.hidden = false;
    });
    cy.on("mousemove", "edge", function (ev) {
      if (!tip) return;
      var r = $("cops-topo-canvas-wrap").getBoundingClientRect();
      tip.style.left = (ev.renderedPosition.x + 12) + "px";
      tip.style.top = (ev.renderedPosition.y + 12) + "px";
    });
    cy.on("mouseout", "edge", function () { if (tip) tip.hidden = true; });
    cy.on("zoom pan resize", function () {
      clearTimeout(state._mmt); state._mmt = setTimeout(minimapDraw, 120);
    });
    cy.on("add remove", function () {
      clearTimeout(state._mmt); state._mmt = setTimeout(minimapDraw, 120);
    });
  }

  function bindToolbar() {
    var on = function (id, fn) {
      var el = $(id); if (el) el.addEventListener("click", fn);
    };
    var modeSel = $("cops-topo-mode");
    if (modeSel) modeSel.addEventListener("change", function () {
      setMode(modeSel.value);
    });
    var fabSel = $("cops-topo-fabric-filter");
    if (fabSel) fabSel.addEventListener("change", function () {
      state.fabric = fabSel.value; prefsSave(); applyFilters();
    });
    var grpSel = $("cops-topo-group-filter");
    if (grpSel) grpSel.addEventListener("change", function () {
      state.group = grpSel.value; prefsSave(); applyFilters();
    });
    on("cops-topo-fit", function () {
      if (state.cy) state.cy.fit(state.cy.elements(), 30);
    });
    on("cops-topo-focus-clear", function () { applyFocus(null); applyFilters(); });
    on("cops-topo-fullscreen", function () {
      var w = $("cops-topo-canvas-wrap");
      if (!w) return;
      if (document.fullscreenElement) document.exitFullscreen();
      else if (w.requestFullscreen) w.requestFullscreen();
    });
    on("cops-topo-export-view", function () {
      var cy = state.cy;
      if (cy && !$("cops-topo-canvas").hidden) {
        var a = document.createElement("a");
        a.href = cy.png({ full: true, scale: 2, bg: pal().bg2 });
        a.download = "cops-topology-view.png"; a.click();
      }
      var blob = new Blob([JSON.stringify({
        mode: state.mode, fingerprint: state.fingerprint,
        filters: { fabric: state.fabric, group: state.group },
        overview: state.model && state.model.overview }, null, 2)],
        { type: "application/json" });
      var j = document.createElement("a");
      j.href = URL.createObjectURL(blob);
      j.download = "cops-topology-view.json"; j.click();
      setTimeout(function () { URL.revokeObjectURL(j.href); }, 2000);
    });
    var go = $("cops-topo-search-go"), inp = $("cops-topo-search");
    var doSearch = function () {
      var q = inp ? inp.value.trim() : "";
      if (!q) return;
      requestView("search", { q: q });
      status("Searching “" + q + "”…", "info");
    };
    if (go) go.addEventListener("click", doSearch);
    if (inp) inp.addEventListener("keydown", function (e) {
      if (e.key === "Enter") doSearch();
    });
    var pgo = $("cops-topo-path-go");
    if (pgo) pgo.addEventListener("click", function () {
      var a = $("cops-topo-path-a"), b = $("cops-topo-path-b");
      if (!a || !b || !a.value.trim() || !b.value.trim()) return;
      requestView("path", { a: a.value.trim(), b: b.value.trim() });
      var st = $("cops-topo-path-status");
      if (st) st.textContent = "Tracing…";
    });
    var mm = $("cops-topo-minimap");
    if (mm) mm.addEventListener("click", minimapJump);
    /* rack selector for the rack view */
    var bar = document.querySelector(".cops-topo-toolbar-actions");
    if (bar && !$("cops-topo-rack-select")) {
      var lab = document.createElement("label");
      lab.className = "cops-topo-field cops-topo-rack-field";
      lab.innerHTML = '<span class="cops-topo-field-label">Rack</span>';
      var sel = document.createElement("select");
      sel.id = "cops-topo-rack-select"; sel.className = "cops-topo-select";
      lab.appendChild(sel); bar.parentNode.insertBefore(lab, bar);
      sel.addEventListener("change", function () {
        state.rack = sel.value; render();
      });
    }
    populateFilters();
  }

  function populateFilters() {
    var fabSel = $("cops-topo-fabric-filter"), grpSel = $("cops-topo-group-filter"),
        rackSel = $("cops-topo-rack-select");
    if (fabSel) {
      if (fabSel.options.length <= 1)
        fabrics().forEach(function (f) {
          if (!f.link_count) return;
          var o = document.createElement("option");
          o.value = f.kind; o.textContent = f.name; fabSel.appendChild(o);
        });
      /* after a shell re-render the fresh select resets visually while
       * state.fabric still applies — keep the control in sync; a persisted
       * fabric absent from this model must be dropped, else dimming it
       * would blank every element */
      if (state.fabric &&
          ![].some.call(fabSel.options, function (o) {
            return o.value === state.fabric; }))
        state.fabric = "";
      else if (state.fabric && fabSel.value !== state.fabric)
        fabSel.value = state.fabric;
    }
    if (grpSel) {
      /* the overview payload carries every group label — rebuilt whenever
       * the option set changes, preserving the active selection */
      var groups = (state.model && state.model.overview.groups) || [];
      var cur = grpSel.value || state.group || "";
      if (state.group && groups.indexOf(state.group) < 0)
        state.group = "";
      var same = grpSel.options.length === groups.length + 1 &&
        groups.every(function (g, i) {
          return grpSel.options[i + 1].value === g; });
      if (!same) {
        grpSel.innerHTML = "";
        var all = document.createElement("option");
        all.value = ""; all.textContent = "All groups";
        grpSel.appendChild(all);
        groups.forEach(function (g) {
          var o = document.createElement("option");
          o.value = g; o.textContent = g; grpSel.appendChild(o);
        });
        grpSel.value = groups.indexOf(cur) >= 0 ? cur : "";
      }
    }
    if (rackSel && rackSel.options.length !== racks().length + 1) {
      rackSel.innerHTML = "";
      racks().forEach(function (r) {
        var o = document.createElement("option");
        o.value = r.name; o.textContent = r.name; rackSel.appendChild(o);
      });
      if (state.rack) rackSel.value = state.rack;
    }
    var leg = $("cops-topo-legend");
    if (leg && !leg._built) {
      leg._built = true;
      leg.innerHTML =
        '<span class="cops-topo-leg"><i class="sw verified"></i>verified</span>' +
        '<span class="cops-topo-leg"><i class="sw inferred"></i>inferred</span>' +
        '<span class="cops-topo-leg"><i class="sw stale"></i>stale</span>' +
        '<span class="cops-topo-leg"><i class="sw conflict"></i>conflicting</span>' +
        '<span class="cops-topo-leg"><i class="sw ib"></i>infiniband</span>' +
        '<span class="cops-topo-leg"><i class="nd disc"></i>discovered</span>' +
        '<span class="cops-topo-leg"><i class="nd inv"></i>in inventory</span>';
    }
  }

  /* ---------- message plumbing -------------------------------------------------------- */

  function onModel(m) {
    if (!m) { status("Topology unavailable — permission or no model.", "error"); return; }
    var prevFp = state.fingerprint;
    if (state.fingerprint && m.fingerprint &&
        m.fingerprint !== state.fingerprint) {
      /* snapshot moved — every cached view payload is stale */
      state.expanded = {}; state.expandedGroups = {};
      state.groupExpandAll = {};
      state._matrix = null; state._ports = null; state.path = null;
    }
    state.model = deepArr(m);
    if (state.model.health)
      /* health lists share names with per-link booleans — handled
       * explicitly outside the ARR_FIELDS whitelist */
      ["conflicting", "stale", "down", "unverified_hosts"].forEach(
        function (k) { state.model.health[k] = arr(state.model.health[k]); });
    state.fingerprint = m.fingerprint || "";
    populateFilters();
    if (!state._booted) {
      state._booted = true;
      var p = prefsLoad();
      if (p.mode && COPS_TOPO_MODES[p.mode]) setModeQuiet(p.mode);
      if (p.fabric) state.fabric = p.fabric;
      if (p.group) state.group = p.group;
    }
    /* identical content on an already-painted canvas — keep the user's
     * focus/zoom/expansion instead of tearing down and rebuilding */
    if (!(prevFp && prevFp === state.fingerprint && cy &&
          cy.elements().length))
      render();
  }
  var COPS_TOPO_MODES = { overview: 1, hierarchy: 1, rack: 1, switch: 1,
                         matrix: 1, ports: 1, path: 1, health: 1 };
  function setModeQuiet(m) { state.mode = m; var s = $("cops-topo-mode");
    if (s) s.value = m; }

  function onView(msg) {
    if (!msg || (msg.nonce && msg.nonce !== state.lastNonce &&
                 msg.view !== "host" && msg.view !== "search")) return;
    if (msg.fingerprint && state.fingerprint &&
        msg.fingerprint !== state.fingerprint) return;   // stale reply
    var v = msg.view, p = deepArr(msg.payload);
    if ((v === "switch" || v === "path") && !p)
      status(v === "switch" ? "Switch data unavailable."
                            : "No path data for those endpoints.", "warn");
    if (v === "switch" && p) {
      state.expanded[p.switch.key] = p;
      state.currentSwitch = p.switch.key;
      state.expandedGroups[p.switch.key + "|" +
        ((p.groups || [])[0] || {}).name] = true;
      render();
      if (state._wantHost && state.cy) {
        var hit = state.cy.nodes("[key='" + state._wantHost + "']");
        if (hit.length) { state.cy.center(hit); applyFocus(hit); }
        state._wantHost = null;
      }
    } else if (v === "matrix") { state._matrix = p; if (state.mode === "matrix") render(); }
    else if (v === "ports") { state._ports = p; if (state.mode === "ports") render(); }
    else if (v === "health") { /* model.health already refreshed */ }
    else if (v === "path") {
      state.path = p;
      var st = $("cops-topo-path-status");
      if (st) st.textContent = p && p.found
        ? "Found — " + (p.hops || []).length + " hop(s)"
        : "No verified path between those endpoints.";
      if (state.mode === "path") render();
    } else if (v === "host" && p) {
      state.hostDetail[p.host] = p;
      renderHostDetail(p);
    } else if (v === "search" && p) {
      showSearchResults(p);
    }
  }

  function showSearchResults(p) {
    var hits = [];
    (p.switches || []).forEach(function (s) {
      hits.push({ t: "sw", label: s.name + " — switch" +
        (s.in_inventory ? "" : " · discovered"), key: s.key });
    });
    (p.hosts || []).forEach(function (h) {
      hits.push({ t: "h", label: h.name + " — host · " +
        (h.group || "") + " · " + (h.rack || ""), key: h.key,
        switches: h.switches });
    });
    (p.racks || []).forEach(function (r) {
      hits.push({ t: "r", label: r + " — rack", key: r });
    });
    if (!hits.length) { status("No topology match.", "empty"); return; }
    var first = hits[0];
    if (first.t === "sw") { setMode("switch"); focusSwitch(first.key); }
    else if (first.t === "h") {
      var swk = (first.switches || [])[0];
      if (swk) {
        state.expandedGroups = {};
        if (first.group) state.expandedGroups[swk + "|" + first.group] = true;
        state.currentSwitch = swk;
        state._wantHost = first.key;
        setMode("switch");
        if (!state.expanded[swk]) requestView("switch", { key: swk });
        else {
          render();
          var hit = state.cy && state.cy.nodes("[key='" + first.key + "']");
          if (hit && hit.length) { state.cy.center(hit); applyFocus(hit); }
          state._wantHost = null;
        }
      }
    } else if (first.t === "r") {
      state.rack = first.key; setMode("rack");
    }
    status(hits.length + " match(es) — opened " + first.label, "info");
  }

  function bindMessages() {
    if (HANDLERS_BOUND || !window.Shiny || !Shiny.addCustomMessageHandler)
      return;
    HANDLERS_BOUND = true;
    Shiny.addCustomMessageHandler("cops:topo-model", onModel);
    Shiny.addCustomMessageHandler("cops:topo-view", onView);
    /* canvas colors live outside CSS — rebuild the stylesheet when the
     * app theme flips (same data-theme contract docs.js observes) */
    new MutationObserver(function (ms) {
      for (var i = 0; i < ms.length; i++)
        if (ms[i].attributeName === "data-theme") { themeRefresh(); break; }
    }).observe(document.documentElement,
               { attributes: true, attributeFilter: ["data-theme"] });
    document.addEventListener("fullscreenchange", function () {
      setTimeout(function () { if (state.cy) { state.cy.resize();
        state.cy.fit(30); } }, 120);
    });
  }

  /* ---------- boot ------------------------------------------------------------------------ */

  var tries = 0;
  function boot() {
    var root = $("cops-topo");
    if (!root || !window.cytoscape || !window.Shiny ||
        !Shiny.addCustomMessageHandler) {
      if (tries++ < 80) setTimeout(boot, 250);
      return;
    }
    bindMessages();
    if (!root._topoBound) {
      root._topoBound = true;
      bindToolbar();
      var p = prefsLoad();
      var wantMode = state.mode || p.mode;
      if (wantMode) { var s = $("cops-topo-mode"); if (s) s.value = wantMode;
        state.mode = wantMode; }
      if (p.fabric) state.fabric = p.fabric;
      if (p.group) state.group = p.group;
    }
    ensureCy();
    /* output$network_fabric is a renderUI bound to network_model(): every
     * collection cycle replaces this whole DOM subtree.  state.model
     * survives in the closure — re-render it onto the fresh canvas
     * immediately so a wipe is a flicker instead of a blank
     * "Requesting topology…" window while the push round-trips. */
    if (state.model) render();
    send("net_topo_request", { nonce: nextNonce(), t: Date.now() });
  }

  /* Re-request when the tab re-renders the shell (Shiny replaces DOM). */
  var mo = new MutationObserver(function () {
    var root = $("cops-topo");
    if (root && !root._topoBound) setTimeout(boot, 60);
    else if (root && state.cy && state.cy.container() !==
             $("cops-topo-canvas")) setTimeout(boot, 60);
  });
  mo.observe(document.documentElement, { childList: true, subtree: true });

  if (document.readyState === "loading")
    document.addEventListener("DOMContentLoaded", boot);
  else boot();
})();
