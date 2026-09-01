# COPS HPC Operations Dashboard — AI Agent Handover

> **Read this first.** This document is the authoritative handover for any AI
> agent continuing work on the COPS HPC Operations Dashboard. It supersedes
> verbal context from prior sessions. Read `<COPS_APP_DIR>/AGENTS.md` for
> operational constraints before making changes.

**Last updated:** 2026-08-31 (deep-review addendum)
**State:** Development hardening; release decision pending the current deep
review and environment-specific validation

> The long-form operational record below preserves historical deployment
> observations and can contain stale line numbers, counts, endpoints, and
> implementation descriptions. It is not proof that the current working tree
> is production-ready. Use current source, tests, and
> [`docs/public-release-checklist.md`](docs/public-release-checklist.md) for a
> release decision.

## Current deep-review addendum (2026-08-31)

The current working tree introduces these boundaries. They must remain covered
by offline regressions and still require live deployment validation before
release:

- Sensitive handlers make an exact authorization decision against NORMAL auth
  mode, the current username, a valid non-touching bearer-session lookup, and
  the backend capability map.
- `view_data()` applies capability scope before rendering. Fleet data requires
  a global data-view capability; cluster-only grants receive only their nodes
  and rack slots, with global issues/facilities data removed.
- Custom-rule remote execution is separated from notification administration
  through `custom-rules:manage` and `custom-rules:execute`, granted by default
  only to `cops-custom-rule-admin`. Scheduled rules are disabled if their
  recorded owner loses execution authority.
- Console grants are bound to the authenticated session. Logout, revocation,
  policy invalidation, and session end revoke helpers and clear sensitive node
  state; SOL does not auto-attach another operator's pane.
- Combined node collection uses `raw/<run-id>` staging, a bounded process-tree
  timeout, the common PID-owned writer lock, explicit failure records for
  missing workers, and `partial` rather than successful completion for an
  incomplete generation.
- Snapshot history deduplicates timestamp-only fleet rewrites, records changed
  node metrics plus a heartbeat, bounds semantic reuse by restore interval, and
  does not recompress an existing restore payload.
- Power mutation is fail closed: it requires exact `bmc:power`, LIVE fresh
  successful Slurm evidence, explicit completed DRAINED, exactly zero jobs,
  and an actor/target/nonce/expiry/evidence-bound confirmation rechecked at the
  executor boundary.
- Public documentation renders through server and browser allowlists that
  escape raw HTML and reject executable or obfuscated URLs.

Focused offline regressions:

```bash
Rscript --vanilla tests/test-capability-scope.R
Rscript --vanilla tests/test-collection-generation.R
Rscript --vanilla tests/test-console-security.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-docs-security.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-snapshot-history.R
```

---

## 1. Project Overview

**COPS — Cluster Operations Platform & Services.** An HPC operations dashboard
for an out-of-band managed data center with multiple Slurm clusters. It is
currently beta/development software and must not be described as production
ready solely because offline checks pass.

**Reference user endpoint: `https://<COPS_FND>/`**

### Architecture

```
Browser
   |
   v
<COPS_FND>:<COPS_SHINY_PORT>                      <- Frontend / Access Layer (nginx)
   |  proxies to 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>
   |  (sshd reverse-forward)
   |
   |  reverse SSH tunnel, initiated BY <COPS_MGMT>
   |  (cops-hpc-ops-tunnel.service: -R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT>)
   v
<COPS_MGMT> 127.0.0.1:<COPS_SHINY_PORT>            <- Application / Operations Layer
  COPS Shiny (loopback ONLY, cops-hpc-ops-shiny.service)
     |
     | reads cached node data from <COPS_COLLECTION_DIR>/
     |
     +-- local ipmitool -I lanplus --> BMC
     |
     +-- local pdsh --> target compute nodes
     |
     +-- SSH --> Slurm head nodes (configured head nodes)
                       +-- sinfo/scontrol/squeue/sacct
```

