# Fixture-only role/session setup for mission-control-roles.js. This does not
# authenticate against live CAS, modify Linux identities, or change auth code.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 1L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB", "COPS_AUTH_MODE_FILE",
              "COPS_AUDIT_LOG", "COPS_AGENT_REGISTRY", "COPS_WORKLOAD_DB",
              "COPS_WORKLOAD_POLICIES_CONFIG")) {
  value <- normalizePath(Sys.getenv(key), mustWork = FALSE)
  stopifnot(startsWith(value, paste0(work, "/")))
}
source("R/site.R")
source("R/utils.R")
source("R/startup_guard.R")
cops_fixture_guard()
for (file in c("auth.R", "auth_audit.R", "auth_storage.R", "auth_identity.R",
               "auth_config.R", "auth_sessions.R", "auth_access.R",
               "auth_password.R", "auth_rate_limit.R", "auth_mode.R",
               "auth_permissions.R", "auth_core.R")) source(file.path("R", file))

provider <- cops_auth_provider_file()
cops_fixture_guard(extra_paths = provider)
stopifnot(startsWith(normalizePath(provider, mustWork = FALSE), paste0(work, "/")))
writeLines('{"provider":"cas"}', provider)
principals <- c(viewer = "nobody", operator = "daemon")
sessions <- lapply(names(principals), function(role) {
  username <- unname(principals[[role]])
  stopifnot(cops_server_user_exists(username))
  cops_user_allow(username, actor = "root", reason = "isolated appearance role browser fixture")
  # Use the current default group contract, not the legacy role shim
  # (the latter predates workload:view on cops-operator).
  caps <- cops_default_permission_map()[[paste0("cops-", role)]]
  stopifnot(length(caps) > 0L,
    !any(c("user:activity:read", "workload:users:reveal") %in% caps),
    identical("workload:view" %in% caps, identical(role, "operator")))
  cops_user_capabilities_set(username, caps, actor = "root",
                             reason = "isolated appearance role browser fixture")
  token <- cops_session_create(username, source_ip = "127.0.0.1",
                               user_agent = "mission-control-role-fixture", auth_method = "cas")
  stopifnot(is.character(token), nzchar(token))
  ctx <- cops_auth_session_context(token)
  stopifnot(isTRUE(ctx$ok), identical(cops_capabilities_to_role(ctx$ctx$capabilities), role))
  list(role = role, username = username, capabilities = ctx$ctx$capabilities,
       capability_source = paste0("cops_default_permission_map$cops-", role),
       token = token)
})
# Root already exists in the ordinary fixture with an ACTIVE password row.
# Its wildcard comes from the existing superuser contract; add no grant.
root_token <- cops_session_create("root", source_ip = "127.0.0.1",
  user_agent = "mission-control-role-fixture", auth_method = "password")
root_ctx <- cops_auth_session_context(root_token)
stopifnot(isTRUE(root_ctx$ok), identical(root_ctx$ctx$capabilities, "*"))
sessions[[length(sessions) + 1L]] <- list(role = "root", username = "root",
  capabilities = root_ctx$ctx$capabilities, capability_source = "existing superuser wildcard",
  token = root_token)
cat("ROLE_SESSIONS=", as.character(jsonlite::toJSON(sessions, auto_unbox = TRUE)), "\n", sep = "")
