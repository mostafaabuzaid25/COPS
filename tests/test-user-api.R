#!/usr/bin/env Rscript
# tests/test-user-api.R — /api/v1/users, /api/v1/incidents,
# /api/v1/warnings capability matrix + manual send end-to-end.
# Temp DBs, synthetic users, mock session tokens — no live mail.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "user_store.R"))) repo <- getwd()

tmp <- tempfile("cops-uapi-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "",
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_WORKLOAD_POLICIES_CONFIG = file.path(tmp,
                                                   "workload_policies.yml"),
           COPS_USERS_DB = file.path(tmp, "users.sqlite"),
           COPS_NOTIFY_DB = file.path(tmp, "notifications.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_NOTIFICATIONS_CONFIG = "",
           COPS_ENV = "test",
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
            "notification_config.R", "notification_time.R",
            "notification_store.R", "notification_rules.R",
            "notification_templates.R", "zzz_brand_email.R",
            "mail_discovery.R", "auth_email.R", "notification_delivery.R",
            "workload_store.R", "workload_policy.R",
            "services/workload_service.R", "api/routes_workloads.R",
            "user_store.R", "reputation.R", "user_identity.R",
            "user_warning_templates.R", "user_warning_engine.R",
            "services/user_service.R", "api/routes_users.R",
            "http_api.R"))
  source(file.path(repo, "R", f))
cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE
invisible(cops_site())
cops_auth_init_db()
cops_notify_init_db()
COPS_NOTIFICATION_CFG$enabled <- TRUE

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b), call. = FALSE)
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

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
  if (length(caps)) {
    have <- tryCatch(DBI::dbGetQuery(acon2,
      "SELECT name FROM sqlite_master WHERE type='table' AND name='user_capabilities'"),
      error = function(e) data.frame())
    if (nrow(have)) for (cp in caps)
      DBI::dbExecute(acon2,
        "INSERT OR REPLACE INTO user_capabilities (username, capability, granted_by) VALUES (?,?,?)",
        list(user, cp, "test"))
  }
  # REST access-state parity: every sessioned fixture account needs an
  # ALLOWED user_access row — no row resolves the default (PENDING).
  DBI::dbExecute(acon2,
    "INSERT OR REPLACE INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (?,?,?,?,?)",
    list(user, "ALLOWED", "test", "test", ""))
  cops_auth_db_close(acon); cops_auth_db_close(acon2)
  tok
}

tok_none <- mk_session("anon1")
tok_view <- mk_session("uview", c("user:profile:view"))
tok_admin <- mk_session("uadmin", c(
  "user:profile:view", "user:profile:manage", "user:warning:view",
  "user:warning:send", "user:warning:templates:manage",
  "user:warning:auto:manage", "user:warning:history:view",
  "reputation:credit:reset", "reputation:incident:review"))
tok_send_only <- mk_session("usendonly", c("user:warning:send"))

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

# --- fixture: one verified user ----------------------------------------------
cuid <- cops_user_upsert(list(network_id = "apiuser1",
                            display_name = "API User"))
cops_user_set_email(cuid, "apiuser1@example.edu", TRUE, "test")

# --- capability matrix --------------------------------------------------------
r <- api("/api/v1/users", token = tok_none)
expect_equal(r$status, 403L, "users list denied without user:profile:view")
r <- api(paste0("/api/v1/users/", cuid), token = tok_none)
expect_equal(r$status, 403L, "profile denied without user:profile:view")
r <- api("/api/v1/users", token = tok_view)
expect_equal(r$status, 200L, "users list allowed with user:profile:view")
b <- body_of(r)
expect(any(vapply(b$data$users, function(u)
  identical(u$canonical_user_id, cuid), logical(1))),
  "user list contains the fixture user")

r <- api("/api/v1/warnings/templates", token = tok_view)
expect_equal(r$status, 403L,
             "template catalog needs user:warning:view")
r <- api("/api/v1/warnings/templates", token = tok_admin)
expect_equal(r$status, 200L, "catalog allowed for admin")
b <- body_of(r)
expect_equal(length(b$data$templates), 13L, "13 templates via REST")

r <- api("/api/v1/warnings/send", method = "POST", token = tok_view,
         body = list(user_id = cuid, template_id = "user_usage_advisory"))
expect_equal(r$status, 403L, "send denied without user:warning:send")
r <- api(paste0("/api/v1/users/", cuid, "/credit-reset"),
         method = "POST", token = tok_admin,
         body = list(target = 100, reason = "verify"))
expect_equal(r$status, 200L, "credit reset allowed for admin")
r <- api(paste0("/api/v1/users/", cuid, "/credit-reset"),
         method = "POST", token = tok_send_only,
         body = list(target = 100, reason = "nope"))
expect_equal(r$status, 403L, "credit reset needs reputation:credit:reset")

# --- manual send end-to-end via REST ------------------------------------------
# Separate user: the credit-reset lifecycle notice above correctly trips
# the 24h per-user cooldown for apiuser1.
cuid2 <- cops_user_upsert(list(network_id = "apiuser2",
                             display_name = "API User Two"))
cops_user_set_email(cuid2, "apiuser2@example.edu", TRUE, "test")
r <- api("/api/v1/warnings/preview", method = "POST", token = tok_admin,
         body = list(user_id = cuid2, template_id = "user_usage_advisory"))
expect_equal(r$status, 200L, "preview allowed")
b <- body_of(r)
expect(isTRUE(b$data$preview$sendable), "preview sendable")
expect(grepl("apiuser2@example.edu", b$data$preview$recipient),
       "preview resolves verified recipient")

r <- api("/api/v1/warnings/send", method = "POST", token = tok_admin,
         body = list(user_id = cuid2, template_id = "user_usage_advisory"))
expect_equal(r$status, 200L, "manual send queues via REST")
b <- body_of(r)
if (!nzchar(cops_or_dash(b$data$message_id, ""))) str(b)
expect(nzchar(b$data$message_id), "send returns message id")

r <- api(paste0("/api/v1/users/", cuid2, "/notices"), token = tok_admin)
expect_equal(r$status, 200L, "notice history readable")
b <- body_of(r)
expect(length(b$data$deliveries) >= 1L, "deliveries include the send")
expect(identical(b$data$deliveries[[1]]$credit_after, 100L),
       "delivery shows authoritative balance 100")

# --- incidents via REST --------------------------------------------------------
r <- api("/api/v1/incidents", token = tok_view)
expect_equal(r$status, 200L, "incident list allowed with profile.view")

# send-only cannot view profiles (separation of duties)
r <- api("/api/v1/users", token = tok_send_only)
expect_equal(r$status, 403L,
             "warning.send alone must not expose user profiles")

cat("user api tests: OK\n")
