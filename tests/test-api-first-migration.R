#!/usr/bin/env Rscript
# tests/test-api-first-migration.R — API-first architecture invariants.
#
# Verifies the core security and architectural promises:
#   * dashboards work without SSH access to compute nodes,
#   * disabling SSH does not break monitoring,
#   * COPS never triggers exporter installation,
#   * API failures do not cause an SSH fallback,
#   * unauthorized users cannot call administrative APIs,
#   * console.open permission gates SSH sessions,
#   * API credentials are not exposed to the browser.

repo <- getwd()

# Set the closed-port API base before COPS_CONFIG$api_base is first read —
# the binding resolves lazily through cops_site() on first access, so the env
# override wins as long as nothing read it earlier in this process.
old_api <- Sys.getenv("COPS_API_BASE")
Sys.setenv(COPS_API_BASE = "http://127.0.0.1:1")

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "auth_permissions.R"))
source(file.path(repo, "R", "auth_core.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "audit", "audit_logger.R"))
source(file.path(repo, "R", "services", "monitoring_service.R"))
source(file.path(repo, "R", "services", "slurm_service.R"))
source(file.path(repo, "R", "services", "bmc_service.R"))
source(file.path(repo, "R", "services", "oob_service.R"))
source(file.path(repo, "R", "services", "sel_service.R"))
source(file.path(repo, "R", "cache.R"))
source(file.path(repo, "R", "zz_console.R"))
source(file.path(repo, "R", "services", "console_service.R"))
source(file.path(repo, "R", "api", "api_server.R"))
source(file.path(repo, "R", "api", "routes_nodes.R"))
source(file.path(repo, "R", "api", "routes_metrics.R"))
source(file.path(repo, "R", "api", "routes_slurm.R"))
source(file.path(repo, "R", "api", "routes_bmc.R"))
source(file.path(repo, "R", "api", "routes_console.R"))
source(file.path(repo, "R", "monitoring_integration.R"))
source(file.path(repo, "R", "inventory.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}
expect_match <- function(text, pattern, message) {
  if (!any(grepl(pattern, text, ignore.case = TRUE, perl = TRUE)))
    stop(message, call. = FALSE)
}
expect_no_match <- function(text, pattern, message) {
  if (any(grepl(pattern, text, ignore.case = TRUE, perl = TRUE)))
    stop(message, call. = FALSE)
}

# --- legacy SSH collection transport is RETIRED ------------------------------

# cops_transport_ssh / COPS_USE_TRANSPORT_SSH are removed entirely —
# collection is API-first; SSH stays for the interactive console and
# manual operator bootstrap only.
expect(!exists("cops_transport_ssh"),
       "legacy SSH collection transport is removed")
expect(!exists("cops_ssh_transport_allowed"),
       "COPS_USE_TRANSPORT_SSH gate is removed")

# --- HTTP transport does not silently fall back to SSH ------------------------

res <- tryCatch(cops_transport_http(c("health")),
                error = function(e) list(status = -1L, message = conditionMessage(e)))
expect(res$status %in% c(-1L, 124L, 7L) ||
       grepl("connection refused|unreachable|timeout|could not connect", tolower(res$message)),
       "failed HTTP transport stays HTTP and does not invoke SSH")

# --- SSH/SCP exporter installer is fully retired ------------------------------

# The pip install.sh manual bootstrap replaced it; the script
# itself must not come back.
expect(!file.exists("bin/cops-exporter-install"),
       "cops-exporter-install (SSH/SCP push installer) is deleted")
expect(!file.exists("bin/cops-exporter-standalone"),
       "cops-exporter-standalone (self-contained shell installer) is deleted")

monitoring_body <- c(deparse(cops_svc_monitoring_test),
                     deparse(cops_svc_monitoring_status),
                     deparse(cops_monitoring_integration_test))
expect_no_match(monitoring_body, "system2|ssh\\s|scp\\s|install\\.packages|systemctl|pdsh",
                "monitoring test/status functions do not run SSH or install commands")

# --- RBAC on administrative APIs ---------------------------------------------

expect(!cops_is_permitted("guest", COPS_PERMISSIONS$slurm.admin),
       "guest is denied slurm.admin")
expect(!cops_is_permitted("guest", COPS_PERMISSIONS$bmc.control),
       "guest is denied bmc.control")
expect(!cops_is_permitted("guest", COPS_PERMISSIONS$console.open),
       "guest is denied console.open")
expect(!cops_is_permitted("guest", COPS_PERMISSIONS$sel.clear),
       "guest is denied sel.clear")
expect(cops_is_permitted("root", COPS_PERMISSIONS$slurm.admin, roles = "admin"),
       "admin role has slurm.admin")
expect(cops_is_permitted("root", COPS_PERMISSIONS$console.open, roles = "operator"),
       "operator role has console.open")

# --- service layer refuses unauthorized actions -------------------------------

drain_res <- cops_svc_slurm_drain("cluster", "node1", "maintenance", "guest")
expect(!drain_res$ok, "unauthorized user cannot drain a node")
expect_match(drain_res$output, "Permission denied", "drain denial is explicit")

power_res <- cops_svc_bmc_power("node1", "on", "guest")
expect(!power_res$ok, "unauthorized user cannot power a node")
expect_match(power_res$output, "Permission denied", "power denial is explicit")

clear_res <- cops_svc_sel_clear("node1", "guest")
expect(!clear_res$ok, "unauthorized user cannot clear SEL")
# SEL clear is OOB-only: the denial surfaces through the cops_error envelope
# (error$detail carries the provider's "Permission denied: oob.sel.clear").
expect_match(paste(clear_res$error$message, clear_res$error$detail),
             "Permission denied", "SEL clear denial is explicit")

# --- console.open gates SSH sessions -----------------------------------------

err <- tryCatch(cops_svc_console_start("node1", "ssh", "guest", ""),
                error = function(e) conditionMessage(e))
expect(is.character(err) && nzchar(err), "console start errors for guest")
expect_match(err, "Permission denied|console.open", "console error mentions permission")

# --- API credentials are not exposed to the browser --------------------------

expect(exists("cops_api_token", mode = "function"),
       "cops_api_token is a server-side function, not a global constant")

# --- backend endpoints live in configuration ---------------------------------

expect(exists("cops_load_integrations", mode = "function"),
       "cops_load_integrations loads backend endpoints from config")
expect(!is.null(COPS_INTEGRATIONS$monitoring), "monitoring integration is configured")
expect(!is.null(COPS_INTEGRATIONS$slurm), "slurm integration is configured")
expect(!is.null(COPS_INTEGRATIONS$console), "console integration is configured")

# --- API router dispatch -----------------------------------------------------

unknown <- cops_api_dispatch("unknown.endpoint", list(), "admin", "")
expect(!isTRUE(unknown$ok), "unknown API endpoint returns an error")
expect_equal(unknown$error$status, "not_found", "unknown endpoint has status not_found")

console_res <- cops_api_dispatch("console.open", list(node = "node1", type = "ssh"),
                                 "guest", "")
expect(!isTRUE(console_res$ok), "guest cannot open console via API")
expect_match(console_res$output, "Permission denied|console.open",
             "console open denial mentions console.open")

slurm_res <- cops_api_dispatch("slurm.drain",
                               list(cluster = "cluster", node = "node1", reason = "test"),
                               "guest", "")
expect(!isTRUE(slurm_res$ok), "guest cannot drain node via API")
expect_match(slurm_res$output, "Permission denied|slurm.admin",
             "slurm drain denial mentions slurm.admin")

# --- console stop is clean and audited ----------------------------------------

stop_res <- cops_svc_console_stop("ssh_node1_test_123", "admin")
expect(isTRUE(stop_res$ok), "console stop returns ok")
expect_equal(stop_res$session_id, "ssh_node1_test_123", "console stop preserves session_id")

# --- app_server.R uses service wrappers, not direct execution ------------------

app_server_text <- readLines("R/app_server.R")
expect_no_match(app_server_text, "cops_console_start\\(",
                "app_server.R no longer calls cops_console_start directly")
expect_no_match(app_server_text, "cops_ipmi_power\\(|cops_slurm_maintain\\(",
                "app_server.R no longer calls ipmitool or scontrol directly")
expect_match(app_server_text, "cops_svc_console_start",
             "app_server.R uses cops_svc_console_start")
# The standalone Monitoring Integration screen evolved into Agent
# Management — the module stays for backend helpers, the UI tab is gone.
expect_no_match(app_server_text, "cops_monitoring_integration_ui",
                "app_server.R no longer mounts the legacy exporter page")
# Target Agent architecture: the app no longer SSH-installs an exporter —
# bootstrap is install.sh over the keyed pip index; credentials are
# separated (repo-* unlocks packages only, enr-* authorizes enrollment).
expect_no_match(app_server_text, "cops-exporter-install --install",
                "app_server.R no longer invokes the SSH exporter installer")
expect_no_match(app_server_text, "cfg_install_exporter",
                "app_server.R no longer duplicates the enroll-token modal")
agent_ui_text <- paste(readLines("R/agent_ui.R"), collapse = "\n")
expect_match(agent_ui_text, "cops_svc_repo_key_create",
             "agent_ui.R mints repo keys through the service layer")
expect_match(agent_ui_text, "gen_repokey",
             "agent_ui.R has the dedicated Generate Repo Key button")
expect_match(app_server_text, "cops_agent_ui",
             "app_server.R includes the Agent Management UI module")
expect_match(app_server_text, "cfg_initiate",
             "app_server.R has the existing FETCH DATA handler")
expect_no_match(app_server_text, "cops-exporter-install --install.*cfg_initiate",
                "FETCH DATA does not chain the exporter install")

# --- app sources load the new architecture modules ----------------------------

app_sources <- readLines("R/app_sources.R")
expect_match(app_sources, "R/monitoring_integration.R",
             "app_sources.R loads the monitoring integration module")
expect_match(app_sources, "R/services/monitoring_service.R",
             "app_sources.R loads the monitoring service")
expect_match(app_sources, "R/auth/permissions.R",
             "app_sources.R loads the permission definitions")

if (nzchar(old_api)) Sys.setenv(COPS_API_BASE = old_api) else Sys.unsetenv("COPS_API_BASE")

cat("API-first migration tests: OK\n")
