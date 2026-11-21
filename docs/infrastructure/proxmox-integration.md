# Proxmox Integration

## Boundary — what we do and do not touch

Proxmox VE keeps **two** certificate systems:

1. The **cluster-internal PKI** (`/etc/pve/priv/`, `pvecm` auth,
   `pve-root-ca.pem`, node ssh certs, qemu/vnc tickets) — **never
   touched**. It is not TLS for browsers and replacing it breaks the
   cluster.
2. The **external web/API cert** served by `pveproxy` on `:8006`
   (`/etc/pve/nodes/<node>/pveproxy-ssl.{key,pem}`) — this is the only
   thing this project replaces, and only through the supported
   interface.

## Supported interface

Per node, as root:

```bash
pvenode cert set /etc/cops-pki/leaf.pem /etc/cops-pki/leaf.key --restart 0
systemctl reload pveproxy
openssl s_client -connect <node>:8006 -servername <node>.〈zone〉 \
  -CAfile /etc/ssl/certs/cops-root-ca.pem -verify_return_error </dev/null
```

`pvenode cert set` validates the pair, writes the managed files with
correct ownership and leaves cluster auth untouched. `--restart 0`
keeps control of the reload timing so verification can gate it; the
documented alternative is Proxmox's own ACME integration — we do **not**
use it for this PKI (it targets public ACME with its own account model;
one certificate-management authority per endpoint is the rule, and the
authority here is COPS PKI).

## Automation

`infrastructure/ansible/roles/proxmox_tls` implements, per node:

1. Ensure node FQDN + `pve` SANs are allowed by CA policy.
2. Obtain a leaf (ACME TLS-ALPN-01 against :8006-bound interface where
   reachable; otherwise CSR → CA sign → deliver — the role supports both
   `proxmox_tls_mode: acme|csr`).
3. `pvenode cert set` → `systemctl reload pveproxy`.
4. Verify `:8006` chain to the root + hostname (`verify-tls.sh`).
5. Rolling: `serial: 1` across the Proxmox group — a failed node stops
   the batch; prior nodes already verified (forward-only, no bulk
   revert; rollback is per-node `pvenode cert set` of the previous pair
   stored under `/etc/cops-pki/.backup/`).

## Behavior during CA outage / restarts

- Renewal happens at ~day 4.7 of 7 — a 2-day CA outage still leaves
  margin; alerts fire long before expiry.
- `pveproxy` restart does not re-fetch the cert — disk material only.
- If the CA is down at `pvenode cert set` time, the node keeps its
  current (still-valid) cert: acquisition and installation are separate
  steps; the role never installs a stale/expired candidate (checked via
  `openssl x509 -checkend 172800`).

## Cluster notes

- PVE cluster joins/quorum/PMG tickets are unaffected — they use the
  internal PKI.
- Certificate SANs must include every name admins use to reach the node
  (short name, FQDN, IP if used) — same SAN discipline as elsewhere.
- `cops-mgm1`/`cops-mgm2` UI certs are pilot candidates **only after**
  the lab-stage evidence exists; pveproxy reload drops active web
  sessions, so reloads are staged per node, never simultaneous.
