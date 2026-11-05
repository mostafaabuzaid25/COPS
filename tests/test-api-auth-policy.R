#!/usr/bin/env Rscript
# tests/test-api-auth-policy.R — /api/v1 authentication POLICY parity with
# the browser restore path: auth-mode control file (503 when not NORMAL),
# access-state revalidation (403 PENDING/BANNED), distinguishable 401,
# structured 400 on malformed query strings, nosniff header, and bounded
# per-route metrics (template keys, 200-sample ring).  Fixture state only.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()

tmp <- tempfile("cops-api-policy-"); dir.create(tmp)
mode_file <- file.path(tmp, "auth-mode.json")
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"),
           COPS_AUTH_MODE_FILE = mode_file)
set_mode <- function(mode) writeLines(
  sprintf('{"version":1,"mode":"%s"}', mode), mode_file)
set_mode("NORMAL")

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "auth_rate_limit.R",
            "https_security.R",
            "identity/identity_registry.R",
            "pagination.R", "read_models.R", "http_api.R", "job_store.R",
            "jobs/engine.R", "jobs/chunks.R",
            "rack_pdu.R", "profile_registry.R", "rack_config.R",
            "agent_store.R", "cache.R",
            "read_cache.R",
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

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

# --- session fixtures -----------------------------------------------------
mk_session <- function(user) {
  tok <- paste0("tok-policy-", user)
  acon <- cops_auth_runtime_db()
  ts  <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  DBI::dbExecute(acon,
    "INSERT OR REPLACE INTO auth_sessions
       (session_id_hash, username, auth_method, created_at,
        last_activity_at, expires_at, status)
     VALUES (?,?,?,?,?,?,'ACTIVE')",
    list(as.character(openssl::sha256(tok)), user, "cas", ts, ts, exp))
  cops_auth_db_close(acon)
  tok
}
set_access <- function(user, state) {
  con <- cops_auth_db(); on.exit(cops_auth_db_close(con))
  invisible(DBI::dbExecute(con, paste0(
    "INSERT INTO user_access (username, state, created_by, updated_by, ",
    "previous_state) VALUES (?,?,?,?,'') ",
    "ON CONFLICT(username) DO UPDATE SET state = excluded.state"),
    list(user, state, "test", "test")))
}
tok_ops <- mk_session("ops")
# REST access parity: a sessioned account needs an ALLOWED row — no row
# resolves the configured default (PENDING) and is denied, exactly like
# the browser restore path.
set_access("ops", "ALLOWED")
tok_ghost <- mk_session("ghost")   # session but NO user_access row

api <- function(path, token = tok_ops, qs = "", method = "GET") {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1")
  if (!is.null(token)) req$HTTP_X_COPS_SESSION <- token
  cops_http_api(req)
}

# --- 1. NORMAL mode, live session, no access row -> served -------------
r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "NORMAL + valid session serves")
expect_equal(r$headers[["X-Content-Type-Options"]], "nosniff",
             "API responses carry nosniff")
expect_equal(r$headers[["Cache-Control"]], "no-store",
             "API responses stay no-store")

# --- 2. Auth-mode control file gates the REST surface ------------------
set_mode("MAINTENANCE")
r <- api("/api/v1/metrics")
expect_equal(r$status, 503L, "MAINTENANCE pauses the API")
expect_equal(body_of(r)$error$code, "auth_unavailable",
             "503 carries auth_unavailable")
expect(grepl("MAINTENANCE", body_of(r)$error$message),
       "503 names the mode")
expect(nzchar(r$headers[["Retry-After"]] %||% ""), "503 carries Retry-After")
expect(nzchar(r$headers[["X-Request-Id"]] %||% ""), "503 carries request id")

unlink(mode_file)
r <- api("/api/v1/metrics")
expect_equal(r$status, 503L, "missing control file is LOCKDOWN -> 503")
expect(grepl("LOCKDOWN", body_of(r)$error$message),
       "missing file reports LOCKDOWN")

writeLines("{not json", mode_file)
r <- api("/api/v1/metrics")
expect_equal(r$status, 503L, "corrupt control file is LOCKDOWN -> 503")

# A paused service answers 503 before 401: anonymous callers get the same
# honest answer as token holders (the login page says the same thing).
r <- api("/api/v1/metrics", token = NULL)
expect_equal(r$status, 503L, "anonymous caller sees the pause too")

