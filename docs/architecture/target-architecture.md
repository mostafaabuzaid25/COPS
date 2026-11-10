# COPS OS target architecture and implementation boundary

Target release: 1.0.0. Implementation boundary reconciled 2026-11-10.
Proxmox installer boot, lab LXC provisioning and a recorded Core LXC deployment
are distinct from a complete offline COPS OS release. See
[the deployment overview](../deployment-architecture.md).

The complete product specification (15 sections: topology, six LXC service
roles, networking, storage, AI, branding, ISO lifecycle, HA, backup/upgrade,
repository layout, roadmap, acceptance criteria) is incorporated as
[cops-os-1.0-design.md](cops-os-1.0-design.md). This file keeps the
implementation-boundary view — what exists now versus what is planned.

## Preserve the application and engine

COPS currently uses SQLite through R DBI/RSQLite and Python sqlite3. Preserve
that engine. CT 110 must eventually become the sole owner of all durable database
files. Existing direct consumers remain active; the lifecycle service is not a
remote SQL implementation and does not replace these consumers. See
[database-isolation.md](database-isolation.md) for the transaction and migration
boundary. Do not share active SQLite files across containers or network mounts.

## Service allocation contract

`cops-os/containers/plan.py` implements a pure allocation planner:

```bash
python3 cops-os/containers/plan.py configuration.json --existing-ids occupied.json
```

Configuration requires explicit `storage`, distinct `backend_bridge` and
`application_bridge`, and `images` entries for `core`, `database`, `telemetry`,
`workers` and `gateway`. Each image entry requires an immutable SHA-256 and a
version. Optional `ai` accepts `true`/`false` or an object
`{enabled, ctid, mode, gpu}` describing the Mr. Kelvin AI container — see
[ai-service.md](ai-service.md) for the full amended specification. These are
references, not proof the images exist. Resource and persistent-volume size
overrides are validated. Occupied IDs must include both VMs and containers.

Output is explicitly `allocation-intent`, with `deployed: false`. It assigns
conflict-free proposed IDs, CPU/memory limits, unprivileged rootfs, and managed
persistent mount-point intent. Database storage is never mounted into Core.
Default-deny network intent is not an enforced firewall. Dispatch must separately
validate storage capabilities/capacity, image contents/digests, UID mapping,
addresses, network rules, available IDs and service readiness. ID planning is not
an atomic reservation. The planner performs no host operations.

## First-boot controller contract

`cops-os/firstboot/orchestrator.py` supplies `Controller(directory, callbacks)`.
The directory must be private and owned by the invoking user. Every step requires
an explicit callback receiving a stable installation/step operation key:

```text
UNCONFIGURED → HOST_READY → NETWORK_READY → STORAGE_READY
→ DATABASE_READY → TELEMETRY_READY → WORKERS_READY → CORE_READY
→ GATEWAY_READY → SETUP_REQUIRED → READY
```

Network validation precedes storage provisioning to match the initialization
order, rather than the unordered state enumeration in the product specification.
Callbacks must implement idempotent operations, their own bounded operation
timeouts, and real readiness checks. The controller itself is synchronous and
must run outside the Shiny event loop. This callback controller is distinct from the host converger described below;
its library tests do not establish production callback wiring.

The controller persists an owner-only, fsynced, atomic journal and excludes
concurrent controllers with a file lock. Confirmed steps survive process reload.
An exception or process interruption leaves an inflight operation; restart refuses
to replay it until explicit reconciliation confirms completion. A false readiness
result pauses as DEGRADED and consumes a bounded attempt budget. Waiting for the
wizard stays SETUP_REQUIRED without exhausting that budget. READY requires its
own affirmative callback; a planner or lifecycle health response cannot prove it.
An inconsistent/corrupt journal is rejected without resetting installation state.

This is a tested controller library. The separate installed host converger,
`cops-os/firstboot/cops-firstboot.py`, creates/starts containers using `pct`
and writes `firstboot-state.json`. Its container-running READY is not the
controller journal or application setup readiness. Full service, secrets,
network/TLS and wizard readiness must be established independently.

## Database transport and recovery evidence

The lifecycle client confines credentials to its configured endpoint: it rejects
redirects, ignores environment proxies, verifies TLS trust and hostname, validates
endpoints and caps response bodies at 1 MiB. The server bounds accepted-socket TLS
handshakes to three seconds, so a silent TCP peer cannot indefinitely block its
single worker. Repeated stalled clients can still reduce availability; network
policy and admission/rate controls remain deployment requirements.

Real process fixtures cover trusted TLS, untrusted certificates, hostname
mismatch, denied authentication, redirect rejection, response bounds, online
backup and fresh-path restore. These use temporary synthetic SQLite data. They
do not establish cross-store backup consistency, firewall isolation, database
container replacement, or application integration. The client timeout bounds
individual blocking I/O, not total request wall-clock time.

## KVM lab evidence (in-progress conversion proof)

Isolated QEMU fixtures on the fixture host prove the unattended flow:
Proxmox VE 9.2.2 installs hands-free (answer volume + embedded
`auto-installer-mode.toml` + `proxmox-first-boot` hook), first boot
configures SSH/vmbr0 plus private bridges vmbr1-3, and the five mandatory
service containers (CT 100/110/120/130/150) run per `containers/plan.py`
intent on reduced lab resources. See `cops-os/scripts/kvm_lab.py`.

Host conversion is applied to the lab node by the versioned
`cops-os/installer/branding/apply-branding.sh` patch set: "COPS OS"
title/version slot, canonical Brand Kit v1.1 logo/mark/favicon assets
(vendored by `sync-brandkit.sh`), and a forced dark theme retuned to
kit tokens. All patches are idempotent with `.cops-orig` backups;
upstream attribution is kept. Shell branding only — the standard PVE
navigation is left untouched (an earlier `/cops/` host-console page
and header button were retired).
`cops-os/firstboot/cops-firstboot.py` converges the host toward the
allocation intent on every boot (systemd unit; AWAITING_TEMPLATE until
an LXC template exists), with persistent volume paths. It starts existing containers without
reconfiguring or recreating them; replacement/recovery requires separate evidence.

Service payload proof: the real COPS Shiny application runs inside
CT 100 bound to its eth0 address (all library dependencies satisfied via
Debian + CRAN on the lab NAT provisioning path), fronted by the CT 150
gateway's nginx TLS listener — the published end-to-end path works.
These are applied-package lab proofs, not yet a signed/packaged ISO.

## Physical topology and release gate

Earlier planning named installation and AI hosts; those plans do not override
the latest deployment record. The 2026-11-09 handover records Core in CT 100 on
a Proxmox host. This document refresh did not inspect or change physical hosts
or the public site. Two nodes are not a production HA proof.

The Alpha gate still requires functional Core-to-database domain transactions,
real managed LXC volumes, offline images and package closure, compatible pinned
Proxmox installation media, complete branding, installer deployment, and actual
virtual installation/backup/recovery evidence. No release ISO, checksum, SBOM or
successful release report is manufactured from these library tests.

## Implemented domain boundary and image artifacts

The inventory-row owner service, separate R client and read-only schema gate
are runnable and tested. See [database-isolation.md](database-isolation.md) for
scope. Packaged rootfs images intentionally identify as `inventory-domain-poc`.
Current Shiny and edge paths continue to open their SQLite stores directly, so
this is not a production appliance topology. Database schema migration is not a
side effect of starting the new service; incompatible schemas are rejected.
The full-release package compatibility, private TLS, managed LXC volume,
container replacement, offline installation and complete UI gates remain open.
