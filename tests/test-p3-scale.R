#!/usr/bin/env Rscript
# tests/test-p3-scale.R — synthetic scale check for the P3 paginated
# surfaces.  Seeds a throwaway registry (2,000 assets) + jobs store
# (100,000 jobs) and proves:
#   * every table endpoint answers a page in bounded time
#   * response payloads stay small regardless of estate size
#   * keyset sweeps cover the estate exactly once
#   * KPI aggregates don't hydrate rows
# Fixture data only — tempfiles under tempdir(), never production state.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()

tmp <- tempfile("cops-p3-scale-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"))
writeLines('{"version":1,"mode":"NORMAL"}', file.path(tmp, "auth-mode.json"))

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "identity/identity_registry.R",
            "pagination.R", "read_models.R", "http_api.R", "job_store.R",
            "profile_registry.R", "rack_config.R", "agent_store.R", "read_cache.R",
            "api/routes_node_domains.R", "api/routes_workloads.R",
            "inventory_live_sync.R"))
  source(file.path(repo, "R", f))
cops_auth_init_db()

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
timed <- function(label, expr, budget_s) {
  t <- system.time(expr)[["elapsed"]]
  cat(sprintf("  %-52s %6.1f ms\n", label, t * 1000))
  expect(t < budget_s, sprintf("%s exceeded %ss budget (%.2fs)",
                               label, budget_s, t))
  invisible(t)
}

N_ASSETS <- 2000L
N_JOBS   <- 100000L

cat(sprintf("seeding %d assets + %d jobs ...\n", N_ASSETS, N_JOBS))
ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")

# --- assets: batch insert via one transaction -------------------------------
con <- cops_registry_db(); cops_registry_init(con)
timed("asset seed (2,000 rows)", {
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, paste0(
      "INSERT INTO assets (asset_id, agent_id, canonical_hostname, ",
      "cluster, profile, status, last_seen, lifecycle_state, ",
      "agent_version, in_inventory, created_at, updated_at) ",
      "SELECT printf('asset-%05d', x), printf('agent-%05d', x), ",
      "printf('node%05d', x), ",
      "CASE x % 3 WHEN 0 THEN 'research' ELSE 'ui-test' END, ",
      "CASE x % 5 WHEN 0 THEN 'gpu' ELSE 'cpu' END, 'healthy', ?, ",
      "'active', '1.1.0.dev23', x % 2, ?, ? ",
      "FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 ",
      "FROM c WHERE x < ?) SELECT x FROM c)"),
      list(ts, ts, ts, N_ASSETS))
  })
}, 60)

# --- jobs: 100k rows in chunked inserts -------------------------------------
jcon <- cops_job_db()
timed("job seed (100,000 rows)", {
  chunk <- 5000L
  for (base in seq(0L, N_JOBS - 1L, by = chunk)) {
    DBI::dbWithTransaction(jcon, {
      DBI::dbExecute(jcon, paste0(
        "INSERT INTO jobs (id, job_id, job_type, type, state, status, ",
        "target, actor, stage, progress, message, created_at, ",
        "started_at, updated_at, finished_at) ",
        "SELECT printf('j-%06d', x), printf('j-%06d', x), ",
        "CASE x % 7 WHEN 0 THEN 'agent.install' ELSE 'collection' END, ",
        "'collection', ",
        "CASE x % 9 WHEN 0 THEN 'FAILED' WHEN 1 THEN 'RUNNING' ",
        "  ELSE 'DONE' END, ",
        "CASE x % 9 WHEN 0 THEN 'failed' WHEN 1 THEN 'running' ",
        "  ELSE 'done' END, ",
        "printf('node%05d', x % 2000), 'ops', 'COMPLETE', 1.0, ",
        "printf('job %d', x), ",
        "datetime('now', printf('-%d seconds', x)), ",
        "datetime('now', printf('-%d seconds', x)), ",
        "datetime('now', printf('-%d seconds', x)), ",
        "datetime('now', printf('-%d seconds', x)) ",
        "FROM (WITH RECURSIVE c(x) AS (SELECT ? UNION ALL SELECT x+1 ",
        "FROM c WHERE x < ?) SELECT x FROM c)"),
        list(base + 1L, base + chunk))
    })
  }
}, 180)
cops_registry_close(jcon)

# --- session fixture ---------------------------------------------------------
tok <- "test-token-p3-scale"
acon <- cops_auth_runtime_db()
exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
DBI::dbExecute(acon,
  "INSERT OR REPLACE INTO auth_sessions
     (session_id_hash, username, auth_method, created_at,
      last_activity_at, expires_at, status)
   VALUES (?,?,?,?,?,?,'ACTIVE')",
  list(as.character(openssl::sha256(tok)), "ops", "cas", ts, ts, exp))
