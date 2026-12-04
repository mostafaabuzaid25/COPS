/* COPS topology explorer — hierarchical Cytoscape frontend over the
 * normalized graph layer (R/network_topo_graph.R).  Data arrives over two
 * Shiny custom-message channels:
 *
 *   cops:topo-model  {fingerprint, generated_at, overview, health}
 *   cops:topo-view   {fingerprint, nonce, view, key, payload}
 *
 * The model carries aggregates only (fabrics/racks/switches — no per-host
 * rows); host-level detail is lazy-loaded per switch on expansion.  View
 * payloads (switch/matrix/ports/path/health/host/search) are requested via
 * input$net_topo_view with a nonce so stale replies can be discarded.
 */
(function () {
  "use strict";

  // -- evidence / fabric metadata: redundant encodings (dash + glyph + text)
  // so status never rides on color alone.
  var EVIDENCE_KIND = {
    lldp:        { fabric: "ethernet",    label: "LLDP" },
    snmp_fdb:    { fabric: "ethernet",    label: "SNMP FDB" },
    arp_gateway: { fabric: "ethernet",    label: "ARP" },
    ib_sm:       { fabric: "infiniband",  label: "IB SM" }
  };
  var FABRIC_LABEL = {
    ethernet: "Ethernet", infiniband: "InfiniBand", other: "Other fabric"
  };
  var MAX_EXPANDED_SWITCHES = 40;   // client-side progressive-disclosure cap
  var MAX_GROUP_MEMBERS = 80;       // per-group visible host cap (+ overflow node)
  var PREFS_KEY = "cops-topo-prefs-v1";

  var S = {
    cy: null,
    fingerprint: null,          // fingerprint of the rendered model
    model: null,                // last cops:topo-model payload
    switches: {},               // key -> cops_topo_switch payload (expanded)
    switchRequests: {},         // key -> nonce in flight
    hostCache: {},              // host key -> host payload
    expanded: {},               // switch key -> true
    groupOpen: {},              // "sw|group" -> true (compound expanded)
    mode: "overview",
    layoutSeq: 0,
    filters: { fabric: "", group: "", rack: "", switch: "" },
    focus: null,                // cy element id under focus highlight
    nonce: 0,
    lastViewNonce: 0,
    pathSel: { a: "", b: "" },
    portsRows: null,            // cached port rows for virtualization
    portsFilter: "",
    matrix: null,               // cached matrix payload
    positions: {},              // persisted node positions
    pendingEls: null,           // elements awaiting layout result
    worker: null,
    minimapTimer: null,
    bound: false
  };

  // ---------------------------------------------------------------- utils

  function el(id) { return document.getElementById(id); }
  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }
  function status(msg, cls) {
    var m = el("cops-topo-status-msg");
    if (m) { m.textContent = msg; m.className = "cops-topo-status-msg " + (cls || ""); }
  }
  function savePrefs() {
    try {
      localStorage.setItem(PREFS_KEY, JSON.stringify({
        mode: S.mode, filters: S.filters, expanded: Object.keys(S.expanded),
        positions: S.positions
      }));
    } catch (e) { /* storage may be unavailable */ }
  }
  function loadPrefs() {
    try {
      var p = JSON.parse(localStorage.getItem(PREFS_KEY) || "{}");
      if (p.mode) S.mode = p.mode;
      if (p.filters) S.filters = p.filters;
      (p.expanded || []).forEach(function (k) { S.expanded[k] = true; });
      S.positions = p.positions || {};
    } catch (e) { /* ignore corrupt prefs */ }
  }

  // ------------------------------------------------------------- Shiny I/O

  function requestModel() {
    if (window.Shiny && Shiny.setInputValue)
      Shiny.setInputValue("net_topo_request", { t: Date.now() }, { priority: "event" });
  }
  function requestView(view, args) {
    var nonce = ++S.nonce;
    var req = { view: view, nonce: nonce };
    if (args) for (var k in args) req[k] = args[k];
    if (window.Shiny && Shiny.setInputValue)
      Shiny.setInputValue("net_topo_view", req, { priority: "event" });
    return nonce;
  }

  if (window.Shiny && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler("cops:topo-model", function (msg) {
      if (msg === null) {            // not authorized for nodes:view
        status("Topology requires view permission", "is-error");
        return;
      }
      var fresh = !S.fingerprint || msg.fingerprint !== S.fingerprint;
      S.model = msg;
      S.fingerprint = msg.fingerprint;
      if (fresh) {
        // drop caches that may no longer match the new graph
        S.switches = {}; S.hostCache = {}; S.matrix = null; S.portsRows = null;
        for (var k in S.expanded) requestSwitch(k);
        rebuild();
      } else {
        applyHealth();
      }
      var st = (msg.overview && msg.overview.stats) || {};
      status(sprintfStats(st, msg.overview), (st.stale || 0) > 0 ? "is-warn" : "");
    });
    Shiny.addCustomMessageHandler("cops:topo-view", function (msg) {
      if (!msg || msg.nonce === undefined) return;
      if (msg.fingerprint && S.fingerprint && msg.fingerprint !== S.fingerprint)
        return;                       // stale fingerprint — discard
      var v = msg.view;
      if (v === "switch") {
        if (msg.key && msg.payload) {
          S.switches[msg.key] = msg.payload;
          delete S.switchRequests[msg.key];
          addExpandedElements(msg.key);
        }
      } else if (v === "matrix") { S.matrix = msg.payload; renderMatrix(); }
      else if (v === "ports") { S.portsRows = (msg.payload && msg.payload.rows) || []; renderPorts(); }
      else if (v === "path") { renderPathResult(msg.payload); }
      else if (v === "host") {
        if (msg.payload && msg.payload.host) S.hostCache[msg.key] = msg.payload;
        renderInspector(msg.payload, "host");
      }
      else if (v === "search") { renderSearchResults(msg.payload); }
      else if (v === "health") {
        if (S.model) S.model.health = msg.payload;
        applyHealth();
      }
    });
  }

  function sprintfStats(st, ov) {
    var bits = [];
    bits.push((st.links || 0) + " links");
    bits.push((st.verified || 0) + " verified");
    bits.push((st.hosts || 0) + " hosts");
    bits.push((st.switches || 0) + " switches");
    if (ov && ov.inventory_only_count)
      bits.push(ov.inventory_only_count + " inventory-only");
    if (st.inferred) bits.push(st.inferred + " inferred");
    if (st.stale) bits.push(st.stale + " stale");
    if (st.down) bits.push(st.down + " down");
    if (st.conflicting) bits.push(st.conflicting + " conflicting");
    return bits.join(" · ");
  }

  // ------------------------------------------------------ switch expansion

  function requestSwitch(key) {
    if (S.switches[key] || S.switchRequests[key]) return;
    S.switchRequests[key] = requestView("switch", { key: key });
  }

  function expandSwitch(key) {
    if (S.expanded[key]) return;
    if (Object.keys(S.expanded).length >= MAX_EXPANDED_SWITCHES) {
      status("Expansion limit reached (" + MAX_EXPANDED_SWITCHES +
             " switches) — filter or collapse to continue", "is-warn");
      return;
    }
    S.expanded[key] = true;
    if (S.switches[key]) addExpandedElements(key); else requestSwitch(key);
    savePrefs();
  }
  function collapseSwitch(key) {
    delete S.expanded[key];
    if (S.cy) {
      S.cy.elements("[id^='g:" + key + "|'], [id^='h:" + key + "|'], [id^='el:" + key + "|']").remove();
    }
    savePrefs();
  }

  // ------------------------------------------------------- element factory

  function rackId(name) { return "r:" + name; }
  function swId(key) { return "sw:" + key; }
  function grpId(swkey, grp) { return "g:" + swkey + "|" + grp; }
  function hostId(swkey, linkId) { return "h:" + swkey + "|" + linkId; }

  function edgeEvidenceClasses(link) {
    var cls = [];
    if (link.conflicting) cls.push("ev-conflict");
    else if (link.stale) cls.push("ev-stale");
    else if (link.verified) cls.push("ev-verified");
    else cls.push("ev-inferred");
    if (link.state === "down") cls.push("ev-down");
    var kinds = link.evidence || [];
    var ib = kinds.indexOf("ib_sm") >= 0;
    cls.push(ib ? "fab-infiniband" : "fab-ethernet");
    return cls.join(" ");
  }

  function switchNode(sw, rackName) {
    return {
      group: "nodes",
      data: {
        id: swId(sw.key), parent: rackId(rackName || sw.rack || "Unplaced"),
        label: sw.name, kind: "switch",
        sublabel: (sw.n_links || 0) + " links · " +
          (sw.in_inventory ? "managed" : "discovered") +
          (sw.role ? " · " + sw.role : ""),
        managed: !!sw.in_inventory,
        role: sw.role || "", roleSource: sw.role_source || "",
        state: sw.state || "", swkey: sw.key
      },
      classes: sw.in_inventory ? "managed" : "discovered"
    };
  }

  function fabricKindsForSwitch(sw) {
    var kinds = sw.evidence || [];
    var ib = kinds.indexOf("ib_sm") >= 0;
    var eth = kinds.some(function (k) { return (EVIDENCE_KIND[k] || {}).fabric === "ethernet"; });
    var out = [];
    if (eth || !ib) out.push("ethernet");
    if (ib) out.push("infiniband");
    return out;
  }

  // Build the aggregate (never-per-host) element set for graph modes.
  function buildOverviewEls() {
    var ov = S.model && S.model.overview;
    var els = [];
    if (!ov || !ov.racks) return els;
    var fabKinds = {};
    (ov.fabrics || []).forEach(function (f) { if (f.link_count > 0) fabKinds[f.kind] = f; });
    var racks = ov.racks.filter(function (r) {
      return !S.filters.rack || r.name === S.filters.rack;
    });
    var onlySwitch = S.mode === "switch" ? S.filters["switch"] : "";
    racks.forEach(function (r) {
      var shown = r.switches.filter(function (sw) {
        if (onlySwitch && sw.key !== onlySwitch) return false;
        var kinds = fabricKindsForSwitch(sw);
        return !S.filters.fabric || kinds.indexOf(S.filters.fabric) >= 0;
      });
      if (!shown.length) return;
      els.push({ group: "nodes",
        data: { id: rackId(r.name), label: r.name,
                sublabel: r.switch_count + " switches · " + r.host_count + " hosts" +
                  (r.inferred ? " · rack inferred" : ""),
                kind: "rack", rack: r.name },
        classes: "compound-rack" + (r.inferred ? " inferred" : "") });
      shown.forEach(function (sw) {
        els.push(switchNode(sw, r.name));
        if (onlySwitch) { S.expanded[sw.key] = true; requestSwitch(sw.key); return; }
        fabricKindsForSwitch(sw).forEach(function (kind) {
          fabKinds[kind] = true;
          els.push({ group: "edges",
            data: { id: "ef:" + kind + ":" + sw.key,
                    source: "f:" + kind, target: swId(sw.key),
                    kind: "fabric-edge", fabKind: kind },
            classes: "fab-" + kind + " agg" });
        });
      });
    });
    Object.keys(fabKinds).forEach(function (kind) {
      var f = fabKinds[kind];
      els.push({ group: "nodes",
        data: { id: "f:" + kind, kind: "fabric",
                label: f.name || FABRIC_LABEL[kind] || kind,
                sublabel: f.link_count + " links · " + f.switch_count + " switches" },
        classes: "fabric-node fab-" + kind });
    });
    return els;
  }

  // Elements added when a switch expands: per-group compounds + host leaves.
  function expandedEls(key) {
    var sw = S.switches[key];
    var els = [];
    if (!sw || !sw.groups) return els;
    var rack = (sw["switch"] && sw["switch"].rack) || "Unplaced";
    sw.groups.forEach(function (grp) {
      if (S.filters.group && grp.name !== S.filters.group) return;
      var members = grp.members || [];
      var shown = members.slice(0, MAX_GROUP_MEMBERS);
      var gid = grpId(key, grp.name);
      els.push({ group: "nodes",
        data: { id: gid, parent: rackId(rack),
                label: grp.name + " ×" + (grp.count || members.length),
                kind: "group", swkey: key, grp: grp.name },
        classes: "compound-group" });
      shown.forEach(function (m) {
        els.push({ group: "nodes",
          data: { id: hostId(key, m.id), parent: gid,
                  label: m.host + ":" + m.nic, kind: "host",
                  host: m.host, hostKey: m.host, nic: m.nic,
                  swkey: key },
          classes: m.stale ? "host stale" : "host" });
        els.push({ group: "edges",
          data: { id: "el:" + key + "|" + m.id,
                  source: hostId(key, m.id), target: swId(key),
                  label: m.port || "", kind: "link", linkId: m.id,
                  evidence: (m.evidence || []).map(function (k) {
                    return (EVIDENCE_KIND[k] || {}).label || k; }).join(", ") ||
                    "unverified",
                  speed: m.speed, port: m.port, ports: m.ports },
          classes: edgeEvidenceClasses(m) });
      });
      var remaining = (grp.count || members.length) - shown.length;
      if (remaining > 0) {
        els.push({ group: "nodes",
          data: { id: gid + ":more", parent: gid,
                  label: "+" + remaining + " more",
                  kind: "overflow" },
          classes: "overflow" });
      }
    });
    return els;
  }

  function addExpandedElements(key) {
    if (!S.cy) return;
    var els = expandedEls(key);
    if (!els.length) return;
    // ensure the parent rack compound exists
    var sw = S.switches[key];
    var rack = (sw["switch"] && sw["switch"].rack) || "Unplaced";
    if (!S.cy.getElementById(rackId(rack)).length)
      S.cy.add({ group: "nodes", data: { id: rackId(rack), label: rack,
                                         kind: "rack", rack: rack },
                 classes: "compound-rack" });
    S.cy.batch(function () { S.cy.add(els); });
    relayout();
    applyHealth();
  }

  // ------------------------------------------------------------- layout

  /* Deterministic layered packer — runs in a Web Worker when available,
   * otherwise synchronously.  Pure function over a tree spec so results are
   * stable across rebuilds (same input → same coordinates). */
  var LAYOUT_SRC = function layoutSpec(roots, opts) {
    var NW = opts.nodeW || 180, NH = opts.nodeH || 64;
    var PAD = opts.pad || 18, GAP = opts.gap || 22, TIER_GAP = opts.tierGap || 160;

    function measure(n) {
      if (!n.children || !n.children.length) { n.w = NW; n.h = NH; return n; }
      var cw = 0, ch = 0;
      var cols = Math.ceil(Math.sqrt(n.children.length));
      var rows = Math.ceil(n.children.length / cols);
      var colW = new Array(cols).fill(0), rowH = new Array(rows).fill(0);
      n.children.forEach(function (c, i) {
        measure(c);
        var col = i % cols, row = Math.floor(i / cols);
        colW[col] = Math.max(colW[col], c.w);
        rowH[row] = Math.max(rowH[row], c.h);
      });
      cw = colW.reduce(function (a, b) { return a + b; }, 0) + GAP * (cols - 1);
      ch = rowH.reduce(function (a, b) { return a + b; }, 0) + GAP * (rows - 1);
      n.cols = cols; n.colW = colW; n.rowH = rowH;
      n.w = cw + PAD * 2; n.h = ch + PAD * 2 + 22;   // +22 label strip
      return n;
    }
    function place(n, x, y, out) {
      n.x = x + n.w / 2; n.y = y + n.h / 2;
      out[n.id] = { x: n.x, y: n.y, w: n.w, h: n.h };
      if (!n.children || !n.children.length) return;
      var cy = y + PAD + 22;
      var row = 0, col = 0, cx = x + PAD;
      n.children.forEach(function (c) {
        var rowOff = 0;
        for (var r = 0; r < row; r++) rowOff += n.rowH[r] + GAP;
        place(c, cx, cy + rowOff, out);
        col++;
        cx += n.colW[col - 1] + GAP;
        if (col >= n.cols) { col = 0; cx = x + PAD; row++; }
      });
    }
    var out = {};
    // roots: tier-0 nodes (fabrics) down the left column; everything else in
    // a wrap row to the right — deterministic, stable, zero-force.
    var tiered = roots.some(function (r) { return r.tier !== undefined; });
    var lefts = roots.filter(function (r) { return r.tier === 0; });
    var mains = roots.filter(function (r) { return r.tier !== 0; });
    lefts.forEach(measure); mains.forEach(measure);
    var lx = 0, ly = 0;
    lefts.forEach(function (n) { place(n, 0, ly, out); ly += n.h + GAP; });
    var maxW = lefts.reduce(function (a, n) { return Math.max(a, n.w); }, 0);
    var x = lefts.length ? maxW + TIER_GAP : 0;
    var wrap = opts.wrapWidth || 3200, rowY = 0, rowH = 0;
    mains.forEach(function (n) {
      if (x + n.w > wrap + (lefts.length ? maxW + TIER_GAP : 0) && rowH > 0) {
        x = lefts.length ? maxW + TIER_GAP : 0;
        rowY += rowH + GAP * 2; rowH = 0;
      }
      place(n, x, rowY, out);
      x += n.w + GAP; rowH = Math.max(rowH, n.h);
    });
    return out;
  };

  function specFromEls(els) {
    var byId = {}, roots = [];
    els.forEach(function (e) {
      if (e.group !== "nodes") return;
      byId[e.data.id] = { id: e.data.id, children: [],
        tier: e.data.kind === "fabric" ? 0 : (e.data.kind === "host" ? 3 : 1) };
    });
    els.forEach(function (e) {
      if (e.group !== "nodes") return;
      var n = byId[e.data.id], p = e.data.parent;
      if (p && byId[p]) byId[p].children.push(n); else roots.push(n);
    });
    // deterministic child order: switches before groups before hosts, alpha
    Object.keys(byId).forEach(function (id) {
      byId[id].children.sort(function (a, b) {
        return (a.tier - b.tier) || (a.id < b.id ? -1 : 1);
      });
    });
    return roots;
  }

  function ensureWorker() {
    if (S.worker || S.worker === false) return S.worker || null;
    try {
      var src = "onmessage=function(e){var roots=e.data.roots,opts=e.data.opts;" +
        "var f=" + LAYOUT_SRC.toString() + ";postMessage(f(roots,opts));};";
      S.worker = new Worker(URL.createObjectURL(new Blob([src],
        { type: "application/javascript" })));
    } catch (e) { S.worker = false; return null; }
    return S.worker;
  }

  function relayout() {
    if (!S.cy) return;
    var spec = specFromEls(S.cy.elements().jsons());
    var w = ensureWorker();
    var seq = ++S.layoutSeq;
    if (w) {
      w.onmessage = function (e) {
        if (seq !== S.layoutSeq || !S.cy) return;
        applyPositions(e.data);
      };
      w.postMessage({ roots: spec, opts: {} });
    } else {
      applyPositions(LAYOUT_SRC(spec, {}));
    }
  }
  function applyPositions(pos) {
    if (!S.cy) return;
    var persisted = S.positions;
    S.cy.batch(function () {
      S.cy.nodes().forEach(function (n) {
        var id = n.id();
        var p = persisted[id] || pos[id];
        if (p) n.position({ x: p.x, y: p.y });
      });
    });
    fitSoon();
  }
  var fitT = null;
  function fitSoon() {
    clearTimeout(fitT);
    fitT = setTimeout(function () { if (S.cy) S.cy.fit(undefined, 40); }, 60);
  }

  // ------------------------------------------------------------ cy setup

  function cyStyle() {
    var dark = document.documentElement.getAttribute("data-theme") !== "light";
    var fg = dark ? "#dfe7f1" : "#172638";
    return [
      { selector: "node", style: {
        "label": "data(label)", "color": fg,
        "font-size": 11, "text-wrap": "wrap", "text-max-width": "160px",
        "text-valign": "bottom", "text-margin-y": 4,
        "background-color": dark ? "#24344a" : "#ffffff",
        "border-width": 2, "border-color": dark ? "#3f5b7d" : "#7c93ad",
        "width": 36, "height": 36,
        "overlay-opacity": 0 } },
      { selector: "node[sublabel]", style: {
        "label": "data(label)", "text-wrap": "wrap",
        "text-max-width": "200px" } },
      { selector: "node.fabric-node", style: {
        "shape": "hexagon", "width": 56, "height": 56,
        "font-weight": "bold" } },
      { selector: "node.fab-ethernet", style: { "border-style": "solid" } },
      { selector: "node.fab-infiniband", style: { "border-style": "double",
        "border-width": 4 } },
      { selector: "node.discovered", style: { "border-style": "dashed" } },
      { selector: "node.managed", style: { "border-width": 3 } },
      { selector: "node.kind-host", style: {
        "width": 22, "height": 22, "font-size": 9,
        "text-max-width": "110px" } },
      { selector: "node.stale", style: { "opacity": 0.55,
        "border-style": "dotted" } },
      { selector: "node.overflow", style: { "width": 20, "height": 20,
        "font-size": 9, "shape": "round-rectangle",
        "background-color": "transparent" } },
      { selector: ":parent", style: {
        "label": "data(label)", "text-valign": "top", "text-margin-y": -6,
        "font-size": 11, "font-weight": "bold",
        "background-opacity": dark ? 0.10 : 0.06,
        "background-color": dark ? "#7c93ad" : "#3f5b7d",
        "border-width": 1, "border-style": "dashed",
        "border-color": dark ? "#3f5b7d" : "#a9bccb",
        "padding": 14, "shape": "round-rectangle" } },
      { selector: ":parent.compound-group", style: {
        "background-opacity": dark ? 0.16 : 0.10,
        "border-style": "dotted" } },
      { selector: "edge", style: {
        "width": 1.6,
        "line-color": dark ? "#5f7ea3" : "#8aa2bd",
        "target-arrow-shape": "none",
        "curve-style": "bezier",
        "label": "", "font-size": 9, "color": fg,
        "text-rotation": "autorotate", "text-margin-y": -6 } },
      { selector: "edge.ev-verified", style: { "line-style": "solid",
        "width": 2.4 } },
      { selector: "edge.ev-inferred", style: { "line-style": "dashed",
        "line-dash-pattern": [8, 6], "width": 1.4, "opacity": 0.8 } },
      { selector: "edge.ev-stale", style: { "line-style": "dotted",
        "opacity": 0.45 } },
      { selector: "edge.ev-conflict", style: {
        "line-color": dark ? "#ff7a7a" : "#c0392b", "width": 3,
        "line-style": "solid",
        "label": "⚠", "font-size": 13,
        "text-background-opacity": 0.9,
        "text-background-color": dark ? "#3a1414" : "#fdecea",
        "text-background-padding": "2px" } },
      { selector: "edge.ev-down", style: { "width": 2.6,
        "label": "✕", "font-size": 12, "line-style": "dashed" } },
      { selector: "edge.fab-infiniband", style: {
        "line-color": dark ? "#b48ce0" : "#7d3cc4" } },
      { selector: "edge.agg", style: { "curve-style": "haystack",
        "haystack-radius": 0.6, "opacity": 0.75 } },
      { selector: "edge.hover", style: { "label": "data(label)",
        "font-size": 10, "text-background-opacity": 0.85,
        "text-background-color": dark ? "#0b1017" : "#ffffff",
        "text-background-padding": "2px" } },
      { selector: ".dim", style: { "opacity": 0.12, "events": "no" } },
      { selector: ".focus-glow", style: { "overlay-color": dark ? "#8ab4f8" : "#1a56db",
        "overlay-opacity": 0.18, "overlay-padding": 8 } },
      { selector: ".search-hit", style: { "border-color": dark ? "#ffd479" : "#b7791f",
        "border-width": 4, "overlay-color": dark ? "#ffd479" : "#b7791f",
        "overlay-opacity": 0.12, "overlay-padding": 10 } },
      { selector: ".path-hop", style: { "underlay-color": dark ? "#5fd0a5" : "#0e8a5f",
        "underlay-opacity": 0.35, "underlay-padding": 10 } },
      { selector: ".health-flag", style: { "border-color": dark ? "#ff7a7a" : "#c0392b",
        "border-width": 4 } }
    ];
  }

  function initCy() {
    var c = el("cops-topo-canvas");
    if (!c || !window.cytoscape) return false;
    if (S.cy) { S.cy.destroy(); S.cy = null; }
    S.cy = cytoscape({
      container: c,
      elements: [],
      style: cyStyle(),
      wheelSensitivity: 0.25,
      minZoom: 0.05, maxZoom: 4,
      hideEdgesOnViewport: true,
      textureOnViewport: true,
      motionBlur: false,
      pixelRatio: "auto",
      boxSelectionEnabled: false
    });
    bindCyEvents();
    return true;
  }

  function bindCyEvents() {
    var cy = S.cy;

    cy.on("tap", "node", function (e) {
      var n = e.target, d = n.data();
      if (d.kind === "host") { requestView("host", { key: d.hostKey }); focusOn(n); return; }
      if (d.kind === "switch") { focusOn(n); renderInspector(switchDetail(d.swkey), "switch"); return; }
      focusOn(n);
      renderInspector(d, d.kind || "node");
    });
    cy.on("tap", "edge", function (e) {
      focusOn(e.target);
      renderInspector(e.target.data(), "link");
    });
    cy.on("tap", function (e) { if (e.target === cy) clearFocus(); });

    cy.on("dbltap dblclick", "node[kind='switch']", function (e) {
      var k = e.target.data("swkey");
      if (S.expanded[k]) collapseSwitch(k); else expandSwitch(k);
    });
    cy.on("dbltap dblclick", ":parent.compound-rack", function (e) {
      var rack = e.target.data("rack");
      var ov = S.model && S.model.overview;
      if (!ov) return;
      var r = (ov.racks || []).filter(function (x) { return x.name === rack; })[0];
      if (!r) return;
      r.switches.forEach(function (sw) { expandSwitch(sw.key); });
    });
    cy.on("cxtdbltap", "node", function (e) { e.target.unselect(); });

    // hover: reveal port/evidence labels + tooltip
    cy.on("mouseover", "edge", function (e) {
      e.target.addClass("hover");
      showTip(e.renderedPosition, tipText(e.target.data()));
    });
    cy.on("mouseout", "edge", function (e) {
      e.target.removeClass("hover"); hideTip();
    });
    cy.on("mouseover", "node", function (e) {
      showTip(e.renderedPosition, tipText(e.target.data()));
    });
    cy.on("mouseout", "node", function () { hideTip(); });

    // persist user-adjusted positions (bounded)
    cy.on("dragfree", "node", function (e) {
      var keys = Object.keys(S.positions);
      if (keys.length > 300) S.positions = {};
      S.positions[e.target.id()] = e.target.position();
      savePrefs();
    });

    cy.on("render", throttleMinimap);
    cy.on("resize", throttleMinimap);
  }

  function tipText(d) {
    var lines = [];
    if (d.label) lines.push(d.label);
    if (d.sublabel) lines.push(d.sublabel);
    if (d.evidence) lines.push("evidence: " + d.evidence);
    if (d.port) lines.push("port: " + d.port);
    if (d.ports && d.ports.length > 1) lines.push("all ports: " + d.ports.join(", "));
    if (d.speed) lines.push("speed: " + d.speed + " Mb/s");
    return lines.join("\n");
  }
  function showTip(pos, text) {
    var t = el("cops-topo-tip"); if (!t || !text) return;
    t.textContent = text;
    t.style.left = (pos.x + 14) + "px"; t.style.top = (pos.y + 10) + "px";
    t.hidden = false;
  }
  function hideTip() { var t = el("cops-topo-tip"); if (t) t.hidden = true; }

  // ------------------------------------------------------------ focus

  function focusOn(ele) {
    clearFocus();
    S.focus = ele.id();
    var keep = ele.closedNeighborhood().union(ele);
    if (ele.isNode() && ele.isParent())
      keep = keep.union(ele.descendants().closedNeighborhood());
    S.cy.elements().difference(keep).addClass("dim");
    keep.addClass("focus-glow");
  }
  function clearFocus() {
    S.focus = null;
    if (S.cy) S.cy.elements().removeClass("dim focus-glow");
  }

  // ------------------------------------------------------------ rebuild

  function rebuild() {
    if (!initCy()) return;
    var mode = S.mode;
    var wrap = el("cops-topo-canvas-wrap");
    var matrixEl = el("cops-topo-matrix"), portsEl = el("cops-topo-ports");
    var canvasEl = el("cops-topo-canvas");
    var isTable = mode === "matrix" || mode === "ports";
    if (canvasEl) canvasEl.style.display = isTable ? "none" : "";
    if (matrixEl) matrixEl.hidden = mode !== "matrix";
    if (portsEl) portsEl.hidden = mode !== "ports";
    var pathbar = el("cops-topo-pathbar");
    if (pathbar) pathbar.hidden = mode !== "path";

    if (mode === "matrix") { requestView("matrix", {}); return; }
    if (mode === "ports") { requestView("ports", { key: "" }); return; }

    var els = buildOverviewEls();
    Object.keys(S.expanded).forEach(function (k) {
      if (S.switches[k]) els = els.concat(expandedEls(k));
      else requestSwitch(k);
    });
    if (!els.length) {
      status("No topology data — run a collection or check discovery evidence",
             "is-error");
      return;
    }
    S.cy.batch(function () {
      S.cy.elements().remove();
      S.cy.add(els);
    });
    relayout();
    applyHealth();
    refreshFilterOptions();
  }

  function refreshFilterOptions() {
    var ov = S.model && S.model.overview; if (!ov) return;
    fillSelect(el("cops-topo-fabric-filter"), S.filters.fabric,
      [{ v: "", t: "All fabrics" }].concat((ov.fabrics || []).map(function (f) {
        return { v: f.id, t: (FABRIC_LABEL[f.id] || f.id) + " (" + f.count + ")" };
      })));
    var racks = [{ v: "", t: "All racks" }];
    var swOpts = [{ v: "", t: "Pick a switch…" }];
    var groupSet = {};
    (ov.racks || []).forEach(function (r) {
      racks.push({ v: r.name, t: r.name });
      r.switches.forEach(function (s) {
        swOpts.push({ v: s.key, t: s.name + " (" + r.name + ")" });
      });
    });
    Object.keys(S.switches).forEach(function (k) {
      ((S.switches[k] || {}).groups || []).forEach(function (g) {
        groupSet[g.name] = true;
      });
    });
    fillSelect(el("cops-topo-group-filter"), S.filters.group,
      [{ v: "", t: "All groups" }].concat(Object.keys(groupSet).sort()
        .map(function (n) { return { v: n, t: n }; })));
    fillSelect(el("cops-topo-rack-filter"), S.filters.rack, racks);
    fillSelect(el("cops-topo-switch-filter"), S.filters["switch"], swOpts);
  }
  function fillSelect(sel, cur, opts) {
    if (!sel) return;
    var keep = cur;
    sel.innerHTML = "";
    opts.forEach(function (o) {
      var op = document.createElement("option");
      op.value = o.v; op.textContent = o.t; sel.appendChild(op);
    });
    sel.value = keep;
  }

  // ------------------------------------------------------------- health

  function applyHealth() {
    if (!S.cy || !S.model || !S.model.health) return;
    var h = S.model.health;
    S.cy.elements().removeClass("health-flag");
    ["conflicting", "down"].forEach(function (set) {
      (h[set] || []).forEach(function (id) {
        S.cy.$("edge[kind='link']").forEach(function (e) {
          if (e.data("linkId") === id) e.addClass("health-flag");
        });
      });
    });
    (h.unverified_hosts || []).forEach(function (hn) {
      S.cy.$("node[kind='host']").forEach(function (n) {
        if (n.data("host") === hn) n.addClass("health-flag");
      });
    });
    if (S.mode === "health") renderHealthPanel(h);
  }
  function renderHealthPanel(h) {
    var p = el("cops-topo-inspector"); if (!p) return;
    var rows = [];
    function push(set, label) {
      (h[set] || []).forEach(function (id) {
        rows.push("<div class='cops-topo-health-row sev-" + set + "'>" +
          "<span class='cops-topo-health-glyph'>" +
          (set === "down" ? "✕" : set === "conflicting" ? "⚠" :
           set === "stale" ? "◌" : "i") + "</span> " + label + " — <code>" +
          esc(id) + "</code></div>");
      });
    }
    push("conflicting", "Conflicting evidence");
    push("down", "Link down");
    push("stale", "Stale (silent >24h)");
    (h.unverified_hosts || []).forEach(function (hn) {
      rows.push("<div class='cops-topo-health-row sev-inferred_only'>" +
        "<span class='cops-topo-health-glyph'>i</span> Stale host — <code>" +
        esc(hn) + "</code></div>");
    });
    p.innerHTML = "<div class='cops-topo-inspector-title'>Health overlay</div>" +
      (rows.length ? rows.join("")
        : "<div class='cops-topo-inspector-empty'>No flagged links</div>");
  }

  // ------------------------------------------------------------ inspector

  function switchDetail(key) {
    var sw = S.switches[key];
    if (sw && sw["switch"]) return sw["switch"];
    var ov = S.model && S.model.overview;
    if (!ov) return { key: key, name: key };
    for (var i = 0; i < (ov.racks || []).length; i++) {
      var hit = ov.racks[i].switches.filter(function (s) { return s.key === key; })[0];
      if (hit) return hit;
    }
    return { key: key, name: key };
  }

  function renderInspector(d, kind) {
    var p = el("cops-topo-inspector"); if (!p) return;
    var html = "";
    if (kind === "switch") {
      html = "<div class='cops-topo-inspector-title'>" + esc(d.name) +
        " <span class='cops-topo-tag'>" +
        (d.in_inventory ? "managed" : "discovered") + "</span></div>" +
        kv("Rack", d.rack + (d.rack_source === "inferred" ? " (inferred)" : "")) +
        kv("Role", d.role ? d.role +
          " (" + (d.role_source || "auto") + ")" : "—") +
        kv("Links", d.n_links) + kv("Hosts", d.n_hosts) +
        kv("Evidence", (d.evidence || []).join(", ") || "none") +
        "<div class='cops-topo-inspector-actions'>" +
        "<button class='btn btn-default btn-sm' data-topo-expand='" + esc(d.key) +
        "'>Toggle expand</button>" +
        "<button class='btn btn-default btn-sm' data-topo-ports='" +
        esc(d.key) + "'>Port inventory</button></div>";
    } else if (kind === "link") {
      html = "<div class='cops-topo-inspector-title'>Link " + esc(d.linkId || "") +
        "</div>" + kv("Port", d.port) + kv("Evidence", d.evidence) +
        kv("Speed", d.speed ? d.speed + " Mb/s" : "—");
    } else if (kind === "host") {
      if (!d) { p.innerHTML = "<div class='cops-topo-inspector-empty'>No detail</div>"; return; }
      html = "<div class='cops-topo-inspector-title'>" + esc(d.host) +
        (d.stale ? " <span class='cops-topo-tag stale'>stale</span>" : "") +
        "</div>" + kv("Rack", d.rack) + kv("Group", d.group);
      (d.interfaces || []).forEach(function (i) {
        html += "<div class='cops-topo-iface'><b>" + esc(i.interface) + "</b>" +
          kv("IP", (i.ips || []).join(", ")) + kv("MAC", i.mac) +
          kv("State", i.state) + kv("Speed", i.speed ? i.speed + " Mb/s" : "—") +
          kv("Class", i.classification) + "</div>";
      });
      (d.links || []).forEach(function (l) {
        html += "<div class='cops-topo-iface'><b>→ " + esc(l.switch) + " " +
          esc(l.port) + "</b>" + kv("Evidence", (l.evidence || []).join(", ")) +
          kv("Flags", ["verified", "inferred", "corroborated", "conflicting",
            "stale"].filter(function (f) { return l[f]; }).join(", ") || "—") +
          "</div>";
      });
    } else {
      html = "<div class='cops-topo-inspector-title'>" + esc(d.label || d.id || "Selection") +
        "</div>" + kv("Type", kind) + kv("Detail", d.sublabel);
    }
    p.innerHTML = html;
  }
  function kv(k, v) {
    return "<div class='cops-topo-kv'><span>" + esc(k) + "</span><b>" +
      esc(v == null || v === "" ? "—" : v) + "</b></div>";
  }

  // ------------------------------------------------------------ matrix

  function renderMatrix() {
    var box = el("cops-topo-matrix"); if (!box) return;
    var m = S.matrix;
    if (!m || !m.switches || !m.switches.length) {
      box.innerHTML = "<div class='cops-topo-empty'>No connectivity data</div>";
      return;
    }
    var swRows = m.switches, groups = m.groups || [];
    var cell = 26, lw = 130, th = 120;
    var W = lw + swRows.length * cell + 8, H = th + groups.length * cell + 8;
    box.innerHTML = "<canvas class='cops-topo-matrix-cv' width='" + W +
      "' height='" + H + "'></canvas><div class='cops-topo-matrix-note'>" +
      "Cell = link count between switch and host group (verified + inferred)" +
      "</div>";
    var cv = box.querySelector("canvas"), ctx = cv.getContext("2d");
    var dark = document.documentElement.getAttribute("data-theme") !== "light";
    ctx.font = "10px system-ui, sans-serif";
    ctx.fillStyle = dark ? "#dfe7f1" : "#172638";
    groups.forEach(function (gname, gi) {
      ctx.textAlign = "right";
      ctx.fillText(gname, lw - 6, th + gi * cell + cell * 0.7);
    });
    swRows.forEach(function (sw, si) {
      ctx.save();
      ctx.translate(lw + si * cell + cell * 0.7, th - 6);
      ctx.rotate(-Math.PI / 3);
      ctx.textAlign = "left";
      ctx.fillText(sw.name || sw.key, 0, 0);
      ctx.restore();
    });
    var max = 1;
    swRows.forEach(function (sw) {
      (sw.cells || []).forEach(function (c) { max = Math.max(max, c.count || 0); });
    });
    swRows.forEach(function (sw, si) {
      (sw.cells || []).forEach(function (c, gi) {
        var x = lw + si * cell, y = th + gi * cell;
        if (c && c.count > 0) {
          var t = Math.min(1, c.count / max);
          ctx.fillStyle = dark
            ? "rgba(96,165,250," + (0.25 + 0.75 * t) + ")"
            : "rgba(26,86,219," + (0.15 + 0.8 * t) + ")";
          ctx.fillRect(x + 1, y + 1, cell - 2, cell - 2);
          ctx.fillStyle = t > 0.35 ? (dark ? "#0b1017" : "#fff")
                                 : (dark ? "#fff" : "#0b1017");
          ctx.textAlign = "center";
          ctx.fillText(String(c.count), x + cell / 2, y + cell * 0.7);
        } else {
          ctx.strokeStyle = dark ? "#24344a" : "#d6e0ea";
          ctx.strokeRect(x + 1, y + 1, cell - 2, cell - 2);
        }
      });
    });
  }

  // ------------------------------------------------------------ ports

  function renderPorts() {
    var box = el("cops-topo-ports"); if (!box) return;
    var allRows = S.portsRows || [];
    var q = S.portsFilter.toLowerCase();
    var rows = q ? allRows.filter(function (r) {
      return (r["switch"] + " " + r.port + " " + r.host + " " + r.nic)
        .toLowerCase().indexOf(q) >= 0;
    }) : allRows;
    box.innerHTML =
      "<div class='cops-topo-ports-bar'><input id='cops-topo-ports-q' " +
      "type='search' placeholder='Filter ports…' value='" +
      esc(S.portsFilter) + "' aria-label='Filter port inventory'>" +
      "<span class='cops-topo-ports-count'>" + rows.length + " ports</span></div>" +
      "<div class='cops-topo-ports-head'><span>Switch</span><span>Port</span>" +
      "<span>Host</span><span>NIC</span><span>State</span><span>Speed</span>" +
      "<span>Evidence</span><span>Flags</span></div>" +
      "<div class='cops-topo-ports-scroll' id='cops-topo-ports-scroll'>" +
      "<div class='cops-topo-ports-spacer' style='height:" + rows.length * 28 +
      "px'></div><div class='cops-topo-ports-rows' " +
      "id='cops-topo-ports-rows'></div></div>";
    if (!allRows.length) {
      box.innerHTML += "<div class='cops-topo-empty'>No ports recorded</div>";
    }
    var scroll = el("cops-topo-ports-scroll"), body = el("cops-topo-ports-rows");
    var RH = 28, BUF = 12;
    function paint() {
      var top = scroll.scrollTop, h = scroll.clientHeight || 400;
      var a = Math.max(0, Math.floor(top / RH) - BUF);
      var b = Math.min(rows.length, Math.ceil((top + h) / RH) + BUF);
      var html = "";
      for (var i = a; i < b; i++) {
        var r = rows[i];
        var flags = ["conflicting", "stale"].filter(function (f) { return r[f]; });
        html += "<div class='cops-topo-ports-row' style='top:" + (i * RH) +
          "px'><span>" + esc(r["switch"]) + "</span><span>" + esc(r.port) +
          "</span><span>" + esc(r.host) + "</span><span>" + esc(r.nic) +
          "</span><span class='" + (r.state === "down" ? "is-down" : "") +
          "'>" + esc(r.state || "—") + "</span><span>" +
          (r.speed ? esc(r.speed) : "—") + "</span><span>" +
          esc(r.evidence || "—") + "</span><span>" +
          esc(flags.join(",") || "—") + "</span></div>";
      }
      body.innerHTML = html;
    }
    scroll.onscroll = paint; paint();
    var qi = el("cops-topo-ports-q");
    qi.oninput = function () {
      S.portsFilter = qi.value; renderPorts();
    };
  }

  // ------------------------------------------------------------ path

  function renderPathResult(res) {
    var stEl = el("cops-topo-path-status"), p = el("cops-topo-inspector");
    if (!res || !res.found) {
      if (stEl) stEl.textContent = "No verified path between the endpoints";
      return;
    }
    if (stEl) stEl.textContent = (res.hops || []).length + " hop(s) via verified links";
    if (!S.cy) return;
    S.cy.elements().removeClass("path-hop");
    var html = "<div class='cops-topo-inspector-title'>Path " + esc(res.from) +
      " → " + esc(res.to) + "</div>";
    (res.hops || []).forEach(function (h, i) {
      var via = h.via || {};
      html += "<div class='cops-topo-path-hop'><b>" + (i + 1) + ".</b> " +
        esc(via.host || "") + ":" + esc(via.nic || "") + " → " +
        esc(via["switch"] || "") + " " + esc(via.port || "") +
        " <span class='cops-topo-path-ev'>" +
        esc((via.evidence || []).join(",")) + "</span></div>";
      S.cy.$("edge[kind='link']").forEach(function (e) {
        if (e.data("linkId") === via.id) e.addClass("path-hop");
      });
      var sw = S.cy.getElementById(swId(via.switch_key));
      if (sw.length) sw.addClass("path-hop");
    });
    if (p) p.innerHTML = html;
  }

  // ------------------------------------------------------------ search

  function renderSearchResults(res) {
    var p = el("cops-topo-inspector"); if (!p) return;
    if (!res || (!res.hosts.length && !res.switches.length &&
                 !res.racks.length && !res.groups.length)) {
      p.innerHTML = "<div class='cops-topo-inspector-empty'>No matches</div>";
      return;
    }
    // ensure host hits are revealable: expand their first switch
    var need = {};
    res.hosts.forEach(function (h) {
      if (h.switches && h.switches[0]) {
        need[h.switches[0]] = true; expandSwitch(h.switches[0]);
      }
    });
    var html = "<div class='cops-topo-inspector-title'>Search results</div>";
    res.switches.forEach(function (s) {
      html += "<button class='cops-topo-result' data-focus='sw:" + esc(s.key) +
        "'>▣ " + esc(s.name) + " <span class='cops-topo-tag'>" +
        (s.in_inventory ? "managed" : "discovered") + "</span></button>";
    });
    res.racks.forEach(function (r) {
      html += "<button class='cops-topo-result' data-focus='r:" + esc(r) +
        "'>▤ rack " + esc(r) + "</button>";
    });
    res.hosts.forEach(function (h) {
      var swk = (h.switches || [])[0];
      html += "<button class='cops-topo-result' data-host='" + esc(h.key) +
        "' data-sw='" + esc(swk || "") + "'>◦ " + esc(h.name) +
        " <span class='cops-topo-tag'>" + esc(h.group || "") +
        (h.rack ? " · " + esc(h.rack) : "") + "</span></button>";
    });
    p.innerHTML = html;
    setTimeout(function () {
      if (!S.cy) return;
      S.cy.elements().removeClass("search-hit");
      res.switches.forEach(function (s) {
        var n = S.cy.getElementById(swId(s.key)); if (n.length) n.addClass("search-hit");
      });
      var hits = S.cy.$(".search-hit");
      if (hits.length) S.cy.fit(hits, 80);
    }, 350);
  }

  // ------------------------------------------------------------ minimap

  function throttleMinimap() {
    if (S.minimapTimer) return;
    S.minimapTimer = setTimeout(function () { S.minimapTimer = null; drawMinimap(); }, 250);
  }
  function drawMinimap() {
    var mm = el("cops-topo-minimap"), cy = S.cy;
    if (!mm || !cy || !cy.elements().length) return;
    var ctx = mm.getContext("2d");
    var W = mm.width = mm.clientWidth || 180, H = mm.height = mm.clientHeight || 110;
    var bb = cy.elements().boundingBox();
    if (!isFinite(bb.x1)) return;
    var sx = (W - 8) / Math.max(1, bb.w), sy = (H - 8) / Math.max(1, bb.h);
    var s = Math.min(sx, sy);
    ctx.clearRect(0, 0, W, H);
    var dark = document.documentElement.getAttribute("data-theme") !== "light";
    ctx.fillStyle = dark ? "#5f7ea3" : "#8aa2bd";
    cy.nodes().forEach(function (n) {
      var p = n.position();
      ctx.fillRect(4 + (p.x - bb.x1) * s - 1.5, 4 + (p.y - bb.y1) * s - 1.5, 3, 3);
    });
    // viewport rect
    var ext = cy.extent();
    ctx.strokeStyle = dark ? "#ffd479" : "#b7791f";
    ctx.strokeRect(4 + (ext.x1 - bb.x1) * s, 4 + (ext.y1 - bb.y1) * s,
                   ext.w * s, ext.h * s);
  }

  // ------------------------------------------------------------ toolbar

  function bindShell() {
    if (S.bound) return;
    var root = el("cops-topo"); if (!root) return;
    S.bound = true;

    var modeSel = el("cops-topo-mode");
    if (modeSel) {
      modeSel.value = S.mode;
      modeSel.onchange = function () { S.mode = modeSel.value; savePrefs(); rebuild(); };
    }
    [["cops-topo-fabric-filter", "fabric"],
     ["cops-topo-group-filter", "group"],
     ["cops-topo-rack-filter", "rack"],
     ["cops-topo-switch-filter", "switch"]].forEach(function (pair) {
      var s = el(pair[0]); if (!s) return;
      s.value = S.filters[pair[1]] || "";
      s.onchange = function () { S.filters[pair[1]] = s.value; savePrefs(); rebuild(); };
    });
    var go = el("cops-topo-search-go"), q = el("cops-topo-search");
    function doSearch() {
      var v = (q && q.value || "").trim();
      if (!v) return;
      requestView("search", { q: v });
    }
    if (go) go.onclick = doSearch;
    if (q) q.onkeydown = function (e) { if (e.key === "Enter") doSearch(); };

    var fit = el("cops-topo-fit");
    if (fit) fit.onclick = function () { if (S.cy) S.cy.fit(undefined, 40); };
    var fc = el("cops-topo-focus-clear");
    if (fc) fc.onclick = clearFocus;
    var fs = el("cops-topo-fullscreen");
    if (fs) fs.onclick = function () {
      var wrap = el("cops-topo-canvas-wrap"); if (!wrap) return;
      if (document.fullscreenElement) document.exitFullscreen();
      else if (wrap.requestFullscreen) wrap.requestFullscreen();
    };
    var ex = el("cops-topo-export-view");
    if (ex) ex.onclick = exportView;

    var pg = el("cops-topo-path-go");
    if (pg) pg.onclick = function () {
      var a = el("cops-topo-path-a"), b = el("cops-topo-path-b");
      requestView("path", { a: a && a.value, b: b && b.value });
    };

    // delegated inspector actions
    root.addEventListener("click", function (e) {
      var t = e.target.closest("[data-topo-expand],[data-topo-ports],[data-focus],[data-host]");
      if (!t || !S.cy) return;
      if (t.dataset.topoExpand) {
        var k = t.dataset.topoExpand;
        if (S.expanded[k]) collapseSwitch(k); else expandSwitch(k);
      } else if (t.dataset.topoPorts) {
        S.mode = "ports"; var ms = el("cops-topo-mode"); if (ms) ms.value = "ports";
        S.portsRows = null; requestView("ports", { key: t.dataset.topoPorts });
        rebuild();
      } else if (t.dataset.focus) {
        var n = S.cy.getElementById(t.dataset.focus);
        if (n.length) { S.cy.fit(n, 120); focusOn(n); }
      } else if (t.dataset.host) {
        requestView("host", { key: t.dataset.host });
      }
    });

    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape") clearFocus();
    });
    buildLegend();
  }

  function exportView() {
    if (!S.cy) return;
    var vis = S.cy.elements().filter(function (e) { return e.visible(); });
    var blob = new Blob([JSON.stringify(vis.jsons(), null, 2)],
      { type: "application/json" });
    dl(URL.createObjectURL(blob), "cops-topology-view.json");
    try {
      var png = S.cy.png({ full: true, scale: 2, bg:
        document.documentElement.getAttribute("data-theme") !== "light"
          ? "#0b1017" : "#ffffff" });
      dl(png, "cops-topology-view.png");
    } catch (e) { /* png export may fail on huge canvases */ }
  }
  function dl(href, name) {
    var a = document.createElement("a");
    a.href = href; a.download = name;
    document.body.appendChild(a); a.click(); a.remove();
  }

  function buildLegend() {
    var lg = el("cops-topo-legend"); if (!lg) return;
    lg.innerHTML =
      "<span class='lg'><i class='lg-line solid'></i>verified</span>" +
      "<span class='lg'><i class='lg-line dashed'></i>inferred</span>" +
      "<span class='lg'><i class='lg-line dotted'></i>stale</span>" +
      "<span class='lg'><i class='lg-glyph'>✕</i>down</span>" +
      "<span class='lg'><i class='lg-glyph'>⚠</i>conflicting</span>" +
      "<span class='lg'><i class='lg-node managed'></i>managed</span>" +
      "<span class='lg'><i class='lg-node discovered'></i>discovered</span>" +
      "<span class='lg'><i class='lg-line ib'></i>InfiniBand</span>" +
      "<span class='lg'><i class='lg-line eth'></i>Ethernet</span>";
  }

  // ------------------------------------------------------------ bootstrap

  var poll = setInterval(function () {
    if (document.getElementById("cops-topo")) {
      clearInterval(poll);
      loadPrefs();
      bindShell();
      initCy();
      requestModel();
    }
  }, 400);
})();
