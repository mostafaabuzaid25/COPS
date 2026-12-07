# Remediation Plan

Status: IN REVIEW. Priorities are ordered by demonstrated risk and dependency.

1. **F-001:** add a regression fixture that exercises the real inventory projection; restrict OOB routing to operator-authoritative addresses; preserve diagnostic agent metadata; verify alias conflict and missing-address behavior.
2. **F-002:** remove the agent-side in-band IPMI invocation and any now-unused parser/provider branch; update the agent test to enforce zero IPMI execution; keep OOB FreeIPMI service behavior covered by stubs.
3. **F-003:** determine the supported appliance EL release, align base media, RPM closure stamp and installroot releasever, then run staging, full build, isolated boot and setup tests when their prerequisites exist.
4. **F-004:** validate exact owner-only permissions, add positive and negative mode tests, and keep the check read-only.
5. **F-005:** update stale SEL UI copy to describe the actual OOB action and its failure states.
6. Unblock regression execution in the isolated sandbox without bypassing fixture guards; correct browser traversal helper and create/maintain baselines only from an approved fixture source.
7. Continue source/API/schema/dependency/license/accessibility/portability review; add only measured architecture or performance changes.

No production deployment, canary, real hardware action, destructive database operation, or push is included.
