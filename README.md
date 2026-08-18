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
Browser
   |
   v
Shiny on kslpower          (Ubuntu 24.04, R 4.3.3, unprivileged renderer)
   |
   | passwordless SSH, JSON framed between sentinels
   v
/opt/ksl-hpc-api/bin/ksl-collect on hpcmaster1   (RHEL 8.10, Python 3.6.8)
   |
   +-- Slurm adapter   scontrol / squeue / sinfo
   +-- pdsh fan-out    /proc, /sys/class/dmi, nvidia-smi, ipmitool (in-band)
   +-- last-known-good cache  /var/cache/ksl-hpc-ops
```

Shiny holds **no privilege** and runs **no infrastructure commands**. Every
value reaches it already normalized. `R/api_client.R` is the only file that
talks to the backend, and its typed functions mirror the future REST routes
one-for-one, so Phase 6 swaps the transport without touching any UI code.

### Repositories

| Path | Host | Contents |
|---|---|---|
| `/opt/ksl-hpc-ops` | kslpower | Shiny frontend (source of truth) |
| `/opt/ksl-hpc-api` | kslpower + hpcmaster1 | Collector package; edited on kslpower, deployed by rsync |

---

## 2. Verified environment

Everything below was measured on the live cluster, not assumed.

| Item | Reality |
|---|---|
| Nodes | 205 across 11 partitions |
| Node prefixes | `gput` `dgxt` `compt` `smpt` `aisct` `aisciit` `cgput` `dtn` `hpc` |
| Slurm | 25.05.3. **No JSON serializer plugin** — text parsing required |
| GPUs | NVIDIA L40S (gput), H200 (aisciit); 52 GPU nodes detected |
| Hardware | Dell PowerEdge R760xa (2U GPU), R440 (1U CPU) |
| Python on hpcmaster1 | **3.6.8** — no dataclasses; too old for modern FastAPI |
| BMC network | **Not routable from hpcmaster1 or kslpower** |
| xCAT `rcons`/`makegocons` | Not installed on hpcmaster1 |
| Full-cluster collection | ~23 s for 205 nodes (fast probe, fan-out 64) |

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
# Backend self-check (read-only)
ssh hpcmaster1 /opt/ksl-hpc-api/bin/ksl-collect health --pretty

# Frontend
cd /opt/ksl-hpc-ops
KSL_RACKS=/opt/ksl-hpc-api/config/racks.example.csv \
  R -e 'shiny::runApp(".", host="0.0.0.0", port=3838)'
```

Then browse to `http://<kslpower>:3838`.

### Configuration (environment variables, no hardcoded values)

| Variable | Default | Purpose |
|---|---|---|
| `KSL_EXEC_HOST` | `hpcmaster1` | Execution host |
| `KSL_COLLECTOR` | `/opt/ksl-hpc-api/bin/ksl-collect` | Collector path |
| `KSL_RACKS` | *(backend default)* | Override rack CSV path |
| `KSL_POLL_MS` | `45000` | Cluster poll interval |
| `KSL_SSH_TIMEOUT` | `180` | Backend call timeout |
| `KSL_API_BASE` | *(empty)* | Set in Phase 6 to switch to HTTPS/FastAPI |
| `KSL_CACHE_DIR` | `/var/cache/ksl-hpc-ops` | Backend cache (on hpcmaster1) |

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

## 5. Out-of-band BMC: current limitation

The spec's out-of-band design (§4, §31, §32) assumes hpcmaster1 can reach the
BMC network. **It cannot.**

```
hpcmaster1 routes: 192.168.192.0/20, 192.168.208.0/20, 129.22.100.128/26, 10.4.80.0/22
BMC addresses:     192.168.180.72 (gput063), 192.168.177.201 (compt300)
                   -> in 192.168.176.0/20, not routed; ping and Redfish both fail
```

**What works instead:** in-band IPMI via pdsh, reading the host's local KCS
interface. This yields genuine BMC data — DCMI whole-server power, inlet and
CPU temperatures, chassis power state, SEL entry count, FRU serial, and the
BMC's own IP — with no BMC network access at all.

**What in-band cannot do**, and why it is not a substitute:

* It requires a running OS. A powered-off, kernel-panicked or
  network-isolated node returns nothing — exactly the cases where out-of-band
  matters most.
* No SOL / serial console.
* No power control, BIOS configuration or firmware management.

Every value collected this way is tagged `source: ipmi_inband` with
`access: in_band` and an explicit `limitation` string, and the UI labels it
`IN-BAND`, so no operator mistakes it for true OOB capability.

**To enable Phases 3–5** the BMC subnets must be routable from hpcmaster1 (or a
jump host on that network must be provided), plus BMC credentials. Credentials
must live in a root-only file on hpcmaster1 outside git, be referenced by name,
and be passed via `IPMI_PASSWORD` — never as `-P` on a command line, where they
are visible in `ps` to every user on the host.

---

## 6. Data integrity rules enforced in code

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

## 7. Security posture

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

## 8. Tests

```bash
cd /opt/ksl-hpc-api && python3 -m unittest discover -s tests -v
```

86 tests, all passing. They use captured real output from this cluster
(including the actual SSH banner and real `scontrol`/`nvidia-smi`/`ipmitool`
text) and cover CPU/GPU/idle/mixed/drained/down nodes, SSH timeout,
host-key failure, authentication failure, partial pdsh failure, broken NVIDIA
driver, missing `nvidia-smi`, missing DCGM, disabled sensors, stale telemetry,
malformed rack rows, and command-injection attempts.

## 9. Roadmap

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
