# KSL HPC Operations Dashboard — AI Agent Handover

> **Read this first.** This document is the authoritative handover for any AI
> agent continuing work on the KSL HPC Operations Dashboard. It supersedes
> verbal context from prior sessions. Read `/opt/ksl-hpc-ops/AGENTS.md` for
> operational constraints before making changes.

**Last updated:** 2026-08-19 (rev 3)
**State:** IPMI-first R collection architecture implemented and regression-tested

---

## 1. Project Overview

A production-quality, global UECH/RCCI HPC operations dashboard for an
out-of-band managed data center with multiple Slurm clusters.

### Architecture

```
  kslpower (Shiny frontend + collection orchestration, Ubuntu 24.04, R 4.3.3)
     |
     | reads cached node data from /etc/ksl-hpc-ops/collection/
     |
     +-- R ssh package --> hpcmgmt1 (OOB)
     |                         +-- ipmitool -I lanplus --> BMC
     |                         +-- ssh --> target node
     |
     +-- R ssh package --> user@cluster-login-node
                               +-- sinfo/scontrol/squeue/sacct
```

All collectors are independent (IPMI, SSH, Slurm).  Each writes to its own
directory under `/etc/ksl-hpc-ops/collection/` and has its own state file.
The merge engine combines the per-source files into
`/etc/ksl-hpc-ops/collection/nodes/<hostname>.json` and a combined
`/etc/ksl-hpc-ops/collection/merged/all.json`.

**Key invariant:** Shiny never runs infrastructure commands and never parses
raw tool output. It reads the merged cache. Collection is driven by the R
`ssh` package on `kslpower` using pre-shared keys.

### Throughput

Collection is parallel on the OOB host (`xargs -P`); R never issues one remote
command per node in a loop. Tuned in the **live** config
`/etc/ksl-hpc/clusters/clusters.json` — not the repo template:

* `ipmi.max_workers` (default 24)
* `ssh.max_workers` (default 32)

Measured against the real 346-BMC inventory: IPMI ~143 s, SSH ~21 s for 281
powered-on nodes (239 reachable, full telemetry), merge ~16 s.

The SSH collector opens **one** session per node that returns reachability and
all telemetry together. See "Collection performance" in `AGENTS.md` for the four
invariants that preserve this; the most important is not reintroducing a second
per-node telemetry round trip.

### Mandatory collection sequence

1. Fan out `ipmitool -I lanplus ... chassis power status` from `hpcmgmt1` to
   every configured BMC and finish the inventory-wide classification.
2. Classify power as `on`, `off`, `unknown`, or `bmc_unreachable`.
3. Build the SSH target set from `power=on` only.  `off` becomes
   `not_attempted_powered_off`; unknown/BMC failure becomes
   `not_attempted_power_unknown` and is never mislabeled as off.
4. Collect OS/node telemetry only after SSH validation succeeds.
5. Collect configured Slurm clusters independently.
6. Merge without allowing one source to infer or overwrite another source.

The current inventory has 352 rows with configured BMC IPv4 addresses. Rack
objects historically labeled CPU but lacking a BMC address are excluded from
the collector target list. The UI still retains those rows as layout objects.

BMC credentials are read by `hpcmgmt1` from
`/etc/ksl-hpc/bmc_creds.json` (mode 0600). The password is exported only to
`ipmitool -E`; it does not enter R memory, argv, source JSON, or logs.

Regression command: `Rscript tests/test-collection.R`.

**Key invariant:** Shiny never runs infrastructure commands and never parses
raw tool output. It reads a cached, normalized JSON snapshot. The backend
collects, merges, and writes the snapshot periodically.

### Hosts

