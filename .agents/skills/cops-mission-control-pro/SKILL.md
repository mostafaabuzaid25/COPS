---
name: cops-mission-control-pro
description: Apply Mission Control Pro dark/light visuals to COPS R Shiny without dropping, replacing, misrepresenting, hiding or de-wiring any live information, data visualization, permission, export, interaction, or workflow.
---

# COPS Mission Control Pro — Lossless UI Implementation Skill

## Goal and hierarchy

Re-skin the **existing COPS R Shiny** application as Mission Control Pro in **both light and dark** modes. Not a framework rewrite, backend rewrite, or simplified demo. Source-of-truth precedence:

1. `AGENTS.md`, `global_rules.md`, `RULE.md` and repository safety policy.
2. Actual `app.R`, `R/*_ui.R`, `R/app_server.R`, `www/*`, API models, current role/capability filters and live authorized data.
3. Existing skill contracts: `.agents/skills/cops-ui-data-contract/SKILL.md`, `.agents/skills/cops-profile-contract/SKILL.md`, `.agents/skills/cops-theme-persistence/SKILL.md`, `.agents/skills/cops-change-verification/SKILL.md`, and `.agent/skills/cops-ui-verification/SKILL.md`.
4. `COPS_Brand_Kit_v1.1/COPS_AI_Agent_Brand_Brief_v1.1.txt` and `COPS_Brand_Kit_v1.1/tokens/cops-brand-tokens.css`.
5. The previously shared Mission Control Pro Light/Dark interactive preview, **visual reference only**. It is a mockup using synthetic sample values, not a complete functional specification. If available, inspect its appbar, horizontal tabs, cards, racks, tables, network view and node drawer.

**The existing production-app UI and its actual source-backed data always win if the preview omits, simplifies, invents, or contradicts a feature.**

## Absolute zero-loss preservation contract

- Preserve **every** existing visible field, source-backed value, status, units, time, source provenance, badge, description, tooltip, legend, chart, table cell, report, node/rack detail, click path, nested tab, annotation, empty state, warning, error and stale-data indicator.
- Preserve interaction contracts: Shiny input/output IDs, observer/event triggers, URL tab state, routing, role/capability decisions, sorting, search, filter, pagination, scroll position where applicable, modals/drawers, keyboard interaction, lazy loads, downloads, exports and access-gated actions. Do not replace real controls with static lookalikes.
- Retain raw detail accessibility. Compact or reflow panels responsively, but **never silently suppress data**; if truncation is necessary, provide full-value access. Do not remove columns to fit a viewport. Internal horizontal scrolling is fine for dense tables and rack grids.
- No fabricated numbers, demo charts, placeholder nodes, hard-coded statuses, mock data, fake online signals, interpolated missing data or synthetic telemetry in actual COPS.
- Keep `0`, unknown, absent, stale, offline, retired, uncollected, unplaced, null and not-applicable semantically distinct. Never render unavailable telemetry as 0%.
- Preserve current API-first collection architecture: server telemetry from Target Agents, infrastructure (PDU/network/UPS/etc.) from SNMP, unchanged service/API contracts. Do not bring back SSH collection.
- Retain canonical one-Profile and one-Location UI, server/asset/placement truth, `Not placed` inventory representation; never reintroduce retired alternate classifications or the obsolete Unracked tab.
- Never change auth, RBAC, backend business rules, DB schema, API contracts, telemetry thresholds, color-scheme meaning, Slurm semantics, BMC semantics, job lifecycle, PDF/report output or reverse proxy to achieve a styling goal.

## Mandatory before/after inventory

**Before editing**, enumerate every role-dependent view, currently reachable control, data item, UI field, and API/read-model source. Record a matrix:

`surface | role | source file/output/API | exact visible field/unit | semantics | controls/actions | export | existing screenshot | new screenshot dark | new screenshot light | verification`

Include at least the following source-verified surfaces (expand beyond this list when current code has more):