**Ownership and trust:**

| Item | Value |
|---|---|
| Shiny owner | `cops-hpc-ops-shiny.service` on <COPS_MGMT>, binds `127.0.0.1:<COPS_SHINY_PORT>` only |
| Tunnel owner | `cops-hpc-ops-tunnel.service` on <COPS_MGMT>, `Restart=always` |
| Tunnel direction | initiated by <COPS_MGMT> toward <COPS_FND> (`root@<COPS_FND>`, same host as `<COPS_FND>`) |
| SSH trust | `<COPS_MGMT> -> <COPS_FND>` only; the COPS `root@<COPS_FND>` key was REMOVED from <COPS_MGMT>'s authorized_keys (2026-08-20) |
| Tunnel key restrictions | `no-agent-forwarding,no-X11-forwarding` on <COPS_FND>'s authorized_keys entry |
| <COPS_FND> role | browser access only — NO collectors, NO infrastructure commands, NOT a jump host |
| <COPS_MGMT> direct exposure | NONE (nginx on <COPS_MGMT> stopped/disabled; conf at `/etc/nginx/conf.d/cops-hpc-ops.conf.disabled`) |

**Frontend verification:**

```bash
# <COPS_MGMT>

ss -lntp | grep ':<COPS_SHINY_PORT>'                    # 127.0.0.1:<COPS_SHINY_PORT> only
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/             # 200
systemctl status cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel

# anywhere

curl -I http://<COPS_FND>:<COPS_SHINY_PORT>/   # 200 (WebSocket upgrade -> 101)
```

All collectors are independent (IPMI, SSH, Slurm).  Each writes to its own
directory under `<COPS_COLLECTION_DIR>/` and has its own state file.
The merge engine combines the per-source files into
`<COPS_COLLECTION_DIR>/nodes/<hostname>.json` and a combined
`<COPS_COLLECTION_FILE>`.

**Key invariant:** Shiny render paths never run infrastructure commands or
parse raw collector output; they read the merged cache. Explicit, separately
authorized action handlers can invoke maintenance, console, SEL, collection,
or power workflows. Collection is driven from `<COPS_MGMT>` using local
`ipmitool`, local `pdsh`/`ssh`, and the R `ssh` package for Slurm head nodes.

### Throughput

Collection is parallel on <COPS_MGMT> (`xargs -P` for IPMI, native `pdsh` for
node SSH). R never issues one remote command per node in a loop. Tuned in the
**live** config `<COPS_CLUSTERS_CONFIG>` — not the repo template:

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
   `<COPS_MGMT>` to every configured BMC and finish the inventory-wide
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

BMC credentials are read locally on `<COPS_MGMT>` from
`<COPS_BMC_CREDS_FILE>` (mode 0600). The password is exported only to
`ipmitool -E`; it does not enter R memory, argv, source JSON, or logs.

Regression command: `Rscript tests/test-collection.R`.

**Key invariant:** Normal rendering reads a cached, normalized JSON snapshot;
only explicit authorized action paths execute operational commands. The
backend collects, merges, and writes the snapshot periodically.

### Hosts

| Host | Role | OS | Notes |
|---|---|---|---|
| `<COPS_MGMT>` | Single application, collection, cache, IPMI, node-management, and orchestration host | RHEL 8.10, R 4.3.3 | Runs the Shiny frontend, all collectors, the merge engine, tmux/SOL consoles, and the cache. Has direct BMC subnet access, compute-node SSH access, and SSH to Slurm head nodes. |
| `<COPS_SLURM_HEAD_EXAMPLE>` | Cluster A Slurm head node | — | Passwordless SSH from <COPS_MGMT> for sinfo/scontrol/squeue/sacct. |
| `<COPS_SLURM_HEAD_EXAMPLE>` | Cluster B Slurm head node | — | Passwordless SSH from <COPS_MGMT> for sinfo/scontrol/squeue/sacct. |
| `<COPS_SLURM_HEAD_EXAMPLE>` | Cluster C Slurm head node | RHEL 8.10, Python **3.6.8** | Passwordless SSH from <COPS_MGMT>. **Write policy: read-only commands OK; any file write/install/config change requires explicit user approval.** |

