#!/usr/bin/env Rscript
# tests/test-workload-api.R — in-process /api/v1/workloads surface:
# capability matrix (403 without grant), masked vs revealed readers,
# policy PUT authority.  Temp DBs + fixture store rows only.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "workload_store.R"))) repo <- getwd()

tmp <- tempfile("cops-wlapi-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"),
           COPS_SUPERUSERS = "ops",
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_WORKLOAD_POLICIES_CONFIG = file.path(tmp,
                                                   "workload_policies.yml"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_ENV = "development",
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"))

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
writeLines('{"version":1,"mode":"NORMAL"}',
           Sys.getenv("COPS_AUTH_MODE_FILE"))

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b), call. = FALSE)
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

# --- sessions: unprivileged user, workload viewer, revealing reader -----
mk_session <- function(user, caps = character(0)) {
  tok <- paste0("tok-", user)
  acon <- cops_auth_runtime_db()
  ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  DBI::dbExecute(acon, paste0(
    "INSERT OR REPLACE INTO auth_sessions ",
    "(session_id_hash, username, auth_method, created_at, ",
    "last_activity_at, expires_at, status) ",
    "VALUES (?,?,?,?,?,?,'ACTIVE')"),
    list(as.character(openssl::sha256(tok)), user, "cas", ts, ts, exp))
  acon2 <- cops_auth_db()
  # Auth-policy parity: REST now re-reads user_access per request — a
  # sessioned account with no row resolves the default state (PENDING)
  # and is denied.  Fixture accounts need an explicit ALLOWED row.
  acc <- tryCatch(DBI::dbGetQuery(acon2,
    "SELECT name FROM sqlite_master WHERE type='table' AND name='user_access'"),
    error = function(e) data.frame())
  if (nrow(acc))
    DBI::dbExecute(acon2, paste0(
      "INSERT OR REPLACE INTO user_access ",
      "(username, state, created_by, updated_by, previous_state) ",
      "VALUES (?,?,?,?,?)"), list(user, "ALLOWED", "test", "test", ""))
  if (length(caps)) {
    have <- tryCatch(DBI::dbGetQuery(acon2,
      "SELECT name FROM sqlite_master WHERE type='table' AND name='user_capabilities'"),
      error = function(e) data.frame())
    if (nrow(have)) for (cp in caps)
      DBI::dbExecute(acon2,
        "INSERT OR REPLACE INTO user_capabilities (username, capability, granted_by) VALUES (?,?,?)",
        list(user, cp, "test"))
  }
  cops_auth_db_close(acon); cops_auth_db_close(acon2)
  tok
}
tok_none <- mk_session("viewonly")
tok_wv <- mk_session("wviewer", c("workload:view"))
tok_rv <- mk_session("revealr", c("workload:view", "user:activity:read"))
tok_mgr <- mk_session("wmanager", c("workload:view",
                                   "workload:policy:manage",
                                   "workload:finding:ack",
                                   "workload:finding:suppress"))

api <- function(path, qs = "", method = "GET", token, body = NULL) {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = token)
  if (!is.null(body)) {
    raw <- charToRaw(as.character(jsonlite::toJSON(body,
                                                   auto_unbox = TRUE)))
    req$rook.input <- list(read = function() raw)
  }
  cops_http_api(req)
}

# --- fixture: one ok sample with users + processes ----------------------
con <- cops_workload_db()
sid <- cops_workload_record_sample("login01", TRUE,
  list(users = list(list(user = "alice", uid = 1005, processes = 4,
                         cpu_pct = 480, rss_bytes = 2e9, sessions = 2)),
       active_users = 1, session_count = 2),
  list(list(user = "alice", uid = 1005, pid = 777, ppid = 1,
            comm = "hpcapp", cpu_pct = 480, rss_bytes = 2e9,
            elapsed_s = 900)),
  NULL, con)

# --- fixture: users rows only — summary counts must derive from rows ----
sid2 <- cops_workload_record_sample("login02", TRUE,
  list(users = list(list(user = "bob", uid = 1006, processes = 3,
                         cpu_pct = 120, rss_bytes = 1e9, sessions = 2),
                    list(user = "carol", uid = 1007, processes = 1,
                         cpu_pct = 40, rss_bytes = 5e8, sessions = 1))),
  list(), NULL, con)
cnt <- DBI::dbGetQuery(con, paste(
  "SELECT user_count, session_count FROM workload_samples",
  "WHERE rowid = ?"), params = list(sid2))
expect_equal(cnt$user_count[1], 2L,
             "user_count falls back to the users row count")
expect_equal(cnt$session_count[1], 3L,
             "session_count falls back to the per-row sessions sum")

