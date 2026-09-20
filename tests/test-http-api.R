#!/usr/bin/env Rscript
# tests/test-http-api.R — in-process /api/v1 surface: auth, routing,
# pagination envelope, cursor errors, ETag/304, job events.
# Fixture data only — never touches production state.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()

tmp <- tempfile("cops-api-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"))

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "identity/identity_registry.R",
            "pagination.R", "read_models.R", "http_api.R", "job_store.R",
            "jobs/engine.R", "jobs/chunks.R",
            "rack_config.R", "agent_store.R",
            "services/identity_reconcile.R"))
  source(file.path(repo, "R", f))

# The engine's worker kick must never spawn a real process under test.
cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

# --- session fixture: a live session row for "ops" (superuser) -----------
tok <- "test-token-http-api"
acon <- cops_auth_runtime_db()
ts  <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
DBI::dbExecute(acon,
  "INSERT OR REPLACE INTO auth_sessions
     (session_id_hash, username, auth_method, created_at,
      last_activity_at, expires_at, status)
   VALUES (?,?,?,?,?,?,'ACTIVE')",
  list(as.character(openssl::sha256(tok)), "ops", "test", ts, ts, exp))
cops_auth_db_close(acon)

api <- function(path, qs = "", method = "GET", token = tok, inm = "",
                body = NULL, idem_key = "") {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = token,
              HTTP_IF_NONE_MATCH = inm,
              HTTP_IDEMPOTENCY_KEY = idem_key)
  if (!is.null(body)) {
    raw <- charToRaw(as.character(
      jsonlite::toJSON(body, auto_unbox = TRUE)))
    req$rook.input <- list(read = function() raw)
  }
  cops_http_api(req)
}

# --- seed assets + a job with events ------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
for (i in seq_len(60L))
  cops_registry_upsert_asset(list(
    asset_id = sprintf("asset-%03d", i),
    canonical_hostname = sprintf("node%03d", i),
    agent_id = sprintf("agent-%03d", i),
    profile = if (i %% 5L == 0L) "gpu" else "cpu",
    cluster = if (i %% 3L == 0L) "research" else "ui-test",
    update_policy = if (i %% 6L == 0L) "pinned" else "manual",
    inventory_state = if (i %% 4L == 0L) "unracked" else "racked",
    last_seen = if (i %% 7L == 0L) NA_character_ else ts,
    status = "healthy"), con)
# P3 fixtures: a contested identity (fail-closed unracked exclusion), a
# retired asset, an updating asset, and a fat-payload asset proving the
# list endpoint stays a summary projection.
# Conflict asset is offline on purpose: a LIVE unplaced conflict row is
# relabeled "Unplaced" by the fleet overlay (identity-conflict is not a
# protected label — mirrors cops_agent_fleet()), so the Identity Conflict
# filter only hits when the row is not live.
cops_registry_upsert_asset(list(
  asset_id = "asset-conflict", canonical_hostname = "conflict-a",
  agent_id = "agent-conflict", status = "identity_conflict",
  identity_state = "conflict", inventory_state = "unracked",
  last_seen = format(Sys.time() - 90000, "%Y-%m-%dT%H:%M:%OSZ",
                     tz = "UTC")), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-retired", canonical_hostname = "retired01",
  agent_id = "agent-retired", status = "retired",
  lifecycle_state = "retired", inventory_state = "unracked",
  last_seen = ts), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-updating", canonical_hostname = "upd01",
  agent_id = "agent-upd01", status = "healthy",
  inventory_state = "unracked", last_seen = ts,
  last_update_result = "INSTALLING"), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-fat", canonical_hostname = "fat01",
  agent_id = "agent-fat01", status = "healthy",
  inventory_state = "racked", last_seen = ts,
  detection_json = paste(rep("x", 40000), collapse = ""),
  network_json = paste(rep("y", 40000), collapse = ""),
  routes_json = paste(rep("z", 40000), collapse = "")), con)
cops_registry_close(con)

# Fixture racks.csv -> inventory_rows read model.  COPS_RACKS_PATH is a
# collect.R global; the test assigns it directly (same pattern as
# test-inventory-sync.R).
racks_csv <- file.path(tmp, "racks.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "node001,KH01,10,1,cpu,198.51.100.1,root,ok",
             "node002,KH01,11,1,cpu,198.51.100.2,root,",
             "node003,KH02,5,1,gpu,,,",
             "node004,KH02,,1,,,,"), racks_csv)
