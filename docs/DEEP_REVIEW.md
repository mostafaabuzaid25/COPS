# COPS — Deep Review Report

> **SUPERSEDED HISTORICAL AUDIT SNAPSHOT (2026-08-28).** Finding status,
> severity, line numbers, runtime observations, and recommended tests below
> describe only the reviewed revision. `FIXED` means fixed relative to that
> revision; it does not certify the current working tree or a deployment. Do
> not use this document as a release gate. Re-run current tests, review the
> current deep-review handover, and complete
> [`public-release-checklist.md`](public-release-checklist.md) for a release
> decision.

**Scope:** source, configuration, scripts, deployment, tests, and runtime behavior of `<COPS_APP_DIR>`.
**Date:** 2026-08-28.

---

## P0 — Critical

### P0-001: `cops_guard()` bypasses role checks (FIXED)

| Field | Value |
|-------|-------|
| ID | P0-001 |
| Severity | Critical |
| File | `R/auth.R` |
| Function | `cops_guard()` |
| Evidence | `R/auth.R:95` — the role check is commented "DEV ONLY" and the function only checks `authenticated`. |
| Observed | Any authenticated user can trigger admin/operator handlers (power, full refresh, rack edit, cluster config, SEL clear). |
| Expected | Server-side role enforcement independent of UI visibility. |
| Risk | Unauthorized power, drain, resume, or configuration changes. |
| Root cause | Role comparison code left in dev/bypass mode. |
| Recommended fix | In `cops_guard()`, call `cops_require_role()` and return FALSE on failure. Add session notification but never execute the guarded action. |
| Status | Fixed in `R/auth.R`: `cops_guard()` now enforces roles and rejects unauthorized requests with a notification. |
| Regression risk | Low; requires admin testing. |
| Required tests | Login as viewer/operator/admin and attempt each protected handler directly. |

### P0-002: `cops_ipmi_power()` writes attacker-influenced node name into a bash temp script

| Field | Value |
|-------|-------|
| ID | P0-002 |
| Severity | Critical |
| File | `R/api_client.R` |
| Function | `cops_ipmi_power()` |
| Evidence | `R/api_client.R:631-655` builds a bash script with `sprintf` and `bmc_key`, then writes it to a temp file and runs `system2("bash", tf, ...)`. `bmc_key` comes from `cops_legacy_name(cops_validate_node(node))` and is validated, but the script also interpolates `bmc_map` path and creds file. |
| Observed | A validated node name limits the direct injection, but the multi-step string construction and `grep '^%s:'` is fragile. |
| Expected | Use argv-only ipmitool execution; avoid bash temp scripts. |
| Risk | If validation ever weakens, command injection is possible. |
| Root cause | Using a bash script to avoid `shQuote` complexity. |
| Recommended fix | Call `ipmitool` directly with `system2()` and a prepared env var `IPMI_PASSWORD`; resolve BMC IP in R and pass it as an argv element. |
| Regression risk | Medium; requires careful IPMI testing. |
| Required tests | Power actions for on/off/stat/reset on test node. |
| Status | Fixed in `R/api_client.R`: `cops_ipmi_power()` now resolves the canonical snapshot key, looks up the BMC IP with `cops_resolve_bmc_ip()`, and reuses the collector's `cops_ipmi_cmd()` helper. No temporary bash script is written and the node name is never interpolated into shell code. |

### P0-003: `cops_ipmi_power()` runs `python3 -c` shell code that parses credentials