| Host | Role | OS | Notes |
|---|---|---|---|
| `kslpower` | Shiny frontend, cache, merge host | Ubuntu 24.04, R 4.3.3 | Public NIC only (`129.22.101.136`). Cannot reach BMC private subnets. |
| `hpcmaster1` | Pioneer Slurm head/execution host | RHEL 8.10, Python **3.6.8** | Passwordless SSH as root from kslpower. **Write policy: read-only commands OK; any file write/install/config change requires explicit user approval.** |
| `markov01` | Markov/Markov2 Slurm head node | — | Passwordless SSH from kslpower. |
| `hpcmgmt1` | OOB management/jump host | — | Used for power control, SOL/console, and IPMI lanplus to BMCs. Has access to private BMC subnets. |
| `hpcmgmt3` | Reachable management/OOB host | — | Not a Slurm cluster. |

### Cluster configuration

`/opt/ksl-hpc-ops/config/clusters.json`:

| Internal name | Display name | Head node |
|---|---|---|
| `markov2` | `MARKOV02` | `markov01` |
| `smaster2` | `PIONEER` | `hpcmaster1` |

OOB execution node: `hpcmgmt1`
Credentials file: `/etc/ksl-hpc/bmc_creds.json` (root-only, never expose)
BMC map: `/opt/ksl-hpc-ops/config/bmc_map.txt`

### Cluster facts

- 205+ nodes, 11 partitions. Prefixes: `gput` `dgxt` `cgput` `aisct` `aisciit`
  (GPU), `compt` `smpt` (CPU), `dtn` `hpc*` (infrastructure).
- GPUs: L40S on `gput*`, H200 on `aisciit*`. Hardware is Dell R760xa (2U) and
  R440 (1U).
- Slurm 25.05.3 has **no JSON serializer plugin**; `--json` fails. Text parsing
  is mandatory.
- `dtn2`, `dtn3`, `hpctransfer1` refuse our SSH key → `authentication_failed`.
  That is the correct classification, not "node down".

---

## 2. Key File Paths

### Frontend (R/Shiny)

| Path | Purpose |
|---|---|
| `/opt/ksl-hpc-ops/app.R` | Main Shiny app (2870 lines). Server logic, observeEvents, modal dialogs. |
| `/opt/ksl-hpc-ops/R/node_ui.R` | Node drawer with tabs (Overview, Slurm, Jobs, Sensors, SEL, BIOS, Console, GPU). 926 lines. |
| `/opt/ksl-hpc-ops/R/rack_ui.R` | Rack grid rendering, slot appearance, tooltips. 450 lines. |
| `/opt/ksl-hpc-ops/R/rack_config.R` | Rack CSV loading and config UI. |
| `/opt/ksl-hpc-ops/R/rack_pdf.R` | PDF export of rack layouts. |
| `/opt/ksl-hpc-ops/R/api_client.R` | API client functions, name resolution (`ksl_resolve_node`, `ksl_slurm_name`, `ksl_legacy_name`). |
| `/opt/ksl-hpc-ops/R/cache.R` | Cache read/write helpers. |
| `/opt/ksl-hpc-ops/www/styles.css` | All CSS (1003 lines). Rack slot styles around lines 243-315. |
| `/opt/ksl-hpc-ops/app.js` | Custom JavaScript. |
| `/opt/ksl-hpc-ops/index.html` | HTML template. |

### Backend (Python)

| Path | Purpose |
|---|---|
| `/opt/ksl-hpc-api/agents/common/schema.py` | Shared `parse_sdr_output()` parser. 401 lines. |
| `/opt/ksl-hpc-api/agents/ipmi/collect_all.py` | IPMI collector (OOB + in-band fallback). 903 lines. |
| `/opt/ksl-hpc-api/agents/pdsh/collect_all.py` | PDSH collector (in-band ipmitool via pdsh). 781 lines. |
| `/opt/ksl-hpc-api/agents/merge/merge_engine.py` | Merge engine — normalizes all collector outputs into snapshot. 720 lines. |
| `/opt/ksl-hpc-api/agents/slurm/slurm_agent.py` | Slurm agent (deployment to hpcmaster1 pending approval). |
| `/opt/ksl-hpc-api/app/collectors/pdsh.py` | PDSH collector app layer. |
| `/opt/ksl-hpc-api/app/collectors/probes.py` | OS metric probes. |
| `/opt/ksl-hpc-api/app/models/node.py` | Node model. |
| `/opt/ksl-hpc-api/app/models/result.py` | `metric()` and `metric_value()` helpers. |
| `/opt/ksl-hpc-api/bin/ksl-collect` | Main collection CLI. |
| `/opt/ksl-hpc-api/tests/test_collectors.py` | Unit tests (86 tests, must stay green). |