# --- missing capability -> 403 ------------------------------------------
r <- api("/api/v1/workloads/overview", token = tok_none)
expect_equal(r$status, 403L, "no-capability actor must get 403")
r <- api("/api/v1/workloads/users", token = tok_none)
expect_equal(r$status, 403L, "no-capability actor must get 403 on users")
r <- api("/api/v1/workloads/policies", token = tok_wv, method = "PUT",
         body = list(config = list()))
expect_equal(r$status, 403L,
             "policy PUT without workload.policy.manage must be 403")

# --- workload.view -> masked users ---------------------------------------
r <- api("/api/v1/workloads/users","node=login01", token = tok_wv)
expect_equal(r$status, 200L, "workload.view must reach users endpoint")
b <- body_of(r)
expect(isTRUE(b$ok), "users response ok")
expect(length(b$data$users) >= 1, "users endpoint must return rows")
expect(all(grepl("^uid:", vapply(b$data$users, function(u)
  as.character(u$user), character(1)))),
  "masked reader must see uid:<n> handles")

# --- user.activity.read -> names ----------------------------------------
r <- api("/api/v1/workloads/users","node=login01", token = tok_rv)
expect_equal(r$status, 200L, "reveal actor must reach users endpoint")
b <- body_of(r)
expect(any(vapply(b$data$users, function(u)
  identical(as.character(u$user), "alice"), logical(1))),
  "revealed reader must see real usernames")
r <- api("/api/v1/workloads/processes","node=login01", token = tok_rv)
b <- body_of(r)
expect(any(vapply(b$data$processes, function(p)
  identical(as.character(p$comm), "hpcapp"), logical(1))),
  "revealed process rows must include comm")

# masked findings page for workload.view
r <- api("/api/v1/workloads/findings", token = tok_wv)
expect_equal(r$status, 200L, "workload.view must reach findings")

# --- state=active excludes acknowledged/suppressed/resolved --------------
wl_find <- function(fid, state) {
  DBI::dbExecute(con, paste0(
    "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
    "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
    "occurrences, evidence_json, fingerprint, dry_run) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
    params = list(fid, "login_cpu", "cpu", "login01", "alice", 1005, 777,
                  "hpcapp", state, "HIGH",
                  "2026-01-01T00:00:00Z", "2026-01-01T01:00:00Z",
                  "{}", paste0("fp-", fid)))
}
wl_find("wf-active-f", "firing")
wl_find("wf-active-p", "pending")
wl_find("wf-active-r", "recovering")
wl_find("wf-ack", "acknowledged")
wl_find("wf-sup", "suppressed")
wl_find("wf-res", "resolved")
r <- api("/api/v1/workloads/findings","state=active", token = tok_wv)
b <- body_of(r)
states <- vapply(b$data$findings, function(f) f$state, character(1))
expect(all(states %in% c("pending", "firing", "recovering")) &&
       length(states) == 3,
       "state=active must return only pending/firing/recovering rows")
r <- api("/api/v1/workloads/findings","state=acknowledged", token = tok_wv)
b <- body_of(r)
expect(length(b$data$findings) == 1 &&
       identical(b$data$findings[[1]]$state, "acknowledged"),
       "state=acknowledged must return only acknowledged rows")

# --- policy GET/PUT ------------------------------------------------------
r <- api("/api/v1/workloads/policies", token = tok_wv)
expect_equal(r$status, 200L, "workload.view must read policies")
b <- body_of(r)
expect(isTRUE(b$ok), "policies response ok")

cfg <- cops_workload_policies()$cfg
cfg$poll_interval_s <- 180
r <- api("/api/v1/workloads/policies", token = tok_mgr, method = "PUT",
         body = list(config = cfg))
expect_equal(r$status, 200L, "manager PUT must succeed")
expect(file.exists(file.path(tmp, "workload_policies.yml")),
       "PUT must persist the policy file")
loaded <- cops_workload_policies()
expect_equal(as.numeric(loaded$cfg$poll_interval_s), 180,
             "PUT must apply the config")

# invalid config rejected
bad <- cfg; bad$poll_interval_s <- 5
r <- api("/api/v1/workloads/policies", token = tok_mgr, method = "PUT",
         body = list(config = bad))
expect_equal(r$status, 400L, "invalid policy PUT must be 400")

# --- overview + trend ----------------------------------------------------
r <- api("/api/v1/workloads/overview", token = tok_wv)
expect_equal(r$status, 200L, "overview reachable")
r <- api("/api/v1/workloads/trend","node=login01&hours=2", token = tok_wv)
expect_equal(r$status, 200L, "trend reachable")

cat("workload api tests: OK\n")
