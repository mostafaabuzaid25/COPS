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
            "rack_config.R", "services/identity_reconcile.R"))
  source(file.path(repo, "R", f))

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

api <- function(path, qs = "", method = "GET", token = tok, inm = "")
  cops_http_api(list(PATH_INFO = path, REQUEST_METHOD = method,
                     QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
                     HTTP_X_COPS_SESSION = token,
                     HTTP_IF_NONE_MATCH = inm))

# --- seed assets + a job with events ------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
for (i in seq_len(60L))
  cops_registry_upsert_asset(list(
    asset_id = sprintf("asset-%03d", i),
    canonical_hostname = sprintf("node%03d", i),
    inventory_state = if (i %% 4L == 0L) "unracked" else "racked",
    last_seen = if (i %% 7L == 0L) NA_character_ else ts,
    status = "healthy"), con)
cops_registry_close(con)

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
expect_equal(length(unique(seen)), 60L, "full sweep yields every row once")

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
expect_equal(length(b$data), 15L, "unracked filter (60/4)")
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
expect_equal(body_of(r)$data$assets$total, 60L, "summary asset total")

r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "metrics 200 for admin")
expect(body_of(r)$data$requests > 0, "metrics count requests")

cat("http api tests: OK\n")
