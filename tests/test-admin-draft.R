#!/usr/bin/env Rscript

# Administration Center Phase B — draft/diff/apply model + state kit tests.
# Covers: stage/unstage/clear/count, the auto-unstage-on-revert contract,
# human-readable diff summary (display labels), review-table markup,
# cops_value_source() provenance, and the state-kit markup contract.

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/ui_components.R")
source("R/display_labels.R")
source("R/admin_states.R")
source("R/admin_draft.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
html <- function(x) as.character(x)

# Fresh standalone registry (session=NULL gives an isolated env).
cops_draft_clear(NULL)

# --- Stage / pending / count --------------------------------------------------
st <- cops_draft_state(NULL, "test-page")
expect(st$count() == 0L, "draft count starts at 0")

st$stage("allowed_subnets", "10.0.0.0/8",
         input_id = "sec_allowed_subnets", current = "192.168.0.0/16")
expect(st$count() == 1L, "one staged field counts once")
st$stage("internal_proxy_port", 3839L, current = 3838L)
expect(st$count() == 2L, "second staged field counts")

p <- st$pending()
expect(length(p) == 2L, "pending lists both fields")
expect(!is.null(p[["test-page:allowed_subnets"]]),
       "pending keys are page:field")
expect(identical(p[["test-page:allowed_subnets"]]$current, "192.168.0.0/16"),
       "first stage records the pre-edit value")
expect(identical(p[["test-page:allowed_subnets"]]$input_id,
                 "sec_allowed_subnets"),
       "draft records the control input id for revert")

# Re-stage keeps the ORIGINAL current, not the last staged value.
st$stage("allowed_subnets", "172.16.0.0/12", current = "IGNORED")
expect(identical(p[["test-page:allowed_subnets"]]$current, "192.168.0.0/16"),
       "re-stage preserves original pre-edit value")
expect(identical(st$pending()[["test-page:allowed_subnets"]]$value,
                 "172.16.0.0/12"),
       "re-stage updates the new value")

# Editing back to the saved value auto-unstages.
st$stage("internal_proxy_port", 3838L, current = 3838L)
expect(st$count() == 1L,
       "editing back to the saved value drops the draft")

# Stage-as-no-op: first stage with value == current never creates a draft.
st$stage("new_field", "same", current = "same")
expect(!"test-page:new_field" %in% names(st$pending()),
       "first-stage no-op does not create a draft")

# Unstage + clear.
st$unstage("allowed_subnets")
expect(st$count() == 0L, "unstage removes the draft")
st$stage("a", "1", current = "0")
st$stage("b", "2", current = "0")
st$clear()
expect(st$count() == 0L, "clear empties the page")

# Cross-page isolation.
cops_draft_stage(NULL, "page-a", "f1", "x", current = "y")
cops_draft_stage(NULL, "page-b", "f2", "x", current = "y")
expect(cops_draft_count(NULL) == 2L, "count spans pages")
expect(cops_draft_count(NULL, "page-a") == 1L, "per-page count")
cops_draft_clear(NULL, "page-a")
expect(cops_draft_count(NULL) == 1L, "per-page clear leaves other pages")
cops_draft_clear(NULL)

# --- Diff summary (humanizer + provenance) -------------------------------------
cops_draft_stage(NULL, "comms-routing", "allowed_subnets", "10.0.0.0/8",
                 current = "192.168.0.0/16", source = "settings file")
cops_draft_stage(NULL, "comms-routing", "mystery_field_x", "new",
                 current = NULL, source = "unknown")
drafts <- cops_draft_pending(NULL)
df <- cops_draft_summary(drafts)
expect(nrow(df) == 2L, "summary has one row per draft")
expect(all(c("field", "label", "current", "new", "source") %in% names(df)),
       "summary columns present")
expect(df$label[df$field == "allowed_subnets"] == "Allowed subnets",
       "curated display label used")
lbl <- df$label[df$field == "mystery_field_x"]
expect(!grepl("[_-]", lbl) && nzchar(lbl),
       sprintf("humanizer produces label without separators, got '%s'", lbl))
expect(df$current[df$field == "mystery_field_x"] == "(unset)",
       "missing current renders honestly as (unset)")
expect(df$source[df$field == "allowed_subnets"] == "settings file",
       "source-of-truth marker preserved")

tbl <- html(cops_draft_review_table(drafts))
expect(grepl("cops-draft-diff", tbl, fixed = TRUE) &&
       grepl("Allowed subnets", tbl, fixed = TRUE) &&
       grepl("10.0.0.0/8", tbl, fixed = TRUE) &&
       grepl("settings file", tbl, fixed = TRUE),
       "review table renders labels, values, and source")
expect(grepl("No staged changes",
             html(cops_draft_review_table(list())), fixed = TRUE),
       "empty review is honest")

# --- Value provenance ----------------------------------------------------------
tmp_yml <- tempfile("site-", fileext = ".yml")
writeLines(c("snmp_creds_file: /tmp/creds.yml"), tmp_yml)
old_cfg <- Sys.getenv("COPS_SITE_CONFIG", unset = NA)
Sys.setenv(COPS_SITE_CONFIG = tmp_yml)

expect(cops_value_source("snmp_creds_file") == "settings file",
       "site.yml key reports 'settings file'")
Sys.setenv(COPS_WEBSOCKIFY_PORT = "9999")
expect(cops_value_source("websockify_port") == "environment override",
       "env-backed key reports 'environment override'")
Sys.unsetenv("COPS_WEBSOCKIFY_PORT")
expect(cops_value_source("websockify_port") == "default",
       "defaults-only key reports 'default'")
expect(cops_value_source("definitely_not_a_key") == "unknown",
       "unresolvable key reports 'unknown' honestly")
if (is.na(old_cfg)) Sys.unsetenv("COPS_SITE_CONFIG") else
  Sys.setenv(COPS_SITE_CONFIG = old_cfg)
unlink(tmp_yml)

# --- State kit -------------------------------------------------------------------
ld <- html(cops_state_loading("Notification overview"))
expect(grepl("cops-state-loading", ld, fixed = TRUE) &&
       grepl('role="status"', ld, fixed = TRUE) &&
       grepl("Notification overview", ld, fixed = TRUE),
       "loading state: class + role=status + context")
er <- html(cops_state_error("API metrics", detail = "failed",
                            retry_input = "api_health_refresh",
                            raw = "boom stack"))
expect(grepl("cops-state-error", er, fixed = TRUE) &&
       grepl('role="alert"', er, fixed = TRUE) &&
       grepl('id="api_health_refresh"', er, fixed = TRUE) &&
       grepl("Technical details", er, fixed = TRUE) &&
       grepl("boom stack", er, fixed = TRUE),
       "error state: role=alert + retry input + raw disclosure")
np <- html(cops_state_noperm("Secret panel"))
expect(grepl("cops-state-noperm", np, fixed = TRUE) &&
       grepl('role="alert"', np, fixed = TRUE) &&
       grepl("permission", np, fixed = TRUE),
       "noperm state is an alert with honest copy")
st2 <- html(cops_state_stale("Fleet table", "Data may be out of date."))
expect(grepl("cops-state-stale", st2, fixed = TRUE),
       "stale state renders")
pt <- html(cops_state_partial("Del queue"))
expect(grepl("cops-state-partial", pt, fixed = TRUE) &&
       grepl("unknown, not healthy", pt, fixed = TRUE),
       "partial state copy is honest about missing data")

# --- Server wiring (source-level contracts) ---------------------------------------
srv <- paste(readLines("R/app_server.R", warn = FALSE), collapse = "\n")
expect(grepl("cops_admin_draft_server(input, output, session", srv,
             fixed = TRUE),
       "draft observers registered in the server body")
expect(grepl('data-cops-draft-scope` = "time-machine"', srv, fixed = TRUE),
       "Time Machine modal opts into draft scope")
expect(grepl('cops_draft_register_apply(session, "time-machine"', srv,
             fixed = TRUE),
       "Time Machine registers its handler apply path")
expect(grepl("cops_tm_apply_values", srv, fixed = TRUE),
       "Time Machine save core is shared between button and draft apply")
expect(grepl("cops_state_error(", srv, fixed = TRUE),
       "API health failure path uses the state kit")

nui <- paste(readLines("R/notification_ui.R", warn = FALSE), collapse = "\n")
expect(grepl('data-cops-draft-scope` = "comms-routing"', nui, fixed = TRUE),
       "notification routing panel opts into draft scope")
expect(grepl('cops_draft_register_apply(session, "comms-routing"', nui,
             fixed = TRUE),
       "notification routing registers cfg_notify_save as apply path")
expect(grepl("cops_state_noperm(", nui, fixed = TRUE) &&
       grepl("cops_state_loading(", nui, fixed = TRUE) &&
       grepl("cops_state_error(", nui, fixed = TRUE),
       "notification overview gates render state kit, not blank")

sec <- paste(readLines("R/security_config.R", warn = FALSE), collapse = "\n")
expect(grepl('data-cops-draft-scope` = "network-boundary"', sec,
             fixed = TRUE),
       "security config opts into draft scope")
expect(grepl('cops_draft_register_apply(session, "network-boundary"', sec,
             fixed = TRUE),
       "security registers sec_save_apply as apply path")

src <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
expect(grepl('"R/admin_draft.R"', src, fixed = TRUE) &&
       grepl('"R/admin_states.R"', src, fixed = TRUE),
       "Phase B R sources registered in the load list")

man <- paste(readLines("R/cache.R", warn = FALSE), collapse = "\n")
expect(grepl("admin-pending.js", man, fixed = TRUE) &&
       grepl("cops-admin-table.js", man, fixed = TRUE),
       "Phase B JS registered in the Config asset bundle")

uj <- paste(readLines("www/admin-pending.js", warn = FALSE), collapse = "\n")
expect(grepl("cops_draft_stage", uj, fixed = TRUE) &&
       grepl("data-cops-draft", uj, fixed = TRUE) &&
       grepl("beforeunload", uj, fixed = TRUE) &&
       grepl("cops:pending-discard", uj, fixed = TRUE) &&
       grepl("cops:pending-apply", uj, fixed = TRUE),
       "pending binder covers staging, revert, apply, nav guard")

us <- paste(readLines("www/cops-url-state.js", warn = FALSE),
            collapse = "\n")
expect(grepl("unsaved staged change", us, fixed = TRUE) ||
       grepl("unsaved", us, fixed = TRUE),
       "section switch carries the unsaved-changes guard")

cops_draft_clear(NULL)
cat("admin draft tests: OK\n")
TRUE
