---
name: r-code
trigger: writing R functions / API design / error handling
description: Guide for writing R code in COPS. Use when writing new functions, designing APIs, or reviewing/modifying existing R code.
---

# R code (COPS)

COPS is **not an R package** — `R/` is a flat source tree loaded in order by
`R/app_sources.R` (app) and by explicit `source()` lists in `bin/*` scripts.
There is no DESCRIPTION, no roxygen build, no `library()` calls.

## Naming and organization

- Functions: `snake_case`, verb-first, prefixed by domain —
  `cops_<domain>_<verb>` (`cops_agent_fleet`, `cops_svc_agent_update`,
  `cops_registry_query`). Service-layer functions use `cops_svc_*`; internal
  helpers use a `.` prefix (`.cops_latest_pub_cache`).
- Files group by domain, not one-function-per-file:
  `R/agent_store.R` (registry/enrollment/jobs), `R/services/*_service.R`
  (business logic), `R/api/routes_*.R` (HTTP layer), `R/*_ui.R` (Shiny).
- New source files must be added to `R/app_sources.R` in dependency order —
  helpers before callers. `bin/cops-collect`/`bin/cops-api` have their own
  explicit source lists; a function used headlessly must be sourced there too.

## Conventions

- `%||%` for NULL-defaults; `cops_or_dash(x)` / `cops_or_dash_vec(x)` for
  display-safe values. **`nzchar(NA)` is TRUE** — always wrap registry values
  in `cops_registry_str()` and check `!is.na()` before `nzchar()`.
- Guard clauses and early returns over nested if/else. Compact code —
  collapse duplicate branches, don't over-engineer error paths.
- DB access goes through `cops_registry_db()`/`cops_registry_init()`/
  `cops_registry_query()`/`cops_registry_exec()` with `on.exit` close.
- Best-effort side effects (journal, telemetry) get a `tryCatch` wrapper and
  must never fail the caller — but verify the wrapper isn't swallowing a
  real bug when debugging.
- Vectorized over per-row loops where cheap; `vapply` (typed) over `sapply`.

## API/service layer

- Service functions return the canonical envelope:
  `list(ok=TRUE, data=..., error=list(status=, message=))` via
  `cops_ok()`/`cops_error(status, message)`. Callers check `isTRUE(res$ok)`
  then read `res$data` — never assume a flatter shape.
- Services take `actor=` for audit; pass the session user through.
- Never block the Shiny event loop on HTTP/SSH — long operations go through
  `cops_start_background()` + pollers (`invalidateLater`), never `Sys.sleep`
  loops inside observers.
- No new `Sys.getenv()` reads outside `cops_site_env()` — register the env
  var there and read `cops_site()` or an accessor (`cops_mgmt_edge()`,
  `cops_registry_path()`). Never hardcode credentials or URLs — use global
  config accessors.

## Shiny UI

- Design-system helpers: `cops_ds_card/dl/kv/pill/alert/grid`,
  `cops_action_button` (busy-state via `data-cops-busy`).
- Prefer `uiOutput`/`renderUI` for reactive regions over modals; keep
  polling bounded and stop it at terminal states.
- Handle opposite/incomplete/stale states explicitly — don't silently
  discard unexpected enum values or NA fields.

## Gotchas learned

- `cops_or_dash()` takes exactly 2 args — a 3rd arg is silently dropped by
  tryCatch'd callers.
- Response envelopes differ between services; read both `res$data$x` and
  the legacy `res$output$x` when reconciling.
- `%in%` on NA produces NA not FALSE — guard filters with `!is.na()`.
- `grepl` on `NA` returns NA → subset drops rows silently.
