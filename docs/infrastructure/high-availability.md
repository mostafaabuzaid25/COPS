# High Availability Design

## Layer-by-layer failure model

| Layer | Redundancy | Failure handling | Detected by |
| --- | --- | --- | --- |
| DNS (Option B) | institutional idm1/idm2 pair | none needed from us | `verify-dns.sh` |
| DNS (Option A) | dns01 + dns02, different hosts | resolvers list both; authority loss degrades gracefully | DNS alert rules |
| CA endpoint | DNS round-robin `ca.infra.cops.case.edu` → ca01+ca02 (deployed); Proxmox HA restarts a lost CA CT on a survivor | client retries the surviving A record (~0 s, ACME retries); CT relaunch on node loss | `ca_endpoint_down` alerts |
| Issuing CA | ca01 + ca02, shared identity, shared DB | either serves any request; issuance continues on one | `ca_node_down` (warning) / `ca_all_down` (critical) |
| step-ca DB | Patroni 3-node + etcd quorum | leader loss → automatic re-election; CA sidecar re-points to `/primary` | `pg_leader_loss`, `pg_replication_lag`, `etcd_quorum` |
| Issuing CA key | identical material on both CAs | node loss ≠ key loss; backup in offline custody | n/a |
| Root CA | offline, encrypted backups in ≥2 locations | loss of a CA node cannot touch it | ceremony checklist |

## The two-host reality

Only `cops-mgm1` and `cops-mgm2` are confirmed Proxmox hosts. Honest
consequence: **at most two independent failure domains exist today**,
while the DB quorum wants three. Options:

1. Third Patroni member (full PG) on `cops-ai` or another approved host —
   preferred.
2. Third member replaced by **etcd witness + 2-node Patroni** — weaker:
   only one of two hosts can fail. Documented fallback, not recommended.
3. Defer db03 until a third fault domain exists, run 2-node + witness —
   operational but with a declared SPOF window.

Anti-affinity: ca01↔ca02, db01↔db02, dns01↔dns02 must never share a host
(Proxmox HA affinity rules / manual placement — enforceable in the
inventory). Deployed: dns01/db01/ca01→mgm1, dns02/db02/ca02→mgm2,
db03→mgm3.

## CA endpoint failover — deployed: Proxmox HA + DNS round-robin

- No VRRP VIP is deployed. All seven infra CTs are enrolled in Proxmox
  `ha-manager` (`state: started`); a node loss relaunches the affected
  CT on a survivor.
- `ca.infra.cops.case.edu` carries two A records (ca01 `.206`, ca02
  `.207`, TTL 60 s); both CAs share one issuing identity + one PG state,
  so endpoints are interchangeable and ACME clients retry the surviving
  address.
- Verified: `GET /health` over verified TLS returns 200 under the shared
  name against each backend individually (`--resolve` pinned).
- Alternative retained: `keepalived` VRRP `virtual_router_id 53` +
  HAProxy TLS-passthrough (`pki_lb` role) if a single-IP endpoint is
  ever required — role kept undeployed.

## Patroni specifics

- `maximum_lag_on_failover: 1048576` (1 MB) default; synchronous mode
  optional (`synchronous_mode: true` → one sync replica; chosen when
  issuance write volume justifies it — low for step-ca).
- No split-brain: etcd quorum is the fence; `patronictl` failover is the
  only sanctioned manual promotion path — never `pg_ctl promote`.
- `postgresql.authentication` accounts: `replicator` (repl), `step`
  (app, least privilege: owns its DB only), `postgres` (local socket
  only).
- `pg_hba.conf`: `hostssl` for all non-local; `scram-sha-256`; source
  restricted to CA node addresses for `step`.

## step-ca reconnect behavior

The CA's SQL driver reconnects on next use; during leader change
(~seconds) ACME requests get 5xx — clients retry per ACME spec. The
sidecar HAProxy re-detects `/primary` within `inter 2s fall 2`. Verify
post-failover issuance in the lab before go-live (`test-failover.sh
db`).

## Health surfaces

| Component | Check | Endpoint |
| --- | --- | --- |
| step-ca | `GET /health` over TLS (verified) | ca01/02:443 |
| HAProxy | stats socket + `/health` frontend | lb:8404 (mgmt only) |
| keepalived | vrrp state via node textfile | — |
| Patroni | REST `:8008/{primary,replica,cluster}` | db:8008 (mgmt only) |
| PostgreSQL | `pg_isready`, exporter metrics | db:5432/9187 |
| etcd | `/health`, metrics | db:2379/2381 (peer/client, mgmt only) |
| Technitium (opt A) | API status + real DNS answers | dns:5380 (mgmt only) |

All health listeners bind to the management network — the public surface
is `ca.cops.case.edu:443` and `dns0*:53` only.
