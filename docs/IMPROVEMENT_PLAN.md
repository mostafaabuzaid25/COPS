# COPS — Improvement Plan

> **Historical plan (2026-08-28).** Completed tasks and then-current priorities
> are retained for traceability. This is not the current product roadmap; use
> [`feature-reference.md`](feature-reference.md) and `CHANGELOG.md` for current
> capabilities.

**Date:** 2026-08-28.

---

## Stage 0 — Critical Safety Fixes

### Task 0.1: Enforce server-side role checks in `cops_guard()`

- **Files:** `R/auth.R`, `app.R` (all `cops_guard()` call sites).
- **Functions:** `cops_guard()`, `cops_require_role()`.
- **Reason:** P0-001. Any authenticated user can currently trigger admin/operator actions.
- **Dependencies:** None.
- **Risk:** Low-medium if existing call sites do not pass `current_role`.
- **Validation:** Test login as viewer/operator/admin and attempt protected actions; expect failures for insufficient roles.
- **Status:** Completed. `cops_guard()` now calls `cops_require_role()` and rejects unauthorized requests.
- **Rollback:** Revert `cops_guard()`.

### Task 0.2: Harden `cops_ipmi_power()` credential handling

- **Files:** `R/api_client.R`.
- **Functions:** `cops_ipmi_power()`.
- **Reason:** P0-002/P0-003. Script construction and credential extraction are fragile.
- **Dependencies:** New or updated `cops_bmc_profile_for_node()` helper in `R/collect.R`.
- **Risk:** Medium — power actions are destructive.
- **Status:** Completed. `cops_ipmi_power()` now resolves the canonical snapshot key and BMC IP, then reuses the collector's `cops_ipmi_cmd()` helper. No temporary script is written and credentials are resolved shell-side by `cops_bmc_profile_reader()`.
- **Validation:** Run `ipmitool chassis power status` for multiple nodes using test BMC; verify no password in `ps` or temp script.
- **Rollback:** Revert to temp-script approach if direct `system2()` fails.

---

## Stage 1 — Correctness

### Task 1.1: Fix `cops_parse_ssh_inventory()` NULL handling

- **Files:** `R/collect.R`.
- **Functions:** `cops_parse_ssh_inventory()`.
- **Reason:** P1-001. Tests fail and real nodes without inventory section crash.
- **Dependencies:** None.
- **Risk:** Low.
- **Validation:** `Rscript tests/test-collection.R` passes; `cops_parse_ssh_inventory()` returns empty inventory for NULL/empty input.
- **Status:** Completed.
- **Rollback:** One-line guard.

### Task 1.2: Distinguish live inventory from derived capacity

- **Files:** `R/inventory.R`, `R/topology.R`/`R/node_ui.R`.
- **Functions:** `cops_normalize_inventory()`, `cops_hardware_graph()`, `cops_tab_topology()`, `cops_tab_overview()`.
- **Reason:** P1-002. Brand brief forbids showing model defaults as live telemetry.
- **Dependencies:** UI must render `source` badges and empty states.
- **Risk:** Medium — sensor counts may drop for missing data.
- **Validation:** Test with only IPMI data; verify fans/temps still shown but DIMM/PSU/drive lists are empty or marked derived.
- **Rollback:** Restore derived counts to live lists.

### Task 1.3: Unify SSH record building

- **Files:** `R/collect.R`.
- **Functions:** `cops_collect_ssh()`, `cops_process_raw_node_file()`.
- **Reason:** P1-003. Duplicate parsing logic.
- **Dependencies:** None.
- **Risk:** Medium — both paths must produce identical output.
- **Validation:** Run legacy `cops_collect_ssh()` and `cops_collect_nodes()` paths on same node; compare merged JSON.
- **Rollback:** Keep two paths if refactoring introduces divergence.

---

## Stage 2 — Data-Quality Improvements

### Task 2.1: Add consistency checks across sources

- **Files:** `R/collect.R`, `R/inventory.R`, `tests/test-collection.R`.
- **Functions:** `cops_merge_collection()`, `cops_normalize_inventory()`.
- **Reason:** Phase 29 of review. Flag disagreements such as GPU count from SSH vs Slurm GRES, DIMM total vs `memory_total_mb`, CPU cores vs Slurm `CPUTot`.
- **Dependencies:** None.
- **Risk:** Low — adds warnings, does not change source data.
- **Validation:** Unit tests with conflicting fixtures.
- **Rollback:** Remove consistency layer.

### Task 2.2: Improve unknown/bmc_unreachable classification

- **Files:** `R/collect.R`.
- **Functions:** `cops_collect_ssh()`.
- **Reason:** P2-005. Improve visibility of why a node was skipped.
- **Dependencies:** None.
- **Risk:** Low.
- **Validation:** Check node drawer pills and logs.
- **Rollback:** Revert text.

---

## Stage 3 — Architecture Cleanup

### Task 3.1: Resolve topology/sensor duplication