### Services

| Service | Status | Port |
|---|---|---|
| `ksl-shiny.service` | active | 3838 (HTTP) |
| `ksl-refresh.service` | active | — (background collector) |
| `ksl-web.service` | inactive | — |

### Config

| Path | Purpose |
|---|---|
| `/opt/ksl-hpc-ops/config/clusters.json` | Cluster definitions, IPMI config. |
| `/opt/ksl-hpc-ops/config/bmc_map.txt` | Node → BMC IP mapping (legacy names). |
| `/opt/ksl-hpc-ops/config/racks.csv` | Operator-supplied rack layout. |
| `/opt/ksl-hpc-ops/config/racks.example.csv` | Example rack layout (dev only, never used in prod). |

### Cache

| Path | Purpose |
|---|---|
| `/var/cache/ksl-hpc-ops/snapshot.json` | Merged snapshot (read by Shiny). ~1.7 MB, 226 nodes. |
| `/var/cache/ksl-hpc-ops/collection/` | Raw collector outputs. |
| `/var/cache/ksl-hpc-ops/collection/ipmi_nodes.json` | Raw IPMI collector output. |
| `/var/cache/ksl-hpc-ops/collection/slurm_nodes/` | Per-node Slurm data. |
| `/var/cache/ksl-hpc-ops/shiny.log` | Shiny stdout log. |

---

## 3. Data Model

### SDR sensor data

Sensors are collected via `ipmitool sdr` and parsed by the shared
`parse_sdr_output()` in `agents/common/schema.py`.

Normalized sensor records:
```python
{"name": "Inlet Temp", "value_c": 25.0}
{"name": "Fan1A", "rpm": 3840.0}
{"name": "Voltage 1", "value": 208.0, "unit": "V"}
```

The parser:
- Parses `Sensor | Reading | Status` SDR rows.
- Converts `degrees C` → `C`, Watts → `W`, RPM stays RPM.
- **Skips** `no reading`, `Not Readable`, `disabled`, and `ns` rows.
- **Does not preserve** the SDR status column (no per-sensor `OK`/state).
- Extracts `power_w`, `cpu_temp_max_c`, `inlet_temp_c`, `exhaust_temp_c`.

### Metric envelope

Every metric in the snapshot follows this shape (produced by `metric()` in
`merge_engine.py`):
```json
{
  "value": 450,
  "status": "ok",
  "source": "pdsh_probe",
  "collected_at": "2026-08-17T23:38:35Z",
  "unit": "W"
}
```

Statuses include: `ok`, `stale`, `not_collected`, `powered_off`,
`bmc_unreachable`, `ssh_unreachable`, `authentication_failed`,
`host_key_error`, `timeout`, `driver_error`, `unsupported`.

**Critical:** Missing telemetry is `null` + status, never `0`. The R function
`ksl_metric_span()` handles all these statuses for display.

### Node record (snapshot)

Each node in `snapshot.json → data.nodes` has:
- `node`, `type`, `type_source`, `has_gpu`, `cluster`, `source`, `collected_at`
- `ssh` → `{status}`
- `slurm` → `{state, state_base, state_flags, reason, partitions, cpu_allocated, ...}`
- `hardware` → `{manufacturer, model, serial, bios_version, ...}`
- `os` → `{cpu_pct, memory_pct, memory_total_mb, memory_available_mb, load_*, uptime_s, ncpu, slurmd, ...}` (all wrapped in metric envelopes)
- `gpu` → `{count, model, driver_version, cuda_version, utilization_pct, devices, ...}`
- `bmc` → `{source, access, power_w, power_state, inlet_temp_c, temperatures, fans, psu, ...}`
- `sel` → `{status, entries, critical, warning, events}`
- `bios` → `{...}`
- `health` → `{state, reasons}`
- `jobs` → list of running jobs
- `location` → `{rack, rack_unit}`
- `modes` → per-mode display values for rack rendering

