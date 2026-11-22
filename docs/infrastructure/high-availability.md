# High Availability Design

## Layer-by-layer failure model

| Layer | Redundancy | Failure handling | Detected by |
| --- | --- | --- | --- |
| DNS | dns01 single authority | Proxmox HA CT relaunch on node loss | DNS alert rules |
| CA endpoint | `ca.infra.cops.case.edu` → ca01 only | Proxmox HA CT relaunch; ACME clients retry | `ca_endpoint_down` alerts |
| Issuing CA | ca01 single | Proxmox HA CT relaunch | `ca_node_down` / `ca_all_down` |
| step-ca DB | **single member** (db01) — no quorum | Proxmox HA CT relaunch + restore-from-backup on data loss | `pg_leader_loss`, `etcd_health` |
| Issuing CA key | escrowed backup in offline custody | node loss ≠ key loss | n/a |
| Root CA | offline, encrypted backups in ≥2 locations | loss of a CA node cannot touch it | ceremony checklist |

**Deployed model (operator, 2026-11-22):** one container per tier —
dns01, pki-db01, ca01 on cops-mgm1, all enrolled in Proxmox
`ha-manager` (`state: started`). Node loss → CT relaunch on a surviving
node. The DB is a single Patroni member on a single-member etcd
cluster: no automatic failover, no replication — durability rests on
backups, availability on CT relaunch. The redundant architecture below
remains the documented target.

## The two-host reality — restored multi-member target

Superseded by the single-tier deployment above; retained as the
reference for re-scaling. Re-adding members = re-create CTs on distinct
nodes + re-add host entries to `hosts.yml` — the roles derive member
lists from the inventory group and re-render automatically (etcd
`member add` + `patronictl` rejoin for the DB tier).

Only `cops-mgm1` and `cops-mgm2` are confirmed Proxmox hosts. Honest
consequence: **at most two independent failure domains exist today**,
while the DB quorum wants three. Options:

1. Third Patroni member (full PG) on `cops-ai` or another approved host —
   preferred.
2. Third member replaced by **etcd witness + 2-node Patroni** — weaker:
   only one of two hosts can fail. Documented fallback, not recommended.
3. Defer db03 until a third fault domain exists, run 2-node + witness —
   operational but with a declared SPOF window.

## CA endpoint failover — deployed: single CA + Proxmox HA

- One A record: `ca.infra.cops.case.edu` → ca01 (`.206`, TTL 60 s).
- Proxmox `ha-manager` restarts the CA CT on a surviving node on mgm1
  loss; ACME clients retry after relaunch (~minutes, not seconds).
- Verified: `GET /health` over verified TLS returns 200 under the
  shared name; ACME directory live.
- Alternative retained: `keepalived` VRRP `virtual_router_id 53` +
  HAProxy TLS-passthrough (`pki_lb` role) — role kept undeployed.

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