- **Files:** `R/topology.R`, `R/node_ui.R`, `www/topology.css`, `www/network-topology.css`.
- **Functions:** `cops_build_layout()`, `cops_tab_topology()`, `cops_server_svg()`, etc.
- **Reason:** P2-001/P3-003. Remove duplicate sensor code and dead CSS.
- **Dependencies:** Update `app.R` source line and CSS include.
- **Risk:** Low after confirming active call sites.
- **Validation:** `grep -R "cops_build_layout\|cops_tab_topology" R app.R`; parse tests.
- **Rollback:** Restore old files from git.

### Task 3.2: Modularize `app.R`

- **Files:** `app.R`, new `R/modules/*.R`.
- **Functions:** `server()`.
- **Reason:** P2-002. Maintainability and testability.
- **Dependencies:** Shiny modules; significant testing.
- **Risk:** High.
- **Validation:** Full UI regression on rack, drawer, jobs, config, modals.
- **Rollback:** Keep old `app.R` as `app.R.monolithic`.

### Task 3.3: Simplify `cops_collect_nodes()` command construction

- **Files:** `R/collect.R`, `bin/cops-collect-parallel`.
- **Functions:** `cops_collect_nodes()`.
- **Reason:** P2-003. Reduce shell string construction.
- **Dependencies:** New helper script `bin/cops-collect-parallel`.
- **Risk:** Medium.
- **Validation:** Run collection with GNU Parallel and inspect command.
- **Rollback:** Restore shell `sprintf`.

---

## Stage 4 — Performance

### Task 4.1: Batch rack CSV updates

- **Files:** `R/collect.R`.
- **Functions:** `cops_update_inventory_facts()`, `cops_merge_collection()`.
- **Reason:** P2-004. Avoid per-node CSV rewrites.
- **Dependencies:** None.
- **Risk:** Low.
- **Validation:** Run full merge; check CSV mtime.
- **Rollback:** Revert to eager update.

### Task 4.2: Cache Slurm index once per merge

- **Files:** `R/collect.R`.
- **Functions:** `cops_build_slurm_index()`.
- **Reason:** Performance. Already hoisted out of per-node loop, but can be further optimized by avoiding repeated regex on raw blocks.
- **Dependencies:** None.
- **Risk:** Low.
- **Validation:** Profile merge on full cluster.
- **Rollback:** Revert.

---

## Stage 5 — UI Consistency

### Task 5.1: Apply COPS brand kit

- **Files:** `www/styles.css`, `app.R`, `www/`, `docs/`.
- **Functions:** CSS, app title/favicon.
- **Reason:** User request and P3-001. Update color palette, logo, favicon, fonts.
- **Dependencies:** Brand kit assets.
- **Risk:** Low.
- **Validation:** Visual screenshots of login, rack, drawer, sensors.
- **Rollback:** Restore CSS from git.

### Task 5.2: Update node drawer empty/missing states

- **Files:** `R/node_ui.R`, `R/topology.R`/`R/sensors.R`.
- **Functions:** all `cops_tab_*()`.
- **Reason:** Improve "no data" messaging and avoid showing derived data as live.
- **Dependencies:** Task 1.2.
- **Risk:** Low.
- **Validation:** Open offline and unknown-power nodes.
- **Rollback:** Revert.

---

## Stage 6 — Test Expansion

### Task 6.1: Fix and extend `tests/test-collection.R`

- **Files:** `tests/test-collection.R`.
- **Functions:** all parsers.
- **Reason:** P1-001. Current tests fail.
- **Dependencies:** Task 1.1.
- **Risk:** Low.
- **Validation:** `Rscript tests/test-collection.R` passes.
- **Rollback:** Revert.

### Task 6.2: Add auth and rack tests

- **Files:** `tests/test-auth.R`, `tests/test-rack.R`.
- **Functions:** `cops_guard()`, `cops_load_local_racks()`, `cops_render_rack()`.
- **Reason:** Phase 25. No tests for auth or racks.
- **Dependencies:** Task 0.1.
- **Risk:** Low.
- **Validation:** Run new tests.
- **Rollback:** Remove new files.

### Task 6.3: Add concurrency and console tests

- **Files:** `tests/test-console.R`.
- **Functions:** `cops_console_*()`, `cops_sol_*()`, `cops_ssh_term_*()`.
- **Reason:** P1-004. Console token file and session lifecycle.
- **Dependencies:** Task 3.2 or direct fixes.
- **Risk:** Medium.
- **Validation:** Concurrent start/stop in test harness.
- **Rollback:** Skip.

---

## Stage 7 — Documentation Synchronization

### Task 7.1: Remove Topology references and add Sensors

- **Files:** `docs/node-viewer.md`, `docs/rack-view.md`, `docs/data-flow.md`.
- **Reason:** P3-001.
- **Dependencies:** Task 3.1.
- **Risk:** None.
- **Validation:** Manual review.
- **Rollback:** Revert.

### Task 7.2: Document deployment and brand tokens

- **Files:** `docs/deployment.md`, `docs/brand.md`.
- **Reason:** New brand kit and systemd details.
- **Dependencies:** Task 5.1.
- **Risk:** None.
- **Validation:** Read-back.
- **Rollback:** Remove.
