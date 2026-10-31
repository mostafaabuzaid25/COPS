#!/usr/bin/env Rscript

# Host-action (graceful reboot/shutdown) service tests — mocks only, never
# touches real infrastructure.

repo <- getwd()
tmp <- tempfile("cops-host-action-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BASE = repo)
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "action-node-1,rackA,1,1,cpu,,,"),
           Sys.getenv("COPS_RACKS"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "power_safety.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "services", "host_action_service.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(actual),
                                         call. = FALSE)
}

# Seed an asset with an agent route so resolution succeeds without DNS.
cops_registry_upsert_asset(list(
  asset_id = "node-act1", inventory_name = "action-node-1",
  os_hostname = "action-node-1", agent_id = "agent-act1",
  routes_json = list(agent = "action-node-1:3835"), status = "healthy"))
cops_registry_add_alias("node-act1", "action-node-1", "test", "locked")

# --- Mocks -------------------------------------------------------------------
# Power-safety confirmation + HTTP + audit are replaced; no reboot/shutdown
# and no HTTP ever happens.
confirm_calls <- new.env()
confirm_calls$validated <- FALSE
cops_power_confirmation_create <- function(node, cmd, actor) {
  confirm_calls$created_for <- cmd
  list(action_id = "conf-1", node = node, cmd = cmd, actor = actor)
}
cops_power_confirmation_validate <- function(confirm, current_node, actor) {
  if (!confirm_calls$validated) {
    return(list(allowed = FALSE, reason = "fresh_evidence_required",
                message = "confirmation required"))
  }
  list(allowed = TRUE)
}
cops_power_live_decision <- function(...) list(allowed = TRUE)
http_env <- new.env()
http_env$last_url <- NULL
http_env$last_body <- NULL
http_env$respond_ok <- TRUE
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL) {
  http_env$last_url <- url
  http_env$last_body <- jsonlite::fromJSON(body, simplifyVector = FALSE)
  list(ok = http_env$respond_ok,
       output = list(data = list(accepted = http_env$respond_ok,
                                 request_id = "rid-1")))
}
cops_audit_api_action <- function(...) invisible(TRUE)

# A permissive actor for the happy path only.
cops_is_permitted <- function(actor, perm, roles = NULL) {
  identical(actor, "root-admin")
}

# --- Validation first ---------------------------------------------------------
r <- cops_svc_host_action("action-node-1", "reboot", actor = "root-admin")
expect(!isTRUE(r$ok), "reboot without confirmation is refused")
expect_equal(r$error$status, "confirmation_required",
             "missing confirmation fails closed")

r <- cops_svc_host_action("action-node-1", "poweroff", actor = "root-admin")
expect(!isTRUE(r$ok) && r$error$status == "invalid_request",
       "arbitrary action name rejected — only reboot|shutdown")

r <- cops_svc_host_action("action-node-1", "reboot", actor = "viewer")
expect(!isTRUE(r$ok) && r$error$status == "forbidden",
       "actor without host.reboot permission is forbidden")

# --- Confirmation flow --------------------------------------------------------
c <- cops_svc_host_action_confirm("action-node-1", "reboot", "root-admin")
expect_equal(confirm_calls$created_for, "reset",
             "reboot maps to the 'reset' confirmation class")
c <- cops_svc_host_action_confirm("action-node-1", "shutdown", "root-admin")
expect_equal(confirm_calls$created_for, "off",
             "shutdown maps to the 'off' confirmation class")
expect(is.null(cops_svc_host_action_confirm("action-node-1", "pxe",
                                            "root-admin")$action_id %||% NULL),
       "unsupported confirm action returns no confirmation")

# --- Happy path ---------------------------------------------------------------
confirm_calls$validated <- TRUE
conf <- cops_svc_host_action_confirm("action-node-1", "reboot", "root-admin")
r <- cops_svc_host_action("action-node-1", "reboot", confirm = conf,
                          actor = "root-admin")
expect(isTRUE(r$ok), "confirmed reboot dispatches")
expect_equal(r$data$state, "DISPATCHED", "dispatch state returned")
expect_equal(http_env$last_url,
             "http://action-node-1:3837/api/host-reboot",
             "request goes to the updater endpoint on port 3837")
expect_equal(http_env$last_body$operation, "host.reboot",
             "fixed operation host.reboot is sent — never a shell string")
expect(!is.null(http_env$last_body$request_id), "request_id present")
expect(http_env$last_body$expires_at > http_env$last_body$issued_at,
       "request carries an expiry window")
expect_equal(http_env$last_body$target, "agent-act1",
             "request binds to the registered agent_id")

conf <- cops_svc_host_action_confirm("action-node-1", "shutdown", "root-admin")
r <- cops_svc_host_action("action-node-1", "shutdown", confirm = conf,
                          actor = "root-admin")
expect(isTRUE(r$ok) && http_env$last_body$operation == "host.shutdown",
       "confirmed shutdown dispatches host.shutdown")

# Agent refusal propagates honestly.
http_env$respond_ok <- FALSE
conf <- cops_svc_host_action_confirm("action-node-1", "reboot", "root-admin")
r <- cops_svc_host_action("action-node-1", "reboot", confirm = conf,
                          actor = "root-admin")
expect(!isTRUE(r$ok) && r$error$status == "backend_unreachable",
       "agent refusal surfaces as backend_unreachable")

# --- agent.uninstall (self-removal via the same :3837 dispatch) ---------------
http_env$respond_ok <- TRUE
r <- cops_svc_agent_uninstall("action-node-1", actor = "viewer")
expect(!isTRUE(r$ok) && r$error$status == "forbidden",
       "uninstall without agent:manage is forbidden")

r <- cops_svc_agent_uninstall("action-node-1", actor = "root-admin")
expect(isTRUE(r$ok), "uninstall dispatches for a permitted actor")
expect_equal(http_env$last_url,
             "http://action-node-1:3837/api/agent/uninstall",
             "uninstall targets the updater uninstall endpoint")
expect_equal(http_env$last_body$operation, "agent.uninstall",
             "fixed operation agent.uninstall is sent")
expect(!is.null(http_env$last_body$request_id), "request_id present")
expect(http_env$last_body$expires_at > http_env$last_body$issued_at,
       "uninstall request carries an expiry window")
expect_equal(http_env$last_body$target, "agent-act1",
             "uninstall binds to the registered agent_id")
expect_equal(r$data$state, "DISPATCHED",
             "uninstall returns DISPATCHED — node goes dark, no callback")

http_env$respond_ok <- FALSE
r <- cops_svc_agent_uninstall("action-node-1", actor = "root-admin")
expect(!isTRUE(r$ok) && r$error$status == "backend_unreachable",
       "uninstall refusal surfaces as backend_unreachable")
http_env$respond_ok <- TRUE

cat("host action service tests: OK\n")
