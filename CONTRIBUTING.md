# Contributing to COPS

Thank you for improving COPS. The project welcomes focused bug fixes,
documentation corrections, tests, and operationally safe features.

## Before opening a change

1. Create a branch from the current development branch.
2. Keep credentials, live inventory, certificates, generated reports, caches,
   and notification recipients out of commits.
3. Preserve the cache-driven frontend: UI rendering must not run remote
   infrastructure commands.
4. Preserve source independence: an IPMI, SSH, or Slurm failure must not erase
   the other collectors' last-known-good data.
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

Run `./bin/cops-sanity-check` on a deployed host. A warning exit can be
environmental; a failure must be resolved before release.

## Pull requests

Describe the user-visible outcome, operational risk, rollback path, and tests.
Update documentation and diagrams whenever behavior or navigation changes.
Avoid unrelated formatting or generated-file churn.

Security vulnerabilities should not be filed publicly. Follow
[`SECURITY.md`](SECURITY.md).
