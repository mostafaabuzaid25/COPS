#!/usr/bin/env Rscript

# Reports tab retirement — the main-nav REPORTS tab is retired and its only
# unique surface (the published report cards + regenerate action) lives under
# Config → Reports.  Backend reporting services (prewarm, publication,
# allowlisted artifact resource, weekly reporting) are intentionally retained;
# only the navigation surface is removed.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

app <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
server <- paste(readLines("R/app_server.R", warn = FALSE), collapse = "\n")
admin <- paste(readLines("R/admin_shell.R", warn = FALSE), collapse = "\n")
cache <- paste(readLines("R/cache.R", warn = FALSE), collapse = "\n")
rui <- paste(readLines("R/report_ui.R", warn = FALSE), collapse = "\n")
urlstate <- paste(readLines("www/cops-url-state.js", warn = FALSE), collapse = "\n")
topo <- paste(readLines("www/network-topology.js", warn = FALSE), collapse = "\n")

# --- 1. Reports absent from every navigation surface -------------------------
expect(!grepl('tabPanel("REPORTS"', app, fixed = TRUE),
       "REPORTS tabPanel removed from the main tabset")
expect(!grepl('value = "Reports"', app, fixed = TRUE),
       "no main_nav tab keeps the retired Reports value")
expect(!grepl('c("REPORTS", "Reports")', app, fixed = TRUE),
       "REPORTS removed from the nav-menu item list")
expect(!grepl('main_nav == "Reports"', server, fixed = TRUE),
       "no server wiring still branches on the retired main_nav value")
expect(!grepl('"Reports" = list', cache, fixed = TRUE),
       "no tab-scoped asset bundle remains for the retired tab")
expect(!grepl('a[data-value="Reports"]',
              paste(readLines("tests/ui/responsive.js", warn = FALSE), collapse = "\n"),
              fixed = TRUE),
       "responsive fixture no longer navigates to the retired tab")
expect(!grepl("nav: 'Reports'",
              paste(readLines("tests/ui/workspace-perf.js", warn = FALSE), collapse = "\n"),
              fixed = TRUE),
       "workspace perf fixture no longer visits the retired tab")

# --- 2. Migrated workspace keeps the capability + controls -------------------
expect(grepl('output$reports_body <- renderUI({\n    req(session_capability_cached("inventory:view"))',
             server, fixed = TRUE),
       "report body keeps the same inventory:view read gate")
expect(!grepl('output$reports_page', server, fixed = TRUE),
       "old reports_page output id removed")
expect(grepl('tabPanel("Reports",\n          tagList(uiOutput("reports_body")',
             server, fixed = TRUE),
       "legacy Config tabset mounts the migrated report body")
expect(grepl('observeEvent(input$regenerate_reports', server, fixed = TRUE) &&
       grepl('cops_guard_capability(authenticated, session_user, "collection:run"',
             server, fixed = TRUE),
       "regenerate action keeps its collection:run capability guard")
expect(grepl('pending_action(list(type = "report_regen"', server, fixed = TRUE) &&
       grepl('cops_job_add("report"', server, fixed = TRUE),
       "report regeneration job submission retained")
expect(grepl('cops_audit_log("report_regeneration"', server, fixed = TRUE),
       "report regeneration audit trail retained")

# --- 3. Administration Center registration ------------------------------------
expect(grepl('reports = list(\n    key = "reports", label = "Reports", group = "Operations & Recovery",\n    legacy = "Reports"',
             admin, fixed = TRUE),
       "admin section registry carries reports under Operations & Recovery")
expect(grepl('"reports", "api-health"', admin, fixed = TRUE),
       "reports appears in the admin nav group order")
expect(grepl('"Reports" = "reports"', admin, fixed = TRUE),
       "legacy section map resolves the retired tab name")
expect(grepl('reports = uiOutput("reports_body")', admin, fixed = TRUE),
       "admin section mounts the shared report body output")

# --- 4. Old URLs redirect and history keeps working ---------------------------
expect(grepl("RETIRED_TAB_REDIRECTS", urlstate, fixed = TRUE) &&
       grepl("'reports': {tab: 'Config', section: 'Reports'}", urlstate, fixed = TRUE),
       "retired tab map redirects ?tab=Reports to Config → Reports")
expect(grepl("history.replaceState({copsTab: hit.tab, copsSection: hit.section}",
             urlstate, fixed = TRUE),
       "redirect replaces the history entry so Back/Forward stay usable")
expect(grepl("var tab = retireTabIfNeeded();", urlstate, fixed = TRUE),
       "redirect applies on restore and popstate paths")
expect(grepl("function applyLegacySection(attempt)", urlstate, fixed = TRUE) &&
       grepl('#config_tabs a[data-value="', urlstate, fixed = TRUE),
       "legacy ?section= deep-link bridge exists for the old Config tabset")
expect(grepl("'Reports': 'reports'", urlstate, fixed = TRUE),
       "admin-mode legacy section map resolves Reports → reports")
expect(grepl("saved.main_nav === 'Reports'", topo, fixed = TRUE),
       "stored navigation state normalizes the retired tab")

# --- 5. Capability surface stays intact ---------------------------------------
expect(grepl('cops_reports_page_ui <- function()', rui, fixed = TRUE) &&
       grepl('cops_config_workspace(', rui, fixed = TRUE),
       "report body refactored into the shared config workspace shell")
expect(grepl('cops_action_button("regenerate_reports"', rui, fixed = TRUE) &&
       grepl('uiOutput("reports_generation_status"', rui, fixed = TRUE),
       "regenerate button + status output ids preserved")
expect(grepl('paste0("reports/", filename)', rui, fixed = TRUE),
       "report artifact links keep the allowlisted /reports/ resource path")

# --- 6. Backend services + artifact resource preserved ------------------------
expect(grepl('cops_reports_build_public_site()', app, fixed = TRUE) &&
       grepl('addResourcePath("reports", COPS_PUBLIC_REPORTS_ROOT)', app, fixed = TRUE),
       "curated public report artifacts remain served under /reports/")
expect(file.exists("bin/cops-report-prewarm"),
       "scheduled report prewarm worker retained")
expect(grepl('reports.css', cache, fixed = TRUE),
       "reports.css still ships inside the Config bundle")

# --- 7. Documentation points at the new home ----------------------------------
reports_doc <- paste(readLines("docs/reports.md", warn = FALSE), collapse = "\n")
guide_doc <- paste(readLines("docs/user-guide.md", warn = FALSE), collapse = "\n")
expect(grepl("Config → Reports", reports_doc, fixed = TRUE) &&
       !grepl("Open the main **Reports** tab", reports_doc, fixed = TRUE),
       "reports guide points at Config → Reports")
expect(grepl("Config → Reports", guide_doc, fixed = TRUE) &&
       !grepl("Open the **Reports** tab to use the Report Center",
              guide_doc, fixed = TRUE),
       "user guide points at Config → Reports")

cat("reports retirement tests: OK\n")
