# COPS Internal DNS, Private PKI, TLS Automation & HA — Architecture

> Status: **designed, not deployed**. All names/addresses below marked
> `〈…〉` or shown as `192.0.2.0/24` (TEST-NET-1, RFC 5737) are planning
> placeholders pending the institutional approvals in
> `discovery-report.md` §8. Nothing in this document authorizes a live
> change.

## 1. Goals and non-goals

Goals:

- Automated issuance/renewal of server TLS for COPS-managed
  infrastructure through an internal ACME CA, with HA issuance and
  auditable policy.
- Preserve the existing `COPS Root CA` browser trust already distributed
  to onboarded users — **no re-enrollment event**.
- Keep DNS, PKI and the COPS application as separate failure domains.

Non-goals:

- Replacing the Agent CA / Management CA fleet-mTLS trust domains.
- Becoming the authoritative DNS for `case.edu` or shadowing it.
- Public-CA replacement for `cops.case.edu` unless the institution
  approves a trust change.

## 2. Topology

```text
                 ┌─────────────────── institutional DNS ───────────────────┐
                 │  hpc-idm1t (192.168.223.207)  hpc-idm2t (192.168.216.41) │
                 │  Option B: hosts ca/pki-db*/pki-lb* records              │
                 └──────────────────────────────────────────────────────────┘
                                      │ A records
        ┌─────────────────────────────┼──────────────────────────────────┐
        │                             ▼                                  │
        │   ca.infra.cops.case.edu ──► DNS round-robin A records         │
        │                        {ca01, ca02}  (Proxmox HA restarts      │
        │                         a dead node's CT on a survivor)        │
        │                    ┌────────┴────────┐                         │
        │                    ▼                 ▼                         │
        │               ca01 step-ca      ca02 step-ca   (same logical   │
        │               (failover dom A)  (failover dom B)  issuing CA)  │
        │                    │                 │                         │
        │        loopback HAProxy sidecar :5432 → Patroni leader         │
        │                    └────────┬────────┘                         │
        │              ┌──────────────┼──────────────┐                   │
        │              ▼              ▼              ▼                   │
        │        pki-db01        pki-db02        pki-db03                │
        │        Patroni+PG16    Patroni+PG16    Patroni+PG16            │
        │        etcd ────────── etcd ────────── etcd  (DCS, 3-node)     │
        │              (3 distinct failure domains — see §7)             │
        └──────────────────────────────────────────────────────────────────┘

  Offline: COPS Root CA (existing, /var/lib/cops-pki) — ceremony custody,
           signs only COPS Infrastructure Issuing CA + reissues/CRLs.
```

## 3. Naming plan (proposed — DNS approval required)

| Name | Record | Target | Notes |
| --- | --- | --- | --- |
| `ca.infra.cops.case.edu` | A×2 | ca01+ca02 IPs | Deployed: DNS round-robin ACME/CA endpoint, TTL 60 s. `ca.cops.case.edu` can CNAME/A to the same pair. |
| `ca01.cops.case.edu` | A | `〈CA01_IP〉` | step-ca node A |
| `ca02.cops.case.edu` | A | `〈CA02_IP〉` | step-ca node B |
| `pki-db01..03.cops.case.edu` | A | `〈DB01..03_IP〉` | Patroni members |
| `pki-lb01/02.cops.case.edu` | A | `〈LB01..02_IP〉` | HAProxy+keepalived |
| `dns01/02.cops.case.edu` | A | `〈DNS01..02_IP〉` | **Option A only** — conditional on delegation |

If the institution prefers, the same names may live under an internal
zone (e.g. `pki.mgmt.cwru.edu`) instead of under `cops.case.edu` — the
endpoint name `ca.cops.case.edu` can still CNAME to it. The design does
not otherwise depend on which zone holds the records.

## 4. PKI hierarchy

```text
COPS Root CA            (EXISTING — reuse; RSA-4096 per /var/lib/cops-pki;
  │                      becomes offline-ceremony-only; ~10y+ remaining
  │                      validity; fingerprint already distributed)
  └── COPS Infrastructure Issuing CA   (NEW intermediate; RSA-3072 or
        │                               ECDSA P-384; 5-year; pathlen 0;
        │                               nameConstraints = permitted
        │                               cops.case.edu subtree + approved
        │                               internal names)
        ├── leaf: cops.case.edu (+SANs)          7 days, serverAuth
        ├── leaf: ca.cops.case.edu …             7 days
        ├── leaf: *.approved-internal           restricted via policy
        └── leaf: proxmox hosts, monitors, etc.
```

