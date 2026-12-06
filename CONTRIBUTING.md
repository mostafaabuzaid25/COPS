# Contributing to COPS

Thank you for improving COPS. The project welcomes focused bug fixes,
documentation corrections, tests, and operationally safe features.

## Before opening a change

1. Read `AGENTS.md`, `global_rules.md` and `HANDOVER.md`. Work on `main` in the
   primary checkout, with isolated fixture state and coordinated file ownership;
   do not create branches/worktrees or automatically commit/push.
2. Keep credentials, live inventory, certificates, generated reports, caches,
   and notification recipients out of commits.
3. Preserve the cache-driven frontend: UI rendering must not run remote
   infrastructure commands.
4. Preserve independent Target Agent OS/Slurm, management-side OOB BMC and
   read-only SNMP evidence. Failures retain their source/freshness state;
   last-known-good data cannot become current success.
5. Put state-changing operations behind server-side authorization and audit
   logging.

## Verification

Run the checks appropriate to the change. The baseline is:

```bash
for file in R/*.R app.R; do
  Rscript --vanilla -e "invisible(parse('$file'))"
done
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-retired-assets.R
Rscript --vanilla tests/test-rule-engine.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-network-tree.R
Rscript --vanilla tests/test-network-flow.R
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-public-docs.R
node --check www/network-topology.js
node --check www/fetch-progress.js
node --check www/docs.js
node --check www/public-docs.js
```

Run the isolated browser harness and `./bin/cops-sanity-check` as well.
Classify environmental failures honestly; do not change real infrastructure
to force a test pass. Source verification has no live-node or canary stage.
Deployment/restarts require separate authorization. See
[Development](docs/development.md) for the current workflow.

## Pull requests

Describe the user-visible outcome, operational risk, rollback path, and tests.
Update documentation and diagrams whenever behavior or navigation changes.
Avoid unrelated formatting or generated-file churn.

Security vulnerabilities should not be filed publicly. Follow
[`SECURITY.md`](SECURITY.md).
