# SQLite lifecycle foundation

This is a working, authenticated SQLite backup/integrity service and offline
restore tool. It is **not** the COPS application database access layer. The
current R application still opens SQLite files directly; this service does
not make COPS Core work against a separate database LXC.

Only three API operations exist:

| Method | Path | Result |
|---|---|---|
| GET | `/v1/health` | Lifecycle process readiness; explicitly reports no application SQL access |
| GET | `/v1/databases/{name}/integrity` | SQLite quick check, bounded by a progress deadline |
| POST | `/v1/databases/{name}/backups` | SQLite online backup, integrity check, SHA-256 and atomic publication |

The server has no SQL pass-through and no remote restore, delete, migration,
container, volume or host operations. All requests require a 256-bit bearer
token, read from an owner-only file. Remote listeners require TLS; the client
verifies certificates. Plain HTTP is limited to loopback process fixtures.
Deployments still need private network policy, certificate provisioning,
least-privilege service identity, rotation and operator authorization before
using it on existing databases. TLS process fixtures verify trusted certificates, rejection of untrusted
certificates and hostname mismatch, and recovery after a stalled handshake.
The client rejects redirects, disables environment proxies and bounds response
bodies to 1 MiB. The server bounds accepted-socket TLS handshakes to three seconds;
repeated stalled connections can still reduce throughput.

`--databases` names a JSON object mapping logical database names to existing
absolute SQLite file paths. `--backups` must be an owner-only directory.
Neither path has a production default. Mount database and backup storage
independently from the runtime rootfs when container integration is built.

## Inventory-domain data service

`domain_service.R` + `run.R` implement the typed inventory boundary
(`inventory.row.read`, `inventory.row.save`, `inventory.row.remove`,
`inventory.live.dirty`, `inventory.live.sync`, `inventory.maintenance`)
and bind loopback only. `tls_proxy.py` terminates TLS on the container's
private-fabric address and forwards to that listener — separate containers
never see plaintext and never get filesystem access to the data volume.
`R/data_service_client.R` is the core-side client; `cops_inventory_*_routed`
are the transport seam the application and collector callsites dispatch
through when `data_service_url` is configured.

Two credential tiers ride the same transport: `X-COPS-Session` re-authorizes
the operator's session server-side (existing capability model), and
`X-COPS-Daemon: <name>:<token>` authenticates non-session callers
(collectors, the agent edge) against `data_service_daemon_file` — a
name→{token, capabilities} map so the owner fixes the actor and the
capability set per daemon; a daemon can never widen its own authority.
Deployed and verified in the lab as `cops-database-domain.service` +
`cops-database-tls.service` in CT 110 — remote mode for the live app still
requires migrating every writer of the registry store (UI + live-reconcile +
maintenance paths are wired; the Python-edge heartbeat hot path, retire
workflow and remaining registry readers are not yet).
Online backup uses SQLite's backup API rather than copying active WAL files.
It checks estimated filesystem usage against the repository's 60% quota
before creating a backup; this is a preflight estimate, not a reservation
against concurrent filesystem writers. Backups are owner-only, fsynced,
integrity checked and atomically renamed. Backup retention is not implemented.

Example invocation with operator-provisioned paths:

```bash
python3 service.py --databases /path/to/databases.json \
  --backups /path/to/private-backups --token-file /path/to/private-token \
  --bind 127.0.0.1 --port 8091
```

The service prints the actual listener port as its first stdout line. A
single HTTP worker provides bounded database-operation concurrency. Backup
has a 15-second progress deadline; integrity checking has a 10-second
SQLite instruction-progress deadline. A separate database process, network
timeouts and a backup's existence do not establish application readiness.

Offline restore requires a trusted, quiescent backup artifact and expected
SHA-256, validates SQLite integrity, creates a new SQLite snapshot and
publishes using an atomic no-overwrite hard link on the destination filesystem.
It refuses existing destination paths. It never replaces an active store:

```bash
python3 restore.py /path/to/backup.sqlite /path/to/new-registry.sqlite \
  --sha256 <verified-backup-sha256>
```

Run the actual process fixtures from the main checkout:

```bash
python3 cops-os/tests/test_database_service.py
```

These tests use temporary synthetic SQLite data, a separate server process
and real loopback HTTP. They exercise authentication denial, typed-path
validation, concurrent writer backup, checksum verification, fresh-path
restore, overwrite refusal and process/runtime-directory replacement while
data persists. They do not create LXC containers, install an OS, test
container firewall rules, prove COPS UI integration or establish production
database recovery readiness.
