# COPS OS database isolation assessment

Status: source audit, 2026-11-05; updated 2026-11-22. **Decision
(2026-11-22): consolidated** — production stays all-in-one on CT 100.
CT-level availability is already provided by the shared NFS rootfs +
HA migration; the split was judged to add partial-failure modes and
cross-CT PKI/identity cost without enough isolation payoff for this
deployment size.  `data_service_url` stays empty; all registry writers
remain local.  The dedicated Database LXC service is still **deployed
and verified** on CT 110 (`cops-database-domain` + `cops-database-tls`;
typed ops `inventory.row.read/save/remove` +
`inventory.live.dirty/sync/maintenance` exercised over TLS; session and
daemon credential tiers both verified) and remains a ready boundary if
isolation requirements change.  CT 110's live role is the off-CT DR
replica: `bin/cops-backup-mirror` + `cops-hpc-ops-backup.timer` ship
`rollback_ready` verified backups into copsdata-owned
`/var/lib/cops-data/backups`.  Complete Core-to-database integration is
**NOT DONE** and is no longer on the critical path: the Python
`bin/cops-api` heartbeat hot path, retirement workflow, CLIs and all
remaining registry readers still open the store directly — acceptable
under the consolidated model since nothing consumes remote mode.

## Current engine and consumers

The existing engine is SQLite, used through RSQLite/DBI and Python sqlite3. There is no existing network database server to relocate unchanged. The durable state is distributed among multiple stores:

| Store | Source and connection boundary | Principal consumers |
| --- | --- | --- |
| Asset registry, identities, placements, inventory projection | `R/identity/identity_registry.R`, `cops_registry_db()` | Inventory mutations/CSV export, discovery, agent service/updater, read models, node APIs, rack configuration, lifecycle |
| Authorization and credentials | `R/auth_storage.R`, `cops_auth_db()` | Access policy, password/enrollment, permissions, audit, CAS and HTTP authentication |
| Sessions and login limits | `R/auth_storage.R`, `cops_auth_runtime_db()` | Sessions, CAS transfers/tickets, request authentication, rate limits |
| Durable jobs and events | `R/job_store.R`, `cops_job_db()` | Job engine/handlers, event streaming, agent update flow, public job APIs |
| Notification events/outbox/attempts | `R/notification_store.R`, `cops_notify_db()` | Rule engine, notification execution/digests, delivery, user notices |
| Workload samples and findings | `R/workload_store.R`, `cops_workload_db()` | Workload evaluator, service, UI and REST readers/actions |
| User identity, reputation and notices | `R/user_store.R`, `cops_users_db()` | Directory identity, warning workflows, user services |
| Snapshot history and additional reputation state | `R/snapshot_history.R`, `R/reputation.R` | History/Time Machine and reputation workflows |

`bin/cops-api` independently opens registry, authorization, runtime-session and jobs SQLite files; it includes write paths. `R/agent_ui.R`, `R/setup_wizard.R` and `R/migration_reachability.R` also contain direct SQLite connections. `R/state_offload.R` reads local stores to publish backup replicas. Backup/first-install CLIs are additional consumers. Changing only `cops_registry_db()` would leave active consumers and authentication behavior behind.

Reproduce the connection-owner inventory without opening any database:

```bash
rg -l 'dbConnect|sqlite3.connect|cops_sqlite_open' R bin agent
rg -l 'cops_(registry|auth|auth_runtime|job|users|workload|notify)_db\(' R
```

Search results are source provenance, not evidence of runtime container isolation.

## Required implementation boundary

Preserve SQLite initially. Run a COPS-owned data service inside CT 110 which alone opens its SQLite files on a managed persistent data volume. The service must expose versioned, authenticated, typed domain operations over a private authenticated transport. CT 100 and workers must receive no filesystem access to that volume. No arbitrary SQL endpoint, client-controlled database filename, or long-lived remote transaction handle is acceptable.

Move existing complete domain transactions behind the boundary, rather than translating individual DBI calls into network requests. Placement overlap validation, canonical asset binding, inventory projection changes and CSV outbox insertion must remain one server-side transaction. Preserve optimistic expectations and unique request identifiers. Registry readers must retain keyset pagination and masking. The application can keep its current service/helper interface where feasible, with explicit remote clients beneath that interface.

