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
- **Location** — rack / RU (or "Not placed")
- **Status pills** — power state, health, Slurm state, SSH status, active job count
- **Edit layout** button (admin) — opens the RU editor modal
- **Retire Asset** button (admin) — archives the final node record and removes
  the asset from active inventory

## Tabs

The current drawer has **Overview**, **History**, **Topology**, **Cluster / Groups**,
**Jobs**, **SEL**, and **Maintenance**. The old per-node **Sensors** and **GPU**
tabs were removed; sensor information is now shown in the **Overview**
(temperatures, fans, power) and **Topology** tab, while GPU details appear
inside **Overview** when a node has GPUs. The **BIOS/Hardware** tab was removed;
identity and hardware fields appear in **Overview** instead.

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

Clicking a **Job ID** opens a modal showing the live job record. The modal shows
Command and Working Directory for users with the `jobs:details` capability, and
an on-demand **Sbatch parameters** section plus the original **Sbatch script**
fetched from `GET /api/v1/slurm/jobs/<jobid>` and `.../script` on the cluster
head exporter.

### SEL

System Event Log — the canonical per-node SEL surface, loaded on demand:

- **Cached data** from the last collection pass is shown initially
- **Source badge** shows which provider served the data — `SOURCE: OOB
  FREEIPMI` for current records (the only lane: `ipmi-sel` over remote
  IPMI 2.0 LAN); historical records keep their original `AGENT` label
- **Refresh SEL** triggers a live `CopsSelService.read(refresh = TRUE)` —
  one explicit OOB `ipmi-sel` read against the verified bound BMC
  endpoint; a successful empty read is `SEL EMPTY`, and a failure is
  reported honestly — there is no agent lane and no fallback
- **Export CSV** button downloads the SEL as a CSV file
- **Clear SEL** button (admin, confirmation-gated) clears through
  `CopsSelService.clear()` — exactly one OOB `ipmi-sel --clear` with
  archive-first evidence preservation.  A clear that
  executed but could not be verified shows
  `CLEAR SENT — VERIFICATION FAILED` with REFRESH SEL — the previous
  events are kept marked `unknown_after_clear`, never replaced by a
  fabricated empty SEL, and no second clear runs automatically

Events table columns: Severity (pill), Time, Sensor, Description.

### BIOS/Hardware

Hardware inventory from DMI and IPMI FRU:

| Section | Content |
|---|---|
| System Identification | Manufacturer, model, serial, UUID, board, board serial, board model, board mfg date |
| Firmware | BMC firmware, BIOS version, BIOS date, kernel, OS release, DCGM availability (GPU nodes) |
| Power Supplies | PSU 1 info, PSU 2 info |

### Maintenance

The operational action tab holds exactly three groups — Slurm
maintenance, Out-of-Band Management, and the SSH shell.  One function,
one surface: SEL lives on the SEL tab / Hardware Issues, and there is no
OS reboot/shutdown section here.

#### Slurm maintenance

- Current Slurm state pill and reason
- Drain reason text input (default: "maintenance")
- **Drain node** button (operator with `node:drain` capability) — posts
  `POST /api/v1/slurm/nodes/<slurm_name>/drain` to the head-node exporter
- **Resume node** button (operator with `node:resume` capability) — posts
  `POST /api/v1/slurm/nodes/<slurm_name>/resume` to the head-node exporter
- Shared browser confirmation overlay before execution (`cops_browser_confirm`,
  warning severity) — it stacks over the drawer without replacing it
- A spinner is shown while the action runs; the UI waits for the exporter's
  response and then confirms the new Slurm state by re-reading the node list
- Action output displayed inline with the confirmed state
- On success the rack view updates the node's Slurm state to the confirmed
  state before the next collection refresh

#### Out-of-Band Management

Status grid: FreeIPMI provider, verified BMC address, vendor, credential
profile/state, OOB reachability, agent state, plus the power state pill
(POWER ON / POWER OFF / BMC UNREACHABLE / POWER STATE UNAVAILABLE) and
the drain safety-interlock indicator.

