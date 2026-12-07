# Agent Review

Status: IN REVIEW. No agent was installed, updated, or contacted during this audit.

## Initial evidence

`packaging/pypi/cops-agent/pyproject.toml` declares Target Agent version `1.3.31`; the repository also contains `agent/cops_agent/` and `agent/cops_updater/`. Current repository policy requires API-first telemetry and forbids in-band IPMI. F-002 is a confirmed conflict with that contract.

## Remaining lifecycle checks

Installation idempotence, supported distro/architecture matrix, enrollment authentication, offline buffering, heartbeat freshness, resource caps, version compatibility, artifact signatures, update rollback, uninstall/recovery, and central-service outage behavior need isolated tests and published support evidence. The current repository rollout policy prohibits canary stages; no canary or live-node test will be performed.
