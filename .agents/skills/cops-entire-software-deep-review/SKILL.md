---
name: cops-entire-software-deep-review
description: Exhaustively review and safely repair COPS R Shiny application across screenshots, all UI surfaces, code reachability, remote-BMC-only FreeIPMI, operator English, global action feedback, permissions, and performance. Use for full release audits and cleanup.
---

# COPS Whole-Software Deep Review and Repair

## Mission

This is a **software-wide refactor and repair**, not another Config-only style pass. Apply one coherent **Mission Control Pro Light/Dark** experience to every current functional part of COPS, remove *proven* obsolete/orphaned implementation, enforce **remote out-of-band BMC IP for every IPMI operation**, humanize operator text, and make click/navigation feedback reliable without freezing Shiny. All functions and data continue to work.

Read `AGENTS.md`, `RULE.md`, `global_rules.md`, `.agents/skills/cops-mission-control-pro/SKILL.md`, `.agents/skills/cops-ui-data-contract/SKILL.md`, `.agents/skills/cops-theme-persistence/SKILL.md`, `.agents/skills/cops-change-verification/SKILL.md`, `.agent/skills/cops-ui-verification/SKILL.md`, `.agent/skills/cops-full-click-verification/SKILL.md` and `docs/ipmi-oob-migration.md` before edits. Work in the main checkout as current `RULE.md` requires; **no worktrees, extra branches, live changes, restarts, unapproved infrastructure actions or automatic git commit/push**.

**Do not substitute the historical screenshots, the stand-alone HTML preview, or template fixtures for the current rendered application and its authorized data.**

## Screenshot evidence — inspection completed 2026-10-25

All **60 PNG files** in `tests/ui/results/` on `main` were opened and inspected. They include:

- Login/rack entry: `live-login.png`, `live-dashboard.png`, `live-racks.png`, `login-landing-01-login.png`, `login-landing-02-shell.png`, `login-landing-03-racks.png`.
- Current and historical node/BMC/PDU: `live-drawer-clusters.png`, `live-node-drawer.png`, `live-node-drawer-postfetch.png`, `node-drawer.png`, `node-drawer-dark.png`, `node-drawer-light.png`, `node-sel.png`, `maintenance-oob.png`, `maintenance-oob-nocred.png`, `pdu-awaiting-poll.png`, `pdu-drawer.png`, `pdu-not-configured.png`.
- Administration: `agents-updates.png`, `backup-restore.png`, `bmc-credentials.png`, `config-agents.png`, `notification-templates.png`, `rule-editor-steps.png`.
- Jobs/actions: `jobs-main-dark.png`, `jobs-main-light.png`, `job-details-dark.png`, `job-details-light.png`, `live-jobs.png`, `live-fetch-before.png`, `live-fetch-clicked.png`, `live-fetch-after.png`, `live-fetch-jobdetails.png`.
- Workload UI: `workloads-overview.png`, `workloads-processes.png`, `workloads-violations.png`, `workloads-policies.png`, `workloads-ack-confirm.png`.
- Responsive: `responsive-320px.png`, `responsive-375px.png`, `responsive-430px.png`, `responsive-768px.png`, `responsive-1024px.png`, `responsive-1440px.png`, `responsive-1920px.png`, `responsive-2560px.png`, `workspace-perf-final.png`.
- Initial setup: `setup-00-token.png`, `setup-01.png` through `setup-09.png`, `setup-09-final.png`, `setup-10-final.png`, `setup-11-login.png`.

### Findings visible in screenshot evidence — issues to verify in live renders