### Cluster configuration

`<COPS_APP_DIR>/config/clusters.json` (template) — live config at
`<COPS_CLUSTERS_CONFIG>`:

| Internal name | Display name | Head node |
|---|---|---|
| `cluster-a` | `Cluster A` | `<COPS_SLURM_HEAD_EXAMPLE>` |
| `cluster-b` | `Cluster B` | `<COPS_SLURM_HEAD_EXAMPLE>` |
| `cluster-c` | `Cluster C` | `<COPS_SLURM_HEAD_EXAMPLE>` |

Credentials file: `<COPS_BMC_CREDS_FILE>` (root-only, never expose)
BMC map: `<COPS_BMC_MAP_FILE>`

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
| `<COPS_APP_DIR>/app.R` | Main Shiny app (2870 lines). Server logic, observeEvents, modal dialogs. |
| `<COPS_APP_DIR>/R/node_ui.R` | Node drawer with tabs (Overview, Slurm, Jobs, Sensors, SEL, BIOS, Console, GPU). 926 lines. |
| `<COPS_APP_DIR>/R/rack_ui.R` | Rack grid rendering, slot appearance, tooltips. 450 lines. |
| `<COPS_APP_DIR>/R/rack_config.R` | Rack CSV loading and config UI. |
| `<COPS_APP_DIR>/R/rack_pdf.R` | PDF export of rack layouts. |
| `<COPS_APP_DIR>/R/api_client.R` | API client functions, name resolution (`cops_resolve_node`, `cops_slurm_name`, `cops_legacy_name`). |
| `<COPS_APP_DIR>/R/cache.R` | Cache read/write helpers. |
| `<COPS_APP_DIR>/www/styles.css` | All CSS (1003 lines). Rack slot styles around lines 243-315. |
| `<COPS_APP_DIR>/app.js` | Custom JavaScript. |
| `<COPS_APP_DIR>/index.html` | HTML template. |

### Collectors (R — the historical Python backend is RETIRED)

The collectors were migrated from the historical Python backend into R inside
this repository.  Any retired Python tree still on disk is no longer
part of the production path; do not modify it or reference it in new work.

| Path | Purpose |
|---|---|
| `<COPS_APP_DIR>/R/collect.R` | IPMI/SSH/Slurm collectors, probe, parsers, merge engine. |
| `<COPS_APP_DIR>/R/ssh.R` | `exec_local`, `exec_local_bash`, `exec_pdsh`, single-node SSH helpers. |
| `<COPS_APP_DIR>/bin/cops-collect` | Collector dispatcher (`--ipmi --ssh --slurm --all --force`). |
| `<COPS_APP_DIR>/bin/cops-refresh` | systemd-managed refresh loop (fast Slurm cycle + full sweep). |
| `<COPS_APP_DIR>/tests/test-collection.R` | Collection regression tests (must stay green). |

### Services (<COPS_MGMT>)

| Service | Status | Port |
|---|---|---|
| `cops-hpc-ops-shiny.service` | active | `127.0.0.1:<COPS_SHINY_PORT>` (loopback ONLY) |
| `cops-hpc-ops-refresh.service` | active | — (background collector loop) |
| `cops-hpc-ops-tunnel.service` | active | reverse `-R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT>` to <COPS_FND> |

systemd unit files are in `deploy/systemd/` in the repo.

### Config

