#!/usr/bin/env Rscript
# tests/bench-scale.R — P9 synthetic scale benchmark + query-plan review.
#
# Builds a throwaway dataset (env-tunable):
#   BENCH_ASSETS   (default 10000)  registry assets + inventory_rows
#   BENCH_JOBS     (default 100000) jobs rows
#   BENCH_EVENTS   (default 1e6)    job_events rows
#   BENCH_RACKS    (default 60)     synthetic rack names
#   BENCH_SNAP     (default 2000)   merged-snapshot nodes for domain reads
#
# NOTHING touches production paths: every artifact lives under tempdir()
# and is pointed at by env vars before any module is sourced.  Run:
#
#   Rscript --vanilla tests/bench-scale.R            # full benchmark
#   BENCH_ASSETS=2000 BENCH_JOBS=20000 \
#     BENCH_EVENTS=100000 Rscript --vanilla tests/bench-scale.R  # quick
#
# Prints p50/p95/p99 latency, response bytes, query plans, RSS and the
# read-cache hit/miss counters.  No pass/fail — the architectural
# invariants live in tests/test-http-api.R (performance contract block)
# and this script is the measurement surface.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()
setwd(repo)

env_int <- function(nm, d) {
  v <- suppressWarnings(as.integer(Sys.getenv(nm, "")))
  if (is.na(v) || v < 1L) d else v
}
N_ASSETS <- env_int("BENCH_ASSETS", 10000L)
N_JOBS   <- env_int("BENCH_JOBS", 100000L)
N_EVENTS <- env_int("BENCH_EVENTS", 1000000L)
N_RACKS  <- env_int("BENCH_RACKS", 60L)
N_SNAP   <- env_int("BENCH_SNAP", 2000L)

tmp <- tempfile("cops-bench-"); dir.create(tmp)
message("bench dir: ", tmp)

# Synthetic racks.csv drives the inventory_rows read model.
racks <- sprintf("BR%02d", seq_len(N_RACKS))
fx <- file.path(tmp, "racks.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  sprintf("bn%05d,%s,%d,%d,compute,198.51.100.%d,root,-",
          seq_len(N_ASSETS),
          racks[(seq_len(N_ASSETS) - 1L) %% N_RACKS + 1L],
          (seq_len(N_ASSETS) %% 40L) + 1L,
          (seq_len(N_ASSETS) %% 4L) + 1L,
          (seq_len(N_ASSETS) %% 250L) + 1L)), fx)

Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_RACKS_FILE = fx,
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"))
writeLines('{"version":1,"mode":"NORMAL"}', file.path(tmp, "auth-mode.json"))

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "identity/identity_registry.R",
            "pagination.R", "read_models.R", "http_api.R", "job_store.R",
            "jobs/engine.R", "jobs/chunks.R",
            "profile_registry.R", "rack_config.R", "agent_store.R", "read_cache.R", "cache.R",
            "api/routes_node_domains.R", "api/routes_workloads.R",
            "collect.R",
            "inventory_live_sync.R"))
  source(file.path(repo, "R", f))
cops_auth_init_db()

cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE
if (!exists("cops_resolve_node"))
  cops_resolve_node <- function(name, nodes)
    if (!is.null(nodes[[name]])) name else NULL

# --- session fixture ------------------------------------------------------
tok <- "bench-token"
acon <- cops_auth_runtime_db()
ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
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

api <- function(path, qs = "", method = "GET", inm = "") {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = tok,
              HTTP_IF_NONE_MATCH = inm,
              HTTP_IDEMPOTENCY_KEY = "")
  cops_http_api(req)
}

rss_mb <- function() {
  v <- tryCatch(readLines("/proc/self/status"), error = function(e) "")
  line <- v[grepl("^VmRSS", v)]
  as.numeric(sub("[^0-9]*([0-9]+).*", "\\1", line)) / 1024
}

pct <- function(x) c(p50 = unname(quantile(x, 0.50)),
                     p95 = unname(quantile(x, 0.95)),
                     p99 = unname(quantile(x, 0.99)))

