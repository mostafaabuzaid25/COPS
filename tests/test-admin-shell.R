#!/usr/bin/env Rscript

# Administration Center (Phase A) shell tests — flag gating, IA registry,
# nav/page markup, pending bar, and the old-body → new-section mapping.

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/ui_components.R")
source("R/display_labels.R")

# Stubs for the mounted legacy bodies — these tests assert the IA mapping
# (which section mounts which surface), not the bodies' internals (covered
# by their own module tests).
cops_agent_ui <- function(id) div(id = id, class = "agent_mgmt-stub",
                                  sprintf("%s agent_mgmt", id))
cops_notify_config_ui <- function() div(id = "notify_section",
                                        "notification center stub")
cops_auth_config_ui <- function() div(id = "auth_cfg_stub")
cops_user_access_ui <- function() div(id = "user_access_stub")
cops_security_config_ui <- function() div(id = "sec_cfg_stub")
cops_backup_ui <- function() div(id = "backup_stub")

source("R/bmc_creds_ui.R")
source("R/admin_states.R")
source("R/admin_shell.R")
# Phase C section bodies — pure UI builders; backend calls inside are
# tryCatch-guarded so the stubs above suffice.
source("R/admin_sections.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
html <- function(x) as.character(x)

# --- A1: feature flag --------------------------------------------------------
# Contract: env var wins over site.yml; absent both, the flag is OFF.  Pin a
# minimal site config so the repo's shipped admin_center:true (default-on
# ships via config/site.yml, not the code path) does not leak into the
# contract check.
Sys.unsetenv("COPS_ADMIN_CENTER")
site_tmp <- tempfile("site", fileext = ".yml")
writeLines("mgmt: test-host\n", site_tmp)
Sys.setenv(COPS_SITE_CONFIG = site_tmp)
if (exists("COPS_SITE", envir = .GlobalEnv)) rm(COPS_SITE, envir = .GlobalEnv)
expect(!isTRUE(cops_admin_center_enabled()),
       "admin center defaults to OFF without env or site.yml toggle")
Sys.setenv(COPS_ADMIN_CENTER = "true")
expect(isTRUE(cops_admin_center_enabled()),
       "COPS_ADMIN_CENTER=true enables the shell")
Sys.setenv(COPS_ADMIN_CENTER = "false")
expect(!isTRUE(cops_admin_center_enabled()),
       "COPS_ADMIN_CENTER=false disables the shell")
Sys.unsetenv(c("COPS_ADMIN_CENTER", "COPS_SITE_CONFIG"))
if (exists("COPS_SITE", envir = .GlobalEnv)) rm(COPS_SITE, envir = .GlobalEnv)
unlink(site_tmp)

# --- IA registry --------------------------------------------------------------
sections <- names(COPS_ADMIN_SECTIONS)
for (needle in c("overview", "assets", "agents-fleet", "agents-enrollment",
                 "agents-updates", "bmc-profiles", "bmc-bindings",
                 "collection", "auth-status", "users-capabilities",
                 "network-boundary", "auth-audit", "activity-audit",
                 "backups", "time-machine", "api-health",
                 "comms-overview", "comms-rules", "comms-deliveries",
                 "comms-templates", "comms-routing",
                 "appearance-status", "appearance-profiles",
                 "appearance-metrics", "appearance-contrast")) {
  expect(needle %in% sections,
         sprintf("section '%s' registered", needle))
}
# Every nav item resolves to a registered section, every section is in nav.
nav_keys <- character(0)
for (grp in COPS_ADMIN_NAV) {
  for (it in grp$items) {
    if (is.list(it)) nav_keys <- c(nav_keys, unlist(it$items))
    else nav_keys <- c(nav_keys, it)
  }
}
expect(setequal(nav_keys, sections),
       "nav IA and section registry contain the same keys")
# Every section carries a breadcrumb group + purpose.
for (s in COPS_ADMIN_SECTIONS) {
  expect(nzchar(s$group %||% "") && nzchar(s$purpose %||% ""),
         sprintf("section '%s' has group + purpose", s$key))
}
# Legacy map resolves every old config_tabs value.
expect(setequal(names(COPS_ADMIN_LEGACY_MAP),
                c("Infrastructure", "Backup & Restore", "Auth Status",
                  "Security", "Users & Access", "User Activity",
                  "Notifications", "API Health", "AI Provider",
                  "Time Machine", "Reports", "Color Scheme",
                  "Cluster")),
       "legacy map covers all old config_tabs values")
expect(all(unname(COPS_ADMIN_LEGACY_MAP) %in% sections),
       "legacy map targets registered sections")

# --- Shell markup --------------------------------------------------------------
shell <- html(cops_admin_shell_ui())
expect(grepl('aria-label="Administration"', shell, fixed = TRUE),
       "persistent nav landmark present")
expect(grepl('class="cops-admin-nav-drawer"', shell, fixed = TRUE),
       "mobile <details> drawer present")
expect(grepl("<details", shell, fixed = TRUE),
       "drawer uses <details>")
expect(grepl('id="cops-admin-main"', shell, fixed = TRUE),
       "work area landmark present")
expect(grepl('uiOutput("admin_body"', shell, fixed = TRUE) ||
       grepl('id="admin_body"', shell, fixed = TRUE),
       "lazy section body output present")
expect(grepl('id="admin_pending_bar"', shell, fixed = TRUE),
       "pending bar output present")
expect(grepl('data-admin-section="overview"', shell, fixed = TRUE) &&
       grepl('data-admin-section="agents-fleet"', shell, fixed = TRUE) &&
       grepl('data-admin-section="network-boundary"', shell, fixed = TRUE) &&
       grepl('data-admin-section="comms-routing"', shell, fixed = TRUE),
       "nav links cover the IA")
# Legacy mirror attribute rides each link.
expect(grepl('data-admin-legacy="Notifications"', shell, fixed = TRUE),
       "nav links carry the config_tabs legacy mirror")

# --- Page chrome ----------------------------------------------------------------
sec <- cops_admin_section("auth-audit")
page <- html(cops_admin_section_page(sec, div("BODY")))
expect(grepl("Administration", page, fixed = TRUE) &&
       grepl("Access &amp; Security", page, fixed = TRUE) &&
       grepl("Auth audit", page, fixed = TRUE),
       "breadcrumb Administration / group / section renders")
expect(grepl("<h1", page, fixed = TRUE),
       "one h1 per section page")
expect(grepl('id="cops-admin-primary-slot"', page, fixed = TRUE),
       "primary action slot present")
expect(grepl("cops-admin-overflow-menu", page, fixed = TRUE),
       "overflow menu slot present")
expect(grepl("admin_freshness", page, fixed = TRUE),
       "freshness slot present")
# Inner-tab + anchor hints ride data attributes.
inner <- cops_admin_section("comms-deliveries")
ipage <- html(cops_admin_section_page(inner, div("x")))
expect(grepl('data-admin-inner-tabset="notify_section"', ipage, fixed = TRUE) &&
       grepl('data-admin-inner-value="deliveries"', ipage, fixed = TRUE),
       "inner tabset hint rendered")
anch <- cops_admin_section("appearance-profiles")
apage <- html(cops_admin_section_page(anch, div("x")))
expect(grepl('data-admin-anchor="Profiles"', apage, fixed = TRUE),
       "anchor hint rendered")

# --- Pending bar ------------------------------------------------------------------
bar0 <- html(cops_admin_pending_bar(0L))
expect(grepl('id="cops-pending-bar"', bar0, fixed = TRUE),
       "pending bar renders at count 0")
expect(grepl("hidden", bar0, fixed = TRUE),
       "pending bar hidden at count 0")
bar3 <- html(cops_admin_pending_bar(3L))
expect(!grepl("hidden", bar3, fixed = TRUE),
       "pending bar visible with pending changes")
expect(grepl("3 pending changes", bar3, fixed = TRUE),
       "pending count rendered")
expect(grepl('data-cops-pending="apply"', bar3, fixed = TRUE) &&
       grepl('data-cops-pending="discard"', bar3, fixed = TRUE),
       "apply/discard hooks present")

# --- Old-body → new-section mapping --------------------------------------------------
# The legacy bodies are reachable: dispatch returns the right mount points.
expect(grepl('id="inventory_view"',
             html(cops_admin_section_body("assets")), fixed = TRUE),
       "Assets mounts the inventory view")
expect(grepl("agent_mgmt", html(cops_admin_section_body("agents-fleet")),
             fixed = TRUE),
       "Agents sections mount the agent management UI")
expect(grepl("bmc_cred_table",
             html(cops_admin_section_body("bmc-profiles")), fixed = TRUE),
       "BMC profiles mounts the credential table")
expect(grepl("bmc_cred_bindings",
             html(cops_admin_section_body("bmc-bindings")), fixed = TRUE),
       "Bindings mounts the bindings table")
expect(grepl("cfg_ipmi_summary",
             html(cops_admin_section_body("collection")), fixed = TRUE),
       "Collection mounts the collection workspace")
expect(grepl("auth_audit_table",
             html(cops_admin_section_body("auth-audit")), fixed = TRUE),
       "Auth audit mounts the audit table")
expect(grepl("activity_audit_table",
             html(cops_admin_section_body("activity-audit")), fixed = TRUE),
       "Activity audit mounts the activity table")
expect(grepl("api_health_body",
             html(cops_admin_section_body("api-health")), fixed = TRUE),
       "API health mounts the health body")
expect(grepl("cfg_time_machine",
             html(cops_admin_section_body("time-machine")), fixed = TRUE),
       "Time Machine mounts snapshot settings")
expect(grepl("notify_section",
             html(cops_admin_section_body("comms-rules")), fixed = TRUE),
       "Communications mounts the notification center")
expect(grepl("cfg_color_scheme",
             html(cops_admin_section_body("appearance-status")), fixed = TRUE),
       "Appearance mounts the palette editor")
expect(grepl("admin_contrast_preview",
             html(cops_admin_section_body("appearance-contrast")),
             fixed = TRUE),
       "Contrast previews mount their own output")
expect(grepl("admin_overview_body",
             html(cops_admin_section_body("overview")), fixed = TRUE),
       "Overview mounts its status grid")

# --- Flag-off fallback preserved -----------------------------------------------------
srv <- paste(readLines("R/app_server.R", warn = FALSE), collapse = "\n")
expect(grepl("cops_admin_center_enabled()", srv, fixed = TRUE),
       "config_view checks the feature flag")
expect(grepl('tabsetPanel(id = "config_tabs"', srv, fixed = TRUE),
       "legacy config tabset remains the flag-OFF path")
expect(grepl("cops_admin_shell_ui()", srv, fixed = TRUE),
       "admin shell wired into config_view")

# --- Assets -------------------------------------------------------------------------
manifest_src <- paste(readLines("R/cache.R", warn = FALSE), collapse = "\n")
expect(grepl("admin-center.css", manifest_src, fixed = TRUE),
       "admin-center.css registered in the asset manifest")
expect(grepl("display-labels.js", manifest_src, fixed = TRUE),
       "display-labels.js registered in the asset manifest")
css <- paste(readLines("www/admin-center.css", warn = FALSE), collapse = "\n")
expect(grepl(".cops-admin-nav", css, fixed = TRUE) &&
       grepl(".cops-pending-bar", css, fixed = TRUE) &&
       grepl("700px", css, fixed = TRUE),
       "admin CSS covers nav, pending bar, mobile drawer")
urljs <- paste(readLines("www/cops-url-state.js", warn = FALSE),
               collapse = "\n")
expect(grepl("admin_section", urljs, fixed = TRUE) &&
       grepl("aria-current", urljs, fixed = TRUE) &&
       grepl("CopsPending", urljs, fixed = TRUE),
       "url-state carries admin section, aria-current, pending API")

cat("admin shell tests: OK\n")
TRUE