1. **UI inconsistent across feature modules:** rack/dashboard/light cards, agent updates/credentials/dark panes, PDU/node drawer, flat Workloads tables, and setup wizard use different navigation density, borders, typography, controls and status chips. Unify *both* appearance modes.
2. **Racks controls overflow/compete:** `live-dashboard.png` and `login-landing-03-racks.png` show the rack layout note and PDF/action buttons cramped/overlapping at some widths. Use responsive toolbars, preserve page size, paging, the full 42U/rack data and exact actions.
3. **Mobile appbar consumes most of first viewport:** `responsive-320px.png`, `responsive-375px.png`, `responsive-430px.png` stack snapshot/time/Capture/Restore/Logout controls vertically. Prioritize identity, status and Menu; move secondary actions into an accessible overflow/drawer while keeping them reachable.
4. **Modals are inconsistent:** node operations and PDU occupy large modal layers and have different nested tab treatments; `config-agents.png` shows a narrow, high-tall cluster group form; all need standardized widths, scroll containers, sticky appropriate footer and keyboard handling. Preserve every datum.
5. **Workload text is raw/internal:** `workloads-policies.png` and `workloads-violations.png` show inconsistent form widths and condensed/raw policy language; source `R/workload_ui.R` literally formats `%s (%s)`, `severity %s · dry_run %s` and an all-lowercase read-only dump. Replace with professional English; don't change IDs or values.
6. **Jobs detail hierarchy needs work:** `job-details-dark.png`/`job-details-light.png` place many properties on one unstructured text line, while long `jobs-main-*.png` tables run for large vertical distances. Use consistent field-label pairs and bounded pagination; no lost columns, log lines or events.
7. **Alerts and source statuses matter:** `node-sel.png` includes a disconnected notice; `pdu-awaiting-poll.png` and `pdu-not-configured.png` distinguish uncollected/not configured. Keep precise failure/no-data semantics, do not mask with spinners or fake zeroes.
8. **Screenshots have historical variants:** some show an old top-level Reports tab; other current code puts Reports under Administration. `setup-09-final.png` and `setup-10-final.png` show different wizard counts. Classify each screenshot as current/legacy before retaining or deleting. Never infer runtime status from timestamps or fixtures.
9. **Coverage gap:** committed screenshots do not fully cover every current Clusters, VMs, Hardware Issues, Network Discovery, Documentation, CAS/role view and all Administration sections in both appearances. Generate **new actual Shiny screenshots** and regression assertions for missing surfaces.

## Hard gate 1 — inventory / orphan and deleted-feature cleanup

- Build a **reachability graph** starting from `app.R`, `R/app_sources.R`, `R/cache.R::cops_asset_manifest`, lazy UI renderers, dynamic `cops_source()`, Shiny input/output handlers, `www/` JS/CSS, `bin/` executables, scripts invoked by system units or release tooling, API routes, scheduled jobs, tests and package entry points.
- Tag every candidate as `active`, `dynamic`, `external entry`, `migration/compatibility`, `test-only`, `historical documentation`, or `proven orphan`. `grep` alone is insufficient (dynamic R symbol lookup and JavaScript selectors may load at runtime).
- For every proposed removal: produce file/symbol, references, consumer trace, last use/evidence, risk, rollback and tests; replace any still-called retired API with explicit honest `unsupported` only when compatibility requires it. Preserve DB/migrations/audit evidence.
- Remove **only confirmed** orphan code, retired feature UI tabs/menus, selectors, obsolete CSS overrides/JS handlers, unused assets and duplicated helpers; update source lists/manifests, docs, tests, SVGs and screenshot baselines together.
- Require zero unexplained stale code/UI references and full fixture/browser regression. Do not delete current data or production artifacts.

## Hard gate 2 — **IPMI/BMC exclusively over remote OOB BMC IP**

Desired invariant: **every current IPMI transaction** (inventory/BMC identification, power status/control, SEL read/clear/archive, sensors, FRU, chassis, DCMI, SDR, SOL) goes from the **COPS management plane** through `CopsOobProvider`/`CopsFreeIpmiAdapter` via an explicitly verified, bound **remote BMC IP**. No IPMI execution (including discovery) on Target Agents. Target Agents remain responsible for OS/workload/Slurm-native facts, **not IPMI**. SNMP continues for non-server infrastructure.

Source-specific findings requiring fixes:

- `R/services/freeipmi_service.R` already enforces remote LAN/IPMI drivers and typed adapter calls. **Keep and harden** this single execution boundary.
- `agent/cops_agent/bmc_detect.py` still invokes `ipmitool -I open lan print` for BMC identity; `agent/cops_agent/heartbeat.py` consumes its result. This **violates the requested no-agent-IPMI scope** despite the rest of the agent hardware collector returning unsupported. Design a safe identity/binding migration BEFORE retiring this probe. Never guess BMC IP from hostname or scan unapproved subnets. Use operator-assigned `bmc_ip_assigned`, canonical inventory/registry, explicit OOB map/bindings, and authorized management-side metadata. Preserve previously verified identity history as provenance, not as implicit execution fallback.
- `R/services/oob_service.R::cops_oob_endpoint()` currently includes `agent_bmc_ip` as a route fallback. Remove reliance on fresh agent discovery and establish a trusted, explicit, validated canonical OOB binding authority. Review existing legacy mappings and data migrations to avoid orphaning assets.
- `R/services/sel_service.R` retains `oob_first`/`agent_first`/`agent_only` modes and agent read/clear calls when collection mode isn't `enabled`; **eliminate the in-band IPMI fallback in the supported runtime**. Preserve safe read-only handling for historical records, but never dispatch current SEL clear to an agent. Exactly-once clear with explicit authorization, confirmation, archived evidence, stable request IDs, post-clear OOB verification, journal and audit; timeout/unverified must not reissue a destructive command.
- `R/site.R` currently defaults `oob_collection="enabled"` but still supports `shadow`/`disabled` migration states; review deployed config and make the allowed semantics consistent with OOB-only enforcement. Never allow `disabled` or other configuration to **fall back** to in-band; fail explicitly.
- Search every `ipmitool`, `/dev/ipmi`, `-I open`, `IpmiInband`, `agent_read`, `agent_clear`, `local_ipmi`, `sel_source`, power and `/api/v1/sel` reference across agent, R, CLI, docs, tests and packaged outputs. Search comments/docs as well as runtime. **Migrate active execution and correct stale documentation**; historical records remain historically labeled, never rewritten.
- No raw secrets in argv, environment, logs, browser, errors, screenshots or exports; retain root-only temp conf 0600. Guard IP ranges, transport flags, errors and capability checks; test read-only mock FreeIPMI all ops and unavailable/retry paths. Live verification **read-only only on one expressly approved BMC asset**; no real power/SEL clear/reset/power-cycle from tests.

Deliver an auditable call graph `UI -> authorization -> service -> OOB adapter -> bound BMC IP` for **each IPMI feature**, negative tests proving agent cannot invoke IPMI, and back-compat inventory migration tests.

## Hard gate 3 — full-app UI/UX standardization

Use Mission Control Pro Light + Dark and existing Brand Kit. **Not Config only.** Enumerate all currently reachable top-level tabs from `app.R`, every nested tab/drawer/dialog/setup/login/errors, and permission-gated states. Current `main` tabs include Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation, Config; Reports now inside Config.

Standardize: appbar & responsive navigation; page title/description; one shared panel/card/KPI/header; buttons by intent (primary, secondary, destructive, warning, icon); native/selectize dropdown sizing/menu portal/focus; search/filter toolbars; dense table typography, sticky headers, responsive internal scrolling, sorting/pagination, accessible status, date/time, empty/error/busy badges; diagram legends; full-size drawer/modal layouts. Improve minimalism **without removing field/column/action/tooltip/legend, capability gate or chart**, and never replace real values with mock data. Reserve semantic status colors; honor `R/color_scheme.R` custom palettes separately from appearance.

Authoritative frontend entry points: `app.R`, `R/*_ui.R`, `R/admin_*.R`, `www/styles.css`, `www/design-system.css`, `www/theme.css`, `www/admin-center.css`, `www/racks.css`, `www/clusters.css`, `www/node-drawer.css`, `www/issues.css`, `www/network-topology.css`, `www/workloads.css`, `www/docs.css`, `www/reports.css`, `www/cops-paged-table.js`, `www/cops-assets.js`. Inspect all other active feature assets too. Restore working role/permission state and URL deep links.

## Hard gate 4 — English display layer, not key mutation

- Curated display registry at `R/display_labels.R` and JS mirror `www/display-labels.js` plus domain-level policy labels. Centralize and extend them; keep client/server mapping and test fixtures synchronized.
- **Specific bug:** `R/workload_ui.R` emits `login_cpu (cpu)`, `severity HIGH · dry_run no`. Replace with:
  - **Login-node CPU usage** (or configured curated name)
  - **Severity: High · Enforcement: Active** for `dry_run=false`; **Mode: Dry run — no enforcement action** if true (distinguish notification settings separately)
  - readable descriptions, threshold, units, duration and actions in natural English.
- Show IDs/hostnames/IP addresses/service names/Slurm commands only where identifiers are necessary: named fields, technical detail, diagnostics, copy/export and audit provenance. **Do not alter** YAML, JSON, SQL, API keys, stable IDs, CSS selectors, URIs, event types, code, shell commands or saved data to remove underscores.
- Replace user-facing raw IDs, `dry_run`, `login_cpu`, `null`, snake_case and broken punctuation across all UI, notifications, rendered emails, report captions, validation errors, tooltips and toasts. Preserve identifiers under a deliberate Technical ID/Advanced details field when needed. Check English grammar, sentence case, capitalization of CPU/GPU/RU/BMC/Slurm, pluralization, accessibility names.
- Add fail-safe display-format tests that inject every policy ID, enum, event field and dynamic server-generated status.

