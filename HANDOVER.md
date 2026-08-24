# KSL HPC Operations Dashboard — AI Agent Handover

> **Read this first.** This document is the authoritative handover for any AI
> agent continuing work on the KSL HPC Operations Dashboard. It supersedes
> verbal context from prior sessions. Read `/opt/ksl-hpc-ops/AGENTS.md` for
> operational constraints before making changes.

**Last updated:** 2026-08-20 (rev 5)
**State:** kslpower frontend + hpcmgmt1 application/operations — production

---

## 1. Project Overview

**COPS — Cluster Operations Platform & Services.**  A production-quality HPC
operations dashboard for an out-of-band managed data center with multiple
Slurm clusters.

**Official user endpoint: `http://kslpower.utech.case.edu:3838/`**

### Architecture

```
Browser
   |
   v
kslpower:3838                      <- Frontend / Access Layer (nginx)
   |  proxies to 127.0.0.1:3837
   |  (sshd reverse-forward)
   |
   |  reverse SSH tunnel, initiated BY hpcmgmt1
   |  (ksl-hpc-ops-tunnel.service: -R 127.0.0.1:3837:127.0.0.1:3838)
   v
hpcmgmt1 127.0.0.1:3838            <- Application / Operations Layer
  COPS Shiny (loopback ONLY, ksl-hpc-ops-shiny.service)
     |
     | reads cached node data from /etc/ksl-hpc-ops/collection/
     |
     +-- local ipmitool -I lanplus --> BMC
     |
     +-- local pdsh --> target compute nodes
     |
     +-- SSH --> Slurm head nodes (markov01 / hpc11 / hpcmaster1)
                       +-- sinfo/scontrol/squeue/sacct
```

**Ownership and trust:**

| Item | Value |
|---|---|
| Shiny owner | `ksl-hpc-ops-shiny.service` on hpcmgmt1, binds `127.0.0.1:3838` only |
| Tunnel owner | `ksl-hpc-ops-tunnel.service` on hpcmgmt1, `Restart=always` |
| Tunnel direction | initiated by hpcmgmt1 toward kslpower (`root@kslpower.utech.cwru.edu`, same host as `.case.edu`) |
| SSH trust | `hpcmgmt1 -> kslpower` only; the COPS `root@kslpower` key was REMOVED from hpcmgmt1's authorized_keys (2026-08-20) |
| Tunnel key restrictions | `no-agent-forwarding,no-X11-forwarding` on kslpower's authorized_keys entry |
| kslpower role | browser access only — NO collectors, NO infrastructure commands, NOT a jump host |
| hpcmgmt1 direct exposure | NONE (nginx on hpcmgmt1 stopped/disabled; conf at `/etc/nginx/conf.d/ksl-hpc-ops.conf.disabled`) |

**Frontend verification:**

```bash
# hpcmgmt1
ss -lntp | grep ':3838'                    # 127.0.0.1:3838 only
curl -I http://127.0.0.1:3838/             # 200
systemctl status ksl-hpc-ops-shiny ksl-hpc-ops-refresh ksl-hpc-ops-tunnel

# anywhere
curl -I http://kslpower.utech.case.edu:3838/   # 200 (WebSocket upgrade -> 101)
```

All collectors are independent (IPMI, SSH, Slurm).  Each writes to its own
directory under `/etc/ksl-hpc-ops/collection/` and has its own state file.
The merge engine combines the per-source files into
`/etc/ksl-hpc-ops/collection/nodes/<hostname>.json` and a combined
`/etc/ksl-hpc-ops/collection/merged/all.json`.

**Key invariant:** Shiny never runs infrastructure commands and never parses
raw tool output. It reads the merged cache. Collection is driven from
`hpcmgmt1` using local `ipmitool`, local `pdsh`/`ssh`, and the R `ssh` package
for Slurm head nodes.

### Throughput

Collection is parallel on hpcmgmt1 (`xargs -P` for IPMI, native `pdsh` for
node SSH). R never issues one remote command per node in a loop. Tuned in the
**live** config `/etc/ksl-hpc/clusters/clusters.json` — not the repo template:

* `ipmi.max_workers` (default 64)
* `ssh.max_workers` (default 64)