- **Issuing identity is logical, not per-node:** `ca01` and `ca02` run the
  same `ca.json` with the **same intermediate cert and key** (or the same
  key wrapped in an approved KMS/HSM). Issued certs are interchangeable;
  both CAs serve the same ACME directory.
- **Root stays offline.** The only online-custody operations are the
  intermediate-signing ceremony, intermediate reissue (≈ every 4.5 y),
  optional CRL signing, and disaster recovery. See
  `pki/root-ca/README.md`.
- **The Agent CA / Management CA are not part of this chain** and are not
  re-anchored under the root — they are client-identity issuers for a
  different protocol (agent mTLS). Cross-signing them would widen, not
  narrow, risk.

## 5. Certificate policy (initial targets)

| Parameter | Value | Enforcement |
| --- | --- | --- |
| Leaf validity | 168 h (7 d) | step-ca `claims.defaultTLSCertDuration`/`maxTLSCertDuration` + provisioner |
| Renewal point | ≈ ⅔ life (day ~4.7) | client timer (`step ca renew` daily, renews under ⅓ remaining) |
| Key types | RSA ≥3072 or ECDSA P-256/P-384 | policy `allow: rsa:3072+, ecdsa` (step-ca key-type policy where supported; else documented CP) |
| SAN | required, DNS names | provisioner policy + client CSR |
| Wildcards | deny by default; explicit per-name allowance via a separate restricted provisioner | `policy.x509.wildcards: deny` default; `internal-wildcard-acme` provisioner for approved names only |
| Namespace | `*.cops.case.edu`, `cops.case.edu`, explicit approved internal FQDNs | step-ca provisioner `policy.x509.allow.dns`/`deny` (all else denied) |
| Wildcard challenge | DNS-01 only | provisioner `challenges: [DNS-01]` |
| Revocation | short-lived certs = primary mitigation; no CRL/OCSP on leaves | CP documents this accepted residual |
| EKU | serverAuth only for service certs | provisioner/policy |

## 6. Issuance path

```text
client (step/acme.sh/certbot) ──ACME──► https://ca.cops.case.edu/acme/internal-acme/directory
      challenge HTTP-01 | DNS-01 | TLS-ALPN-01
      ──► issued leaf+intermediate chain ──► install ──► reload ──► verify ──► (fail ⇒ rollback + alert)
```

- HTTP-01: the CA nodes must reach `:80` on the requester (firewall rule
  `ca01/ca02 → *:80` scoped to managed segments).
- DNS-01: client-side API updates against the authorized DNS (Option A:
  Technitium API; Option B: institutional DNS update mechanism — only if
  the institution provides one; otherwise wildcards stay manual or are
  avoided).
- TLS-ALPN-01: `:443` reachability to the requester — used where HTTP-01
  is undesirable (e.g. on the CA LB itself).

## 7. Failure-domain design (two physical hosts today)

| Component | Instances | Placement rule | Residual risk |
| --- | --- | --- | --- |
| step-ca | ca01, ca02 | one per Proxmox host (mgm1, mgm2); Proxmox HA restarts a lost CT on a survivor | Host loss removes one CA — DNS RR clients retry the surviving A record |
| pki-lb | *(not deployed)* | — | Superseded: Proxmox HA CT failover + DNS round-robin; keepalived/HAProxy design retained below as an alternative |
| Patroni+PG | db01, db02, db03 | db01→mgm1, db02→mgm2, **db03→third fault domain (`cops-ai` or a small VM/CT elsewhere; an etcd witness is acceptable only if a full member is not)** | Two hosts cannot give three independent domains — honest limitation |
| etcd (DCS) | 3 | co-located on db nodes | quorum survives 1 member loss |
| Technitium (Option A) | dns01, dns02 | one per host | Option B needs none |
| Prometheus | 1 (+federation optional) | anywhere | Alerting gap ≠ issuance gap |

Deployed decision (operator): **no dedicated LB tier** — availability is
Proxmox HA (`ha-manager`, all seven infra CTs enrolled and `started`)
for node-loss recovery, plus `ca.infra.cops.case.edu` DNS round-robin
(two A records, TTL 60 s) for endpoint selection. ACME clients retry the
surviving address naturally; both CAs share one issuing identity and one
PostgreSQL state store, so either endpoint is equivalent. The VRRP/HAProxy
option below remains documented should a single-IP endpoint ever be
required (e.g. a client that cannot follow DNS RR or cert-pinning rules
that demand one address).

## 8. Database design

- PostgreSQL 16 + Patroni 3.x + etcd 3.5 (3-node DCS on the DB members).
- step-ca `db.type: postgresql`. The CA needs only its small
  cert-metadata DB (`step` tables); the DCS leader is the single writer.
