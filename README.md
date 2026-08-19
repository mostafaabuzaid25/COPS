# KSL HPC Operations Console

A rack-aware operations console for the KSL HPC cluster: physical rack
visualization, Slurm state, jobs, CPU/memory/GPU telemetry, hardware inventory
and in-band BMC power/thermal data in one interface.

**Current status: Production operations dashboard with authorization.**

The application supports read operations (racks, Slurm, jobs, hardware) and
write operations (drain/resume, power control, SEL clear, config management)
with server-side authorization and audit logging.

---

## 1. Architecture as built

```
Browser -> Shiny on kslpower -> atomic merged snapshot
                              |
                              +-- hpcmgmt1: parallel OOB IPMI/SDR/FRU/SEL
                              +-- compute nodes: gated SSH telemetry/nvidia-smi
                              +-- cluster login nodes: scontrol/squeue/sinfo
```

`bin/ksl-refresh` refreshes Slurm/jobs frequently and runs the slower
IPMI-gated SSH sweep on its own cadence. Collectors write independent source
records under `/etc/ksl-hpc-ops/collection/`; `R/collect.R` atomically merges
them into the normalized snapshot consumed by Shiny. An open node drawer
reacts to snapshot updates without reconnecting from the browser.

### Repositories

| Path | Host | Contents |
|---|---|---|
| `/opt/ksl-hpc-ops` | kslpower | Shiny frontend (source of truth) |
| `/opt/ksl-hpc-api` | kslpower | Legacy collector compatibility package |

---

## 2. Verified environment

Everything below was measured on the live cluster, not assumed.

| Item | Reality |
|---|---|
| Rack inventory | 512 unique entries; 347 BMC-backed server targets |
| Node prefixes | `gput` `dgxt` `compt` `smpt` `aisct` `aisciit` `cgput` `dtn` `hpc` |
| Slurm | 25.05.3. **No JSON serializer plugin** — text parsing required |
| GPUs | 65 nodes currently reporting live `nvidia-smi` telemetry |
| Hardware | Dell PowerEdge R760xa (2U GPU), R440 (1U CPU) |
| Python on hpcmaster1 | **3.6.8** — no dataclasses; too old for modern FastAPI |
| BMC network | Routed through the OOB execution host `hpcmgmt1` |
| xCAT `rcons`/`makegocons` | Not installed on hpcmaster1 |
| Collection | Parallel IPMI discovery, exact-profile telemetry reuse, gated SSH, independent fast Slurm refresh |

### Real-world gotchas encoded in the code

These each cost a debugging cycle and are documented at their call sites:

1. **SSH login banner pollutes stdout *and* stderr** on every connection.
   Probes frame output as `#K|key|value` and only those lines are parsed.
   Error classification skips banner lines, otherwise every failure reports as
   a wall of asterisks.
2. **`pdsh ... /bin/sh -s` hangs** — pdsh never closes the remote stdin. Probes
   are base64-encoded and decoded remotely, which also removes all quoting
   problems with embedded awk.
3. **`sinfo -N %R` returns the partition, not the reason.** Use `%E`.
4. **`mixed-` means `MIXED+PLANNED`, not draining.** State comes from
   `scontrol` where base state and flags stay separate.
5. **`nvidia-smi` exists on CPU nodes** (common image) and fails with
   "couldn't communicate with the NVIDIA driver". Treating that as a fault
   would raise 150 false alarms, so Slurm `Gres` is the authority on whether
   GPUs are expected.
6. **Every Dell node carries ≥1 benign SEL entry.** Warning on SEL *count*
   marks all 205 nodes WARNING, so only actual severities escalate.
7. **`DOWN+DRAIN` is real** (compt365). DOWN wins for display; DRAIN stays
   visible in flags.
8. **Job names contain commas and can contain `|`.** The job name is the last
   `squeue` field so a bounded split cannot corrupt parsing.

---

## 3. Running it

```bash
# Frontend
cd /opt/ksl-hpc-ops
KSL_RACKS=/opt/ksl-hpc-api/config/racks.example.csv \
  R -e 'shiny::runApp(".", host="0.0.0.0", port=3838)'
```

Then browse to `http://<kslpower>:3838`.

### Configuration (environment variables, no hardcoded values)

| Variable | Default | Purpose |
|---|---|---|
| `KSL_COLLECTOR` | `/opt/ksl-hpc-api/bin/ksl-collect` | Collector path |
| `KSL_RACKS` | *(backend default)* | Override rack CSV path |
| `KSL_POLL_MS` | `45000` | Cluster poll interval |
| `KSL_SSH_TIMEOUT` | `180` | Backend call timeout |
| `KSL_API_BASE` | *(empty)* | Set in Phase 6 to switch to HTTPS/FastAPI |
| `KSL_CACHE_DIR` | `/var/cache/ksl-hpc-ops` | Local compatibility cache |

