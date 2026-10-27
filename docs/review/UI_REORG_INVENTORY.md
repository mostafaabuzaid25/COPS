# UI reorganization — baseline inventory and implementation checklist

**Checkout:** `/opt/COPS`, branch `main`, HEAD `d5eb96029ec96dc7dc90225a06f95ff15c6dbd65`
(2026-10-26 22:42 -0400). Working tree clean at session start; no other
agent handoff declared files in flight (see `docs/review/SESSION_REMEDIATION_HANDOFF.md`,
FINAL STATE). Foreign fixture Shiny instances on :45219 and :54001 were left
untouched.

**Ownership declared by this session:** `app.R` (shell markup only),
`R/racks_workspace_ui.R`, `R/ui_components.R`, `R/node_ui.R` (header/overview
/maintenance presentation), `R/workload_ui.R` (policies/violations
presentation), `R/agent_ui.R` (Updates step presentation), `R/app_server.R`
(racks KPI/jobs presentation blocks only), `www/styles.css`, `www/racks.css`,
`www/node-drawer.css`, `www/workloads.css`, `www/theme.js`, new
`www/shell.js`, tests under `tests/test-*.R` and `tests/ui/*.js` for those
surfaces, and this document. No backend/service contract changes.

## 1. Screenshot classification (61 top-level PNGs under `tests/ui/results/`)

All files were opened visually. Nothing below is inferred from file names.

| File(s) | Captured | Class | Notes |
| --- | --- | --- | --- |
| `live-*.png` (11) | 2026-09-14 | **historical** (pre-Mission-Control, live instance) | Old appbar/tabs; retired Reports top tab visible. Not a current baseline. |
| `node-drawer.png` | 2026-09-13 | **historical** | Alternate record layout; no longer reachable in that form. |
| `setup-00..08`, `setup-11-login` | 2026-10-13/14 | **fixture / historical** | Pre-remediation wizard styling. |
| `setup-09.png`, `setup-10-final.png` | 2026-09-17 | **historical** | Identical bytes (68644) — duplicate. |
| `setup-09-final.png` | 2026-10-25 | fixture | Current 9-step wizard final state (pre-remediation CSS). |
| `jobs-main-*`, `job-details-*` | 2026-10-25 | fixture / **historical styling** | Captured before the 10-25/26 remediation commits (`33193548`…`6d2dfa9b`). |
| `node-drawer-light.png` / `node-drawer-dark.png` | 2026-10-25 | fixture | Show **different drawer tabs** (Overview vs. another) — not a light/dark pair. |
| `maintenance-oob.png` | 2026-10-25 | fixture | Maintenance tab; OOB section with prose above provider facts (reproducible at HEAD — see §2). |
| `maintenance-oob-nocred.png` | 2026-10-25 | **mislabeled** | Shows the **Services** tab ("No discovered services"); does not evidence a no-credential OOB state. |
| `node-sel.png` | 2026-10-25 | fixture | Empty SEL view with a disconnected toast — harness lifecycle artefact, not a product state. |
| `pdu-*.png` (3) | 2026-10-25 | fixture | Not configured / awaiting first poll / healthy drawer states. |
| `config-agents`, `agents-updates`, `bmc-credentials`, `backup-restore`, `notification-templates` | 2026-10-25 | fixture / historical styling | Pre-remediation Administration Center captures. |
| `workloads-*.png` (6) | 2026-10-24/25 | fixture / historical styling | Policies = long stacked panels with narrow inputs (still reproducible at HEAD). |
| `responsive-*.png` (8) | 2026-10-25 | fixture / historical styling | 320/375 show stacked appbar rows before content (still reproducible at HEAD). |
| `login-landing-*`, `reports-retired-redirect`, `rule-editor-steps`, `workspace-perf-final`, `workloads-ack-confirm` | 2026-10-25 | fixture | Current flows; styling predates the remediation commits. |