assign("COPS_RACKS_PATH", racks_csv, envir = .GlobalEnv)

jcon <- cops_job_db()
DBI::dbExecute(jcon,
  "INSERT INTO jobs (job_id, state, stage, created_at) VALUES (?,?,?,?)",
  list("job-001", "RUNNING", "FETCH", ts))
cops_job_event("job-001", "progress", "FETCH", "half done",
               list(pct = 50), con = jcon)
cops_job_event("job-001", "progress", "FETCH", "done",
               list(pct = 100), con = jcon)
cops_registry_close(jcon)

# --- non-API path falls through ------------------------------------------
expect(is.null(api("/")), "non-API path must fall through to the app page")
expect(is.null(api("/api")), "bare /api is not under /api/v1")

# --- auth: unauthenticated / wrong token ---------------------------------
expect_equal(api("/api/v1/assets", token = "")$status, 401L,
             "missing session -> 401")
expect_equal(api("/api/v1/assets", token = "bogus-token")$status, 401L,
             "unknown session -> 401")

# --- happy path: assets list ----------------------------------------------
r <- api("/api/v1/assets", "limit=25")
expect_equal(r$status, 200L, "authed assets -> 200")
b <- body_of(r)
expect(isTRUE(b$ok), "envelope ok=true")
expect_equal(length(b$data), 25L, "page limit honored")
expect(isTRUE(b$page$has_more), "has_more on first page")
expect(nzchar(b$page$next_cursor), "next_cursor emitted")
expect(nzchar(b$meta$request_id), "request_id in meta")
expect(grepl("total;dur=", r$headers[["Server-Timing"]]),
       "Server-Timing header present")
expect(identical(r$headers[["Cache-Control"]], "no-store"),
       "API responses are never cached")

# NULL fields serialize as null, not {}
expect(is.null(b$data[[1]]$bmc_ip) || !is.list(b$data[[1]]$bmc_ip),
       "NULL fields must not serialize as {}")

# --- cursor continuation covers all 60 rows once --------------------------
seen <- character(0); cur <- NULL; n <- 0L
repeat {
  rr <- api("/api/v1/assets",
            paste0("limit=25", if (!is.null(cur)) paste0("&cursor=", cur)))
  bb <- body_of(rr)
  seen <- c(seen, vapply(bb$data, function(x) x$asset_id, character(1)))
  n <- n + 1L
  if (!isTRUE(bb$page$has_more)) break
  cur <- utils::URLencode(bb$page$next_cursor, reserved = TRUE)
  expect(n < 10L, "asset sweep must terminate")
}
expect_equal(length(unique(seen)), 64L, "full sweep yields every row once")

# --- cursor failures -> 400 invalid_cursor, never 500 ---------------------
expect_equal(api("/api/v1/assets", "cursor=garbage!!")$status, 400L,
             "malformed cursor -> 400")
ok_cur <- body_of(api("/api/v1/assets", "limit=10"))$page$next_cursor
tampered <- paste0(substr(ok_cur, 1L, nchar(ok_cur) - 1L),
                   if (endsWith(ok_cur, "0")) "1" else "0")
expect_equal(api("/api/v1/assets",
                 paste0("cursor=", utils::URLencode(tampered,
                                                    reserved = TRUE)))$status,
             400L, "tampered cursor -> 400")

# --- routing: 404 / 405 ----------------------------------------------------
expect_equal(api("/api/v1/definitely-not-a-route")$status, 404L,
             "unknown route -> 404")
expect_equal(api("/api/v1/assets", method = "DELETE")$status, 405L,
             "wrong method -> 405")

# --- asset detail + filtered list -----------------------------------------
r <- api("/api/v1/assets/asset-001")
expect_equal(r$status, 200L, "asset detail 200")
expect_equal(body_of(r)$data$asset_id, "asset-001", "detail payload")
expect_equal(api("/api/v1/assets/does-not-exist")$status, 404L,
             "missing asset -> 404")
r <- api("/api/v1/assets", "inventory_state=unracked&limit=100")
b <- body_of(r)
expect_equal(length(b$data), 18L,
             "unracked filter (15 loop + conflict/retired/updating)")
expect(all(vapply(b$data, function(x)
  identical(x$inventory_state, "unracked"), logical(1))),
  "filter applies to every row")