| Field | Value |
|-------|-------|
| ID | P0-003 |
| Severity | Critical |
| File | `R/api_client.R` |
| Function | `cops_ipmi_power()` |
| Evidence | `R/api_client.R:631-648` constructs a Python one-liner to read `bmc_creds.json` and echo username and password into shell variables. |
| Observed | Password then becomes `IPMI_PASSWORD` env var for ipmitool. The password never hits `ps` via `-P`, but it is briefly in a shell variable. |
| Expected | Use the existing `cops_bmc_profile_reader()` pattern (base64 usernames only) and let the shell worker look up the password from the root-only file without exposing it in R strings. |
| Risk | Credential exposure in R objects / temp script; relies on file permission. |
| Root cause | Inline credential extraction in the power action. |
| Recommended fix | Reuse `cops_bmc_profile_reader()` and a dedicated helper that exports `IPMI_PASSWORD` from base64 without passing it through R. |
| Regression risk | Medium. |
| Required tests | Power action with multi-profile credential file. |
| Status | Fixed in `R/api_client.R`: same refactor as P0-002; credentials are resolved by the collector's shell-side `cops_bmc_profile_reader()` and `IPMI_PASSWORD` is exported in the shell without passing through an R string or temporary file. The reintroduced OOB control plane (`R/services/oob_service.R`) follows the same discipline: the password reaches `ipmitool` only via `IPMI_PASSWORD`/`-E`, is resolved immediately before spawn, and the R reference is dropped right after; SOL writes a `0700` launcher that resolves the secret itself at exec time. |

---

## P1 — High

### P1-001: `tests/test-collection.R` currently fails

| Field | Value |
|-------|-------|
| ID | P1-001 |
| Severity | High |
| File | `R/collect.R` |
| Function | `cops_parse_ssh_inventory()` |
| Evidence | `R/collect.R:1606` uses `if (!nzchar(txt))`. When the probe has no `__COPS_INVENTORY__` section, `txt` is `NULL`; `nzchar(NULL)` returns `logical(0)` causing `Error in if (!nzchar(txt)) : argument is of length zero`. |
| Observed | `Rscript tests/test-collection.R` fails at `cops_collect_ssh()` with that exact error. |
| Expected | Function should return the empty inventory list for missing/NULL/empty input. |
| Root cause | Missing null guard. |
| Recommended fix | Change `if (!nzchar(txt))` to `if (is.null(txt) || !nzchar(txt))`. Add `length(txt) == 0` guard. |
| Regression risk | Low. |
| Required tests | Run `Rscript tests/test-collection.R`; add a unit test for `cops_parse_ssh_inventory(NULL)`. |

### P1-002: `cops_normalize_inventory()` presents derived placeholders as inventory data

| Field | Value |
|-------|-------|
| ID | P1-002 |
| Severity | High |
| File | `R/inventory.R` |
| Function | `cops_normalize_inventory()` |
| Evidence | `R/inventory.R:163-183`, `235-245`, `289-296` falls back to model-derived DIMMs, PSUs, and drives with `source = "derived"`. The Sensors and Hardware summary render these counts. |
| Observed | A node with no SSH data may still show 4 DIMMs, 2 PSUs, 4 drives. The brand brief explicitly forbids using model defaults as live telemetry. |
| Expected | Distinguish live data from model-derived capacity; show placeholders as "not collected" or with a derivation marker. |
| Root cause | Using model strings to infer counts when real data is absent. |
| Recommended fix | Keep derived counts in a separate `capacity` field; only include live items in `fans`/`drives`/`memory`/`psus`; render `source` badges. |
| Regression risk | Medium; UI must be updated to handle empty live lists. |
| Required tests | Test normalize on a node with only IPMI data; assert derived counts are not in live lists. |

### P1-003: `cops_collect_ssh()` and `cops_process_raw_node_file()` duplicate SSH probe parsing

| Field | Value |
|-------|-------|
| ID | P1-003 |
| Severity | High |
| File | `R/collect.R` |
| Function | `cops_collect_ssh()`, `cops_process_raw_node_file()` |
| Evidence | `R/collect.R:1459-1465` and `R/collect.R:421-427` both call `cops_parse_probe_sections()` and the same set of parsers. |
| Observed | Fixes in one path may not reach the other; the Python worker path uses `cops_process_raw_node_file()` while the legacy R path uses `cops_collect_ssh()`. |
| Expected | Single function `cops_build_ssh_record()` used by both. |
| Root cause | Two parallel SSH record builders. |
| Recommended fix | Refactor into one helper. |
| Regression risk | Medium. |
| Required tests | Run both paths and compare merged output. |

### P1-004: Console token file lacks concurrency protection

