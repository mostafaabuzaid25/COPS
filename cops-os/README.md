# COPS OS development

Target: Case Operations Platform for Servers, 1.0.0, based on Proxmox VE.
**Status: pre-Alpha implementation; no COPS OS ISO has been built or booted.**

Application development remains in the primary `/opt/COPS` checkout on `main`.
Use `/mnt/labdata` for build inputs and large scratch artifacts. This directory
does not duplicate the existing application. Existing `packaging/iso` tooling
targets EL9 and is not a Proxmox installer.

Implemented entry points:

```sh
make -C cops-os test
make -C cops-os audit-upstream
make -C cops-os preflight WORKSPACE=/mnt/labdata
```

`preflight` inspects capabilities and hashes the current appliance sources. It
prints a JSON blocker report and exits 2 while Alpha prerequisites are missing.
It does not install packages, create containers, or alter hosts. `audit-upstream`
verifies immutable upstream source snapshots; those snapshots are not a tested
package compatibility BOM.

The Proxmox adapter in `integration/proxmox/adapter.py` implements ten typed
read operations, requires a fresh authorization callback and explicit target
allowlist, verifies HTTPS, rejects redirects, bounds responses/timeouts, and
emits audit outcomes. It is a library under test, **not connected to the COPS
UI or canonical asset resolver**. Mutations are deliberately unavailable until
host RBAC, confirmation, durable task tracking and identity wiring exist.

The database lifecycle proof and its limitations are documented in
`database/` and `../docs/architecture/database-isolation.md`. It does not replace
the existing direct SQLite connections. Never share active SQLite WAL files
over a network mount or call the proof a functioning COPS Database LXC.

Alpha release blockers include a complete typed transactional data-service
boundary, integrated Core, offline Debian/LXC dependency closure, a compatible
pinned Proxmox ISO, maintained branding packages, installer/first-boot deployment,
QEMU installation, and replacement-container restore evidence. Required build,
installation and release targets will be added with their working implementation;
there are no placeholder targets that fabricate an ISO or a passing report.

Physical planning targets are `cops-mgm2` (installation validation) and
`cops-mgm1` (management plus optional AI). No current OS, cluster membership,
GPU compatibility or install safety is inferred from those roles. No physical
host was contacted or changed by these tools. Physical installation, cluster
join and production publication require separate explicit authorization.

The validated allocation planner and durable first-boot controller contracts,
including their unimplemented host-operation boundaries, are documented in
[the target architecture](../docs/architecture/target-architecture.md). Current
run results and verification omissions are in
[development verification](../docs/architecture/development-verification.md).