**Current rendered baseline:** the fresh fixture sweep started this session at
HEAD `d5eb9602` — `tests/ui/results/mission-control-reorg-baseline/` (driver
`tests/ui/mission-control-complete.js`, light+dark × 1920/1440/768/390,
harness log `tests/ui/results/logs/reorg-baseline.harness.log`). The previous
full sweep (`mission-control-post-busy6`, 2026-10-26 01:04) predates 15
commits (rack status dot, vertical PDU telemetry, OOB fixes) and is
historical context only.

## 2. Findings reproducible at HEAD (from the fresh fixture render)

| Id | Surface | Observation at HEAD | Status |
| --- | --- | --- | --- |
| R-1 | Racks | Hero (104 px) + 10 KPI cards + "Rack view" mode panel + "Rack pages" control panel precede the rack grid; first rack row starts at ~780 px of a 900 px viewport. | **open → fixed this session** |
| R-2 | Racks @390 | Appbar stacks brand / badges / date / time / Capture+Restore / theme+Logout / Menu ≈ 300 px before content. | **open → fixed this session** |
| S-1 | Shell | Theme + Logout + Capture/Restore + date/time all inline in the appbar; nine flat tabs. | **open → fixed this session** |
| W-1 | Workloads › Policies | Scope / Exemptions / Allowlist / Policies as full-width stacked panels with 300 px inputs; policy cards one per row. | **open → fixed this session** |
| W-2 | Workloads › Violations | Four inline row actions (View/Acknowledge/Suppress/Notify); "Suppress for" lives in the filter row. | **open → fixed this session** |
| N-1 | Node drawer | Status duplicated: header pills (Power/Health/Agent/BMC) and a 4-card KPI grid at the top of Overview. Retire asset is a header-level destructive button. | **open → fixed this session** |
| N-2 | Node drawer › Maintenance | OOB section leads with a four-line explanation before Provider/BMC address/credential/reachability facts. | **open → fixed this session** |
| J-1 | Jobs | Single mixed table; progress bars drawn for terminal rows; details drawer is a flat key/value list. | **open → fixed this session** |
| A-1 | Config › Agents › Updates | Breadcrumb + page header + nested "Agent Management" hero + Fleet/Enrollment/Updates tab row = three stacked heading layers. | **open → fixed this session** |
| C-1 | Copy | `login_cpu (cpu)` / `severity HIGH · dry_run no` | **already corrected** (`R/display_labels.R`, commit `1e40218a`); verified by `tests/test-display-labels.R`. |
| O-1 | OOB | `agent_bmc_ip` executable fallback | **already corrected** (commit `33193548`, `6889065f`). |
| B-1 | Busy | blind 30 s re-enable in `www/action-busy.js` | **already corrected** (commit `52f0acf9`: request-correlated, 120 s honest unconfirmed state). |

## 3. Surface → code map

| Surface | UI source | Server/presentation | CSS |
| --- | --- | --- | --- |
| Shell (appbar, nav, menus) | `app.R` `cops_main_app_ui()` | `R/app_server.R` `cache_badge`, `time_machine_dropdown`, `global_alerts` | `www/styles.css` app shell section, `www/theme.js`, `www/cops-url-state.js` |
| Racks | `R/racks_workspace_ui.R` | `R/app_server.R` ~1340–2100 (`racks_kpis`, `rack_view`, paging, add/remove, PDFs) | `www/racks.css`, rack slot rules in `www/styles.css` |
| Workloads | `R/workload_ui.R` | same file (module server) | `www/workloads.css` |
| Node drawer | `R/node_ui.R` (`cops_node_header`, `cops_tab_overview`, `cops_tab_console`) | `R/app_server.R` drawer observers | `www/node-drawer.css` |
| PDU drawer | `R/pdu_ui.R` | `R/app_server.R` | `www/node-drawer.css` |
| Jobs | `R/app_server.R` `output$jobs_view`, `www/cops-paged-table.js` | `R/jobs/*`, `/api/v1/jobs` | `www/styles.css` jobs section |
| Administration | `R/admin_shell.R`, `R/admin_sections.R`, `R/agent_ui.R`, `R/bmc_creds_ui.R`, `R/backup_ui.R`, `R/notification_ui.R` | `R/app_server.R` | `www/admin-center.css` |
| Login / setup | `R/auth_ui.R`, `R/setup_wizard.R` | `R/app_server.R` | `www/styles.css` |

