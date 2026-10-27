# COPS — Screenshot-led UI, OOB, Copy and Responsiveness Review

**Repository:** `mostafaabuzaid25/COPS`, `main`; inspected 2026-10-25.
**Evidence type:** static source examination + direct visual inspection of every UI PNG below. **No live BMC operations or authenticated-browser run.** Distinguish observed symptoms from hypotheses and explicitly revalidate against the current rendered build.

## Inventory and evidence scope

GitHub recursive tree contains **60 PNG images under `tests/ui/results/`**. All 60 were opened and reviewed visually. There are also non-UI brand PNG assets under `www/brand/` and `COPS_Brand_Kit_v1.1/` (not screenshot evidence). The UI images include historic captures, fixture captures, duplicate images, and older navigation states; none should be treated automatically as a current live-state baseline.

| Group | Screenshot files reviewed |
|---|---|
| Login/first paint (4) | `live-login.png`, `login-landing-01-login.png`, `login-landing-02-shell.png`, `login-landing-03-racks.png` |
| Main app, old live captures and Jobs (11) | `live-dashboard.png`, `live-racks.png`, `live-jobs.png`, `live-fetch-before.png`, `live-fetch-clicked.png`, `live-fetch-after.png`, `live-fetch-jobdetails.png`, `jobs-main-light.png`, `jobs-main-dark.png`, `job-details-light.png`, `job-details-dark.png` |
| Node and SEL (7) | `live-node-drawer.png`, `live-node-drawer-postfetch.png`, `live-drawer-clusters.png`, `node-drawer.png`, `node-drawer-light.png`, `node-drawer-dark.png`, `node-sel.png` |
| OOB, power, PDU (5) | `maintenance-oob.png`, `maintenance-oob-nocred.png`, `pdu-awaiting-poll.png`, `pdu-drawer.png`, `pdu-not-configured.png` |
| Config, agent and notifications (5) | `config-agents.png`, `agents-updates.png`, `bmc-credentials.png`, `backup-restore.png`, `notification-templates.png` |
| Workloads (5) | `workloads-overview.png`, `workloads-processes.png`, `workloads-violations.png`, `workloads-policies.png`, `workloads-ack-confirm.png` |
| Responsive (8) | `responsive-320px.png`, `responsive-375px.png`, `responsive-430px.png`, `responsive-768px.png`, `responsive-1024px.png`, `responsive-1440px.png`, `responsive-1920px.png`, `responsive-2560px.png` |
| Setup wizard (13) | `setup-00-token.png`, `setup-01.png`, `setup-02.png`, `setup-03.png`, `setup-04.png`, `setup-05.png`, `setup-06.png`, `setup-07.png`, `setup-08.png`, `setup-09.png`, `setup-09-final.png`, `setup-10-final.png`, `setup-11-login.png` |
| Other workflows (2) | `rule-editor-steps.png`, `workspace-perf-final.png` |

**All 60 covered.** Note: some older captures include a top-level Reports tab, which is **not** part of the current `app.R` main navigation. Confirm current reachability before treating any old screenshot as a visual regression baseline.

## Screenshot-led findings (not live diagnosis)

### UX-01 — Inconsistent information density and table treatment (High)

- `jobs-main-light.png`, `jobs-main-dark.png` show excessively long table views, packed timestamps, many repeated rows and difficult scanning; use table viewport height, real paging/virtualization where warranted, sticky headers, per-row details and meaningful status alignment **without dropping data**.
- `workloads-processes.png` uses a different table/form/filter arrangement from Jobs; `workloads-violations.png` has a wide action row and uneven controls.
- `bmc-credentials.png` shows very wide credential tables and inline editor; group fields clearly, preserve redacted secrets and permission checks.
- Standardize table density, column typography, sorting affordance, row states, empty/loading/error states, horizontal scrolling inside tables, keyboard focus and export fidelity.

### UX-02 — Mixed page shells and layered navigation (High)

