# Commercial Audit Changelog

## 2026-12-07 — SNMP diagnostics remediation (F-009)

- **F-009 (Medium):** `R/services/snmp_service.R` — `cops_snmp_exec` now suppresses net-snmp's compiled-in default MIB module list via `MIBS=` in the exec env prefix (all polled OIDs are numeric under `-Oqn`; MIB translation is never required), filters `MIB search path:`/`Cannot find module`/`Cannot adopt OID`/`Unlinked OID` loader chatter out of captured stdout/stderr after secret-scrubbing, and only accepts numeric-OID keys in the values map. Previously the warnings merged into stdout, produced bogus value keys, and — truncated at 200 chars — replaced the real failure reason in `unavailable (…)` diagnostics.
- **Regression coverage added:** `tests/test_snmp_collector.R` §17 — exec succeeds under MIB noise, `MIBS=` present in the invoked command, noise stripped from values, failure detail reports `Timeout: No Response`, noise-only failure reports honest `poll_failed`.
- **Verification:** `test_snmp_collector.R` (60 checks), `test-snmp-pipeline.R` (17), `test_infra_consolidated.R` (29) all pass; `snmp_service.R` parses.
- No deployments or live infrastructure actions taken.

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

## 2026-12-07 — Vendor neutrality remediation (F-008)

- **F-008 (High):** institutional defaults moved behind a deployment-profile check. `R/directory_ldap.R` gained `cops_directory_profile_defaults()` — CWRU provider/host/base_dn/web_url values are the compat profile for `institutional_domain=case.edu` only; other domains get empty defaults and the directory stays disabled until host+base_dn are configured (`web_enabled` also requires a resolvable URL). `R/auth_config.R` — `auth.cas.base_url` compat default applies only under `case.edu`; otherwise it must be configured explicitly (existing validation requires an absolute https URL while CAS is enabled). `R/auth_cas.R` — `cops_cas_return_allowed` derives allowed return hosts from `institutional_domain` (+ subdomains) and the registered `service_url` host instead of hardcoding `*.case.edu`. `R/security_config.R` — `allowed_subnets` fallback is now loopback + RFC1918 supersets (institutional CIDRs belong in `/etc/cops/security.yml`). `R/auth_permissions.R` — default map no longer carries `pioneer-*`/`markov3-*` cluster grants (the institutional mapping lives in tracked `config/permissions.yml`). `R/user_warning_engine.R` — the `sites.google.com/a/case.edu/hpcc/` help link is emitted only under the `case.edu` profile. `R/docs_ui.R` — institutional meta keywords removed.
- **Compatibility:** the live `config/site.yml` sets `institutional_domain: 'case.edu'` and an explicit CWRU `directory:` block — behavior on this deployment is unchanged.
- **Verification:** `test-auth-cas.R` (fixture now pins `COPS_INSTITUTIONAL_DOMAIN=case.edu`), `test-directory-lifecycle.R`, `test-user-warnings.R`, `test_agent_directory_lookup.py` all pass; manual check confirmed neutral defaults under a non-case.edu domain and compat defaults under `case.edu`.
- No deployments or live infrastructure actions taken.
