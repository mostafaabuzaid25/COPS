# COPS

### Cluster Operations Platform & Services

> A centralized operations platform for HPC and GPU clusters, combining out-of-band management, hardware monitoring, Slurm integration, GPU telemetry, rack visualization, and administrative tooling in a single interface.

**Official frontend:** `http://<COPS_FND>:<COPS_SHINY_PORT>/`

| Layer | Host | Role |
|---|---|---|
| Frontend / Access | `<COPS_FND>` | Browser-facing TCP `:<COPS_SHINY_PORT>`, reverse-tunnel termination |
| Application / Operations | `<COPS_MGMT>` | COPS Shiny (`127.0.0.1:<COPS_SHINY_PORT>`), collection, cache, merge, IPMI, tmux/SOL, actions |
| Managed Infrastructure | BMCs, compute nodes, Slurm heads | `ipmitool`, `pdsh`, SSH targets |

```text
Users
  ^
  |  
<COPS_FND>:<COPS_SHINY_PORT>  (nginx)
  |
  | reverse SSH tunnel (initiated by <COPS_MGMT>)
  ^
<COPS_MGMT>:127.0.0.1:<COPS_SHINY_PORT>  (COPS Shiny)
  |
  +-- ipmitool -> BMCs
  +-- pdsh     -> compute nodes
  +-- SSH      -> Slurm heads (configured head nodes)
```