Measured against the real 346-BMC inventory (2026-08-20): IPMI ~99 s,
SSH ~36 s for 307 eligible nodes (295 reachable, full telemetry), Slurm ~3 s,
merge ~10 s.

The SSH collector opens **one** session per node that returns reachability and
all telemetry together. See "Collection performance" in `AGENTS.md` for the six
invariants that preserve this; the most important is not reintroducing a second
per-node telemetry round trip.

### Mandatory collection sequence

1. Fan out `ipmitool -I lanplus ... chassis power status` locally on
   `hpcmgmt1` to every configured BMC and finish the inventory-wide
   classification.
2. Classify power as `on`, `off`, `unknown`, or `bmc_unreachable`.
3. Build the SSH target set from `power=on` PLUS `power=bmc_unreachable` and
   `power=unknown` — a broken/misconfigured BMC must not hide a running node
   (e.g. the aisc0x nodes whose iDRACs reject IPMI sessions).  Only explicit
   `power=off` is excluded and becomes `not_attempted_powered_off`.
   Unknown/BMC failure with no SSH answer stays `not_attempted_power_unknown`
   and is never mislabeled as off.  SSH success never rewrites power.
4. Collect OS/node telemetry only after SSH validation succeeds.
5. Collect configured Slurm clusters independently.
6. Merge without allowing one source to infer or overwrite another source.

The current inventory has 352 rows with configured BMC IPv4 addresses. Rack
objects historically labeled CPU but lacking a BMC address are excluded from
the collector target list. The UI still retains those rows as layout objects.

BMC credentials are read locally on `hpcmgmt1` from
`/etc/ksl-hpc/bmc_creds.json` (mode 0600). The password is exported only to
`ipmitool -E`; it does not enter R memory, argv, source JSON, or logs.

Regression command: `Rscript tests/test-collection.R`.

**Key invariant:** Shiny never runs infrastructure commands and never parses
raw tool output. It reads a cached, normalized JSON snapshot. The backend
collects, merges, and writes the snapshot periodically.

### Hosts

| Host | Role | OS | Notes |
|---|---|---|---|
| `hpcmgmt1` | Single application, collection, cache, IPMI, node-management, and orchestration host | RHEL 8.10, R 4.3.3 | Runs the Shiny frontend, all collectors, the merge engine, tmux/SOL consoles, and the cache. Has direct BMC subnet access, compute-node SSH access, and SSH to Slurm head nodes. |
| `markov01` | MARKOV Slurm head node | — | Passwordless SSH from hpcmgmt1 for sinfo/scontrol/squeue/sacct. |
| `hpc11` | MARKOV03 Slurm head node | — | Passwordless SSH from hpcmgmt1 for sinfo/scontrol/squeue/sacct. |
| `hpcmaster1` | PIONEER Slurm head node | RHEL 8.10, Python **3.6.8** | Passwordless SSH from hpcmgmt1. **Write policy: read-only commands OK; any file write/install/config change requires explicit user approval.** |

### Cluster configuration

`/opt/ksl-hpc-ops/config/clusters.json` (template) — live config at
`/etc/ksl-hpc/clusters/clusters.json`:

| Internal name | Display name | Head node |
|---|---|---|
| `markov2` | `MARKOV` | `markov01` |
| `markov3` | `MARKOV03` | `hpc11` |
| `smaster2` | `PIONEER` | `hpcmaster1` |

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

### Collectors (R — the Python `/opt/ksl-hpc-api` tree is RETIRED)

The collectors were migrated from the historical Python backend into R inside
this repository.  `/opt/ksl-hpc-api` may still exist on disk but is no longer
part of the production path; do not modify it or reference it in new work.

| Path | Purpose |
|---|---|
| `/opt/ksl-hpc-ops/R/collect.R` | IPMI/SSH/Slurm collectors, probe, parsers, merge engine. |
| `/opt/ksl-hpc-ops/R/ssh.R` | `exec_local`, `exec_local_bash`, `exec_pdsh`, single-node SSH helpers. |
| `/opt/ksl-hpc-ops/bin/ksl-collect` | Collector dispatcher (`--ipmi --ssh --slurm --all --force`). |
| `/opt/ksl-hpc-ops/bin/ksl-refresh` | systemd-managed refresh loop (fast Slurm cycle + full sweep). |
| `/opt/ksl-hpc-ops/tests/test-collection.R` | Collection regression tests (must stay green). |