report <- list()
bench <- function(name, path, qs = "", n = 15L) {
  # warm-up + measured runs; records latency ms and payload bytes
  api(path, qs)
  times <- numeric(n); bytes <- 0L
  for (i in seq_len(n)) {
    t0 <- proc.time()[["elapsed"]]
    r <- api(path, qs)
    times[i] <- (proc.time()[["elapsed"]] - t0) * 1000
    bytes <- max(bytes, nchar(r$content %||% "", type = "bytes"))
  }
  p <- pct(times)
  report[[name]] <<- list(p50 = p[["p50"]], p95 = p[["p95"]],
                          p99 = p[["p99"]], bytes = bytes)
  cat(sprintf("%-38s p50=%7.1fms  p95=%7.1fms  p99=%7.1fms  bytes=%d\n",
              name, p[["p50"]], p[["p95"]], p[["p99"]], bytes))
  invisible(r)
}

explain <- function(label, con, sql) {
  # Static SQL only — literals already inlined (EXPLAIN can't bind params).
  plan <- DBI::dbGetQuery(con, paste("EXPLAIN QUERY PLAN", sql))
  cat(sprintf("  [plan] %-26s %s\n", label,
              paste(plan$detail, collapse = " | ")))
}

cat("=================================================================\n")
cat(sprintf("COPS P9 synthetic scale bench — %d assets, %d jobs, %d events, %d racks\n",
            N_ASSETS, N_JOBS, N_EVENTS, N_RACKS))
cat("=================================================================\n")