---

## 4. Commands

```bash
# Tests (86, must stay green)
cd /opt/ksl-hpc-api && python3 -m unittest discover -s tests -q

# R syntax check before running the app
cd /opt/ksl-hpc-ops && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done

# Backend self-check
ssh hpcmaster1 /opt/ksl-hpc-api/bin/ksl-collect health --pretty

# Run frontend (debug)
cd /opt/ksl-hpc-ops && KSL_RACKS=/opt/ksl-hpc-api/config/racks.example.csv \
  R -e 'shiny::runApp(".", host="0.0.0.0", port=3838)'

# Restart Shiny service
systemctl restart ksl-shiny.service

# Check Shiny logs
journalctl -u ksl-shiny.service --no-pager -n 100

# Check for R errors specifically
journalctl -u ksl-shiny.service --no-pager --since "1 hour ago" | grep -iE "error|warning|crash"

# Deploy backend to hpcmaster1 (REQUIRES USER APPROVAL)
cd /opt/ksl-hpc-api
rsync -a --dry-run --itemize-changes --exclude '.git' --exclude '__pycache__' \
  ./ hpcmaster1:/opt/ksl-hpc-api/     # review, get approval, then drop --dry-run
```

---

## 5. Python Constraint

hpcmaster1 has **Python 3.6.8**. No dataclasses, no walrus operator, no
f-string `=`. Use `subprocess.Popen(...).communicate(timeout=)`, not
`subprocess.run(capture_output=True)`. Test collector changes on hpcmaster1's
interpreter, not only on kslpower's 3.12.

---

## 6. Completed Work

### SDR migration (done)
- Replaced OOB `sensor list` collection with `ipmitool sdr`.
- Added shared `parse_sdr_output()` in `agents/common/schema.py`.
- Removed SDR status/state from normalized sensor rows.
- Skip unavailable/no-reading SDR rows.
- Updated in-band PDSH parsing to use the shared SDR parser.
- Updated xCAT-derived sensor records to omit hardcoded `"ok"` states.

### Frontend cleanup (done)
- Removed Sensors tab State column.
- Removed Sensors tab PSU Unit column.
- Added inline unit formatting (`128 GB`, `450 W`, `25 °C`, `3,840 RPM`).
- Converted displayed MB values to GB.
- Preserved Slurm state and chassis power state separately.
- Jobs table `State` column remains (it is Slurm job state, not sensor status).

### Rack text spacing (done)
- Added `gap: 6px` to `.ksl-slot` in `www/styles.css` line 244.
- Cluster tag is hidden in rack view via `.ksl-rack-grid .ksl-slot-cluster { display: none; }`.

### Cluster colors and node type indicators (done)
- Added `color` field to cluster config in `clusters.json`. Each cluster can
  now have a user-configured hex color.
- Added HTML5 color picker (`<input type="color">`) to both the Add Cluster
  and Edit Cluster modals in `app.R`.
- Cluster colors are saved/loaded via `ksl_save_clusters()` / `ksl_load_clusters()`.
- `ksl_cluster_color()` in `R/rack_ui.R` reads user-configured colors from
  `KSL_CLUSTERS_CFG` first, then falls back to the default palette
  (`KSL_CLUSTER_COLOURS_DEFAULT`), then to a hash-based color.
- Added `KSL_TYPE_COLOURS` palette and `ksl_type_color()` function for
  node-type-based coloring (gpu=green, cpu=blue, headnode=gold, storage=purple,
  network=steel, switch=steel, pdu=brown, infra=gray, unknown=dark gray).
