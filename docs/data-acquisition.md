# Data Acquisition and Command Execution

> [← Back to README](../README.md)

This document is the canonical description of **how COPS reads infrastructure data, where commands actually execute, and which transports are current versus legacy**.

The key rule is:

> **API-first does not mean commands disappeared. It means remote collection is requested through an API and the commands execute locally on the system that owns the data.**

For normal runtime telemetry COPS does not SSH to every compute node and execute a probe remotely. Instead, the management host calls the native `cops-exporter` over HTTP; the exporter reads kernel files and runs bounded read-only commands locally. Slurm follows the same model on the cluster head. BMC data is different: COPS talks directly to the management controller using Redfish HTTPS from the COPS management host (`bin/cops-bmc-redfish`). There is no network IPMI/LANplus transport — capabilities a BMC does not expose over Redfish report an explicit unsupported/unavailable state.

## Runtime model

![Browser](infographics/data-acquisition-browser-1.svg)

`<COPS_FND>` is only the browser-access layer. It is not a collector and is not a compute-node jump host.

## Device and transport matrix

| Managed target | Normal COPS transport | Where commands execute | Status |
|---|---|---|---|
| CPU compute node | HTTP to `cops-agent` (Target Agent) | Locally on that node | Current default |
| GPU compute node | HTTP to `cops-agent` | Locally on that node | Current default |
| Login / utility node | HTTP to `cops-agent` | Locally on that node | Current default |
| Slurm head / controller | HTTP to head-node `cops-agent` | Slurm CLI executes locally on the head | Current default |
| Agent update / reboot / shutdown | cops-updater API :3837 (mTLS) | Fixed ops locally on that node | Current default |
| BMC / iDRAC telemetry | Redfish HTTPS (`cops-bmc-redfish`) | `<COPS_MGMT>` → BMC | Current |
| BMC power action | COPS service → Redfish `ResetType` | `cops-bmc-redfish power ...` runs on `<COPS_MGMT>` | Current |
| Live in-band SEL | HTTP exporter | Local exporter invokes bounded in-band IPMI | Current |
| OOB SEL | Redfish HTTPS (`cops-sel-oob` → `cops-bmc-redfish`) | `<COPS_MGMT>` → BMC | Current |
| Interactive node terminal | SSH | Interactive shell on selected node | Intentional operator path |
| Legacy node telemetry | SSH/pdsh | Remote shell on node | Explicit opt-in only |
| Switch | None yet | — | SNMP provider not implemented |
| PDU | None yet | — | SNMP provider not implemented |
| UPS / other SNMP infrastructure | None yet | — | SNMP provider not implemented |

## Important compatibility note: source name is not transport

The normalized collection schema predates the HTTP exporter migration. Some files and fields still use names such as `ssh`, `ssh_status`, `collection/ssh/`, or `state/ssh.json` for **operating-system telemetry provenance**.

In the default runtime this does **not** imply an SSH connection was used. The HTTP exporter can populate the compatibility payload that the existing R parsers merge into the historical `ssh` source shape. Treat transport and normalized source identity as separate concepts.

Actual legacy SSH is only entered when the operator explicitly disables the HTTP path or enables the rollout fallback, for example with `COPS_USE_HTTP_COLLECTOR=0` or `COPS_LEGACY_SSH_FALLBACK=1`.

## Node exporter API

`bin/cops-exporter` normally listens on `COPS_EXPORTER_PORT` (default `3835`). Collection uses the compatibility snapshot endpoint as well as structured `/api/v1` endpoints.

### Compatibility endpoints

| Endpoint | Purpose |
|---|---|
| `GET /?host=<name>&ssh_target=<target>` | Full raw node record compatible with the existing collection parser |
| `GET /slurm` | Framed Slurm batch |
| `GET /health` | Simple health check |
| `GET /telemetry` | Lightweight live telemetry compatibility endpoint |

The word `ssh_target` in the compatibility query is historical naming. `bin/cops-collect-http` uses the field as a list of node aliases to try over **HTTP**; the normal collector does not SSH to that target.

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
- `GET /api/v1/sel`
- token-gated action endpoints such as Slurm drain/resume and SEL clear

GET access is constrained by the exporter allow list. POST actions additionally require the exporter token and fail closed when no token is configured.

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

GPU nodes use the same HTTP exporter model as CPU nodes.

`GET /api/v1/gpu` checks for `nvidia-smi` locally. When available it runs a bounded query similar to:

```bash
nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,power.draw,power.limit,fan.speed,pstate --format=csv,noheader,nounits
```

The full compatibility snapshot additionally includes current graphics/memory clocks. A node without `nvidia-smi` returns an empty GPU list rather than causing collection failure. Slurm GRES remains the authority for whether GPUs are expected on a scheduler-managed node.

## Slurm nodes

COPS does not normally SSH to a Slurm head to collect scheduler state.

`<COPS_MGMT>` requests:

```text
GET http://<head-or-exporter-host>:<port>/slurm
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

## BMC / Redfish / IPMI

BMC management is deliberately separate from node OS telemetry.

### Redfish collection

Where supported, COPS can query BMC HTTPS resources such as:

```text
/redfish/v1/Systems
/redfish/v1/Systems/<system>
<chassis>/Thermal
<manager resource>
```

These provide power state, thermal/fan data, model/serial information, manufacturer, and management-controller firmware when the firmware exposes them.

### OOB commands via `bin/cops-bmc-redfish`

All management-side BMC traffic runs through `bin/cops-bmc-redfish` on `<COPS_MGMT>`, which has direct access to BMC networks. A typical invocation is:

```bash
python3 bin/cops-bmc-redfish --creds /etc/cops-hpc/bmc_creds.json --node <host> <bmc-ip> <subcommand>...
```

Passwords come from the root-only credential file and are read inside the helper — they never transit argv, output, or logs. The helper emits ipmitool-compatible text so downstream parsers are unchanged.

Subcommands include:

```bash
... power status|on|off|cycle|reset     # Redfish ResetType / PowerState
... sensors / sdr / temp                 # chassis Thermal/Power resources
... fru                                  # system identity (ipmitool-style)
... sel elist | sel clear                # LogServices SEL entries
... mc info                              # manager/firmware info
... sweep                                # bounded connectivity probe
```

Credential-profile ordering is honored (remembered per-node profile first); auth failure tries the next profile, transport failure stops immediately and reports `REDFISH_UNAVAILABLE`. A capability the BMC does not expose over Redfish reports an explicit `UNSUPPORTED`/`REDFISH_UNAVAILABLE` state — there is no LANplus/IPMI fallback.

### Power actions

The BMC power executor uses the same Redfish helper from `<COPS_MGMT>`; `power on|off|cycle|reset|status` map to the Redfish `ResetType`/`PowerState` resources.

Authorization, live-evidence checks, Slurm drain/job safety checks, confirmation nonce/evidence binding, and audit remain above this transport layer.

## SEL

There are two supported SEL paths:

- **Bulk/OOB BMC evidence:** bounded `sel elist` via `cops-sel-oob` → `cops-bmc-redfish` (Redfish HTTPS) from `<COPS_MGMT>`.
- **Live in-band SEL:** exporter `GET /api/v1/sel`; clear uses token-gated `POST /api/v1/sel/clear` and verifies the clear result.

This is intentionally not the same thing as using SSH to run IPMI tooling on every node.

## SSH: what remains and what does not

### Not normal runtime telemetry

The normal node and Slurm collectors use HTTP exporters. A missed exporter is recorded as missing/unreachable rather than silently falling back to SSH.

Legacy remote collection remains in the repository for rollout compatibility and requires explicit operator opt-in. It includes `cops_collect_ssh()`, `bin/cops-collect-one-node`, GNU Parallel/pdsh helpers, and the static `COPS_SSH_PROBE` remote path.

### Intentional SSH uses

SSH remains legitimate for:

- an explicitly opened interactive operator terminal;
- controlled administrator bootstrap/deployment such as exporter installation;
- the reverse tunnel from `<COPS_MGMT>` to `<COPS_FND>`;
- custom remote-command rules where the rule feature explicitly requires remote execution;
- explicitly enabled legacy collection fallback.

These paths must not be described as the default telemetry architecture.

## Switches, PDUs, UPSs, and SNMP

The current Development branch does **not** yet contain a production SNMP collector/provider for switches, PDUs, UPSs, or other non-server infrastructure. Network topology today is primarily derived from node-side OS evidence, rack/BMC inventory, and related normalized data.

The planned provider boundary should be:

![COPS provider layer](infographics/data-acquisition-cops-provider-layer-7.svg)

Until `SnmpProvider` exists in code and tests, documentation must not claim that COPS polls those devices through SNMP.

## Data publication

Transport-specific workers write current evidence into collection source records. `cops_merge_collection()` is the boundary that combines them into:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

Shiny renders from the merged snapshot. Opening a rack, node drawer, cluster page, or report must not trigger raw infrastructure commands in the render path.

`collection/merged/generation.json` is written last and is the semantic snapshot version: readers and the Shiny cache poller version on `generation_id`, so a same-second, same-size republish still propagates. The RDS companion is served only when its generation matches the marker, and an RDS lagging the JSON past the write window falls back to the JSON parse rather than freezing the view.

Current failures remain current failures. Older successful evidence may be retained only as explicitly labeled historical/last-known context and must never be promoted to current health.

## Architecture rules for new work

1. Prefer **provider/API boundaries** over adding new command execution to Shiny.
2. Execute Linux and Slurm inspection **locally on the managed system's exporter**.
3. Keep BMC OOB traffic on the management host/BMC network boundary.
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
- [BMC / Redfish / IPMI](ipmi.md)
- [Slurm](slurm.md)
- [GPU Monitoring](gpu.md)
