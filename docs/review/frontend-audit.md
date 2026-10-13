# COPS Deep Review — Frontend Audit (Phase 2 / Deliverable A)

Audit performed 2026-10-13 against the live working tree at the time
(fixes landed in `d3089d5b`, `73e6b333`). All findings are verified by
the named harness, not inspection alone.

## Surfaces inspected

All nine nav tabs (Racks, VMs, Slurm, Hardware Issues, Network
Topology, Reports, Jobs, Documentation, Config→Agents/Inventory/Color
Scheme/Backup), node drawer (8 lazy tabs), PDU drawer (6 tabs), Jobs
paged table + engine detail panel, Agents fleet table, Active
Inventory editor, OOB/SEL/power confirm overlays, VNC popup, login +
landing, theme toggle, appbar incl. admin Time-Machine strip.

## Bugs found and fixed

| Sev | Defect | Root cause | Fix | Evidence |
|-----|--------|-----------|-----|----------|
| High | `rack_view` progress race on hydration: `Shiny server has sent a progress message for rack_view, but the output is in an unexpected state of: running` | `rack_paint_marked()` was read *and written* inside the `renderUI` — a self-invalidation that queued a second render which collided with the in-flight one | `isolate(rack_paint_marked())` around the read (`R/app_server.R`) | Responsive sweep now reports **0 console/page errors** across all widths; 232/232 full suite |
| High | `bin/cops-ui-verify` could silently drive a **stale fixture**: default port `43838` + readiness probe `curl`s the port — when a leftover instance held the port, the freshly spawned app died on bind while the driver exercised the old mutated state | fixed default port + no liveness check on the spawned PID | fixture port defaults to an ephemeral socket-allocated port; readiness loop asserts `kill -0 $APP_PID` and fails loudly if the spawned process exited | Two consecutive contaminated runs (217/232, 214/232) were traced to this; clean rerun on port 40059 → **232/232** |
| Medium | Paged-table document listeners leaked per `renderUI` replacement: every `bindFilter()` delegated a permanent `document` handler; detached instances accumulated for the session | no destroy/unsubscribe path | namespaced jQuery events (`evt.copsPaged<N>`, per-instance `_nsSeq`) that self-remove via `.off(ns)`; native-event path removes its own listener; detach guard short-circuits on the next event | `node --check` clean; suite's jobs/inventory/agents filter checks pass |
| Medium | Page-level horizontal overflow at 320/375/768px on Racks, Jobs, Config, Slurm, Network | `shiny.min.css` gives every `.shiny-input-container` a fixed `width:300px`; grid `1fr`/`auto` tracks took that as the intrinsic minimum; toolbar flex rows had no `flex-wrap` | global `.shiny-input-container { max-width:100%; min-width:0 }`; `minmax(0,1fr)` tracks in racks/clusters/network/asset grids; wrap on `.cops-asset-actions`, `.cops-jobs-filters`, `.cops-paged-foot`, rack search/page-size | `tests/ui/responsive.js` **81/81** across 320→2560 |
| Medium | Admin appbar overflow at ≤1024px (Time-Machine strip ≈547px + status + actions) | non-wrapping flex bar | `.cops-appbar`/meta wrap; TM strip `max-width:100%` + wrap; unstick only when the TM strip renders (`:has()`), preserving sticky 64px appbar for non-admins | responsive.js appbar checks pass at all widths |

## Responsive verification

Driver: `node tests/ui/responsive.js <base> <token> [dir]` — widths
320/375/430/768/1024/1440/1920/2560 × height 900. Per width × page it
asserts: no page-level horizontal overflow, no key-surface content
overflow (excluding intentional `overflow-x` nav containers), nav
reachable (visible link or collapse control), dialogs/drawers inside
viewport, zero console/page errors. Exits non-zero on failure. Results
+ per-width screenshots land in `tests/ui/results/`.

**Result: 81/81 PASS** — `tests/ui/results/responsive-results.json`.

Design notes honored: horizontally-scrollable nav is intentional
(nav tabs exceed 320px by design, in an `overflow-x:auto` container);
overflow attribution walks up to the first scrollable ancestor so nav
items are not misreported.

## Rendering / performance findings

- Table instances already preserve scroll/selection/cursor across
  same-cursor refreshes; `fetch()` aborts superseded requests and
  stops when the element detaches (verified in `cops-paged-table.js`).
- `CopsJobStream`: WebSocket primary, bounded REST fallback
  (2s→30s backoff), terminal-state seal, `close()` clears all timers —
  verified clean.
- `network-topology.js`: window `resize` + `ResizeObserver` callbacks
  no-op when the view is unmounted (guarded on absent elements); RO is
  disconnected and rebound on rebind.
- `action-busy.js`: 30s restore failsafe prevents stuck-disabled
  buttons when the server never re-renders.
- `agent-fleet.js`/`theme.js`: idempotent global delegated listeners —
  cheap no-ops off-target.

## Accessibility

Contrast assertions already in `verify.js` cover both themes (stage
pills, job rows, table headers, selection outlines). Status is never
color-only (slots carry ON/OFF text; badges carry labels). Brand images
carry `alt`. Focus-visible outlines exist across component CSS;
Shiny modals handle focus + Escape (36 keyboard/focus handlers across
`www/`). No defects found.

## Remaining limitations

- Horizontally-scrollable nav at ≤430px is intentional but unadorned —
  no visible scroll affordance (cosmetic; not blocking).
- `app_server.R` (~10.8k lines) concentrates most renderers; refactors
  should continue extracting per-surface modules (not a defect).
- The jobs/inventory/agents tables are server-paginated; a viewport
  narrower than ~340px still makes dense data tables horizontally
  scroll inside their container (required behavior, verified).
