#!/usr/bin/env Rscript

# Static integration assertions for Shiny output/action boundaries. Backend
# capability semantics have executable tests elsewhere; these checks ensure the
# app wiring cannot silently regress to authentication-only or broad-directory
# publication.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

app <- paste(c(
  readLines("app.R", warn = FALSE),
  readLines("R/app_server.R", warn = FALSE)
), collapse = "\n")
count_fixed <- function(needle) length(strsplit(app, needle, fixed = TRUE)[[1]]) - 1L

expect(!file.exists("R/auth_server.R"),
       "unused weaker duplicate authentication server remains deleted")
expect(grepl("cops_filter_snapshot_for_capabilities(data, session_capabilities())",
             app, fixed = TRUE),
       "all rendered snapshot data crosses the capability filter")
expect(grepl('observeEvent(input$node_click, {\n    if (!session_data_allowed("nodes:view")) return()',
             app, fixed = TRUE),
       "direct node-click injection is capability guarded")
expect(grepl('observeEvent(input$network_subnet_click, {\n    if (!session_data_allowed("nodes:view")) return()',
             app, fixed = TRUE),
       "direct network-detail injection is capability guarded")
expect(grepl('output$reports_body <- renderUI({\n    req(session_capability_cached("inventory:view"))',
             app, fixed = TRUE) &&
       !grepl('output$reports_page', app, fixed = TRUE),
       "report center keeps its read capability after the Config → Reports remount")
expect(grepl('session_data_allowed_fresh <- function', app, fixed = TRUE) &&
       grepl('session_capability_cached("sensors:view")', app, fixed = TRUE),
       "read-only polling uses session-cached capabilities with a separate fresh guard")
expect(grepl('), session_capability_cached, logical(1)))\n    req(can_open_config)',
             app, fixed = TRUE),
       "config shell rendering uses the validated session capability cache")
expect(grepl('cops_notify_config_server(input, output, session, notify_ui_trigger,\n                              authenticated, session_user, session_token,\n                              session_capability_cached)',
             app, fixed = TRUE) &&
       grepl('cops_rule_server(input, output, session, rules_trigger, view_data, session_role,\n                       authenticated, session_user, session_token,\n                       session_capability_cached)',
             app, fixed = TRUE),
       "notification presentation modules receive the cached authorization gate")
expect(count_fixed('if (!session_capability_cached("sensors:view"))') >= 1L &&
       grepl('Starting a new remote telemetry process is an operation boundary',
             app, fixed = TRUE),
       "one-second telemetry display polling is cached while process starts revalidate")
expect(grepl('raw_snapshot <- reactiveVal(NULL)', app, fixed = TRUE) &&
       grepl('if (!isTRUE(authenticated())) return()', app, fixed = TRUE) &&
       grepl('info <- cops_cache_info()', app, fixed = TRUE) &&
       !grepl('initial_snapshot <- cops_cache_read()', app, fixed = TRUE),
       "login and anonymous sessions never synchronously load the fleet snapshot")
expect(count_fixed('if (!session_data_allowed_fresh("racks:view")) stop("Not authorized")') >= 2L &&
       count_fixed('if (!session_data_allowed_fresh("nodes:view")) stop("Not authorized")') >= 2L,
       "rack and network data downloads revalidate fresh authorization")
expect(!grepl('output$export_report_btn <- downloadHandler(', app, fixed = TRUE) &&
       !grepl('output$export_report_pdf_btn <- downloadHandler(', app, fixed = TRUE),
       "data-center report downloads stay retired as session-bound handlers; the Report Center serves the built artifacts behind its inventory:view gate")
expect(grepl('observeEvent(input$cfg_inv_bulk, {\n    if (cops_tm_blocked()) return()\n    if (!cops_guard_capability',
             app, fixed = TRUE),
       "inventory bulk editor rejects direct unauthorized input")
expect(!grepl('addResourcePath("reports", cops_site()$reports_dir)', app, fixed = TRUE),
       "private report working directory is never web mapped")
expect(grepl('cops_reports_build_public_site()', app, fixed = TRUE),
       "only the curated public report site is mapped")
expect(grepl('session$sendCustomMessage("cops:flow-model", NULL)', app, fixed = TRUE),
       "network payload is cleared when authorization is lost")
expect(grepl('bg_fetch_status <- reactivePoll(1000, session,\n    checkFunc = function() {\n      if (!isTRUE(authenticated())) return("")',
             app, fixed = TRUE) &&
       grepl('valueFunc = function() {\n      if (!isTRUE(authenticated())) return(NULL)',
             app, fixed = TRUE) &&
       grepl('"SYNC"', app, fixed = TRUE) &&
       grepl('"LIVE"', app, fixed = TRUE) &&
       grepl('"STUCK"', app, fixed = TRUE) &&
       !grepl('uiOutput("bg_fetch_bar")', app, fixed = TRUE),
       "collection status is gated on authentication and surfaces only via the SYNC badge")

# Job mutation boundary (F1): forged job_engine_cancel / job_engine_retry /
# job_install_retry inputs must be refused server-side even though the
# buttons are render-gated — the observers re-resolve the job TYPE's
# declared capability (shared cops_job_action_cap rule, jobs:manage for
# unregistered rows) and the executors re-check after confirm.
expect(count_fixed("cap <- cops_job_action_cap(") >= 4L,
       "job action capability is resolved by the shared engine rule at the Shiny boundary and API")
expect(grepl('observeEvent(input$job_engine_cancel, {\n    req(jobs_selected())\n    if (cops_tm_blocked()) return()\n    cap <- cops_job_action_cap',
             app, fixed = TRUE) &&
       grepl('observeEvent(input$job_engine_retry, {\n    req(jobs_selected())\n    if (cops_tm_blocked()) return()\n    cap <- cops_job_action_cap',
             app, fixed = TRUE),
       "job engine cancel/retry observers revalidate the per-type capability")
expect(grepl('observeEvent(input$job_install_retry, {\n    req(jobs_selected())\n    if (cops_tm_blocked()) return()\n    # Re-issues a bootstrap token + fresh install command — enrollment\n    # authority, re-checked in the executor after confirm.\n    if (!cops_guard_capability(authenticated, session_user, "agent:enroll"',
             app, fixed = TRUE),
       "install retry (fresh bootstrap token) requires agent:enroll at staging")
expect(grepl('do_job_cancel <- function(job_id) {\n    cap <- cops_job_action_cap(job_id)',
             app, fixed = TRUE) &&
       grepl('do_job_retry <- function(job_id) {\n    cap <- cops_job_action_cap(job_id)',
             app, fixed = TRUE) &&
       grepl('do_install_retry <- function(job_id) {\n    if (!cops_guard_capability(authenticated, session_user, "agent:enroll"',
             app, fixed = TRUE),
       "job executors re-check authorization after the confirm overlay")
expect(grepl('session_capability_cached("agent:enroll"))\n        section("Recovery"',
             app, fixed = TRUE),
       "the install-retry button is render-gated on agent:enroll")

cat("application authorization surface tests: OK\n")