# --- ETag / If-None-Match --------------------------------------------------
r1 <- api("/api/v1/assets", "limit=5")
et <- r1$headers[["ETag"]]
expect(nzchar(et %||% ""), "ETag header emitted")
r2 <- api("/api/v1/assets", "limit=5", inm = et)
expect_equal(r2$status, 304L, "matching If-None-Match -> 304")

# --- jobs list / detail / events ------------------------------------------
r <- api("/api/v1/jobs", "limit=10")
expect_equal(r$status, 200L, "jobs list 200")
expect(body_of(r)$data[[1]]$job_id == "job-001", "job row present")

r <- api("/api/v1/jobs/job-001")
expect_equal(r$status, 200L, "job detail 200")

r <- api("/api/v1/jobs/job-001/events", "after=0")
b <- body_of(r)
expect_equal(r$status, 200L, "job events 200")
expect_equal(length(b$data), 2L, "two emitted events")
expect_equal(b$data[[1]]$stage, "FETCH", "event stage")
expect(b$data[[1]]$data$pct == 50, "event payload decoded")
r2 <- api("/api/v1/jobs/job-001/events", "after=1")
expect_equal(length(body_of(r2)$data), 1L,
             "after= resumes the event stream")
expect_equal(api("/api/v1/jobs/no-such-job/events")$status, 404L,
             "events for unknown job -> 404")

# --- dashboard + metrics ---------------------------------------------------
r <- api("/api/v1/dashboard/summary")
expect_equal(r$status, 200L, "dashboard summary 200")
expect_equal(body_of(r)$data$assets$total, 63L,
             "summary asset total excludes retired lifecycle")

r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "metrics 200 for admin")
expect(body_of(r)$data$requests > 0, "metrics count requests")

# ===========================================================================
# P3: paginated table surfaces — filters, label SQL, fail-closed scope,
# bounded payloads, inventory read model, jobs q/type/parent.
# ===========================================================================

# --- scope=unracked fails closed on conflict + retired ---------------------
b <- body_of(api("/api/v1/assets", "scope=unracked&limit=250"))
unracked_ids <- vapply(b$data, function(x) x$asset_id, character(1))
expect(!("asset-conflict" %in% unracked_ids),
       "conflict asset must fail closed out of unracked scope")
expect(!("asset-retired" %in% unracked_ids),
       "retired asset must not list as unracked")
expect("asset-updating" %in% unracked_ids,
       "live unracked asset lists under scope=unracked")
expect_equal(length(unracked_ids), 16L,
             "unracked scope = 15 loop rows + asset-updating")

# --- state filter speaks the UI label vocabulary ---------------------------
b <- body_of(api("/api/v1/assets",
                 paste0("state=", utils::URLencode("Updating",
                                                   reserved = TRUE))))
expect_equal(length(b$data), 1L, "state=Updating matches INSTALLING row")
expect_equal(b$data[[1]]$asset_id, "asset-updating",
             "state filter hits the right row")
b <- body_of(api("/api/v1/assets",
                 paste0("state=", utils::URLencode("Identity Conflict",
                                                   reserved = TRUE))))
expect_equal(length(b$data), 1L, "state=Identity Conflict matches")
expect_equal(b$data[[1]]$state_label, "Identity Conflict",
             "row carries the same label the filter used")

# --- profile / q filters -----------------------------------------------------
b <- body_of(api("/api/v1/assets", "profile=gpu&limit=250"))
expect_equal(length(b$data), 12L, "profile=gpu filter (60/5)")
b <- body_of(api("/api/v1/assets", "q=upd01"))
expect_equal(length(b$data), 1L, "q matches canonical_hostname")
expect_equal(b$data[[1]]$asset_id, "asset-updating", "q hit")

# --- bounded list payload: fat JSON columns never leave the server ---------
r <- api("/api/v1/assets", "q=fat01")
expect_equal(r$status, 200L, "fat-asset query 200")
expect(nchar(r$content) < 20000L,
       "list rows are a summary projection — detection_json stays server-side")
expect(is.null(body_of(r)$data[[1]]$detection_json),
       "detection_json is not a list column")

# --- sort=state uses the materialized label --------------------------------
b <- body_of(api("/api/v1/assets", "sort=state&direction=asc&limit=250"))
labels <- vapply(b$data, function(x) x$state_label %||% "", character(1))
expect(all(labels == sort(labels)), "sort=state orders by the label")

