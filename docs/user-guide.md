# COPS User Guide

> [← Back to README](../README.md)

This guide describes the current COPS interface for viewers, operators, and
administrators. Labels can vary slightly with permissions and available
hardware. COPS intentionally hides actions that the active role cannot use.

![COPS application map](infographics/feature-overview.svg)

## Contents

- [Access and sign-in](#access-and-sign-in)
- [Application navigation](#application-navigation)
- [Working with racks and nodes](#working-with-racks-and-nodes)
- [Clusters, jobs, and hardware issues](#clusters-jobs-and-hardware-issues)
- [Network topology](#network-topology)
- [Reports](#reports)
- [Refreshing and collecting data](#refreshing-and-collecting-data)
- [Notifications](#notifications)
- [Administration](#administration)
- [Safety and evidence](#safety-and-evidence)
- [Troubleshooting](#troubleshooting)

## Access and sign-in

Use the HTTPS address supplied by your COPS administrator. Do not use the
management host's loopback Shiny port directly.

The browser must be able to validate HTTPS for the configured COPS hostname.
COPS does not require a client or device certificate. TLS termination and
certificate handling are provided by the upstream reverse proxy; users do not
install a COPS root CA.

### First-time password setup

1. Select **First-time password setup** from the sign-in page.
2. Enter your Linux username.
3. Open the temporary-password message sent to your institutional address.
4. Sign in with the temporary password before it expires.
5. Choose and confirm a permanent password of at least 15 characters.

If the account is pending administrator approval, COPS records the request and
shows the pending state without disclosing directory details.

### Normal sign-in

Enter your Linux username and COPS password, then select **Sign In**. Failed
attempts are rate-limited and audited. Use **Forgot password? Email temporary
password** to reset the credential. Contact an administrator if the user is disabled,
banned, outside the access policy, or requires manual approval.

### Roles

| Role | Typical access |
|---|---|
| **Viewer** | Read dashboards, topology, node evidence, reports, and documentation |
| **Operator** | Viewer access plus approved maintenance actions such as drain/resume |
| **Admin** | Operator access plus power, inventory/configuration, users, rules, and destructive actions |

All checks are enforced on the server. A hidden or disabled browser control is
not the authorization boundary.

## Application navigation

The top bar includes the COPS logo, collection status, light/dark theme toggle,
and **Logout**. Collection runs in the background on the standard cycles; the
status badge shows SYNC while a cycle is running and a thin progress bar is
pinned to the bottom of the window while a fetch is active.

| Main tab | Use it for |
|---|---|
| **Racks** | Physical layout, node selection, rack exports, and operational modes |
| **Clusters** | Unified Slurm node state, capacity, and running/completing workload inventory |
| **Users & Workloads** | Login-node workload monitoring — active users, processes, trends, policy violations, and workload policy management |
| **Hardware Issues** | Prioritized consolidated infrastructure findings |
| **Network Topology** | Domain/subnet/node flow and network evidence |
| **Reports** | Cached Data Center and Network HTML/PDF reports |
| **Documentation** | Searchable offline knowledge base, operating guides, and technical reference |
| **Config** | Administrative and operational configuration |

Navigation, theme, topology expansion, and mounted visualization state are
preserved across normal snapshot refreshes.

## Working with racks and nodes

### Rack view

The default page renders configured racks at rack-unit scale. A live physical
scorecard summarizes rack and asset counts, RU occupancy, unracked nodes, rack
power and sensor coverage, power state, active job placements, and configured
vertical PDU bays. Every rack has two left and two right zero-U PDU bays; select
a bay to inspect its feed/rating or configure its 30A, 60A, or other validated
rating when authorized.

For a horizontal PDU installed in the equipment rails, create or edit the
inventory asset with type `RACK_PDU` and set its actual RU and height. It then
appears in the central rack column and consumes capacity like other rack-mounted
equipment. Keep type `PDU` for vertical zero-U devices only.

Use:

- **Previous/Next** and **Per page** for large rooms;
- **Find rack or node** to filter the layout;
- the grouped **Operations** views for Scheduler, Health, and Power State;
- the grouped **Facilities** views for Thermal and Power Draw;
- the grouped **Utilization** views for CPU and GPU activity;
- **Color PDF** or **Print PDF** for printable layouts;
- **Add Rack** and **Remove Rack** only when authorized.

Rack placement comes from the registry's `rack_placements` table; the CSV is a controlled export/import artifact. Telemetry does not invent RU
locations. A configured device can remain visible even when it is absent from
the current snapshot.

![Rack and node drawer](infographics/rack-node-ui.svg)

### Opening a node

Select a rack device or a node in Network Topology. The drawer keeps the node
identity fixed while snapshot updates refresh its contents.

| Drawer tab | What it shows |
|---|---|
| **Overview** | Identity, location, reachability, health, utilization, power, temperature, and GPU summary |
| **History** | Live CPU, memory, load, power, thermal, GPU, and job trends; restore-point timeline and historical node preview |
| **Topology** | Interactive chassis and component evidence for CPU, memory, GPU, NIC, fans, PSUs, drives, and PCIe |
| **Cluster / Groups** | Slurm state/flags, reason, partitions, resources, and GRES |
| **Jobs** | Jobs associated with the node |
| **SEL** | BMC System Event Log, refresh/export, archive, and authorized clear |
| **BIOS/Hardware** | DMI/FRU identity, firmware, disks, and PSU details |
| **Maintenance** | Drain/resume, consoles, and guarded power actions |

Component values can be **live**, **derived**, **inferred**, **stale**, or
**unavailable**. Derived capacity is never presented as a live reading.

### Node history and Time Machine

Open **History** in an active node drawer and select a metric and time window.
COPS records a point when a normalized value changes and also records a bounded
heartbeat, so a flat line means “observed unchanged” rather than “polled on
every chart pixel.” The summary states the latest observation age and database
restore-point count.

The restore-point timeline contains compressed, full-fleet COPS observations.
Select a point to preview the current node at that time. Administrators can:

1. Select **Capture Restore Point** to preserve the latest live merged file.
2. Select **Restore COPS Snapshot** and review the full-fleet confirmation.
3. Activate Time Machine. A global amber banner identifies historical mode.
4. Select **Return to Live** in that banner to expose the current collector
   output again.

Time Machine changes only what COPS displays. Live collection, notifications,
jobs, Slurm state, node operating systems, BMCs, power, and firmware continue
unchanged. Do not interpret Time Machine as infrastructure rollback.

The header's **Retire Asset** action is admin-only. It archives the final
inventory and node snapshot, removes the node from active collection, and
requires a reason plus acknowledgement that retirement does not drain, stop,
or power off the server.

### Maintenance actions

Drain/resume, power, and SEL clear actions require confirmation, authorization,
and audit logging. Power actions use a Slurm drain interlock: COPS blocks unsafe
power changes when scheduler state does not satisfy policy. Coordinate with
other operators before stopping an active SOL session or clearing SEL.

Archive SEL before clearing it. Power off/reset and SEL clear are destructive
operations and may not be recoverable through COPS.

## Clusters, jobs, and hardware issues

### Clusters

The combined Clusters workspace coordinates scheduler nodes and active jobs. Its live
scorecard uses the selected cluster and node-state scope to summarize ready, idle,
allocated, attention, and drained nodes alongside CPU, memory, GPU, job-placement,
and active-user utilization.
Use its cluster cards or shared cluster selector to focus both tables on one
scheduler, and use the node-state selector to isolate idle, allocated/mixed, or
attention states. The scorecard and cluster cards update from that shared scope;
they are not separate cached totals.

The node table includes scheduler state and flags, partition, reason, resource
capacity, memory, and GRES when collected. The Active Jobs panel lists workload
placements from the same snapshot and selected cluster. A multi-node job can
therefore appear once for each occupied node. Select a node in either table to
open its drawer. COPS is not a job-submission interface.

### Hardware Issues

This page consolidates findings from reachability, IPMI sensors, SEL, SSH
inventory, GPU telemetry, and scheduler state. A warning can represent missing
or stale evidence rather than a confirmed hardware failure. Open the node
drawer and review provenance before acting.

**Refresh SEL** performs a live read rather than redisplaying the cache.
`CopsSelService` runs one explicit FreeIPMI `ipmi-sel` read over remote
IPMI 2.0 LAN against the verified bound BMC endpoint — audited and
permission-gated (`oob.sel.read`). The agent's `/api/v1/sel` endpoint is
retired (honest `unsupported`): SEL is OOB-only with no agent lane and
no fallback.  The source badge on each record shows `OOB FREEIPMI` for
current data (historical records keep their `AGENT` label); the same
table and the same Hardware Issues feed are used either way.

**Clear All SEL** is an administrator action. COPS first archives the current
evidence, clears reachable logs, re-reads every attempted controller, and only
publishes nodes whose clear was verified. Failed or unreachable nodes retain
their prior evidence and are marked stale. The normal collector subsequently
re-reads the controllers independently; benign `Log area reset/cleared` audit
records are not displayed as hardware faults.

## Network topology

The topology is an expandable flow infographic:



![Network topology flow](infographics/network-topology-flow.svg)

### Expand and inspect

1. Open **Network Topology → Topology**.
2. Select `+` on a subnet to load its group/node branch.
3. Select a node to open the node drawer at **Topology**.
4. Use the node/interface details to continue to interface evidence.
5. Select the subnet body or **Details** to open the subnet drawer/table.

Subnet details include all discovered hosts in a sortable table. Search matches
hostname, IP, MAC, and CIDR. Subnet, node, and class filters emphasize matching
branches without rebuilding the model.

BMC ranges are identified from collected BMC addresses and classified as
BMC/OOB. Private management networks can also appear under Internal/Private;
COPS does not assume every RFC1918 subnet has the same purpose.

### Other network tabs

- **Subnets** — CIDR, family, occupancy, gateways, VLANs, density, and findings.
- **Interfaces** — state, addresses, class, speed/duplex, MTU, driver, bond,
  bridge, VLAN, and errors.
- **Routes** — route and default-gateway evidence.
- **BMC** — out-of-band address evidence.
- **Health / Findings** — duplicate addresses, mixed MTU, unreachable nodes,
  missing routes/BMCs, and interface errors.

Network discovery is read-only. COPS does not change interfaces, routes,
NetworkManager, switches, or BMC network settings.

## Reports

Open **Config → Reports** to use the Report Center (Administration Center →
*Operations & Recovery → Reports*). Old `?tab=Reports` links redirect there.

### Data Center Technical Assessment

Summarizes fleet, rack, and cluster totals; capacity and health distributions;
data quality; and evidence-aware lifecycle screening. Lifecycle results use the
current snapshot and sensitivity checks. Validate them with long-term workload,
warranty, support, energy, and business data before making retirement decisions.

### Network Infrastructure Report

Summarizes network domains and subnets, interface states, routes, BMC
reachability, and prioritized findings. Row-level interface and subnet evidence
remains available in Network Topology.

![Report center](infographics/report-center.svg)

Each report card provides:

- **Open HTML** and **Download HTML**;
- **Open PDF** and **Download PDF**;
- file readiness, size, and latest publication time.

Select **Regenerate Reports** to rebuild both from the latest completed
snapshot. Cached files can be opened or downloaded repeatedly; report creation
does not hold the browser request open.

## Refreshing and collecting data

### Background collection

The collection engine runs on the standard cycles in the background; there are
no manual refresh buttons. Every view renders the latest available snapshot and
is never blocked by a running cycle. While a cycle is active, a thin progress
bar is pinned to the bottom of the window and the snapshot badge shows SYNC.
When a cycle completes, the fresh snapshot replaces the current view and the
bar shows "Collection complete" briefly before disappearing.

### Drain, resume, and power actions

Drain, resume, and power buttons freeze and show a spinner while the action is
in flight. The node's status label switches to the expected new state
immediately (optimistic update) — the UI does not wait for a backend refresh.
When the next snapshot arrives, backend data merges with the optimistic state:
records collected after the action are authoritative, while older records are
ignored so the label cannot flicker back to a stale value. If the action fails,
the pre-action label is silently restored.

### Fetch Data progress

Administrators can also use **Config → Infrastructure → Fetch Data**. The live
panel streams:

1. **Prepare** — inventory, directories, lock, and target planning.
2. **Fleet scan** — bounded HTTP workers collect node evidence from the
   Target Agent API (OS telemetry) over verified HTTPS, alongside the
   management-side FreeIPMI OOB BMC sweep.
   There is no SSH or plaintext-HTTP fallback — unreachable agents are
   reported unavailable.
3. **Scheduler** — configured Slurm head agents are queried over verified HTTPS.
4. **Snapshot** — records are normalized, merged, and published atomically.
5. **Complete** — reports/notifications are updated and the result is finalized.

The panel shows complete, active, remaining, issues, throughput, ETA, active
workers, and a bounded event feed. `349 / 349` means node fan-out finished; the
cycle is not complete until Snapshot and Complete succeed.

### Jobs tab

Open **JOBS** to see a Proxmox-style session task queue for the current browser
session. Every power, drain/resume, and FETCH DATA action becomes a row
with the triggering user, a live status, and an inline progress bar. The
progress bar stays visible until the action has actually finished and the UI has
been updated. Jobs wait for the real state to be confirmed (power state, Slurm
state, or the refreshed snapshot) before completing. Power actions pause briefly
before the first confirmation poll so the chassis has time to shut off or reboot.

Jobs are journaled to a durable SQLite store (`jobs.sqlite` under the COPS
cache directory, WAL mode) so history survives browser and service restarts
and stays consistent when the UI, the refresh daemon, and the API write
concurrently. Legacy `jobs.jsonl` journals are imported automatically on
first open.

For a visual overview of the job lifecycle, see
[Job lifecycle diagram](cops-job-lifecycle.html).

## Notifications

Open **Config → Notifications**. The workspace is lazy-loaded so delivery
history and rule catalogs do not slow unrelated configuration pages.

### Sections

- **Overview** — notification worker, sendmail, incident-policy queue, and rule
  health.
- **Rules → Rule Catalog** — metric and Service Availability incident rules.
- **Rules → Custom Rules** — scoped Bash/Python CSV fan-out.
- **Deliveries** — outbox status, transport, attempts, timestamps, and errors.
- **Settings & Routing** — global enablement, built-in feeds, recipient groups,
  retry policy, and flood caps.

![Notification pipeline](infographics/notification-pipeline.svg)

### Metric rules

1. Select **Create Rule**.
2. Keep **Condition type → Metric Threshold** and choose the metric, operator,
   and threshold.
3. Select scope, then set **Trigger after condition remains true for**.
4. Configure recovery persistence and optional hysteresis.
5. Select notification behavior: trigger-only, trigger and recovery,
   repeat-while-active, escalation, or digest.
6. Choose grouping and an immediate or timed aggregation window.
7. Select missing-data behavior, severity, recipient group, and cooldown.
8. Save, review metric/scope health, then enable the rule.

The name and description are generated from metric, scope, and condition. Each
incident retains one ID across trigger, optional repeats/escalation, and
recovery. Missing telemetry never resolves it. The email contains separate
**Triggered at** and **Recovered at** columns, even when only one node appears.

### Service Availability rules

1. Select **Create Rule**, then **Condition type → Service Availability**.
2. Choose scope before service. Type any part of a systemd unit name in the
   searchable service selector and review the displayed
   `observed / scoped nodes` coverage. **`slurmd.service` (Slurm compute
   daemon)** is pinned first as the recommended compute-node availability
   target, even before a selected scope has catalog coverage.
3. Choose whether the service is expected on the selected scope or only nodes
   where it was previously observed.
4. Configure **Service is not running**, trigger persistence, notification
   behavior, repeat/escalation policy, recovery persistence, and grouping.
5. Save and enable the rule.

In rule detail, **Evaluate Current State** previews current cached evidence
without changing incident state. **Send Synthetic Test** verifies email
rendering/delivery with synthetic failure evidence and never changes a real
service.

Discovery occurs during the full SSH inventory cycle. Enabled service rules
also use one lightweight bounded fanout that queries `systemctl show` and
publishes a watched-service cache for the one-minute notification worker. This
feature is read-only: it cannot start, stop, restart, reload, enable, disable,
mask, or unmask services.

The pinned `slurmd.service` entry does not bypass validation: an enabled rule
still requires at least one observed service in its selected scope. For a mixed
fleet, prefer **Expected on → Nodes where previously observed** unless every
node in the scope is intended to run the Slurm compute daemon.

The node drawer **Services** tab shows the read-only inventory from the latest
full discovery. A powered-off or SSH-unreachable node suppresses its dependent
service checks instead of reporting every service as down. A stale/missing
service observation becomes `UNKNOWN` or follows the rule's explicit
missing-data policy; it never counts as healthy.

### Custom command rules

Custom rules run administrator-authored Bash or Python independently on every
SSH-managed node in the selected scope. Standard output must be CSV.

Example command:

```bash
echo "hello,world"
```

COPS sends one table similar to:

| Hostname | Status | Column 1 | Column 2 | Error |
|---|---|---|---|---|
| node01 | OK | hello | world | |
| node02 | OK | hello | world | |

For named columns, print a header and at least one data row:

```bash
printf 'check,value\nkernel,%s\n' "$(uname -r)"
```

Select a scope, interval, and recipient group. **Test Rule** runs without
changing schedule state; **Send Test Email** uses the real table renderer and
outbox. Transport or script failures remain in the affected host row. One
atomic scheduler claim prevents duplicate workers from running the same due
rule.

Only trusted administrators should be allowed to author custom commands. They
are remote code execution by design.

## Administration

### Config workspaces

| Config tab | Purpose |
|---|---|
| **Inventory** | Registry-backed placement review, editing, validation, and commissioning data |
| **Auth Status** | Identity/mail/authentication state and audit evidence |
| **Security** | HTTPS certificate health, protocol testing, and proxy-boundary status |
| **Users & Access** | Add/invite Linux users, approve/disable access, roles, and extra grants |
| **Notifications** | Rules, routing, worker, outbox, and delivery history |
| **Infrastructure** | IPMI settings, hardware chassis groups, and Fetch Data |
| **Color Scheme** | Global category/metric palettes with live preview |

### Documentation Center

Open the main **Documentation** tab to search the current operating guides without
leaving COPS. Quick-start cards lead to the documentation map, User Guide, and
Feature Reference. The library groups material by operations, infrastructure,
administration, engineering, and project topics.

Selecting a guide renders it inline with source path, intended audience,
estimated reading time, update date, and an **On this page** outline. Links to
other cataloged Markdown files stay inside the reader. Use **Markdown** to
download the source, **Print** for a clean document-only layout, or **Public
link** to open the shareable unauthenticated site.

### Inventory

The inventory defines hostname, rack, RU, height, cluster, high/low bandwidth
names, SSH target, hardware type, BMC address/user, and BMC check state. Validate
overlaps, heights, hostnames, addresses, and required columns before saving.
Because collection can update inventory facts, inspect `git status` before
committing a deployed checkout.

The **Config > Inventory** workspace separates **Active Inventory** and
**Retired Assets**. Active rows retain the existing add, edit, bulk-edit,
validation, filtering, and pagination workflow. The overview cards summarize
record readiness, racks, clusters, and retired assets. Retired rows remain
searchable and open a non-operational copy of the final node drawer, including
the last hardware, topology, scheduler, jobs, SEL, and retirement provenance.

Administrators can use **Add legacy asset** for equipment that was retired
before COPS existed. Select an archived row and use **Edit selected** to correct
identity, aliases, rack/RU, hardware, network-management, or lifecycle fields.
These archive-only changes use atomic writes, preserve the record ID and edit
history, and are rejected if the name or alias belongs to an active inventory
or snapshot asset. Retired aliases remain excluded from future IPMI/SSH
collection even if a stale CSV row is accidentally restored.

### Infrastructure groups

Hardware chassis groups associate a display name, internal group/cluster name,
type, head/access node, and color. They drive collection and UI grouping. Test
SSH and scheduler access before enabling a new group.

### Users and permissions

An application grant never creates a Linux/SSSD account. The identity must
already satisfy site policy. Use the least capable role, record the reason for
changes, and remove extra grants when they are no longer needed.

### HTTPS security

TLS and the server certificate are handled by the upstream reverse proxy. COPS
validates only the trusted reverse-proxy secret (`COPS_PROXY_SECRET_FILE`).
Browser clients do not need an issued certificate or device registration.

### Operational services

Typical services include Shiny, refresh, tunnel, websockify, audit tailer,
notification worker/timer, and weekly report/timer. Use `systemctl`
and the service journals; do not
diagnose a background worker from browser state alone.

## Safety and evidence

- Never place credentials, CA private keys, password verifiers, session stores, live
  inventory, or generated reports in a public repository.
- BMC passwords are read from root-protected files and passed to
  FreeIPMI through a per-execution 0600 `freeipmi.conf` (0700 dir,
  deleted after exec), never command-line arguments or env vars.
- Network discovery and reports do not apply configuration changes.
- Missing, stale, inferred, and derived values are not equivalent to live
  evidence.
- Console sessions are isolated by node/session token and have a finite TTL.
- Privileged actions are authorized and audited on the server.
- Browser access is authorized by Linux identity, a COPS password, role checks, and
  server-side sessions after the HTTPS connection is established.

See [`security.md`](security.md) for the full model.

## Troubleshooting

| Symptom | First checks |
|---|---|
| Login page unavailable | HTTPS server certificate, frontend proxy, tunnel, and Shiny listener |
| Password sign-in fails | Account access/credential state, rate limit, and reset workflow |
| Rack node missing | Inventory row, rack filter/page, merged snapshot, and hostname mapping |
| IPMI unavailable | BMC binding, credential record (agent-provisioned), session limit, and FreeIPMI reachability test |
| SSH unavailable | Power state, SSH target/key, host key, firewall, and sshd |
| Slurm empty | Cluster config, head-node SSH, Slurm CLI, and state file |
| GPU missing | Expected GRES, power/SSH, driver, and `nvidia-smi` output |
| Fetch stuck at Snapshot | Merge/report process, collection lock, disk space, and refresh journal |
| Email not received | Worker heartbeat, outbox status, local sendmail log, recipient cap, and relay delivery |
| Report pending | Full collection completion, reports directory, R Markdown/Pandoc, and report journal |
| Topology branch empty | Search/filter state, subnet expansion, SSH network collection, and browser console |

Detailed procedures are in [`troubleshooting.md`](troubleshooting.md). A deployed
administrator can also run:

```bash
./bin/cops-sanity-check
systemctl is-active cops-hpc-ops-shiny cops-hpc-ops-refresh
journalctl -u cops-hpc-ops-shiny -n 100 --no-pager
journalctl -u cops-hpc-ops-refresh -n 100 --no-pager
```

## Related documentation

- [Documentation Center](documentation-center.md)
- [Feature Reference](feature-reference.md)
- [Architecture](architecture.md)
- [Installation](installation.md)
- [Configuration](configuration.md)
- [Collectors](collectors.md)
- [Network Topology](network-topology.md)
- [Notifications](notifications.md)
- [Reports](reports.md)
- [Security](security.md)
- [Public Release Checklist](public-release-checklist.md)