| Path | Purpose |
|---|---|
| `<COPS_CLUSTERS_CONFIG>` | **LIVE** cluster definitions, IPMI/SSH worker config (`COPS_CLUSTERS_CONFIG`). |
| `<COPS_APP_DIR>/config/clusters.json` | Repo template only — editing it does not change runtime. |
| `<COPS_BMC_MAP_FILE>` | Node → BMC IP mapping (legacy names). |
| `<COPS_RACKS_FILE>` | Operator-supplied rack layout. |
| `<COPS_BMC_CREDS_FILE>` | BMC credentials (root-only, 0600). |
| `<COPS_AUTH_DB>` | Root/service-owned access state, password verifiers, sessions, and audit records. |

### Cache (live collection tree)

| Path | Purpose |
|---|---|
| `<COPS_COLLECTION_DIR>/ipmi/` | Per-node IPMI records. |
| `<COPS_COLLECTION_DIR>/ssh/` | Per-node SSH/telemetry records. |
| `<COPS_COLLECTION_DIR>/slurm/<cluster>/` | Per-cluster Slurm records. |
| `<COPS_COLLECTION_DIR>/nodes/<hostname>.json` | Merged per-node records. |
| `<COPS_COLLECTION_FILE>` | Combined snapshot read by Shiny. |
| `<COPS_COLLECTION_DIR>/state/{ipmi,ssh,slurm}.json` | Collector state/progress (counts, durations). |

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
`cops_metric_span()` handles all these statuses for display.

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

cd <COPS_APP_DIR> && Rscript tests/test-collection.R

# R syntax check before running the app

cd <COPS_APP_DIR> && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done

# One-shot collection

<COPS_APP_DIR>/bin/cops-collect --all --force

# Run frontend (debug, loopback only)

cd <COPS_APP_DIR> && R -e 'shiny::runApp(".", host="127.0.0.1", port=<COPS_SHINY_PORT>)'

# Restart services

systemctl restart cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel

# Check logs

journalctl -u cops-hpc-ops-shiny --no-pager -n 100
journalctl -u cops-hpc-ops-refresh --no-pager -n 50
journalctl -u cops-hpc-ops-tunnel --no-pager -n 20

# Frontend verification

ss -lntp | grep ':<COPS_SHINY_PORT>'                        # 127.0.0.1:<COPS_SHINY_PORT> only on <COPS_MGMT>
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/                 # 200 locally
curl -I http://<COPS_FND>:<COPS_SHINY_PORT>/   # 200 through the frontend
```

---

## 5. Python Constraint

<COPS_SLURM_HEAD_EXAMPLE> has **Python 3.6.8**. No dataclasses, no walrus operator, no
f-string `=`. Use `subprocess.Popen(...).communicate(timeout=)`, not
`subprocess.run(capture_output=True)`. Test collector changes on <COPS_SLURM_HEAD_EXAMPLE>'s
interpreter, not only on <COPS_MGMT>'s newer Python.

---

## 6. Completed Work (current state)

### Frontend / Access layer (2026-08-20)

- `<COPS_FND>` is the official COPS frontend: `http://<COPS_FND>:<COPS_SHINY_PORT>/`.
- Shiny on <COPS_MGMT> binds `127.0.0.1:<COPS_SHINY_PORT>` only; <COPS_MGMT> nginx exposure
  removed (service stopped/disabled, conf renamed `.disabled`).
- Reverse tunnel `cops-hpc-ops-tunnel.service` initiated by <COPS_MGMT>
  (`-R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT>`), `Restart=always`, verified restart
  recovery and WebSocket 101 end-to-end.
- COPS `root@<COPS_FND>` key removed from <COPS_MGMT> authorized_keys (backup
  kept: `/root/.ssh/authorized_keys.bak-*`); verified key auth is now denied.
- Tunnel key on <COPS_FND> restricted: `no-agent-forwarding,no-X11-forwarding`.

### Collection (R, all local on <COPS_MGMT>)

- IPMI-first hard gate: power discovery for all configured BMCs before SSH;
  `off` → `not_attempted_powered_off`, unknown/BMC failure →
  `not_attempted_power_unknown`.
