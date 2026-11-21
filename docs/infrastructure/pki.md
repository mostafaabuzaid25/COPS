# PKI Design — two-tier hierarchy on Smallstep

## Hierarchy (recap)

`COPS Root CA` (existing, offline-bound) → `COPS Infrastructure Issuing
CA` (new intermediate, on both step-ca nodes) → 7-day server leaves.

## Why reuse the existing root

Every onboarded COPS user already trusts `COPS Root CA`
(`cops-root-ca.pem` mailed with a SHA-256 fingerprint). Minting a new
root means a disruptive re-enrollment of every client. Reusing it makes
the trust change **additive**: clients keep trusting the same anchor and
validate a new intermediate in the presented chain.

Two consequences:

1. The **root key custody changes to offline** — the current host-file
   custody (`/var/lib/cops-pki/private/cops-server-root-ca.key` +
   passphrase file) is exactly what the program requires ending. The
   key is exported to encrypted offline custody during the ceremony and
   *removed* from the online host after verification (see
   `infrastructure/pki/root-ca/README.md`).
2. The server must present a **full chain** (leaf + intermediate) once
   leaves come from the intermediate — today only the leaf is served.
   `deploy/nginx` gets `ssl_certificate .../fullchain.pem`. Rollback =
   keep the previous cert files and `nginx -s reload`.

If the custodian refuses the ceremony (Q3 in discovery §8): mint a new
`COPS Infrastructure Root CA`, keep the old root untouched, and run a
trust-overlap migration (both roots trusted during transition). That is
the fallback path — more work, weaker outcome.

## Certificate profile

| Object | Subject | Key | Validity | Extensions |
| --- | --- | --- | --- | --- |
| Root | `O=CWRU, CN=COPS Root CA` | RSA-4096 (existing) | unchanged | CA:true (self-signed, existing) |
| Intermediate | `O=CWRU, CN=COPS Infrastructure Issuing CA` | RSA-3072 (default) or ECDSA P-384 | ~5 y | CA:true pathlen:0; EKU serverAuth; nameConstraints permitted `DNS:cops.case.edu` (+approved zones); SKI/AKI; CRL/AIA optional |
| Leaf | `CN=<fqdn>` + SANs | RSA-3072 or ECDSA P-256+ | 168 h | EKU serverAuth; SAN DNS (+IP only where needed, e.g. existing `192.168.216.44`) |

The intermediate's **nameConstraints** is the technical ceiling on
mis-issuance; the step-ca provisioner policy is the operational control.
Both are used — policy misconfiguration cannot exceed the constraint.

## step-ca configuration (verified schema targets)

`infrastructure/pki/smallstep/ca.json.tmpl` implements, for step-ca
v0.28.x:

- `address: ":443"` behind the LB; `dnsNames` includes `ca.cops.case.edu`,
  `ca01/02.cops.case.edu`, `localhost`.
- `root` = `COPS Root CA` cert; `crt`/`key` = intermediate pair;
  `federatedRoots: []`.
- `db`: `type postgresql`, `dataSource` pointing at
  `127.0.0.1:5432` (the loopback HAProxy sidecar → Patroni leader) with
  `sslmode=verify-full&sslrootcert` — credentials via env-expanded
  `$(STEP_DB_PASSWORD_FILE)` indirection, never inline.
- `authority.provisioners`: `internal-acme` (ACME; `claims` default/max
  168h; `challenges` [HTTP-01, DNS-01, TLS-ALPN-01]; `policy.x509`
  allow/deny) and `internal-wildcard-acme` (ACME, DNS-01 only,
  allow-listed wildcards, separate enablement).
- `authority.policy.x509`: `allow.dns` = `["cops.case.edu",
  "*.cops.case.edu", <approved internal names>]`, `deny` =
  `["**"]` catch-all semantics per step-ca policy rules,
  `allowWildCardNames: false` on the main provisioner.
- `authority.provisionerClaims`/global claims: `minTLSCertDuration 1h`,
  `defaultTLSCertDuration 168h`, `maxTLSCertDuration 168h` (renewals
  shorten, never lengthen), `disableRenewal: false`,
  `allowUnverifiedClaims: false`.

> **Version check before deploy:** step-ca config keys change across
> releases (e.g. `claims` vs `authority.claims`, policy field names).
> `infrastructure/pki/smallstep/bootstrap.sh` runs
> `step ca init --dry-run`-style validation and
> `step-ca --version` gating; the Ansible role asserts the tested
> version range before applying `ca.json`. Unverified keys are never
> shipped silently — config fails validation, not the deploy.

## Two nodes, one identity

Both CAs mount the same intermediate cert+key (delivered via the Ansible
secret path or an approved KMS). step-ca is stateless except for its DB
— shared PostgreSQL holds issued-cert metadata, so both nodes see the
same issuance history. Health endpoint `/health` is checked by the LB
with verified TLS.

## Issuance authorization

- ACME accounts are per-service; there is no separate approval UI — the
  *policy* is the authorization boundary.
- JWK provisioner tokens (for non-ACME manual issuance) exist only in
  the PKI admin secret store, never in git.
- Every issuance is in the step-ca DB + forwarded audit events.

## Short-lived cert risk posture

7-day leaves replace CRL/OCSP dependence: compromise exposure ≈ ≤7 d +
renewal skew. Accepted residual, documented in `security-model.md`. For
clients that cannot tolerate unpinned rotation, document per-service
exceptions — none expected for infra TLS.
