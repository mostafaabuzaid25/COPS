# COPS

**Cluster Operations Platform & Services**

COPS is an HPC and GPU data-center operations platform built around a cache-driven R/Shiny frontend, native node exporters, independent out-of-band hardware collection, Slurm integration, guarded maintenance actions, notifications, reports, and topology views.

The current runtime architecture is **API-first**:

- CPU/GPU/login-node telemetry is requested over HTTP from `cops-exporter`.
- Linux inspection commands execute locally on the managed node.
- Slurm collection/actions use the exporter on the configured head/login host; Slurm CLI executes locally there.
- Hardware/BMC telemetry is collected **out-of-band on the management side** by GNU FreeIPMI over remote IPMI 2.0 LAN to each asset's bound BMC endpoint (sensors, SEL, FRU, chassis, DCMI, identity). The Target Agent serves OS/workload telemetry only — it carries no IPMI path. An unmapped or unreachable BMC reports an explicit normalized state, never a fake error.
- Interactive SSH remains an explicit console workflow, not the default monitoring transport.
- Legacy SSH/pdsh collection is removed entirely — `cops-collect --ssh`/`--ipmi` refuse with a retirement error; there is no opt-in.

For the exact execution model and command matrix, start with [`docs/data-acquisition.md`](docs/data-acquisition.md).

## What COPS provides

| Workspace | Capabilities |
|---|---|
| **Racks** | Physical rack/RU views, node status, utilization, power/thermal evidence, search, node drawer, PDF export |
| **Clusters** | Slurm state, partitions, resources, jobs, users, drain/resume workflows |
| **Hardware Issues** | Reachability, sensors, SEL, component findings |
| **Network Topology** | Node/interface/route/bond/VLAN/LLDP-derived topology and findings |
| **Reports** | Data-center and network assessment reports from published snapshots |
| **Config** | Inventory, authentication/authorization, notifications, infrastructure settings, colors, documentation |
| **Jobs** | Operational task queue for power, maintenance, refresh, and related actions |

## Architecture

```text
Browser
   |
   v
<COPS_FND>  (HTTPS access only)
   |
   v
<COPS_MGMT> (Shiny + orchestration + merge/cache + agent API client)
   |
   +-- HTTP --> node agent -------------> local Linux commands
   +-- HTTP --> Slurm head agent --------> local Slurm CLI
   +-- HTTP --> node agent hw API -------> OS-native + out-of-band IPMI
```

The frontend host is not a compute jump host and does not run collectors.

### API-first does not mean command-free

COPS still relies on native Linux and Slurm tools. The difference is where they run.

Old model:

```text
COPS -> SSH -> node -> command
```

Current default:

```text
COPS -> HTTP API -> local exporter -> local command / kernel file
```

For Slurm:

```text
COPS -> HTTP API -> head exporter -> local sinfo/scontrol/squeue/sacct
```

For hardware:

```text
COPS service -> BMC binding + credential profile -> FreeIPMI adapter
            -> remote IPMI 2.0 LAN -> target BMC
```

## Data collection

COPS keeps independent evidence domains for hardware (out-of-band), OS/node telemetry, and Slurm.

### Node telemetry

`bin/cops-collect-http` requests the native exporter on each managed node. The exporter reads `/proc`, `/sys`, DMI data, and bounded local tools for system, CPU, memory, storage, network, services, processes, inventory, and GPU telemetry.

Examples include:

```text
hostname / hostname -f
nproc
/proc/stat
/proc/loadavg
/proc/meminfo
df
systemctl
sanitized ps
ip / bridge / ethtool / nmcli / lldpcli
lscpu / dmidecode / lspci / lsblk
nvidia-smi
```

The normal runtime does not SSH into every node for telemetry.

### Slurm

COPS fetches scheduler state over HTTP from the Slurm head-node exporter. The exporter locally runs commands such as:

```bash
sinfo -N -l -r
scontrol show nodes
squeue ...
sacct ...
scontrol show partition
```

Drain/resume is token-gated through exporter POST endpoints. Resume uses:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

not `State=RESUME`.

### Hardware (out-of-band)

Hardware telemetry is produced out-of-band by the management-side
FreeIPMI collector (`bin/cops-oob-collect`) against each asset's bound
BMC: `bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`, `ipmi-chassis`,
`ipmi-dcmi`, `ipmipower` — chassis power state, sensors, FRU, SEL,
DCMI power, and identity — with `freeipmi_oob` provenance on every
record.  The Target Agent answers OS-native capability requests
(`/proc`, `/sys`, DMI, hwmon) only.

A capability the host cannot serve reports an explicit availability
state (`tool_missing`, `device_missing`, `not_supported`,
`agent_offline`, `oob_not_configured`, ...). Power mutation posts to the
agent's allowlisted `POST /api/v1/hardware/power`; a powered-off host
has no reachable agent, so power-ON is honestly unavailable — there is
no out-of-band fallback.

### Compatibility naming

Some existing normalized fields and paths still use historical names such as `ssh`, `ssh_status`, `collection/ssh/`, or `state/ssh.json`. Those names identify the agent-payload OS telemetry domain, not a transport — the agent collector (`bin/cops-collect-http`) is the only managed-node fetch path, and the legacy SSH/pdsh workers (`bin/cops-collect-one-node`, `bin/cops-collect-parallel`, `COPS_USE_HTTP_COLLECTOR`, `COPS_LEGACY_SSH_FALLBACK`) are deleted.