- **Rack slot coloring scheme (two independent signals):**
  - **Left border (3px solid):** node TYPE color via `ksl_type_color()`.
  - **Right border (4px solid):** CLUSTER color via `ksl_cluster_color()`.
  - Background: mode colour (temperature/power/CPU/GPU/Slurm/health) unchanged.
- Slurm tab and Nodes tab: Cluster column cell is highlighted with the
  cluster's color as a left-border bar + subtle background tint via
  `DT::formatStyle()`.
- `config_reload()` dependency added to `rack_view`, `nodes_table`, and
  `slurm_table` outputs so they refresh when cluster colors are edited.
- Inventory edits trigger `layout_trigger()` which invalidates `view_data()`,
  so rack view and tables re-render with updated cluster assignments.
- Added type legend and cluster legend above the rack grid in `app.R`.
- Added CSS for `.ksl-type-legend`, `.ksl-cluster-legend`, and
  `.ksl-color-picker` in `www/styles.css`.
- Config page cluster table shows a color swatch column.
- Default colors: PIONEER=#2F6E8F (blue), MARKOV02=#A5741B (amber).

### IPMI OOB via hpcmgmt1 lanplus (done)
- `agents/ipmi/collect_all.py` `ipmitool_oob()` now accepts an `oob_host`
  parameter. When set (e.g. `hpcmgmt1`), it SSHes to the OOB node and runs
  `ipmitool -I lanplus -E` there, instead of running locally on kslpower.
- Password is passed via `IPMI_PASSWORD` env var + `ipmitool -E`, never `-P`
  (which is visible in `ps`).
- Added `_shell_quote()` helper for safe shell interpolation of credentials.
- `collect_all()` reads `oob_execution_node` from config and passes it into
  `creds["oob_host"]`, which flows through `build_node_record()` to all
  `ipmitool_collect()` calls (power, SDR, FRU, SEL).
- In-band fallback remains available when `fallback_inband=True` in config.
- "Test All Inventory" path fixed: `sdr type temperature` → `sdr` (full SDR)
  with broader grep for temp/inlet/exhaust.
- Frontend IPMI paths (power control, SOL console, test lanplus, test all)
  already used SSH to hpcmgmt1 via lanplus with `-E` — no change needed.

### Verification (done)
- 86 Python tests pass.
- R syntax checks pass for all R files.
- Bash syntax checks pass.
- Services active.
- All 226 nodes in snapshot render successfully in `ksl_node_drawer()` when
  tested in isolation with Rscript.

---

## 7. Known Bugs (ACTIVE — fix these)

### Bug 1: Node click crashes Shiny (HIGH PRIORITY)

**Symptom:** User reports "It crashes when I click on the nodes."
**Journalctl shows:**
```
Warning: Error in writeImpl: Text to be written must be a length-one character vector
```
**Service behavior:** `ksl-shiny.service` restarts every ~5 minutes.

**Investigation done:**
- All 226 nodes in the current snapshot render successfully via
  `ksl_node_drawer()` when tested in isolation with Rscript (all R files
  sourced, `shinyterminal` loaded).
- The snapshot data is well-formed: all OS/BMC metrics are properly wrapped
  metric envelopes (dicts with `value`/`status`/`source`/`collected_at`).
- The error is a Shiny `writeImpl` error, meaning an output rendering
  function is returning a multi-element character vector instead of a
  length-one string.

**Likely causes to investigate:**
1. A `renderUI`/`renderText` output in the node modal that produces a
   multi-element character vector. Check `output$power_action_output`,
   `output$maint_action_output`, `output$console_status`,
   `output$confirm_action_ui` in `app.R`.
2. `res$output` on app.R lines 1736 and 1753 — if `res$output` is a vector,
   `div(..., res$output)` would produce the error.
3. The `shinyterminal` package interaction with the modal — the terminal UI
   might not initialize correctly inside a modalDialog.
4. A reactive that fires when `current_node()` changes and produces a
   multi-element vector.