- `config-agents.png`, `agents-updates.png`, `backup-restore.png`, `notification-templates.png` exhibit legacy three-level tabs with mismatched active styles; migrate to current Administration Center navigation without reintroducing retired panels.
- `workloads-overview.png` and `workloads-policies.png` have inconsistent spacing; policies form stacks narrow fields and leaves unused horizontal space.
- `login-landing-02-shell.png` and `workspace-perf-final.png` illustrate transitional/loading or missing-inventory states; keep correct content and improve skeleton/progress hierarchy.
- `notification-templates.png` shows a useful template preview but crowded controls and visible validation failure; separate editor, preview and validation results.

### UX-03 — Mobile appbar and responsive hierarchy (High)

- At `responsive-320px.png` and `responsive-375px.png`, clock/snapshot/buttons occupy multiple vertical rows before main content, and some controls extend/wrap awkwardly.
- `responsive-430px.png` and `responsive-768px.png` show nav presentation transitions to validate, including unexpectedly mixed layouts among historical screenshots.
- Target a compact accessible overflow menu, prioritize fleet status and primary navigation, retain all actions in secondary navigation, and keep cards legible. Test 320/375/390/430/768/1024/1440/1920/2560 widths.

### UX-04 — Dialogs and drawers (High)

- `config-agents.png` shows a narrow, visually misaligned 'Add Hardware Chassis Group' dialog overlapping a dark page. Inspect actual active modal stacking, focus and backdrop; confirm on current UI before fixing.
- `node-drawer-dark.png` / `node-drawer-light.png` show more consistent modern shells, but crowded header badges and small uppercase technical text; `maintenance-oob.png` places extensive prose above critical provider state and available actions.
- `node-drawer.png` is a historical alternate record layout; preserve historical no-snapshot behavior only if still reachable.
- `pdu-drawer.png` vs `pdu-not-configured.png` and `pdu-awaiting-poll.png`: ensure no-data/not-configured/first-poll/healthy states look distinct without misrepresenting absence as zero or failure.
- `workloads-ack-confirm.png` uses confirmation overlay. Preserve server nonce, authorization, duplicate-action safeguards and keyboard focus.

### UX-05 — Legibility and action feedback (High)

- Small all-caps text across many surfaces weakens readability; sentence/title case for ordinary UI. Monospace only for machine identifiers, readings or structured codes.
- `job-details-light.png` and `job-details-dark.png` show a largely unstructured inline summary; group job identity, state, timeline, progress and event log clearly.
- `node-sel.png` contains a disconnected toast captured with an empty SEL view; trace browser lifecycle and network events before deciding whether stale response/state is real or fixture-related.

### UX-06 — Setup and login (Medium)

- `setup-00-token.png` through `setup-11-login.png` show deliberately sparse setup flows with tiny text and very wide unused space. Preserve sequence, safety and input validations; provide readable stepper, clear conditional notes and a compact content max-width.
- `live-login.png` and `login-landing-01-login.png` are visually straightforward; retain accessible authentication and supported recovery flows.

## Source findings / hardening targets

### OOB-01 — Source of truth and endpoint validation (Critical)

- `R/services/freeipmi_service.R` already documents an adapter-only FreeIPMI remote LAN boundary and denied local/in-band transports.
- `R/services/oob_service.R` `cops_oob_endpoint()` precedence included `agent_bmc_ip` as a fallback at review time. **Resolved (same-day remediation):** executable discovery was removed — binding authority is now explicit assignment (`bmc_ip_assigned`) → exact inventory `bmc_ip` → exact operator `bmc_map` over recorded names/aliases, with `binding_source` provenance and fail-closed ambiguity/invalid/conflict outcomes. `agent_bmc_ip` remains **discovery/diagnostic metadata only**. For every live action require explicit, validated, canonical BMC binding and credential association; avoid accidental fallback to OS host, management host, agent endpoint, guessed hostname or SSH address.
- `R/services/oob_collect_service.R` shares binding resolution and needs identical fail-closed routing.

### OOB-02 — SEL legacy transport (Critical)

