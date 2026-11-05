#!/usr/bin/env Rscript
# tests/test-api-hardening.R — /api/v1 request guards: body-size cap,
# content-type enforcement, mutation rate limiting, metrics health probe.
# Fixture data only — never touches production state.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()

tmp <- tempfile("cops-api-hardening-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"))
writeLines('{"version":1,"mode":"NORMAL"}', file.path(tmp, "auth-mode.json"))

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

# --- session fixture -----------------------------------------------------
tok <- "test-token-api-hardening"
acon <- cops_auth_runtime_db()
ts  <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
DBI::dbExecute(acon,
  "INSERT OR REPLACE INTO auth_sessions
     (session_id_hash, username, auth_method, created_at,
      last_activity_at, expires_at, status)
   VALUES (?,?,?,?,?,?,'ACTIVE')",
  list(as.character(openssl::sha256(tok)), "ops", "cas", ts, ts, exp))
cops_auth_db_close(acon)
# REST access-state parity: ALLOWED user_access row required — no row
# resolves the configured default (PENDING) and denies.
acon <- cops_auth_db()
DBI::dbExecute(acon,
  "INSERT INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (?,?,?,?,?)",
  list("ops", "ALLOWED", "test", "test", ""))
cops_auth_db_close(acon)

api <- function(path, method = "GET", token = tok, body = NULL,
                content_length = NULL, content_type = NULL) {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = "", REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = token)
  if (!is.null(content_length)) req$CONTENT_LENGTH <- content_length
  if (!is.null(content_type))   req$CONTENT_TYPE   <- content_type
  if (!is.null(body)) {
    raw <- if (is.raw(body)) body else
      charToRaw(as.character(jsonlite::toJSON(body, auto_unbox = TRUE)))
    # Minimal Rook double takes no args — exercises the read() fallback
    # and the post-read size check inside cops_api_body().
    req$rook.input <- list(read = function() raw)
  }
  cops_http_api(req)
}

# --- 1. Declared Content-Length over the cap -> 413 ----------------------
Sys.setenv(COPS_API_MAX_BODY = "2048")
r <- api("/api/v1/jobs", method = "POST", content_length = "999999",
         body = list(type = "x"))
expect_equal(r$status, 413L, "oversize declared body must 413")
expect_equal(body_of(r)$error$code, "payload_too_large",
             "413 carries structured code")
hdr <- r$headers[["X-Request-Id"]]
expect(nzchar(hdr %||% ""), "413 response carries X-Request-Id")

# Within the cap but still larger than the real body -> proceeds (400 on
# validation, proving the guard did not short-circuit).
r <- api("/api/v1/jobs", method = "POST", content_length = "64",
         body = list(type = ""))
expect_equal(r$status, 400L, "in-limit body reaches handler (400 invalid)")

# --- 2. Non-JSON Content-Type with a body -> 415 --------------------------
r <- api("/api/v1/jobs", method = "POST",
         content_length = "64", content_type = "text/plain",
         body = list(type = "x"))
expect_equal(r$status, 415L, "non-JSON body must 415")
expect_equal(body_of(r)$error$code, "unsupported_media_type",
             "415 carries structured code")

r <- api("/api/v1/jobs", method = "POST",
         content_length = "64", content_type = "application/json",
         body = list(type = ""))
expect_equal(r$status, 400L, "JSON content-type passes the 415 gate")

# --- 3. Undeclared/chunked oversize body -> 400 via body reader -----------
big <- charToRaw(paste(rep("x", 4096), collapse = ""))
r <- api("/api/v1/jobs", method = "POST", body = big)
expect_equal(r$status, 400L, "undeclared oversize body rejected at parse")
expect(grepl("exceeds", body_of(r)$error$message),
       "body-reader reports the size cap")
Sys.unsetenv("COPS_API_MAX_BODY")

# --- 4. Mutation rate limiting -------------------------------------------
# Budget counts all recent mutations (the 3 POSTs above already spent
# events) — the limit must clear them plus the 3 fresh requests below.
Sys.setenv(COPS_API_MUTATE_LIMIT = "6", COPS_API_MUTATE_WINDOW = "60")
for (i in 1:3) {
  r <- api("/api/v1/jobs", method = "POST", body = list(type = ""))
  expect_equal(r$status, 400L, sprintf(
    "mutation %d inside budget reaches handler", i))
}
r <- api("/api/v1/jobs", method = "POST", body = list(type = ""))
expect_equal(r$status, 429L, "mutation over budget is 429")
expect_equal(body_of(r)$error$code, "rate_limited", "429 structured code")
expect(nzchar(r$headers[["Retry-After"]] %||% ""),
       "429 carries Retry-After")

# GET reads are never charged against the mutation budget.
r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "GET unaffected by mutation rate limit")
Sys.unsetenv("COPS_API_MUTATE_LIMIT"); Sys.unsetenv("COPS_API_MUTATE_WINDOW")

# --- 5. Metrics route: health probe + limits + per-route errors -----------
b <- body_of(r)$data
expect(!is.null(b$dependencies$registry_db$status),
       "metrics exposes registry_db health")
expect_equal(b$dependencies$registry_db$status, "ok",
             "fixture registry DB reports ok")
expect(!is.null(b$dependencies$notify_outbox),
       "metrics exposes notify_outbox block")
expect(!is.null(b$limits$max_body_bytes),
       "metrics reports the body limit")
expect(!is.null(b$limits$mutate_rate$limit),
       "metrics reports the mutation rate limit")
expect(!is.null(b$rate_limited), "metrics tracks 429 count")
route_names <- names(b$routes %||% list())
expect(any(grepl("/api/v1/jobs", route_names)),
       "per-route metrics recorded for POST /jobs")
job_route <- b$routes[[grep("/api/v1/jobs", route_names)[1L]]]
expect(!is.null(job_route$errors) && job_route$errors >= 1L,
       "per-route error count recorded")

# --- 6. Guard injection: stubbed checker forces 429 without DB ------------
stub_ctx <- new.env(parent = emptyenv())
stub_ctx$t0 <- proc.time()[["elapsed"]]
stub_ctx$request_id <- "req-test"
stub_ctx$route <- "POST /api/v1/jobs"
stub_ctx$query_string <- ""
stub_ctx$db_ms <- 0; stub_ctx$other_ms <- 0
stub_ctx$inventory_revision <- ""; stub_ctx$etag <- NULL
deny <- cops_api_mutation_guard(
  list(REMOTE_ADDR = "10.0.0.1"), stub_ctx, "ops",
  rate_check = function(...) list(allowed = FALSE, remaining = 0L))
expect_equal(deny$status, 429L, "injected denial yields 429")
allow <- cops_api_mutation_guard(
  list(REMOTE_ADDR = "10.0.0.1"), stub_ctx, "ops",
  rate_check = function(...) list(allowed = TRUE, remaining = 9L))
expect(is.null(allow), "injected allow proceeds")

cat("API hardening tests: OK\n")
