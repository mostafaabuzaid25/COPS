# COPS

**Cluster Operations Platform & Services** — an API-first operations application
for physical servers, GPUs, Slurm clusters, virtual machines and facility
infrastructure. Inventory, telemetry, guarded actions, workload policies, reports
and Mr. Kelvin assistance share one authorization and evidence model.

## Current architecture

The application and the COPS OS appliance are related layers of this repository.
The application runs today; the complete appliance release remains in development.
This overview was reconciled with source and the deployment handover on
**2026-11-10**. Recorded deployment details are observations, not a new live audit.

![COPS application and appliance boundaries](docs/infographics/cops-current-architecture.svg)

| Layer | Current implementation | Boundary |
| --- | --- | --- |
| Browser access | HTTPS proxy/gateway, Shiny WebSockets, authenticated application and curated public docs | Preserve the configured application path |
| Application | R/Shiny, services, internal REST API and Python management edge | Published snapshot readers; background jobs for long operations |
| Durable state | SQLite registries, authorization/runtime stores, jobs, workloads, notifications and configuration | Existing application consumers still open local stores |
| Collection | Verified HTTPS/mTLS Target Agent, management-side FreeIPMI and read-only SNMP | Independent source status, timestamps and provenance |
| COPS OS | Proxmox/LXC planner, first-boot tooling, integration libraries and lab provisioning | Container existence does not establish full isolation, release readiness or HA |

The latest deployment handover records a **Proxmox host with COPS Core in LXC
CT 100**, running `cops-app.service` on a private application address. The host
checkout and the container's `/opt/COPS` are separate deployment locations.
Older `deploy/systemd/` units remain available for conventional installations;
their service names and loopback bindings must not be assumed for every site.

The COPS OS allocation proposes Core 100, Database 110, Telemetry 120,
Workers 130, optional AI 140 and Gateway 150. These are preferred IDs, not a
discovery result. Full database separation is unfinished: the inventory domain
service proves a typed boundary, not a replacement for all direct SQLite
consumers. No production HA or completed COPS OS release is claimed.
See [Architecture](docs/architecture.md) and
[COPS OS & Deployment](docs/deployment-architecture.md).

## Workspaces

| Workspace | Purpose |
| --- | --- |
| Racks | Registry-backed rack/RU placement, utilization, power/thermal evidence, PDU rails, node drawers and PDF export |
| VMs | Virtualization evidence and VM details, independent of physical profile |
| Clusters | Slurm resources, partitions, jobs, users and authorized scheduler operations |
| Users & Workloads | Protected-node activity, findings, policies, warnings and reputation |
| Hardware Issues | Consolidated hardware/SEL evidence, severity and affected assets |
| Network Topology | Interfaces, routes, subnets, LLDP and infrastructure evidence |
| Jobs | Operational requests, progress, results and failure reasons |
| Documentation | Searchable guides, diagrams, Markdown download and print |
| Config | Inventory, agents, access, collection, communications, appearance, backups, Time Machine, AI and Reports |

Reports live **inside Config**. Capabilities depend on server-side permissions and
current evidence.

## Collection and operations

| Source | Transport and execution | Availability |
| --- | --- | --- |
| OS, CPU, memory, network, GPU, services, processes | Target Agent (`cops-agent`), verified HTTPS/mTLS; local `/proc`, `/sys`, DMI and bounded tools | Agent failures remain explicit; no SSH fallback |
| Slurm | Configured head-node agent; local `sinfo`, `squeue`, `sacct`, `scontrol` | Cluster aliases resolve through configuration; names are never guessed |
| BMC sensors, SEL, FRU, chassis and power | Management-side GNU FreeIPMI over remote IPMI 2.0 LAN to a bound BMC | Can remain available while the OS is off; requires endpoint and credentials |
| Switches, PDUs, UPSs and environmental devices | Management-side SNMP with vendor profiles and credential references | Read-only polling; invalid/missing readings remain unavailable |

The agent runs **no IPMI**. Redfish and SSH/pdsh telemetry collection are retired.
Interactive SSH, SOL, BMC Web and native VNC are explicit console workflows.
Collection never silently installs, restarts or repairs agents.
The [command matrix](docs/data-acquisition.md) describes execution locations.

Power and SEL controls use the management OOB service, not retired agent
hardware-power/SEL-clear endpoints. Sensitive actions re-check authorization,
use the shared confirmation overlay, and record Jobs/audit outcomes. Historical
Time Machine evidence cannot authorize live actions. Verification mocks
power, reboot, shutdown and other destructive operations.

## Identity and durable state

`asset_id` is canonical physical identity. `rack_placements` joined to `assets`
owns placement; `inventory_rows` is a projection. `racks.csv` is an atomic,
controlled import/export artifact with exactly `hostname,KH,RU,H`, not a runtime
database. Placement writes validate overlap and enqueue a durable CSV-sync event
in the same transaction. BMC assignment is operator-owned; agent-reported BMC
metadata cannot select an executable endpoint.

Profile normalization and colors come from the profile registry. `auto` is a
mode, and virtualization evidence is independent of profile. See
[Canonical Inventory](docs/inventory-canonical.md) and
[Configuration](docs/configuration.md).

## Security and configuration

`R/site.R` is the runtime configuration boundary: built-in defaults, site YAML,
then registered `COPS_*` overrides. Use configured endpoint/path accessors.
Sessions, access state, capabilities and auth mode are checked on the server.
BMC/SNMP secrets stay in server-side stores and private execution files, never
browser payloads or command arguments. Agent transport fails closed without trust.

The public `/documentation/` site publishes only the curated catalog, excluding
configuration, databases, runtime reports and arbitrary source paths.
See [Security](docs/security.md) and [Authentication](docs/auth.md).

## Start here

| Goal | Guide |
| --- | --- |
| Navigate the complete library | [Documentation Center](docs/documentation-center.md) |
| Operate the application | [User Guide](docs/user-guide.md), [Feature Reference](docs/feature-reference.md) |
| Understand services and deployment | [Architecture](docs/architecture.md), [COPS OS & Deployment](docs/deployment-architecture.md) |
| Follow evidence to the UI | [Collectors](docs/collectors.md), [Data Flow](docs/data-flow.md) |
| Install or enroll | [Installation](docs/installation.md), [Target Agent](docs/target-agent.md) |
| Configure or diagnose | [Configuration](docs/configuration.md), [Troubleshooting](docs/troubleshooting.md) |
| Review appliance goals and limits | [Target Architecture](docs/architecture/target-architecture.md), [COPS OS Development](cops-os/README.md) |
| Contribute and verify | [Development](docs/development.md), [Contributing](CONTRIBUTING.md), [Changelog](CHANGELOG.md) |

## Development and verification

Work in the primary checkout on `main`; read `RULE.md`, `AGENTS.md` and
`HANDOVER.md` first. Restore dependencies from `renv.lock` according to site
policy. Source verification requires no live infrastructure.

```bash
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-http-api.R
./bin/cops-ui-verify
./bin/cops-sanity-check
```

The browser harness isolates configuration, databases, caches and audit state.
See [Development](docs/development.md) for test selection and COPS OS checks.
Never point fixtures at production credentials or storage. Deployment and
real-node changes require separate authorization. No automatic git commit/push
is part of development.

## Status and limits

COPS remains development software. Tests prove only their recorded scope.
Proxmox/LXC lab evidence is distinct from a verified offline COPS OS ISO, full
data-service migration, recoverable multi-host deployment or HA certification.
Reports do not authorize hardware retirement. Mail acceptance does not prove
inbox delivery. Historical reviews keep their dates and do not override source.
