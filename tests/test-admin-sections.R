#!/usr/bin/env Rscript

# Administration Center Phase C section tests — rebuilt bodies, masking,
# boundary lockout/preview, audit humanization, appearance preview, and
# capability descriptions.

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/display_labels.R")
source("R/ui_components.R")
source("R/admin_states.R")
source("R/security_config.R")
source("R/admin_sections.R")
source("R/rule_ui.R")

# UI-only helpers the section bodies call at build time.
cops_action_button <- function(inputId, label, icon = NULL, ...)
  actionButton(inputId, label, icon = icon, ...)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
html <- function(x) as.character(x)

# --- Recipient masking ---------------------------------------------------------
expect(identical(cops_admin_mask_recipient("jdoe@case.edu"), "j***@c***"),
       "email masked to first letters")
expect(identical(cops_admin_mask_recipient("a@b.co"), "a***@b***"),
       "short locals/domains still masked")
expect(identical(cops_admin_mask_recipient(""), "—"),
       "empty recipient renders dash")
expect(!grepl("jdoe", cops_admin_mask_recipient("jdoe@case.edu"), fixed = TRUE),
       "mask never contains the full local part")

# --- Capability descriptions ----------------------------------------------------
expect(nzchar(cops_capability_description("backup:manage")) &&
       grepl("backup", cops_capability_description("backup:manage"),
             ignore.case = TRUE),
       "known capability has a real description")
expect(!grepl("[_:]", cops_capability_description("auth:users:view")),
       "descriptions never leak raw separators")
expect(nzchar(cops_capability_description("totally:unknown:cap")),
       "unknown capability falls back to a humanized label")

# --- Audit freshness ------------------------------------------------------------
expect(is.null(cops_admin_time_ago("not-a-date")),
       "unparseable timestamp yields NULL, not a guess")
expect(identical(cops_admin_time_ago(format(Sys.time() - 300, tz = "UTC")),
                 "5 min ago"),
       "recent timestamp humanizes to minutes")

# --- Audit details cell ------------------------------------------------------------
cell <- cops_admin_audit_details_cell(list(
  list("Session", "sid_abc"), list("Empty", ""), list("Meta", "{}")))
expect(grepl("Technical details", cell, fixed = TRUE) &&
       grepl("sid_abc", cell, fixed = TRUE) &&
       !grepl("Empty", cell, fixed = TRUE),
       "details cell drops empty pairs and wraps the rest in <details>")
expect(identical(cops_admin_audit_details_cell(list()), "—"),
       "empty details render a dash")

# --- Humanized audit frame ---------------------------------------------------------
df <- data.frame(event = c("login", "cas_login"),
                 result = c("success", "failed"),
                 stringsAsFactors = FALSE)
h <- cops_admin_audit_humanize(df, c("event", "result"))
expect(identical(h$event, c("Sign in", "CWRU SSO sign in")) &&
       identical(h$result, c("Success", "Failed")),
       "audit machine keys humanize through the label registry")

# --- Auth status section ---------------------------------------------------------
Sys.setenv(COPS_ADMIN_CENTER = "true")
auth <- html(cops_admin_auth_status_ui())
expect(grepl("Identity provider", auth, fixed = TRUE) &&
       grepl("Session &amp; role", auth, fixed = TRUE) &&
       grepl("Mail transport", auth, fixed = TRUE) &&
       grepl("Audit freshness", auth, fixed = TRUE) &&
       grepl('id="auth_status_summary"', auth, fixed = TRUE),
       "auth status renders the four compact cards")

# --- Users & capabilities -----------------------------------------------------------
users <- html(cops_admin_user_access_ui())
expect(grepl("Invite or add a user", users, fixed = TRUE) &&
       grepl('id="auth_add_user"', users, fixed = TRUE) &&
       grepl('id="auth_user_add"', users, fixed = TRUE) &&
       grepl("Access directory", users, fixed = TRUE) &&
       grepl('id="auth_user_table"', users, fixed = TRUE) &&
       grepl('id="auth_user_detail"', users, fixed = TRUE),
       "users section separates invite (primary) from search + detail")

# --- Network boundary ---------------------------------------------------------------
cfg <- cops_security_defaults()
sec <- html(cops_admin_security_ui(cfg,
  errors = list(allowed_subnets = "Invalid CIDR(s): bogus"),
  source_ip = "192.168.208.10"))
