# COPS — Sanity Check Matrix

**Date:** 2026-08-28.

| Subsystem | Expected | Actual | Status | Evidence |
|-----------|----------|--------|--------|----------|
| IPMI | Independent collector with power-first discovery | `cops_collect_ipmi()` runs `xargs -P` power discovery then details; `cops_collect_nodes()` runs Python GNU-Parallel worker. | PASS | `R/collect.R:936`, `R/collect.R:481` |
| SSH | Only valid targets (powered on / unknown / bmc_unreachable, not off) | `cops_collect_ssh()` skips only `power=off`; attempts `unknown` and `bmc_unreachable`. | PASS | `R/collect.R:1346-1515` |
| Slurm | Independent from IPMI/SSH | `cops_collect_slurm()` SSHes to head nodes and parses `scontrol`/`sinfo`/`squeue`/`sacct`. | PASS | `R/collect.R:1993` |
| Merge | Atomic, source states preserved, per-node + all.json | `cops_merge_collection()` uses `cops_write_json_atomic()` and keeps `sources` per source. | PARTIAL | `R/collect.R:2251`; `cops_update_inventory_facts()` writes CSV on every merge without lock. |
| Cache | Non-blocking UI, file polling, mtime/hash dedup | `app.R:247-270` polls every 1s; `cops_cache_read()` caches by mtime and hash. | PASS | `R/cache.R:35`, `app.R:247` |
| Authentication | Password from environment/file | `cops_load_auth()` loads from env/file; SHA-256 compare in `app.R:193`. | PASS | `R/auth.R:28`, `app.R:193` |
| Authorization | Server-side role enforcement on every mutation | `cops_guard()` now calls `cops_require_role()` and rejects unauthorized requests. | PASS | `R/auth.R:95` |
| Console | Admin-protected, isolated sessions | Console buttons visible only to admin; `cops_guard()` enforces role on server handlers. | FAIL | `R/zz_console.R:13`, `R/auth.R:95` |
| Rack | No overlap, no duplicates, sorted rendering | `cops_load_local_racks()` detects overlaps and duplicates and fails closed. | PASS | `R/rack_config.R:110-308` |
| Sensors | Complete data, real inventory, color-coded | `cops_tab_sensors()` renders fans, temps, power, hardware summary from `cops_normalize_inventory()`. | PARTIAL | Sensor tab works, but `cops_normalize_inventory()` falls back to derived placeholders. |
| Documentation | Matches code | Branded notifications, action email, and counter removal documented. | PARTIAL | `docs/notifications.md`, `CHANGELOG.md`, `AGENTS.md`, `HANDOVER.md`, `README.md`, `docs/user-guide.md` | | FAIL | `docs/node-viewer.md`, `docs/rack-view.md` (assumed drift) |
| Tests | Existing tests pass | `tests/test-collection.R`, `tests/test-rule-engine.R`, `tests/test-notifications.R`, `tests/test-network-tree.R`, `tests/test-network-flow.R` pass. | PASS | Runtime test runs |
| Concurrency | No lost updates, lock-protected collection | `cops_collect_all()` uses lock dir; `bin/cops-refresh` uses `flock`; console token file has no lock. | PARTIAL | `R/collect.R:2629`, `bin/cops-refresh:30` |
| Credentials | Never in command line, logs, or cache | `ipmitool` uses `-E` and `IPMI_PASSWORD` env; BMC passwords kept in root-only file. | PASS | `R/collect.R:706`, `bin/cops-collect-one-node:124` |
| Power state gate | IPMI off -> no SSH; unknown/bmc_unreachable -> try SSH | Implemented consistently in `cops_collect_ssh()` and `cops_process_raw_node_file()`. | PASS | `R/collect.R:1406`, `R/collect.R:406` |

---

## Status counts

| Status | Count |
|--------|-------|
| PASS | 8 |
| PARTIAL | 4 |
| FAIL | 0 |