Consoles — all four types open the same COPS noVNC popup shell with
type-identified titles:

- **OPEN BMC** (`bmc_web`) — the BMC's own web UI rendered in the
  embedded noVNC session (Xvfb + Chromium → `https://<bmc-ip>/` +
  x11vnc + websockify).  Needs a verified endpoint and permission — no
  BMC credential.
- **VNC CONSOLE** (`vnc`) — the BMC's real VNC service through a native
  VNC client (`vncviewer`) on the management host.  The client
  authenticates server-side to `<verified-bmc>:<vnc-port>` using the VNC
  password from the bound BMC credential profile, renders on a dedicated
  Xvfb display, and is exported through x11vnc + websockify to the same
  noVNC popup.  noVNC is only the presentation layer — the VNC password
  never reaches the browser.  Availability requires an explicit
  `vnc{enabled,port,password}` block on the bound profile plus the
  native client and X runtime on the host; otherwise the button is
  disabled with the exact reason (`vnc_not_configured`,
  `vnc_disabled`, `vnc_port_missing`, `vnc_password_missing`,
  `vnc_client_missing`, `credential_missing`, `endpoint_missing`,
  `permission_denied`).  It never silently opens BMC Web instead — OPEN
  BMC already provides that workflow.  `Shift+Insert` or the
  `PASTE TEXT` toolbar button pastes clipboard text as server-side
  keystroke injection (xdotool into the session's Xvfb display) — it
  does not depend on the remote VNC clipboard protocol.
- **SERIAL CONSOLE** (`sol`) — `ipmiconsole -D LAN_2_0` through
  `CopsOobProvider`.

- SOL, SSH, VNC, and BMC Web grants are bound to the current bearer
  session with a one-way session marker and finite TTL.
- Opening SOL never auto-attaches to another operator's pane; the prior node
  SOL payload is stopped before the new grant starts.
- Capture loops recheck the exact interactive capability. Logout, token or
  policy invalidation, and browser-session end revoke grants, terminate helper
  processes, close console windows, and clear selected-node action state.

#### Power control

- `POWER STATE UNAVAILABLE` is shown when the BMC has not reported a power state, rather than implying a reliable "unknown" state
- **Safety interlock** indicator:
  - `DRAINED · POWER CONTROL ENABLED` (green) — only with fresh, successful
    Slurm evidence, explicit completed DRAINED state, and exactly zero active
    jobs
  - `SCHEDULING ACTIVE · POWER CONTROL LOCKED` (red) — for missing, stale,
    malformed, contradictory, draining, active-job, or control-plane evidence
- **STATUS** / **ON** / **OFF** / **RESET** / **CYCLE** — FreeIPMI
  `ipmipower` through `CopsOobProvider`; mutations only enabled when
  the drain interlock is satisfied
- Shared browser confirmation overlay for dashboard power controls (danger
  severity, staged nonce + drain-interlock evidence re-validated server-side);
  the SOL, VNC, and BMC console pop-ups confirm the action directly in the
  console window with a browser `confirm()` before execution
- The action is not considered complete until the BMC reports the new power
  state through a separate `power-stat` call; the progress bar stays open while
  the state is polled
- Action output displayed inline

#### Shell

- **SSH TERMINAL** (`ssh`) — an authenticated interactive SSH grant to
  the resolved node target in the same noVNC popup shell.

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
3. decommissions the canonical asset and removes active placement through the
   registry mutation service, refreshing projection and controlled CSV export;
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

If an active placed asset exists in the registry but not in the current snapshot
(for example, an uncollected node), the drawer shows:

- "NOT IN SNAPSHOT" pill
- Location & Identity section from canonical registry placement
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

![Drawer open sequence](infographics/sequence-drawer-open.svg)

## Power control sequence (with drain interlock)

![Power control sequence (with drain interlock)](infographics/sequence-power-control.svg)
