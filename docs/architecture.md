# Architecture

> [← Back to README](../README.md)

This guide describes the application boundaries and the **November 25, 2026**
deployment record. The [COPS OS specification](architecture/cops-os-1.0-design.md)
describes the target appliance.

## Runtime and deployment layers

![Current application runtime and appliance boundaries](infographics/cops-current-architecture.svg)

| Layer | Responsibilities | Source |
| --- | --- | --- |
| Access | HTTPS, forwarding, WebSockets, public documentation | Configured gateway/proxy, `deploy/nginx/` |
| Application | Shiny workspaces, RBAC, services, REST API, cached readers | `app.R`, `R/app_sources.R`, `R/app_server.R`, `R/http_api.R` |
| Management edge | Bootstrap/enrollment, package repository, API transport | `bin/cops-api`, `packaging/agent-repo/install.sh` |
| Collection/workers | Agent fan-out, OOB/SNMP, merge, jobs, mail and reports | `bin/`, `R/services/` |
| Durable state | Assets/placement, sessions/access, jobs, workloads, notifications | SQLite stores and controlled artifacts |
| Infrastructure | Target Agents, Slurm heads, BMCs, SNMP devices | Independent providers |
| Appliance host | Proxmox/LXC planning, first boot, storage/network integration | `cops-os/` |

The November 25 check found HA-managed Core CT 100 (`cops-core`) running on
`cops-mgm1`,
with `cops-app.service` listening on a private container address. Host and
container `/opt/COPS` paths are separate trees. Conventional systemd templates
remain available. Ollama, the API, refresh and console services run inside Core.
Confirm the actual service, listener, checkout and proxy
mapping before release. Bare-host loopback Shiny is one configuration pattern,
not a universal topology.

The gateway provides browser access, not a compute collection jump host.
In the current production deployment, the reverse SSH tunnel originates in
Core CT 100 and connects directly to `COPS_FND=192.168.216.44`; it uses the
container's `192.168.212.100` fabric address and no `ProxyJump`. Frontend
loopback forwards reach Shiny/API/Websockify at `192.168.196.100` and the
Proxmox admin UI at `192.168.196.43:8006`. The former host-side tunnel through
`192.168.207.215` is stopped. Agent-edge transition proxies are separate and
remain only for pre-migration agents until they re-pin. Preserve forwarded
scheme, host/path, redirects, cookies and WebSocket upgrades behind a reverse
proxy.

## Evidence providers