| Field | Value |
|-------|-------|
| ID | P1-004 |
| Severity | High |
| File | `R/zz_console.R` |
| Function | `cops_console_start()`, `cops_console_stop()` |
| Evidence | `R/zz_console.R:31-42`, `250-269` use `cat(..., append = TRUE)` and `writeLines()` on `COPS_CONSOLE_TOKEN_FILE` without locking. |
| Observed | Two operators opening consoles concurrently may corrupt the token file or double-allocate ports. |
| Expected | File lock or per-session token directory. |
| Root cause | No locking around shared token file. |
| Recommended fix | Use `filelock` package or atomic `file.rename()` to a temp file. |
| Regression risk | Medium. |
| Required tests | Concurrent console start/stop. |
| Status | Fixed in `R/zz_console.R`: added a re-entrant directory lock (`cops_console_token_lock()`) around all console token file read/modify/append operations in `cops_console_start()` and the cleanup/stop helpers. |

### P1-005: `cops_console_start_ssh()` uses `cops_slurm_name()` for host

| Field | Value |
|-------|-------|
| ID | P1-005 |
| Severity | High |
| File | `R/zz_console.R` |
| Function | `cops_console_start_ssh()` |
| Evidence | `R/zz_console.R:91` does `host <- cops_slurm_name(node)`; this can produce names like `gpu-node-01t` for GPU nodes and break SSH. The correct target is the fabric/`ssh_host` name from the merged cache. |
| Observed | SSH console may fail for names already in Slurm form. |
| Expected | Use `cops_resolve_node()` + `node$ssh_host` like `cops_ssh_term_start()`. |
| Root cause | Reusing the fragile `t`-insertion name function. |
| Recommended fix | Resolve from `cops_cache_read()` and use `ssh_host` or legacy hostname. |
| Regression risk | Low. |
| Required tests | Open SSH console for `cpu-node-02`, `aiscii04`, `gput033`. |
| Status | Fixed in `R/zz_console.R`: `cops_console_start_ssh()` now resolves the node via `cops_resolve_node()`/`cops_identity_ssh_host()` and uses `data$nodes[[key]]$ssh_host` (falling back to the key itself) instead of `cops_slurm_name()`. |

---

## P2 — Medium

### P2-001: `R/topology.R` misnamed and contains dead code

| Field | Value |
|-------|-------|
| ID | P2-001 |
| Severity | Medium |
| File | `R/topology.R` |
| Function | `cops_build_layout()`, `cops_tab_topology()` etc. |
| Evidence | `R/topology.R` contains `cops_server_svg()`, `cops_build_layout()`, `cops_tab_topology()`, all referenced by the active node drawer Topology tab. |
| Observed | Documentation had drifted to describe the old sensor dashboard; `cops_tab_sensors()` no longer exists. |
| Expected | Keep `R/topology.R` as the authoritative node topology module and update docs. |
| Root cause | Feature pivot without documentation cleanup. |
| Recommended fix | Updated `docs/CODEBASE_REFERENCE.md` and `docs/node-viewer.md`; removed duplicate sensor code from `R/node_ui.R`. |
| Regression risk | Low after confirming no references. |
| Required tests | Grep for all functions in `R/topology.R`; ensure no references remain. |

### P2-002: `app.R` mixes too many responsibilities

| Field | Value |
|-------|-------|
| ID | P2-002 |
| Severity | Medium |
| File | `app.R` |
| Function | `server()` |
| Evidence | `app.R` is ~4600 lines with login, polling, rack, node drawer, jobs, slurm, issues, power, config, modals, PDF, inventory. |
| Observed | Hard to test, review, and modify safely. |
| Expected | Modular modules (rack, node, config, jobs, etc.) each in their own file. |
| Root cause | Incremental growth. |
| Recommended fix | Refactor into Shiny modules; keep `app.R` as bootstrap and module wiring only. |
| Regression risk | High. |
| Required tests | Full UI regression suite. |

### P2-003: `cops_collect_nodes()` uses `parallel::mcparallel()` and `system2()` with a long bash string