Poll interval defaults to 45 s deliberately: a full snapshot takes ~23 s, so the
10 s cadence suggested in the original spec would overlap itself. Per-node
detail is fetched on demand when a node is clicked.

---

## 4. Rack layout

**Required before the Racks view is useful.** There is no rack/RU data source
on this cluster (no xCAT, no genders rack attributes), so the layout must be
supplied.

Create `/opt/ksl-hpc-api/config/racks.csv`:

```csv
rack,ru,device,kind,height
KH20,42,hpcc-kh20-s3048,network,1
KH20,22,gput063,server,2
```

* `device` for `kind=server` **must** equal the Slurm node name — it is the
  join key for all telemetry.
* `height` is optional (default 1) and matters: an R760xa is 2U. Without it the
  drawing invents empty slots that do not exist in the room.
* Valid `kind`: `server` `network` `infrastructure` `storage` `empty` `unknown`.

The app does **not** fall back to the example file. With no `racks.csv` the
Racks view states "rack layout not configured" rather than showing placements
that might be wrong. `config/racks.example.csv` documents the schema and is
used for development only; its RU positions are invented.

Nodes in Slurm but absent from the layout appear in the **Nodes** tab as
"not in rack layout" rather than being hidden.

---

## 5. Out-of-band BMC and live SDR

OOB collection runs from `hpcmgmt1` with `ipmitool -I lanplus`. OOB Config
accepts an ordered list of case-sensitive username/password profiles. Power
discovery tries profiles until one succeeds and stores only the successful
profile ID per node; subsequent telemetry uses that profile first. Secrets
remain in `/etc/ksl-hpc/bmc_creds.json` with mode `0600`, are supplied through
`IPMI_PASSWORD`/`-E`, and never enter frontend JSON, logs, or process arguments.

For every responding BMC the detailed pass collects:

* `chassis power status`
* `sdr list` and `sensor list` — temperatures, inlet/exhaust readings, fan RPM,
  current, voltage, power consumption, redundancy and vendor SDR records
* `fru print 0`, `sel elist`, and `mc info`

The Node drawer Sensors tab shows normalized temperature and fan tables plus
the complete raw SDR records and collection timestamp. Rack View temperature
and power modes are derived from this same live SDR snapshot. Missing or
unreachable readings remain explicit; they are never converted to zero.

## 6. User SSH coverage audit

The collector currently gates SSH on a fresh BMC `power=on` result. Before
changing its SSH identity, audit the intended account from `kslpower` with
`BatchMode=yes`. Use a temporary known-hosts file so an inventory-wide test
does not modify `~/.ssh/known_hosts`:

```bash
tmp=$(mktemp -d /tmp/ksl-ssh-audit.XXXXXX)
ssh -o BatchMode=yes -o ConnectTimeout=6 \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$tmp/known_hosts" \
    mxa1026@gpu044 true
```

The 2026-08-19 canonical audit tested all 347 BMC-backed inventory servers as
`mxa1026` with 30 parallel workers and a 10-second hard timeout:

| Result | Nodes |
|---|---:|
| Reachable and non-interactive command succeeded | 191 |
| Authentication failed | 30 |
| Proxy, resolution, connection-closed, or unreachable | 76 |
| Other failure/no success sentinel | 50 |

This is not sufficient coverage to switch the core collector globally to
`mxa1026`. First deploy the account/key and consistent SSH host aliases to the
remaining nodes, rerun the audit, and require a success sentinel from every
powered-on target. Interactive acceptance of one hostname is not proof that
the same key, ProxyCommand, and alias work cluster-wide.

### `pdsh` validation from kslpower

Ubuntu package `pdsh` 2.34-3build2 (SSH and genders modules) is installed on
`kslpower`. `/etc/genders` contains the 347 canonical BMC-backed server
targets from `config/racks.csv`, tagged `all,server`; `nodeattr -k` must report
zero parse errors. The verified invocation is:

```bash
export PDSH_SSH_ARGS_APPEND="-oBatchMode=yes -oConnectTimeout=6 \
 -oConnectionAttempts=1 -oStrictHostKeyChecking=accept-new \
 -oUserKnownHostsFile=/tmp/ksl-pdsh-known-hosts -oLogLevel=ERROR"
pdsh -R ssh -g all -l mxa1026 -f 30 -t 10 -u 15 'echo hello'
```