### Services (hpcmgmt1)

| Service | Status | Port |
|---|---|---|
| `ksl-hpc-ops-shiny.service` | active | `127.0.0.1:3838` (loopback ONLY) |
| `ksl-hpc-ops-refresh.service` | active | — (background collector loop) |
| `ksl-hpc-ops-tunnel.service` | active | reverse `-R 127.0.0.1:3837:127.0.0.1:3838` to kslpower |

systemd unit files are in `deploy/systemd/` in the repo.

### Config

| Path | Purpose |
|---|---|
| `/etc/ksl-hpc/clusters/clusters.json` | **LIVE** cluster definitions, IPMI/SSH worker config (`KSL_CLUSTERS_CONFIG`). |
| `/opt/ksl-hpc-ops/config/clusters.json` | Repo template only — editing it does not change runtime. |
| `/opt/ksl-hpc-ops/config/bmc_map.txt` | Node → BMC IP mapping (legacy names). |
| `/opt/ksl-hpc-ops/config/racks.csv` | Operator-supplied rack layout. |
| `/etc/ksl-hpc/bmc_creds.json` | BMC credentials (root-only, 0600). |
| `/etc/ksl-hpc/auth.json` | App password file (`KSL_APP_PASSWORD_FILE`). |

### Cache (live collection tree)

| Path | Purpose |
|---|---|
| `/etc/ksl-hpc-ops/collection/ipmi/` | Per-node IPMI records. |
| `/etc/ksl-hpc-ops/collection/ssh/` | Per-node SSH/telemetry records. |
| `/etc/ksl-hpc-ops/collection/slurm/<cluster>/` | Per-cluster Slurm records. |
| `/etc/ksl-hpc-ops/collection/nodes/<hostname>.json` | Merged per-node records. |
| `/etc/ksl-hpc-ops/collection/merged/all.json` | Combined snapshot read by Shiny. |
| `/etc/ksl-hpc-ops/collection/state/{ipmi,ssh,slurm}.json` | Collector state/progress (counts, durations). |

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
# Collection regression tests (must stay green)
cd /opt/ksl-hpc-ops && Rscript tests/test-collection.R

# R syntax check before running the app
cd /opt/ksl-hpc-ops && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done

# One-shot collection
/opt/ksl-hpc-ops/bin/ksl-collect --all --force

# Run frontend (debug, loopback only)
cd /opt/ksl-hpc-ops && R -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'

# Restart services
systemctl restart ksl-hpc-ops-shiny ksl-hpc-ops-refresh ksl-hpc-ops-tunnel

# Check logs
journalctl -u ksl-hpc-ops-shiny --no-pager -n 100
journalctl -u ksl-hpc-ops-refresh --no-pager -n 50
journalctl -u ksl-hpc-ops-tunnel --no-pager -n 20

# Frontend verification
ss -lntp | grep ':3838'                        # 127.0.0.1:3838 only on hpcmgmt1
curl -I http://127.0.0.1:3838/                 # 200 locally
curl -I http://kslpower.utech.case.edu:3838/   # 200 through the frontend
```

---

## 5. Python Constraint

hpcmaster1 has **Python 3.6.8**. No dataclasses, no walrus operator, no
f-string `=`. Use `subprocess.Popen(...).communicate(timeout=)`, not
`subprocess.run(capture_output=True)`. Test collector changes on hpcmaster1's
interpreter, not only on hpcmgmt1's newer Python.

---

## 6. Completed Work (current state)

### Frontend / Access layer (2026-08-20)
- `kslpower` is the official COPS frontend: `http://kslpower.utech.case.edu:3838/`.
- Shiny on hpcmgmt1 binds `127.0.0.1:3838` only; hpcmgmt1 nginx exposure
  removed (service stopped/disabled, conf renamed `.disabled`).
- Reverse tunnel `ksl-hpc-ops-tunnel.service` initiated by hpcmgmt1
  (`-R 127.0.0.1:3837:127.0.0.1:3838`), `Restart=always`, verified restart
  recovery and WebSocket 101 end-to-end.