# --- inventory list: record health / q / sort -------------------------------
b <- body_of(api("/api/v1/inventory", "limit=100"))
expect_equal(length(b$data), 4L, "inventory rows from fixture racks.csv")
b <- body_of(api("/api/v1/inventory", "record=complete_only"))
expect_equal(length(b$data), 3L,
             "complete_only keeps rack+ru+profile rows")
expect(all(vapply(b$data, function(x) isTRUE(x$complete), logical(1))),
       "complete flag materializes on rows")
b <- body_of(api("/api/v1/inventory", "record=incomplete_only"))
expect_equal(length(b$data), 1L, "incomplete_only keeps node004")
expect_equal(b$data[[1]]$hostname, "node004", "incomplete row is node004")
b <- body_of(api("/api/v1/inventory", "record=all"))
hosts <- vapply(b$data, function(x) x$hostname, character(1))
expect_equal(hosts, sort(hosts), "record=all sorts pure natural hostname")
b <- body_of(api("/api/v1/inventory", "q=KH01"))
expect_equal(length(b$data), 2L, "q=KH01 matches rack column")
b <- body_of(api("/api/v1/inventory", "sort=rack&direction=desc"))
expect_equal(b$data[[1]]$rack, "KH02", "sort=rack desc")

# --- inventory KPIs are whole-estate SQL aggregates ------------------------
cnt <- cops_inventory_counts()
expect_equal(cnt$managed, 4L, "KPI managed = all inventory rows")
expect_equal(cnt$complete, 3L, "KPI complete = rack+ru+profile")
expect_equal(cnt$attention, 1L, "KPI attention = managed - complete")
expect_equal(cnt$racks, 2L, "KPI racks")

# --- jobs: q matches job_type, parent filter, children on detail -----------
jcon <- cops_job_db()
jt <- function(off) format(Sys.time() + off, "%Y-%m-%dT%H:%M:%OSZ",
                           tz = "UTC")
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, type, state, stage, ",
         "target, actor, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?,?,?)"),
  list("jp", "job-parent", "fleet.update", "update", "DONE", "COMPLETE",
       "fleet", "ops", jt(-100), jt(-90), jt(-80)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, state, target, ",
         "parent_job_id, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?)"),
  list("jc1", "job-child-1", "update", "DONE", "node001", "job-parent",
       jt(-95), jt(-85), jt(-75)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, state, target, ",
         "parent_job_id, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?)"),
  list("jc2", "job-child-2", "update", "RUNNING", "node002", "job-parent",
       jt(-94), jt(-84), jt(-74)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, type, state, stage, ",
         "target, actor, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?,?,?)"),
  list("ji", "job-install", "agent.install", "install", "DONE", "COMPLETE",
       "node003", "ops", jt(-70), jt(-60), jt(-50)))
cops_registry_close(jcon)

b <- body_of(api("/api/v1/jobs", "q=agent.install"))
expect_equal(length(b$data), 1L, "q=agent.install matches job_type")
expect_equal(b$data[[1]]$job_id, "job-install", "q hit is the install job")

b <- body_of(api("/api/v1/jobs", "type=update"))
expect_equal(length(b$data), 2L,
             "type=update matches COALESCE(job_type,type) — children only")

b <- body_of(api("/api/v1/jobs", "parent_job_id=job-parent"))
expect_equal(length(b$data), 2L, "parent_job_id filter")

b <- body_of(api("/api/v1/jobs", "state=RUNNING"))
expect(all(vapply(b$data, function(x)
  identical(x$state, "RUNNING"), logical(1))), "state filter")

r <- api("/api/v1/jobs/job-parent")
expect_equal(r$status, 200L, "parent detail 200")
expect_equal(length(body_of(r)$data$children), 2L,
             "detail carries indexed children")
expect_equal(api("/api/v1/jobs/nope")$status, 404L,
             "unknown job detail -> 404")

# --- jobs sort=created is a keyset chain ------------------------------------
b <- body_of(api("/api/v1/jobs", "sort=created&limit=100"))
created <- vapply(b$data, function(x) x$created_at %||% "", character(1))
expect(all(created == sort(created, decreasing = TRUE)),
       "sort=created desc by default")