`gpu044` returned the expected sentinel and hostname `gput044`. The first full
347-target sentinel audit produced 210 successes; the subsequent literal
`pdsh -g all -l mxa1026 'echo hello'` test produced 211 `hello` responses.
The remaining targets had authentication or connection failures. Cross-checking with the
latest BMC power records, powered-on nodes were 202 reachable, 28 auth failed,
and 51 unreachable. All 39 powered-off nodes were correctly unreachable.
Do not use `pdsh`'s process exit code alone: this build returned zero despite
partial SSH failures. Count a host as successful only when its prefixed output
contains the per-host success sentinel.

---

## 7. Data integrity rules enforced in code

* **Missing telemetry is never zero.** A failed metric carries `value: null`
  plus a status; a CPU node's GPU utilization renders `CPU NODE`, never `0%`.
* **Every value carries `value`, `status`, `source`, `collected_at`** so its
  provenance and age are always inspectable (hover any rack slot).
* **Last-known-good is retained but relabelled `STALE`** with its age. Stale
  values are visually distinct and never presented as current.
* **One node's failure cannot break a rack.** Per-node error isolation in the
  pdsh fan-out; per-row isolation in the rack CSV parser.
* **Failure modes stay distinct:** `host_key_error`, `authentication_failed`,
  `ssh_unreachable`, `timeout`, `driver_error`, `unsupported`,
  `bmc_unreachable`, `malformed_response`. A stale host key reads as
  `SSH HOST KEY`, not `NODE DOWN`.
* **Colour is never the only signal** — every populated rack slot and status
  pill also renders text, and unavailable data is hatched *and* labelled.

## 8. Security posture

* **Authentication**: loaded from `KSL_APP_PASSWORD` env var or
  `/etc/ksl-hpc/auth.json`. No hardcoded credentials in source.
* **Authorization**: three roles (viewer, operator, admin). Every mutation
  handler calls `ksl_guard()` to enforce server-side authorization.
  UI visibility is NOT authorization.
* **Audit logging**: all state-changing operations are logged to
  `/var/log/ksl-hpc-ops/audit.log` with timestamp, actor, action, target, result.
* **Shell injection prevention**: user input (drain reasons, hostnames, node
  names) is validated by `ksl_valid_*` functions before use. Commands use
  `system2()` argv vectors, not `sprintf()` shell strings.
* **Credential transport**: IPMI passwords use `IPMI_PASSWORD` env + `-E`,
  never `-P`. sshpass uses `-e` (env), never `-p` (command line).
* **Console isolation**: each Shiny session gets an isolated tmux session
  with an opaque server-generated token. No cross-user access.
* All commands are built as argv vectors, never shell strings.
* Operator input passes a strict allowlist and must resolve against trusted
  inventory. Arbitrary hostname entry is impossible by construction.
* `StrictHostKeyChecking` is never disabled.
* No BMC credentials exist anywhere in this repository, in Shiny, in the rack
  CSV, or in any browser response.

## 9. Tests

```bash
cd /opt/ksl-hpc-api && python3 -m unittest discover -s tests -v
```

86 tests, all passing. They use captured real output from this cluster
(including the actual SSH banner and real `scontrol`/`nvidia-smi`/`ipmitool`
text) and cover CPU/GPU/idle/mixed/drained/down nodes, SSH timeout,
host-key failure, authentication failure, partial pdsh failure, broken NVIDIA
driver, missing `nvidia-smi`, missing DCGM, disabled sensors, stale telemetry,
malformed rack rows, and command-injection attempts.

## 10. Roadmap

| Phase | Scope | Status |
|---|---|---|
| 1 | Racks, Slurm, jobs, CPU/mem, GPU, inventory, node drawer | **Done** |
| 2 | Drain / Resume with confirmation, validation, audit, verification | Not started |
| 3 | Redfish: power state, sensors, fans, PSU health | **Blocked** on BMC routing |
| 4 | SEL detail, hardware issues, DCGM health, identify LED, firmware | Partly blocked |
| 5 | BIOS inventory, profiles, compliance, staged changes | **Blocked** on BMC routing |
| 6 | FastAPI + RBAC + audit; Console (SSH/SOL/vendor) | Needs newer Python |
| 7 | Historical telemetry and analytics | Not started |

Phase 6 note: hpcmaster1 ships Python 3.6.8, which modern FastAPI does not
support. It needs a newer interpreter (SCL, a virtualenv from a newer base, or
a different API host). The collector layer itself is written to run on 3.6 and
will be wrapped by FastAPI unchanged.