- COPS `root@kslpower` key removed from hpcmgmt1 authorized_keys (backup
  kept: `/root/.ssh/authorized_keys.bak-*`); verified key auth is now denied.
- Tunnel key on kslpower restricted: `no-agent-forwarding,no-X11-forwarding`.

### Collection (R, all local on hpcmgmt1)
- IPMI-first hard gate: power discovery for all configured BMCs before SSH;
  `off` → `not_attempted_powered_off`, unknown/BMC failure →
  `not_attempted_power_unknown`.
- Single-pass SSH probe via native `pdsh` fanout: one session per powered-on
  node returns reachability AND all telemetry sections
  (`__KSL_HOST__/__KSL_OS__/__KSL_HW__/__KSL_FS__/__KSL_GPU__/__KSL_DETAIL__`).
- Per-target pdsh grouping (`ksl_group_pdsh_lines`) keeps each node's error
  text for classification (authentication_failed, timeout, unreachable, ...);
  one failed node never fails the batch.
- In-band fallback through the node's Slurm head when direct SSH fails.
- Kernel version collected (`uname -r`) into `hardware$kernel`.
- Optional tools guarded with `command -v` (nvidia-smi, systemctl, ip).
- Slurm collected per cluster in parallel forked sessions; text parsing
  (Slurm 25.05 has no JSON plugin).
- Collector state files carry counts and durations for observability.

### UI
- Rack slots: body background = node hardware type colour; Slurm/health/power
  state shown as a coloured badge (single effective state, e.g.
  `MIXED+DRAIN` → `DRAIN`, `DOWN+DRAIN` → `DOWN`); cluster badge like PIONEER.
- Global Slurm palette `KSL_SLURM_COLOURS` + `ksl_slurm_lookup()` /
  `ksl_slurm_color()` used by rack and node UI.

---

## 7. Known Bugs

### Bug 1: Node click crash (RESOLVED)
The historical `writeImpl` crash on node click no longer occurs (no
occurrences in journal; `NRestarts=0`).  Root causes were fixed in the node
drawer/console rework (tab restore feedback loop, SOL/tmux tryCatch).

### Bug 2: IPMI collection (RESOLVED)
IPMI runs locally on hpcmgmt1 with `ipmitool -I lanplus` and `-E`; the old
split topology is gone.

