# Trust Distribution — installing `COPS Root CA` on managed hosts

## Scope

Install the **public root certificate only** on managed Linux hosts so
that internal endpoints presenting `COPS Infrastructure Issuing CA`
chains validate. Private keys never leave custody — nothing under
`/var/lib/cops-pki/private` or `/etc/step-ca/secrets` is ever
distributed.

## Existing channel (already in production)

COPS already distributes `cops-root-ca.pem` to *users* via onboarding
mail with a SHA-256 fingerprint verification step
(`R/notification_templates.R`, `https_ca_onboarding.txt`). The Ansible
path below covers *managed hosts* — the same fingerprint-pinning rule
applies: a root is never installed without verifying its fingerprint
against a value held in a separate, trusted channel.

## Mechanism (Ansible `ca_trust` role)

| Platform | Anchor dir | Commit command |
| --- | --- | --- |
| Ubuntu 24.04 / Proxmox VE | `/usr/local/share/ca-certificates/cops-root-ca.crt` | `update-ca-certificates` |
| RHEL 9/10 | `/etc/pki/ca-trust/source/anchors/cops-root-ca.pem` | `update-ca-trust extract` |

Role behavior (see `infrastructure/ansible/roles/ca_trust`):

1. Fetch root PEM from a pinned artifact path/URL (not from the CA
   directly — bootstrap fetch uses an out-of-band artifact to avoid
   trust-on-first-use).
2. `openssl x509 -fingerprint -sha256` compared to
   `ca_trust_expected_fingerprint` (group var, reviewed value).
   Mismatch ⇒ hard fail before any install.
3. Install mode 0644; run the platform update command only when content
   changed (handler).
4. Record the event: `logger -t cops-ca-trust` + Ansible `changed` —
   trust changes are auditable.

## Trust scope

- The role installs into the **system** store by default
  (`ca_trust_scope: system`). App-scoped stores (Java keystore, a
  service's own bundle, container images) are separate role invocations
  with `ca_trust_scope: app` + `ca_trust_app_bundle` — keeping the
  namespace explicit.
- The COPS Root CA must **never** land in the Agent CA / Management CA
  verification paths (`agent_ca_dir`, `mgmt_ca_dir` consumers) — those
  are distinct trust domains and mixing them would break the issuer-CN
  separation the agent transport relies on.

## Rotation

1. New root generated in ceremony → fingerprint published out-of-band.
2. `ca_trust` runs with `ca_trust_roots: [old, new]` — additive phase
   (both trusted; intermediates may chain to either).
3. After every service presents a new-chain leaf and verification is
   green fleet-wide, a second run removes the old anchor
   (`ca_trust_roots: [new]` + `ca_trust_remove_stale: true`).
4. Removal is a **separate change window**, never bundled with addition.

## Container trust

For container images: bake the PEM at build time or mount
`/etc/ssl/certs/cops-root-ca.pem` read-only at runtime; never `curl |
tee` a root into a running container unpinned — the same fingerprint
check applies. Runtime mounts are preferred for images we don't rebuild
(Prometheus, exporters).

## Audit

Every run logs: host, fingerprint verified, scope, result. Fleet-wide
"untrusted host" discovery is `verify-tls.sh --all` (SSH-loop variant
used by an operator, not an automated fleet probe).

## Deployed state (mgmt fabric)

As of 2026-11-22 the fingerprint-pinned COPS Root CA is installed via
`ca_trust` + `playbooks/trust.yml` on: dns01, pki-db01, ca01, and all
three Proxmox nodes (cops-mgm1/2/3, in the inventory `proxmox` group —
enrolled serially, PVE nodes are host-critical).

Each mgm node's resolver is `192.168.196.200` (dns01) primary with
`192.168.207.215` (mgmt gateway) fallback, set via
`pvesh set /nodes/<n>/dns`. With dns01 primary they see the split-horizon
`cops.case.edu` zone → `192.168.216.44` and verify the internal chain
against the installed anchor; cluster node names resolve from
`/etc/hosts` so dns01 loss cannot break cluster naming.

Verified: `cops.case.edu` → `192.168.216.44`,
`curl https://cops.case.edu` → HTTP 200 `ssl_verify_result=0`,
issuer `COPS Infrastructure Issuing CA` on cops-mgm1/mgm3; mgm2 verifies
identically via `ca.infra.cops.case.edu` (its `.216.44` ARP is a
separate fabric fault, not a DNS/trust issue).

## Public vhost re-cert (2026-11-22)

`cops-public.conf` (`129.22.101.136:443`, `ServerName cops.case.edu`)
now serves `/etc/cops/ssl/cops.case.edu.internal.{crt,key}` — the new
leaf+intermediate fullchain — replacing the old `COPS Root CA`-signed
leaf. Old files remain in `/etc/cops/ssl/` untouched: rollback = revert
the two `SSLCertificate*` lines + `systemctl reload apache2`.

Effect: any client that imports the pinned COPS Root CA (new hierarchy)
gets trusted `https://cops.case.edu` on **both** paths — public
`.136` (institutional/VPN) and internal `.216` (dns01 split-horizon).
Clients trusting only the OLD root no longer verify the public vhost.
The old root material (`/var/lib/cops-pki`) was not found on cops/hpcmgmt1/
lab4t — its signing key may be unrecoverable; the old leaf (exp Sep 2027)
cannot be re-issued if so.
