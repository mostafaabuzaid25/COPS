---
name: cops-software-wide-deep-review
description: Screenshot-first, full-repository COPS R Shiny deep review and safe remediation. Use to remove proven orphan/retired code, enforce OOB-only FreeIPMI BMC/SEL control, unify every UI, humanize copy without changing IDs, and add non-blocking global click/navigation busy states, with no data or behavior loss.
---

# COPS Software-Wide Deep Review and Remediation

## Activation

Use this skill for any request to audit, clean, consolidate, or redesign **the entire COPS application**. Read:
- `AGENTS.md`, `RULE.md`, `global_rules.md` (site and Git safety)
- `docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md` (60 screenshot inventory + grounded findings)
- `.agents/skills/cops-change-verification/SKILL.md`
- `.agents/skills/cops-ui-data-contract/SKILL.md`
- `.agents/skills/cops-profile-contract/SKILL.md`
- `.agents/skills/cops-theme-persistence/SKILL.md`
- `.agents/skills/cops-mission-control-pro/SKILL.md`
- `.agent/skills/cops-ui-verification/SKILL.md`
- `.devin/skills/cops-copy-polish/SKILL.md`
- `docs/ipmi-oob-migration.md`

**Before source edits**, inspect every current `tests/ui/results/**/*.png` and inventory them by route, version and test fixture. The source review identified 60 files in this folder on 2026-10-25. **Do not assume the images prove current behavior**; legacy captures include formerly top-level Reports and old Config designs. Re-render actual current app in fixture browser to resolve discrepancies. Source of truth is `main` (check branch each run), then live code, then screenshot evidence, then mockups.

## Nonnegotiable contracts

1. **No feature/data loss:** Keep all current authorized visible fields, calculations, provenance, details, warnings, reports, status, export, charts, rack RU/PDU geometry, identifiers, sorting/paging/filtering, and action flows. A minimal UI can reorganize information but must never silently hide it.
2. **Fixture-first; separately authorized UI delivery:** No node reboot, shutdown, power cycle, Slurm drain, destructive SEL clear, BMC mutation, unsafe live tests or unapproved service restart/deployment. Software tests always use isolated fixtures on main. After those pass, a separately authorized existing deployment may publish the UI to the approved app URL, followed by *read-only authenticated browser* observation of the web app. This is not live-node verification. If access/approval is missing, report `URL DELIVERY BLOCKED`, `NOT DEPLOYED`; do not claim complete.
3. **R Shiny and API first:** No COPS-Python rewrite. Existing agent handles OS/server telemetry, infrastructure uses SNMP, all IPMI executes on management FreeIPMI against verified BMC endpoint, independent of OS/Agent availability.
4. **No speculative deletion:** Audit callers, routes, CSS/JS asset manifests, Shiny dynamic outputs, feature flags, configurations, CLI, migrations, old deployments, tests, docs, and external/public API contracts before removing anything. Keep compatibility/migration material until release policy authorizes retirement. No deletion without proof, test and rollback.
5. **No schema changes to fix display text:** Machine tokens/IDs are immutable; only labels/visible prose are localized/humanized. Do not alter API keys, HTML IDs, Shiny input IDs, exported raw IDs, audit IDs or DB columns.
6. **No faux responsiveness:** Immediate feedback and duplicate protection must not block unrelated navigation, interactions or data updates. Never present an indeterminate spinner indefinitely; never imply success before server acknowledgement.
7. **Git/production policy:** Work only in authorized main checkout per current RULE.md, without worktrees; no automatic implementation commits/push/merge. Normal COPS code edits may proceed. Deployment/restart and changes outside the repository require explicit authorization, and must follow the existing rollback procedure.

## Phase 0 — Provenance and baseline

Collect `git status`, current main commit, `AGENTS.md` policy, asset manifest (`R/cache.R`), routes and UI tabs. Enumerate screenshots with file SHA, size, viewport, theme, feature, capture-time evidence, presence of historical UI, owner test; distinguish screenshot age from current code.

Create a matrix:

`feature | entry route/tab | render source | API/data source | permissions | screenshots | user actions | test coverage | preserved fields | change planned | status`.

