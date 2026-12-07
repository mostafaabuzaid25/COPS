# Commercial Audit Changelog

## 2026-12-07 — Initial audit baseline

- Started repository-wide commercial-readiness review at `61775d4f692da3605151dd9d7f439e6a5d376252`.
- Added initial audit report set and a path-complete review manifest.
- Recorded F-001 (OOB endpoint authority), F-002 (agent in-band IPMI), F-003 (EL release marker mismatch), F-004 (permission predicate), F-005 (stale SEL copy), plus regression/browser harness blockers.
- No source fixes, commits, deployments or live infrastructure actions have yet been made in this audit phase.

## 2026-12-07 — Defect remediation round 1 (F-001..F-005)

- **F-001 (Critical):** `R/services/oob_service.R` — the inventory binding tier of `cops_oob_endpoint` now uses only operator-authored fields (`bmc_ip_assigned`, `bmc_ip_mirror`, or a bare CSV `bmc_ip` when the record carries no provenance columns); an effective `bmc_ip` that merely echoes `agent_bmc_ip` is rejected as diagnostic metadata, never route authority.
- **F-002 (Critical):** `agent/cops_agent/bmc_detect.py` — removed the in-band `ipmitool -I open lan print` probe and its cache; `detect_bmc_ip()` is a stable shim returning `(None, "", "")`. `heartbeat.py`/`enroll.py` comments updated; report fields retained for protocol compatibility with pre-retirement agents. `tests/test_agent_bmc_detect.py` rewritten for the retired contract.
- **F-003 (High):** `packaging/iso/post-install.sh` — rpm `--releasever` is derived from the installed sysroot's `etc/os-release` (`COPS_OS_RELEASE` still overrides); the bundle `.releasever` stamp must match the target or the install dies naming `bin/cops-iso-deps --releasever N`. `bin/cops-iso-build` now warns when a staged bundle targets a non-EL9 release.
- **F-004 (Medium):** `bin/cops-sanity-check` — new `mode_owner_only()` predicate (both group and other octal digits must be zero) applied to the BMC-creds, auth-DB, and SNMP-creds checks; the shared SNMP block was refactored to use it.
- **F-005 (Medium):** `R/app_server.R`, `R/capability_registry.R`, `R/node_ui.R`, `R/collect.R` — all SEL copy/comments corrected to OOB-only; the confirmation dialog reports `Transport = "FreeIPMI out-of-band"`; the issues-clear job message no longer claims "via node agents"; stored SEL records without stamped provenance default to empty provenance (no fabricated `AGENT`/`local_ipmi` badge); the unreachable-state copy reads "Cannot reach the node's BMC".
- **Regression coverage added:** `tests/test-oob-provider.R` cases 4b/4c (agent-echo rejection, authored-mirror equality), `tests/test_agent_bmc_detect.py` (4 tests), `tests/test-sanity-perms.R` (new, 8 mode cases + source assertions), `tests/test-sel-oob.R` (stale-copy greps), `tests/test-iso-blockers.sh` (5 releasever/mismatch checks).
- **Verification:** `test-sel-oob.R` (previously FAILING on F-002) now passes; `test-oob-provider.R`, `test_agent_bmc_detect.py`, `test-sanity-perms.R`, `test-iso-blockers.sh` (122 checks), `test-sel-live.R`, `test-bmc-creds.R`, `test-collection.R`, `test-agent-identity.R`, `test-inventory-live-truth.R`, `test-bmc-assignment.R`, `test_infra_drawer.R` all pass; all edited R files parse; bash/py syntax checks pass.
- No commits, deployments, or live infrastructure actions taken in this round.
