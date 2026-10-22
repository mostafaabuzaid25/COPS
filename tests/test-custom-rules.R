#!/usr/bin/env Rscript
# Unit tests for scoped custom-command fan-out and combined CSV email results.

source("R/utils.R")
source("R/notification_time.R")
source("R/notification_config.R")
source("R/notification_store.R")
source("R/rule_custom.R")
source("R/notification_templates.R")
source("R/zzz_brand_email.R")
source("R/notification_email.R")

# Never run destructive CRUD fixtures against the deployed notification store.
test_db <- tempfile("cops-custom-rule-test-", fileext = ".sqlite")
cops_notification_db_path <- function() test_db
on.exit(unlink(c(test_db, paste0(test_db, "-wal"), paste0(test_db, "-shm"))), add = TRUE)

cops_rule_node_in_scope <- function(node, rule, nodes = NULL) {
  st <- cops_or_dash(rule$scope_type, "all"); sv <- cops_or_dash(rule$scope_value, "")
  if (st == "all") return(TRUE)
  if (st == "node") return(tolower(node$node) == tolower(sv))
  if (st == "cluster") return(tolower(node$cluster) == tolower(sv))
  FALSE
}

Sys.setenv(COPS_ENV = "development")
cops_notify_init_db()
fail <- function(msg) { cat("FAIL:", msg, "\n"); q("no", status = 1) }

snapshot <- list(nodes = list(
  node1 = list(node = "node1", hostname = "node1", ssh_host = "node1t",
               cluster = "alpha", rack = "R1", profile = "cpu"),
  node2 = list(node = "node2", hostname = "node2", ssh_host = "node2t",
               cluster = "alpha", rack = "R2", profile = "gpu")
))
fanout_hello <- function(rule, targets) {
  nodes <- setNames(lapply(seq_len(nrow(targets)), function(i)
    list(exit_code = 0L, stdout = "hello,world", stderr = "")), targets$Target)
  list(nodes = nodes, status = 0L, stderr = "")
}

con <- cops_notify_db(); DBI::dbExecute(con, "DELETE FROM custom_rules"); DBI::dbDisconnect(con)

# Validation and CRUD.
rule <- list(name = "", description = "", script_type = "bash", script_text = "",
             output_type = "csv", interval_minutes = 0, interval_seconds = 0)
if (cops_custom_rule_validate(rule) != "Rule name is required.") fail("wrong empty-name validation")
rule$name <- "bash-ok"; rule$script_text <- "echo ok"; rule$interval_seconds <- 60
if (!isTRUE(cops_custom_rule_validate(rule))) fail("valid rule rejected")
rule$script_type <- "perl"
if (cops_custom_rule_validate(rule) != "Script type must be bash or python.") fail("script type validation failed")
rule$script_type <- "bash"; rule$output_type <- "json"
if (cops_custom_rule_validate(rule) != "Output type must be CSV or text log.") fail("output validation failed")

con <- cops_notify_db()
rule <- list(name = "unit-bash", description = "test", enabled = 1, script_type = "bash",
  script_text = "echo \"hello,world\"", output_type = "csv", interval_minutes = 0,
  interval_seconds = 60, dry_run = 0, scope_type = "all", scope_value = "")
saved <- cops_custom_rule_save(rule, con, actor = "test")
if (is.null(saved) || !nzchar(saved$rule_id) || cops_custom_rule_get(saved$rule_id, con)$name != "unit-bash")
  fail("CRUD save/get failed")
if (!isTRUE(cops_custom_rule_delete(saved$rule_id, con, actor = "test")) ||
    !is.null(cops_custom_rule_get(saved$rule_id, con))) fail("soft delete failed")
DBI::dbDisconnect(con)

# One-line CSV is data, not a header; output is one row per node.
con <- cops_notify_db(); rule$name <- "headerless-csv"; saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con, data = snapshot, fanout_runner = fanout_hello)
expected_names <- c("Hostname", "Status", "Column 1", "Column 2", "Error")
if (res$status != "OK" || !identical(names(res$data), expected_names)) fail("combined CSV schema is wrong")
if (nrow(res$data) != 2L || !all(res$data$`Column 1` == "hello") ||
    !all(res$data$`Column 2` == "world")) fail("one-line CSV was mistaken for a header")
if (!identical(res$data$Hostname, c("node1", "node2")) ||
    res$success_count != 2L || res$failed_count != 0L) fail("per-node result counts are wrong")
if (!grepl('"node1","OK","hello","world"', res$output_text, fixed = TRUE))
  fail("normalized CSV was not persisted")
email <- cops_custom_rule_email(saved, res, c("node1", "node2"))
if (!grepl("<table", email$body_html, fixed = TRUE) ||
    !grepl("node1", email$body_html, fixed = TRUE) ||
    !grepl("hello", email$body_html, fixed = TRUE) ||
    !grepl("Succeeded", email$body_html, fixed = TRUE)) fail("branded CSV email table is incomplete")
DBI::dbDisconnect(con)

# Repeated header rows are recognized, and a transport failure remains visible.
con <- cops_notify_db(); rule$name <- "partial-csv"; rule$script_text <- "printf 'metric,value\\ntemp,42\\n'"
saved <- cops_custom_rule_save(rule, con, actor = "test")
partial_runner <- function(rule, targets) list(nodes = list(
  node1t = list(exit_code = 0L, stdout = "metric,value\ntemp,42", stderr = ""),
  node2t = list(exit_code = 255L, stdout = "", stderr = "Connection timed out")),
  status = 1L, stderr = "")
