# SWE Max / Codex / Devin — COPS Whole-Software Remediation and Browser-Visible Delivery

> **Supersession note (2026-10-30, main @ 0a661ff):** This prompt is a
> historical work order; the canonical method is now
> `.agents/skills/cops-software-wide-deep-review/SKILL.md` (single
> workflow + `references/` docs). Dated claims below already repaired in
> `main` — verify, do not re-fix:
>
> - line ~54: `sel_service.R` `agent_first`/`agent_only` execution paths —
>   **removed** (in-band IPMI purged, commit `320ebd0a`, 2026-10-25);
>   `CopsSelService` is OOB-only with no agent lane. `bmc_detect.py`
>   in-band `ipmitool` probing is likewise purged (cache-only detection).
> - line ~70: `R/workload_ui.R` raw `login_cpu (cpu)` / `severity HIGH ·
>   dry_run no` — **fixed** (`cops_display_label`, "Dry-run mode: On/Off").
> - line ~76: `www/action-busy.js` blind 30 s reset — **replaced** by the
>   request-correlated busy contract (server ack/job/request id).
> - `cops_oob_endpoint()` no longer treats `agent_bmc_ip` as a route
>   fallback — diagnostic metadata only (commit `6889065f`).
>
> Still-current policy confirmed: OOB FreeIPMI is the only BMC transport
> (read-only sweep + operator-triggered control), racks.csv is a
> controlled 4-column export of registry placement truth, main-only
> fixture verification with no canary/live-node gates, and the §24
> authorized-URL delivery gate.

**Status: IMPLEMENTATION MANDATE. Do not stop at an assessment, a CSS token patch, a Config-only redesign, or a static HTML preview.**

Repository: `mostafaabuzaid25/COPS`. Follow the release-evidence rules in `.agents/skills/cops-software-wide-deep-review/SKILL.md` (the former `RULE.md` §24 ladder), current `main` checkout only, no parallel worktrees. Existing COPS R Shiny/API architecture stays in place. All **authorized** runtime data and all current functionality must survive. User wants the finished UI visible at **https://cops.case.edu/** or the verified approved application URL.

## Read first

1. `AGENTS.md`, `global_rules.md`, `HANDOVER.md` and multi-agent ownership/status.
2. `.agents/skills/cops-software-wide-deep-review/SKILL.md` (primary), `.agents/skills/cops-mission-control-pro/SKILL.md`, `.agents/skills/cops-ui-data-contract/SKILL.md`, `.agents/skills/cops-change-verification/SKILL.md`, `.agent/skills/cops-ui-verification/SKILL.md`, `.agents/skills/cops-theme-persistence/SKILL.md`, `.devin/skills/cops-copy-polish/SKILL.md`.
3. `docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md` plus **all current** PNGs under `tests/ui/results/`. Prior review counted 60; re-enumerate, don't assume old snapshots represent the current app.
4. The actual implementation: `app.R`, `R/app_server.R`, `R/app_sources.R`, `R/cache.R` asset manifest, all relevant `R/*_ui.R`, `www/*.css`, `www/*.js`, OOB/SNMP/Agent services, API routes and current deployment scripts/config. Current source and real fixture DOM are authoritative; preview mockups are visual references only.

## Objective and completion bar

Perform the **entire** deep review, code repair and UI rework, test it, and prepare/perform **authorized** browser-accessible application delivery through the existing deployment path. Continue through all applicable pages rather than ending after one module. A site link or GitHub merge alone is **not** proof of deployment.

Do not report **DONE / COMPLETE / FIXED / PRODUCTION READY** until:
- Every reachable UI surface listed below is redesigned and passes field, interaction, accessibility, responsiveness and both-theme parity against the baseline using isolated fixtures.
- All five code-remediation domains below have evidence and regressions.
- Existing release procedure has published the tested build **with external-system authorization**, and an authenticated read-only browser has confirmed the deployed revision and the UI on every accessible tab at the approved URL.

If release permission, deployment capability, or site-browser access is missing, implement and test all possible code changes, then report **IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED**, exact blocker, SHA, uncommitted diff, verified coverage, remaining deployment steps. **Never falsely claim live publication.**

## Full screen coverage — no Config-only stopping point

Author a canonical `view manifest` by enumerating dynamically rendered modules and role-capability scopes from source. Minimum:

| Area | Screens / must preserve |
|---|---|
| Racks | all 8 visual modes, KPIs, page controls, RU slot geometry, 0U PDU rails, power, state and cluster signals, node clicks, CSV/PDF exports |
| VMs | conditional virtualization surfaces, inventory, properties, state, VM detail and actions |
| Clusters | Slurm nodes/partitions/jobs/users/capacity, filters, cluster cards, status, errors and all table columns |
| Users & Workloads | Overview, Active Users, Processes & Workloads, Violations, Warning Center, Policies, user card, credit/warnings and audit |
| Hardware Issues | SEL event grouping, severity, affected nodes, timestamps, filters and source/freshness |
| Network Topology | Topology, Subnets, Interfaces, Routes, BMC, Health/Findings, graph/tree, connected edges and exports |
| Jobs | full history and active jobs, progress, filters, details/events, logs and authorized controls |
| Documentation | content, navigation, search, code blocks, links, reader, public documentation |
| Config / Administration | Overview, Inventory, Agent Fleet/Enrollment/Updates, BMC credentials/bindings, Collection, Identity/Auth/Security, Audits, Backup/Restore, Time Machine, API health, all Notifications, rules, templates, reports, appearance/color scheme |
| Every shared surface | login/CAS/setup, navigation/topbar, alerts/toasts, time machine, Node/Agent/PDU/VM drawers, maintenance/SEL, GPU/CPU diagrams, charts, filters, long tables, forms, modals, permissions, error/empty/loading/stale states |

Current `app.R` has **nine** top-level tabs. Reports belong inside Admin; do **not** re-add a retired Reports top-level tab. Include any extra pages discovered at runtime. Explicitly test with all roles needed to reveal their authorized screens. The page must not lose a single available field or operation for its authorized user.

## Workstream 1 — Orphan and retired code cleanup

Trace sources, hooks, callers, `uiOutput/renderUI`, JS selectors/listeners, lazy bundles, CSS selectors in DOM, API consumers, CLI tools, feature flags, migration readers, inventory, test-only code, historical records and public dependencies. Record `path:line / classification / references / why removable / behavior parity / rollback`.

Delete only **proven** unreachable implementations; protect historical provenance, compatible migrations, documented external APIs and dynamically loaded modules. Clean duplicate CSS/JS and obsolete UI navigation; never delete live features merely because a screenshot is old. Run full stale-reference search and integration tests after deletion.

## Workstream 2 — OOB-only IPMI / SEL

All active IPMI hardware/status/control paths: canonical operator-verified BMC binding and credentials -> management-side FreeIPMI adapter -> remote BMC IP. No Target Agent/SSH/node OS/in-band local devices or guessed endpoints.

Inspect `R/services/freeipmi_service.R`, `oob_service.R`, `oob_collect_service.R`, `sel_service.R`, `bmc_service.R`, `R/api/routes_bmc.R`, `R/collect.R`, `R/api_client.R`, `R/ssh.R`, `bin/cops-*` OOB/SEL scripts and Agent BMC modules. The known `sel_service.R` legacy agent-first/agent-only execution paths must become unreachable for live reads/clears in **every configuration**, with a tested compatibility migration and retained historical data. Agent BMC IP detection provides **candidate metadata**, never an unverified executable endpoint.

For read-only actions preserve timestamps, source status, partial/stale/no-collection distinction and bounded retries. For controls preserve auth/RBAC, confirmation and nonce, archive-before-SEL-clear, exactly-one execution, idempotent jobs/audit, error and no-double-dispatch safeguards. Test positive and failure paths with **mock FreeIPMI only**. Never invoke real power/SEL-clear/console/firmware changes as a test.

## Workstream 3 — Mission Control Pro, beautifully consistent in dark and light

Implement one elegant minimal enterprise operations UI across **every** screen. Use the existing theme palette and COPS brand; preserve distinct semantic colors for Slurm states, hardware types, clusters and numeric metrics.

Centralize components and styling: responsive appbar, tab navigation, page header, KPIs, cards, dense but readable data tables, headers/pagination/filters, checkboxes, dropdowns/selectize, buttons (primary/secondary/danger), tooltips, forms, dialogs, contextual menus, loading/empty/error states, toasts and node/PDU drawers.

Avoid excessive all-caps microtext, 3 stacked nav rows, unusable giant job tables, page-wide horizontal overflow, arbitrary large blank areas, hidden toolbars, overlapping modals and dense uncontrolled CSS `!important` overrides. Use 14+ px body text, restrained radii, consistent contrast/focus, viewport internal scrolling for rack/table details, and preserve data access via row details and exports. **Do not replace real data with synthesized charts or mock widgets.**

Run comparison at 320, 375, 390, 430, 768, 1024, 1440, 1920 and 2560 widths. Confirm dark/light persistent switching and authenticated dynamic assets; the entire app (not only Config) must match the design system.

## Workstream 4 — Proper English everywhere, no raw machine-token leakage

