# Lead Review — 2026-11-01

Revision: `main @ d3620633` + uncommitted working set (this pass).
Scope: work-order leads A–F, follow-on defects traced from them, full-app
fixture browser harness, perf gate, focused regressions.

## Findings ledger (severity-ranked)

| # | Sev | Finding | Root cause | Fix | Status |
|---|-----|---------|-----------|-----|--------|
| D | High | Rejected mutation left a committed asset — `create_infra` upsert autocommitted before the deferred `dbWithTransaction`; a later CONFLICT return orphaned the row | insert outside the txn boundary | `R/inventory_live_sync.R`: `fail()` deletes exactly the seeded `assets` row when `created`; verified `cops_registry_upsert_asset` writes only `assets` | REPRODUCED → FIXED |
| A | High | Confirm modal lost the originating control: `claimPending()` returned `best.id` but entries had no `id` key → `source_control=undefined`; `newestPending` reverse-lookup masked it | missing `id` on pending entry | `www/action-busy.js`: store `id`; `newestPending` returns `best.id` | REPRODUCED → FIXED |
| B | High | `cops_ds_progress(1%)` labelled "5.0%" | sliver floor mutated `pct` then formatted label from it | `R/ui_components.R`: `bar_pct` visual floor; label + fill keep true value | REPRODUCED → FIXED |
| G | High (live) | Rack badges showed idle `0.1 %` in dark maroon (operator screenshot) | `cops_metric_theme_current()` fell back to `CHOICES[[1]]` (viridis/plasma, ~0% = dark purple); declared `green_red` default never reaches raw `COPS_CLUSTERS_CFG` | `R/color_scheme.R`: fallback honors `cops_default_color_scheme()`. Verified 0.1%→`#0B5D1E`, 50%→`#B77900`, 99%→`#C62A27` | REPRODUCED → FIXED |
| H | High (live) | 12 rack slots labelled "inventory"; one update job `UPDATER_UNREACHABLE: updater name does not resolve` | registry salvage misaligned columns on 13 nameless stubs: `os_hostname='inventory'`, `fqdn='locked'` (preferred verified endpoint!) | Prod data repair on mgm1: names recovered from `racks.csv` RU map → `inventory_name`+`canonical_hostname` (compt269/275–277/283–285/287–289/293/294); junk `os_hostname`/`fqdn` blanked; `integrity_check ok` | REPRODUCED → FIXED (data) |
| P | High (perf) | **2k save-latency gate FAILED**: median 358 ms > 300 ms budget | `csv_export` = 331 ms of 365 ms; `cops_natural_key()` ran a per-row PCRE split over 2000 rack values on every export | `R/utils.R`: key `unique()` values and `match()` back (output byte-identical incl. NA/empty/dup). 2k median **358→70 ms**, p95 417→142 ms; 10k median 203 ms | REPRODUCED → FIXED |
| C | Med | `tmark("total")` recorded only the last segment | no fixed anchor | `ttotal()` anchored to entry on success + failure paths | REPRODUCED → FIXED |
| F | Med | Perf benchmark could time no-ops: baseline result unchecked; "three stores" never read the CSV | missing assertions | baseline `expect(isTRUE(res$ok))`; reads exported `racks.csv` and asserts row truth; ~80 s/rep frame baseline now opt-in via `COPS_PERF_BASELINE=1` (gate always runs) | REPRODUCED → FIXED |
| I | Med | `bin/cops-first-install` forced `journal_mode=WAL`, ignoring `COPS_SQLITE_JOURNAL` | unconditional pragma | honors env / cops.env with the same whitelist | FIXED (`d3620633`) |
| E | Low | RULE.md/AGENTS.md still called racks.csv "the authoritative physical inventory" | stale docs | both updated to `rack_placements` authority + `hostname,KH,RU,H` outbox boundary | REPRODUCED → FIXED |
| T | Low | `bin/cops-ui-verify` hardcoded playwright search path, `/usr/bin/chromium-browser`, `/tmp` workdir — unusable when `/` is over the 60 % quota | no overrides | `COPS_UI_NODE_PATH`, `PLAYWRIGHT_BROWSERS_PATH` auto-detect, `TMPDIR` honored | FIXED |

Stage timing at 2k before the fix (15 reps, median/p95 ms): lock 0/5 ·
resolve 12/56 · expected_check 0/1 · apply_txn 14/81 · projection 5/25 ·
**csv_export 331/394** · total 365/553.

## Verification matrix

| Gate | Result | Evidence |
|------|--------|----------|
| Parse: all edited R/JS/bash | PASS | `Rscript --vanilla -e parse`, `node --check`, `bash -n` |
| `test-inventory-mutation-perf.R` (500/2k/10k, CSV asserted) | **PASS** — 2k median 70 ms, p95 142 ms | run log above |
| `test-inventory-fastpath`, `-edit`, `-sync`, `-live-truth` | PASS | `/mnt/labdata/cops-work/*.log` |
| `test-busy-state`, `test-racks-workspace-ui`, `test-node-drawer-ui` | PASS | same |
| `test-http-api`, `test-pagination`, `test-oob-provider`, `test-sel-oob`, `test-capability-registry` | PASS | same |
| `bin/cops-ui-verify` (mock mode, isolated fixtures, labdata tmp) | **PASS 280/280**, 0 console/page errors | `tests/ui/results/` (60 PNGs, light+dark), `/mnt/labdata/cops-work/ui-verify.log` |
| `tests/test-theme-appearance.js` | PASS 275/275 | stdout |
| `bin/cops-sanity-check` | 3 FAIL — all build-host environment (no :6080, no prod site.yml, no local app on lab4) | not source defects |
| Prod registry (mgm1) | `integrity_check ok`; 0 `hostname='inventory'`; 0 `fqdn='locked'` | sqlite immutable reads |