# --- dataset build ---------------------------------------------------------
t0 <- proc.time()[["elapsed"]]
cat("building registry ...\n")
con <- cops_registry_db(); cops_registry_init(con)
DBI::dbWithTransaction(con, {
  now <- ts
  # Chunked executemany — one INSERT, 5k-row param batches.
  chunk <- 5000L
  for (lo in seq(1L, N_ASSETS, by = chunk)) {
    hi <- min(N_ASSETS, lo + chunk - 1L)
    idx <- lo:hi
    DBI::dbExecute(con, paste0(
      "INSERT INTO assets (asset_id, agent_id, canonical_hostname, ",
      " os_hostname, fqdn, cluster, profile, status, last_seen, ",
      " rack, ru, height, bmc_ip, lifecycle_state, in_inventory, ",
      " inventory_present, inventory_state, identity_state, ",
      " canonical_id, created_at, updated_at) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
      params = list(
        sprintf("a%05d", idx), sprintf("agent-%05d", idx),
        sprintf("bn%05d", idx), sprintf("bn%05d", idx),
        sprintf("bn%05d.example", idx),
        sprintf("c%d", idx %% 4L),
        rep("cpu", length(idx)), rep("active", length(idx)),
        rep(now, length(idx)),
        racks[(idx - 1L) %% N_RACKS + 1L],
        as.character((idx %% 40L) + 1L), rep("1", length(idx)),
        sprintf("198.51.100.%d", (idx %% 250L) + 1L),
        rep("active", length(idx)), rep(1L, length(idx)),
        rep(1L, length(idx)), rep("present", length(idx)),
        rep("resolved", length(idx)),
        sprintf("a%05d", idx), rep(now, length(idx)),
        rep(now, length(idx))))
  }
})
invisible(cops_inventory_rows_refresh(con = con))
cops_registry_close(con)
cat(sprintf("  %d assets + inventory_rows in %.1fs\n",
            N_ASSETS, proc.time()[["elapsed"]] - t0))

t0 <- proc.time()[["elapsed"]]
cat("building jobs + events ...\n")
jcon <- cops_job_db()
DBI::dbWithTransaction(jcon, {
  chunk <- 10000L
  states <- c("completed", "completed", "completed", "failed", "cancelled")
  for (lo in seq(1L, N_JOBS, by = chunk)) {
    hi <- min(N_JOBS, lo + chunk - 1L); idx <- lo:hi
    DBI::dbExecute(jcon, paste0(
      "INSERT INTO jobs (id, job_id, parent_job_id, job_type, type, ",
      " target, asset_id, actor, status, state, stage, progress, ",
      " message, created_at, started_at, updated_at, finished_at) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
      params = list(
        sprintf("j%d", idx), sprintf("job-%d", idx),
        rep("", length(idx)),
        rep("collection.full", length(idx)), rep("COLLECT", length(idx)),
        sprintf("bn%05d", (idx %% N_ASSETS) + 1L),
        sprintf("a%05d", (idx %% N_ASSETS) + 1L),
        rep("ops", length(idx)), rep("DONE", length(idx)),
        states[(idx %% 5L) + 1L], rep("done", length(idx)),
        rep(1, length(idx)),
        rep("ok", length(idx)), rep(ts, length(idx)), rep(ts, length(idx)),
        rep(ts, length(idx)), rep(ts, length(idx))))
  }
  # Events: N_EVENTS spread across the first N_EVENTS/10 jobs.
  ev_jobs <- max(1L, N_EVENTS %/% 10L)
  for (lo in seq(1L, N_EVENTS, by = chunk)) {
    hi <- min(N_EVENTS, lo + chunk - 1L); idx <- lo:hi
    DBI::dbExecute(jcon, paste0(
      "INSERT INTO job_events (job_id, event_type, stage, message, ",
      " payload_json, created_at) VALUES (?,?,?,?,?,?)"),
      params = list(
        sprintf("job-%d", (idx %% ev_jobs) + 1L),
        rep("progress", length(idx)), rep("s", length(idx)),
        rep("m", length(idx)), rep("{}", length(idx)),
        rep(ts, length(idx))))
  }
})
cops_registry_close(jcon)
cat(sprintf("  %d jobs + %d events in %.1fs\n",
            N_JOBS, N_EVENTS, proc.time()[["elapsed"]] - t0))

# Small merged snapshot for the domain-read path (all.json + generation).
snap_dir <- file.path(tmp, "collection", "merged")
dir.create(snap_dir, recursive = TRUE)
nodes <- stats::setNames(lapply(seq_len(N_SNAP), function(i) list(
  node = sprintf("bn%05d", i),
  rack = racks[(i - 1L) %% N_RACKS + 1L],
  hardware = list(cpu = "bench-cpu", dimms = 16),
  sensors = list(temp = 40), sel = list())),
  sprintf("bn%05d", seq_len(N_SNAP)))
cops_write_json_atomic(
  list(nodes = nodes, generation_id = "gen-bench-1", meta = list()),
  file.path(snap_dir, "all.json"))
cops_write_json_atomic(
  list(generation_id = "gen-bench-1"),
  file.path(snap_dir, "generation.json"))

cat(sprintf("idle RSS: %.0f MB\n\n", rss_mb()))

# --- latency benchmarks -----------------------------------------------------
cat("--- endpoint latency (warm, n=15) ---\n")
bench("GET /assets page1",          "/api/v1/assets", "limit=50")
bench("GET /assets placement=not_placed", "/api/v1/assets",
      "limit=50&placement=not_placed")
bench("GET /inventory page1",       "/api/v1/inventory", "limit=50")
bench("GET /jobs page1",            "/api/v1/jobs", "limit=50")
bench("GET /jobs sort=type asc",    "/api/v1/jobs",
      "limit=50&sort=type&direction=asc")
bench("GET /landing",               "/api/v1/landing")
bench("GET /racks",                 "/api/v1/racks")
bench("GET /racks/BR07",            "/api/v1/racks/BR07")
bench("GET /assets/<id> detail",    "/api/v1/assets/a00042")
bench("GET /assets/<id>/jobs",      "/api/v1/assets/a00042/jobs")
bench("GET /assets/<id>/hardware",  "/api/v1/assets/bn00042/hardware")
bench("GET /assets/<id>/sensors",   "/api/v1/assets/bn00042/sensors")
bench("GET /assets/<id>/history",   "/api/v1/assets/bn00042/history")
bench("GET /jobs/<id>/events after","/api/v1/jobs/job-500/events",
      "after=1&limit=100")

# --- cold vs warm / ETag 304 ------------------------------------------------
cat("\n--- cold vs warm + ETag 304 ---\n")
cops_read_cache_reset()
t0 <- proc.time()[["elapsed"]]; r1 <- api("/api/v1/racks")
cold <- (proc.time()[["elapsed"]] - t0) * 1000
t0 <- proc.time()[["elapsed"]]; r2 <- api("/api/v1/racks")
warm <- (proc.time()[["elapsed"]] - t0) * 1000
etag <- r2$headers$ETag %||% r2$headers$etag %||% ""
t0 <- proc.time()[["elapsed"]]
r304 <- api("/api/v1/racks", inm = etag)
m304 <- (proc.time()[["elapsed"]] - t0) * 1000
cat(sprintf("racks cold=%.1fms warm=%.1fms etag-304=%.1fms (status %d)\n",
            cold, warm, m304, r304$status))
st <- cops_read_cache_stats()
cat(sprintf("read cache: entries=%d bytes=%d hit=%d miss=%d evict=%d\n",
            st$entries, st$bytes, st$hit, st$miss, st$evict))

# --- dirty-set diff cost ----------------------------------------------------
cat("\n--- dirty-set diff ---\n")
jsons <- vapply(seq_len(N_SNAP), function(i)
  jsonlite::toJSON(nodes[[i]], auto_unbox = TRUE), character(1))
names(jsons) <- names(nodes)
t0 <- proc.time()[["elapsed"]]
d0 <- cops_dirty_diff(NULL, jsons, nodes)
t_full <- (proc.time()[["elapsed"]] - t0) * 1000
jsons2 <- jsons; jsons2[[3]] <- '{"changed":true}'
t0 <- proc.time()[["elapsed"]]
d1 <- cops_dirty_diff(d0$new_hashes, jsons2, nodes)
t_inc <- (proc.time()[["elapsed"]] - t0) * 1000
cat(sprintf("full=%.1fms incremental=%.1fms changed=%d racks=%d\n",
            t_full, t_inc, length(d1$changed), length(d1$changed_racks)))

# --- query plans -------------------------------------------------------------
cat("\n--- EXPLAIN QUERY PLAN ---\n")
con <- cops_registry_db(); cops_registry_init(con)
explain("assets page", con,
  "SELECT * FROM assets ORDER BY canonical_hostname LIMIT 51")
# The real inventory default sort — complete-first over the flattened
# inventory_rows+assets subquery — not a bare-column ORDER BY.
explain("inventory page", con, paste0(
  "SELECT * FROM (SELECT i.row_id, i.hostname_nat, ",
  "(CASE WHEN COALESCE(i.rack,'') != '' AND COALESCE(i.ru,'') != '' ",
  "      AND COALESCE(i.profile,'') != '' THEN 1 ELSE 0 END) AS _complete ",
  "FROM inventory_rows i LEFT JOIN assets a ON a.asset_id = i.asset_id ",
  "  AND i.asset_id IS NOT NULL AND i.asset_id != '') ",
  "ORDER BY _complete DESC, hostname_nat ASC, row_id ASC LIMIT 51"))
explain("one rack", con,
  "SELECT * FROM inventory_rows WHERE rack = 'BR07'")
explain("racks aggregate", con,
  "SELECT rack, COUNT(*) FROM inventory_rows WHERE COALESCE(rack,'') != '' GROUP BY rack")
cops_registry_close(con)
jcon <- cops_job_db()
# The real jobs default sort — (started_at, updated_at, id) all DESC —
# served by idx_jobs_list_default.
explain("jobs page", jcon,
  paste0("SELECT * FROM jobs ORDER BY started_at DESC NULLS LAST, ",
         "updated_at DESC, id DESC LIMIT 51"))
explain("asset jobs (asset)", jcon,
  "SELECT * FROM jobs WHERE asset_id = 'a00042'")
explain("asset jobs (target)", jcon,
  "SELECT * FROM jobs WHERE target = 'a00042'")
explain("events after=id", jcon,
  "SELECT * FROM job_events WHERE job_id = 'job-500' AND id > 1 ORDER BY id LIMIT 100")
cops_registry_close(jcon)

# --- writer contention -------------------------------------------------------
cat("\n--- reader latency under concurrent writer ---\n")
writer_done <- FALSE
writer <- callr::r_bg(function(db) {
  con <- DBI::dbConnect(RSQLite::SQLite(), db)
  on.exit(DBI::dbDisconnect(con))
  for (i in 1:50) {
    DBI::dbExecute(con, "BEGIN IMMEDIATE")
    DBI::dbExecute(con,
      "UPDATE jobs SET updated_at = ? WHERE id = ?",
      params = list(as.character(Sys.time()), sprintf("j%d", i)))
    DBI::dbExecute(con, "COMMIT")
    Sys.sleep(0.02)
  }
}, args = list(db = file.path(tmp, "jobs.sqlite")))
t0 <- proc.time()[["elapsed"]]; times <- numeric(30)
for (i in 1:30) {
  s <- proc.time()[["elapsed"]]
  api("/api/v1/jobs", "limit=50")
  times[i] <- (proc.time()[["elapsed"]] - s) * 1000
}
p <- pct(times)
cat(sprintf("jobs page during writer: p50=%.1fms p95=%.1fms p99=%.1fms\n",
            p[["p50"]], p[["p95"]], p[["p99"]]))
writer$wait()

cat(sprintf("\nfinal RSS: %.0f MB\n", rss_mb()))
cat("bench complete — synthetic only, no production paths touched\n")
