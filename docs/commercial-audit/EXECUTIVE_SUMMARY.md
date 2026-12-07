# COPS Commercial Readiness Audit

Status: IN REVIEW — not a commercial-readiness certification or release approval.

Audit baseline: `main` at `61775d4f692da3605151dd9d7f439e6a5d376252`, clean at intake. Scope includes the full tracked repository, not only application code. The first inventory found 5,583 tracked files across R, Python, JavaScript/TypeScript, shell, configuration, packaging, tests, documentation, and agent skill bundles. See `audit-manifest.csv`.

## Initial conclusion

COPS has substantial operational functionality and existing controls: API-first collection, a registry-backed placement model, server-side capability checks, isolated fixture tests, a staged appliance payload, and documented trust boundaries. This is not enough evidence to call it commercially distributable. The full source, security, dependency, licensing, accessibility, performance, installation, upgrade, and recovery reviews are still in progress.

Commercial release is currently blocked by at least:

1. OOB endpoint resolution can accept an agent-reported BMC hint through the inventory projection.
2. The Target Agent has an in-band `ipmitool -I open lan print` detection path despite the repository's OOB-only hardware boundary.
3. The appliance build declares EL9 media while the staged RPM bundle and install default identify releasever 8; compatibility has not been proven.
4. The broad regression harness did not execute tests because bubblewrap failed to initialize, and browser coverage is not complete.
5. Third-party license/ownership review, a complete SBOM, authenticated release fingerprint, installation/upgrade/restore evidence, and commercial portability evidence are outstanding.

No production node, BMC, deployment, customer environment, or live API was touched. The current repository rules prohibit canary stages; this conflicts with the requested generic canary requirement and is recorded as a policy constraint rather than implemented.

## Evidence boundary

The prior isolated audit recorded targeted fixture passes, a 49/49 ISO staging test, a 550-assertion whole-app run at an incomplete cutoff, 101 missing-baseline failures, one desktop Config traversal-driver timeout, and a regression runner startup failure (`bwrap: pivot_root: Invalid argument`). These do not establish full application correctness, ISO bootability, production behavior, or formal compliance.

Detailed findings and remaining evidence are in the companion reports. Do not interpret `IN REVIEW`, a passing subset, or a staged payload as `VERIFIED`, `DEPLOYED`, or `PRODUCTION READY`.
