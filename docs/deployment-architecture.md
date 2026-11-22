# COPS OS & Deployment

> [← Architecture](architecture.md)

Reconciled **2026-11-10**. COPS the operations application and COPS OS the
Proxmox-based appliance have different implementation and release boundaries.

## Current deployment record

The latest repository handover records the application on a Proxmox host inside
LXC **CT 100, `cops-core`**, served by **`cops-app.service`** on a private
container address. The container's `/opt/COPS` is the application tree; the host
checkout is separate. Editing development source alone does not publish to the
container or public URL. These are handover facts, not newly observed service
health or an HA claim.

`deploy/systemd/` also provides conventional Shiny, edge, refresh, worker,
tunnel and console units. Establish the site mapping before release; do not
restart guessed services or assume host loopback. Deployment and service changes
require separate operator authorization.

## Service allocation

| Preferred CT | Role | Intended ownership | Current boundary |
| --- | --- | --- | --- |
| 100 | Core | UI, APIs, application configuration | Recorded application runtime; local database consumers remain |
| 110 | Database → **DR replica** | Off-CT verified-backup copy | **Consolidated (2026-11-22):** production stays all-in-one on CT 100 — CT-level availability comes from the shared NFS rootfs + HA migration. `data_service_url` stays empty. CT 110's inventory-domain service remains deployed and TLS-verified (`cops-database-domain` + `cops-database-tls`) as a ready boundary, and the CT additionally receives mirrored `rollback_ready` backups via `bin/cops-backup-mirror` + `cops-hpc-ops-backup.timer`. |
| ~~120~~ | ~~Telemetry~~ | — | **Removed 2026-11-22** — empty provisioning destroyed under consolidation |
| ~~130~~ | ~~Workers~~ | — | **Removed 2026-11-22** — empty provisioning destroyed under consolidation |
| ~~140~~ | — | — | Never provisioned; stale HA entry + orphan disk cleaned 2026-11-22 |
| ~~150~~ | ~~Gateway~~ | — | **Removed 2026-11-22** — empty provisioning destroyed under consolidation (stock nginx only) |
| 160 | Mr. Kelvin AI | Private inference, models/cache/index | **Live** — `cops-ollama.service` active, listening on `192.168.212.160:11434` (labfab) |
| — | Tunnel | Reverse SSH tunnel to the frontend (live role) | Host-level `ssh -NT` on mgm3 forwarding app/edge/noVNC/`/admin` — outside CT numbering, independent of stack affinity |

IDs are preferences and may move to avoid occupied VM/CT IDs. Core remains
usable with AI disabled.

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
| `R/data_service_client.R` | Typed remote client; `cops_inventory_*_routed` dispatch seam used by app callsites | Session + daemon callsites wired but **`data_service_url` stays empty** — consolidation decision (2026-11-22) keeps all registry writes local to CT 100; the boundary remains deployed for future use |
| `bin/cops-backup-mirror` + `deploy/systemd/cops-hpc-ops-backup.{service,timer}` | Daily verified backup + off-CT DR mirror to CT 110 (`rollback_ready` artifacts only, tar-over-ssh, keep=7) | Live enable pending — dr ssh key + unit install on CT 100 |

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