[![Version](https://img.shields.io/badge/version-1.0.0-3fb950?style=flat-square)](VERSION)
[![Release](https://img.shields.io/badge/release-v1.0-3fb950?style=flat-square)](https://github.com/mostafaabuzaid25/cops-hpc-ops/releases)
[![License](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](#license)
[![Platform](https://img.shields.io/badge/platform-Linux-6c757d?style=flat-square)](#requirements)
[![R](https://img.shields.io/badge/R-4.3.3+-276dc3?style=flat-square)](#requirements)
[![Shiny](https://img.shields.io/badge/Shiny-framework-bb2d3b?style=flat-square)](#requirements)
[![Slurm](https://img.shields.io/badge/Slurm-25.05-3a8fb7?style=flat-square)](#slurm-integration)
[![IPMI](https://img.shields.io/badge/IPMI-lanplus-8b5cf6?style=flat-square)](#out-of-band-management)
[![NVIDIA GPU](https://img.shields.io/badge/NVIDIA-GPU-76b900?style=flat-square)](#gpu-monitoring)
[![Status](https://img.shields.io/badge/status-beta-3fb950?style=flat-square)](#release-information)

---

## Table of Contents

- [Overview](#overview)
- [User Guide](docs/user-guide.md)
- [Key Features](#key-features)
- [Architecture](#architecture)
- [Data Flow](#data-flow)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Configuration](#configuration)
- [Out-of-Band Management](#out-of-band-management)
- [Node Discovery](#node-discovery)
- [Slurm Integration](#slurm-integration)
- [GPU Monitoring](#gpu-monitoring)
- [Rack View](#rack-view)
- [Node Viewer](#node-viewer)
- [Network Topology](#network-topology)
- [Data Collection](#data-collection)
- [Caching](#caching)
- [Logging](#logging)
- [Security](#security)
- [Troubleshooting](#troubleshooting)
- [Directory Structure](#directory-structure)
- [Development](#development)
- [Release Information](#release-information)
- [Known Limitations](#known-limitations)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

---

## Overview

COPS is a production-grade operations dashboard for out-of-band managed and Slurm-based
HPC data centers. It provides a single interface for:

- **Physical rack visualization** with RU-level node placement
- **Out-of-band BMC management** via IPMI/SDR/SEL/FRU
- **Slurm cluster integration** — node states, jobs, partitions, GRES
- **GPU telemetry** — per-GPU utilization, memory, temperature, power
- **Node detail viewer** with tabbed Overview, Topology, Cluster/Groups, Jobs, SEL, BIOS/Hardware, and Maintenance views
- **Administrative actions** — drain/resume, power control, SEL management
- **Detachable consoles** — Serial-over-LAN and SSH terminal pop-ups

The frontend is built with **R/Shiny** and renders only from cached snapshots —
it never executes infrastructure commands during rendering. Three independent
collectors (IPMI, SSH, Slurm) gather data in parallel and merge into a
normalized snapshot.

## User Guide

A role-based guide for operators, administrators, and developers is available at
[`docs/user-guide.md`](docs/user-guide.md). It covers login and TOTP workflows,
rack navigation, node drawer tabs, report generation, configuration, collection,
authentication, and development procedures.

## Key Features

![Feature Overview](docs/infographics/feature-overview.svg)

| Feature | Description |
|---|---|
| **Rack View** | 42U physical rack layout with clickable nodes, cluster color badges, power/Slurm state indicators |
| **Network Topology** | Real OS-discovered NOC flow from COPS to network domains, expandable subnet/node paths, subnet dashboards, interface health, search, and data-driven exports |
| **Node Viewer** | Tabbed drawer: Overview, Topology, Cluster / Groups (Slurm), Jobs, SEL, BIOS/Hardware, Maintenance |
| **GPU Monitoring** | Per-GPU card diagrams, progress bars, dynamic badges, aggregate metrics |
| **IPMI Collection** | Power state, SDR sensors, SEL events, FRU inventory, MC info via `ipmitool` |
| **Slurm Integration** | `sinfo`/`scontrol`/`squeue` parsing for node state, jobs, allocations, GRES |
| **Power Control** | IPMI power on/off/reset with drain-aware safety interlock and configurable email confirmation |
| **Slurm Maintenance** | Drain/resume nodes with configurable email confirmation |
| **SOL Console** | Detachable Serial-over-LAN terminal in a pop-up window (tmux-backed) |
| **SSH Terminal** | Detachable interactive SSH terminal to compute nodes |
| **Cluster Config** | Add/edit/remove Slurm clusters with display names and color identity |
| **Audit Logging** | All state-changing operations logged with actor, action, target, result; optional email to administrators/security |
| **Branded Notifications** | Rule-gated HTML/plain-text email for alerts, digests, maintenance, power, and audit events |
| **Role-Based Access** | Viewer (read-only), operator (drain/resume), admin (power/config) |

## Architecture

![Architecture Overview](docs/infographics/architecture-overview.svg)

```mermaid
flowchart TD
    COPS[COPS Host<br/><COPS_MGMT> — R/Shiny + collection + IPMI]
    LOGIN[Slurm Head Nodes<br/>configured head nodes]
    NODE[Compute / GPU Nodes]
    BMC[BMC / iDRAC / IPMI]

    COPS -->|local ipmitool -I lanplus| BMC
    COPS -->|local pdsh / ssh| NODE
    COPS -->|SSH| LOGIN

    LOGIN -->|Slurm CLI| NODE
    NODE -->|nvidia-smi| NODE
```

### Data Source Separation

COPS collects data from three **independent** sources. A failure in one never
blocks the others, and previously collected data is never overwritten.

#### Out-of-Band Data

Collected independently through IPMI/BMC via local `ipmitool` on <COPS_MGMT>:

- Power status (on/off/unknown)
- SDR sensors (temperatures, fans, voltages, power consumption)
- SEL (System Event Log) events
- FRU (Field Replaceable Unit) hardware inventory
- MC (Management Controller) information
- Serial-over-LAN capability

#### Cluster / Slurm Data

Collected through configured Slurm login/head nodes:

- Node state and flags (IDLE, MIXED, DRAIN, DOWN, etc.)
- Partition assignments
- CPU/memory allocations
- Running jobs (user, account, runtime, state)
- GRES (GPU allocation)
- Node reasons

#### GPU Data

Collected only when the node is powered on and SSH-accessible:

- GPU model and count
- Per-GPU utilization and memory utilization
- Temperature, power, fan speed
- Clock speeds and P-state
- VRAM usage

> **Detailed architecture documentation:** [`docs/architecture.md`](docs/architecture.md)

## Data Flow

![Data Collection Flow](docs/infographics/data-flow.svg)

```mermaid
flowchart TD
    A[Load configured inventory] --> B[Query BMC/IPMI first]
    B --> C{Powered on?}
    C -->|Yes| D[SSH validate node]
    C -->|No| E[Skip SSH — mark powered off]
    D --> F[Collect OS/hardware telemetry]
    F --> G{GPU node?}
    G -->|Yes| H[Collect nvidia-smi telemetry]
    G -->|No| I[Mark CPU-only]
    E --> J[Collect Slurm from head node]
    H --> J
    I --> J
    J --> K[Merge all data sources]
    K --> L[Cache normalized snapshot]
    L --> M[Render: Rack View, Node Viewer, Network Topology, Reports]
```

### Collection Sequence

1. **Load configured inventory** from `config/racks.csv` and `config/clusters.json`
2. **Query BMC/IPMI first** — parallel `ipmitool` fan-out locally on <COPS_MGMT>
3. **Determine power state** for each node (on/off/unknown)
4. **Store and display** out-of-band information
5. **Attempt SSH validation** only against powered-on nodes
6. **Collect OS/hardware information** when SSH-reachable
7. **Collect GPU information** only from applicable GPU nodes
8. **Collect Slurm information** from configured cluster head nodes
9. **Merge** the different data sources into per-node records
10. **Cache** normalized results atomically
11. **Present** results through Rack View, Node Viewer, Network Topology, and Reports tabs

### Fetch Missing Data

The **Fetch Missing Data** workflow checks per-source state files and only
runs collectors whose data is missing or stale. This avoids redundant
full-sweep collection when only one source needs refreshing.

> **Detailed data flow documentation:** [`docs/data-flow.md`](docs/data-flow.md)

## Requirements

### Application, Collection & IPMI Host (<COPS_MGMT>)

| Requirement | Version | Notes |
|---|---|---|
| OS | RHEL 8.10 | Single host for app, collection, cache, IPMI, and orchestration |
| R | 4.3.3+ | Shiny framework |
| R packages | shiny, jsonlite, digest, DT, later, ssh, htmltools | |
| System packages | ipmitool, pdsh, tmux, ssh | |
| Network | Public NIC; direct access to BMC subnets; SSH to Slurm head nodes | |
| BMC credentials | Root-only file at `<COPS_BMC_CREDS_FILE>` | Mode `0600` |

### Slurm Head Nodes

| Requirement | Version | Notes |
|---|---|---|
| Slurm | 25.05+ | Text parsing (no JSON plugin) |
| CLI tools | sinfo, scontrol, squeue | |
| SSH | Passwordless key from <COPS_MGMT> | |

> **Detailed installation guide:** [`docs/installation.md`](docs/installation.md)

## Installation

### 1. Install R and packages (<COPS_MGMT>)

```bash
# RHEL 8.10
dnf install -y R R-devel

# R packages
R -e 'install.packages(c("shiny","jsonlite","digest","DT","later","ssh","htmltools"))'
```

### 2. Install system packages

```bash
dnf install -y ipmitool pdsh tmux openssh-clients
```

### 3. Deploy the application

```bash
git clone https://github.com/mostafaabuzaid25/cops-hpc-ops.git <COPS_APP_DIR>
cd <COPS_APP_DIR>
```

### 4. Configure

```bash
# Rack inventory (operator-supplied)
cp config/racks.csv config/racks.csv.example
# Edit config/racks.csv with your actual rack layout

# Cluster configuration
# Edit config/clusters.json with your cluster details
```

### 5. Set up SSH keys

```bash
# Passwordless SSH from <COPS_MGMT> to Slurm head nodes
ssh-keygen -t ed25519 -f ~/.ssh/id_cops
# Repeat for each configured head node
ssh-copy-id -i ~/.ssh/id_cops.pub root@<COPS_SLURM_HEAD_EXAMPLE>
```

### 6. Install systemd services

```bash
cp deploy/systemd/cops-hpc-ops-shiny.service /etc/systemd/system/
cp deploy/systemd/cops-hpc-ops-refresh.service /etc/systemd/system/
cp deploy/systemd/cops-hpc-ops-tunnel.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
```

### 7. Verify

```bash
# <COPS_MGMT>: loopback-only Shiny listener
ss -lntp | grep ':<COPS_SHINY_PORT>'          # must show 127.0.0.1:<COPS_SHINY_PORT> only
curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:<COPS_SHINY_PORT>/

# Official frontend through <COPS_FND>
curl -s -o /dev/null -w "%{http_code}" http://<COPS_FND>:<COPS_SHINY_PORT>/
```

> **Detailed installation guide:** [`docs/installation.md`](docs/installation.md)

## Quick Start

```bash
# Run the frontend directly (development, loopback only)
cd <COPS_APP_DIR>
COPS_RACKS=config/racks.csv \
  R -e 'shiny::runApp(".", host="127.0.0.1", port=<COPS_SHINY_PORT>)'
```

Production browser access is only through
`http://<COPS_FND>:<COPS_SHINY_PORT>/` — never an <COPS_MGMT> address.

## Configuration

### Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `COPS_RACKS` | `config/racks.csv` | Rack inventory CSV path |
| `COPS_CLUSTERS_CONFIG` | `config/clusters.json` | Cluster configuration path |
| `COPS_APP_PASSWORD` | *(none)* | Application login password |
| `COPS_POLL_MS` | `2000` | UI poll interval (ms) |
| `COPS_SSH_TIMEOUT` | `30` | SSH timeout (seconds) |
| `COPS_CACHE_DIR` | `<COPS_CACHE_DIR>` | Local compatibility cache |

### Cluster Configuration (`clusters.json`)

```json
{
  "clusters": [
    {
      "name": "cluster-c",
      "public_name": "Cluster C",
      "head_node": "<COPS_SLURM_HEAD_EXAMPLE>",
      "color": "#3fb950"
    }
  ],
  "ipmi": {
    "creds_file": "<COPS_BMC_CREDS_FILE>",
    "interface": "lanplus",
    "timeout_s": 10,
    "max_workers": 24
  },
  "ssh": {
    "max_workers": 32
  },
  "bmc_map_file": "<COPS_BMC_MAP_FILE>"
}
```

### Rack Inventory (`racks.csv`)

```csv
hostname,rack,ru,height,cluster,high_bw,low_bw,type,bmc_ip,bmc_user,bmc_check
gpu-node-01,KH20,22,2,cluster-c,yes,no,gpu,<BMC-IP>,root,yes
cpu-node-01,KH20,20,1,cluster-c,no,no,cpu,<BMC-IP>,root,yes
```

> **Detailed configuration reference:** [`docs/configuration.md`](docs/configuration.md)

## Out-of-Band Management

OOB collection runs locally on <COPS_MGMT> using `ipmitool -I lanplus`.

### Collected Data

| Data | Command | Notes |
|---|---|---|
| Power state | `chassis power status` | on/off/unknown |
| Sensors | `sdr list` + `sdr type temperature` | Both collected — fans/power from `sdr list`, temperatures from the fast per-type walk |
| SEL | `sel elist` | Bounded to last 50 entries |
| FRU | `fru print 0` | Only `Builtin FRU Device (ID 0)` is the server |
| MC info | `mc info` | BMC firmware/version |

### Credential Handling

- BMC credentials stored in root-only file (`0600`) on <COPS_MGMT>
- Passwords passed via `IPMI_PASSWORD` env + `ipmitool -E`
- **Never** use `-P` (visible in `ps`)
- Credentials never enter R objects, source code, logs, or browser responses

> **Detailed IPMI documentation:** [`docs/ipmi.md`](docs/ipmi.md)

## Node Discovery

Node discovery follows a strict order:

1. **IPMI power discovery** — determines if each node is powered on
2. **Power classification** — `on`, `off`, `unknown`, `bmc_unreachable`
3. **SSH validation** — attempted for `power=on` nodes AND for
   `bmc_unreachable`/`unknown` nodes (a broken BMC must not hide a running
   node); only explicit `power=off` is excluded
4. **Telemetry collection** — OS/hardware/GPU data from reachable nodes

Nodes that are powered off are marked `ssh=not_attempted_powered_off`.
Nodes with unknown BMC state and no SSH answer are marked
`ssh=not_attempted_power_unknown` — never described as "powered off."
SSH success never rewrites the IPMI power state.

## Slurm Integration

Slurm data is collected from configured cluster head nodes using:

| Command | Purpose |
|---|---|
| `sinfo -N -h -o %N,%R,%E,%T,%G,%C,%m,%e` | Node state, partition, reason, GRES |
| `scontrol show node <name>` | Detailed node state and flags |
| `squeue --states=R,CG -h -o %i,%u,%a,%j,%T,%M,%l,%C,%P,%b` | Running jobs |

### Node Name Forms

Two naming forms exist and must not be mixed:

| Form | Example | Used by |
|---|---|---|
| Slurm | `cpu-node-01` | Snapshot keys, `scontrol`, `sinfo` |
| Legacy | `cpu-legacy-01` | Rack CSV, `bmc_map.txt`, IPMI power control |

Use `cops_slurm_name()` / `cops_legacy_name()` for conversion.

> **Detailed Slurm documentation:** [`docs/slurm.md`](docs/slurm.md)

## GPU Monitoring

![GPU Monitoring](docs/infographics/gpu-monitoring.svg)

GPU telemetry is collected via `nvidia-smi` on powered-on, SSH-reachable GPU
nodes. CPU-only nodes display "CPU NODE"; there is no separate GPU tab.

### Per-GPU Metrics

| Metric | Source | Badge States |
|---|---|---|
| Utilization | `utilization.gpu` | BUSY / IDLE / AVAILABLE |
| Memory | `utilization.memory` | FREE / IN USE / HIGH / NEAR FULL |
| Temperature | `temperature.gpu` | NORMAL / WARNING / CRITICAL |
| Power | `power.draw` / `power.limit` | STANDBY / ACTIVE / HIGH / PEAK |
| Fan | `fan.speed` | Percentage badge |
| Clocks | `clocks.gr` / `clocks.mem` | MHz display |
| P-state | `pstate` | P0 (good) / Pn (neutral) |

### Visualization

Each GPU is rendered as an interactive card diagram showing:
- GPU die (colored by utilization, shows temperature)
- VRAM modules (colored by memory usage)
- Fan indicator (animated rotation based on fan speed)
- PCIe gold fingers
- Power connector

Progress bars with inline numeric values ensure readability at all fill levels.

> **Detailed GPU documentation:** [`docs/gpu.md`](docs/gpu.md)

## Rack View

The Rack View provides physical 42U rack visualization:

- **RU-level placement** — each node occupies its configured height
- **Node type colors** — GPU, CPU, network, infrastructure, storage
- **Cluster color badges** — configured per-cluster identity
- **Dynamic state indicators** — power state, Slurm state, drain state
- **Clickable nodes** — opens the Node Viewer drawer
- **Temperature/power modes** — derived from live SDR data
- **Pagination** — large inventories are split across pages

Nodes in Slurm but absent from the rack layout appear in the Nodes tab as
"not in rack layout" rather than being hidden.

> **Detailed rack view documentation:** [`docs/rack-view.md`](docs/rack-view.md)

## Node Viewer

![Rack View and Node Drawer](docs/infographics/rack-node-ui.svg)

![Console and Terminal Architecture](docs/infographics/console-flow.svg)

The Node Viewer is a tabbed drawer opened by clicking any rack node:

| Tab | Content |
|---|---|
| **Overview** | Status, health, utilization, power/thermal, GPU summary |
| **Topology** | Interactive SVG hardware layout; live and capacity-derived component counts, per-core CPU and GPU details in callouts |
| **Cluster / Groups (Slurm)** | State, flags, reason, resources, GRES, partitions |
| **Jobs** | Running jobs table with runtime meters |
| **SEL** | System Event Log with refresh, export, and admin clear |
| **BIOS/Hardware** | DMI/FRU, firmware versions, and power supplies |
| **Maintenance** | Communication Console (SOL + SSH), power control with drain interlock, Slurm drain/resume |
|

> **Detailed node viewer documentation:** [`docs/node-viewer.md`](docs/node-viewer.md)

## Network Topology

The **Network Topology** tab is a read-only, OS-first discovery view of the cluster network.

```mermaid
flowchart TD
    A[SSH / OS ip -j addr] --> B[Network Collector]
    B --> C[Normalize & Parse]
    C --> D[Subnet / Interface / Route Model]
    D --> E[Topology Engine]
    E --> F[NOC Flow, Tables, Report]
```

### Collection Priority

Network data is assembled using the same source order as the rest of COPS:

1. **OS / SSH first** — `ip`, `ethtool`, `bridge`, `bonding`, `nmcli`, `resolv.conf`, `hostname -f`, LLDP.
2. **BMC second** — BMC IP and MAC are added when the SSH record lists a BMC address.
3. **Configuration / inventory fallback** — `config/clusters.json`, `config/racks.csv`, and the merged node record supply rack, cluster, and node type.

### What is Shown

- **Overview cards** — total/reachable nodes, interfaces, IP addresses, subnets, VLANs, gateways, bonds, error counts.
- **NOC network flow** — mounted client-side flow from COPS → network domain → subnet, with lazy subnet-to-node expansion. Zoom, pan, expansion, search emphasis, and both navigation levels survive telemetry refresh and tab switches.
- **Subnet dashboard** — CIDR, address count, discovered hosts, gateways, VLANs, utilization, mixed-MTU warnings.
- **Interface / link dashboard** — classification, state, speed/duplex, MTU, IPs, VLAN, bond/team, bridge, driver, errors.
- **Tables and exports** — subnets, interfaces, IPs, routes, gateways, VLANs, BMC, neighbors, LLDP, health findings, and a full text network report.
- **Model cache and indexes** — `cops_network_build()` is cached per snapshot hash plus rack layout; CIDR parse/containment is memoized; findings are precomputed.

### Provenance

Every value is labelled by its origin in the UI and report:

- **discovered** — observed directly on the node (SSH, BMC, LLDP).
- **calculated** — derived from discovered data (CIDR, broadcast, prefix length).
- **inferred** — deduced from context (interface classification, gateway role).
- **unavailable** — not present or failed optional collection.

> **Detailed network topology documentation:** [`docs/network-topology.md`](docs/network-topology.md)

GPU metrics are collected from `nvidia-smi` on powered-on, SSH-reachable GPU
nodes and are shown in the node drawer's **Overview** and **Topology** tabs.
CPU-only nodes display "CPU NODE."

## Data Collection

### Independent Collectors

| Collector | Path | Stores to | State File |
|---|---|---|---|
| IPMI | `<COPS_MGMT> → local ipmitool` | `collection/ipmi/` | `collection/state/ipmi.json` |
| SSH | `<COPS_MGMT> → local pdsh/ssh <node>` | `collection/ssh/` | `collection/state/ssh.json` |
| Slurm | `<COPS_MGMT> → SSH → head node → sinfo/scontrol` | `collection/slurm/<cluster>/` | `collection/state/slurm.json` |

### Performance

| Phase | Time | Detail |
|---|---|---|
| IPMI | ~99 s | 346 BMCs, 64 workers |
| SSH | ~36 s | 307 eligible nodes (295 reachable) |
| Merge | ~10 s | 512 node records + snapshot |

> **Detailed collector documentation:** [`docs/collectors.md`](docs/collectors.md)

## Caching

- Per-source records stored under `<COPS_COLLECTION_DIR>/`
- Merged snapshot at `<COPS_COLLECTION_FILE>`
- Per-node merged files at `<COPS_COLLECTION_DIR>/nodes/<hostname>.json`
- Atomic file replacement prevents partial reads
- Stale data is retained but relabelled `STALE` with age

## Logging

| Log | Location | Content |
|---|---|---|
| Audit | `<COPS_AUDIT_LOG>` | All state-changing operations |
| Shiny | `journalctl -u cops-shiny` | Application errors and warnings |
| Refresh | `journalctl -u cops-refresh` | Collection cycle logs |
| Collector | `config/fetch_status.log` | Fetch Missing Data status |

### Output Conventions

- **Normal data** → `stdout`
- **Progress messages** → `stderr`
- **Warnings** → `stderr`
- **Errors** → `stderr`
- **Secrets** → never logged

## Security

![Security Model](docs/infographics/security-model.svg)

### SSH Topology

- Passwordless SSH keys from <COPS_MGMT> to Slurm head nodes
- `StrictHostKeyChecking` is never disabled
- <COPS_MGMT> has direct access to BMC subnets for local `ipmitool`
- Frontend trust direction is `<COPS_MGMT> -> <COPS_FND>` only (reverse tunnel);
  <COPS_FND> has no COPS passwordless access to <COPS_MGMT>
- The tunnel key on <COPS_FND> is restricted with
  `no-agent-forwarding,no-X11-forwarding`

### Credential Protection

- BMC credentials in root-only file (`0600`) on <COPS_MGMT>
- `IPMI_PASSWORD` env + `-E` — never `-P` (visible in `ps`)
- `sshpass -e` — never `-p` (command line)
- No credentials in source, logs, browser responses, or git

### Authorization

| Role | Permissions |
|---|---|
| **Viewer** | Read-only access to all views |
| **Operator** | Refresh, drain/resume nodes |
| **Admin** | Power control, SEL clear, cluster config, rack inventory |

Authorization is enforced server-side on every mutation handler via `cops_guard()`.
UI visibility is **not** authorization.

> **Detailed security documentation:** [`docs/security.md`](docs/security.md)

## Troubleshooting

<details>
<summary>IPMI authentication failure</summary>

Verify BMC credentials in `<COPS_BMC_CREDS_FILE>` on <COPS_MGMT>. Test
manually:

```bash
IPMI_PASSWORD=<your-password> ipmitool -I lanplus -H <bmc-ip> -U root -E chassis power status
```

</details>

<details>
<summary>SSH connection refused</summary>

Verify passwordless SSH from <COPS_MGMT> to compute nodes and Slurm head nodes:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 <compute_node> echo ok
```

</details>

<details>
<summary>Slurm head node unreachable</summary>

Verify the cluster configuration in `config/clusters.json` and test SSH to the
head node. Ensure `sinfo` is available on the head node.

</details>

<details>
<summary>GPU not detected</summary>

GPU telemetry requires the node to be powered on and SSH-reachable. Verify
`nvidia-smi` works on the node. CPU-only nodes correctly show "CPU NODE."

</details>

<details>
<summary>SOL payload already active</summary>

The SOL console deactivates before activating for idempotent reconnects. If a
stale session persists, use the Disconnect button or kill the tmux session:
`tmux kill-session -t cops-sol-<node>`

</details>

> **Detailed troubleshooting guide:** [`docs/troubleshooting.md`](docs/troubleshooting.md)

## Directory Structure

```text
COPS/
├── app.R                      # Shiny frontend entry point
├── VERSION                    # Version (1.0.0)
├── CHANGELOG.md               # Release history
├── README.md                  # This file
├── AGENTS.md                  # Development conventions
├── R/
│   ├── app_sources.R          # Central source loader for app.R
│   ├── api_client.R           # Backend API client (IPMI, Slurm, SOL, SSH)
│   ├── auth.R                 # Authentication and authorization
│   ├── cache.R                # Snapshot cache management
│   ├── collect.R              # Three independent collectors + merge
│   ├── network.R              # Network model, CIDR, topology, findings
│   ├── network_ui.R           # Network Topology Shiny UI
│   ├── node_ui.R              # Node drawer UI (Overview, Topology, Cluster/Groups, Jobs, SEL, BIOS/Hardware, Maintenance)
│   ├── rack_config.R          # Rack CSV loading
│   ├── rack_ui.R              # Rack visualization
│   ├── rack_pdf.R             # Rack PDF export
│   ├── ssh.R                  # Managed SSH connections
│   ├── topology.R             # Node Topology tab (server SVG layout)
│   └── topology_detail.R      # Component detail callout renderers
├── bin/
│   ├── cops-collect            # Collection entry point
│   ├── cops-collect-parallel   # GNU Parallel wrapper
│   ├── cops-collect-one-node   # Per-node Python worker
│   ├── cops-refresh            # Refresh daemon
│   ├── cops-fetch-missing      # Fetch Missing Data workflow
│   ├── cops-sel-live           # Live SEL collection
│   ├── cops-sel-archive        # SEL archiver before clear
│   ├── cops-sanity-check       # Repository and runtime health checker
│   ├── cops-console-attach     # SOL console attach helper
│   ├── cops-rack-pdf           # Rack PDF generator
│   └── ...
├── config/
│   ├── clusters.json          # Cluster configuration template
│   ├── racks.csv              # Rack inventory (operator-supplied)
│   └── bmc_map.txt            # BMC hostname/IP mapping
├── docs/                      # Detailed documentation (network-topology.md, node-viewer.md, ...)
├── archive/
│   └── python/                # Disconnected/legacy Python collector stubs
├── tests/
│   ├── test-collection.R      # Collection architecture tests
│   ├── test-rule-engine.R     # Notification rule engine tests
│   ├── test-network-tree.R    # Network topology tree tests
│   ├── test-network-flow.R    # Network flow tests
│   ├── test-notifications.R   # Notification delivery tests
│   └── testthat/              # testthat regression suite
├── www/
│   ├── styles.css             # Application styling
│   ├── topology.css           # Node Topology tab styling
│   ├── network-topology.css   # Network Topology styling
│   ├── network-topology.js    # Network Topology client rendering
│   ├── fetch-progress.js      # Collection progress panel
│   ├── brand/                 # Branded assets (logo, email templates)
│   └── sol_terminal.js        # SOL/SSH terminal pop-up logic
└── .github/workflows/
    └── r.yml                  # R syntax CI
```

## Development

### Syntax Check

```bash
cd <COPS_APP_DIR>
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
```

### Collection Tests

```bash
cd <COPS_APP_DIR>
Rscript tests/test-collection.R
```

### Python Tests

```bash
cd <COPS_APP_DIR>
.venv-bootstrap/bin/python -m unittest tests.bootstrap.test_bootstrap -v
```

The bootstrap tests require Python 3.7+ (`from __future__ import annotations`). Use the `.venv-bootstrap` virtual environment created during installation.

> **Detailed development guide:** [`docs/development.md`](docs/development.md)

## Release Information

| Field | Value |
|---|---|
| **Version** | 1.0.0 |
| **Date** | 2026-08-19 |
| **Status** | Beta |
| **Tag** | `v1.0.0` |

See [`CHANGELOG.md`](CHANGELOG.md) for the full release history.

## Known Limitations

- **Slurm 25.05 has no JSON serializer** — text parsing is mandatory
- **<COPS_SLURM_HEAD_EXAMPLE> has Python 3.6.8** — limits modern FastAPI adoption
- **No rack/RU auto-discovery** — rack layout must be operator-supplied
- **Redfish blocked** on BMC routing; IPMI lanplus is the primary path

## Roadmap

| Phase | Scope | Status |
|---|---|---|
| 1 | Racks, Slurm, jobs, CPU/mem, GPU, inventory, node drawer | **Done** |
| 2 | Drain/Resume with confirmation, validation, audit, verification | **Done** |
| 3 | Redfish: power state, sensors, fans, PSU health | Blocked on BMC routing |
| 4 | SEL detail, hardware issues, DCGM health, firmware | Partly blocked |
| 5 | BIOS inventory, profiles, compliance | Blocked on BMC routing |
| 6 | FastAPI + RBAC + audit; Console (SSH/SOL/vendor) | Needs newer Python |
| 7 | Historical telemetry and analytics | Not started |

## Contributing

1. Read [`AGENTS.md`](AGENTS.md) for project conventions and constraints
2. Run syntax checks and tests before submitting changes
3. Never commit credentials, secrets, or production configuration
4. Follow the existing code style and patterns
5. Update documentation when changing behavior

## License

MIT License. See repository for details.
