# Data Flow

> [← Back to README](../README.md)

This guide follows current identity, evidence and actions through the application.
See [Architecture](architecture.md) for deployment boundaries and
[Data Acquisition](data-acquisition.md) for individual commands.

## Authority before collection

`asset_id` identifies the physical asset. Registry assets, registered routes,
profile vocabulary and `rack_placements` supply identity and placement.
`cops_read_inventory()` exposes the registry-backed inventory read model; it
does not make a CSV the runtime authority.

`inventory_rows` is a projection. `racks.csv` exports commissioned placements
as exactly `hostname,KH,RU,H`. Credentials and profile fields do not belong in
that artifact. Unplaced live agents remain visible without inventing rack/RU.
Missing BMC configuration does not exclude an otherwise eligible OS agent.

## Independent evidence lanes

![Independent evidence sources and normalized consumers](infographics/data-flow.svg)

| Lane | Producer | Transport | Consumer boundary |
| --- | --- | --- | --- |
| OS/GPU | Target Agent on managed node | Verified HTTPS/mTLS | Compatibility OS source plus structured APIs |
| Slurm | Target Agent on configured cluster head | Verified HTTPS/mTLS | Scheduler records keyed to configured cluster identities/aliases |
| BMC | Management-side FreeIPMI collector | Remote IPMI 2.0 LAN | Bound endpoint and credential, normalized OOB evidence |
| Infrastructure | Management-side SNMP poller | Read-only SNMP | Profile-based device snapshots with quality metadata |

The agent resolves local OS facts and bounded tools; it runs no IPMI.
OS failure does not erase BMC evidence; BMC failure does not erase scheduler
or OS evidence. A powered-off host can still have fresh OOB readings.

## Resolve and fetch

`cops_collect_nodes()` builds agent targets from registry routes/verified aliases
and canonical identity. It does not use `ssh_host`, fabric-name rewrites or
prefix guessing. Pending enrollment, unresolved identity, missing CA or missing
management client identity fail closed before a request. TLS failure never
selects plaintext or SSH.

The Slurm agent runs native scheduler commands on the configured head.
`cops_cluster_internal()` resolves configured display names and aliases;
`cops_cluster_exporter()` selects the corresponding endpoint.

The OOB collector resolves executable endpoints from operator assignment,
inventory binding or operator map, not diagnostic `agent_bmc_ip`. Credential
material is placed in private execution files, not argv or snapshots. Its
allowlist contains read operations only. SNMP uses independent credential
references and cannot perform SET operations.

## Normalize, merge and publish

Workers stage current-generation results and failures. Leases carry run, PID,
start time, scope and heartbeat so stale lock directories do not prove work.
Interactive and scheduled work retain their distinct progress presentation.

`cops_merge_collection()` publishes:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
collection/merged/generation.json
```

The generation marker is written last. Each source retains collection time,
status, quality and provenance. Partial generations and missing workers remain
explicit; last-known readings cannot become fresh success or fabricated zero.

Compatibility `ssh` fields mean agent OS evidence, and `ipmi` means OOB BMC
evidence. Historical labels do not select collection transport.

## Snapshot to application

Shiny loads the published generation. Racks, node drawers, Clusters,
Hardware Issues, topology, reports and notifications read normalized evidence.
Render functions do not perform raw infrastructure collection. Explicit refresh
and lazy detail requests use their service paths and bounded background work.

Reports are cached under **Config → Reports** and describe their source snapshot.
Workload monitoring maintains its own bounded sample/finding store; current scope
and deduplicated latest samples feed both its UI and REST readers.
Virtualization evidence independently feeds VMs; physical profile is not a
virtualization selector. Mr. Kelvin receives capability-filtered context through
the configured AI provider, not unrestricted database or host access.

Time Machine changes the display source. Historical evidence cannot authorize
live mutations or satisfy current safety interlocks.

## User intent to durable result

A mutation follows control → Shiny/API input → fresh server authorization and
validation → nonce-bound confirmation where required → service/provider →
durable job/audit → result → UI refresh. Failure and terminal states stay explicit.
New requests, not silent retries of finished jobs, represent new work.

Placement writes go through the canonical mutation service or its targeted entry:
lock → validate expected values/identity/RU spans → transaction updating
`rack_placements` and history plus `csv_sync_events` → projection refresh →
atomic CSV export. A failed export leaves the database commit intact and its
outbox event retryable. Reloaded readers consume database truth.
See [Canonical Inventory](inventory-canonical.md).

Power/SEL are management-side OOB controls; Slurm actions are authenticated
head-node API requests. Interactive SSH and consoles are separate operator
workflows, not alternate telemetry lanes.

## Container boundary and verification

The recorded Core LXC deployment does not change data authority. Existing Core,
edge, workers and CLIs still use local SQLite connections; the typed inventory
service/client is an integration proof. Do not infer database isolation from
`data_service_url`, CT IDs or shared mounts. See
[COPS OS & Deployment](deployment-architecture.md).

Verify these chains using isolated main-checkout fixtures: producer → store →
API/read model → actual browser → reload/export. Never use live fleet collection
or infrastructure mutations as a software verification gate.