Recreate deterministic fixture browser screenshots in both themes at 320/375/390/430/768/1024/1440/1920/2560. Include first-paint, login, loading, empty, error, stale, data-present, permission-denied, success, confirm, drawer and network failure. Record console/page errors, DOM overflow, performance and inaccessible controls. **Every change must compare before/after under the same data/role/theme/viewport.**

## Phase 1 — Orphan and obsolete code removal

- Perform static + runtime reachability tracing: sourced R files, function callgraph, scripts, `uiOutput/renderUI` names, `observeEvent` triggers, Shiny messages, API routes, job handlers, CLI, CSS selectors and JS event delegation, fixture and production asset manifest, names loaded through `source()`, `get()`, `do.call()`, `exists()`, reflection and runtime config.
- Classify `active / dynamic / feature-flagged / compatibility / data migration / externally consumed / test-only / docs-only / provably orphaned`. Unknown = **retain** until proven.
- For each candidate: provide path:line + last reference evidence, bound tests, effect of deletion, safe replacement, `git diff` and rollback method.
- Remove only proven unreachable runtime code and stale bindings, update source order and tests; avoid sweeping dead code under new wrappers. Retired UI must not leave mounted handlers, double observers, CSS conflicts, needless JS bundles or shadowed code.
- Preserve historical audit records, secret stores, identity migrations, version-compatibility readers required by supported installations and functional docs. Do not remove tests until replacing equivalent or better coverage.
- Run stale-reference checks across R, JS, Python, scripts, CLI, docs and diagrams. Stop if live/public route compatibility is uncertain.

## Phase 2 — OOB-only BMC/IPMI hardening (**critical**)

Canonical flows:

```
BMC metadata/verified binding + bound credential (management side)
    -> CopsOobProvider or OOB collector
    -> CopsFreeIpmiAdapter (one argv/secret boundary)
    -> remote IPMI LAN_2_0 or explicitly permitted LAN compatibility
    -> physical BMC IP
```

- `R/services/freeipmi_service.R` is the single process/argv owner. No `ipmitool -I open`, `ipmitool -I lanplus`, in-band kernel IPMI, local device, node SSH, Slurm transport, node/Agent API or host address for **any** IPMI sensor/chassis/power/FRU/SDR/DCMI/SEL/SOL operation.
- `R/services/oob_service.R::cops_oob_endpoint()` currently recognizes `agent_bmc_ip`. Treat Agent-discovered address **only as untrusted discovery metadata** pending operator/canonical verified BMC binding. Never use it as an unverified executable fallback. Validate non-local remote BMC IP/address, binding-to-asset identity, privilege/credential, avoid ambiguity/duplicate claims, fail closed with useful error.
- `R/services/oob_collect_service.R` must use the same canonical binding and read-only op allowlist; retain rate limits, circuit breaker, stale last-good semantics, timestamps and provenance. SNMP infrastructure remains SNMP, not IPMI.
- `R/services/sel_service.R` still has `agent_first/agent_only`, agent clear and fallback under non-enabled OOB modes. Remove/disable all executable live Agent/in-band paths across **every** config mode; migrate legacy site keys explicitly, reject invalid modes with actionable copy, and preserve historical `ipmi_inband` source records without replay. Avoid recursion through `cops_collect_sel()`.
- Enforce exactly one SEL clear dispatch; archive-before-clear evidence, unique request/confirmation nonce, capability, authenticated actor and audit; handle timeout/unverified safely; never reissue a destructive clear automatically. Power mutations also require server-side authorization/confirmation and job/audit state, but do not execute live while validating.
- Cover BMC web and VNC access endpoints, SOL open/close, status, power on/off/reset/cycle, FRU, sensors, SEL info/list/export/clear, DCMI, chassis, credential binding/test, handling missing/offline IPs, stale telemetry, 1.5 fallback only if explicitly configured.
- Audit Agent modules including `agent/cops_agent/collectors/hardware.py`, `bmc_detect.py`, `legacy.py` and server handlers. Agents may report discovery hints, **never run IPMI or be used as a BMC proxy**. Add static and mocked route tests; reject any attempt to make IPMI request through Agent.
- Test positive OOB routes and negative path rejection with mock runners (no live BMC). Document mode migration and preserve historical source metadata.

