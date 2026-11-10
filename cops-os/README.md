# COPS OS development

Target: Case Operations Platform for Servers, 1.0.0, based on Proxmox VE.
**Status: appliance development; complete offline COPS OS release not established.**

Reconciled 2026-11-10. Upstream boot, lab LXC provisioning and the recorded
Core CT 100 deployment are separate evidence from full appliance acceptance.
See [COPS OS & Deployment](../docs/deployment-architecture.md).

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

Earlier physical planning roles are historical intent, not current host discovery.
The latest handover records Core on a Proxmox host inside CT 100, using
`cops-app.service`. Host and container source trees are separate. This refresh
performed no host operation. Physical installation, cluster join and production
publication require separate explicit authorization.

The validated allocation planner and durable first-boot controller contracts,
including their unimplemented host-operation boundaries, are documented in
[the target architecture](../docs/architecture/target-architecture.md). Current
run results and verification omissions are in
[development verification](../docs/architecture/development-verification.md).

## Inventory domain and image proof

`database/run.R --site-config FILE` is a real owner-side R service for typed
inventory row reads/saves. `database/core-cli.R SITE SESSION_FILE REQUEST_JSON`
is a separate Core-side client process; it loads no database module and has no
local fallback. The application loader registers `R/data_service_client.R`, but
existing Shiny, edge and worker consumers still use their local stores. Setting
`data_service_url` alone does not convert or isolate the full application.
The synchronous transport belongs in a background task, not a Shiny observer.

The runner requires explicit existing store paths, independently checks canonical
sessions/access/capabilities, and rejects old/future or incomplete schemas without
migration. The first supported operation is `inventory.row.read`; the second is
`inventory.row.save`. Service identity and user session are separate credentials.
Request IDs correlate responses; they do not deduplicate requests. The server
listens only on loopback. Separate containers still require an authenticated
private TLS entry point and verified network policy.

The two `inventory-domain-poc` images are build artifacts, not full Core or a
COPS OS release. Build them without installing packages on the build host:

```sh
make -C cops-os build-lxc-images BASE_TEMPLATE=/path/to/verified-debian13.tar.zst \
  BASE_SHA512=<verified-catalog-sha512> WORKSPACE=/tmp/private-empty-build \
  DNS_SERVER=<approved-resolver-ip>
make -C cops-os verify-lxc-images IMAGES_DIR=/tmp/private-empty-build/images \
  WORKSPACE=/tmp/private-empty-verification
```

Both workspaces must already exist, be empty and mode 0700. Root is needed for
private mount/PID namespaces and chroot; host packages, services and network
configuration are unchanged. The builder authenticates apt packages, records the
resolved package versions, creates separate image archives, and includes no
runtime credentials, production configuration or database content. Dependencies
are recorded rather than fully reproducibly pinned. The verifier tests packaged
runtime in separate chroots and explicitly does not claim LXC execution.

## Verified upstream base and console

`versions.lock` records the downloaded Proxmox VE 9.2-1 amd64 ISO checksum and
both signing fingerprints, plus the Debian template and signed catalog. Source
snapshot compatibility with the ISO's binary package BOM is still unvalidated.
The upstream ISO reached the graphical installer under KVM using Q35/UEFI;
the legacy i440fx/BIOS attempt stopped before the installer kernel. That boot alone did not establish a COPS OS installation. Later lab
provisioning and the handover deployment are described in the current architecture.

`test-kvm-boot` launches a new isolated fixture only with explicit ISO/hash,
private empty workspace and VNC port. Use `FIRMWARE_CODE` and
`FIRMWARE_VARS_TEMPLATE` together for UEFI; the variables template is cloned
privately and firmware code is read-only. VNC is password-protected loopback,
for access over an operator-established SSH tunnel. `kvm_console.py --inspect`
queries an existing fixture without a lifecycle operation.