Management pulls evidence from registered Target Agent APIs. Enrollment,
heartbeats and optional telemetry push use a separate connection from the agent
to the management edge. The November 25 deployment policy uses a direct fabric
path for that connection. See [Target Agent](target-agent.md#management-edge-connectivity).

| Domain | Transport | Execution location | Failure boundary |
| --- | --- | --- | --- |
| OS and GPU | Target Agent verified HTTPS/mTLS | Managed node: `/proc`, `/sys`, DMI, bounded tools, `nvidia-smi` | Missing trust, route or agent yields unavailable evidence |
| Slurm | Configured head-node agent | Scheduler host: `sinfo`, `squeue`, `sacct`, `scontrol` | Scheduler failure does not erase OS/BMC evidence |
| BMC | FreeIPMI, remote IPMI 2.0 LAN | Management collector to bound BMC | Endpoint/credential/tool failures retain reasons |
| Infrastructure | Read-only SNMP | Management collector to switch/PDU/UPS/environmental device | Invalid readings never become zero |

API-first means native commands run where their data lives. SNMP and OOB
FreeIPMI are independent providers. The agent contains no IPMI. Redfish and
SSH/pdsh telemetry collection are retired. Compatibility `ssh` names identify
the OS payload domain; `ipmi` identifies OOB evidence. Names do not select transport.

`bin/cops-collect-http` resolves registered routes and canonical identity;
`ssh_host` is console-only. Verified HTTPS never downgrades to plaintext or SSH.
Cluster display names and scheduler aliases resolve through cluster configuration.

`bin/cops-oob-collect` and `R/services/oob_collect_service.R` produce BMC data.
Read operations are intersected with `COPS_FREEIPMI_READ_OPS`; a collection sweep
cannot dispatch power mutations. An offline OS may still have fresh OOB readings
when its BMC is reachable. `bin/cops-snmp-poll` uses
`R/services/snmp_service.R` and server-side credentials, separately from the agent.

## Identity, placement and configuration

`asset_id` is canonical identity. Hostname, OS hostname, scheduler name, aliases
and BMC observations are distinct facts; no comp/compt rewrites or name guessing
may bind hardware. Profile vocabulary belongs to `R/profile_registry.R`;
`auto` is a policy, while virtualization is an independent evidence pipeline.

`rack_placements` joined to `assets` owns placement. `inventory_rows` is a read
projection; mirrored placement fields are caches. Writes enter
`cops_inventory_mutate()` or its targeted single-asset entry, validate RU overlap,
commit placement/history with a `csv_sync_events` outbox entry, refresh the read
model and export `hostname,KH,RU,H` atomically. Failed exports remain retryable
without undoing or misreporting the database commit.

Operator BMC assignment (`bmc_ip_assigned`) is separate from diagnostic
`agent_bmc_ip`. Executable OOB endpoints resolve assigned address, inventory
binding or operator map, never diagnostic agent metadata.
See [Canonical Inventory](inventory-canonical.md).

`R/site.R` resolves defaults, site YAML and registered environment overrides.
Accessors resolve paths and advertised endpoints; wildcard binds are not client
URLs. Authorization and runtime session stores are separately configured.
Fixtures must isolate both.

## Collection, publication and consumers

Leases identify worker PID/start time, run, scope and heartbeat. Interactive and
scheduled collection differ in progress presentation, with the same source-quality
rules. Each generation carries current success/failure evidence; last-good
readings cannot masquerade as fresh.

`cops_merge_collection()` publishes per-node records, `merged/all.json` and the
semantic generation marker. Shiny, topology, Hardware Issues, reports and
notifications consume normalized evidence. Render functions do not launch raw
infrastructure collection. Explicit refresh, lazy details and long actions use
bounded service/background paths. See [Data Flow](data-flow.md).

## Operations and trust boundaries

![Sensitive actions from request to audited result](infographics/architecture-action-flow.svg)
The browser cannot supply arbitrary credentials or executable BMC targets.
Historical Time Machine evidence cannot authorize live actions.

Power and SEL use management OOB services. `CopsSelService` archives before
authorized clear and distinguishes executed, verified and unverified outcomes.
Agent hardware-power and SEL-clear endpoints are retired. Slurm drain/resume
uses authenticated head-node API actions; resume issues `State=UNDRAIN`.
Finished jobs stay terminal; new attempts require new requests.

Interactive SSH, SOL, BMC Web and native VNC are distinct console types.
BMC Web requires endpoint and permission; VNC additionally requires explicit
VNC configuration and server-side secrets. noVNC presents the session, not the
BMC password. See [Node Viewer](node-viewer.md) and [Security](security.md).

## COPS OS implementation boundary

Preferred allocation: CT 100 Core, 110 Database, 120 Telemetry, 130 Workers,
optional 140 AI and 150 Gateway. The planner emits allocation intent; it does not
reserve resources or enforce firewalls. The installed first-boot converger is a
separate state-changing host tool. Its container-running `READY` does not prove
application setup, database isolation or HA.

The durable callback controller is another implementation: its journal records
confirmed steps and refuses unsafe replay after interruption. Its state must not
be confused with the converger's state or the setup wizard's readiness.

The inventory domain service and Core-side client demonstrate typed reads/saves,
authorization and schema checks. Existing Shiny, edge and workers still open
local SQLite stores. Setting `data_service_url` or starting CT 110 does not
isolate all databases. Active SQLite WAL files must not be shared between
containers or over network storage.

Lab provisioning and recorded CT 100 deployment do not establish a completed
offline ISO, full service migration, backup/recovery certification or production HA.

## Further reading

- [COPS OS & Deployment](deployment-architecture.md)
- [Target Architecture](architecture/target-architecture.md)
- [Database Isolation](architecture/database-isolation.md)
- [Data Acquisition & Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [Installation](installation.md)
- [Development](development.md)
