# Data Acquisition and Command Execution

> [← Back to README](../README.md)

This document is the canonical description of **how COPS reads infrastructure data, where commands actually execute, and which transports are current versus legacy**.

The key rule is:

> **API-first does not mean commands disappeared. It means remote collection is requested through an API and the commands execute locally on the system that owns the data.**

For normal OS telemetry COPS does not SSH to every compute node. The management host calls the Target Agent (`cops-agent`) over HTTP(S); the agent reads kernel files and runs bounded read-only commands locally. Slurm follows the same model on the cluster head. **Hardware/BMC data is different**: it is collected out-of-band by the management-side FreeIPMI collector (`bin/cops-oob-collect` → `cops_oob_collect_fleet`), which issues remote IPMI 2.0 LAN calls (`ipmi-sensors`, `ipmi-sel`, `ipmi-fru`, `ipmi-chassis`, `ipmi-dcmi`, `bmc-info`, `ipmipower --stat`) to each asset's bound BMC. The agent carries no IPMI telemetry path; one-shot account bootstrap is separate. A host whose BMC is unmapped or unreachable reports the normalized OOB state — never a fake error.

The same OOB plane serves explicit **control** operations: `CopsOobProvider` (`R/services/oob_service.R`) drives `ipmipower`/`ipmi-sel --clear`/`ipmiconsole` for power, SEL-clear, and SOL behind permission + confirmation + journal + audit — only in response to an operator action. Control ops can never run inside the scheduled collector: the collector's op set is intersected with `COPS_FREEIPMI_READ_OPS` before any exec.

## Runtime model

![Current runtime and appliance boundaries](infographics/cops-current-architecture.svg)

Management-side collection belongs to the configured application/collector
runtime, including container deployments. See [Architecture](architecture.md)
and [COPS OS & Deployment](deployment-architecture.md).

`<COPS_FND>` is only the browser-access layer. It is not a collector and is not a compute-node jump host.

## Device and transport matrix

| Managed target | Normal COPS transport | Where commands execute | Status |
|---|---|---|---|
| CPU compute node | HTTP to `cops-agent` (Target Agent) | Locally on that node | Current default |
| GPU compute node | HTTP to `cops-agent` | Locally on that node | Current default |
| Login / utility node | HTTP to `cops-agent` | Locally on that node | Current default |
| Slurm head / controller | HTTP to head-node `cops-agent` | Slurm CLI executes locally on the head | Current default |
| Agent update / reboot / shutdown | cops-updater API :3837 (mTLS) | Fixed ops locally on that node | Current default |
| Hardware/BMC telemetry ("ipmi") | `bin/cops-oob-collect` → `CopsFreeIpmiAdapter` | Management-side FreeIPMI over remote IPMI 2.0 LAN to bound BMC | Current default |
| Chassis power action | `cops_oob_exec` → `ipmipower` | FreeIPMI over remote IPMI 2.0 LAN to bound BMC (operator-gated) | Current default |
| SEL read / verified clear | `ipmi-sel` via CopsFreeIpmiAdapter | Management host -> BMC LAN (OOB-only) | Current default |
| BMC out-of-band control | `CopsOobProvider` → `ipmipower`/`ipmi-sel`/`ipmiconsole` | Explicit operator actions only: power, SEL clear, SOL | Control plane only |
| Interactive node terminal | SSH | Interactive shell on selected node | Intentional operator path |
| Managed node telemetry | Target Agent HTTP(S) API | Agent on node | Only channel — SSH/pdsh retired |
| Switch | SNMP collector (`bin/cops-snmp-poll`) | Management-side `snmpget`/`bulkwalk`, vendor profile YAML | Implemented — credential-ref model, read-only |
| PDU | SNMP collector (`bin/cops-snmp-poll`) | Profile tables (phases/banks/outlets) → PDU drawer | Implemented — honest unavailable on failure |
| UPS / other SNMP infrastructure | SNMP collector (`bin/cops-snmp-poll`) | `environmental`/`ups` SNMP profiles | Implemented |

## Important compatibility note: source name is not transport

The normalized collection schema predates the agent migration. Some files and fields still use names such as `ssh`, `ssh_status`, `collection/ssh/`, or `state/ssh.json` for **operating-system telemetry provenance**.

