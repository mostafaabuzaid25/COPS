# Feature Reference

> [← Back to README](../README.md)

This reference maps the current COPS interface to its implementation and data
sources. Features are available only when their required collector, package,
service, hardware capability, and user permission are present.

## Primary navigation

| Area | Current capabilities | Primary data |
|---|---|---|
| **Racks** | Physical-capacity and live-power scorecard, grouped operations/facilities/utilization views, rack/RU layout, coordinated search/pagination, rack administration, color/print PDF export, node drawer | Rack CSV + merged snapshot |
| **Clusters** | Shared cluster/state filters, scheduler cards, Slurm node capacity, partitions, allocation, reasons, GRES, and active-job placements | Slurm collector |
| **Hardware Issues** | Consolidated health, sensor, SEL, reachability, and hardware findings | IPMI + SSH + Slurm |
| **Network Topology** | Domain → subnet → node flow, lazy expansion, search, filters, subnet details, interface/routes/BMC tables and health | OS network discovery + BMC + inventory |
| **Reports** | Cached Data Center and Network reports, HTML/PDF open/download, explicit regeneration | Latest completed merged snapshot |
| **Documentation** | Searchable categorized guides, inline Markdown, diagrams, contents, print, and download | Curated repository Markdown |
| **Config** | Unified workspaces for active inventory (canonical row Add/Edit/Delete with diff-preview confirm, live-identity read-only fields, optimistic-concurrency checks, and per-row audit history), live-agent placement (BMC-IP binding + Assign-to-Rack commissioning), batch profile assignment, editable/legacy retired assets, authentication, HTTPS security, users/permissions, notifications, infrastructure groups, and colors | Configuration + agent registry + retired archive + auth/notification stores |

## Node drawer

| Tab | Purpose |
|---|---|
| **Overview** | Identity, reachability, health, power, utilization, temperatures, firmware, OS, kernel, and summary telemetry |
| **History** | Live node telemetry trends, historical node preview, bounded full-fleet restore points, and COPS Time Machine controls |
| **Topology** | Chassis-oriented CPU, DIMM, GPU, NIC, fan, PSU, drive, and PCIe visualization with evidence labels |
| **Cluster / Groups** | Slurm state, flags, resources, partitions, GRES, and node reason |
| **Jobs** | Jobs associated with the selected node; clicking a job opens the job detail modal |
| **SEL** | BMC System Event Log review, export, refresh, archive, and authorized clear |
| **Maintenance** | Drain/resume, OOB consoles (BMC Web, VNC, Serial), SSH shell, and guarded OOB power actions |

The **Retire Asset** action is an administrator control in the drawer header,
not a tab. It archives the final node record and removes the asset from active
inventory. Retired records are viewable in **Config > Inventory > Retired Assets**.

The active drawer header includes an administrator-only **Retire Asset**
action. Retirement archives the final normalized node record, removes its
inventory row, excludes all known aliases from collection, and exposes the
record through **Config > Inventory > Retired Assets** without operational controls.

The History tab stores changed node metrics plus a five-minute heartbeat in a
SQLite history database. Full merged observations are compressed on a bounded
schedule. Activating Time Machine mounts one historical observation as the
global COPS display source; it does not change the live collector file, nodes,
Slurm, BMC power, firmware, or jobs. A global banner remains visible until an
administrator selects **Return to Live**. COPS captures the current live
observation as a rollback point before every activation.

## Collection and data model

COPS runs IPMI, SSH, and Slurm as independent collectors. They write
per-source records and state files. The merge step publishes a normalized,
atomic snapshot; the Shiny interface reads that snapshot and does not perform
remote collection while rendering.

The **Fetch Data** workspace streams five phases—Prepare, Fleet scan,
Scheduler, Snapshot, Complete—with fleet progress, active workers, issue count,
throughput, estimated time, and a bounded live event feed.

## Network discovery

The primary topology is an infographic flow, not a filesystem tree:

![Network topology flow](infographics/network-topology-flow.svg)

Subnet branches load nodes only when expanded. Selecting a node opens the node
drawer at Topology; selecting an interface from its details leads to the
interface view. BMC ranges are classified as BMC/OOB and private management
ranges are grouped under Internal/Private according to collected evidence.

## Notifications

COPS is email-only and submits through the host's existing `sendmail`
interface. It provides:

- built-in feeds for severity, recovery, SEL, Slurm, hardware, collection,
  maintenance, power, security, and audit events;
- metric rules with generated names, persistence, scope, batching, recovery,
  hysteresis, recipient routing, and flood protection;
- custom command rules that execute one Bash/Python script per scoped SSH node,
  normalize each node's CSV, and send one combined table;
- a durable SQLite outbox with retries, idempotency, delivery history, and
  per-recipient caps;
- branded responsive HTML with a plain-text fallback.

## Reports

The Report Center — **Config → Reports** (Administration Center →
*Operations & Recovery → Reports*) — publishes two cached products after full
collection:

- **Data Center Technical Assessment** — fleet/rack/cluster totals, capacity,
  health, evidence quality, and a conservative snapshot-based lifecycle screen.
- **Network Infrastructure Report** — network-domain/subnet summaries,
  interface states, routes, BMC reachability, and prioritized findings.

Reports summarize large registers; row-level evidence remains in application
tables and CSV/JSON exports. Lifecycle classifications are screening signals,
not automatic retirement decisions.

## Identity and security

- Linux/SSSD identity eligibility with application access state.
- Email-assisted temporary-password setup/reset with mandatory password change.
- Viewer, operator, and admin capabilities enforced on the server.
- Session expiry, rate limiting, maintenance modes, and audit events.
- Session expiry, rate limiting, maintenance modes, and audit events.
- TLS is provided by the upstream reverse proxy; COPS does not manage
  certificates or chain validation.
- Loopback-only Shiny and console upstreams behind the frontend
  reverse proxy/tunnel.

## Operational tooling

The repository includes CLIs for collection, refresh, report prewarming,
notifications, audit tailing, inventory validation, rack PDFs, SEL,
consoles, authentication modes, tunnels, and sanity checks. Deployable systemd
units are under `deploy/systemd/`.

## Documentation Center

The main **Documentation** tab is a theme-aware, offline reader backed by the
repository Markdown files. It provides categorized navigation, keyword search,
quick starts, document metadata, an inline table of contents, cross-document
navigation, diagrams, Markdown download, and document-only printing. The
browser can retrieve published infographic assets but cannot request arbitrary
repository files.

## Deliberate limits

- COPS does not reconfigure switches, host interfaces, routes, or BMC network
  settings.
- Report lifecycle analysis uses current snapshot evidence; validate decisions
  with longitudinal utilization, warranty, support, energy, and workload data.
- Hardware visibility ends at the OS boundary: a powered-off host's agent
  is unreachable, so its hardware reports `agent_offline` /
  `oob_not_configured`. The explicit OOB control plane
  (`CopsOobProvider`/LANplus) can still offer power control and SOL for
  such hosts, and `CopsSelService` may serve the SEL over LANplus as its
  audited fallback — operator-initiated only; it never restores
  telemetry.
- Rack placement is operator-maintained rather than auto-discovered.
- Local `sendmail` acceptance does not prove final remote delivery.