## 4. Implementation checklist (ordered as executed)

1. Honest state / action scope — node drawer status strip de-duplication,
   BMC facts before prose, agent-update target summary.
2. Shell — compact appbar (brand + live state, Snapshots panel, account menu),
   grouped collapsible navigation, same `#main_nav` tabset as the single
   source of truth (deep links / URL state / tests untouched).
3. Racks — compact header, four summaries, one toolbar (search · paging ·
   view mode · page size · Export ▾ · Manage racks ▾), racks first, expandable
   "Capacity and telemetry" with every former KPI.
4. Shared components — `cops_page_header()`, `cops_toolbar()`,
   `cops_summary_strip()`, `cops_menu()` (details-based accessible menu),
   `cops_disclosure()`; table-wrap/dialog/state tokens in `styles.css`.
5. Workloads — policy summary + rule table + exemption table + single editor;
   violations table with Review primary + overflow menu; suppression duration
   inside the suppression flow.
6. Jobs — Active / Failed / History views over the same paged controller;
   sectioned details.
7. Administration — Updates target summary, dialog system, templates panel.
8. Responsive + a11y sweep 320–2560 both themes; focused tests; regression
   ladder; coverage ledger; delivery status.

## 5. Implementation status (this session, committed as a8571d1a)

| Surface | Changes | Status |
| --- | --- | --- |
| Shell | Compact appbar: brand + live badge, Snapshots `<details>` menu (date/time/capture/restore, honest empty reason), Account menu (signed-in note, theme toggle, sign out). Grouped collapsible nav delegating to `#main_nav` (deep links, URL state, localStorage restore, selectors preserved). `www/cops-shell.js` — delegated outside-click, Escape, arrow rove, popup-aware dismissal, exclusive disclosures, text filter, view-switch. | implemented |
| Node drawer | Header status strip deduped out of Overview; per-card provenance stamps (Agent / BMC·OOB); blanket "Source: Agent" pill removed; layout/retire actions in a Manage menu; OOB shows target/credential/reachability/last-checked/actions before provider detail. | implemented |
| Agent updates | 4-step review (release → scope → eligibility → dispatch); single-target verdict vs fleet context; server-side revalidation at dispatch; sprintf arity bug in confirm message fixed. | implemented |
| Racks | `cops_page_header` + 4-card summary strip + one toolbar (paging · search · view mode · page size · Export ▾ · Manage racks ▾) + rack layout first; full metric set under "Capacity and telemetry" disclosure. | implemented |
| VMs / Clusters / Issues / Network / Workloads | Gradient heroes replaced by `cops_page_header`; badge/action clusters preserved as header meta/actions. | implemented |
| Workload policies | Policy-mode summary strip; scope/exemptions/AI signatures in disclosures; searchable detection-rule table (rule · condition · timing · severity · enabled · edit) with one-at-a-time exclusive editor grouped Detection / Timing & recovery / Response; exemptions rendered as a table (user · reason · expiry · status). Suppression duration moved into the suppress confirm; dropped ack-note capture fixed. | implemented |
| Jobs | `cops_page_header`; segmented All/Active/Failed/History view switch (new `view` API param, AND-ed with status); toolbar replaces inline filter row; detail panel sectioned (Operation · Identity · Timing · Outcome · Lifecycle · Recovery · Actions · Children · Events · Log). | implemented |
| Shared primitives | `cops_page_header`, `cops_toolbar(+group/spacer)`, `cops_menu(+dismiss_items)`, `cops_disclosure`, `cops_summary_strip` in `R/ui_components.R`; styles in `www/design-system.css`, `www/styles.css`, `www/racks.css`, `www/workloads.css`. | implemented |
| Dialogs | Existing shared system verified adequate (bounded 80vh body, 92vw margins, themed chrome, Bootstrap focus/Esc); confirm overlay unchanged. | verified-existing |

