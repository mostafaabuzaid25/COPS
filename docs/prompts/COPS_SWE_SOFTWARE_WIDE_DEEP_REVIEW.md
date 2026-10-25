# SWE Max / Codex / Devin — COPS Full-System Deep Review, Repair and UI Unification

> **THIS IS AN IMPLEMENTATION TASK, NOT A CONFIG-TAB REPAINT OR REVIEW-ONLY TASK.**
>
> Work inside the current `mostafaabuzaid25/COPS` main checkout, and leave implementation changes as a reviewable diff. Do not deploy, restart anything, execute live destructive commands, or automatically commit/push implementation. The user explicitly authorized COPS-repository development; do not stop after producing a proposal.

## Step zero: read the evidence first

1. Read `AGENTS.md`, `RULE.md`, `global_rules.md` and `.agents/skills/cops-software-wide-deep-review/SKILL.md`.
2. Read `docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md`.
3. **Open and visually inspect all UI screenshot PNGs** found via `find tests/ui/results -type f -iname '*.png'`, plus new screens since this audit. The prior report verified **60** images on 2026-10-25. Record each filename, UI module, light/dark, viewport, whether historical/fixture/current, and shortcomings; treat aged screenshots as comparative references, not current app truth.
4. Read existing specialist skills: COPS UI verification, data contract, profile, theme persistence, change verification, Mission Control Pro and copy-polish.
5. Inventory `app.R`, loaded `R/*` functions, all `www` assets, lazy-load manifest, API endpoints, configuration, job dispatch, Target Agent, SNMP and OOB FreeIPMI flows. Capture a reproducible **before** test and screenshot baseline. If source and screenshot differ, favor source/runtime facts and explain the delta.

## Objective

Deliver COPS as a fast, elegant, minimal, cohesive, usable **enterprise HPC/data-center operations console** without losing one existing fact or breaking one click path. Complete all five workstreams below. Keep R Shiny + the current API, agent OS telemetry, SNMP infrastructure and FreeIPMI OOB architecture.

### 1. Purge truly orphaned or removed-feature code — carefully

- Trace all possible entry points: Shiny render/observe outputs, dynamic JS, CSS, feature flags, startup loaders, CLI/bin/deploy, reports, HTML/PDF, background jobs, API, tests, old browser URL links and supported database migrations.
- List every candidate `path:line / symbol / reason orphaned / all references / risk / replacement / test`. Do not delete ambiguous, feature-flagged, migration, CLI, external consumer, historical-provenance or runtime dynamically invoked code without proof.
- Remove proven unreachable runtime implementations, duplicate CSS, abandoned assets, unused JS handlers, dead compatibility shims beyond support windows, retired UI tabs and stale references. De-duplicate design systems and text utilities rather than layering more wrappers.
- Preserve migrations, supported settings, history, backup and rollback. Audit unused CSS selectors against actual DOM across all pages; do not infer dead CSS solely from static selectors.
- Run whole-repository stale-ref scan and regression after each deletion. Maintain deleted-item ledger with before/after evidence.

### 2. Make **ALL** live IPMI/BMC operations true out-of-band only

**Required data path:** browser/API/authorized job -> management-side CopsOobProvider or OOB collector -> `R/services/freeipmi_service.R` -> verified BMC IP (canonical operator/registry/inventory binding) with bound credentials -> remote LAN IPMI.

- NO IPMI execution on Target Agents; NO OS-local `ipmitool -I open`, NO BMC proxy via Agent/SSH/Slurm or host IP, NO guessing `idrac-<host>`, NO unverified fallback directly to `agent_bmc_ip`.
- Keep Agent-derived BMC addresses as **candidate discovery metadata only**; require authoritative validation/binding before executing against that remote address. Fail closed and tell operators what is missing.
- Audit: `R/services/oob_service.R`, `oob_collect_service.R`, `freeipmi_service.R`, `bmc_service.R`, `sel_service.R`, `R/api/routes_bmc.R`, `R/api_client.R`, `R/collect.R`, `R/ssh.R`, `bin/cops-oob-collect`, `bin/cops-sel-live`, `bin/cops-sel-archive`, `agent/cops_agent/{bmc_detect.py,legacy.py,collectors/hardware.py,server.py}`, console handlers and all BMC endpoints.
- **Confirmed gap to fix:** `R/services/sel_service.R` still supports `agent_first` / `agent_only` and a non-enabled-mode Agent SEL read/clear branch. Enforce OOB-only SEL read/list/info/export/clear at every live route for all supported modes; retire executable Agent alternatives and compat flags with explicit migration handling. Keep historical `ipmi_inband` data as historical metadata only.
- Full OOB functional coverage through fixture/mocked FreeIPMI runner: BMC discovery/binding test, reachability, identity, chassis, sensors/SDR, FRU, DCMI, power status, power on/off/reset/cycle *without executing mutations live*, SEL info/list/export/clear *mocked*, SOL open/close *mocked*, BMC Web and VNC capability gate, missing credential/unmapped/loopback/stale/permission-denied paths. Require least privilege, hard audit, strict host validation, no credentials in logs/args, timeouts and bounded retries.
- Keep read-only scheduled collection physically separate from privileged operator-triggered control plane. Preserve IPMI 1.5 fallback only when explicitly bound/configured; never auto-probe in-band.
- Test one BMC at a time **only with a separately approved read-only live test**; do not use fleet probes or power/SEL-clear/SOL on real hardware.