set_mode("NORMAL")
r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "NORMAL restores service without restart")

# Unmatched paths never consult the session (404 stays 404 either way).
r <- api("/api/v1/does-not-exist", token = NULL)
expect_equal(r$status, 404L, "unmatched path is 404")

# --- 3. 401 variants stay distinguishable from policy denials ----------
r <- api("/api/v1/metrics", token = NULL)
expect_equal(r$status, 401L, "no token -> 401")
expect_equal(body_of(r)$error$code, "unauthenticated", "401 code")
r <- api("/api/v1/metrics", token = "not-a-session")
expect_equal(r$status, 401L, "unknown token -> 401")

# --- 4. Access-state revalidation per request --------------------------
r <- api("/api/v1/metrics", token = tok_ghost)
expect_equal(r$status, 403L, "session with no access row is denied")
expect_equal(body_of(r)$error$code, "access_denied", "no-row -> access_denied")
expect(grepl("PENDING", body_of(r)$error$message),
       "no-row resolves the configured default state")

set_access("ops", "PENDING")
r <- api("/api/v1/metrics")
expect_equal(r$status, 403L, "PENDING access row denies an ACTIVE session")
expect_equal(body_of(r)$error$code, "access_denied", "403 access_denied")
expect(grepl("PENDING", body_of(r)$error$message),
       "403 message names the state")

set_access("ops", "BANNED")
r <- api("/api/v1/metrics")
expect_equal(r$status, 403L, "BANNED access row denies")

set_access("ops", "ALLOWED")
r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "ALLOWED access row serves again")

# Access state is read fresh — no memo survives a flip.
set_access("ops", "PENDING")
expect_equal(api("/api/v1/metrics")$status, 403L, "flip back to PENDING denies")
set_access("ops", "ALLOWED")

# Service principals carry no access row and are never denied by it.
expect_equal(cops_api_access_state("service:collector"), "ALLOWED",
             "service principal access state")

# --- 5. Malformed query string -> structured 400 -----------------------
r <- api("/api/v1/assets", qs = "cursor=%zz")
expect_equal(r$status, 400L, "malformed percent-encoding is 400")
expect_equal(body_of(r)$error$code, "invalid_query", "400 invalid_query")
r <- api("/api/v1/assets", qs = "limit=5&q=a%")
expect_equal(r$status, 400L, "trailing percent is 400")
expect_equal(cops_query_params(list(QUERY_STRING = "a=1&b=x%20y&c")),
             list(a = "1", b = "x y", c = ""), "well-formed query parses")

# --- 6. Metrics key on the route template, not the concrete path --------
before <- length(cops_api_metrics_snapshot()$routes)
for (i in 1:25) api(sprintf("/api/v1/assets/asset-%03d", i))
for (i in 1:25) api(sprintf("/api/v1/nope/%d", i), token = NULL)
snap <- cops_api_metrics_snapshot()
keys <- names(snap$routes)
expect(any(keys == "GET /api/v1/assets/{id}"),
       "asset detail metrics keyed on the template")
expect(!any(grepl("asset-0", keys, fixed = TRUE)),
       "no per-asset metrics buckets")
expect(any(keys == "GET <unmatched>"), "404 probes share one bucket")
expect(length(keys) <= before + 2L,
       "50 distinct paths add at most two metrics buckets")
expect_equal(snap$routes[["GET /api/v1/assets/{id}"]]$requests, 25L,
             "template bucket counts every id")
expect_equal(.cops_route_template(
  "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/(hardware|sensors|gpu)$"),
  "/api/v1/assets/{id}/{hardware|sensors|gpu}",
  "alternations keep their literal choices")

# --- 7. Per-route duration ring stays bounded and NA-free --------------
for (i in 1:230) cops_api_metrics_note("GET ring-test", i, 10, 200L)
ring <- get("GET ring-test", envir = .cops_api_metrics$routes)
expect_equal(length(ring$durs), 200L, "ring holds the last 200 samples")
expect(!anyNA(ring$durs), "ring has no NA placeholder")
expect_equal(ring$durs[1L], 31, "ring drops the oldest samples first")
expect_equal(ring$n, 230L, "request count is unbounded")

cat("API auth policy tests: OK\n")
