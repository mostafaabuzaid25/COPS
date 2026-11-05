# COPS OS security boundaries

Status: proposed boundaries grounded in the current source audit, 2026-11-05. Network policies, LXC isolation, host broker, and connectivity tests are **NOT IMPLEMENTED OR VERIFIED** by this document.

## Trust boundaries

The Proxmox host owns virtualization, managed storage, network policy and recovery. Application containers receive neither host control sockets nor root host credentials. A host adapter must expose allowlisted typed operations with explicit target validation, per-operation permissions, timeouts, audit records and tracked Proxmox tasks. Read-only credentials must be separate from mutating credentials. Sensitive actions use the existing COPS confirmation contract and repeat authorization at dispatch.

CT 110's proposed SQLite data service alone opens the persistent database volume. Core, telemetry, workers and AI obtain scoped API access, never shared database files. Existing authorization/runtime-store privilege separation must survive this move. AI (CT 140, see [ai-service.md](ai-service.md)) receives authorized context through Core and no direct database or host token; its only host-device exposure is the approved NVIDIA device-node set via cgroup rules in an unprivileged container — never privileged mode, unrestricted `/dev` access, or host control sockets. The gateway terminates external TLS and routes to Core without acquiring database or host-management credentials.

Host-side protected recovery must work when Core or its database is unavailable. Recovery authentication and logs cannot depend exclusively on the failed service. Recovery must never expose an unrestricted public command execution endpoint.

## Intended traffic policy

Ports below are service contracts to configure and verify, not claims of running listeners. Backend ports remain explicit deployment inputs until implementations are selected. Deny other traffic by default; network planes can share physical links only with enforced policy.

| Source | Destination | Protocol / port contract | Purpose |
| --- | --- | --- | --- |
| Administrator browser | Gateway | HTTPS TCP 443, configurable published endpoint/subpath | COPS UI, API and WebSockets |
| Gateway | Core | Explicit private HTTP(S) listener | Authenticated application routing |
| Core / authorized workers | Database service | Explicit private TLS listener | Scoped typed data operations |
| Authorized telemetry clients | Telemetry ingestion | Existing configured authenticated API transport | Agent and SNMP collection integration |
| Core | Host adapter / Proxmox API | Verified TLS; native API typically TCP 8006 | Allowlisted host/VM/LXC/storage operations |
| Host recovery administrator | Native recovery interface | Explicit restricted management endpoint | Independent host diagnosis/recovery |
| Core | AI service (CT 140) | Explicit private authenticated internal API | RBAC-aware context and inference |
| AI service | Approved inference endpoint | Explicit configured verified TLS endpoint | Optional inference; no public listener |
| Gateway / Core authentication component | Configured CAS / permitted LDAP | Site-configured validated authentication transport | SSO/fallback |
| Notification worker | Configured mail relay | Explicit configured authenticated mail transport | Durable notification delivery |
| Backup component | Approved independent destination | Explicit configured authenticated backup transport | Encrypted application-consistent backups |
| Future cluster nodes / witness | Cluster / quorum peers | Supported pinned Proxmox configuration, not yet chosen | Optional separately validated quorum |

No database service is published through the external gateway. Database-to-Internet egress is denied by default. DNS, NTP, package sources and certificate renewal require explicit necessary exceptions rather than unrestricted egress. Existing agent identity, SNMP and management-side OOB collection remain separate; no agent IPMI lane is introduced.

## Required controls and evidence

Use unprivileged LXC where compatible; validate UID/GID mappings and volume permissions. Assign bounded CPU/memory and explicit network interfaces. Keep credentials in protected secret references, exclude secrets from logs/manifests, rotate service credentials and verify TLS certificates. Restrict each identity by operation and store, not merely source address. Audit actor, operation, canonical target, request/task ID and terminal outcome while redacting sensitive payloads.

Isolated tests must demonstrate both allowed and denied connectivity, unauthorized API rejection, response masking, expired/revoked credential denial, privilege boundaries, confirmation replay rejection, no duplicate job/email delivery after restart, independent recovery access and persistent-volume retention. A network diagram or generated firewall file alone is insufficient evidence.

The planned hosts are `cops-mgm1` (management plus optional AI) and `cops-mgm2` (physical installation planning target). Historical records about other management/AI names do not authorize extra target hosts. No current OS, cluster membership, GPU compatibility or reinstallation safety was discovered in this audit. Physical installation and cluster enrollment require separate explicit approval. No HA readiness is claimed.

## Inventory-domain implementation evidence

The typed owner service now enforces a separate service credential and canonical
user session/access/capability checks. It assigns actor/path itself and rejects
SQL/path/actor injection. Startup validates explicit paths and reads schema
compatibility without migration. Loopback process and packaged chroot fixtures
prove denial, transaction consistency and next-request session revocation.

These controls do not establish CT network segmentation: the current listener is
loopback-only, private TLS/proxy policy is unimplemented, and existing Shiny/edge
consumers retain direct store access. Rootfs image builds install dependencies in
private mount/PID namespaces, never the build host. Do not promote their
`inventory-domain-poc` manifests into a full appliance isolation claim.