In the default runtime this does **not** imply an SSH connection was used. The Target Agent populates the compatibility payload that the existing R parsers merge into the historical `ssh` source shape. Treat transport and normalized source identity as separate concepts.

There is no legacy SSH collection mode: `COPS_USE_HTTP_COLLECTOR` and `COPS_LEGACY_SSH_FALLBACK` are deleted and `cops-collect --ssh`/`--ipmi` refuse with a retirement error. The transport is verified HTTPS only — missing trust material fails closed.

Managed-node sweeps require a valid inventory hostname. Registry-bound rows
with blank or invalid names remain inventory records but are excluded from
collection fan-out; they must never become empty progress/cache keys.

## Node exporter API

`cops-agent` normally listens on the configured agent port (default `3835`);
`bin/cops-exporter` is a compatibility wrapper, not a second installation path.
Management clients use `cops_agent_port()`, with `COPS_EXPORTER_PORT` a legacy alias. Collection uses the compatibility snapshot endpoint as well as structured `/api/v1` endpoints.

### Compatibility endpoints

| Endpoint | Purpose |
|---|---|
| `GET /?host=<name>` | Full raw node record compatible with the existing collection parser |
| `GET /slurm` | Framed Slurm batch |
| `GET /health` | Simple health check |
| `GET /telemetry` | Lightweight live telemetry compatibility endpoint |

Agent requests carry identity concepts only (`host`); the SSH-era `ssh_target` parameter is removed from both request generation and server parsing.

### Structured endpoints

The exporter provides normalized `{ok, data, error}` JSON for:

- `GET /api/v1/health`
- `GET /api/v1/snapshot`
- `GET /api/v1/system`
- `GET /api/v1/cpu`
- `GET /api/v1/memory`
- `GET /api/v1/storage`
- `GET /api/v1/network`
- `GET /api/v1/gpu`
- `GET /api/v1/services`
- `GET /api/v1/services/<unit>`
- `GET /api/v1/processes`
- `GET /api/v1/users`
- `GET /api/v1/utilization`
- `GET /api/v1/inventory`
- `GET /api/v1/policy/violations`
- Slurm `/api/v1/slurm/...` endpoints on scheduler hosts
- `GET /api/v1/sel` — **retired**: answers an honest `unsupported` envelope; SEL is OOB-only
- token-gated action endpoints such as Slurm drain/resume (the former `POST /api/v1/sel/clear` is retired and 404s)

Enrolled requests use verified HTTPS and peer authentication. Action endpoints
require their supported mTLS/token authorization and fail closed when it is
missing; untrusted access never silently downgrades transport.

## Commands executed on ordinary Linux nodes

The management host sends HTTP requests. The following operations then happen **locally inside the exporter process on the selected node**.

### System

`GET /api/v1/system` uses local information equivalent to:

```bash
hostname
hostname -f
cat /etc/os-release
cat /proc/uptime
```

### CPU

`GET /api/v1/cpu` uses:

```bash
nproc
```

and reads `/proc/loadavg` and `/proc/stat` to calculate load, total utilization, and per-core utilization.

### Memory

`GET /api/v1/memory` reads `/proc/meminfo` directly in Python. It does not need a remote shell or a `free` subprocess for the structured endpoint.

### Storage

`GET /api/v1/storage` executes locally:

```bash
df -B1 -x tmpfs -x devtmpfs --output=target,size,used,avail,pcent,source
```

### Network

The structured network endpoint primarily uses `/sys/class/net` and local interface data. The full compatibility snapshot can additionally run bounded local commands including:

```bash
ip -brief link
ip -j address
ip -j route
ip -j -d link show
ip -j neigh
bridge -j link
bridge -j vlan
nmcli -t -f GENERAL.DEVICE,GENERAL.TYPE,GENERAL.HWADDR,IP4.ADDRESS,IP4.GATEWAY,GENERAL.MTU,802-3-ETHERNET.SPEED device show
lldpcli show neighbors -f json
/sys/class/infiniband/<dev>/{node_guid,device/net/*,ports/*/{gids/0,lid,sm_lid,state,phys_state,rate,link_layer}}
ethtool -i <iface>
ethtool <iface>
ethtool -S <iface>
hostname -f
```

It may also read `/proc/net/bonding/*` and `/etc/resolv.conf`. Optional tools are used only when present.

### Services

`GET /api/v1/services` uses local `systemctl`, preferring JSON output where supported:

