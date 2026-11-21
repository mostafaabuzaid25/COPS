# Security Model

> Alignment: control choices map to CIS Controls v8 IG2 and NIST
> SP 800-53 families where noted. This is an alignment statement, not a
> compliance claim — no audit establishes certification.

## Assets and custody

| Asset | Custody | Protection |
| --- | --- | --- |
| `COPS Root CA` private key | Offline media, encrypted (LUKS or age/gpg), ≥2 copies, 2-person control | Ceremony-only use; never on a network host after ceremony |
| `COPS Infrastructure Issuing CA` key | ca01 + ca02 `/etc/step-ca/secrets` 0600 `step:step` (or approved KMS/`step kms` envelope where available) | Filesystem + service isolation |
| step-ca DB credentials | `/etc/step-ca/secrets/db.password` 0600 | `scram-sha-256`, least-privilege `step` role |
| ACME/JWK admin tokens | PKI admin secret store | never git |
| LB/API tokens (Technitium, HAProxy stats) | per-host 0600 files | mgmt-network bound listeners |
| Enrollment of the root on clients | fingerprint-pinned distribution | SHA-256 check before install |

## Service hardening (systemd — applied by `step_ca` role)

```ini
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/step-ca /etc/step-ca
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=CAP_NET_BIND_SERVICE   # only to bind :443
AmbientCapabilities=CAP_NET_BIND_SERVICE
LockPersonality=true
RestrictRealtime=true
ProtectKernelModules=true ProtectKernelTunables=true ProtectControlGroups=true
SystemCallFilter=@system-service
MemoryDenyWriteExecute=true   # dropped if the Go runtime objects — tested in lab
```

Same posture for `patroni`, `haproxy`, `keepalived`, `etcd`, `technitium`
units — least privilege per unit; DB nodes additionally
`ProtectSystem=strict` with `ReadWritePaths=/var/lib/postgresql
/var/lib/patroni /var/lib/etcd`.

## Network segmentation

| Flow | Source → Dest : port | Notes |
| --- | --- | --- |
| ACME clients | managed nets → `〈VIP_CA〉` :443 | public surface |
| HTTP-01 validation | ca01/ca02 → requester :80 | scoped to managed segments |
| TLS-ALPN-01 | ca01/ca02 → requester :443 | scoped |
| DNS (opt A) | clients → dns01/02 :53 tcp+udp | authorities also need :53 to each other for zone sync |
| Patroni API | ca/lb/mon → db :8008 | mgmt net only |
| PostgreSQL | ca → db :5432 (via local sidecar) | `hostssl` + scram |
| etcd peer | db ↔ db :2380; client :2379 | mgmt net only, mTLS |
| Patroni→etcd | db → db :2379 | client certs |
| HAProxy stats | mon → lb :8404 | mgmt only + auth |
| Technitium admin | ops → dns :5380 | mgmt only + API token |
| Monitoring scrape | prometheus → all :exporter-ports | mgmt only |
| Logs | all → journald/syslog → central | existing model |

Firewalls: `nftables`/`firewalld` default-deny inbound per host with the
table above as the only allows — implemented in each role's
`tasks/firewall.yml` (Ubuntu `ufw`-free nftables rules; RHEL `firewalld`
service-rich rules).

## Administrative access

- PKI admin operations (root ceremony, policy change, JWK token mint):
  institutional-authenticated operators, sudo-scoped commands, audit
  logged. MFA where the institutional IdM provides it.
- Policy or trust-anchor changes in the COPS UI (if later surfaced):
  existing `admin`-level capability + `cops_audit_log` — never a new
  auth path.
- step-ca remote management (`step ca admin`) is **disabled**; all
  administration is on-host config + restart.

## Issuance abuse controls

- Provisioner policy allowlist + intermediate `nameConstraints`
  (defense in depth — a policy bug cannot exceed the constraint).
- Wildcards: separate provisioner, DNS-01 only, named allow-list.
- ACME account keys are per-service; replay protection is ACME nonce
  (protocol-level).
- Rate limiting: step-ca `authority.claims` limits + HAProxy conn limits
  on the VIP + per-service renewal timers.

## Short-lived cert posture (accepted residual)

7-day leaves with automated renewal make revocation largely unnecessary:
exposure window ≈ remaining validity. Accepted residual documented; if a
long-lived exception is ever granted it must carry CRL/OCSP support —
none is granted by default.

## Audit surface

| Event | Where |
| --- | --- |
| issuance (serial, CN, SAN, account) | step-ca DB + journald + forwarded logs |
| renewal outcome | `cops-pki` syslog tag + textfile metrics |
| trust-anchor install/change | `cops-ca-trust` tag + ansible audit |
| policy/config change | git + ansible diff + audit log |
| root ceremony | signed paper/electronic ceremony log (2-person) |
| Patroni failover | patroni log + etcd events + alert |

No private keys, passwords, or tokens may appear in any of these —
asserted by `infrastructure/tests/test-no-secrets.sh` (greps shipped
artifacts for PEM blocks, inline passwords, `sslcert` key paths into
world-readable locations).

## Emergency: intermediate compromise

1. `pki-lb` — stop both CAs (`systemctl stop step-ca` on ca01/02;
   issuance halts, served certs remain valid).
2. Root ceremony host — revoke/suspend issuing CA (issue CRL if
   published points exist; record in ceremony log).
3. Issue **replacement intermediate** from the root (new key).
4. Redeploy step-ca with new intermediate; force-renew all leaves
   (`step ca renew --force` fleet pass via `acme_client` role,
   `serial: 20%` batches).
5. Post-incident review; update policy/allowlist.

Because leaves are 7-day, the maximum exposure after cutover is the
renewal lag, not the cert lifetime.
