# Release Blockers

Status: OPEN — no commercial release is authorized by this audit.

- ~~F-001 and F-002: hardware management trust boundary defects.~~ FIXED AND VERIFIED (see BUG_REGISTER / CHANGELOG 2026-12-07).
- F-003 residual: the code-level releasever enforcement is FIXED AND VERIFIED, but the staged `packaging/iso/rpms/` bundle is still stamped `releasever=8` — rebuild with `bin/cops-iso-deps --releasever 9` on a networked EL9 staging host before any ISO build. No full ISO or boot proof exists.
- F-006/F-007: full regression and whole-app browser evidence incomplete.
- No complete dependency/license review, signed SBOM, contributor/IP ownership review, supported platform matrix, security assessment, or customer-independent installation/upgrade/restore proof.
- No complete role-by-role authenticated browser session or deployed-revision fingerprint.
- Product-specific privacy, support, vulnerability-disclosure, incident-response, retention and service-level commitments are not yet established.

Repository policy also conflicts with the request's canary requirement: COPS currently prohibits canary nodes, stages and completion gates. This audit will use isolated fixtures only and will not implement or execute a canary.
