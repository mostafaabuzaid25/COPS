#!/usr/bin/env Rscript
# tests/test-workload-api-actions.R — REST contract of the workload finding
# actions: POST /api/v1/workloads/findings/<id>/{ack,suppress,unsuppress}
# take their payload from the JSON body (query params remain a fallback),
# malformed JSON is a structured 400, and the persisted row carries the
# operator's note/deadline.  Temp DBs + fixture rows only.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "workload_store.R"))) repo <- getwd()

tmp <- tempfile("cops-wlact-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_WORKLOAD_POLICIES_CONFIG = file.path(tmp,
                                                   "workload_policies.yml"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_ENV = "development",
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"))
writeLines('{"version":1,"mode":"NORMAL"}', file.path(tmp, "auth-mode.json"))

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "auth/permissions.R",
            "identity/identity_registry.R", "pagination.R",
            "read_models.R", "job_store.R", "jobs/engine.R",
            "jobs/chunks.R", "rack_pdu.R", "profile_registry.R",
            "rack_config.R", "agent_store.R", "cache.R", "read_cache.R",
            "api/routes_node_domains.R", "collect.R",
            "inventory_live_sync.R", "api_client.R",
            "notification_config.R", "notification_events.R",
            "notification_store.R", "notification_rules.R",
            "notification_templates.R", "notification_delivery.R",
            "workload_store.R", "workload_policy.R",
            "services/workload_service.R", "api/routes_workloads.R",
            "http_api.R"))
  source(file.path(repo, "R", f))
cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE
invisible(cops_site())
cops_auth_init_db()

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b), call. = FALSE)
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

tok <- "tok-wl-manager"
acon <- cops_auth_runtime_db()
ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
invisible(DBI::dbExecute(acon, paste0(
  "INSERT OR REPLACE INTO auth_sessions ",
  "(session_id_hash, username, auth_method, created_at, ",
  "last_activity_at, expires_at, status) VALUES (?,?,?,?,?,?,'ACTIVE')"),
  list(as.character(openssl::sha256(tok)), "ops", "cas", ts, ts, exp)))
cops_auth_db_close(acon)
# REST access-state parity: ALLOWED user_access row required.
acon <- cops_auth_db()
DBI::dbExecute(acon,
  "INSERT INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (?,?,?,?,?)",
  list("ops", "ALLOWED", "test", "test", ""))
cops_auth_db_close(acon)

api <- function(path, qs = "", method = "GET", body = NULL, raw_body = NULL) {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = tok)
  if (!is.null(raw_body) || !is.null(body)) {
    raw <- raw_body %||% charToRaw(as.character(
      jsonlite::toJSON(body, auto_unbox = TRUE)))
    req$rook.input <- list(read = function() raw)
  }
  cops_http_api(req)
}

con <- cops_workload_db()
cops_workload_init_db(con)
seed <- function(fid, state = "firing") invisible(DBI::dbExecute(con, paste0(
  "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
  "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
  "occurrences, evidence_json, fingerprint, dry_run) ",
  "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
  params = list(fid, "login_cpu", "cpu", "login01", "alice", 1005, 777,
                "hpcapp", state, "HIGH", "2026-01-01T00:00:00Z",
                "2026-01-01T01:00:00Z", "{}", paste0("fp-", fid))))
row <- function(fid) DBI::dbGetQuery(con, paste(
  "SELECT state, ack_note, ack_by, suppressed_until, suppressed_by",
  "FROM workload_findings WHERE finding_id = ?"), params = list(fid))

# --- ack: JSON body note is persisted --------------------------------------
seed("wf-ack-body")
r <- api("/api/v1/workloads/findings/wf-ack-body/ack", method = "POST",
         body = list(note = "known batch job, owner notified"))
expect_equal(r$status, 200L, "ack with JSON body succeeds")
expect(isTRUE(body_of(r)$data$acknowledged), "ack envelope")
rw <- row("wf-ack-body")
expect_equal(rw$state[1], "acknowledged", "ack flips state")
expect_equal(rw$ack_note[1], "known batch job, owner notified",
             "ack persists the body note")
expect_equal(rw$ack_by[1], "ops", "ack records the session actor")

# --- ack: query-string note still accepted (internal dispatch parity) -----
seed("wf-ack-qs")
r <- api("/api/v1/workloads/findings/wf-ack-qs/ack", qs = "note=via%20query",
         method = "POST")
expect_equal(r$status, 200L, "ack with query note succeeds")
expect_equal(row("wf-ack-qs")$ack_note[1], "via query",
             "query note persists when no body is sent")

# --- ack: body wins over query ----------------------------------------------
seed("wf-ack-both")
r <- api("/api/v1/workloads/findings/wf-ack-both/ack", qs = "note=query",
         method = "POST", body = list(note = "body"))
expect_equal(row("wf-ack-both")$ack_note[1], "body", "body note wins")

# --- ack: malformed JSON is a structured 400, nothing is acknowledged ------
seed("wf-ack-bad")
r <- api("/api/v1/workloads/findings/wf-ack-bad/ack", method = "POST",
         raw_body = charToRaw("{not json"))
expect_equal(r$status, 400L, "malformed body is 400")
expect_equal(body_of(r)$error$code, "invalid_request", "400 code")
expect_equal(row("wf-ack-bad")$state[1], "firing",
             "malformed body never acknowledges")

# --- ack: terminal row -> 404 not_found ------------------------------------
seed("wf-ack-res", "resolved")
r <- api("/api/v1/workloads/findings/wf-ack-res/ack", method = "POST",
         body = list(note = "x"))
expect_equal(r$status, 404L, "resolved finding cannot be acknowledged")

# --- suppress: JSON body until is persisted --------------------------------
seed("wf-sup-body")
r <- api("/api/v1/workloads/findings/wf-sup-body/suppress", method = "POST",
         body = list(until = "2030-01-02T03:04:05Z"))
expect_equal(r$status, 200L, "suppress with JSON body succeeds")
rw <- row("wf-sup-body")
expect_equal(rw$state[1], "suppressed", "suppress flips state")
expect_equal(rw$suppressed_until[1], "2030-01-02T03:04:05Z",
             "suppress persists the body deadline")
expect_equal(rw$suppressed_by[1], "ops", "suppress records the actor")

# --- suppress: missing/invalid until -> 400 and no state change -----------
seed("wf-sup-none")
r <- api("/api/v1/workloads/findings/wf-sup-none/suppress", method = "POST",
         body = list())
expect_equal(r$status, 400L, "suppress without a deadline is 400")
expect_equal(row("wf-sup-none")$state[1], "firing",
             "missing deadline never suppresses")
r <- api("/api/v1/workloads/findings/wf-sup-none/suppress", method = "POST",
         body = list(until = "tomorrow-ish"))
expect_equal(r$status, 400L, "unparseable deadline is 400")

# --- unsuppress: round trip ------------------------------------------------
r <- api("/api/v1/workloads/findings/wf-sup-body/unsuppress", method = "POST")
expect_equal(r$status, 200L, "unsuppress succeeds")
expect(!identical(row("wf-sup-body")$state[1], "suppressed"),
       "unsuppress leaves the suppressed state")
r <- api("/api/v1/workloads/findings/wf-sup-body/unsuppress", method = "POST")
expect_equal(r$status, 404L, "second unsuppress is not_found")

DBI::dbDisconnect(con)
cat("workload api action tests: OK\n")
