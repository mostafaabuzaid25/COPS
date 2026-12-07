# Security Audit

Status: IN REVIEW. This review is not an OWASP ASVS assessment, NIST assessment, penetration test, or certification.

## Confirmed technical findings

- **F-001 — OOB endpoint authority:** agent-reported BMC metadata can enter the endpoint-selection path through the effective inventory projection. Fix and retest the source-origin contract before any hardware operation is considered safe.
- **F-002 — in-band IPMI:** the Target Agent executes local `ipmitool -I open lan print`. This violates the current repository boundary and expands the agent's hardware-control surface.
- **F-004 — permission-check false pass:** the sanity predicate does not enforce exact owner-only file modes.

## Areas not yet assessed

Complete route-by-route authorization, CSRF/session-cookie behavior, tenant isolation, SSRF/path traversal/injection, agent enrollment and update integrity, key rotation, TLS trust behavior across reverse proxies, secret handling in logs/diagnostics, dependency advisories, retention, backup confidentiality, and security event coverage remain open.

## Framework handling

Controls will be mapped to applicable OWASP ASVS/API Security, NIST CSF/SP 800-171, and CIS controls only after product deployment boundaries and customer responsibilities are defined. This code review cannot establish organizational compliance. Institutional ownership, privacy, and redistribution questions require qualified counsel.
