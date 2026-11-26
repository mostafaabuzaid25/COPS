# COPS OS & Deployment

> [← Architecture](architecture.md)

## Current production deployment

A read-only check on **November 25, 2026 (9:22 p.m. ET)** found **Core
CT 100** running on `cops-mgm1` as a Proxmox HA resource in state `started`.
Both members of the two-node cluster were present and the cluster was quorate.
Placement can change during migration.

![Current Core deployment and evidence paths](infographics/cops-current-architecture.svg)

| Component | Observed production state |
| --- | --- |
| Web application and management edge | `cops-app.service` and `cops-api.service` running in Core |
| Collection and console access | `cops-refresh.service` and `cops-websockify.service` running in Core |
| Inventory and durable state | Core uses local SQLite. The remote inventory service URL is unset. |
| Mr. Kelvin inference | `cops-ollama.service` running in Core |
| Notifications | Minute timer active. The most recent worker run exited successfully. |
| Backups | Daily backup timer active. Off-container replication and restore were outside this check. |

CT 100 was the only COPS service container listed in the cluster inventory.
The earlier CT 110 database/DR and CT 160 inference placements are historical.
See the [target appliance design](architecture/cops-os-1.0-design.md) for the
separate service roles and [Target Agent](target-agent.md#management-edge-connectivity)
for direct fabric connectivity.

## Tooling and readiness meanings

| Tool | Implemented behavior | Limit |
| --- | --- | --- |
| `cops-os/containers/plan.py` | Validated `allocation-intent`, `deployed: false` | Does not create containers, reserve IDs or enforce policy |
| `cops-os/firstboot/orchestrator.py` | Callback-driven transitions, locking, durable journal, interruption reconciliation | Real provisioning requires supplied callbacks |
| `cops-os/firstboot/cops-firstboot.py` | Host `pct` creation/start and convergence state | Does not prove service APIs, database isolation or HA |
| `cops-os/installer/build-firstboot-hook.sh` | Installer first-boot integration | Not proof of signed offline release media |
| `cops-os/integration/proxmox/adapter.py` | Typed authorized read library, bounded verified HTTPS, audit | Not a wired privileged Proxmox UI |
| `cops-os/database/run.R` and `core-cli.R` | Inventory owner service and separate client with schema/session checks | Not migration of Core, edge, auth, workers and CLIs |
| `cops-os/database/tls_proxy.py` | TLS termination in front of the loopback domain service | Transport only — service token + session checks stay in `domain_service.R` |
| `R/data_service_client.R` | Typed remote client; `cops_inventory_*_routed` dispatch seam used by app callsites | Session + daemon callsites wired but **`data_service_url` stays empty** in the current deployment, so registry writes stay local to CT 100 |
| `bin/cops-backup-mirror` + `deploy/systemd/cops-hpc-ops-backup.{service,timer}` | Daily backup scheduling and optional off-container replication of verified artifacts | Timer active in Core. Check backup completion, mirror destination and restore independently. |

The converger reports `AWAITING_TEMPLATE` without a cached Debian template,
and `READY` when mandatory containers run. That is not the setup wizard's
`READY` or verified application readiness. Existing containers are started
without being reconfigured or recreated. Provisioning is not a read-only test.

## Network and storage boundaries

Application, backend and optional AI networks are explicit allocation inputs.
A bridge or default-deny plan does not establish enforced isolation.
Gateway-to-Core routing must preserve forwarded headers, cookies, redirects,
subpaths and Shiny WebSockets. Agent/BMC/SNMP reachability is separate from
browser access.

Persistent data must survive rootfs replacement. The converger accepts a
configured `volume_root`; its default is host-local `/var/lib/cops-volumes`.
A shared path alone proves neither database fencing nor safe failover.
Never share active SQLite WAL files across containers or network mounts.
Until domain conversion is complete, preserve local-store boundaries and use
supported online backups.

## Release status and verification

Repository records describe upstream installer boot, lab container provisioning,
Core-through-Gateway and inventory-domain image proofs. Complete offline media,
binary dependency closure, database isolation, replacement-container recovery
and HA acceptance remain distinct release gates.
[Development Verification](architecture/development-verification.md) is dated
historical evidence; this documentation refresh does not rerun those host tests.

Verify source on `main` with temporary configuration, databases, inventory
artifacts, caches, audit paths and injected providers. No live-node or canary
stage is required. Publication requires separately authorized deployment and
read-only observation of served revision, assets, authentication and WebSockets.

## Further reading

- [Target Architecture](architecture/target-architecture.md)
- [COPS OS Product Specification](architecture/cops-os-1.0-design.md)
- [Database Isolation](architecture/database-isolation.md)
- [AI Service Design](architecture/ai-service.md)
- [Installation](installation.md)
- [Development](development.md)
