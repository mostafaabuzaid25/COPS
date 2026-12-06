# Development

> [← Back to README](../README.md)

All development and verification run on `main` in the primary checkout.
Read `AGENTS.md`, `global_rules.md` and `HANDOVER.md` first, inspect the current diff
and coordinate file/runtime ownership. Do not create parallel source trees or
automatically commit, push, merge or rebase.

## Source map

| Path | Purpose |
| --- | --- |
| `app.R`, `R/app_sources.R`, `R/app_server.R` | Shiny composition, explicit module load order and server wiring |
| `R/services/`, `R/api/`, `R/http_api.R` | Business operations, REST routes and authorization |
| `R/identity/`, inventory modules | Registry identity, placement, projection and controlled CSV export |
| `agent/cops_agent/`, `agent/cops_updater/` | Modular Target Agent and privileged updater |
| `bin/` | Collection, edge, workers, report, setup and lifecycle CLIs |
| `www/` | Shared design system and browser assets |
| `config/`, `deploy/` | Configuration examples and conventional deployment templates |
| `cops-os/` | Proxmox/LXC appliance integration; not another application copy |
| `docs/`, `docs/infographics/` | Guides and native SVG diagrams |
| `tests/` | Standalone R, Python, shell and browser fixture checks |

Headless CLIs have explicit source lists as well. Register dependencies in each
runtime that uses them; an unused function on disk is not application wiring.

## Dependencies and isolated runtime

Use the R version and package pins in `renv.lock`; restore according to site
policy. Do not install system dependencies or change services as an incidental
verification step.

Use `bin/cops-ui-verify` for a real loopback Shiny fixture. It creates temporary
config, registry, authorization/runtime databases, inventory artifact, collection,
cache, audit and report paths, seeds synthetic data and cleans up its own process.
The harness discovers Playwright and accepts `COPS_UI_NODE_PATH`,
`COPS_UI_BROWSER` and `COPS_UI_RESULTS` when supplied.

Never start a bare development `runApp(".")` against default production paths.
`cops_fixture_guard()` must reject production writable paths; there is no bypass.
Mocks are injected providers, not production environment switches.

## Contracts to preserve

- OS/Slurm data uses verified Target Agent APIs; BMC uses management-side OOB
  FreeIPMI; infrastructure uses read-only SNMP. No SSH telemetry fallback.
- `asset_id` is identity; `rack_placements` is placement truth;
  `inventory_rows` is a projection; `racks.csv` is a four-column artifact.
- Profile vocabulary is centralized; virtualization is independent.
- Unknown, stale, unavailable and real zero remain distinct.
- Renderers read published evidence; long I/O runs outside Shiny's event loop.
- Server-side session, auth-mode and capability checks authorize mutations.
- Sensitive actions use the shared nonce-bound confirmation overlay.
- Secrets stay out of argv, logs, browser payloads and snapshots.
- Themes preserve data palettes, permissions, units, exports and interactions.
- Horizontally overflowing operational tables expose a labelled keyboard-focusable
  scroll region; scrolling is never pointer-only.
- Finished jobs are terminal; new attempts require new request IDs.

## Verification sequence

Select tests from the affected producer/consumer graph, then broaden to shared
API/UI contracts and unrelated consumers. The authoritative command inventory is
in `AGENTS.md`. Representative commands:

```bash
Rscript --vanilla -e 'invisible(parse("app.R")); invisible(parse("R/docs_ui.R"))'
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-inventory-fastpath.R
Rscript --vanilla tests/test-http-api.R
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-public-docs.R
./bin/cops-ui-verify --driver documentation-architecture.js
./bin/cops-ui-verify --driver table-scroll-accessibility.js
./bin/cops-ui-verify
./bin/cops-sanity-check
```

![Order of development verification](infographics/development-verification-flow.svg)
Power/reset/reboot/shutdown and destructive controls use mocks or dry-run only.
Check filesystem use before large artifacts; 60% is the hard quota, with large
scratch on the approved scratch filesystem.

For changed persistence, prove write → process/session reload → read → UI/export.
For changed UI, exercise real controls, server responses, browser errors,
light/dark, mobile and navigation/download behavior. A unit pass or screenshot
alone cannot prove integration.

## COPS OS checks

```bash
make -C cops-os test
```

This runs code/process fixtures; it does not install the appliance. Review the
Makefile before selecting other targets: audit/preflight, image builds, KVM boots
and host provisioning have different resource and mutation boundaries.
Do not launch a VM, create LXC containers or stage large media merely to verify
documentation. See [COPS OS & Deployment](deployment-architecture.md).

Existing Shiny/edge/workers retain direct local SQLite consumers. A typed domain
client registration is not full database migration. Never share active SQLite
WAL files across containers/network mounts.

## Documentation workflow

Maintain public guides and stable catalog IDs in `R/docs_ui.R`; that same
catalog drives the authenticated reader, download/link resolution and public
static builder. Catalog changes therefore require both consumers to be checked.
Public guides must contain no runtime secrets or generated operational data.

Use native SVG light/dark pairs under `docs/infographics/`; no Mermaid files or
runtime dependency. Update diagrams when architecture changes. Preserve dated
reviews as historical records rather than rewriting their results.

## Evidence and delivery

Record source revision/diff, affected consumers, actual test results, browser
screenshots/errors and outstanding limits. Missing required evidence means
PARTIALLY VERIFIED. Separate source verification from publication.

The recorded Core LXC tree is separate from the development/host tree.
Deploying or restarting requires explicit authorization. An authorized release
must verify the served revision, proxy/WebSockets, authentication, assets and
available workflows read-only at the application URL. No source-only change
establishes deployed visibility.