| Field | Value |
|-------|-------|
| ID | P2-003 |
| Severity | Medium |
| File | `R/collect.R` |
| Function | `cops_collect_nodes()` |
| Evidence | `R/collect.R:746-762` builds a command line using `shQuote()` and invokes `bin/cops-collect-parallel` via `exec_local_bash()`. |
| Observed | A quoting mistake could corrupt the command; `mcparallel()` also spawns an R fork. |
| Expected | Use `system2()` with argument vector or a cleaner wrapper script. |
| Root cause | Convenience shell composition. |
| Recommended fix | Move the GNU Parallel invocation to `bin/cops-collect-parallel` and call it with safe argv. Implemented. |
| Regression risk | Medium. |
| Required tests | Run collection on 5-10 nodes with spaces/edge names. |

### P2-004: `cops_update_inventory_facts()` rewrites rack CSV on every merge

| Field | Value |
|-------|-------|
| ID | P2-004 |
| Severity | Medium |
| File | `R/collect.R` |
| Function | `cops_update_inventory_facts()` |
| Evidence | Called once per merge and only writes the CSV when at least one fact has changed. |
| Observed | If merge fails partway through, the CSV may contain partial updates. Also causes unnecessary disk I/O. |
| Expected | Update CSV only when facts actually change; do not write during merge if nothing changed. |
| Root cause | Eager update. |
| Recommended fix | Return early if no fields changed; write atomically once per merge. |
| Regression risk | Low. |
| Required tests | Test that unchanged facts do not rewrite file. |

### P2-005: `cops_collect_ssh()` fallback classification for `power=unknown` may be misleading

| Field | Value |
|-------|-------|
| ID | P2-005 |
| Severity | Medium |
| File | `R/collect.R` |
| Function | `cops_collect_ssh()` |
| Evidence | `R/collect.R:1410-1413` sets `ssh_status = "not_attempted_power_unknown"` if power is not `on` and no validation result. |
| Observed | Unknown power can be a transient BMC issue; the node is not probed even though it might be running. |
| Expected | Document and log the policy clearly; consider a small probe sample. |
| Root cause | Cautious default. |
| Recommended fix | Keep behavior but improve UI text and logs. `not_attempted_power_unknown` now maps to "BMC POWER UNKNOWN" / unknown kind. |
| Regression risk | Low. |
| Required tests | Inspect unknown-power nodes. |

---

## P3 — Low

### P3-001: Documentation drift around Topology tab

| Field | Value |
|-------|-------|
| ID | P3-001 |
| Severity | Low |
| File | `docs/node-viewer.md`, `docs/rack-view.md` |
| Evidence | `docs/node-viewer.md` described Sensors and GPU tabs that had been removed, and omitted the Topology tab. |
| Observed | New maintainers may look for a tab that no longer exists. |
| Expected | Docs synchronized with code. |
| Recommended fix | Updated `docs/node-viewer.md`, `docs/CODEBASE_REFERENCE.md`, and `docs/rack-view.md` to match the current node drawer. |
| Regression risk | None. |
| Required tests | Manual doc review. |

### P3-002: `python/` directory is disconnected

| Field | Value |
|-------|-------|
| ID | P3-002 |
| Severity | Low |
| File | `python/cops_api.py`, `python/cops_collector.py` |
| Evidence | No references in `bin/` or `R/` to these files. Moved to `archive/python/`. |
| Observed | Dead code and `requirements.txt` may mislead. |
| Expected | Archive or document as legacy. |
| Recommended fix | Move to `archive/python/` or remove if not needed. |
| Regression risk | None. |
| Required tests | Grep for any `python/` imports. |

### P3-003: `www/topology.css` still contains topology-only styles

| Field | Value |
|-------|-------|
| ID | P3-003 |
| Severity | Low |
| File | `www/topology.css` |
| Function | CSS |
| Evidence | `www/topology.css` mixed node topology, dead sensor dashboard, and network topology styles. |
| Observed | Mixed responsibilities; dead CSS selectors. |
| Expected | Clean separation: topology styles in `topology.css`, network styles in `network-topology.css`. |
| Recommended fix | Removed dead sensor selectors and duplicate `svg`/`panel` rules; moved `cops-net-*` selectors to `network-topology.css`. |
| Regression risk | Low. |
| Required tests | Visual regression on node drawer sensors. |

---

## Summary counts

| Severity | Count |
|----------|-------|
| P0 | 3 |
| P1 | 5 |
| P2 | 5 |
| P3 | 3 |
