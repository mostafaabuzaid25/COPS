# Node Viewer (Drawer)

> [← Back to README](../README.md)

## Overview

The node drawer is a modal dialog that opens when a rack slot or inventory
row is clicked. It provides a tabbed, detailed view of a single node with
live telemetry, Slurm state, jobs, SEL, hardware inventory, topology, and
maintenance actions.

The drawer renders once from a snapshot of the node data at click time and
stays stable until closed/reopened. This eliminates flickering from
per-second cache polls. The active tab survives data refreshes.

## Header

The drawer header shows:

- **Node name** (Slurm form)
- **Cluster badge** — colored border with the cluster's display name
- **Location** — rack / RU (or "unracked")
- **Status pills** — power state, health, Slurm state, SSH status, active job count
- **Edit layout** button (admin) — opens the RU editor modal
- **Retire Asset** button (admin) — archives the final node record and removes
  the asset from active inventory

## Tabs

The current drawer has **Overview**, **Topology**, **Cluster / Groups**,
**Jobs**, **SEL**, **BIOS/Hardware**, **History**, and **Maintenance**. The old
per-node **Sensors** and **GPU** tabs were removed; sensor information is now
shown in the **Overview** (temperatures, fans, power) and **Topology**
tab, while GPU details appear inside **Overview** when a node has GPUs.

### Overview

A summary tab combining the most important information:

| Section | Content |
|---|---|
| Status | Health pill, Slurm state + reason, SSH status, BMC status, source states (IPMI/SSH/Slurm) |
| Location & Identity | Node name, rack/RU, type, manufacturer, model, serial, BIOS version |
| Utilization | CPU usage (progress bar), memory usage, total/available RAM, CPU cores, load (1/5/15m), uptime, CPU allocated/total, GPU summary (if GPU node) |
| Power & Thermal | Server power (progress bar), power state, inlet temperature, CPU temp max |

### Topology

Interactive SVG hardware layout of the node.  Shows live counts per
component (CPU, DIMM, FAN, PSU, DRIVES, GPU, NIC) and falls back to
model-derived capacity counts marked with `*` when live data is not
available.  Clicking a component opens a detail callout with identity,
firmware, and health fields.

### Cluster / Groups (Slurm)

Detailed scheduler state (only shown when Slurm data is available):

| Section | Content |
|---|---|
| Scheduler state | State pill, base state pill, flags, reason, reason set by, maintenance safety indicator, partitions |
| Resources | CPU allocated/total (progress pair), CPU load, memory allocated/total, memory free, GRES, GPUs allocated/total |
| Activity | Active jobs count, active users, Slurm version, boot time, slurmd start time |

### Jobs

A table of running/completing jobs on the node:

| Column | Description |
|---|---|
| Job ID | Clickable — opens a job detail modal |
| User | User pill |
| Account | Account pill |
| Job Name | Truncated to 40 chars with tooltip |
| State | RUNNING/COMPLETING pill |
| Runtime | Progress bar with time limit comparison |
| CPUs | Count |
| Partition | Partition pill |
| GRES | GRES pill (if any) |

### SEL

System Event Log — loaded on demand to avoid polling every BMC on every node
open:

- **Cached data** from the last collection pass is shown initially
- **Refresh** button triggers a live `ipmitool sel elist` collection
- **Export CSV** button downloads the SEL as a CSV file
- **Clear SEL** button (admin) clears the event log on the BMC

Events table columns: Severity (pill), Time, Sensor, Description.

### BIOS/Hardware

Hardware inventory from DMI and IPMI FRU:

| Section | Content |
|---|---|
| System Identification | Manufacturer, model, serial, UUID, board, board serial, board model, board mfg date |
| Firmware | BMC firmware, BIOS version, BIOS date, kernel, OS release, DCGM availability (GPU nodes) |
| Power Supplies | PSU 1 info, PSU 2 info |

### Maintenance

The operational action tab, combining Slurm maintenance, communication
console, and power control:

#### Slurm maintenance

- Current Slurm state pill and reason
- Drain reason text input (default: "maintenance")
- **Drain node** button (operator) — runs `scontrol update nodename=... state=drain reason=...`
- **Resume node** button (operator) — runs `scontrol update nodename=... state=resume`
- In-tab confirmation dialog before execution
- Action output displayed inline

#### Communication console

- **Open Console** starts a new SOL (Serial-over-LAN) grant for the current
  authenticated session.
- **Open SSH Terminal** starts an authenticated interactive SSH grant to the
  resolved node target.
- SOL, SSH, KVM, and vendor-console grants are bound to the current bearer
  session with a one-way session marker and finite TTL.
- Opening SOL never auto-attaches to another operator's pane; the prior node
  SOL payload is stopped before the new grant starts.
- Capture loops recheck the exact interactive capability. Logout, token or
  policy invalidation, and browser-session end revoke grants, terminate helper
  processes, close console windows, and clear selected-node action state.

#### Power control

