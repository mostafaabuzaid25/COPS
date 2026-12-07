# Architecture Review

Status: IN REVIEW. Baseline: `main` at `61775d4f692da3605151dd9d7f439e6a5d376252`.

## Initial map

- Shiny entry and source assembly: `app.R`, `global.R`, `R/app_sources.R`, `R/app_server.R`.
- Read/API boundary: `R/http_api.R`, `R/api/`, `R/read_models.R`, `R/api_client.R`.
- Domain and persistence: `R/identity/`, `R/inventory_live_sync.R`, `R/jobs/`, `R/services/`, SQLite-backed stores and controlled configuration files.
- Target Agent: `agent/cops_agent/`, `agent/cops_updater/`, `packaging/pypi/`.
- Collectors/workers: `bin/cops-collect*`, `bin/cops-refresh*`, `bin/cops-jobs-worker`, SNMP, Slurm, workload, OOB and audit services.
- Frontend: `www/` JavaScript/CSS plus Shiny UI modules in `R/`.
- Appliance/deployment: `packaging/`, `cops-os/`, `deploy/`, `config/`, `bin/`.
- Verification: `tests/`, `bin/cops-ui-verify`, fixture guards, synthetic scale tests.

## Initial architectural risks

- The application remains a large in-process R/Shiny composition. Existing modules and service boundaries reduce some coupling, but full dependency-cycle, global-state, and load-order analysis remains open.
- The registry/read-model boundary carries both operator-assigned and agent-reported BMC addresses. The OOB resolver currently consumes a projection that can collapse those origins; see F-001.
- SQLite is used for multiple local operational stores. Commercial concurrency/HA limits must be measured against documented workload targets before deciding whether PostgreSQL is justified.
- Build metadata appears inconsistent across EL8/EL9 markers; see F-003.
- Runtime defaults and institutional configuration must be classified as configurable product defaults versus deployment profile values before portability can be scored.

No immediate full rewrite is recommended on current evidence. First complete producer/consumer tracing, dependency analysis, failure testing, and representative synthetic benchmarks. Any database or service-boundary migration requires a measured trigger, compatibility plan, and reversible migration design.

## Required next evidence

Enumerate every API route, DB schema/migration, worker, collector, agent endpoint, install/update path and deployment unit in `audit-manifest.csv`; record owner, trust boundary, persistence, authorization and tests. Read `docs/architecture.md`, `docs/data-acquisition.md`, `docs/architecture/security-boundaries.md`, `docs/deployment-architecture.md`, `docs/architecture/database-isolation.md`, and current `HANDOVER.md` before changing boundaries.