Browser harness coverage (fixture): Jobs (+detail, both themes) · Config→Agents
(fleet table, install cmd, Updates) · Infrastructure→Inventory (placement edit →
save → reload → Rack View → Export CSV; offline-row edit) · Color Scheme
persistence · BMC Credentials · Backup & Restore · Racks (power contract, PDU
drawer, stale-node regression, sync→live lease) · node drawer (lazy tabs,
action-busy REFRESH, OOB with/without credential, VNC console, CLEAR SEL
overlay) · notification rule editor + templates (mobile 360, zoom, plain text)
· Reports retirement redirect + history nav.

## Deployment

Runtime files rsynced to cops-mgm1 + cops-mgm3; shiny/api restarted on mgm1
(lease holder) — color/progress/inventory-name fixes are live. Served build
not fingerprint-verified from an authenticated browser this pass.

## Remaining / not run

- `node-72956ae3` (unplaced, no BMC, no identity) and 4 rows whose `asset_id`
  is a timestamp string — salvage junk; removal is destructive → operator call.
- Not exercised in the browser this pass: VMs, Clusters, Users & Workloads,
  Hardware Issues, Network Topology, Documentation tabs (harness covers Racks,
  Jobs, Config deeply; the other tabs have R-level tests only).
- Working set is uncommitted pending review.

## Pass 2 — gap-tab browser drivers + missing collections (2026-11-01 late)

### Collection repairs (live, cops-mgm1)

- **BMC reachability**: mgm nodes could not route to BMC/PDU VLANs. Authorized
  and added hpcmgmt1 masquerade + mgm routes (mgm1: 192.168.176.0/20,
  172.30.0.0/16; mgm3 parity). Persisted via firewalld direct rules +
  NetworkManager.
- **Credential store**: `old-DRAC` profile bound to 167 assets held stale
  `Root` creds; verified xCAT `ipmi` secret works live, updated the
  labdata-backed store (backup preserved).
- **Classifier**: `username invalid`/`password invalid` FreeIPMI errors now map
  to `authentication_failed` instead of `unknown_failure`.
- **Routing bug**: `asset_kind` was dropped by `cops_inventory_frame`; infra
  rows polluted the `nodes` lane and never reached SNMP.
- **Result**: OOB sweep — 222 collected / 176 residual = 156
  `identity_unresolved` (unenrolled/no-BMC stubs, fail-closed as designed),
  15 timeouts, 5 auth-failed (classt10, compt254, compt297, gput074, gput075 —
  endpoints not covered by the xCAT credential). Merged view: 247/247 nodes
  carry `bmc.power_w`; rack contributors OK 88→205, fleet draw ≈146 kW.
- **Blocked**: SNMP/infra lane needs the community string; `infrastructure: []`
  is honest-empty until then. mgm3 NVIDIA driver load failure remains open.

### Browser-fixture drivers (isolated, both themes)

- Documentation/Reports **70/70**: pandoc 2.14 cannot decode `data:` image
  URIs for LaTeX — both PDF publishers now materialize embedded images to
  temp files pre-conversion; report is MathJax-free/self-contained (logo
  excepted via checksum manifest); driver opens the Export `<details>` menu
  before clicking rack-PDF buttons; harness allocates a second ephemeral port
  for the mock agent and honours TMPDIR for fixture state.
- Hardware **1581/1581**: wide-screen maintenance grid (Slurm+Shell left, OOB
  right), mobile `.cops-kv-key` flex-basis reset, topology canvas min-width
  floor for native pan, drive-table keyboard-focusable sections, node-drawer
  pinned identity + inner scroller, topology css in the common bundle.
- Network/VMs **166/166**: admin-table card-sheet rowKey derivation +
  dismiss-on-action; assets card↔table parity; **real fix** — re-focusing a
  user whose drawer was already opened once silently did nothing because the
  focus reactiveVal carried a bare cuid (same-value set = no event); focus
  now carries a nonce (`userdir_open`); driver mirrors real flow (.nav-tabs,
  Edit `<details>` before threshold edit); user-drawer tab panes are
  `overflow-x:auto` for native keyboard pan.

### Still open

- Salvage rows (`node-72956ae3`, 4 timestamp-id rows) — operator call.
- 5 auth-failed BMC endpoints + 15 timeouts — need per-endpoint creds/power.
- SNMP community string for infra lane; mgm3 NVIDIA driver.
- `verifyPolicyRoundtrip` exercised end-to-end incl. policy save round-trip.
