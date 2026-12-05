# COPS Frontend Component Inventory

Baseline: `efda2b61` (main, clean tree). Framework: **R Shiny + vanilla JS/CSS** (no React/TypeScript — the audit prompt's React-specific items are N/A).

## Application shell (app.R)

| Element | Source | Notes |
|---|---|---|
| First-paint splash | `app.R:228-242` | brand mark + title; dismissed on `cops:ui-ready` or timeout |
| Theme restore (pre-paint) | `app.R:173` | inline script reads `localStorage.cops-theme` before CSS paint |
| Login bundle (unauth) | `app.R:177-190` | design-system.css, styles.css, cops-brand.css, theme.css, theme.js only — feature assets lazy via manifest |
| Authenticated asset loader | `www/cops-assets.js` + `COPS_ASSET_MANIFEST` | content-versioned (`?v=mtime+size`) lazy feature bundles |
| Horizontal top nav | `cops_nav_menu(nav_groups)` | sticky; `www/cops-shell.js` |
| Main tabset | `app.R:416-461` | `main_nav`, lazy `uiOutput` bodies + `cops_tab_loading` per tab |
| AI assistant shell | `app.R:465` → `R/ai_chat_ui.R` | FAB + panel, capability-gated (`ai:use`) |
| Viewport meta | `app.R:191` | responsive baseline |

## Top-level surfaces (9 tabs)

| Tab | value | UI module | JS/CSS |
|---|---|---|---|
| Racks | `Racks` | `R/racks_workspace_ui.R` + `R/rack_ui.R` (975+291 ln) | racks.css, rack-interactions.js |
| VMs | `VMs` | `R/vm_ui.R` (130) | — (lazy body `vms_body`) |
| Clusters | `Slurm` | `R/clusters_ui.R` (194) | clusters.css |
| Users & Workloads | `Workloads` | `R/workload_ui.R` (1313) + `R/user_ui.R` (731) | workloads.css |
| Hardware Issues | (default) | `R/issues_ui.R` (433) | issues.css, issues.js |
| Network Topology | `Network Topology` | `R/network_ui.R` (677) | network-topology.{css,js}, topo-explorer.{css,js}, topology.css, topology/ |
| Jobs | `Jobs` | server-rendered (`jobs_view`) | cops-job-stream.js, cops-paged-table.js |
| Documentation | `Documentation` | `R/docs_ui.R` (737) | docs.{css,js} |
| Config | `Config` | `R/agent_ui.R` (2388, admin center) + `R/notification_ui.R` + `R/bmc_creds_ui.R` + `R/backup_ui.R` + `R/api_health_ui.R` + `R/rule_ui.R` + `R/ai_ui.R` + `R/report_ui.R` | admin-center.css, admin-*.js, agent-fleet.js, rule-editor.* |

## Drawers / detail surfaces

| Surface | Source | Notes |
|---|---|---|
| Node operations drawer | `R/node_ui.R` (1847) | identity/profile/rack/SLURM/BMC badges; tabs: Overview, Agent, Cluster, Activity, VMs, History, Topology, Jobs, Services, SEL, Maintenance (role-conditional) |
| PDU drawer | `R/pdu_ui.R` (355) | 0-U vertical + mounted PDU distinction |
| Node history | `R/node_history_ui.R` (264) | |
| SOL console | `www/sol_terminal.js` (516) | xterm-class terminal over WebSocket |
| SSH console (xterm) | `R/zz_console.R` → `cops_ssh_console_args` | **fixed this session**: single-path `UserKnownHostsFile` (xterm `-e` re-shell split) |
| noVNC consoles | `R/zz_console.R` + websockify | Xvfb+x11vnc pipeline (bmc_web / vnc) |

## Shared JS components (www/)

| File | Lines | Role |
|---|---|---|
| cops-paged-table.js | 1069 | unified data-table: sort/search/filter/pagination/export |
| cops-admin-table.js | 611 | admin tables + row-menu collapse (`collapseRowMenus`) |
| network-topology.js | 1091 | topology graph (vis-network) |
| topo-explorer.js | 1201 | topology explorer view |
| cops-url-state.js | 542 | deep-link/URL tab state |
| confirm-modal.js | 324 | shared confirmation overlay |
| action-busy.js | 307 | request-correlated busy→terminal contract |
| cops-job-stream.js | 257 | job stdout streaming |
| cops-shell.js | 245 | shell/nav behavior |
| cops-assets.js | 122 | authenticated lazy asset loader |
| display-labels.js | 106 | machine-token → human label |
| theme.js | 103 | theme toggle + persistence + aria |
| cops-api-client.js | 94 | API client |
| keyboard-activation.js | 83 | a11y keyboard activation |
| docs.js / public-docs.js | 224/438 | documentation nav/render |
| sol_terminal.js | 516 | SOL terminal |
| admin-sections.js, admin-pending.js, admin-infra.js, agent-fleet.js, issues.js, rack-interactions.js, rule-editor.js | ~470 | feature glue |

## Stylesheets (www/)

| File | Lines | Role |
|---|---|---|
| styles.css | 5155 | **legacy global** — largest stylesheet, primary migration target |
| network-topology.css | 1923 | topology visuals |
| docs.css | 935 | docs surface |
| admin-center.css | 932 | Config/Admin |
| design-system.css | 886 | **`--cops-ds-*` tokens + `.cops-ds-*` components (MCP system)** |
| racks.css | 697 | rack grid/PDU rails |
| node-drawer.css | 491 | drawer |
| issues.css | 469 | issues |
| topology.css | 460 + topo-explorer.css 385 | topo views |
| clusters.css | 428 | clusters |
| public-docs.css | 364 | public docs |
| workloads.css | 353 | workloads |
| theme.css | 309 | `data-theme` light/dark variable layer (58 rules) |
| reports.css | 232 | reports |
| brand/cops-brand.css | — | brand tokens (Brand Kit) |
| rule-editor.css | 30 | rule editor |

## Design-token state

- `--cops-ds-*` system tokens exist in design-system.css (dark canvas `#0b1016` base).
- `theme.css` carries the `html[data-theme]` light/dark variable layer.
- `app.R:169` inline style covers pre-CSS paint for both themes.
- Brand kit: `COPS_Brand_Kit_v1.1/tokens/cops-brand-tokens.css`.

## Global states implemented

- Splash → ui-ready reveal; `cops_tab_loading` per lazy tab; `action-busy.js` request-correlated busy; `confirm-modal.js` shared confirmation; display-labels humanization; URL state + deep links.

## Known gaps (initial scan — verified individually in the audit)

- `styles.css` (5155 ln) still owns most legacy styling — token migration incomplete.
- Light-theme coverage per-surface must be browser-verified (theme.css exists; per-surface parity unknown).
- Table/density budget: ≤5 chunks, ≤9 cells/row, `.cops-row-menu` (rowMenuMin=2) — enforcement per-surface to verify.