### Bug 3: system2 timeout with wait=FALSE (RESOLVED 2026-08-20)
`exec_local()` passed `timeout` even for background (`wait=FALSE`) launches,
which R rejects ("Timeout with background running processes is not
supported").  Timeout is now applied only when `wait=TRUE`.

---

## 8. Pending Tasks

1. **`sdle3103` is unreachable** (`No route to host` toward `sdlet3103`) —
   real network/DNS issue, not a collector bug.  The record is correctly
   classified `unreachable`.
2. **Known-hosts pre-clean tradeoff** — the SSH sweep removes each target's
   known_hosts entry before `accept-new` re-enrols it, so reimaged nodes never
   need operator action.  On this private management network the residual
   MITM window is accepted; revisit if node keys become centrally managed.
3. **`/opt/ksl-hpc-api` (retired Python tree)** still exists on disk; remove
   once nothing external references it.
4. **hpcmaster1 write policy** unchanged: read-only scheduler commands only,
   file writes need explicit approval.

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
  including case (e.g. `MARKOV`).
- A fresh installation starts empty.
- Applying inventory overwrites rack inventory rather than appending
  duplicate records.
- Rack coloring and legends accurately reflect cluster assignments.
- Management hosts (`hpcmgmt1`) must not be represented as
  Slurm clusters.

---

## 11. BMC / Out-of-Band Notes

BMC subnets (`192.168.176.0/20`, e.g. `192.168.180.72`, `192.168.177.201`)
are directly routable from `hpcmgmt1`, which runs `ipmitool -I lanplus`
locally to every BMC.

Current state:
- OOB via local `ipmitool -I lanplus` on `hpcmgmt1` is the primary path for
  power discovery, detailed IPMI telemetry, SOL console, and single-node
  power actions.
- In-band IPMI via pdsh works but needs a running OS. It cannot serve
  powered-off nodes or SOL console.
- Data is tagged `source=ipmi_inband`, `access=in_band`, with a `limitation`
  string.

Credentials policy:
- Root-only file on hpcmgmt1 outside git, referenced by name.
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

## 14. Production audit status — 2026-08-24

### Current baseline

- Repository: `/opt/ksl-hpc-ops`
- Remote: `https://github.com/mostafaabuzaid25/ksl-hpc-ops.git`
- Branches created: `development`, `production`
- Starting commit: `6bd8a37` (Replace visNetwork graph with infographic in Topology tab)
- Final commit: `4d46e3c` (Config > Dev mode switch and app.R telemetry parse fix)

### Delivered in this pass

- `bin/cops-sanity-check` — PASS/WARN/FAIL runtime validator.
- `R/recommendations.R` — evidence-backed recommendation engine.
- `R/report.R`, `R/report_ui.R` — Data Center Report HTML export.
- `R/sel_library.R`, `bin/cops-sel-archive`, updated `bin/ksl-sel-live` —
  SEL interpretation and safe archive-before-clear.
- `R/docs_ui.R` — Config > Documentation tab.
- `docs/user-guide.md` — operator/administrator/developer guide.
- `deploy/systemd/ksl-hpc-ops-shiny-dev.service` — isolated dev on `127.0.0.1:3839`.
- `CHANGELOG.md`, `README.md`, `AGENTS.md` updated.
- `R/dev_switch.R` and `app.R` — Config > Dev mode switch.
- Corrupted `app.R` telemetry line `!nzccreat _telemetry(telem)` fixed.
- `/var/lib/cops-auth/auth.sqlite` tightened to `0600`.
- `/var/lib/cops/sel-archive` created.

### `bin/cops-sanity-check` results

| Metric | Value |
|--------|-------|
| PASS   | 55 |
| WARN   | 3 |
| FAIL   | 1 |
| SKIP   | 0 |
| OVERALL | FAIL (data condition) |

WARN items:
- `github` and `gitlab` named Git remotes are not configured.
- Duplicate OS IPs: `129.22.100.180`, `169.254.1.2` (observed in the merged snapshot).

FAIL item:
- Duplicate BMC IPs in `config/bmc_map.txt`: `192.168.180.208`, `192.168.183.18`.
  These are live config data and require operator review before editing.

### Runtime services

| Service | Status | Port |
|---------|--------|------|
| `ksl-hpc-ops-shiny`       | active | 127.0.0.1:3838 |
| `ksl-hpc-ops-shiny-dev`   | active | 127.0.0.1:3839 |
| `ksl-hpc-ops-refresh`     | active | — |
| `ksl-hpc-ops-tunnel`      | active | — |
| `ksl-hpc-ops-websockify`  | active | 127.0.0.1:6080 |

### Outstanding work

- Push `development` and `production` branches to GitHub. Branches are created
  locally at `4d46e3c`; `git push` requires a configured SSH deploy key or
  token (the local `id_ed25519` is not authorized for `git@github.com`).
- Deep test campaign on `comp349` for report export, SEL workflow, and
  development/prod isolation.
- Resolve duplicate BMC IPs in `config/bmc_map.txt`.

### Contacts / topology

- Management node: `hpcmgmt1`
- Frontend host: `kslpower.utech.case.edu:3838`
- Reverse tunnel: `kslpower:3837` -> `hpcmgmt1:3838`
- Websockify: `kslpower:6080` -> `hpcmgmt1:6080`

## 14. Quick Start for the Next Agent

1. Read this document and `/opt/ksl-hpc-ops/AGENTS.md`.
2. Run verification:
   ```bash
   cd /opt/ksl-hpc-ops && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
   ./bin/cops-sanity-check
   ```
3. Restart production if needed:
   ```bash
   systemctl restart ksl-hpc-ops-shiny ksl-hpc-ops-websockify
   systemctl is-active ksl-hpc-ops-shiny ksl-hpc-ops-websockify ksl-hpc-ops-refresh
   ```
4. Do NOT commit unless the user asks. Do NOT deploy to `hpcmaster1` without
   approval.
