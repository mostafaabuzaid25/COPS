# COPS OS 1.0 — complete end-to-end system design

Status: product specification, incorporated 2026-11-05. **This is a target
design, not an assertion that all proposed services are isolated or released.**
The later Core LXC deployment record and current tooling are summarized in
[the deployment overview](../deployment-architecture.md). Implementation boundary lives in
[target-architecture.md](target-architecture.md); isolation specifics in
[database-isolation.md](database-isolation.md),
[security-boundaries.md](security-boundaries.md) and
[ai-service.md](ai-service.md).

## 1. Executive architecture

COPS OS is a complete infrastructure management appliance on Proxmox VE. All
COPS application services run in separate LXC containers — including Mr.
Kelvin AI. The product ships as a single bootable ISO that provisions the host
OS, container images, private networks, persistent storage, authentication
and the management interface.

Four layers: the unified COPS management experience (branded login, dashboard,
physical infrastructure, VMs, LXC, storage, AI, cluster); the isolated
application layer (CT 100 Core, CT 110 Database, CT 120 Telemetry, CT 130
Workers, CT 140 Mr. Kelvin AI, CT 150 Gateway); the COPS-branded Proxmox host
layer (Debian, Proxmox kernel, LXC, KVM, storage APIs, networking, cluster,
HA); and physical hardware + persistent storage (compute, GPU, NVMe, ZFS/LVM-
thin, network, BMC).

The Proxmox host control plane and the COPS application control plane stay
separate: an administrator must still recover the host when COPS Core or its
database fails.

## 2. Deployment topology

Two actual planned hosts — never assume a third physical server:

- **`cops-mgm2`** — initial test target: Proxmox foundation and standalone
  COPS OS validation. Runs all five mandatory containers (CT 100/110/120/130/
  150) for ISO validation; AI container provisioning may be validated there
  without a GPU.
- **`cops-mgm1`** — AI target: combined management and GPU-capable Mr. Kelvin
  host (CT 140, host GPU drivers, inference inside LXC, persistent models,
  private inference API).
- **Future COPS cluster** — secure node enrollment, optional external quorum
  witness, storage/DB failover only after validation.

## 3. Service architecture and ownership

| Service | Role | Persistent state | Criticality |
| --- | --- | --- | --- |
| CT 100 — COPS Core | Application UI, backend API, inventory, RBAC | Configuration, uploads if needed | Critical |
| CT 110 — Database | Primary transactional database | Database files + WAL/journal | Critical |
| CT 120 — Telemetry | Agent/SNMP ingestion, metrics processing | Metrics, retention, checkpoints | Important |
| CT 130 — Workers | Notifications, background jobs, scheduling | Durable queue/checkpoints | Important |
| CT 140 — Mr. Kelvin | Local AI model + inference API | Models, cache, optional index | Optional |
| CT 150 — Gateway | TLS, reverse proxy, public endpoint | TLS material, proxy config | Critical |

Explicit contracts, not unrestricted network access: users/API clients →
Gateway (TLS, auth entry, rate limits) → Core (RBAC, application logic, API,
Proxmox adapter) → Database/Telemetry/Workers/AI. A **host-side COPS
management broker** — a small host service, not a seventh application LXC —
performs tightly controlled bootstrap and host-management operations even
when application containers are unavailable.

## 4. Private networking

Isolated segments with Proxmox + host/network-enforced firewall policy.
Illustrative plan (must be checked against real networks before use):

| Network | Example CIDR | Purpose |
| --- | --- | --- |
| Host management | existing approved subnet | Proxmox administration |
| Application | 10.77.10.0/24 | Gateway and COPS Core |
| Backend | 10.77.20.0/24 | Database, telemetry, workers |
| AI | 10.77.30.0/24 | Private inference |
| Cluster | site-assigned | Corosync/HA |