- `R/services/sel_service.R` exposes `oob_first`, `agent_first`, `oob_only`, `agent_only`. When `oob_collection=enabled`, code sets read to OOB only and retires agent clearing; **when mode is shadow/disabled, the service still has agent clear/read execution paths**.
- User target: **all live IPMI/SEL/control routes OOB only**, independently of legacy configuration toggles. Migrate accepted legacy settings with validation and clear error or warning, never silently revert to Agent. Keep historical record provenance. For SEL clear require exactly-once, confirmation, archive, failure audit, post-clear verification, and no second destructive provider.
- Review `agent/cops_agent/collectors/hardware.py`, `agent/cops_agent/legacy.py`, `agent/cops_agent/bmc_detect.py`, `R/collect.R`, `R/api_client.R`, `R/ssh.R`, `bin/cops-sel-live`, `bin/cops-sel-archive` for executable alternate IPMI routes; no assumptions from comments alone.
- Related existing reference: `docs/ipmi-oob-migration.md`.

### UX-07 — Global busy states (High)

- `www/action-busy.js` currently delegates only `[data-cops-busy="action"]` and re-enables after **30 seconds**, independent of actual completion.
- Keep immediate feedback but adopt request/job-ID-driven terminal cleanup (success, failure, denied, canceled, timeout with acknowledged terminal state), dedupe in the server, and key per interaction. Avoid 30s blanket re-enable, page-global blocking or spinners on instant tab swaps. Enable navigation progress only when async lazy content genuinely loads. Keep Shiny input binding event order and the existing nonce-protected confirmations.

### COPY-01 — Internal tokens visible to people (High)

- `R/workload_ui.R` `policy_card()` uses `sprintf("%s (%s)", pid, p$type)` plus `sprintf("severity %s · dry_run %s", ...)`. User-visible example becomes 'Login-node CPU usage' / 'Severity: High · Dry-run mode: Off'.
- Existing helpers `R/display_labels.R`, `www/display-labels.js`, and `cops_humanize_id()` should be reconciled into one display-name contract without changing data/API identifiers. Keep stable IDs, URLs, exports, field keys, hostnames and policy references byte-for-byte.
- Existing `.devin/skills/cops-copy-polish/SKILL.md` contains the basic contract; add coverage for every table, tooltip, toast, confirmation, email, notification and dynamic JS view. Do not blindly change opaque IDs.

### CLEAN-01 — Orphans and old UI surfaces (High)

- Existing retired Reports top-level screenshot states, legacy Config tabset and alternate source transports merit reachability tracing, **not blind file deletion**.
- Classify runtime-reachable vs feature-flagged vs migration/read-compat vs CLI/deployment vs test fixture vs historical asset. Require zero active references, full tests and rollback before purging. Keep historical provenance and essential migrations.
- Avoid deleting screenshot fixtures/baselines solely because a UI screenshot contains retired navigation: refresh baselines only after verifying current DOM.

## Required evidence for SWE acceptance

1. Every currently reachable UI surface screenshot and screenshot-source index with `CURRENT / LEGACY / FIXTURE / STALE` flags.
2. A complete function-level caller→route→service→binding→FreeIPMI tool map for every IPMI function; static guard to reject agent/in-band IPMI.
3. UI copy test exercising `login_cpu` and `dry_run` in actual DOM, with raw machine values still round-tripped.
4. Busy-state tests for click→request/job→terminal/timeout/retry, double clicks, tab switching, modal confirmation and service/network failure.
5. Tests: `tests/test-freeipmi-adapter.R`, `tests/test-oob-provider.R`, `tests/test-oob-collect.R`, `tests/test-sel-service.R`, `tests/test_transport_retirement.py` (if present), `tests/test_hardware.py`, `tests/test-workload-policy.R`, browser `./bin/cops-ui-verify`, `node tests/test-mission-control-css.js`, and `./bin/cops-sanity-check`.
6. Revalidate explicit read-only IPMI identity/status through **one approved** OOB BMC only if separately permitted. No power, reset, cycle, SEL clear, SOL, restart or cluster modifications during review.
7. Report real PASS/FAIL/SKIP counts and `UI NOT VERIFIED` / `MANUAL LIVE TEST REQUIRED` for anything not actually exercised.

**This document is an evidence-based review and execution specification; it does not claim the fixes have been implemented.**
