# Certificate Issuance & Renewal Automation

## Client model

Per-service `step`-based renewal (smallstep client), systemd timer —
independent of the COPS frontend and of any interactive session.

```text
acme/step client  ──►  ca.infra.cops.case.edu/acme/internal-acme/directory
        │  (HTTP-01 | DNS-01 | TLS-ALPN-01)
        ▼
   leaf+intermediate ──► install 0600/0644 ──► reload hook ──► verify ──► alert on failure
```

Deployed endpoints (single-CA topology, 2026-11-22):

- `https://ca.infra.cops.case.edu/acme/internal-acme/directory` —
  HTTP-01 / DNS-01 / TLS-ALPN-01.
- `https://ca.infra.cops.case.edu/acme/internal-wildcard-acme/directory` —
  DNS-01 only, for `*.` names.
- Issuance policy allows `cops.case.edu`, `*.cops.case.edu`
  (single-level), `*.infra.cops.case.edu`; the intermediate's
  nameConstraints ceiling is `cops.case.edu` + `mgmt.cwru.edu`, no IP
  SANs.
- Client prerequisites: trust the COPS Root CA (`ca_trust` role), and
  resolve `ca.infra.cops.case.edu` via internal DNS `192.168.196.200`
  (dns01) — on the mgmt LAN this is automatic for stack CTs.

Artifacts: `infrastructure/pki/acme/` (unit templates + deploy hooks),
`infrastructure/ansible/roles/acme_client`.

## Challenge selection

| Service shape | Challenge | Reason |
| --- | --- | --- |
| Web services reachable on :80 (nginx, internal apps) | HTTP-01 | simplest, no DNS API needed |
| Wildcards (approved only) | DNS-01 | ACME requirement; needs DNS update channel — Option A: Technitium API token; Option B: institution-provided mechanism or manual |
| Services that cannot expose :80 (e.g. pveproxy-bound hosts) | TLS-ALPN-01 | :443-only validation |
| Proxmox nodes | TLS-ALPN-01 or manual CSR + `pvenode cert set` | see `proxmox-integration.md` |

The CA nodes must reach the requester on the challenge port — firewall
change requests are part of onboarding a service (`operations-runbook.md`
"enroll a service").

## Renewal unit pattern

- `cops-cert-renew@<name>.timer`: `OnCalendar=daily`, `RandomizedDelaySec=1800`.
- Service runs `step ca renew --force` only when <⅓ validity remains
  (step enforces this natively for its own certs; the wrapper checks
  `openssl x509 -checkend` for acme.sh/certbot-managed leaves).
- Deploy hooks: `reload-nginx.sh`, `reload-pveproxy.sh`,
  `reload-postgres.sh`, `reload-haproxy.sh` — each does
  `verify-then-reload`, never reload-then-hope.
- Failure ⇒ `OnFailure=` → `cops-pki-alert@%n.service` (mail/notification
  hook + Prometheus textfile marker); repeated failure escalates via
  Alertmanager `renewal_failing` alert.

## Concurrency / overwrite safety

- One renewer per (host, cert-name): the systemd unit is the mutex —
  `ConditionPathExists` + `flock` inside the wrapper
  (`infrastructure/pki/acme/renew-cert.sh` takes a lock in
  `/run/cops-cert-renew/<name>.lock`).
- Keys are written `0600 root:<svc>` to `*.new`, `mv -T` atomic replace,
  then `restorecon`/ownership before reload — readers never see a
  partial file.
- Two hosts must never share a key output path; each host requests its
  *own* leaf for its own name (SAN'd service name + node name where
  needed). Shared service certs (e.g. `ca.cops.case.edu` on both CA
  nodes) are distributed by the PKI admin path, not by two racing
  renewers — documented per-service in the runbook.

## Rollback

- Wrapper keeps the previous `key+crt` in
  `<certdir>/.backup/` (mode 0700). Post-reload verification
  (`openssl s_client` + service health check) failure restores backups
  and reloads again, then alerts.
- `verify-tls.sh <host:port>` is the single verification command used by
  every hook.

## Metadata (no secrets)

Renewal records appended to `/var/log/cops/pki-renewals.log` (via logger
`-t cops-pki`): hostname, CN, serial, fingerprint, notAfter, result.
Private keys are never logged — including in failure paths.

## Enrolled service inventory (initial)

| Service | Endpoint | Challenge | Reload |
| --- | --- | --- | --- |
| COPS frontend (production cutover LAST) | `cops.case.edu` :443 | TLS-ALPN-01 or HTTP-01 at LB | `nginx -s reload` |
| COPS internal API/mgmt edge | `〈mgmt edge name〉` | HTTP-01 | `systemctl reload cops-hpc-ops-api` (evaluated per unit) |
| Internal reverse proxies | per service | HTTP-01 | nginx |
| Proxmox web | `pve:8006` | TLS-ALPN-01 / CSR | `pvenode cert set` + `systemctl reload pveproxy` |
| Prometheus/Alertmanager/Grafana | internal FQDNs | HTTP-01 | per-service reload |
| step-ca itself | `ca.cops.case.edu`, `ca01/02` | bootstrap from root → then ACME | step-ca restart-safe reload |
| Patroni/PostgreSQL transport | `pki-db0*` | bootstrap from root → ACME | `reload postgres` + Patroni REST cert |
| etcd transport | `pki-db0*` | bootstrap from root → ACME | etcd rolling restart — sequenced, quorum kept |

The **bootstrap loop**: DB/etcd/CA-node certs needed *before* the CA
exists are issued once by the offline root during the ceremony (marked
`bootstrap` in `infrastructure/pki/intermediate-ca/README.md`), then
enter normal ACME renewal.