Gateway receives user HTTPS; Core receives app traffic from Gateway;
Database accepts only authorized backend clients; Workers reach required
APIs + mail only; AI accepts inference only from approved COPS services;
agents/SNMP use their ingestion paths; host interface stays admin-only.
Neither the database nor the GPU inference API is ever public. Cross-host
traffic (`cops-mgm1` ↔ `cops-mgm2`) uses a dedicated or properly secured
internal path — an isolated bridge on one host alone is not a cross-host
network.

## 5. Storage — independently persistent application data

ZFS is the recommended standalone backend where compatible; LVM-thin remains
supported. Proxmox-managed LXC mount points keep rootfs and application
volumes separate; backup inclusion of additional volumes must be explicitly
configured.

Managed volumes: container rootfs images (disposable), `cops-db-data`,
`cops-telemetry-data`, `cops-app-config`, `cops-ai-models`,
`cops-backup-staging`, plus an independent backup destination (external PBS
or validated off-host repository).

Proposed initial allocations (starting points — adjust after inspecting real
COPS data volume and workload):

| Service | Rootfs | Persistent data |
| --- | --- | --- |
| Core | 24 GiB | 10–50 GiB |
| Database | 16 GiB | 100 GiB |
| Telemetry | 16 GiB | 200 GiB |
| Workers | 12 GiB | as required by queue |
| Gateway | 8 GiB | small configuration volume |
| AI | 32 GiB | 100–300 GiB models/cache |

Backups never rely on container snapshots alone; the database needs an
application-consistent mechanism and off-host storage for host/disk failure.

### Database isolation lifecycle

Discover existing engine/schema → build compatible rootfs → mount dedicated
persistent volume → scoped application users → migrate or initialize safely →
health checks + consistent backups → prove recovery into a newly created
database container. CT 110 gets no access to arbitrary host directories or
the Core filesystem. Keep the existing SQLite engine — no engine migration
is implied by the dedicated container. Full boundary:
[database-isolation.md](database-isolation.md).

## 6. Mr. Kelvin AI — dedicated GPU LXC

Mr. Kelvin runs exclusively inside CT 140 in the intended local-inference
deployment. The Proxmox host owns the NVIDIA kernel driver; the AI LXC owns
inference processes, model-serving libraries and model configuration, and
receives only the GPU devices it needs via LXC device permissions. Verify
actual GPU architecture, driver version, supported CUDA/runtime combination
and model requirements before committing to a backend — Tesla P100 needs
special compatibility attention. Full contract, including networking,
lifecycle, placement, UI integration, tests and acceptance criteria:
[ai-service.md](ai-service.md).

Request path: user → COPS Core authenticates → RBAC filters context → Core
retrieves authorized metrics → context to CT 140 API → model responds →
Core applies output handling → chat display. The AI container never gets
unrestricted database, SSH, BMC or host-control access; operational actions
go through normal COPS authorization and approval workflow.

Availability modes: **Disabled** (Core operates normally), **Local LXC**
(CT 140 inference on validated host), **External API** (configured external
model endpoint). Default experience uses fast inference without unnecessary
model switching.

## 7. Unified COPS and Proxmox interface

Two branding levels. **Level A — COPS primary console** at the configured
hostname: COPS-native monitoring/inventory plus Proxmox-API-backed
management (Overview, Infrastructure, Virtual Machines, Containers, Storage,
Monitoring, Cluster, Mr. Kelvin, Administration). **Level B — COPS-branded
Proxmox host UI**: the advanced/recovery console; branding via maintainable,
versioned frontend customization against upstream `pve-manager` source —
never modifying compiled JavaScript in place. Proxmox technical identifiers
and legally required attribution stay intact.

Principles: consistent COPS navigation/visual tokens; light and dark themes;
understandable English over raw backend enums; visible loading/progress
states; no privileged browser requests directly to the Proxmox host; a
recovery path when Core or Gateway is unavailable.

## 8. Authentication and host security