- Single-pass SSH probe via native `pdsh` fanout: one session per powered-on
  node returns reachability AND all telemetry sections
  (`__COPS_HOST__/__COPS_OS__/__COPS_HW__/__COPS_FS__/__COPS_GPU__/__COPS_DETAIL__`).
- Per-target pdsh grouping (`cops_group_pdsh_lines`) keeps each node's error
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
  `MIXED+DRAIN` → `DRAIN`, `DOWN+DRAIN` → `DOWN`); cluster badge like Cluster C.
- Global Slurm palette `COPS_SLURM_COLOURS` + `cops_slurm_lookup()` /
  `cops_slurm_color()` used by rack and node UI.

---

## 7. Known Bugs

### Bug 1: Node click crash (RESOLVED)

The historical `writeImpl` crash on node click no longer occurs (no
occurrences in journal; `NRestarts=0`).  Root causes were fixed in the node
drawer/console rework (tab restore feedback loop, SOL/tmux tryCatch).

### Bug 2: IPMI collection (RESOLVED)

IPMI runs locally on <COPS_MGMT> with `ipmitool -I lanplus` and `-E`; the old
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
3. **Retired Python backend tree** still exists on disk; remove
   once nothing external references it.
4. **<COPS_SLURM_HEAD_EXAMPLE> write policy** unchanged: read-only scheduler commands only,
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
9. **R: `cops_or_dash()` returns a character.** Use `%s`, never `%d`, with it.
10. **`ipmitool fru` returns many FRU devices** (system board, PSUs,
    backplanes, NICs, RAID). Only `Builtin FRU Device (ID 0)` is the server.
    Parsing all sections and letting the last win reports a NIC as the node
    model.
11. **Node names exist in two forms** and mixing them silently breaks
    features:

    | Form | Example | Used by |
    |---|---|---|
    | Slurm | `cpu-node-01` | snapshot keys, `scontrol`, `sinfo`, pdsh targets |
    | legacy | `cpu-legacy-01` | rack CSV, `bmc_map.txt` on <COPS_MGMT> |

    The difference is a `t` before the trailing digits. Always convert with
    `cops_slurm_name()` / `cops_legacy_name()` and resolve snapshot lookups
    with `cops_resolve_node()` (all in `R/api_client.R`). Never hand-roll the
    regex: appending `t` unconditionally yields `gpu-node-01` → `gpu-node-01t`,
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
  including case (e.g. `Cluster A`).
- A fresh installation starts empty.
- Applying inventory overwrites rack inventory rather than appending
  duplicate records.
- Rack coloring and legends accurately reflect cluster assignments.
- Management hosts (`<COPS_MGMT>`) must not be represented as
  Slurm clusters.

---

## 11. BMC / Out-of-Band Notes

BMC subnets (`<BMC-subnet>`, e.g. `<BMC-IP>`, `<BMC-IP>`)
are directly routable from `<COPS_MGMT>`, which runs `ipmitool -I lanplus`
locally to every BMC.

Current state:
- OOB via local `ipmitool -I lanplus` on `<COPS_MGMT>` is the primary path for
  power discovery, detailed IPMI telemetry, SOL console, and single-node
  power actions.
- In-band IPMI via pdsh works but needs a running OS. It cannot serve
  powered-off nodes or SOL console.
- Data is tagged `source=ipmi_inband`, `access=in_band`, with a `limitation`
  string.

Credentials policy:
- Root-only file on <COPS_MGMT> outside git, referenced by name.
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

In `R/rack_ui.R`, `cops_render_slot()` renders server and infrastructure slots:
- `.cops-slot-name` — device/node name
- `.cops-slot-value` — active mode value
- `.cops-slot-sub` — optional subtitle (job count, GPU count)
- `.cops-slot-cluster` — cluster display name (hidden in rack grid via CSS)