## Phase 3 — Global, restrained Mission Control Pro UI/UX

Apply to **every** top-level current tab (Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation, Config/Admin and Reports inside Admin), all nested subtabs, node/PDU drawers, modals, login/setup and notification/template/report pages.

- One appearance token system across `www/theme.css`, `design-system.css`, `styles.css`, feature CSS and `www/brand`; keep dark/light switching, cache/load order and independent Slurm/health/profile/cluster/metric palettes.
- One card, KPI, accessible data table, toolbar, tab bar, heading, icon, dropdown/selectize, filter, modal, toast, inline error, empty/skeleton, timeline, spinner and primary/secondary/destructive button language. Use aligned baselines, predictable spacing/density (compact option when needed), 14px readable body, code font only for facts/IDs; no arbitrary giant gaps.
- Tall job tables: retain every row and column through pagination/virtualization, proper sticky headers and internally scrollable containers. Never replace with aggregates alone.
- Responsive: compact global appbar; hide secondary actions in an accessible menu **not remove them**; horizontal scrolling of large tables/rack canvases only inside their container. No body-wide accidental overflow.
- Shared component adaptation must preserve `data-testid`, Shiny input/output IDs, observers, tab state, URL deep links, keyboard/focus and accessibility. No new standalone UI shell.
- Visual content is governed by actual data semantics. Unknown/no data/stale/not configured/zero/recovered are different states. Preserve accurate labels, units and historical timestamps.

## Phase 4 — Clean user-facing English everywhere

Canonical display helpers: `R/display_labels.R`, `www/display-labels.js`; reconcile with `R/utils.R::cops_humanize_id`. Do not duplicate registries.

- The current `R/workload_ui.R` policy card has raw `login_cpu (cpu)` and `severity HIGH · dry_run no`. Render e.g. **Login-node CPU usage** / **Severity: High · Dry-run mode: Off** while underlying `id=login_cpu`, `type=cpu` and Boolean remain unchanged.
- Apply grammar/casing/punctuation to every visible server- and JS-rendered heading, table header, card, badge, status, tooltip, dropdown option, validation, timeline, notification, user warning, email template, report heading and confirmation. Preserve semantic meaning, security masking and institutional terminology.
- Opaque hostnames, exact IDs, policy keys shown in a deliberate technical ID field, filenames, CLI, network addresses and log/audit raw evidence are **not** converted or mutated; display contextual friendly labels alongside when necessary.
- Scan outputs/DOM, not just static quote literals; tests for double spaces, snake_case leaks, SCREAMING_CASE from raw enum, missing spacing between values, unclear abbreviations and localization regressions.

## Phase 5 — Immediate, global, non-blocking busy-state system

- `www/action-busy.js` currently handles only opt-in `[data-cops-busy="action"]` and resets after 30 seconds. Replace with a unified, **per-action** lifecycle manager while preserving Shiny event delivery order and server-side duplicate guarding.
- Actions: state = `idle -> submitting -> accepted/job running -> success|error|denied|cancelled|timeout`; presentation keyed by unique action/request/job ID and cleared only on genuine terminal/cancel/acknowledged failure (watchdog may show recovery or retry, not silently enable an unknown active mutation).
- Immediately, on click, use an inline spinner and change caption to 'Loading…', 'Saving…', 'Refreshing…', 'Checking…' or 'Opening…' appropriate to the action; `aria-busy` and accessible status. Disable ONLY the duplicate-triggering action, not sibling navigation or page. Allow Cancel and other safe controls.
- Bind through delegated listeners and Shiny output re-render lifecycle; do not fire a second event to create the spinner. Server idempotency/nonce prevents duplicate dispatch despite refresh/multiple tabs.
- Navigation: no spinner for immediate client-only tab switch; a subtle tab-area progress indicator/skeleton for genuinely lazy `uiOutput`/network-bound changes. Never full-page pulse, blackout or freeze; no artificial delays, unnecessary DOM churn, heavy animation or layout shift.
- On error show message with recovery/retry; on disconnected Shiny show actual connection state; handle concurrent and out-of-order responses; release busy on validated terminal response or separately guided reconciliation. Dynamic buttons and modals work, preserve focus and pending confirmation.
- Test rapid double/triple click, Enter, two tabs, late responses, reconnect, canceled dialog, failure, timeout, navigation during running job, disabled permissions and job status polling.

