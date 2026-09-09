# COPS — Sanity Check Matrix

**Date:** 2026-08-29.

| Subsystem | Expected | Actual | Status | Evidence |
|-----------|----------|--------|--------|----------|
| IPMI | Independent collector with power-first discovery | `cops_collect_ipmi()` runs `xargs -P` power discovery then details; `cops_collect_nodes()` invokes `bin/cops-collect-parallel` with a Python per-node worker. | PASS | `R/collect.R` |
| SSH | Only valid targets (powered on / unknown / bmc_unreachable, not off) | `cops_collect_ssh()` skips only `power=off`; attempts `unknown` and `bmc_unreachable`. | PASS | `R/collect.R` |
| Slurm | Independent from IPMI/SSH | `cops_collect_slurm()` fetches framed batch from the head-node `cops-exporter` `GET /slurm` and parses `scontrol`/`sinfo`/`squeue`/`sacct`; legacy SSH is an explicit opt-in (`COPS_USE_HTTP_COLLECTOR=0`). | PASS | `R/collect.R` |
| Merge | Atomic, source states preserved, per-node + all.json | `cops_merge_collection()` uses `cops_write_json_atomic()` and keeps `sources` per source; `cops_update_inventory_facts()` uses a directory lock and only rewrites `racks.csv` when facts change. | PASS | `R/collect.R` |
| Cache | Non-blocking UI, file polling, mtime/hash dedup | `app.R` polls every 1s; `cops_cache_read()` caches by mtime and hash. | PASS | `R/cache.R`, `app.R` |
| Authentication | Password from environment/file | `cops_load_auth()` loads from env/file; SHA-256 compare in `app.R`. | PASS | `R/auth.R`, `app.R` |
| Authorization | Server-side role enforcement on every mutation | `cops_guard()` now calls `cops_require_role()` and rejects unauthorized requests. | PASS | `R/auth.R` |
| Console | Admin-protected, isolated sessions | All console `observeEvent` handlers call `cops_guard()` with role `admin`; SOL/SSH/iDRAC/KVM sessions are tmux-backed with per-node opaque tokens. | PASS | `R/zz_console.R`, `app.R` |
| Rack | No overlap, no duplicates, sorted rendering | `cops_load_local_racks()` detects overlaps and duplicates and fails closed. | PASS | `R/rack_config.R` |
| Sensors | Sensor data shown without a dedicated tab | The standalone `cops_tab_sensors()` was removed; temperatures, fans, and power now appear in the **Overview** tab and **Topology** component detail callouts. Capacity-only counts are marked with `*`. | PASS | `R/node_ui.R`, `R/topology.R` |
| Documentation | Matches code | User guide, architecture, security, troubleshooting, node/rack/network docs, and infographics have been reconciled with the current drawer tabs, SEL archive workflow, and GNU-Parallel collection path. | PASS | `docs/user-guide.md`, `docs/node-viewer.md`, `docs/rack-view.md`, `README.md`, `docs/infographics/` |
| Tests | Existing tests pass | `tests/test-collection.R`, `tests/test-rule-engine.R`, `tests/test-notifications.R`, `tests/test-network-tree.R`, `tests/test-network-flow.R` pass. | PASS | Runtime test runs |
| Concurrency | No lost updates, lock-protected collection | `cops_collect_all()` uses a lock dir; `bin/cops-refresh` uses `flock`; console token file uses `cops_console_token_lock()`. | PASS | `R/collect.R`, `bin/cops-refresh`, `R/zz_console.R` |
| Credentials | Never in command line, logs, or cache | `ipmitool` uses `-E` and `IPMI_PASSWORD` env; BMC passwords kept in root-only file. | PASS | `R/collect.R`, `bin/cops-collect-one-node` |
| Power state gate | BMC/Redfish/IPMI off -> no SSH; unknown/bmc_unreachable -> try SSH | Implemented consistently in `cops_collect_ssh()` and `cops_process_raw_node_file()`. | PASS | `R/collect.R` |

---

## Status counts

| Status | Count |
|--------|-------|
| PASS | 15 |
| PARTIAL | 0 |
| FAIL | 0 |