res <- cops_custom_rule_run(saved, con = con, data = snapshot, fanout_runner = partial_runner)
if (res$status != "PARTIAL" || !all(c("metric", "value") %in% names(res$data)))
  fail("header/partial result handling failed")
if (!any(res$data$Hostname == "node2" & grepl("ERROR", res$data$Status)) ||
    !any(grepl("timed out", res$data$Error))) fail("failed-node diagnostic is missing")
DBI::dbDisconnect(con)

# Scope is resolved before fan-out and maps display names to SSH targets.
con <- cops_notify_db(); rule$name <- "single-node"; rule$scope_type <- "node"; rule$scope_value <- "node2"
saved <- cops_custom_rule_save(rule, con, actor = "test"); seen_targets <- NULL
capture_runner <- function(rule, targets) { seen_targets <<- targets; fanout_hello(rule, targets) }
res <- cops_custom_rule_run(saved, con = con, data = snapshot, fanout_runner = capture_runner)
if (nrow(seen_targets) != 1L || seen_targets$Hostname != "node2" || seen_targets$Target != "node2t")
  fail("selected scope was not enforced")
DBI::dbDisconnect(con)

# Scheduling, dry-run, and test mode retain their existing contracts.
con <- cops_notify_db(); rule$name <- "schedule"; rule$scope_type <- "all"; rule$scope_value <- ""
rule$interval_seconds <- 600; rule$dry_run <- 0; saved <- cops_custom_rule_save(rule, con, actor = "test")
due <- cops_custom_rules_due(con, Sys.time())
if (!any(due$rule_id == saved$rule_id)) fail("new enabled rule is not due")
far <- format(Sys.time() + 86400, "%Y-%m-%dT%H:%M:%S%z")
DBI::dbExecute(con, "UPDATE custom_rules SET next_run=? WHERE rule_id=?", params = list(far, saved$rule_id))
if (any(cops_custom_rules_due(con, Sys.time())$rule_id == saved$rule_id)) fail("future rule is due")
# Only one worker can claim a due rule. A genuinely stale RUNNING claim can be recovered.
past <- format(Sys.time() - 1, "%Y-%m-%dT%H:%M:%S%z")
DBI::dbExecute(con, "UPDATE custom_rules SET next_run=?,last_status='OK' WHERE rule_id=?",
               params = list(past, saved$rule_id))
if (!cops_custom_rule_claim(saved$rule_id, con) || cops_custom_rule_claim(saved$rule_id, con))
  fail("atomic scheduler claim did not exclude a second worker")
stale <- format(Sys.time() - 1000, "%Y-%m-%dT%H:%M:%S%z")
DBI::dbExecute(con, "UPDATE custom_rules SET next_run=?,last_run=?,last_status='RUNNING' WHERE rule_id=?",
               params = list(past, stale, saved$rule_id))
if (!cops_custom_rule_claim(saved$rule_id, con)) fail("stale RUNNING claim was not recoverable")
DBI::dbDisconnect(con)

con <- cops_notify_db(); rule$name <- "dry-run"; rule$dry_run <- 1; rule$interval_seconds <- 60
saved <- cops_custom_rule_save(rule, con, actor = "test")
res <- cops_custom_rule_run(saved, con = con, data = snapshot, fanout_runner = fanout_hello)
fresh <- cops_custom_rule_get(saved$rule_id, con)
if (res$status != "OK" || !grepl("^DRY_RUN_", fresh$last_status)) fail("dry run contract failed")
res <- cops_custom_rule_run(saved, test_mode = TRUE, con = con, data = snapshot,
                            fanout_runner = fanout_hello)
fresh2 <- cops_custom_rule_get(saved$rule_id, con)
if (fresh2$last_output != fresh$last_output) fail("test mode altered persisted output")
DBI::dbDisconnect(con)

# Scheduled remote fan-out is disabled when its owner no longer holds the
# dedicated execution capability; ordinary notification administration is
# intentionally insufficient.
con <- cops_notify_db(); rule$name <- "revoked-owner"; rule$dry_run <- 0
saved <- cops_custom_rule_save(rule, con, actor = "revoked-user")
DBI::dbExecute(con, "UPDATE custom_rules SET next_run=? WHERE rule_id=?",
               params = list(past, saved$rule_id))
cops_is_authorized <- function(username, capability) FALSE
evaluated <- cops_custom_rules_evaluate(con, snapshot)
revoked <- cops_custom_rule_get(saved$rule_id, con)
if (!identical(evaluated[[saved$rule_id]]$status, "DISABLED_UNAUTHORIZED") ||
    as.integer(revoked$enabled) != 0L) fail("revoked custom-rule owner was still executable")
DBI::dbDisconnect(con)

custom_server <- paste(readLines("R/rule_custom_server.R", warn = FALSE), collapse = "\n")
permissions <- paste(readLines("R/auth_permissions.R", warn = FALSE), collapse = "\n")
if (!grepl('escape = TRUE', custom_server, fixed = TRUE)) fail("custom rule table is not escaped")
if (!grepl('custom-rules:execute', permissions, fixed = TRUE) ||
    grepl('"cops-notify-admin" = c("notifications:view", "notifications:manage",\n                             "notifications:test", "custom-rules:execute"', permissions, fixed = TRUE)) {
  fail("custom rule execution was not separated from notification administration")
}

con <- cops_notify_db(); DBI::dbExecute(con, "DELETE FROM custom_rules"); DBI::dbDisconnect(con)
cat("custom rule fan-out tests: OK\n")