## Phase 6 — Verification and delivery gates

Tests at least:
`tests/test-freeipmi-adapter.R`, `tests/test-oob-provider.R`, `tests/test-oob-collect.R`, `tests/test-sel-service.R`, `tests/test_hardware.py`, `tests/test_transport_retirement.py` if present, `tests/test-workload-policy.R`, `tests/test-theme-state.R`, `tests/test-mission-control-css.js`, `tests/test-theme-appearance.js`, `tests/test-admin-sections.R`, `tests/test-http-api.R`, `./bin/cops-ui-verify`, `./bin/cops-sanity-check` plus every impacted module test. Use real existing commands; if not present, report unavailable rather than inventing success.

Run isolated browser full click + screenshots in both appearances at 320/375/390/430/768/1024/1440/1920 and verify all currently reachable functional surfaces, including protected/unauthorized roles, offline/no-telemetry, long labels, 10k+ sample rows, no horizontal page overflow, keyboard focus, contrast and fast navigation.

Acceptance artifacts:
1. Screenshot ledger (all 60 assessed; current vs historical) with refreshed fixture baselines.
2. Reachability/deletion ledger with files, references, contracts, tests, rollback.
3. OOB function/route graph proving every live IPMI call reaches a verified BMC via FreeIPMI only.
4. Humanization before/after map with raw payload keys untouched.
5. Busy-state event/terminal mapping and concurrency tests.
6. Per-tab/per-mode UI parity, screenshot comparison and precise pass/fail counts.
7. Changed files/diff, performance before/after (first paint, tab switch, click feedback, table interaction), documentation and SVG diagrams where affected.

**Never claim 'all fixed' on static screenshots, unit-only tests, green colors or a subset of tabs. If browser verification cannot run, say `UI NOT VERIFIED`. If an OOB live check is needed, say `MANUAL LIVE TEST REQUIRED`; do not run it.**

## Phase 7 — Whole-application acceptance and visible application URL

**Do not stop after Config/Administration, token refactoring, or one sample page.** Track every reachable top-level view: Racks, VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology, Jobs, Documentation, Config/Administration, plus Reports inside Config, nested role-dependent tabs, login/setup, user cards, forms, node/PDU drawers, tooltips, graphs, reporting and notifications.

For each view and both themes collect a before/after screenshot and DOM/field/interaction parity record at desktop/tablet/mobile sizes. Every field, value/unit, status, source label, table column, export and authorized action must remain accessible. Verify common table/button/dropdown/typography primitives and color semantics are actually used by every view—not merely declared in CSS. There is no blanket 'n/a' for difficult screens: classify unauthorized/non-applicable using real permission conditions and test with authorized fixture identities.

After all fixture/browser/API/regression tests pass, prepare an **existing-system, non-disruptive publication plan**: exact tested Git SHA, artifact/release ID, backup/rollback path, target configured public app URL, preflight checks, responsible approver and permission. The user prefers `https://cops.case.edu/`; discover any alternate application URL from existing configuration and verify it, never invent it.

If the responsible operator has expressly approved release, and the runner has authorized deployment capability, publish through the existing process only—never edit nginx/Apache/reverse-proxy, systemd, TLS, firewall, inventory, node or BMC settings as a workaround. Compare deployed build SHA to tested SHA, invalidate versioned frontend assets through their ordinary release mechanism, and open the actual authenticated URL in a browser to verify every tab in light/dark, navigation, real (not seeded) server data, login, WebSockets and mobile responsiveness. **This is observation only; no production load test or state-changing button clicks.**

If this agent cannot deploy, lacks permission, or cannot access the site, stop the *publication step* and report `IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED`, the exact blocker, revision and complete evidence. Do not call the entire task DONE/COMPLETE/PRODUCTION READY; do not assert the app URL is updated.

The user explicitly asks that execution continues across *all software surfaces*. During implementation, proceed through all fixable modules and tests rather than concluding after a partial milestone. Completion gate is `RULE.md` §24.