### 3. Redesign the **entire** UI, not Config only

Current `app.R` top-level navigation: **Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation, Config**. Reports live inside Administration; do not re-add retired top-level Reports.

Apply the **Mission Control Pro** light and dark visual language to every UI route, all nested tabs, all dynamic modules, setup/login, all dialogs and node/PDU drawers:

- One set of surface/layout/color/typography/spacing/radius tokens; keep official red/blue logo, semantic state/profile/cluster/metric colors independent. Avoid giant dark/empty blocks and stacked duplicate navbar rows. Use human-readable spacing and legible 14+px normal text, technically dense but calm.
- Standardize all tables: one reusable table toolbar, accessible column headers, proper alignment, fixed/scrollable viewports for long jobs, sticky headers, search, sort, filters, pagination, row actions, responsive container scrolling and full-value tooltips. **Never drop a column or truncate meaningfully without full-access alternative.** Verify exports preserve raw machine data.
- Standardize every button (primary/secondary/danger/destructive/ghost/icon), dropdown/selectize/popover, filter, textarea, text input, card, badge, alert, modal/drawer, tab, chart legend, empty state and skeleton. No inaccessible/unresponsive overlays or clipped dropdowns.
- `tests/ui/results/config-agents.png` shows a tiny 'Add Hardware Chassis Group' dialog; audit actual current modal stacking/focus and fix if reproducible. `jobs-main-*.png` shows extremely tall job tables; `responsive-320px.png` shows a multi-row appbar with high vertical cost. Use these as **specific inspection targets**, not unsupported claims about current deployment.
- Properly preserve rack RU slot geometry/zero-U PDU rails, CPU/GPU visualization, network link diagrams, Slurm timing, agent / BMC/SEL source labels, user warning/credit details, reports and download actions.
- Confirm 100% data and interaction parity between baseline and redesign for the same fixture snapshots, permissions and settings. No invented values, simulated data in production, false green states, fake progress or changes to RBAC.

### 4. Polish **all UI/notification/email text** into plain English

**Demonstrable bug:**
- Source: `R/workload_ui.R` `policy_card()` currently renders `%s (%s)` with raw policy ID/type and `severity %s · dry_run %s`.
- Current visible example: `login_cpu (cpu)` and `severity HIGH · dry_run no`.
- Required visible example: **Login-node CPU usage** and **Severity: High · Dry-run mode: Off** (or 'Dry run: No', if more apt).

Use the existing central `R/display_labels.R` and `www/display-labels.js` mapping, and reconcile `cops_humanize_id()`; do not introduce three contradictory formatters. Search every UI rendering path (R, JS, dynamic data tables, CSS generated content, tooltip, modal, toast, report, email, notification, configuration form) for raw `snake_case`, `kebab-case`, screaming enum/status, glued words, casing, missing punctuation and ungrammatical labels. Fix **display only**; never modify canonical IDs, database values, JSON fields, permissions, API request arguments, exact device names, pathnames, usernames, trace IDs, exports or raw logs. Maintain correct acronyms (CPU, GPU, BMC, SEL, SNMP, IPMI, OOB, Slurm, LDAP, CAS). Write a `raw -> display -> raw round-trip` test for representative tokens.

### 5. Add global **per-action busy/spinner** feedback, no lag or double click

Current `www/action-busy.js` only reacts to opt-in `data-cops-busy="action"` and resets after 30 seconds without checking completion. Preserve that immediate click acknowledgment idea, but refactor into a **single reusable busy/action lifecycle**:

- For every async clickable action: inline local spinner (no layout jump), precise caption ('Refreshing…', 'Saving…', 'Checking…', 'Loading…'), `aria-busy`/live status; disable **only** duplicate initiation of that exact operation. Keep other tabs, navigation, selection and unrelated actions responsive.
- Bind to real Shiny/server submission acceptance, job ID, progress, success, error, denial, canceled, failed/timeout state, stale reconnection and rerender; never re-enable an in-progress destructive action based solely on a time delay. On timeout, show explicit reconciliation guidance and offer retry only when it will not double-submit.
- Server idempotency and request/confirmation nonces must survive rapid clicks, Enter, delayed network, duplicate browser tabs and resubmits. Keep `www/confirm-modal.js` and `R/browser_confirm.R` security semantics.
- **Navigation:** tab clicks that are instant client state should not spin; lazy pages should show a small localized loading/skeleton region until first data or error; no global page blackout or Shiny full-page pulse/fade. Avoid unnecessary event listeners/polling, unnecessary rerendering and synchronous work.
- Prove each action's spinner starts **on click** and stops on actual completion. Test success/error/reconnect/double click/role denial/concurrent actions and 30+ second jobs. Exports and downloads should use an honest download-trigger status.

## End-to-end implementation workflow

**Phase A: Evidence/baseline.** Generate screenshot ledger for all 60+ files, exhaustive feature/data/action map, DOM/test coverage, static reachability index, OOB callgraph and old-vs-new UI gap list.

**Phase B: Critical OOB remediation.** Make hard server-side OOB-only routing and remove live Agent SEL fallback; add failure/permission/migration tests. Do not touch live BMCs.

**Phase C: Central components.** Consolidate design tokens, labels, table/control component rendering and request lifecycle. Verify in one test page and preserve output IDs.

**Phase D: All nine top-level pages + all nested content.** Proceed module-by-module until **every** reachable view is consistent in light/dark. Modernize setup/login, node and PDU drawers, dialogs, notifications and reports. Do not stop when Config looks good.

**Phase E: Orphan deletion.** After reference/classification audit and tests, remove only demonstrably unreachable code and duplicate active styles; retire compatibility transports safely, keeping audit history.

**Phase F: Verification and completion.** Run parse/JS/Python syntax, targeted tests, mocked OOB adapter/SEL negative-path tests, public API checks, screenshot tests and full `./bin/cops-ui-verify`, then `./bin/cops-sanity-check`. Use isolated fixtures, both themes, wide/narrow screens and all authorization levels. Inspect browser console errors, clipping, keyboard navigation, focus, performance, spinner behavior and complete data parity.

## Mandatory delivery artifacts and the **no premature completion** rule

In the repository (as reviewable, uncommitted implementation changes unless subsequently authorized), produce:
1. `docs/review/DEEP_REVIEW_EXECUTION_RESULTS.md`: findings by severity, current-state vs screenshot evidence, source path:line, reproduced steps, outcomes.
2. `docs/review/ORPHAN_REMOVAL_LEDGER.md`: every deletion with references, preserved contracts, tests and rollback.
3. `docs/review/OOB_ONLY_IPMI_CALL_GRAPH.md`: function -> route -> verified BMC -> FreeIPMI binary; fail-closed negative cases and migration decisions.
4. `docs/review/UI_PARITY_MATRIX.md`: all 9 top-level tabs + dynamic subtabs + drawers, **dark and light**, data fields, old/new screenshot, actions, per-role permissions, PASS/FAIL/NOT VERIFIED.
5. `docs/review/UI_COPY_AUDIT.md`: every raw token and its human display.
6. `docs/review/GLOBAL_BUSY_STATE_TEST_MATRIX.md`: per-action, real terminal response, double-click, error, disconnect.
7. Code/test changes, actual command/test results, screenshots and any updated documentation/SVGs.

Acceptance matrix must include: Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation, Config/Administration, Reports within Config, full node drawer, PDU drawer, login/setup, emails/notifications, responsive/mobile, dark/light, OOB provider, cleanup, copy and busy states.

Do not claim success unless all pages and all existing data/workflows have evidence. Distinguish actual browser passes from source assertions. If unable to run the browser suite, label `UI NOT VERIFIED`; if true hardware verification requires permission, label `MANUAL LIVE TEST REQUIRED`. Leave any unresolved blockers and exact next steps.

**Go now:** start with the 60-image screenshot inventory and current main source audit; identify the highest-risk OOB paths; then implement across the full repository with the specified verification gates. Do not return a Config-only patch or an essay in place of working changes.
