# Working notes for this project

Operational facts and conventions that are easy to get wrong here. Read before
changing collectors or adding UI.

## Hosts and permissions

| Host | Role | Notes |
|---|---|---|
| `kslpower` | COPS Frontend / Access Layer | Ubuntu. Browser-facing `kslpower.utech.case.edu:3838` (nginx) → `127.0.0.1:3837` → reverse SSH tunnel → hpcmgmt1. Runs NO collectors, NO infrastructure commands, is NOT a jump host. |
| `hpcmgmt1` | COPS Application / Operations / Collection Layer | RHEL 8.10. Has direct BMC subnet access, compute-node SSH access, and SSH to Slurm head nodes. Runs the Shiny app (loopback only), all collectors, the merge engine, tmux/SOL consoles, and the cache. |
| `markov01` | Slurm head node for MARKOV | SSH from hpcmgmt1 for sinfo/scontrol/squeue/sacct. |
| `hpc11` | Slurm head node for MARKOV03 | SSH from hpcmgmt1 for sinfo/scontrol/squeue/sacct. |
| `hpcmaster1` | Slurm head node for PIONEER | SSH from hpcmgmt1 for sinfo/scontrol/squeue/sacct. RHEL 8.10, Python **3.6.8**. Read-only scheduler commands are fine; file writes need explicit approval. |

## Frontend / Access architecture — NON-NEGOTIABLE

* `kslpower` is the COPS Frontend / Access Layer.  The official endpoint is
  `http://kslpower.utech.case.edu:3838/`.
* `hpcmgmt1` is the COPS Application / Operations / Collection Layer.
* Shiny on hpcmgmt1 must bind ONLY to `127.0.0.1:3838`.  Never `0.0.0.0`,
  never an hpcmgmt1 DNS name or routable address.
* Browser traffic enters through kslpower:3838 (nginx) and reaches hpcmgmt1
  through the managed reverse SSH tunnel (`ksl-hpc-ops-tunnel.service`).
* The tunnel is initiated FROM hpcmgmt1 TOWARD kslpower
  (`-R 127.0.0.1:3837:127.0.0.1:3838`).  kslpower's nginx proxies
  `:3838 -> 127.0.0.1:3837`.
* SSH trust direction is `hpcmgmt1 -> kslpower` only.  Do NOT restore
  COPS-specific passwordless SSH from kslpower to hpcmgmt1 (removed 2026-08-20;
  the tunnel key on kslpower carries `no-agent-forwarding,no-X11-forwarding`).
* Do not move IPMI, pdsh, Slurm, cache, merge, tmux, or SOL operations to
  kslpower.  Collection paths stay `hpcmgmt1 -> {BMCs, nodes, heads}`.
* `kslpower.utech.cwru.edu` and `kslpower.utech.case.edu` resolve to the same
  host; the tunnel unit uses the cwru name.

### Authoritative cluster map

```text
MARKOV   -> markov01
MARKOV03 -> hpc11
PIONEER  -> hpcmaster1
```

This mapping is configuration-driven in `/etc/ksl-hpc/clusters/clusters.json`.
Future clusters are added through configuration, not `app.R` conditionals.

## Collection architecture

All collected and merged data lives under `/etc/ksl-hpc-ops/` on `hpcmgmt1`.
The frontend only reads this cache; it never executes infrastructure commands
while rendering.

```text
APP HOST — hpcmgmt1
       |
       +-- local ipmitool -I lanplus --> BMC/IPMI
       |
       +-- local pdsh / ssh --> Target Nodes (compute nodes)
       |
       +-- R ssh package --> Slurm Head Node (markov01 / hpc11 / hpcmaster1)
                                   +--> sinfo/scontrol/squeue/sacct
```

Three independent collectors run from `hpcmgmt1`:

| Collector | Path | Stores to | State file |
|---|---|---|---|
| IPMI | `hpcmgmt1 -> local ipmitool -I lanplus <BMC>` | `/etc/ksl-hpc-ops/collection/ipmi/` | `/etc/ksl-hpc-ops/collection/state/ipmi.json` |
| SSH | `hpcmgmt1 -> local pdsh/ssh <target>` | `/etc/ksl-hpc-ops/collection/ssh/` | `/etc/ksl-hpc-ops/collection/state/ssh.json` |
| Slurm | `hpcmgmt1 -> user@head-node -> sinfo/scontrol/squeue` | `/etc/ksl-hpc-ops/collection/slurm/<cluster>/` | `/etc/ksl-hpc-ops/collection/state/slurm.json` |

After any combination of collectors finishes, `ksl_merge_collection()` merges
per-source node files into `/etc/ksl-hpc-ops/collection/nodes/<hostname>.json`
and a combined snapshot at `/etc/ksl-hpc-ops/collection/merged/all.json`.

Rules:

* The hard collection order is inventory-wide IPMI power discovery, power
  classification, SSH validation, independent Slurm, then merge.
* SSH eligibility: `power=on` is always attempted.  `power=bmc_unreachable`
  and `power=unknown` are ALSO attempted — a broken or misconfigured BMC
  (wrong IPMI credentials, dead iDRAC: e.g. the aisc0x nodes) must not hide a
  running node from OS collection.  Only an explicit `power=off` excludes a
  node.  SSH success NEVER rewrites the IPMI power state.
* `power=off` maps to `ssh=not_attempted_powered_off`.  Unknown or failed BMC
  discovery with no SSH answer maps to `ssh=not_attempted_power_unknown`; it
  must never be described as powered off.
* The in-band head-node SSH fallback runs only for `power=on` nodes whose
  direct SSH failed.  Running it for every dead BMC-unknown node would add
  ConnectTimeout seconds per node serially to each sweep.
* IPMI, SSH, and Slurm are independent.  A failure in one must not stop the
  others, and previously collected data must never be overwritten.
* Slurm is `not_configured` when no cluster is configured.
* `Fetch Missing Data` checks the per-source state files and only runs the
  collectors whose data is missing or stale.
* Credentials come from pre-shared SSH keys only.  No passwords are passed on
  the command line or stored in source code.
* The R `ssh` package is used only for genuine remote sessions (Slurm head
  nodes).  Local commands (ipmitool, pdsh, tmux, cache writes) use
  `exec_local` / `exec_local_bash` via `system2()`.  The app never SSHes to
  itself.
* BMC credentials are read locally on `hpcmgmt1` from the configured
  root-only file.  The password must not enter an R object, command argument,
  source record, or log. `ipmitool` receives it only through exported
  `IPMI_PASSWORD` and `-E`.

## Collection performance

**The live config is `/etc/ksl-hpc/clusters/clusters.json`** (env
`KSL_CLUSTERS_CONFIG`). The repo's `config/clusters.json` is only a template —
editing it does not change runtime behaviour.

Every collector fans out locally on hpcmgmt1 via `xargs -P`; R never loops over
nodes issuing one `exec_remote()` per node. Two knobs, independent because a
BMC RMCP+ handshake is slow and session-limited while sshd is cheap:

| Knob | Default | Notes |
|---|---|---|
| `ipmi.max_workers` | 64 | Parallel `ipmitool` targets (one session per BMC at a time) |
| `ssh.max_workers` | 64 | Parallel node SSH sessions (pdsh fanout) |

Measured on the real 346-BMC inventory (`hpcmgmt1`, 2026-08-20):

| Phase | Time | Detail |
|---|---|---|
| IPMI | ~99 s | 346 BMCs, 64 workers, `sdr type temperature` instead of `sensor list` (was ~143 s at 24 workers with `sensor list`, ~310 s at 10 workers) |
| SSH | ~36 s | 307 eligible (on + bmc_unreachable/unknown) → 295 reachable with full telemetry; ~26 dead targets burn ConnectTimeout in-fanout |
| Slurm | ~3 s | 3 clusters in parallel forked sessions |
| Merge | ~10 s | 512 node records + combined snapshot (was ~17 s before single-serialization) |

Invariants that keep this fast — do not regress them:

1. **One SSH session per node.** `ksl_validate_powered_on_ssh()` proves
   reachability *and* returns telemetry in a single session via the static
   base64-encoded `KSL_SSH_PROBE`. Its result carries a `probe` field; the
   per-node loop parses it instead of opening a second session. Reintroducing a
   separate telemetry round trip doubles SSH cost and restores the old serial
   loop (~20-40 min at this scale).
2. **Progress writes are throttled.** Per-node loops call
   `ksl_write_source_progress()` (~350 ms cadence), not
   `ksl_write_source_state()`, which would perform one atomic file replacement
   per node. The final call of a loop must pass `force = TRUE`.
3. **Bulk SEL is bounded** to `sel elist last 50`; aged Dell BMCs hold thousands
   of entries. Records carry `bounded = TRUE` and `window`, so `sel$count` is a
   recent-window size, never a lifetime total. Full SEL is an on-demand path.
4. **`sdr list` and `sdr type temperature` are both collected on purpose.**
   `sdr list` (value+unit in field 2, `8280 RPM`) feeds the fan parser and the
   power/CPU/memory regexes in the merge step.  `sdr type temperature` feeds
   `ksl_ipmi_temperatures()` and replaced the historical `sensor list`, which
   walked the full sensor repository (~16 s vs ~2 s on iDRAC7/8-era BMCs).
   `ksl_ipmi_temperatures()` parses both the sensor-list and sdr-type formats;
   do not reintroduce `sensor list` in the bulk pass.
5. **Merge serializes each node once.** The per-node JSON string is reused for
   both `nodes/<host>.json` and the combined `merged/all.json` splice.  A
   second `toJSON()` over the full node list doubles merge time (toJSON was
   86% of merge).
6. **The in-band fallback is power=on only** (see collection rules above).

**hpcmaster1 write policy: read-only scheduler commands are fine; any file
write, install, or config change requires explicit user approval first.**
Develop in `/opt/ksl-hpc-ops` on hpcmgmt1 (source of truth).

## Commands

```bash
# R syntax check before running the app
cd /opt/ksl-hpc-ops && for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done

# Collection architecture regression test
cd /opt/ksl-hpc-ops && Rscript tests/test-collection.R

# Run frontend (hpcmgmt1)
cd /opt/ksl-hpc-ops && R -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'

# Slurm head-node reachability check
for h in markov01 hpc11 hpcmaster1; do ssh "$h" hostname; done

# Local IPMI reachability check
ipmitool -I lanplus -H <BMC-IP> -U root -E chassis power status
```

## Python constraint

hpcmaster1 has **Python 3.6.8**. No dataclasses, no walrus, no f-string `=`.
Use `subprocess.Popen(...).communicate(timeout=)`, not
`subprocess.run(capture_output=True)`. Test collector changes on hpcmaster1's
interpreter, not only on hpcmgmt1's newer Python.

## Cluster facts

* 205 nodes, 11 partitions. Prefixes: `gput` `dgxt` `cgput` `aisct` `aisciit`
  (GPU), `compt` `smpt` (CPU), `dtn` `hpc*` (infrastructure).
  The spec's `class*`/`classc*`/`gpu063`/`comp302` examples are **not** the real
  names here, though `class`/`classc` rules are retained for compatibility.
* GPUs: L40S on `gput*`, H200 on `aisciit*`. Hardware is Dell R760xa (2U) and
  R440 (1U).
* Slurm 25.05.3 has **no JSON serializer plugin**; `--json` fails. Text parsing
  is mandatory.
* `dtn2`, `dtn3`, `hpctransfer1` refuse our SSH key → `authentication_failed`.
  That is the correct classification, not "node down".

## Traps already fixed — do not reintroduce

1. **SSH banner** appears on stdout *and* stderr for every connection. Parse
   only `#K|` sentinel lines; skip banner lines in error classification.
2. **`pdsh /bin/sh -s` with stdin hangs.** Probes are base64-encoded and decoded
   remotely. Keep probes as static constants — never interpolate input.
3. **`sinfo -N %R` is the partition.** The reason is `%E`.
4. **`mixed-` = `MIXED+PLANNED`**, not draining. Take state from `scontrol` and
   keep base state separate from flags.
5. **`nvidia-smi` is installed on CPU nodes** and fails there normally. Use
   Slurm `Gres` to decide whether GPUs are expected before calling it a fault.