```bash
systemctl list-units --type=service --all --no-pager --no-legend --plain --output=json
```

with a plain-text fallback on older systemd versions. Watched-service monitoring requests only the needed units through `GET /api/v1/services?names=...`; it does not open one SSH session per service or rule.

### Processes and users

`GET /api/v1/processes` uses a sanitized process table similar to:

```bash
ps -eo user=,uid=,pid=,ppid=,pcpu=,pmem=,rss=,etimes=,comm= --sort=-pcpu
```

Full argv and environment values are intentionally excluded because command lines can contain secrets. `/api/v1/users` aggregates that process evidence by user.

### Inventory

Structured inventory reads fields such as:

```text
/sys/class/dmi/id/sys_vendor
/sys/class/dmi/id/product_name
/sys/class/dmi/id/product_serial
/sys/class/dmi/id/bios_version
/sys/class/dmi/id/board_name
/sys/class/dmi/id/board_serial
```

The full compatibility snapshot can additionally use local commands such as:

```bash
lscpu
dmidecode -t 4
dmidecode -t 7
dmidecode -t 17
dmidecode -t 0 -t 1 -t 2 -t 3
lspci -mm -nn
lsblk -J -O
sensors
cat /proc/mdstat
```

These commands are implementation details of the exporter. The Shiny frontend should consume normalized data rather than parse their raw output.

## GPU nodes

GPU nodes use the same verified-HTTPS Target Agent model as CPU nodes.

`GET /api/v1/gpu` checks for `nvidia-smi` locally. When available it runs a bounded query similar to:

```bash
nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,power.draw,power.limit,fan.speed,pstate --format=csv,noheader,nounits
```

The full compatibility snapshot additionally includes current graphics/memory clocks. A node without `nvidia-smi` returns an empty GPU list rather than causing collection failure. Slurm GRES remains the authority for whether GPUs are expected on a scheduler-managed node.

## Slurm nodes

COPS does not normally SSH to a Slurm head to collect scheduler state.

`<COPS_MGMT>` requests:

```text
GET https://<head-or-exporter-host>:<port>/slurm   # verified HTTPS on enrolled agents
```

The head-node exporter executes the scheduler commands **locally**:

```bash
sinfo -N -l -r
scontrol show nodes
squeue -h -a -t RUNNING,COMPLETING -o "%i|%u|%a|%j|%T|%M|%l|%L|%C|%P|%b|%o|%Z|%N"
scontrol show hostnames <nodelist>
sacct -X -S now-1day --state=RUNNING,PENDING -n -P
scontrol show partition
```

The management host parses the framed HTTP response and builds the local Slurm index.

### Drain and resume

State changes are HTTP POSTs to the head-node exporter and require the exporter token.

Drain:

```text
POST /api/v1/slurm/nodes/<node>/drain
```

executes locally on the head:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
```

Resume:

```text
POST /api/v1/slurm/nodes/<node>/resume
```

executes:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

COPS re-reads the exporter state after an action and refreshes the Slurm snapshot so the confirmed scheduler state is visible globally.

## Hardware / out-of-band IPMI

Hardware management is **out-of-band**: BMC facts are produced by the management-side FreeIPMI collector reaching each bound BMC over remote IPMI 2.0 LAN; OS facts on each host by its
Target Agent — never by an agent-side or in-band IPMI path.

### Agent hardware API

`<COPS_MGMT>` requests capabilities, not commands:

```text
GET  /api/v1/hardware
GET  /api/v1/hardware/<capability>   # inventory, sensors, thermal are
                                     # served from OS-native sources;
                                     # sel/fru/power/firmware/management
                                     # report honest unsupported