| Domain | Authentication and control |
| --- | --- |
| COPS users | CAS SSO, approved LDAP fallback, COPS RBAC |
| Proxmox administrators | Supported host auth + restricted recovery access |
| Application-to-host | Dedicated limited Proxmox credentials or broker |
| Service-to-service | Private networking + authenticated APIs |
| AI context | User-specific COPS authorization |
| Database | Dedicated restricted database credentials |

No shared browser session cookies between COPS and Proxmox — explicit
identity/privilege mapping instead. Security-relevant Proxmox actions land
in the audit trail (requesting user, action, target, result, time). Existing
policy holds: physical server data comes from authorized agents and SNMP;
IPMI uses out-of-band BMC interfaces, never the COPS agent.

## 9. Single ISO — complete installation lifecycle

Build on the supported Proxmox automated-installation mechanisms (answer
files, prepared ISO media), then add offline application images and
host-side provisioning logic.

Pipeline: build image → boot + inspect hardware → configure host (disks,
storage, management IP, hostname, DNS, admin access; show destructive
changes before confirmation) → install Proxmox VE with COPS bootstrap +
offline artifacts → initialize managed storage → create service containers
→ start services in dependency order (database first, then telemetry,
workers, Core, Gateway) → setup wizard (authentication, certificates,
management access, backups, optional AI) → verify appliance (network, API,
database, service, storage health; readiness report before completion) →
open COPS OS.

### First-boot state machine

Persisted initialization state — never one shell script that runs once:

```text
UNCONFIGURED → HOST_READY → STORAGE_READY → NETWORK_READY →
DATABASE_READY → TELEMETRY_READY → WORKERS_READY → CORE_READY →
GATEWAY_READY → SETUP_REQUIRED → READY
```

Any stage may transition to `DEGRADED` or `RECOVERY_REQUIRED` with a
documented retry procedure; retries never silently erase existing database
volumes. (The implemented controller validates NETWORK_READY before
STORAGE_READY — a deliberate, documented ordering choice; see
target-architecture.md.)

### Offline artifact layout

```text
COPS-OS-1.0.0-amd64.iso
├── Bootable Proxmox installation environment
├── Automated installation configuration
├── COPS bootstrap and recovery packages
├── COPS branding assets
├── Offline package dependencies
├── Container images (core/database/telemetry/workers/gateway .tar.zst)
├── Optional AI deployment metadata
├── First-boot configuration
└── Integrity and version manifests
```

CT 140's container runtime may ride as an optional ISO payload within media
constraints; large model weights ship in a separately verified offline
bundle.

## 10. Installer configuration profiles

One ISO, three profiles: **Standalone appliance** (all five mandatory
containers on one host, independent storage/backups/optional AI — first
release target), **Create first COPS cluster node**, **Join an existing
COPS cluster**.

## 11. Cluster and high-availability design

Production target: the two named nodes. Two-node quorum needs a carefully
designed arrangement — an independent Corosync QDevice (qnetd) witness adds
a vote but no application state, replication or shared storage.

| Stage | Deployment | Expected behavior |
| --- | --- | --- |
| 1 | Standalone `cops-mgm2` | Reliable single-host operation |
| 2 | `cops-mgm1` AI integration | Remote AI inference via private API |
| 3 | Two-node cluster + independent witness | Validated quorum behavior |
| 4 | Compatible storage/replication | Eligible service recovery |
| 5 | Database HA strategy | Protected single-writer failover |
| 6 | Gateway endpoint failover | Stable access after node loss |

No automatic relocation for CT 110 until storage and single-writer
guarantees are proven; same restriction on GPU-dependent CT 140 without a
compatible alternate GPU host. Placement decisions follow resources,
networking, storage and recovery behavior — not container IDs.

## 12. Backup, restoration and upgrades

Two complementary systems: **Proxmox recovery** (host-managed containers +
volumes) and **application recovery** (logically consistent COPS data —
database records, configuration).