- **Reconnect strategy:** each CA node runs a loopback HAProxy sidecar
  `127.0.0.1:5432` → Patroni leader, health-checked by
  `GET http://<dbN>:8008/primary` (`http-check expect status 200`).
  Rationale: deterministic leader routing regardless of step-ca's SQL
  driver; no central DB proxy SPOF. Alternative (verify against
  installed step-ca version): libpq/pgx multi-host
  `host=db01,db02,db03 target_session_attrs=read-write` in `dataSource`
  — drop the sidecar only if the driver demonstrably honors it.
- DB transport is TLS with certs issued by the infrastructure CA
  (bootstrap exception: initial DB certs are signed by the offline root
  during the root ceremony so the DB can exist before the CA does; they
  convert to ACME renewal afterwards).
- Backups: `pgBackRest` (or `pg_basebackup`+WAL archive minimum) to
  encrypted storage outside the DB nodes; quarterly restore test in the
  DR runbook.

## 9. Load balancer — superseded by Proxmox HA + DNS RR

*Not deployed.* Operator decision: Proxmox `ha-manager` CT failover plus
`ca.infra.cops.case.edu` round-robin replace the VRRP VIP. The design
below is retained as the documented alternative if a single-IP endpoint
is ever mandated.

- `haproxy` ≥2.8 LTS on lb01/lb02: `mode tcp`, `option ssl-hello-chk` +
  `check-ssl verify required ca-file root.crt sni str(<backend>)` —
  verifies the backend's CA-issued cert identity (no TLS bypass) while
  staying a pure passthrough.
- `keepalived` VRRP, `virtual_router_id` unique on the segment, `nopreempt`
  optional per ops preference; `track_script` on `haproxy` health.
- Stats/health ports bound to management network only, auth required.

## 10. Trust distribution

- `ca_trust` Ansible role installs the **root public cert only**
  (`cops-root-ca.pem`), verified against a pinned SHA-256 fingerprint
  variable before install; then `update-ca-certificates` (Ubuntu/PVE) or
  `update-ca-trust extract` (RHEL). Idempotent, tagged, audited.
- App-specific stores (Java keystores, browser policies, containers) get
  their own documented path — never the private key.
- Rotation: new root installed alongside old (`add_trust` before
  `remove_trust`); removal is a separate change after rollover proven.

## 11. Security model summary (full detail: `security-model.md`)

- step-ca: dedicated `step` user, `systemd` hardening
  (`NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`,
  `PrivateTmp`, `RestrictAddressFamilies`, `CapabilityBoundingSet=`),
  0600 secrets under `/etc/step-ca/secrets`, 0700 state under
  `/var/lib/step-ca`.
- Issuance authorization: ACME + policy allowlist; admin access to CA
  nodes restricted to the PKI admin group via existing institutional
  auth; every issuance logged (`step-ca` audit) + DB row (cert table) +
  forwarded to journald → existing log model.
- No secrets in git, metrics, or alert payloads — only serials,
  fingerprints, expiry.

## 12. Relationship to existing COPS HA

- The existing `cops-serve-hold` NFS-flock single-writer model keeps the
  *application* single-active. The new PKI stack is deliberately
  **active-active at the issuance layer** (two step-ca, Patroni
  single-writer) — CA availability must not inherit the app's
  single-active behavior or its NFS dependency.
- The PKI stack must be **operational when COPS is down** — it issues
  certs for the COPS frontend itself, so it can never depend on
  COPS services (registry, auth, API) to run. COPS UI consumes its
  status read-only.

## 13. Rollout sequence (maps to §17 of the program)

| Stage | Action | Gate |
| --- | --- | --- |
| 1 | Discovery (this doc set) | done |
| 2 | Design approval + DNS/institutional answers | operator sign-off |
| 3 | Build artifacts (`infrastructure/`) + fixture tests | local suite green |
| 4 | Isolated lab deploy (VMs/containers on `cops-mgm2` or lab) | all §15 tests pass |
| 5 | Pilot: 1 Ubuntu, 1 RHEL, 1 noncritical PVE endpoint | renewal proven |
| 6 | Gradual production enrollment; `cops.case.edu` leaf→intermediate+fullchain last, with verified rollback | per-service evidence |
| 7 | Hardening review, DR exercises, docs final | acceptance matrix |

## 14. Repository layout

`infrastructure/` holds all deployable artifacts; `docs/infrastructure/`
holds design/ops documentation. See `infrastructure/README.md` for the
apply order. All artifacts are **templates** — environment values live in
`infrastructure/ansible/inventories/*/group_vars` (non-secret) and in
approved secret stores (never git).