5. The `find_node_rack_slot()` or `ksl_resolve_node()` function might return
   a vector in some edge case.

**To debug:**
- Add `tryCatch` around the `observeEvent(input$node_click, ...)` body in
  `app.R` (line 951) to catch and log the actual error.
- Check if the crash happens for all nodes or only specific ones.
- Run the Shiny app in debug mode: `options(shiny.error = function() { traceback(2) })`.
- Check if removing the Console tab from `ksl_node_drawer()` prevents the
  crash (to isolate `shinyterminal` issues).

### Bug 2: IPMI uses in-band for all collection (USER REQUEST — fix this)

**User's latest request:** "Don't use in-band for all IPMI; use lanplus from
the OOB node."

**Current state:**
- `agents/ipmi/collect_all.py` has `ipmitool_collect()` (line 235) which tries
  OOB first, then falls back to in-band.
- OOB uses `ipmitool -I lanplus -H <bmc> -U root -P <pass>` from the collector
  host (kslpower).
- **Problem:** kslpower cannot reach BMC private subnets
  (`192.168.176.0/20`). The OOB path always fails, so everything falls back
  to in-band.
- The config has `"oob_execution_node": "hpcmgmt1"` but the collector doesn't
  use it — OOB commands run locally on kslpower, not via SSH to hpcmgmt1.

**What needs to happen:**
- OOB IPMI commands (`ipmitool -I lanplus`) must be dispatched via SSH to
  `hpcmgmt1` (the OOB execution node), which has access to BMC subnets.
- The `ipmitool_oob()` function (line 195) should SSH to `hpcmgmt1` and run
  ipmitool there, not run it locally.
- Credentials must be passed via `IPMI_PASSWORD` env var + `ipmitool -E`,
  never `-P` on the command line (visible in `ps`).
- In-band fallback should remain available but should not be the primary path.
- The `bmc.access` field should correctly reflect `out_of_band` when OOB
  succeeds via hpcmgmt1.

**Implementation approach:**
1. Modify `ipmitool_oob()` to accept an `oob_host` parameter (default
   `hpcmgmt1`).
2. SSH to `hpcmgmt1` and run `IPMI_PASSWORD=<pass> ipmitool -I lanplus -E -H
   <bmc> -U <user> <command>`.
3. Use `ssh_inline_run()` or similar to avoid shell injection.
4. Read `oob_execution_node` from config in `collect_all()` and pass it
   through.
5. Test with a real node's BMC IP from `bmc_map.txt`.

**Security constraints:**
- Credentials file `/etc/ksl-hpc/bmc_creds.json` is root-only. Never expose
  its contents.
- Pass password via `IPMI_PASSWORD` env var + `ipmitool -E`, never `-P`.
- Never put credentials in Shiny, git, rack CSV, or browser responses.

---

## 8. Pending Tasks

### Immediate (from user requests)

1. **Fix node click crash** — See Bug 1 above.
2. **Switch IPMI to lanplus from OOB node** — See Bug 2 above. The user
   explicitly said: "Don't use in-band for all IPMI; use lanplus from the OOB
   node."

### Explicitly pending from earlier work

3. **Obtain approval before deploying `slurm_agent.py` to hpcmaster1.**
4. **Clean up Test All Inventory** — may still use `sdr type temperature` and
   insecure fallback password handling with `-P`. Should use secure
   `IPMI_PASSWORD`/`-E` handling and SDR consistently.
5. **Decide whether to commit changes** — no commit has been requested yet.

---

## 9. Traps Already Fixed — Do Not Reintroduce

1. **SSH banner** appears on stdout *and* stderr for every connection. Parse
   only `#K|` sentinel lines; skip banner lines in error classification.
2. **`pdsh /bin/sh -s` with stdin hangs.** Probes are base64-encoded and
   decoded remotely. Keep probes as static constants — never interpolate
   input.