- **Global shell**: login/CAS, COPS brand/appbar, snapshot badge, time machine, alert banners, logout, sticky horizontal top navigation, deep-link/URL state, responsive menu.
- **RACKS**: hero/badges/KPIs, Overview/Scheduler/Health/Power state/Thermal/Power draw/CPU/GPU modes, 42U-style rack rows (actual rack heights), RU labels, state and hardware/profile colors, cluster badges, PDU side rails, rack power, paging, 2/4/6/8 page sizes, search, add/remove controls, color/print PDF exports, node selection.
- **VMs**: all conditional virtualization-host evidence, VM listings/details and permissions.
- **CLUSTERS**: scope and state controls, cluster overview cards, scheduler node state and capacity table, active jobs with all columns, selectors, KPIs.
- **USERS & WORKLOADS**: Overview, Active Users, Processes & Workloads, Violations, Warning Center, Policies, user cards, notices and reputation/credit evidence.
- **Hardware Issues**: consolidated SEL events, severity counters, affected assets, timestamps, search/filter/collect, error/recovered/informational states and node links.
- **Network Topology**: discovery hero/KPIs, subnet/node/class/search filters and CSV/JSON; Topology, Subnets, Interfaces, Routes, BMC, Health / Findings; expanded network-tree details, all edge and node metadata.
- **REPORTS**: data center and network reporting pages, generation status, HTML/PDF actions, source timing and lifecycle evidence.
- **JOBS**: lists, active badge, lifecycle/details, filters, stdout/log context, permitted actions and information.
- **DOCUMENTATION**: entire navigation/content/search/links.
- **Config/Administration**: existing admin nav groups, Fleet/Agent Enrollment/Updates, inventory, BMC bindings, Collection, Auth & Security, Activity/Audit, Backups, Time Machine, API Health, Communications (Overview/Rules/Deliveries/Templates/Routing), Appearance presets, color editors, pending changes, validations and saves.
- **Node operations drawer**: identity/hostname/profile/rack/RU/cluster, power/health/Slurm/Agent/BMC badges, source + freshness, Overview, Agent, role-specific Cluster/Activity/Virtual Machines, History, Topology, Group/Cluster / Groups, Jobs, Services, SEL, Maintenance and existing controls. Keep topology/GPU/CPU/SMP visualizations and full metadata.

The list above is a **minimum**, not permission to omit anything else. If a live field isn't in the preview, preserve it anyway.

## Mission Control Pro design tokens

| UI token | Dark | Light |
| --- | --- | --- |
| canvas | `#0B1017` | `#F3F7FB` |
| main surface | `#121923` | `#FFFFFF` |
| elevated surface | `#192330` | `#F9FBFE` |
| border | `#2B394A` | `#D9E3EF` |
| text | `#F4F7FB` | `#172638` |
| muted text | `#9AA9BC` | `#61768D` |
| active/accent | `#3B82F6` | `#2463D8` |
| focus | `#6EA8FE` | `#6EA8FE` |

Official brand red `#D9252A` and blue `#155EEF` remain in the existing two-unit rack mark. **Appearance tokens are not data palettes.** Preserve Slurm-state, health, canonical profile/hardware, cluster and numeric metrics in separate color namespaces as defined by `R/color_scheme.R` and the Brand Kit. Never replace custom/user-selected palette values when changing dark/light. Never infer health/state solely from the theme accent.

Visual language: a restrained sticky top bar and horizontal nav; compact hero panels, KPI strips, bordered cards, legible accessible high-density tables, rack chassis with thin profile edges/state badges and power header; consistent node full-screen workspace; typography Inter/system-ui for UI and JetBrains Mono/monospace for identifiers/data; 6–10 px radii, 8/12/16/24 px spacing, subtle shadows, WCAG AA contrast, distinct primary/secondary/destructive buttons, visible keyboard focus, reduced motion. Avoid ornamental animations or information-reducing charts.

## Implementation guardrails