| Component | Proposed policy |
| --- | --- |
| Database | Regular consistent backups + retention + restore verification |
| COPS configuration | On-change plus scheduled |
| Telemetry | Retention-aware backups |
| Gateway/TLS | Protected, encrypted configuration backup |
| Container images | Reproducible from pinned definitions |
| AI models | Re-download or restore from verified model storage |
| Host configuration | Versioned config + disaster-recovery manifest |

Upgrade sequence: verify health/space → verify recoverable backups → check
version + schema-migration compatibility → import verified release
artifacts → upgrade infra dependencies separately → apply application/schema
changes in documented order → replace disposable rootfs images → reattach
persistent volumes → functional + data-integrity checks → reopen access.
Schema migrations are not always reversible by reverting a rootfs — recovery
must account for database state.

## 13. Implementation repository

All appliance packaging lives in `cops-os/`:

```text
cops-os/
├── upstream/ (sources.lock, patches/, compatibility/)
├── installer/ (boot/, branding/, answer-files/, recovery/)
├── firstboot/ (orchestrator/, state-machine/, systemd/)
├── containers/ (core, database, telemetry, workers, ai, gateway)
├── integrations/proxmox/
├── host-broker/
├── storage/ networking/ cluster/ ui-branding/ wizard/ security/
├── upgrade/ backup/ release/
└── tests/ (unit, integration, iso, installation, security, recovery, ha)
```

Upstream Proxmox repositories stay identifiable and pinned; COPS patches
live separately.

## 14. Quality gates and roadmap

- **Phase 0** — Source + host audit; document the supported target.
- **Phase 1** — Database + Core isolation in a virtualized test environment;
  prove data survives Core replacement.
- **Phase 2** — Telemetry, Workers, Gateway; private networking, health
  checks, persistent storage, orchestration.
- **Phase 3** — Unified branding: host interface + COPS management
  experience via reproducible source-level modifications.
- **Phase 4** — ISO Alpha: bootable offline ISO with first-boot
  provisioning; repeated clean-VM installation tests.
- **Phase 5** — Physical test on `cops-mgm2` (explicit approval required):
  storage, networking, performance, recovery.
- **Phase 6** — Mr. Kelvin AI: CT 140, GPU access, model inference and COPS
  integration on `cops-mgm1` in an approved environment.
- **Phase 7** — HA + production hardening: independent quorum, storage
  availability, database recovery, failover, security, release readiness.

### Mandatory acceptance criteria

| Test | Successful result |
| --- | --- |
| ISO boot | Installation environment starts on supported hardware |
| Offline install | All mandatory dependencies available without Internet |
| Container provisioning | Five required service containers automatically deployed |
| Database isolation | CT 110 not publicly accessible |
| Data persistence | Replacing CT 100 does not erase the database |
| Host recovery | Proxmox administrable while Core unavailable |
| UI branding | In-scope host/app pages use consistent COPS branding |
| AI isolation | Inference runs inside CT 140 on supported hardware |
| Backup restoration | Fresh replacement containers restore usable state |
| Security | Privilege + network isolation tests pass |
| Application regression | Existing monitoring/inventory/notifications work |
| ISO release | Checksums, manifests, licenses, install tests verified |

## 15. Final decisions

One cohesive ISO; six isolated service roles (AI optional to enable but
always isolated when enabled); fully branded management at both levels;
independent persistent storage surviving disposable rootfs replacement;
two actual hosts — `cops-mgm2` for initial testing, `cops-mgm1` as the AI
target, independent quorum witness only when a compatible HA design lands.

Recommended order: prove database + Core isolation in a virtual Proxmox
environment first, then remaining services, the branded interface and the
ISO. Once the standalone ISO is independently recoverable, validate on
`cops-mgm2` before clustered deployment or moving AI inference onto
`cops-mgm1`.