3. **`sinfo -N %R` is the partition.** The reason is `%E`.
4. **`mixed-` = `MIXED+PLANNED`**, not draining. Take state from `scontrol`
   and keep base state separate from flags.
5. **`nvidia-smi` is installed on CPU nodes** and fails there normally. Use
   Slurm `Gres` to decide whether GPUs are expected before calling it a
   fault.
6. **Every Dell node has ≥1 SEL entry.** Never warn on entry count alone.
7. **`DOWN+DRAIN` exists.** DOWN wins for display.
8. **Job names contain `,` and may contain `|`.** Keep `%j` last in the
   squeue format and split with a bounded maxsplit.
9. **R: `ksl_or_dash()` returns a character.** Use `%s`, never `%d`, with it.
10. **`ipmitool fru` returns many FRU devices** (system board, PSUs,
    backplanes, NICs, RAID). Only `Builtin FRU Device (ID 0)` is the server.
    Parsing all sections and letting the last win reports a NIC as the node
    model.
11. **Node names exist in two forms** and mixing them silently breaks
    features:

    | Form | Example | Used by |
    |---|---|---|
    | Slurm | `compt349` | snapshot keys, `scontrol`, `sinfo`, pdsh targets |
    | legacy | `comp349` | rack CSV, `bmc_map.txt` on hpcmgmt1 |

    The difference is a `t` before the trailing digits. Always convert with
    `ksl_slurm_name()` / `ksl_legacy_name()` and resolve snapshot lookups
    with `ksl_resolve_node()` (all in `R/api_client.R`). Never hand-roll the
    regex: appending `t` unconditionally yields `gput063` → `gputt063`,
    which matches nothing. Power control must use the **legacy** name; Slurm
    actions the **Slurm** name.

---

## 10. Invariants to Preserve

- Shiny never runs infrastructure commands and never parses raw tool output.
- Missing telemetry is `null` + status, never `0`. CPU nodes show `CPU NODE`
  for GPU metrics.
- Every metric carries `value`/`status`/`source`/`collected_at`.
- Stale data keeps its value but is relabelled `STALE` with age.
- One node's failure must not break a rack or the snapshot.
- Colour is never the only signal; always render text too.
- Node names are validated by allowlist **and** against trusted inventory.
- Unimplemented features say "NOT ENABLED" explicitly; no placeholder that
  pretends to work.
- User-configured display names must be rendered exactly as entered,
  including case (e.g. `MARKOV02`).
- A fresh installation starts empty.
- Applying inventory overwrites rack inventory rather than appending
  duplicate records.
- Rack coloring and legends accurately reflect cluster assignments.
- OOB management nodes (`hpcmgmt1`, `hpcmgmt3`) must not be represented as
  Slurm clusters.

---

## 11. BMC / Out-of-Band Notes

BMC subnets (`192.168.176.0/20`, e.g. `192.168.180.72`, `192.168.177.201`)
are **not routable** from hpcmaster1 or kslpower. Only `hpcmgmt1` can reach
them.

Current state:
- In-band IPMI via pdsh works but needs a running OS. It cannot serve
  powered-off nodes or SOL console.
- Data is tagged `source=ipmi_inband`, `access=in_band`, with a `limitation`
  string.
- OOB via `hpcmgmt1` is configured but **not yet implemented** in the
  collector (see Bug 2).

Credentials policy:
- Root-only file on hpcmaster1 outside git, referenced by name.
- Passed via `IPMI_PASSWORD` env var + `ipmitool -E`.
- **Never** `-P` on a command line (visible in `ps`).
- Never in Shiny, git, the rack CSV, or any browser response.

---

## 12. Rack Layout

No rack/RU source exists on this cluster. `config/racks.csv` must be supplied
by operators; `config/racks.example.csv` has invented RU positions and is for
development only. The app never silently falls back to the example. Set
`height` correctly (R760xa = 2U) or the rack drawing will be wrong.

### Rack slot rendering