6. **Every Dell node has ≥1 SEL entry.** Never warn on entry count alone.
7. **`DOWN+DRAIN` exists.** DOWN wins for display.
8. **Job names contain `,` and may contain `|`.** Keep `%j` last in the squeue
   format and split with a bounded maxsplit.
9. **R: `ksl_or_dash()` returns a character.** Use `%s`, never `%d`, with it.
10. **`ipmitool fru` returns many FRU devices** (system board, PSUs, backplanes,
    NICs, RAID). Only `Builtin FRU Device (ID 0)` is the server. Parsing all
    sections and letting the last win reports a NIC as the node model.
11. **Node names exist in two forms** and mixing them silently breaks features:

    | Form | Example | Used by |
    |---|---|---|
    | Slurm | `compt349` | snapshot keys, `scontrol`, `sinfo`, pdsh targets |
    | legacy | `comp349` | rack CSV, `bmc_map.txt` on hpcmgmt1 |

    The difference is a `t` before the trailing digits. Always convert with
    `ksl_slurm_name()` / `ksl_legacy_name()` and resolve snapshot lookups with
    `ksl_resolve_node()` (all in `R/api_client.R`). Never hand-roll the regex:
    appending `t` unconditionally yields `gput063` → `gputt063`, which matches
    nothing. Power control must use the **legacy** name; Slurm actions the
    **Slurm** name.

## Invariants to preserve

* **Authentication is enforced server-side** on every mutation handler.
  UI visibility is NOT authorization. Every `observeEvent` that mutates state
  calls `ksl_guard(authenticated, session_role, required_role, session)`.
* **Authorization roles**: viewer (read-only), operator (refresh, drain/resume),
  admin (power, SEL clear, config, rack, inventory).
* **No hardcoded credentials** in source code. Authentication is loaded from
  `KSL_APP_PASSWORD` env var or `/etc/ksl-hpc/auth.json` (root-only).
* **Drain reasons are validated** — shell metacharacters are rejected by
  `ksl_valid_drain_reason()` before being passed to `scontrol`.
* **IPMI passwords** use `IPMI_PASSWORD` env + `-E`, never `-P` (visible in ps).
* **sshpass** uses `-e` (env var), never `-p` (command line).
* **Audit logging** records all state-changing operations to
  `/var/log/ksl-hpc-ops/audit.log`. Never logs passwords or secrets.
* **Console sessions** are isolated per Shiny session using opaque tokens.
  No global shared tmux session.
* Shiny runs infrastructure commands through typed action functions in
  `R/api_client.R`, not by assembling shell strings.
* Missing telemetry is `null` + status, never `0`. CPU nodes show `CPU NODE` for
  GPU metrics.
* Every metric carries `value`/`status`/`source`/`collected_at`.
* Stale data keeps its value but is relabelled `STALE` with age.
* One node's failure must not break a rack or the snapshot.
* Colour is never the only signal; always render text too.
* Node names are validated by allowlist **and** against trusted inventory.
* Unimplemented features say "NOT ENABLED" explicitly; no placeholder that
  pretends to work.

## BMC / out-of-band

BMC subnets are directly routable from `hpcmgmt1`, which runs `ipmitool -I
lanplus` locally to every BMC.  This is the OOB path used for power discovery,
detailed IPMI telemetry, SOL console, and single-node power actions.

In-band IPMI via pdsh (for SEL live collection) is also available from
`hpcmgmt1` to powered-on compute nodes.  Tag such data
`source=ipmi_inband`, `access=in_band`, with a `limitation` string.

Credentials: root-only file on `hpcmgmt1` outside git, referenced by name,
passed via `IPMI_PASSWORD` env. **Never** `-P` on a command line (visible in
`ps`), never in Shiny, git, the rack CSV or any browser response.

## Rack layout

No rack/RU source exists on this cluster. `config/racks.csv` must be supplied by
operators; `config/racks.example.csv` has invented RU positions and is for
development only. The app never silently falls back to the example.
Set `height` correctly (R760xa = 2U) or the rack drawing will be wrong.