expect(grepl('data-cops-draft-scope="network-boundary"', sec, fixed = TRUE),
       "network boundary keeps the draft scope")
expect(grepl('data-for="sec_allowed_subnets"', sec, fixed = TRUE) &&
       grepl("Invalid CIDR", sec, fixed = TRUE),
       "field-level error renders beside the subnets field")
expect(grepl("LOCKOUT", sec, fixed = TRUE) || grepl("locks you out", sec, fixed = TRUE),
       "standing lockout warning is prominent")
expect(grepl("Effective access", sec, fixed = TRUE),
       "effective-access preview panel renders")
expect(grepl("192.168.208.10", sec, fixed = TRUE) &&
       grepl("covered by the saved rules", sec, fixed = TRUE),
       "operator source coverage is reported against the saved rules")
expect(grepl("last applied rules", sec, fixed = TRUE),
       "Reset explains it restores the last applied rules")

# Lockout check truth table.
expect(isTRUE(cops_security_lockout_check(c("192.168.208.0/20"),
                                          "192.168.208.10")),
       "in-range source is covered")
expect(isFALSE(cops_security_lockout_check(c("10.0.0.0/8"),
                                           "192.168.208.10")),
       "out-of-range source is flagged (lockout risk)")
expect(is.na(cops_security_lockout_check(c("10.0.0.0/8"), "")),
       "unknown source yields NA — callers must warn anyway")

# --- Backups --------------------------------------------------------------------------
bui <- html(cops_admin_backup_ui())
expect(grepl('id="cops_backup_readiness"', bui, fixed = TRUE) &&
       grepl('id="cops_backup_create"', bui, fixed = TRUE) &&
       grepl("not supported", bui, fixed = TRUE),
       "backups section has readiness card, create action, honest restore note")

noauth <- html(cops_admin_backup_readiness(NULL, FALSE))
expect(grepl("noperm", noauth, fixed = TRUE),
       "readiness without capability is a noperm state")
empty_ok <- html(cops_admin_backup_readiness(
  list(backups = list(), root = "/var/backups/cops"), TRUE))
expect(grepl("NO BACKUPS", empty_ok, fixed = TRUE) &&
       grepl("create a backup", empty_ok, fixed = TRUE),
       "empty backup list is a prominent warning with a safe next step")
ready <- html(cops_admin_backup_readiness(list(
  backups = list(list(backup_id = "b1", created_at = "2026-01-01",
                      rollback_ready = TRUE)),
  root = "/var/backups/cops"), TRUE))
expect(grepl("VERIFIED", ready, fixed = TRUE) &&
       grepl("b1", ready, fixed = TRUE),
       "verified backup renders the readiness card")

# --- Time Machine projection ----------------------------------------------------------
cops_history_format_bytes <- function(b) paste0(round(b / 1024, 1), " KiB")
expect(grepl("unavailable", html(cops_admin_tm_projection(
  list(oldest_at = NA, newest_at = NA, payload_bytes = 0),
  list(history_days = 30))), fixed = TRUE),
  "projection is honest when the span is too short")
proj <- html(cops_admin_tm_projection(
  list(oldest_at = "2026-01-01 00:00:00",
       newest_at = "2026-01-11 00:00:00",
       payload_bytes = 10240),
  list(history_days = 30, max_payload_bytes = 0)))
expect(grepl("Projected at retention", proj, fixed = TRUE),
       "projection card renders from real stats")

# --- Appearance preview ------------------------------------------------------------------
cops_slot_text_color <- function(bg) "#14181f"
ap <- html(cops_admin_appearance_preview(
  list(RUNNING = "#22c55e"), list(critical = "#b91c1c"),
  list(compute = "#3b82f6"), c("#22c55e", "#ef4444"), cvd = "none"))
expect(grepl("current draft", ap, fixed = TRUE) &&
       grepl("Rack slot", ap, fixed = TRUE) &&
       grepl("Focus ring", ap, fixed = TRUE) &&
       grepl("admin_cvd_mode", ap, fixed = TRUE) &&
       grepl("cops-cvd-protan", ap, fixed = TRUE),
       "preview pane renders samples, CVD toggles, draft labeling")
expect(grepl("color-matrix transform", ap, fixed = TRUE),
       "CVD copy documents the approximation honestly")
ap2 <- html(cops_admin_appearance_preview(
  list(), list(), list(), c("#111111", "#eeeeee"), cvd = "protan"))