Current actual bug: `R/workload_ui.R` prints raw `login_cpu (cpu)` and `severity HIGH · dry_run no`. Render **Login-node CPU usage** and **Severity: High · Dry-run mode: Off**, with immutable source IDs and booleans.

Review R-generated UI, JS-rendered rows, emails, notifications, rules, toasts, tooltips, dropdowns, error/empty states, reports and charts. Centralize display labels via `R/display_labels.R` and `www/display-labels.js`, reconcile `cops_humanize_id`; preserve precise hostnames, opaque job/policy IDs in explicit ID fields, code, API payloads, export raw values, machine logs and permissions. Add browser DOM and round-trip label tests.

## Workstream 5 — Truly global nonblocking click feedback

`www/action-busy.js` only covers opt-in buttons and has a blind 30-second reset. Implement a shared per-action lifecycle that gives **immediate** feedback on actual async clicks, duplicate-submit guard, correct Shiny event ordering and server-side idempotency, scoped `aria-busy` and completion/denied/error/timeout handling, plus safe retry/reconciliation. Keep other screens and navigation usable. Instant client tabs do **not** need a spinner; lazy network-backed content gets a local skeleton/loading signal without freezing the page. Test multiple clicks/Enter, two sessions, slow jobs, navigation-away, modal confirmation, Shiny re-render and disconnect.

## Execution — continue until ALL workstreams and surfaces are handled

**A. Baseline**: check multi-agent work ownership and `git status`; catalog screenshot/role/module/capability/click/data inventories. Capture actual main fixture before-screens in both modes. Audit app asset-load and route maps.

**B. OOB hardening**: fix each executable alternate IPMI path; add mock positive/negative tests, no live devices.

**C. Shared UI system**: update reusable CSS/JS/R components, fields/labels and busy action controller with narrow stable contracts.

**D. **All** nine top-level workspaces**: migrate page by page, including every modal/nested role-based view, drawers, setup/login, reports/notifications. For each page do not advance the completion row until both themes, data parity and click flows have evidence. Work through *all* pages before presenting a final completion report.

**E. Dead-code purge**: remove only proven unreachable artifacts; add stale-ref and behavioral regressions.

**F. Fixture verification**: parse all modified R/JS/Python; run affected unit/integration, OOB mocked controls, theme, UI copy, action-busy, API, `./bin/cops-ui-verify`, `./bin/cops-sanity-check`; include screenshot diff, console/page errors, page overflow, performance (first paint, time to usable, click response, tab change) and full role/viewport coverage. Produce precise actual counts; don't claim passes for unexecuted tests.

**G. Authorized URL publication and visual smoke**: identify existing deployment command and configured canonical frontend URL, exact tested Git/build SHA, backup and rollback. Verify the responsible operator's **explicit external deployment approval**, credentials/access, backup and non-disruptive method before publishing. Do not touch proxy/system/network/BMC or restart services except within a specifically authorized existing deployment. After publication, open the actual authenticated app at **https://cops.case.edu/** or verified approved app URL and visually smoke every reachable tab both themes with read-only interactions. Verify served revision, CSS/JS cache-busting, login, TLS, Shiny WebSocket, real source metadata and screenshots. Never claim the site reflects GitHub changes without this verification.

**H. Evidence**: Produce the following in `docs/review/` from actual results: `UI_PARITY_MATRIX.md`, `OOB_ONLY_IPMI_CALL_GRAPH.md`, `ORPHAN_REMOVAL_LEDGER.md`, `UI_COPY_AUDIT.md`, `GLOBAL_BUSY_STATE_TEST_MATRIX.md`, `DEEP_REVIEW_EXECUTION_RESULTS.md`, `APP_URL_DELIVERY.md` with URL, screenshot links, deployment SHA, observation date, operator, error counts and roll-back details.

### Required final grid — every entry evidence-backed

`Screen | Dark screenshot | Light screenshot | data fields | all controls | responsive | tested | deployed URL verified`

Rows for the **nine top-level workspaces**, Reports, Node drawer, PDU drawer, Login/Setup, modals/notifications, charts and long tables. `NOT VERIFIED` is not `PASS`; `NOT AUTHORIZED` requires a permitted fixture role and clearly stated test scope.

**STOP RULE:** If any UI remains inconsistent, continue repairing. If work cannot proceed due to missing authority, access or infrastructure boundary, explicitly mark that stage **BLOCKED**; preserve the rest of the completed, tested work and hand off the exact necessary external approval. Never call the whole implementation complete while the web URL is not demonstrably updated. Do not use production to run synthetic fixtures, load tests or destructive controls.

**Begin execution on current main now.** No extra branches or worktrees; no automated implementation commit, push, merge or deployment beyond explicit authorization.