**Color scheme (two independent signals):**
- **Left border (3px solid):** node TYPE via `cops_type_color()`.
  Colors: gpu=#10b981 (green), cpu=#3b82f6 (blue), headnode=#c9a227 (gold),
  storage=#8b5cf6 (purple), network/switch=#4a7fa8 (steel), pdu=#a16207 (brown),
  infrastructure=#6b7280 (gray).
- **Right border (4px solid):** CLUSTER via `cops_cluster_color()`.
  User-configurable per cluster via Config > Edit Cluster (color picker).
- **Background:** mode colour (temperature/power/CPU/GPU/Slurm/health).
- **Slurm + Nodes tabs:** Cluster column cell highlighted with cluster color
  (left-border bar + subtle background tint) via `DT::formatStyle()`.

**Config:**
- Cluster colors are user-configurable via the Config > Edit Cluster modal
  (HTML5 color picker). Stored as `color` field in `clusters.json`.
- `cops_cluster_color()` checks user config first, then
  `COPS_CLUSTER_COLOURS_DEFAULT`, then hash-based fallback.

**Legends:**
- Type legend (`.cops-type-legend`) and cluster legend (`.cops-cluster-legend`)
  are rendered above the rack grid in `app.R` `output$rack_view`.

CSS in `www/styles.css`:
- `.cops-slot` (line 243): flex row with `gap: 6px`.
- `.cops-slot-name` (line 293): monospace, bold, 11px, min-width 70px.
- `.cops-slot-value` (line 299): monospace, 11px, flex 1 1 auto.
- `.cops-slot-cluster` (line 309): monospace, 8px, hidden in rack grid.
- `.cops-slot-infra` (line 261): no longer has hardcoded border-left; set inline.
- `.cops-type-legend`, `.cops-cluster-legend`, `.cops-color-picker`: new styles
  at end of file.

---

## 13. Recent Context (from prior conversation)

The prior conversation worked on:
1. Switching IPMI sensor collection from `sensor list` to `sdr`.
2. Removing per-sensor status/state fields and the sensor "State" column.
3. Removing the sensor "Unit" column and converting MB to GB.
4. Improving inline number/unit formatting.
5. Fixing rack-view text spacing (node name and cluster text were
   concatenated as `classct006ClusterA02`).

The rack text spacing fix added `gap: 6px` to `.cops-slot` in CSS. The cluster
tag is hidden in rack view via `display: none`. The user then reported that
clicking nodes crashes the app, and requested that IPMI use lanplus from the
OOB node instead of in-band for all collection.

---

## 14. Production audit status — 2026-08-24

### Current baseline

- Repository: `<COPS_APP_DIR>`
- Remote: `https://github.com/mostafaabuzaid25/cops-hpc-ops.git`
- Branches created: `development`, `production`
- Starting commit: `6bd8a37` (Replace visNetwork graph with infographic in Topology tab)
- Final commit: `ef6dd21` (Update CHANGELOG and harden auth DB permissions)

### Delivered in this pass

- `bin/cops-sanity-check` — PASS/WARN/FAIL runtime validator.
- `R/recommendations.R` — evidence-backed recommendation engine.
- `R/report.R`, `R/report_ui.R` — Data Center Report HTML export.
- `R/sel_library.R`, `bin/cops-sel-archive`, updated `bin/cops-sel-live` —
  SEL interpretation and safe archive-before-clear.
- `R/docs_ui.R` — main-navigation Documentation tab available to every
  authenticated role.
- `docs/user-guide.md` — operator/administrator/developer guide.
- `deploy/systemd/cops-hpc-ops-shiny-dev.service` — isolated dev on `127.0.0.1:3839`.
- `CHANGELOG.md`, `README.md`, `AGENTS.md` updated.
- `<COPS_AUTH_DB>` tightened to `0600`.
- `<COPS_SEL_ARCHIVE_DIR>` created.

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
- Duplicate OS IPs: `<duplicate-IP-1>`, `<duplicate-IP-2>` (observed in the merged snapshot).