expect(grepl("cvd-protan", ap2, fixed = TRUE),
       "selected CVD mode lands as a preview class")

# Contrast math.
expect(isTRUE(cops_admin_contrast_ratio("#000000", "#ffffff") > 20),
       "black on white exceeds 20:1")
expect(is.na(cops_admin_contrast_ratio("bogus", "#fff")),
       "unparseable colors yield NA, not a fabricated ratio")

# --- Audit section bodies -------------------------------------------------------------------
aa <- html(cops_admin_auth_audit_ui())
expect(grepl('id="admin_auth_audit_table"', aa, fixed = TRUE) &&
       grepl('id="admin_audit_result"', aa, fixed = TRUE) &&
       grepl('id="admin_audit_range"', aa, fixed = TRUE),
       "auth audit section has the humanized table + result/range filters")
expect(grepl('shiny-html-output', aa, fixed = TRUE),
       "audit table is a renderUI slot (state shells swap with the table)")
act <- html(cops_admin_activity_audit_ui())
expect(grepl('id="admin_activity_audit_table"', act, fixed = TRUE),
       "activity audit mounts its own table id")

# --- Shared admin datatable treatment ---------------------------------------------------------
# Server-rendered tables (no /api/v1 keyset endpoint) get the state-shell +
# caption + mobile-card treatment via cops_admin_dt_table — CopsAdminTable
# only wraps the paged API controller, so it does not apply here.
dtw <- cops_admin_dt_table(
  data.frame(Timestamp = "t", Event = "Sign in", Details = "<details>x</details>",
             stringsAsFactors = FALSE),
  caption = "Authentication audit events",
  escape = c("Timestamp", "Event"),
  options = list(order = list(list(0, "desc"))))
expect(inherits(dtw, "datatables") && inherits(dtw, "htmlwidget"),
       "admin table helper returns a DT widget")
expect(grepl("sr-only", dtw$x$caption, fixed = TRUE) &&
       grepl("Authentication audit events", dtw$x$caption, fixed = TRUE),
       "admin table carries a screen-reader caption")
expect(inherits(dtw$x$options$drawCallback, "JS_EVAL") &&
       grepl("data-label", dtw$x$options$drawCallback, fixed = TRUE),
       "drawCallback stamps data-label for the <=560px card layout")
expect(identical(dtw$x$options$pageLength, 25L) &&
       isTRUE(dtw$x$options$scrollX) &&
       grepl("cops-admin-dt", dtw$x$container, fixed = TRUE),
       "admin table defaults apply (page size, scrollX, card class)")
dtw2 <- cops_admin_dt_table(data.frame(A = 1), caption = "c",
                            options = list(pageLength = 10L, dom = "tip"))
expect(identical(dtw2$x$options$pageLength, 10L) &&
       identical(dtw2$x$options$dom, "tip"),
       "caller options merge over the defaults")
dtw3 <- cops_admin_dt_table(data.frame(A = 1), caption = "c",
                            elementId = "rule_table", selection = "single")
expect(identical(dtw3$elementId, "rule_table"),
       "elementId passes through (input$<id>_rows_selected contract)")

# --- Rule catalog mount (flag gate) ------------------------------------------
# Flag ON: the renderUI shell (state shells + captioned widget) replaces the
# direct output element; flag OFF keeps the legacy DataTables mount untouched.
Sys.setenv(COPS_ADMIN_CENTER = "true")
rl_on <- html(cops_rule_list_ui())
expect(grepl('id="rule_table_shell"', rl_on, fixed = TRUE) &&
       grepl("shiny-html-output", rl_on, fixed = TRUE) &&
       !grepl("html-widget-output", rl_on, fixed = TRUE),
       "admin mode mounts the state-shell output for the rule catalog")
Sys.setenv(COPS_ADMIN_CENTER = "false")
rl_off <- html(cops_rule_list_ui())
expect(grepl('id="rule_table"', rl_off, fixed = TRUE) &&
       grepl("html-widget-output", rl_off, fixed = TRUE) &&
       !grepl("rule_table_shell", rl_off, fixed = TRUE),
       "flag OFF keeps the legacy DataTables mount for the rule catalog")
Sys.setenv(COPS_ADMIN_CENTER = "true")

Sys.unsetenv("COPS_ADMIN_CENTER")
cat("admin section tests: OK\n")
TRUE