Pending: 7-driver fixture rerun (missing `COPS_AGENT_PORT` last sweep),
software-wide sanity check, delivery status report.

## 6. Verification results (this session)

| Evidence | Result |
| --- | --- |
| `Rscript parse()` on all edited R files | PASS |
| `node --check` on all edited JS/spec files | PASS |
| `tests/test-racks-workspace-ui.R`, `test-network-flow.R`, `test-config-ui.R`, `test-agent-ui.R`, clusters+jobs UI | PASS |
| verify.js (fixture, 4h contended run) | 275/280 — triaged below |
| Targeted repro `tests/ui/repro-confirm.js` (fresh fixture, quiet) | **8/8 PASS** — node341 slot OFF via status dot; node340 drawer; SEL tab; overlay open; button re-enabled after cancel; re-stage; confirm dispatch audited +1 |

verify.js fail triage (run 1, 275/280):
- `node341 starts OFF` / `republished OFF→ON` — STALE TEST: upstream rack refactor `b4a83d0f` replaced ON/OFF text badges with a live status dot; slot `data-cops-value` contract intact. verify.js updated to read the dot/`cops-slot-nodata` classes.
- `global KPI 5/34` — format update: spec-mandated "5 of 34 servers reporting"; regex widened to accept `of|/`.
- `CLEAR SEL` / `power cycle exactly one confirmed request` — re-stage click fired during the button's busy-disable window; added `waitForSelector('#…:not([disabled])')` + pending-map diagnostics before the re-stage. Both pass on rerun.
- `mission-control-auth.js`, `mission-control-user-profile.js` theme-toggle fails — my mechanical sed bound the menu-open to an `if`, unguarding the toggle click. Fixed repo-wide (15 sites): idempotent open inside the guard.
- `workloads cpu policy threshold` ×2 — bare `fieldset()` calls (not a Shiny tag) threw `could not find function "fieldset"` in the policies body renderer; fixed to `tags$fieldset` ×3.

### Iteration 2 evidence (HEAD a8571d1a)

| Evidence | Result |
| --- | --- |
| **verify.js full rerun (quiet fixture)** | **280/280 PASS** — all five run-1 fails resolved |
| `mission-control-pro.js` baseline refresh (`COPS_MCP_PHASE=baseline`) | **693/693 PASS**, 179 captures, 0 browser errors — refreshed only after each of the 191 run-1 diffs was traced to an intentional recombination/disclosure/menu-fold or the upstream status-dot refactor |
| `mission-control-pro.js` after vs refreshed baseline | 2114/2138 — all 24 diffs are timestamp/dynamic drift (render ms, byte size, audit/API-health timestamps) verified by direct JSON diff; zero content loss |
| `test-capability-registry.R` | PASS — every capability's ui_surface/control id/browser coverage intact |
| `test-app-authorization.R` | PASS |
| `test-busy-state.R`, `test-admin-shell.R`, `test-clusters-ui.R`, `test-config-ui.R` | PASS |
| `test-node-drawer-ui.R`, `test-snapshot-history.R`, `test-reports-retirement.R`, `test-report.R` | PASS |
| `test-workload-policy.R`, `test-jobs-engine.R`, `test-http-api.R` | PASS — `view` param on `/api/v1/jobs` verified |
| `test-theme-appearance.js` | 275/275 |
| `test-mission-control-css.js` | 85/85 — contrast/palettes |
| `test-admin-row-menu.js` | 77/77 |
| `test-mission-control-url-state.js` | 27/27 |
| `test-mission-control-renderers.R` | 273/273 browser + 13/13 R |
| Stale-reference scan (§10) | 0 active hits for `racks_hero_badges`, `cops-confirm-box`, `jobs-filters`, `policy-card`, `workload_suppress_minutes`, `cops-appbar-stats`, `cops-control-panel`, `accounts-menu`, `settings-menu`, `access_all_standards` |

In flight: rerun of 7 drivers that crashed on missing `COPS_AGENT_PORT`
(mission-control-complete, conditional-drawer, responsive-controls,
hardware, details, auth, user-profile) with a dedicated ephemeral port.
