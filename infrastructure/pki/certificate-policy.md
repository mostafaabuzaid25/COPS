# COPS Certificate Policy (CP/CPS-lite)

Version 0.1 — effective when approved. This is the issuance contract
the technical controls enforce.

## 1. Hierarchy

`COPS Root CA` (offline) → `COPS Infrastructure Issuing CA` (online,
both step-ca nodes, identical identity) → end-entity TLS leaves.

The Agent CA and Management CA are separate trust domains outside this
policy.

## 2. Permitted namespace

Issuance is technically bounded by BOTH:

- Intermediate `nameConstraints`: `permitted DNS: cops.case.edu` +
  approved internal zone(s) recorded in `intermediate-ca/sign-intermediate.cnf`.
- step-ca provisioner policy allowlist (`policies/acme-policy.json`).

A name outside either boundary MUST NOT be issued; requests are denied
and logged. Wildcards: denied on `internal-acme`; allowed only through
`internal-wildcard-acme` (DNS-01) for the explicit names listed there.

## 3. Certificate profiles

| Object | Validity | Key | EKU |
| --- | --- | --- | --- |
| Intermediate | ~5 y | RSA-3072 / ECDSA P-384 | serverAuth |
| Leaf | 168 h ±5% | RSA ≥3072 or ECDSA P-256/384 | serverAuth only |
| Bootstrap leaves | 90 d | RSA-3072 | serverAuth |

Leaves MUST carry SAN; CN mirrors the primary SAN. IP SANs only for the
documented legacy addresses (e.g. `192.168.216.44`) — enumerated in the
policy `allow.ip` list, which stays empty until an address is approved.

## 4. Renewal

Automated, target ~⅔ elapsed (day ~4.7 of 7). Renewal never extends
past `maxTLSCertDuration`. `allowRenewalAfterExpiry: false` — expired
clients re-enroll (new ACME order), they do not "renew".

## 5. Authorization

- Issuance authority = provisioner policy + ACME possession of the
  service host's account key + challenge proof. There is no interactive
  approval channel.
- Policy edits: two-admin review, git-tracked, rolling restart.
- Root trust-anchor changes: ceremony + operator approval (and COPS
  admin capability where surfaced in the UI).

## 6. Revocation stance

Short-lived leaves are the primary revocation mechanism; no CRL/OCSP is
published for leaves. Intermediate compromise → emergency procedure in
`security-model.md`. Mis-issuance is an incident: quarantine affected
leaves by forced re-issuance and investigate the policy path that
admitted them.

## 7. Audit

Issuance, denial, renewal and policy-change events are auditable
(journald → centralized logs + CA DB). Secrets and private keys never
appear in audit records.

## 8. Compliance note

Controls align with CIS v8 / NIST 800-53 SC/IA/AU families. This policy
is an operational contract — it does not assert WebTrust/CA-B or any
formal compliance.
