# Switch Fabric Topology Explorer

> [← Back to README](../README.md)

The **Fabric** tab of Network Topology is a hierarchical, interactive
topology explorer built on a normalized graph layer.  It replaces the
flat SVG switch-fabric render (hundreds of overlapping edges and port
labels at once) with progressive disclosure: aggregates first, detail on
expansion, and dedicated modes for analysis.

## Architecture

```text
agent telemetry (LLDP/IB) ─┐
SNMP FDB (infra switches) ─┼─► cops_switch_fabric() ──► cops_topology_graph()
ARP neighbor correlation ──┘   R/network_switch.R        R/network_topo_graph.R
asset inventory + placements ───────────┘                     │ normalized graph
                                                            │ (nodes/edges/fabrics/
                                                            │  racks/groups/evidence)
                                     session_topo_graph() ◄─┘  cached reactive,
                                     fingerprinted per snapshot
                                                            │
                          ┌─ cops:topo-model (push/pull) ──►│ overview + health
                          │                                  (aggregates only —
                          │                                   no per-host rows)
   www/topo-explorer.js ◄─┤
   (Cytoscape.js client)   └─ input$net_topo_view ─► cops:topo-view
                            switch | matrix | ports | path | host | search
                            (lazy, nonce+fingerprint guarded, session-cached)
```

* **Normalized graph, not a render model.** `cops_topology_graph()` in
  `R/network_topo_graph.R` produces `g` — `edges` (peer links with
  evidence + verification flags), `hosts`, `switches`, `fabrics`,
  `stats`, `inventory_only`.  Views are pure functions over it:
  `cops_topo_overview`, `cops_topo_switch`, `cops_topo_matrix`,
  `cops_topo_ports`, `cops_topo_path`, `cops_topo_health`,
  `cops_topo_graph_json`.
* **Telemetry separation preserved.** Server-agent LLDP/IB evidence and
  infrastructure SNMP FDB stay distinct evidence kinds on the same edge;
  ARP gateway correlation is an *inferred-only* tier, never promoted to
  verified.
* **One build per snapshot.** `session_topo_graph` (in
  `R/app_server.R`) reuses `session_fabric()`'s edge extraction
  (`fabric =`) so LLDP/IB/ARP correlation runs once per collection
  snapshot.  A content fingerprint (`cops_topo_fingerprint`, xxhash64 of
  stats + edge ids) is computed once at build and stamped on every reply.
* **Progressive disclosure over the wire.** `cops:topo-model` carries
  `cops_topo_overview()` + `cops_topo_health()` only — fabrics, racks,
  switches with counts.  Host rows never enter the default payload;
  they arrive via `view:"switch"` lazy expansion (bounded at 60
  members/group server-side, capped client-side).
* **Request cancellation + staleness.** Every `net_topo_view` request
  carries a nonce; every `cops:topo-view` reply echoes it plus the graph
  fingerprint.  The client drops replies whose fingerprint predates the
  rendered model.
* **View caching.** `switch`, `matrix`, `ports`, `path`, `health`
  payloads are cached per fingerprint in-session (bounded env, cleared
  on fingerprint change); `host`/`search` always run live.
* **RBAC.** The whole channel is gated on `session_data_allowed(
  "nodes:view")` — unauthorized sessions get a NULL model and the
  explorer shows a permission state, not topology.

## View modes

| Mode | Payloads | Rendering |
|---|---|---|
| Fabric overview | `topo-model` | fabrics → rack compounds → switches, aggregated fabric→switch edges |
| Hierarchy | `topo-model` + expansions | same elements, tiered (fabric/rack/switch/group/host) |
| Rack topology | `topo-model` + `view:switch` × expanded | rack filter + per-switch host groups |
| Switch explorer | `view:switch` | single switch + group compounds + member hosts |
| Connectivity matrix | `view:matrix` | canvas heatmap, switches × groups, real cell counts |
| Port inventory | `view:ports` | virtualized table (windowed rows) |
| Path explorer | `view:path` | verified-link BFS hops, canvas highlight |
| Health overlay | `topo-model` health sets | flagged classes on live elements + issue list |

## Visual encodings (never color-only)

* **Verification confidence → edge line-style:** solid = verified,
  dashed = inferred-only, dotted = stale; conflicting gets a `⚠` label
  glyph + heavy stroke; down links get `✕` + dashed.
* **Network type → fabric class:** Ethernet vs InfiniBand edges differ
  in width + line tint, and fabric nodes differ in border style
  (single vs double) — both labeled in the legend.