## Hard gate 5 — global busy feedback **without global blocking**

- `www/action-busy.js` currently only handles opt-in `[data-cops-busy="action"]`, sets an immediate spinner, disables and resets after a fixed 30 s timer; `cops_action_button()` opts in. This is **not** robust lifecycle coverage or global navigation progress.
- Build one shared action lifecycle: idle -> submitted -> running/progress -> succeeded/failed/cancelled/timed-out, driven by an ack/job/request ID from Shiny + server rather than re-render or a timer alone. Use unique operation keys to coalesce duplicate clicks at **both client and server**, idempotency for mutating APIs/jobs, and current session/user ownership.
- Immediately acknowledge click visually (low-cost pressed/busy affordance). Delay spinner display ~150–250 ms to prevent flicker for near-instant navigation; never block the whole page. Use inline button spinner/status or a section-specific slim loading indicator, with ARIA live text and `aria-busy`. Keep other tabs/panels usable during a long job and expose progress/cancel only where supported.
- For navigation, use scoped lazy-pane skeleton/inline indicator and latest-selection-wins request handling. Never launch parallel duplicate backend queries on rapid clicks; don't disable unrelated nav permanently. For settings/dropdowns only show busy state on actual async/apply operations, **not passive keystrokes**. Require explicit confirm before destructive operations and no duplicate requests on double-click or slow network.
- Release busy on server success, error, validation failure, permission denial, cancellation, navigation away, logout, disconnect and retry; after timeout, show `Result unknown — check Jobs` for an operation that might have executed, never automatically reissue destructive actions.
- Preserve Shiny event ordering: don't disable buttons before input binding sees click. Handle dynamically injected DOM/accessible keyboard events without duplicate handlers/spinners after re-render. Do not create unbounded timers, MutationObserver storms, synchronous blocking or full-screen overlays.
- Test rapid clicks, delayed/failed responses, re-render, concurrent independent operations, offline recovery and one-job-only creation. Reuse `www/confirm-modal.js`, `R/node_ui.R::cops_action_button`, `R/job_store.R`, Shiny job/event plumbing; no ad hoc per-tab loaders.

## Verification gates

1. Evidence table for **each** screenshot and rendered feature: `path | historical/current | surface | finding | severity | frontend source | before/after screenshot light+dark | role | verified`.
2. UI inventory: **every** visible original data field/control remains, unless retired with proven zero active references. `Racks` remains physical/RU faithful; `Not placed` correct; no false zeros, statuses or colors; retain report/HTML/PDF, Slurm, CSV/JSON, full node & PDU contents.
3. Source reachability/removal ledger and runtime negative-reference check.
4. Typed OOB call graph and zero-agent-IPMI proof including agent identity discovery.
5. English-label/semantic tests for policy modes and user-visible labels, with separate preserved machine identifiers.
6. Job/idempotency instrumentation and fixture-based browser full-click tests for double-click and retry behaviors.
7. Run R parse, JS syntax, Python tests; `tests/test-freeipmi-adapter.R`, `tests/test-oob-collect.R`, `tests/test-oob-provider.R`, `tests/test-sel-service.R`, `tests/test_agent_bmc_detect.py` (update to no-IPMI guarantee), `tests/test_hardware.py`, `tests/test_transport_retirement.py`, workload/policy tests, `tests/test-mission-control-css.js`, `./bin/cops-ui-verify`, `./bin/cops-sanity-check`, other affected tests.
8. Playwright real Shiny screenshots in light/dark desktop (1920/1440), tablet (768) and mobile (390/320); all nine main tabs, **every** subtab, setup/login, dialogs/drawers, roles and edge states. No JS console errors, no unintended scroll/clip, no missing source-backed data, keyboard/focus contrast checks.
9. Maintain performance: baseline vs after p50/p95 first meaningful paint, tab activation, table interaction, CPU/memory, network request count. Don't make a style refactor spawn additional fleet polling.
10. Stop and report `UI NOT VERIFIED`, `OOB NOT VERIFIED`, or `REGRESSION` when proof is missing. Never assert real BMC power/SEL actions work without approval and live validation. Implementation changes remain uncommitted for user review.

## Expected SWE handoff

Provide, in order: comprehensive initial audit; severity-ranked issues with screenshot/file/line references; safe phased plan; code diffs to fix; obsolete-code removal evidence; source-to-UI parity matrix; OOB call graph and negative tests; proof for global click states and humanized labels; before/after light/dark screenshots; executed commands/results; known residuals. Continue through all phases, not one tab.