In `R/rack_ui.R`, `ksl_render_slot()` renders server and infrastructure slots:
- `.ksl-slot-name` — device/node name
- `.ksl-slot-value` — active mode value
- `.ksl-slot-sub` — optional subtitle (job count, GPU count)
- `.ksl-slot-cluster` — cluster display name (hidden in rack grid via CSS)

**Color scheme (two independent signals):**
- **Left border (3px solid):** node TYPE via `ksl_type_color()`.
  Colors: gpu=#10b981 (green), cpu=#3b82f6 (blue), headnode=#c9a227 (gold),
  storage=#8b5cf6 (purple), network/switch=#4a7fa8 (steel), pdu=#a16207 (brown),
  infrastructure=#6b7280 (gray).
- **Right border (4px solid):** CLUSTER via `ksl_cluster_color()`.
  User-configurable per cluster via Config > Edit Cluster (color picker).
- **Background:** mode colour (temperature/power/CPU/GPU/Slurm/health).
- **Slurm + Nodes tabs:** Cluster column cell highlighted with cluster color
  (left-border bar + subtle background tint) via `DT::formatStyle()`.

**Config:**
- Cluster colors are user-configurable via the Config > Edit Cluster modal
  (HTML5 color picker). Stored as `color` field in `clusters.json`.
- `ksl_cluster_color()` checks user config first, then
  `KSL_CLUSTER_COLOURS_DEFAULT`, then hash-based fallback.

**Legends:**
- Type legend (`.ksl-type-legend`) and cluster legend (`.ksl-cluster-legend`)
  are rendered above the rack grid in `app.R` `output$rack_view`.

CSS in `www/styles.css`:
- `.ksl-slot` (line 243): flex row with `gap: 6px`.
- `.ksl-slot-name` (line 293): monospace, bold, 11px, min-width 70px.
- `.ksl-slot-value` (line 299): monospace, 11px, flex 1 1 auto.
- `.ksl-slot-cluster` (line 309): monospace, 8px, hidden in rack grid.
- `.ksl-slot-infra` (line 261): no longer has hardcoded border-left; set inline.
- `.ksl-type-legend`, `.ksl-cluster-legend`, `.ksl-color-picker`: new styles
  at end of file.

---

## 13. Recent Context (from prior conversation)

The prior conversation worked on:
1. Switching IPMI sensor collection from `sensor list` to `sdr`.
2. Removing per-sensor status/state fields and the sensor "State" column.
3. Removing the sensor "Unit" column and converting MB to GB.
4. Improving inline number/unit formatting.
5. Fixing rack-view text spacing (node name and cluster text were
   concatenated as `classct006MARKOV02`).

The rack text spacing fix added `gap: 6px` to `.ksl-slot` in CSS. The cluster
tag is hidden in rack view via `display: none`. The user then reported that
clicking nodes crashes the app, and requested that IPMI use lanplus from the
OOB node instead of in-band for all collection.

---

## 14. Quick Start for the Next Agent

1. Read this document and `/opt/ksl-hpc-ops/AGENTS.md`.
2. Reproduce the node-click crash:
   - Start a browser preview: `browser_preview` on `http://localhost:3838/`.
   - Click a node in the rack view.
   - Check `journalctl -u ksl-shiny.service --no-pager -n 50` for errors.
3. Fix the crash (Bug 1).
4. Implement OOB IPMI via hpcmgmt1 with lanplus (Bug 2).
5. Run verification:
   ```bash
   cd /opt/ksl-hpc-api && python3 -m unittest discover -s tests -q
   cd /opt/ksl-hpc-ops && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
   ```
6. Restart Shiny: `systemctl restart ksl-shiny.service`.
7. Do NOT commit unless the user asks. Do NOT deploy to hpcmaster1 without
   approval.
8. Cluster colors can be changed via Config > Edit Cluster (color picker).
   They are saved in `clusters.json` and applied as rack slot background
   shades. Node type colors are hardcoded in `KSL_TYPE_COLOURS` in
   `R/rack_ui.R` and applied as the left border bar.
