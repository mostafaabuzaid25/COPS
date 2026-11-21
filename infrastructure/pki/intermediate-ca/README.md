# COPS Infrastructure Issuing CA

Signed by `COPS Root CA` in the ceremony documented in
`../root-ca/README.md`. This directory holds the non-secret ceremony
inputs only — the resulting `intermediate-ca.crt` is public and
deliverable; `intermediate-ca.key` is escrowed and installed on the two
step-ca nodes via the approved secret path (never git).

## Files

| File | Role |
| --- | --- |
| `csr.cnf` | CSR request profile (DN + basic CA extensions) |
| `sign-intermediate.cnf` | Root-side signing profile: pathlen:0, serverAuth EKU, nameConstraints ceiling |

## Bootstrap exceptions

During initial bring-up the CA cannot yet issue — these certificates
are signed **once by the root** in the same ceremony, marked
`bootstrap` in the ceremony log, then enter normal ACME renewal:

| Bootstrap leaf | SANs | Purpose |
| --- | --- | --- |
| `pki-db01/02/03` postgres server cert | node FQDN + localhost | PostgreSQL transport TLS before CA exists |
| `pki-db01/02/03` etcd peer/client cert | node FQDN + localhost | etcd mTLS before CA exists |
| `ca01/02` step-ca serving cert | `ca.cops.case.edu`, `ca01`, `ca02`, localhost | CA's own TLS endpoint; converted to ACME renewal after LB is up |

Everything else waits for the issuing CA — no other root-signed leaves
are permitted by policy.