FAIL item:
- Duplicate BMC IPs in `config/bmc_map.txt`: `<BMC-IP>`, `<BMC-IP>`.
  These are live config data and require operator review before editing.

### Runtime services

| Service | Status | Port |
|---------|--------|------|
| `cops-hpc-ops-shiny`       | active | 127.0.0.1:<COPS_SHINY_PORT> |
| `cops-hpc-ops-shiny-dev`   | active | 127.0.0.1:3839 |
| `cops-hpc-ops-refresh`     | active | — |
| `cops-hpc-ops-tunnel`      | active | — |
| `cops-hpc-ops-websockify`  | active | 127.0.0.1:<COPS_WEBSOCKIFY_PORT> |

### Outstanding work

- Push `development` and `production` branches to GitHub/GitLab (requires a
  configured SSH deploy key or token — the local `id_ed25519` is not
  authorized for `git@github.com`).
- GitLab CE preflight and installation on `<COPS_FND>` (preflight command
  succeeded; install not started to avoid port conflicts with COPS until
  explicit configuration is set).
- Deep test campaign on `cpu-legacy-01` for report export, SEL workflow, and
  development/prod isolation.
- Resolve duplicate BMC IPs in `config/bmc_map.txt`.

### Contacts / topology

- Management node: `<COPS_MGMT>`
- Frontend host: `<COPS_FND>:<COPS_SHINY_PORT>`
- Reverse tunnel: `<COPS_FND>:<COPS_TUNNEL_HTTP_REMOTE_PORT>` -> `<COPS_MGMT>:<COPS_SHINY_PORT>`
- Websockify: `<COPS_FND>:<COPS_WEBSOCKIFY_PORT>` -> `<COPS_MGMT>:<COPS_WEBSOCKIFY_PORT>`

## 14. Quick Start for the Next Agent

1. Read this document and `<COPS_APP_DIR>/AGENTS.md`.
2. Run verification:
   ```bash
   cd <COPS_APP_DIR> && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
   ./bin/cops-sanity-check
   ```
3. Restart production if needed:
   ```bash
   systemctl restart cops-hpc-ops-shiny cops-hpc-ops-websockify
   systemctl is-active cops-hpc-ops-shiny cops-hpc-ops-websockify cops-hpc-ops-refresh
   ```
4. Do NOT commit unless the user asks. Do NOT deploy to `<COPS_SLURM_HEAD_EXAMPLE>` without
   approval.

---

## Network Topology NOC Flow (2026-08-27)

### Files changed

- `R/network.R` — retains CIDR memoization/vectorized model and adds separate model/flow structural fingerprints; rack-only edits cannot rebuild the flow.
- `R/network_tree.R` — retains stable tree/search infrastructure and adds flow rows, aligned search paths, compact flow projection, focus, and lazy subnet-node lookup.
- `R/network_ui.R` — first sub-tab is `Topology`; active rendering uses a fixed NOC flow shell while the historical SVG renderer is retained for comparison.
- `www/network-topology.js` — retains internal tree support and adds mounted flow rendering, orthogonal connectors, expansion, search/filter emphasis, zoom/pan, and navigation persistence.
- `www/network-topology.css` — retains tree styles and adds COPS NOC flow/domain/subnet/node styling.
- `app.R` — uses `NETWORK_MODEL_CACHE` and `NETWORK_FLOW_CACHE` with separate structural keys and sends compact flow/focus/lazy-node messages.

### Behavior

