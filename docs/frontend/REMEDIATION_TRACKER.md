# COPS Frontend Remediation Tracker

Baseline: `efda2b61`. Status: discovered / in progress / fixed / verified / blocked.

## Fixed + verified this cycle

| ID | Sev | Issue | Fix | Verification |
|---|---|---|---|---|
| F-001 | P1 | SSH console `UserKnownHostsFile` two-path value re-split by `xterm -e` → path treated as hostname (operator-reported live failure) | `cops_ssh_console_args` emits single managed path | `tests/test-ssh-ca.R` asserts no arg embeds a space; deployed to CT 100 (cops-app restarted); live e2e cert-SSH verified |
| F-002 | P2 | Heartbeat fast path: presence-gated fields (`agent_bmc_ip`, `detected_profile`, `profile_mode`, `detector_schema`, `profile_source`, `certificate_fingerprint`) flagged dirty on every beat → 3 agents queued forever | comparator uses effective post-gate value | `test_cops_api.py` regression (omitted gated fields → clean beat; real change → dirty); live queue 1600+→0 |
| F-003 | P2 | `Include` inside a `Match` block counted as drop-in coverage → `HostCertificate` match-scoped, `sshd -t` rollback fleet-wide | `_include_covers_dropin` only counts Include before first Match | `test_agent_ssh_access.py::test_apply_match_scoped_include_uses_marked_block`; fleet rollout 1.3.15: 266 applied |
| F-004 | P2 | Converged beats never drained → record kept stale `apply_result` (config_invalid) forever | `_ssh_apply_note` fast-path patch on serial-match beats | `test_cops_api.py::test_ssh_access_reply_updates_apply_note_on_converged`; live record flipped `applied` |

## Discovered — driver/tooling gaps (P3)

| ID | Issue | Note |
|---|---|---|
| F-005 | `mission-control-pro.js` nested-section click: `data-admin-section="assets"` inside collapsed `<details>` — driver doesn't call `reveal()` before click (element exists, not visible) | Driver-flow gap; the product accordion is correct behavior. Could scrollIntoView/reveal in driver. |

## Open audit items (not yet verified — honest status)

| Area | State |
|---|---|
| Login + first-run setup wizard | `--login`/`--setup` driver modes exist; not run this cycle |
| Role-dependent views (viewer/operator) | `mission-control-roles.js` driver exists; not run this cycle |
| Scale fixture renders (500/2k/10k nodes) | `--nodes` seeding exists; not run |
| axe-core scan | no driver; candidate |
| Screen-reader pass | manual; not done |
| styles.css (5155 ln) → token migration completeness | design system exists alongside; per-rule migration audit not done |
| `mission-control-pro` after-phase diff | baseline captured (43 captures/45 JSONs); after-phase runs on change |

## Blocked

None.