- Power state pill (POWER ON / POWER OFF / BMC UNREACHABLE / POWER STATE UNAVAILABLE)
- `POWER STATE UNAVAILABLE` is shown when the BMC has not reported a power state, rather than implying a reliable "unknown" state
- **Safety interlock** indicator:
  - `DRAINED · POWER CONTROL ENABLED` (green) — only with fresh, successful
    Slurm evidence, explicit completed DRAINED state, and exactly zero active
    jobs
  - `SCHEDULING ACTIVE · POWER CONTROL LOCKED` (red) — for missing, stale,
    malformed, contradictory, draining, active-job, or control-plane evidence
- **Power ON** / **Power OFF** / **Reset** buttons — only enabled when the
  drain interlock is satisfied
- In-tab confirmation dialog with descriptive warning before execution
- Action output displayed inline

> The power interlock is a **hard fail-closed safety rule**. Confirmation is
> bound to the actor, target, command, expiration, random nonce, and a hash of
> the live Slurm evidence. The executor rereads LIVE immediately before IPMI
> and rejects changed evidence or replay; Time Machine data can never authorize
> a power operation.

## History and Time Machine

The drawer presents every available historical telemetry series together in a
responsive live dashboard. CPU, memory, load, server power, temperatures, GPU
utilization/temperature/power, and active jobs share one window selector and
refresh cycle; no per-metric dropdown is required. All ten cards remain in a
stable grid, with unavailable series shown quietly as `No samples` rather than
as failures.

History is read from bounded SQLite storage. A row is added when a
tracked value changes or the configured heartbeat expires. Fleet snapshots use
a semantic identity that ignores collection bookkeeping timestamps, so a
timestamp-only refresh does not create another metadata row or recompress an
existing payload. Identity reuse is bounded by the restore interval, preserving
periodic restore points for an unchanged fleet.

Selecting a restore point mounts a historical observation for display. The
live collector snapshot is left untouched and becomes visible again on
**Return to LIVE**. While Time Machine is active, console, maintenance, power,
and other live mutations remain locked.

## Retiring an asset

**Retire Asset** is an inventory/lifecycle action; it does not drain Slurm,
stop jobs, or power off hardware. The confirmation requires an administrator,
a retirement reason, and explicit acknowledgement of that boundary.

On confirmation COPS performs one guarded archive transaction:

1. writes a root-protected JSON record containing the canonical inventory row
   and final normalized node snapshot;
2. redacts password, secret, token, private-key, and credential fields;
3. removes every matching canonical/high-bandwidth/low-bandwidth/SSH alias from
   the active inventory CSV;
4. excludes the asset from collection, rack/network views, health totals, and
   active inventory; and
5. writes an `asset_retire` audit event.

Open **Config > Inventory > Retired Assets** to search the archive. Selecting a row opens a
read-only drawer with Overview, static Topology, Cluster / Groups, Jobs,
archived SEL, BIOS/Hardware, and Retirement provenance. Operational controls
are absent from the retired drawer. Administrators can add legacy equipment
that predates COPS or edit catalog metadata from the Retired Assets table;
those changes do not alter collected telemetry or enable node actions.

## Node not in snapshot

If a clicked node exists in the rack CSV but not in the current snapshot
(powered off, undiscovered, or decommissioned), the drawer shows:

- "NOT IN SNAPSHOT" pill
- Location & Identity section from the rack CSV
- Edit layout and Retire Asset buttons
- Status: "Node not found in current snapshot"

## Related documentation

- [Rack View](rack-view.md) — Clickable rack slots that open the drawer
- [IPMI](ipmi.md) — Power control and drain interlock
- [Slurm](slurm.md) — Drain/resume actions and state parsing
- [GPU](gpu.md) — GPU metric and diagram reference
- [Security](security.md) — Authorization roles and audit logging

## Infographic

![Rack View and Node Drawer](infographics/rack-node-ui.svg)

![Console and Terminal Architecture](infographics/console-flow.svg)

## Drawer open sequence

```mermaid
sequenceDiagram
    participant U as User
    participant B as Browser
    participant S as Shiny Server
    participant C as Cache

    U->>B: Click rack slot
    B->>S: setInputValue("node_click", node)
    S->>C: view_data() — read cache
    C-->>S: Node snapshot
    S->>S: isolate({ current_node, node_data, sel_data })
    S->>B: showModal(uiOutput("node_drawer_live"))
    S->>B: renderUI → cops_node_drawer(snapshot)
    B->>U: Drawer rendered (stable)
    Note over S,B: No re-render on cache poll<br/>Snapshot captured at click time
```

## Power control sequence (with drain interlock)

```mermaid
sequenceDiagram
    participant U as User
    participant S as Shiny Server
    participant G as Exact capability + live interlock
    participant I as IPMI (via OOB)
    participant A as Audit Log

    U->>S: Click "Power OFF"
    S->>G: validate bearer owner + bmc:power
    S->>G: read LIVE; require fresh DRAINED + 0 jobs
    alt Evidence is trusted
        G-->>S: actor/target/evidence-bound confirmation
        U->>S: Confirm
        S->>S: consume confirmation (one shot)
        S->>G: reread LIVE and compare evidence hash
        G-->>S: Authorized immediately before execution
        S->>I: cops_ipmi_power(node, "off", evidence_id)
        I-->>S: Result
        S->>A: Log power_off, node, result
        S-->>U: Action output
    else Evidence missing, stale, changed, or unsafe
        G-->>S: fail closed; no IPMI invocation
        S->>A: Log denial reason
    end
```
