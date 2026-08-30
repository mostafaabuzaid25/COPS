#!/usr/bin/env Rscript
# tests/test-custom-rules.R — unit tests for custom script rules

source("R/utils.R")
source("R/notification_store.R")
source("R/rule_custom.R")

Sys.setenv(COPS_ENV = "development")
cops_notify_init_db()

fail <- function(msg) {
  cat("FAIL:", msg, "\n")
  q("no", status = 1)
}

ok <- function(msg) {
  cat(msg, "\n")
}

con <- cops_notify_db()
DBI::dbExecute(con, "DELETE FROM custom_rules")
DBI::dbDisconnect(con)

# ---- Validation ----
rule <- list(name = "", description = "", script_type = "bash", script_text = "",
             output_type = "csv", interval_minutes = 0, interval_seconds = 0)
if (isTRUE(cops_custom_rule_validate(rule))) fail("validation accepted empty name")
if (cops_custom_rule_validate(rule) != "Rule name is required.") fail("wrong empty-name message")

rule$name <- "bash-ok"
rule$script_text <- "echo ok"
rule$interval_seconds <- 1
if (!isTRUE(cops_custom_rule_validate(rule))) fail("valid rule rejected")

rule$script_type <- "perl"
if (cops_custom_rule_validate(rule) != "Script type must be bash or python.") fail("wrong script-type validation")
rule$script_type <- "bash"

rule$output_type <- "json"
if (cops_custom_rule_validate(rule) != "Output type must be CSV or text log.") fail("wrong output-type validation")
rule$output_type <- "txt"

# ---- CRUD ----
con <- cops_notify_db()
rule <- list(name = "unit-bash", description = "test", enabled = 1, script_type = "bash",
             script_text = "#!/bin/bash\necho 'hello'", output_type = "txt",
             interval_minutes = 0, interval_seconds = 10, dry_run = 0)
saved <- cops_custom_rule_save(rule, con, actor = "test")
if (is.null(saved) || !nzchar(saved$rule_id)) fail("save did not return rule")
if (saved$name != "unit-bash") fail("name not preserved")

fetched <- cops_custom_rule_get(saved$rule_id, con)
if (is.null(fetched) || fetched$name != "unit-bash") fail("get failed")

list_df <- cops_custom_rules_list(con)
if (nrow(list_df) < 1 || !any(list_df$rule_id == saved$rule_id)) fail("list missing rule")

if (!isTRUE(cops_custom_rule_delete(saved$rule_id, con, actor = "test"))) fail("delete failed")
if (!is.null(cops_custom_rule_get(saved$rule_id, con))) fail("rule not soft-deleted")
DBI::dbDisconnect(con)

# ---- Execution: text ----
con <- cops_notify_db()
rule <- list(name = "run-text", description = "", enabled = 1, script_type = "bash",
             script_text = "echo line1; echo line2", output_type = "txt",
             interval_minutes = 0, interval_seconds = 5, dry_run = 0)
saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con)
if (res$status != "OK") fail(paste("text rule failed:", res$stderr))
if (!grepl("line1", res$output_text) || !grepl("line2", res$output_text)) fail("text output missing")
DBI::dbDisconnect(con)

# ---- Execution: CSV ----
con <- cops_notify_db()
script <- "printf 'a,b\\n1,2\\n3,4\\n'"
rule <- list(name = "run-csv", description = "", enabled = 1, script_type = "bash",
             script_text = script, output_type = "csv",
             interval_minutes = 0, interval_seconds = 5, dry_run = 0)
saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con)
if (res$status != "OK") fail(paste("csv rule failed:", res$stderr))
if (!is.data.frame(res$data) || !identical(names(res$data), c("a", "b"))) fail("csv parse wrong columns")
if (nrow(res$data) != 2) fail("csv parse wrong rows")
DBI::dbDisconnect(con)

# ---- Execution: CSV parse error ----
con <- cops_notify_db()
rule <- list(name = "run-csv-bad", description = "", enabled = 1, script_type = "bash",
             script_text = "printf '\\\"a'", output_type = "csv",
             interval_minutes = 0, interval_seconds = 5, dry_run = 0)
saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con)
if (res$status != "PARSE_ERROR") fail(paste("expected PARSE_ERROR, got", res$status))
DBI::dbDisconnect(con)

# ---- Scheduling: due/not due ----
con <- cops_notify_db()
rule <- list(name = "schedule", description = "", enabled = 1, script_type = "bash",
             script_text = "echo done", output_type = "txt",
             interval_minutes = 10, interval_seconds = 0, dry_run = 0)
saved <- cops_custom_rule_save(rule, con, actor = "test")
# A freshly saved enabled rule should be due immediately.
due <- cops_custom_rules_due(con, Sys.time())
if (nrow(due) == 0 || !any(due$rule_id == saved$rule_id)) fail("fresh rule not due")

# Advance next_run far into the future.
far <- format(Sys.time() + 86400, "%Y-%m-%dT%H:%M:%S%z")
DBI::dbExecute(con, "UPDATE custom_rules SET next_run = ? WHERE rule_id = ?", params = list(far, saved$rule_id))
due <- cops_custom_rules_due(con, Sys.time())
if (nrow(due) > 0 && any(due$rule_id == saved$rule_id)) fail("future rule shown as due")

# Disabled rule should not be due.
DBI::dbExecute(con, "UPDATE custom_rules SET enabled = 0 WHERE rule_id = ?", params = list(saved$rule_id))
due <- cops_custom_rules_due(con, Sys.time())
if (nrow(due) > 0 && any(due$rule_id == saved$rule_id)) fail("disabled rule shown as due")
DBI::dbDisconnect(con)

# ---- Interval conversion ----
rule <- list(interval_months = 0, interval_days = 0, interval_hours = 1,
             interval_minutes = 30, interval_seconds = 15)
if (cops_custom_rule_interval_seconds(rule) != 5415) fail("interval conversion wrong")

# ---- Dry run / test mode ----
con <- cops_notify_db()
rule <- list(name = "dry-run", description = "", enabled = 1, script_type = "bash",
             script_text = "echo test", output_type = "txt",
             interval_minutes = 0, interval_seconds = 60, dry_run = 1)
saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con)
if (res$status != "OK") fail("dry run execution failed")
fresh <- cops_custom_rule_get(saved$rule_id, con)
if (!grepl("^DRY_RUN_", fresh$last_status)) fail("dry run status not marked")

# Test mode should not write.
res <- cops_custom_rule_run(saved, test_mode = TRUE, con = con)
fresh2 <- cops_custom_rule_get(saved$rule_id, con)
if (fresh2$last_output != fresh$last_output) fail("test mode altered stored output")
DBI::dbDisconnect(con)

# ---- Cleanup ----
con <- cops_notify_db()
DBI::dbExecute(con, "DELETE FROM custom_rules")
DBI::dbDisconnect(con)

ok("custom rule tests: OK")