b <- body_of(api("/api/v1/jobs", "sort=created&direction=asc&limit=100"))
created <- vapply(b$data, function(x) x$created_at %||% "", character(1))
expect(all(created == sort(created)), "direction=asc honored")

# --- bounded sweep: 250-row cap enforced even under fat jobs ----------------
b <- body_of(api("/api/v1/jobs", "limit=500"))
expect_equal(as.integer(b$page$limit), 250L,
             "limit clamps at the 250 ceiling")

# --- job write surface: submit / cancel / retry / SSE stream ----------------
# POST submit on a same-path GET route must not 405 (dispatcher scans on).
r <- api("/api/v1/jobs", method = "POST",
         body = list(type = "collection.full",
                     parameters = list()),
         idem_key = "httpapi-idem-1")
expect_equal(r$status, 202L, "POST /jobs -> 202")
b <- body_of(r)
submitted_id <- b$data$job_id
expect(nzchar(submitted_id %||% ""), "submit returns job_id")
expect(grepl("/api/v1/jobs/", r$headers[["Location"]] %||% ""),
       "202 carries a Location header")

# Idempotent replay returns the same job_id rather than a duplicate.
r2 <- api("/api/v1/jobs", method = "POST",
          body = list(type = "collection.full",
                      parameters = list()),
          idem_key = "httpapi-idem-1")
expect_equal(r2$status, 200L, "idempotent replay -> 200 replay")
expect_equal(body_of(r2)$data$job_id, submitted_id,
             "replay returns the original job_id")

# Missing/unknown type -> 400; forbidden actor -> 403.
expect_equal(api("/api/v1/jobs", method = "POST",
                 body = list())$status, 400L,
             "type-less submit -> 400")
expect_equal(api("/api/v1/jobs", method = "POST",
                 body = list(type = "collection.full"),
                 token = "no-such-token")$status, 401L,
             "unauthenticated submit -> 401")

# Cancel a queued job, then cancel again -> terminal 409 on second attempt
# (cancel of cancelled job is a conflict under engine rules).
r <- api(sprintf("/api/v1/jobs/%s/cancel", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 200L, "cancel queued job -> 200")
expect_equal(body_of(r)$data$state %||% body_of(r)$data$status, "cancelled",
             "cancelled state lands")
r <- api(sprintf("/api/v1/jobs/%s/cancel", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 409L, "re-cancel terminal job -> 409")

# Retry a terminal job -> 202 with a fresh linked job_id.
r <- api(sprintf("/api/v1/jobs/%s/retry", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 202L, "retry terminal job -> 202")
retry_id <- body_of(r)$data$job_id
expect(nzchar(retry_id %||% ""), "retry returns new job_id")
expect(!identical(retry_id, submitted_id),
       "retry creates a distinct job")

# Retry on a still-queued job -> 409 (not terminal yet).
expect_equal(api(sprintf("/api/v1/jobs/%s/retry", retry_id),
                 method = "POST", body = list())$status,
             409L, "retry of queued job -> 409")

# Cancel/retry on unknown ids -> 404.
expect_equal(api("/api/v1/jobs/nope/cancel", method = "POST",
                 body = list())$status, 404L, "cancel unknown -> 404")
expect_equal(api("/api/v1/jobs/nope/retry", method = "POST",
                 body = list())$status, 404L, "retry unknown -> 404")

# GET on a write-only path is a path match with a method miss -> 405.
expect_equal(api(sprintf("/api/v1/jobs/%s/cancel", submitted_id))$status,
             405L, "GET cancel path -> 405 not 404")
# Wholly unknown path stays 404.
expect_equal(api("/api/v1/nope/path")$status, 404L,
             "unknown path -> 404")

# SSE stream endpoint returns framed deltas with correct headers.
r <- api(sprintf("/api/v1/jobs/%s/events/stream", submitted_id),
         "after=0")
expect_equal(r$status, 200L, "events/stream -> 200")
expect(grepl("text/event-stream", r$content_type %||% "",
             fixed = TRUE),
       "stream Content-Type is SSE")
expect(grepl("id:", r$content %||% ""), "stream frames carry event ids")
expect(grepl("retry:", r$content %||% "", fixed = TRUE),
       "stream emits a reconnect hint")
expect_equal(api("/api/v1/jobs/nope/events/stream")$status, 404L,
             "stream for unknown job -> 404")

cat("http api tests: OK\n")