## GPU monitoring

GPU nodes use the same HTTP exporter model as CPU nodes. `GET /api/v1/gpu` executes bounded `nvidia-smi` locally on the GPU node and returns normalized model, utilization, memory, temperature, power, fan, PCI/UUID, driver, and P-state evidence.

Slurm GRES is used to determine whether GPUs are expected on scheduler-managed nodes.

## Network topology

Network topology currently derives primarily from node-side OS evidence, inventory, bmc_ip metadata, and normalized interface/route data.

The Development branch does **not yet** have a production SNMP provider for switches, PDUs, UPSs, or environmental devices.

The intended provider model is:

```text
NodeProvider     -> node agent HTTP(S)
SlurmProvider    -> head-node agent HTTP
HardwareProvider -> agent /api/v1/hardware/* (out-of-band per node)
SnmpProvider     -> switches / PDUs / UPSs / environmental devices
```

Do not document switch/PDU SNMP polling as implemented until the provider exists in code and tests.

## Cache-driven frontend

Collectors publish normalized evidence into per-node and fleet snapshots. Shiny renders from the cache instead of issuing raw infrastructure commands during page rendering.

Primary outputs include:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

Incomplete current generations are published as `partial` and missing workers receive current failure evidence. Older successful data is not allowed to masquerade as a fresh result.

## Actions and consoles

COPS separates monitoring from privileged operations.

Examples of explicit action workflows include:

- Slurm drain/resume
- Chassis power on/off/reset/cycle/status (out-of-band via node agent)
- SEL refresh/clear
- SSH terminal
- vendor console workflows

Interactive SSH remains valid for an operator console. That is intentionally separate from normal monitoring collection.

## Notifications

COPS provides rule-based and event-driven notifications using the host's existing sendmail-compatible transport. Service Availability monitoring uses exporter HTTP (`/api/v1/services`) on the normal path rather than pdsh/SSH fan-out.

## Security model

Key invariants include:

- the browser-facing frontend is not a collection jump host;
- Shiny does not execute raw infrastructure commands from render paths;
- exporter POST actions require authentication/token controls and fail closed when unconfigured;
- no BMC credentials exist on the management host — all hardware access is out-of-band on each node; legacy credential files are inert;
- process telemetry excludes argv/environment secrets;
- legacy SSH collection cannot become a silent fallback;
- Time Machine/historical evidence cannot authorize live actions.

## Requirements

Typical management-host requirements include:

- R and packages pinned by `renv.lock`
- `curl`
- Python 3 with `ssl`/`urllib` (for the API edge and collectors)
- OpenSSH client and `tmux` for explicit console/bootstrap workflows
- GNU Parallel/pdsh only for retained legacy/administrative paths
- GNU FreeIPMI ≥ 1.6 on the management host (out-of-band BMC collection + control plane)
- connectivity to native node exporters
- local sendmail-compatible interface when email is enabled
- Pandoc/Quarto/report dependencies when reports are enabled

Managed Linux nodes require the native `cops-exporter` to be deployed manually/administratively. Normal runtime collection does not auto-install or upgrade it.

## Documentation

| Document | Purpose |
|---|---|
| [Data Acquisition and Command Execution](docs/data-acquisition.md) | Canonical transport/command/device matrix |
| [Architecture](docs/architecture.md) | Layering, trust boundaries, providers |
| [Collectors](docs/collectors.md) | Collection domains and failure semantics |
| [Data Flow](docs/data-flow.md) | End-to-end publication path |
| [API-First Migration](docs/api-migration.md) | Current migration state and remaining cleanup |
| [Slurm](docs/slurm.md) | Scheduler collection/actions |
| [Hardware / out-of-band IPMI](docs/ipmi.md) | In-band hardware telemetry and power |
| [GPU Monitoring](docs/gpu.md) | GPU exporter path |
| [Network Topology](docs/network-topology.md) | Current network evidence/model |
| [Notifications](docs/notifications.md) | Notification engine |
| [Security](docs/security.md) | Security controls and review context |
| [Administration Center](docs/admin-center.md) | Sectioned Config workspace: nav registry, draft/apply edits, tables, states |
| [Installation](docs/installation.md) | Deployment procedures |
| [Configuration](docs/configuration.md) | Runtime configuration |
| [Changelog](CHANGELOG.md) | Implementation history |

## Development

```bash
git clone https://github.com/mostafaabuzaid25/COPS.git
cd COPS
Rscript --vanilla -e 'renv::restore()'
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-docs.R
```

Do not point an unreviewed development checkout at production credentials or infrastructure.

## Project status

COPS is beta/development software for controlled HPC operations environments. Passing offline tests is necessary but not sufficient for production approval. Live validation must cover exporter reachability, BMC vendor behavior, scheduler actions, authorization, notifications, and deployment policy.

Current deliberate limitations include:

- rack placement remains operator-maintained;
- hardware visibility ends at the OS boundary (powered-off host = honestly unavailable, no OOB provider);
- SNMP collection for switches/PDUs/UPSs is not implemented yet;
- reports are based on published COPS evidence and should not be treated as an automatic retirement decision;
- local mail acceptance is not proof of inbox delivery.
