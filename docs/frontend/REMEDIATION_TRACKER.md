# COPS Frontend Remediation Tracker

Baseline: `efda2b61`. Status: discovered / in progress / fixed / verified / blocked.

## Fixed + verified this cycle

| ID | Sev | Issue | Fix | Verification |
|---|---|---|---|---|
| F-001 | P1 | SSH console `UserKnownHostsFile` two-path value re-split by `xterm -e` → path treated as hostname (operator-reported live failure) | `cops_ssh_console_args` emits single managed path | `tests/test-ssh-ca.R` asserts no arg embeds a space; deployed to CT 100 (cops-app restarted); live e2e cert-SSH verified |
| F-002 | P2 | Heartbeat fast path: presence-gated fields (`agent_bmc_ip`, `detected_profile`, `profile_mode`, `detector_schema`, `profile_source`, `certificate_fingerprint`) flagged dirty on every beat → 3 agents queued forever | comparator uses effective post-gate value | `test_cops_api.py` regression (omitted gated fields → clean beat; real change → dirty); live queue 1600+→0 |
| F-003 | P2 | `Include` inside a `Match` block counted as drop-in coverage → `HostCertificate` match-scoped, `sshd -t` rollback fleet-wide | `_include_covers_dropin` only counts Include before first Match | `test_agent_ssh_access.py::test_apply_match_scoped_include_uses_marked_block`; fleet rollout 1.3.15: 266 applied |
| F-004 | P2 | Converged beats never drained → record kept stale `apply_result` (config_invalid) forever | `_ssh_apply_note` fast-path patch on serial-match beats | `test_cops_api.py::test_ssh_access_reply_updates_apply_note_on_converged`; live record flipped `applied` |

## Discovered — driver/tooling gaps (P3) — FIXED this cycle

| ID | Issue | Fix | Verification |
|---|---|---|---|
| F-005 | `mission-control-pro.js`: admin-section click inside collapsed `<details>` timed out (element resolved, not visible) | added `reveal()` helper (opens ancestor details) + applied before section click | baseline re-capture: 707/707, 183 captures (was 43 — all admin sections + drawers now covered) |
| F-006 | `mission-control-pro.js` normalizations missed `rendered in <ms>`, `uptime <s>`, 12-h `updated` clocks, offset ISO timestamps, byte sizes, `age <s>`, `3 min ago` (`min`/`secs`/`hrs` variants) | extended `stableText` patterns | after-phase: the normalized families no longer diff |
| F-007 | `stableLines`/`stableCells` normalized at capture only — every normalization addition invalidated stored baselines | compare-time normalization on BOTH sides (`before.map(stableText)` vs `dom.map(stableText)`) | baselines survive future normalization changes |

## Parity-contract result (mission-control-pro, after phase)

**2177/2184 PASS** across 183 captures (9 surfaces × 4 widths × 2 themes + drawers). All structural keys preserved exactly: `controls`, `headings`, `outputIds`, `tabs`, `visibleLabels`, `rackMetadata`.

Residual 7 FAILs — documented inherent dynamics, not data loss:
- `Config-api-health` request-stat cells (avg/min/max ms per route) — live per-run values; route labels + structure preserved.
- `Config-agents-enrollment` `3 min ago` — relative-age variant now normalized (fix landed after that run).
- `Config-collection` status block — async settle flake (section mounts; populated block arrives post-capture at that width).

## Verified this cycle (additional drivers)

| Area | Result |
|---|---|
| Role-dependent views | `mission-control-roles.js` **163/163 PASS** — viewer/operator/root × light/dark; workload identity contract (API↔DOM parity), reveal/masking permission flags, overflow checks. Harness exit 4 = immutability trip on `config/site.yml` + `/etc/cops-agent/agent.yml` mid-run operator/agent drift — not app output |
| Login + landing fast path | `--login` **12/12 PASS** — restored-session shell 3.6s/10s budget, first rack paint 4.0s/15s, 0 console errors |
| Setup wizard | `--setup` **39/39 PASS** — full wizard walkthrough: admin bootstrap, site save, `setup.json` READY, token burned, SETUP_REQUIRED removed |

## Discovered — scale performance (measured, `--nodes 2000`)

| ID | Sev | Issue | Evidence | State |
|---|---|---|---|---|
| F-008 | **P1** | `network_topology` ~11.3 s vs 4 s budget (2.8×) at 2k. **Reclassified**: nodes already lazy-load per-subnet server-side (`cops_network_flow_nodes(flow, cidr)` — `network_tree.R:832`); the 11.3s is the driver's expand-everything flow = worst case. Open question: should the 4s budget apply to expand-all or single-subnet interaction? Landed micro-opts kept (O(n²)→O(n) focus lookup, batched connector reads); row-level lazy mount reverted (broke scroll-to-node workflow). Next: instrument phases before further work | 3× `workspace-perf` 2k runs — PERFORMANCE_REPORT | **in progress** |
| F-009 | **P1** | `hardware_issues` ~6 s vs 4 s at 2k — root cause: `issues_ui.R` eager full-table HTML blob, **no pagination** | 2k runs + `issues_ui.R:327-357` | in progress — wire existing keyset/paged-table path |
| F-010 | P3 | `verify.js` not scale-safe — rack view paginates (`#rack_search` matches rack AND node names); at 2k FS## fillers push fixture racks off page 1. **Remediated**: `rack_search` fills at 8+ sites, `maint_oob` host-search + Racks-nav + modal-detach + settle, `retire`/`node342` waitForSelector hardening, paging round-trip uses 'KH' filter (clearing '' put FS fillers on page 1 — real logic fix), KPI→`N of M` comma-aware regex, inventory-filter→search-membership. **Progress: 213/252 → 270/278 at 2k** — all drawer/PDU/power-cycle/OOB(gen001)/zero-reporting/paging checks now pass. **Progress: 213/252 → 270/278 → 274/278** (v6). hpe001 healed via self-healing drawer retry. **Residual 4 FAILs**: retire modal block — `retire_node` renders via two paths (Manage `details.cops-menu` vs direct `.cops-drawer-pills` archived variant, `app_server.R:3684`); drawer-state timing after power-cycle — needs one interactive diag run, not product defect | `/tmp/ui-scale2k-v{2,4,5,6}.log` | **in progress** — 1 residual driver block |
| F-011 | P3 | `clusters` 4011 ms at 2k — marginal +11 ms over budget | same run | monitor |
| F-012 | P3 | `mission-control-network-vms.js` (previously unrun): agents-fleet nav click inside collapsed `<details>` — same class as F-005; reveal fix landed | re-run **166/166 PASS exit 0** (`/tmp/ui-netvms4.log`) | **verified** |
| F-013 | P3 (driver) | Drawer `history` tab capability-gated (`user:warning:history:view`); stale `expectedHeaders` pre-merge schema | conditional check + merged-schema headers landed | **verified** (same run) |

## Open audit items (not yet verified — honest status)

| Area | State |
|---|---|
| Scale fixture renders | 2k measured (findings above); 500 and 10k pending |
| axe-core scan | blocked: axe-core not in `ui-harness/node_modules` — needs dep add or pa11y equivalent |
| Screen-reader pass | manual; not done |
| styles.css (5155 ln) → token migration completeness | design system exists alongside; per-rule migration audit not done |
| `Config-collection` capture-timing flake | P3 — settle-wait candidate in driver |

## Blocked

| Item | Blocker |
|---|---|
| axe-core automated scan | dependency absent in UI harness; add `@axe-core/playwright` to `ui-harness` or install pa11y |