Authentication requires special care: the current UI process has deliberately restricted access to the authorization store while runtime sessions are separately writable. A network data service must preserve this distinction using separate service identities and allowed operations. A Core credential must not implicitly gain authority to change accounts, permissions or recovery credentials.

Migrate the Python edge consumers, job claim/lease/reaper logic, background collectors and all independent CLIs. A partial move creates divergent sources of truth. Keep COPS configuration resolution in `R/site.R`; register any future data-service endpoint and secret references there. No database-engine migration is authorized or required by this design.

## Persistence and recovery contract

CT 110 owns a managed Proxmox data mount, separate from its rootfs; all SQLite main/WAL/SHM files remain together on a filesystem with verified local locking semantics. Rootfs replacement reattaches the existing volume with the same mapped UID/GID and never initializes over existing data. Container/volume removal is excluded from normal service restart operations.

Use SQLite's online backup API for each store. `bin/cops-deployment-backup` already contains `sqlite_consistent_copy()` and integrity verification; these are reusable primitives, not proof of appliance recovery. Independent per-file snapshots do not establish cross-store application consistency. A coordinated backup protocol must quiesce dependent writes or establish a durable application barrier before producing the complete manifest. Protect certificates, configuration, durable worker state and outboxes as well as databases.

A restore must target a fresh isolated replacement volume/container, verify hashes and SQLite integrity/foreign keys, validate schema compatibility, and demonstrate application reads and writes before promotion. Backups require an independent failure domain. `R/state_offload.R` publishes replicas; this is not synchronous replication, writer election, or a complete disaster-recovery strategy.

## Rejected shortcuts

- A database-labelled LXC holding unused SQLite files does not isolate the actual database.
- Exporting SQLite through NFS/SMB, mounting one data volume into several application containers, or moving a pathname alone does not create a secure database service.
- Existing rollback-journal support for shared deployments in `R/utils.R` is not validation of the proposed appliance design.
- A generic remote SQL tunnel changes the threat model and expands privileges; it is not a substitute for typed domain operations.
- A PostgreSQL/MariaDB container would require a separately approved engine migration and compatibility work.
- Two Proxmox nodes or a QDevice do not provide SQLite replication or writer fencing.

## First architectural gate

Before an Alpha ISO can claim functional database isolation, demonstrate: authenticated Core access; unauthorized client denial; no Core-local database fallback; canonical inventory/placement and authorization round trips; worker claim/outbox idempotency after restart; persistent data after rootfs replacement; engine-consistent backup and restore into a fresh LXC; and representative UI/API regressions. Measure request latency and bounded concurrency. Container/network connectivity and recovery evidence must come from isolated virtual infrastructure, not production nodes.

Release blocker: the repository currently exposes local DBI/sqlite3 connections to its consumers. An isolated data-service implementation and full consumer conversion remain necessary. This audit does not satisfy the Phase 1 LXC proof or the requested Alpha acceptance gate.

## Implemented inventory slice (development continuation)

The owner-side `cops-os/database/domain_service.R` now executes canonical row
reads and single-row transactions. `run.R` provides a loopback process with
canonical session/access/capability enforcement, separate service credentials,
explicit paths and a read-only schema compatibility gate. `core-cli.R` runs the
actual R client separately without database modules or fallback. Process fixtures
prove placement, projection and export agreement, stale-edit rejection, viewer
denial and immediate session revocation. `R/data_service_client.R` is registered
in the application source list, but existing application writes are not switched
by configuration alone. Browser verification of existing local workflows does
not establish remote UI wiring.

Two Debian 13 inventory-domain proof rootfs images can now be built through
`cops-os/containers/build_inventory_poc.py`. Their database mount intent is
`/var/lib/cops-data`, matching the packaged service account and unit write path.
These images are not the complete release Core/Database containers. Runtime
verification in private chroots is separate from LXC, managed-volume replacement,
private TLS/network policy and full application migration acceptance.