- Network Topology renders COPS root → network domains → subnet rows, with nodes loaded when a subnet `+` is selected.
- Selecting the subnet body opens the existing detail modal.
- Search matches hostname, IP, MAC, and CIDR after a 250 ms debounce; dropdown filters emphasize matching paths.
- Zoom, fit, pointer/scroll pan, expansions, and flow selection remain client-side.
- Repeated structural fingerprints are ignored, so telemetry polling does not replace the flow DOM or reset its viewport.
- `main_nav` and `network_tabs` are persisted independently and restored after UI/auth reconstruction.
- Subnets, Interfaces, Routes, BMC, Health/Findings, CSV, JSON, and Report behavior remains unchanged.

### Performance (512-node production snapshot)

| Metric | Historical Flow | Tree | Optimized Flow |
|---|---:|---:|---:|
| Normalized model build | 6.788 s | 4.550 s | 4.550 s (shared) |
| Topology model creation | 17.233 s | 1.027 s | 0.053 s warm |
| Initial topology render | ~17.471 s server path | 0.010 s server prep | 0.023 s prep; 0.026 s browser DOM |
| Search | nested/full scan | <0.001 s | 0.001 s |
| Filter | nested/full scan | N/A | <0.001 s |
| Subnet detail | 0.037 s | 0.037 s | 0.037 s |

The optimized initial payload is about 4.5 KB and excludes lazy node children.

### Verification

- All changed R sources and `app.R` parse.
- `tests/test-network-tree.R` passes on the 512-node snapshot.
- `tests/test-network-flow.R` validates fingerprint stability, payload size, lazy expansion, search/filter behavior, tab naming, and performance.
- `node --check www/network-topology.js` passes.

## Notification and action-triggered email (2026-08-28)

### Files changed

- `R/notification_config.R`, `config/notifications.yml` — added `maintenance_actions`,
  `power_actions`, and `audit_alerts` rules.
- `R/notification_rules.R` — routes `MAINT`, `POWER`, and `AUDIT` events to the
  dedicated rules and appropriate recipient groups.
- `R/notification_delivery.R` — maps the new categories to their branded templates.
- `R/zzz_brand_email.R` and `www/brand/email/*.html` — branded HTML and plain-text
  fallbacks for `maintenance-alert`, `power-alert`, and `audit-alert`.
- `app.R` — `do_maintain()` and `do_power()` create/queue `MAINT`/`POWER` events
  and process the outbox immediately on success.
- `R/auth.R` — `cops_audit_log()` gains an `email` parameter and can queue
  `AUDIT` events for state-changing actions (excluding login/logout, rule
  triggers, and mail transport).
- `R/node_ui.R` — removed the sensor "Xs ago" freshness display.
- `R/fetch_progress_ui.R` and `www/fetch-progress.js` — removed the live
  per-second `cops_fetch_freshness` and `cops_fetch_elapsed` counters from the
  collection progress panel.
- `app.R` — removed the top-bar `cache_badge` seconds/minutes-since-refresh
  counter; it now shows the animated COPS mark only.

### Behavior

- Maintenance (drain/resume) and IPMI power (ON/OFF/Reset) actions emit branded
  emails immediately when their respective rules are enabled.
- `cops_audit_log()` emits an `audit_alert` for most state-changing actions
  (rule CRUD, cluster edits, SEL clear, SOL/SSH/KVM/iDRAC, user access, etc.),
  routed to administrators, security, and operators.
- All action emails share the existing outbox/retry/audit pipeline and are
  visible in **Config > Notifications > Deliveries**.
- Live per-second counters are no longer rendered in the collection progress
  panel, node sensor freshness, or the top-bar refresh badge.

### Verification

- `app.R`, `R/notification_config.R`, `R/notification_rules.R`,
  `R/notification_delivery.R`, `R/notification_engine.R`, `R/zzz_brand_email.R`,
  `R/node_ui.R`, and `R/fetch_progress_ui.R` parse.
- `node --check www/fetch-progress.js` passes.
- `tests/test-rule-engine.R` and `tests/test-notifications.R` pass.
- `cops-hpc-ops-shiny` and `cops-hpc-ops-websockify` were restarted.