GET  /api/v1/sel                     # retired — honest `unsupported`
POST /api/v1/sel/clear               # retired — 404
POST /api/v1/hardware/power          # retired — 404
```

On the node, `OsNativeProvider` answers from `/proc`, `/sys`, DMI,
`lscpu`, `lsblk`, `lspci`, `dmidecode`, `hwmon`, `nvidia-smi`, `ethtool`,
machine-id.  BMC-facing capabilities report honest unsupported;
SEL/FRU/SDR/chassis/DCMI data is produced by the management-side
FreeIPMI OOB collector instead.  Responses carry a provenance label
(`os_native`, `hwmon`, `freeipmi_oob`; legacy `ipmi_inband` on
historical records).

Capabilities the host cannot serve return an explicit availability state
(`tool_missing`, `device_missing`, `permission_denied`, `timeout`,
`command_failed`, `not_supported`, `agent_offline`,
`hardware_unavailable`, `oob_not_configured`) — never a fabricated
network error and never a retry through another transport.

### Power actions

Power mutations run `ipmipower --on/--off/--cycle/--reset` over remote
IPMI 2.0 LAN to the bound BMC through `cops_oob_exec` — the agent
`/api/v1/hardware/power` endpoint is retired and reports unsupported.

**Power-on from a fully powered-off host works only through the OOB
path**: the agent is offline too, so no agent route could help.
When the asset has a verified BMC endpoint, a bound credential record,
and the operator holds `oob.power.on`, the drawer shows the OOB plane as
available and offers the power buttons. The action still passes the
maintenance interlock (drain, zero jobs, fresh evidence) — only the
agent-liveness check is substituted, because OOB exists precisely for
hosts the agent cannot reach. OOB power mutations are journaled in Jobs
and audited before dispatch.

Authorization, live-evidence checks, Slurm drain/job safety checks,
agent liveness, confirmation nonce/evidence binding, and audit remain
above this transport layer.

## SEL

One SEL service fronts exactly one path — `CopsSelService`
(`R/services/sel_service.R`) is the single SEL boundary, and the only
transport is the management-side OOB control plane:

- every read is one explicit FreeIPMI `ipmi-sel` session over remote
  IPMI 2.0 LAN to the verified bound BMC endpoint (credential record +
  `oob.sel.read` permission);
- every clear is one `ipmi-sel --clear` through `CopsOobProvider`
  (`oob.sel.clear`) behind confirmation + archive-first + journal,
  followed by exactly one verification re-read.

The agent's `GET /api/v1/sel` answers an honest `unsupported` and
`POST /api/v1/sel/clear` is gone — in-band IPMI is purged, so there is
no agent lane and no fallback; an OOB failure is terminal and honest.

`bin/cops-sel-live` fans the refresh out over bound BMC endpoints by
dispatching `bin/cops-oob-collect --sel` (clears run `cops_svc_sel_clear()`
per node), publishing one normalized store with
`source_type`/`transport` provenance — the same store feeds the
Node → SEL tab and Hardware Issues.  `oob.sel.read`/`oob.sel.clear`
remain explicit API-gated diagnostic commands; they are not UI
surfaces.

## SSH: what remains and what does not

### Not normal runtime telemetry

The normal node and Slurm collectors use verified-HTTPS Target Agents. A missed agent is recorded as missing/unreachable — there is no transport fallback.

Legacy remote collection is removed. `cops_collect_ssh()`, `bin/cops-collect-one-node`, the GNU Parallel/pdsh helpers, and the static `COPS_SSH_PROBE` remote path are deleted; `cops-collect --ipmi/--ssh` exit with a retirement error.

### Intentional SSH uses

SSH remains legitimate for:

- an explicitly opened interactive operator terminal;
- manual operator bootstrap/migration of a node via `install.sh`;
- the reverse tunnel from `<COPS_MGMT>` to `<COPS_FND>`;
- custom remote-command rules where the rule feature explicitly requires remote execution.

These paths must not be described as the default telemetry architecture.

## Switches, PDUs, UPSs, and SNMP

Non-server infrastructure is polled by the dedicated management-side SNMP
collector — never by the node agent. Assets are declared in
`snmp_assets.csv` (next to `racks.csv`, or `COPS_SNMP_ASSETS_FILE`) with a
device class, vendor `profile`, and a `snmp_credential_ref`; the secret
itself lives only in `site$snmp_creds_file`.

`bin/cops-snmp-poll` polls one asset (or `--all`) at a cadence class
(`fast`/`normal`/`slow` → `snmp_poll_*_sec` site keys), resolves the
credential server-side into a private temp `snmp.conf`, and runs
Net-SNMP `get`/`bulkwalk` only — SNMP SET is not exposed. The vendor
profile (`config/snmp_profiles/*.yml`) maps OIDs, scales, and indexed
tables (e.g. PDU phases/banks/outlets); `R/snmp_normalize.R` produces
provenance-bearing normalized metrics/events and per-asset snapshots that
the PDU drawer renders.

Failures publish `quality = "unavailable"`/`"stale"` snapshots — never a
fabricated zero. `bin/cops-snmp-discover` is a read-only OID walk for
profile authoring. `tests/test_snmp_collector.R` exercises the whole path
through explicit `exec_fn` injection (`tests/fixtures/snmp_mock.R`) —
production has no mock env seam.

Drawer/provider routing is decided by **physical device class**, not by
telemetry presence: `cops_infra_resolve_asset()` (`R/services/snmp_service.R`)
resolves a name across `snmp_assets.csv`, `racks.csv` profiles
(`COPS_INFRA_CLASS_MAP` in `R/rack_config.R`), `rack_pdus.csv` bay
bindings, and the identity registry using exact relationships only — no
hostname transformations. The `node_click` observer and the rack PDU slot
observer resolve infrastructure first; a PDU/switch/UPS opens
`cops_pdu_drawer()` even when a stale `data$nodes` row or BMC metadata
exists for the same name. An unconfigured physical PDU renders the same
drawer with `SNMP_ASSET_NOT_CONFIGURED`; a configured-but-unpolled asset
shows `awaiting_first_poll` + `REFRESH PDU`.

Scheduled polling runs inside `bin/cops-refresh` as a detached
`cops-snmp-poll --schedule --write` pass under its own flock — due
cadence classes are derived from `snmp_poll_fast_sec`/`_normal_sec`/
`_slow_sec` (60/300/1800 s defaults) against persisted `.last-*` stamps,
so the Slurm/node cycle never blocks on a slow device. The merge
(`R/collect.R`) publishes infrastructure rows in a separate
`infrastructure` section of the merged snapshot — never inside `nodes` —
with `source_type=snmp`/`collector=cops-snmp` preserved for history,
alerts (`cops_notify_diff_infra`), and reports.

![COPS provider layer](infographics/data-acquisition-cops-provider-layer-7.svg)

## Data publication

Transport-specific workers write current evidence into collection source records. `cops_merge_collection()` is the boundary that combines them into:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

Shiny renders from the merged snapshot. Opening a rack, node drawer, cluster page, or report must not trigger raw infrastructure commands in the render path.

`collection/merged/generation.json` is written last and is the semantic snapshot version: readers and the Shiny cache poller version on `generation_id`, so a same-second, same-size republish still propagates. The RDS companion is served only when its generation matches the marker, and an RDS lagging the JSON past the write window falls back to the JSON parse rather than freezing the view.

Interactive collection and other long-running operator actions (FETCH DATA, single-node refresh, Sync live agents, profile batch, fleet Update All) submit a `queued` engine job via `cops_job_submit()`; `bin/cops-jobs-worker` is the only executor for engine handlers and runs the collector outside the Shiny event loop. State/progress/events reach the browser over the authenticated Shiny WebSocket channel with `GET /api/v1/jobs/<id>/events?after=` as the REST fallback. A `collection.full` job re-validates the generation marker before completing, so a successful run transitions the UI `SYNC → LIVE` without reload; contention for the collection lease reports `WAITING`, never a false failure. See `docs/backend-performance.md` → *Job engine*.

Current failures remain current failures. Older successful evidence may be retained only as explicitly labeled historical/last-known context and must never be promoted to current health.

## Architecture rules for new work

1. Prefer **provider/API boundaries** over adding new command execution to Shiny.
2. Execute Linux and Slurm inspection **locally on the managed system's exporter**.
3. Keep all BMC access out-of-band via the FreeIPMI collector — the only
   management-side BMC transport is the dedicated out-of-band provider
   (`R/services/oob_service.R`), which serves explicit operator control
   actions exclusively and is forbidden as a telemetry/freshness source.
4. Do not silently turn an HTTP failure into SSH success; fallback must be explicit and observable.
5. Keep commands fixed or allowlisted, validate targets, bound execution time, and sanitize output.
6. Never place credentials in argv, browser responses, collection JSON, or logs.
7. Preserve source timestamps and failure state independently through merge.
8. Treat the historical `ssh` schema name as compatibility metadata, not proof of transport.
9. Keep interactive SSH separate from monitoring collection.
10. Add switches/PDUs/UPSs through a dedicated SNMP provider rather than mixing SNMP calls into node exporters.

## Related documentation

- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [Hardware / out-of-band IPMI](ipmi.md)
- [Slurm](slurm.md)
- [GPU Monitoring](gpu.md)