* **Trust → node border-style:** solid heavy border = managed
  (in-inventory); dashed = discovered-only; `stale` hosts dim + dotted.
* **Health** overlays as `health-flag` classes on live elements plus an
  inspector issue list.

## Performance techniques

* Deterministic **layered packing layout** (pure function, run in a
  Web Worker via Blob URL when `Worker` exists, synchronous fallback) —
  same input → same coordinates, so rebuilds don't re-shuffle.
* **Lazy expansion** — host compounds load per switch on demand;
  `MAX_EXPANDED_SWITCHES`/`MAX_GROUP_MEMBERS` caps keep rendered element
  counts in the hundreds regardless of fleet size.
* **Viewport culling** — `hideEdgesOnViewport` + `textureOnViewport`
  during pan/zoom; Cytoscape's canvas renderer already clips offscreen.
* **Incremental updates** — expansion adds elements under `cy.batch`
  without a full reset; telemetry-only changes arrive as a new
  fingerprint and rebuild visible state preserving expansion + pinned
  positions (localStorage).
* **Virtualized port table** — absolute-positioned row window, O(visible).
* **Versioned snapshot cache** — model/fingerprint pairing client-side;
  server-side per-fingerprint view cache.

## WebGL / ELK evaluation

Cytoscape's canvas renderer is the shipping renderer.  WebGL (Sigma.js
class) was evaluated and deferred: with progressive disclosure the
rendered element count is bounded by expansion caps (~hundreds), where
canvas is comfortably within budget; the architecture leaves a WebGL
layer open behind `initCy()` if aggregate views ever need >5k live
elements.  ELK.js was evaluated against a custom deterministic packer —
the fixed five-tier hierarchy (fabric→rack→switch→group→host) makes a
domain-specific layered layout both faster and layout-stable (a stated
requirement) versus a generic constraint solver, and it runs in the
layout Worker unchanged.

## Scale evidence (synthetic fixtures — `tests/bench-topo-scale.R`)

Dual-linked leaf fabrics, 32 leaf switches, ~42 hosts/rack:

| endpoints | links | graph build | model push | matrix | ports | path | model payload | full JSON |
|---|---|---|---|---|---|---|---|---|
| 500   | 1,000  | 2.0s  | .02s | .11s | .11s | .12s | 8 KB  | 0.4 MB |
| 1,000 | 2,000  | 2.7s  | .04s | .14s | .12s | .07s | 8 KB  | 0.8 MB |
| 5,000 | 10,000 | 13.6s | .21s | 1.4s | 1.1s | .42s | 85 KB | 4.2 MB |
| 10,000| 20,000 | 34.2s | .44s | 4.2s | 1.4s | 1.0s | 173 KB| 8.3 MB |

The default push stays bounded by switch/rack count (not host count) —
that is the progressive-disclosure design doing its job.  Graph build is
~linear in links and cached per snapshot; at real-fleet sizes
(hundreds of nodes) it is sub-second.  `matrix`/`ports` rebuild cost at
10k is amortized by the per-fingerprint view cache.

## Files

| File | Role |
|---|---|
| `R/network_topo_graph.R` | normalized graph + per-view payload builders |
| `R/network_ui.R` | explorer shell (`cops_topo_explorer_ui`) + payload helpers (`cops_topo_host_view`, `cops_topo_search`, `cops_topo_placements`, `cops_topo_model_payload`, `cops_topo_view_payload`) |
| `R/app_server.R` | `session_topo_graph`, `cops:topo-model` push/pull, `net_topo_view` dispatch + cache, `network_topo_download` export |
| `www/topo-explorer.js` | Cytoscape client (modes, layout worker, focus/dim, search, matrix, ports, path, health, minimap, persistence, export) |
| `www/topo-explorer.css` | Mission-Control styling, light/dark via ds tokens |
| `www/vendor/cytoscape.min.js` | vendored Cytoscape.js |
| `tests/test-topo-explorer.R` | channel/payload contract tests |
| `tests/bench-topo-scale.R` | 500/1k/5k/10k endpoint benchmark |

## Verification

```bash
Rscript --vanilla tests/test-topo-explorer.R   # channel contract
Rscript --vanilla tests/test-network-topo-graph.R  # graph layer
Rscript --vanilla tests/test-network-switch.R      # edge extraction
Rscript --vanilla tests/bench-topo-scale.R         # scale benchmark
node --check www/topo-explorer.js                  # client syntax
```

The legacy `cops_switch_fabric_svg()`/`cops_switch_fabric_layout()`
helpers remain for compatibility (existing tests exercise them) but are
no longer wired to a rendered output.