cops_auth_db_close(acon)
# REST access-state parity: ALLOWED user_access row required.
acon <- cops_auth_db()
DBI::dbExecute(acon,
  "INSERT INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (?,?,?,?,?)",
  list("ops", "ALLOWED", "test", "test", ""))
cops_auth_db_close(acon)

api <- function(path, qs = "")
  cops_http_api(list(PATH_INFO = path, REQUEST_METHOD = "GET",
                     QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
                     HTTP_X_COPS_SESSION = tok))
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

cat("scale probes:\n")

# --- page 1 latency: each table surface --------------------------------------
timed("GET /assets page 1", {
  r <- api("/api/v1/assets", "limit=50")
  expect_equal(r$status, 200L, "assets 200")
  b <<- body_of(r)
  expect_equal(length(b$data), 50L, "50-row page")
}, 2)
expect(nchar(r$content) < 120000L,
       "assets page stays a bounded summary payload")
expect(isTRUE(b$page$has_more), "has_more at 2k assets")

timed("GET /assets?placement=not_placed page 1", {
  r <- api("/api/v1/assets", "placement=not_placed&limit=50")
  expect_equal(r$status, 200L, "not_placed 200")
  b <- body_of(r)
  expect_equal(length(b$data), 50L, "not_placed page")
}, 2)

timed("GET /assets state=Healthy", {
  r <- api("/api/v1/assets", paste0("state=Healthy&limit=50"))
  expect_equal(r$status, 200L, "state filter 200")
}, 2)

timed("GET /assets q=node19", {
  r <- api("/api/v1/assets", "q=node19&limit=50")
  expect_equal(r$status, 200L, "search 200")
}, 2)

timed("GET /inventory page 1", {
  r <- api("/api/v1/inventory", "limit=50")
  expect_equal(r$status, 200L, "inventory 200")
}, 2)

timed("GET /jobs page 1 (100k journal)", {
  r <- api("/api/v1/jobs", "limit=50")
  expect_equal(r$status, 200L, "jobs 200")
  b <- body_of(r)
  expect_equal(length(b$data), 50L, "jobs page")
}, 2)
expect(nchar(r$content) < 150000L, "jobs page bounded")

timed("GET /jobs?q=agent.install", {
  r <- api("/api/v1/jobs", "q=agent.install&limit=50")
  expect_equal(r$status, 200L, "jobs q 200")
}, 3)

timed("GET /jobs?state=RUNNING", {
  r <- api("/api/v1/jobs", "state=RUNNING&limit=50")
  expect_equal(r$status, 200L, "jobs state 200")
}, 3)

timed("job detail + children", {
  r <- api("/api/v1/jobs/j-000005")
  expect_equal(r$status, 200L, "job detail 200")
}, 2)

# --- full keyset sweep: every asset exactly once ------------------------------
timed("assets keyset sweep (40 pages)", {
  seen <- character(0); cur <- NULL; n <- 0L
  repeat {
    rr <- api("/api/v1/assets",
              paste0("limit=50",
                     if (!is.null(cur))
                       paste0("&cursor=",
                              utils::URLencode(cur, reserved = TRUE))))
    bb <- body_of(rr)
    seen <- c(seen, vapply(bb$data, function(x) x$asset_id,
                           character(1)))
    n <- n + 1L
    if (!isTRUE(bb$page$has_more)) break
    cur <- bb$page$next_cursor
    expect(n < 60L, "sweep must terminate")
  }
  expect_equal(length(unique(seen)), N_ASSETS,
               "sweep covers the estate exactly once")
}, 30)

# --- deep-page jobs sweep sanity (first 5 pages only) -------------------------
timed("jobs keyset: 5 deep pages", {
  cur <- NULL
  for (i in seq_len(5L)) {
    rr <- api("/api/v1/jobs",
              paste0("limit=250",
                     if (!is.null(cur))
                       paste0("&cursor=",
                              utils::URLencode(cur, reserved = TRUE))))
    bb <- body_of(rr)
    expect_equal(length(bb$data), 250L, "deep page full")
    cur <- bb$page$next_cursor
  }
}, 15)

# --- KPI aggregates are scans, not hydration ---------------------------------
timed("fleet label counts (GROUP BY)", {
  fc <- cops_fleet_label_counts()
  expect_equal(fc$total, N_ASSETS, "label counts cover estate")
}, 3)
timed("job status counts", {
  kc <- cops_job_status_counts()
  expect(kc$total >= N_JOBS, "job counts cover journal")
}, 3)
timed("dashboard summary", {
  r <- api("/api/v1/dashboard/summary")
  expect_equal(r$status, 200L, "summary 200")
}, 3)

cat("p3 scale tests: OK\n")