1. Audit CSS ownership and cascade: `www/theme.css`, `www/design-system.css`, `www/styles.css`, `www/racks.css`, `www/clusters.css`, `www/network-topology.css`, `www/node-drawer.css`, feature CSS, and `www/brand/`. Prefer one authoritative token source with documented load order, minimal scoped overrides, no growing pile of `!important`.
2. Map theme variables to existing `--cops-*` and `--cops-ds-*` tokens; keep `html[data-theme=light|dark]` compatible with Shiny and authenticated lazy feature loading. Keep identity/data colors independent.
3. Fix `www/theme.js` persistence: existing script writes a `cops-theme` localStorage preference but initializes from DOM, and `app.R` initially forces light; restore preference before first paint, prevent flash, respect user selection, make aria pressed/labels accurate and re-bind through Shiny updates.
4. Preserve all existing input IDs, selectors, observers, modal focus/escape, lazy `uiOutput`, loading behaviors and API data wiring. Change only frontend style/markup as required, not business semantics.
5. Preserve physical rack geometry, rack height/RU labeling, zero-U vertical PDU and mounted PDU distinction, original legend color scales, topology relationships, and conditional node tabs. Do not restructure values or aggregate away per-node facts.
6. Retain table fields, order where contracted, full-value inspectability, sorting, filters, exports and server pagination. Preserve charts' unit, range, source, no-data representation and the difference between absolute and percentage metrics.
7. Keep appearance choice separate from the `color_scheme` custom/preset save/reload logic (which updates Slurm, health, profile and metric colors via the R engine). Do not regress previously fixed theme persistence.
8. Verify both normal and restricted roles; every control must still reach its existing authorized operation. Never test real destructive actions.

## Mandatory application URL delivery and no-Config-only completion

The current main branch exposes nine top-level tabs: Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation and Config/Administration. Reports are inside Config. Inspect and restyle **all** reachable role-dependent pages, nested tabs, dialogs, Node/PDU drawers, Login and Setup, not only Config or a shared CSS file. Record complete data/interaction parity and actual light/dark screenshots for every surface.

The user must see the changed **real application** at https://cops.case.edu/ or a verified approved app URL, after successful isolated fixture testing and a separately authorized release using the existing deployment path. Code in GitHub, test fixtures, or a standalone preview do not prove live visibility. After release verify deployed revision, authenticated browser rendering of every tab, responsive/light/dark interactions, Shiny WebSocket, asset versioning and zero console errors; read-only UI observation only, not live-node testing or destructive hardware actions.

Never deploy/restart or alter reverse proxy/production infrastructure without explicit external-system approval and authorized access. If absent, report `IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED`, exact tested revision and blockers; do not claim complete. Full rules: `RULE.md` §24 and `docs/prompts/COPS_SWE_SOFTWARE_WIDE_DEEP_REVIEW.md`.

## Required validation / acceptance

Use `.agent/skills/cops-ui-verification/SKILL.md` and `.agents/skills/cops-change-verification/SKILL.md` as binding verification procedures. Check parses + `node --check`, targeted R tests (including `tests/test-racks-workspace-ui.R`, `tests/test-clusters-ui.R`, `tests/test-node-drawer-ui.R`, `tests/test-theme-state.R`, `tests/test-notification-ui.R`, `tests/test-http-api.R`), `./bin/cops-ui-verify`, then `./bin/cops-sanity-check` where available. Report **actual** results.

Fixture-based Playwright screenshot/DOM parity for every workspace **in both modes** at 1920×1080, 1440×900, ~768px and ~390px, plus zoom and keyboard-only. Test representative idle/mixed/allocated/down/drain, stale/offline/not-collected, no-data vs 0, role/permission states, custom palettes, reload and deep links. Inspect all drawers, tables, chart legends, long hostnames and high-volume synthetic fixture pages for clipping, lost fields and errors. No body overflow beyond intentional internally scrollable tables/rack canvases, no FOUC, no browser console/page errors, no false statuses.

**Done only when** every live COPS fact, action, export, permission, and visualization is preserved and both appearances are browser-verified. If any UI or test cannot be checked, mark `UI NOT VERIFIED` with concrete blockers. Do not commit/push/merge implementation changes automatically. Publish only through an explicitly authorized existing deployment procedure; never modify live infrastructure or run destructive tests solely for verification.