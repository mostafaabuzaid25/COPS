# Development

> [← Back to README](../README.md)

## Repository map

```text
app.R                     Shiny composition and application server
R/                        source modules (auth, collection, UI, network, rules, reports)
bin/                      collection, service, notification, report, and auth CLIs
config/                   sample/base non-secret configuration
deploy/nginx/             server-authenticated HTTPS frontend template
deploy/systemd/           services, timers, and environment template
docs/                     public and operator documentation
docs/infographics/        published SVGs and Mermaid regeneration sources
reports/                  R Markdown/Quarto report templates and styles
tests/                    R and JavaScript-adjacent tests
www/                      browser assets, styles, topology components, email templates
archive/python/           inactive historical Python collector stubs
```

`R/app_sources.R` is the authoritative source order for modules loaded before
`app.R`. Preserve dependencies when adding or moving a source file.

## Development environment

Restore R dependencies from `renv.lock` according to project/site policy:

```bash
Rscript --vanilla -e 'install.packages("renv")'
Rscript --vanilla -e 'renv::restore()'
```

Never point a development checkout at production credentials, authentication
databases, server PKI, inventory, caches, reports, or managed networks.

## Run locally

```bash
COPS_ENV=development \
COPS_ALLOW_INSECURE_DEV=true \
COPS_SHINY_HOST=127.0.0.1 \
COPS_SHINY_PORT=3838 \
Rscript --vanilla -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'
```

Browse to `http://127.0.0.1:3838` only from the development host or a local SSH
forward. `COPS_ALLOW_INSECURE_DEV` is rejected as a production security model;
real deployments use the trusted HTTPS proxy path.

## Design invariants

- Shiny renders the atomic merged snapshot and does not run remote collection
  during page rendering.
- IPMI, SSH, and Slurm remain independent; a failure cannot erase other
  last-known-good sources.
- Explicit power-off suppresses SSH; unknown/unreachable BMC state does not
  automatically hide a potentially running host.
- Missing data is unavailable with source/freshness metadata, never invented as
  a live zero.
- Every mutation is validated, authorized on the server, and audited.
- BMC passwords never appear in arguments, source, snapshots, or browser data.
- Network discovery and reports are read-only.
- Custom command rules are explicitly privileged remote execution and must use
  validated scopes, bounded fan-out, timeouts, and escaped table output.
- Color is never the only state signal; preserve text and accessible labels.
- Mounted topology/progress UI should update in place rather than flicker or
  reset navigation state.
- Selectize and bootstrap-datepicker menus are parented on `<body>` globally
  (set in the `app.R` head script) so panels/drawers/modals with
  `overflow:hidden` cannot clip them. Scoped menu styling must ride on a
  per-input `options = list(dropdownClass = "...")` hook — ancestor selectors
  like `.cops-x .selectize-dropdown` no longer match once reparented.

## Verification

Parse all R sources:

```bash
for file in R/*.R app.R; do
  Rscript --vanilla -e "invisible(parse('$file'))"
done
```

Core regression tests:

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-rule-engine.R
Rscript --vanilla tests/test-service-rules.R
Rscript --vanilla tests/test-rule-suggested-name.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-runtime-hardening.R
Rscript --vanilla tests/test-notification-ui.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-network-tree.R
Rscript --vanilla tests/test-network-flow.R
Rscript --vanilla tests/test-report.R
Rscript --vanilla tests/test-network-report.R
Rscript --vanilla tests/test-fetch-progress-ui.R
Rscript --vanilla tests/test-theme-state.R
Rscript --vanilla tests/test-brand-splash.R
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-docs.R
Rscript --vanilla -e 'library(testthat); test_dir("tests/testthat")'
node --check www/network-topology.js
node --check www/fetch-progress.js
```

`cops-sanity-check` also verifies that direct packages discovered in application
and test source are installed and recorded in `renv.lock`, and that the running
R version matches the lockfile. A package present only in a host-wide library
is not a reproducible dependency declaration.

On a deployed host, also run `./bin/cops-sanity-check` and relevant integration
smoke tests. Do not run destructive IPMI/SEL actions merely as a generic test.

## Documentation and diagrams

Public Markdown belongs under `docs/` and should be added to `R/docs_ui.R` when
it is useful offline in the application. Published diagrams live directly in
`docs/infographics/`; canonical Mermaid sources live under
`docs/infographics/regenerate/`.

Run `tests/test-docs.R` after changing links or visuals. It verifies required
public files, local Markdown links, published image references, and accessible
SVG envelopes.

## Change workflow

1. Start from the repository's current integration branch.
2. Inspect `git status`; deployed inventory can be updated by collection.
3. Make a focused change with tests and documentation.
4. Run the proportional test suite and review `git diff --check`.
5. Record behavior, risk, verification, and rollback in the pull request.
6. Deploy a reviewed commit/release to staging before production.

Do not document branch names or remote topology as immutable project behavior;
repositories can choose their own release workflow.

## Related documentation

- [Contributing](../CONTRIBUTING.md)
- [Architecture](architecture.md)
- [Installation](installation.md)
- [Configuration](configuration.md)
- [Public Release Checklist](public-release-checklist.md)
