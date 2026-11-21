# PKI artifacts

Design: `docs/infrastructure/pki.md` and `architecture.md` §4–6.

```text
pki/
  certificate-policy.md   CP/CPS-lite — the issuance contract
  root-ca/                ceremony runbook + reference openssl config
  intermediate-ca/        ceremony inputs (csr.cnf, signing profile)
  smallstep/              ca.json.tmpl, step-ca.service, bootstrap.sh
  policies/               issuance policy (mirrored into ca.json by role)
  acme/                   client renewal units + deploy hooks + wrapper
  trust/                  root-anchor install/fingerprint helpers
  tests/                  executable fixture tests (no production targets)
```

Order: ceremony (root-ca) → db → step-ca (smallstep + bootstrap.sh) →
LB → policy live → trust distribution → acme clients.
