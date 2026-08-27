# tests/test-rule-engine.R — Rule-Based Notification Creator tests

source("R/utils.R")
source("R/site.R")
source("R/notification_config.R")
cfg <- cops_load_notification_config()
# Tests need notifications enabled even if the live config has them disabled.
COPS_NOTIFICATION_CFG$enabled <- TRUE
source("R/notification_store.R")
source("R/notification_delivery.R")
source("R/mail_discovery.R")
source("R/auth_email.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_storage.R")
source("R/auth.R")
source("R/auth_audit.R")
source("R/metric_registry.R")
source("R/rule_engine.R")

# Use temporary databases for tests.
tmp_db <- tempfile(fileext = ".sqlite")
tmp_auth <- tempfile(fileext = ".sqlite")
Sys.setenv(COPS_AUTH_DB = tmp_auth)
cops_auth_init_db()
con <- DBI::dbConnect(RSQLite::SQLite(), tmp_db)
cops_notify_init_db(con)

cat("notification timestamp parsing: ")
stamp <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
stopifnot(abs(as.numeric(difftime(Sys.time(), cops_notify_parse_time(stamp), units = "secs"))) < 2)
cat("OK\n")

# Minimal node for evaluation.
make_node <- function(cpu_temp = 69, ssh = "reachable", bmc = "reachable") {
  list(
    node = "node01",
    hostname = "node01",
    cluster = "cluster1",
    rack = "RACK-01",
    type = "CPU",
    has_gpu = FALSE,
    ssh_status = ssh,
    bmc = list(
      status = bmc,
      cpu_temp_max_c = list(value = cpu_temp, unit = "C", status = "ok"),
      power_w = list(value = 250, unit = "W", status = "ok")
    ),
    os = list(cpu_pct = 5, memory_pct = 10, load_1 = 0.5),
    slurm = list(state = "IDLE"),
    power = "on"
  )
}

cat("rule CRUD: ")
r <- cops_rule_default("CPU Hot")
r$enabled <- TRUE
r$threshold <- "85"
r$scope_value <- "cluster1"
r$duration <- 0
r$recovery_enabled <- TRUE
r$recovery_threshold <- "80"
rule <- cops_rule_save(r, con, "tester")
stopifnot(!is.null(rule$rule_id), rule$name == "CPU Hot")
cat("OK\n")

cat("rule list: ")
rules <- cops_rules_list(con)
stopifnot(nrow(rules) == 1)
cat("OK\n")

cat("rule duplicate: ")
dup <- cops_rule_duplicate(rule$rule_id, con, "tester")
stopifnot(grepl("\\(copy\\)$", dup$name))
cat("OK\n")

cat("rule delete: ")
cops_rule_delete(dup$rule_id, con, "tester")
rules <- cops_rules_list(con)
stopifnot(nrow(rules) == 1)
cat("OK\n")

cat("rule export/import: ")
js <- cops_rule_to_json(rule$rule_id, con)
stopifnot(nzchar(js))
imp <- cops_rule_from_json(js, con, "tester")
stopifnot(!is.null(imp$rule_id), imp$name == "CPU Hot", imp$trigger_count == 0)
cat("OK\n")

cat("rule below threshold: ")
data <- list(nodes = list(node01 = make_node(69)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
cops_rules_evaluate(data, con)
nev <- DBI::dbGetQuery(con, "SELECT count(*) FROM notification_rule_events")
stopifnot(nev[[1]] == 0)
cat("OK\n")

cat("rule above threshold: ")
data <- list(nodes = list(node01 = make_node(87)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
cops_rules_evaluate(data, con)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events")
tr <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_transitions WHERE rule_id = ?", params = list(rule$rule_id))
stopifnot(nrow(ev) == 0, nrow(tr) == 1, tr$transition == "TRIGGERED", tr$status == "PENDING")
cat("OK\n")

cat("five-minute scope table: ")
cops_rules_flush_batches(con, rule_id = rule$rule_id, force = TRUE)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events WHERE rule_id = ?", params = list(rule$rule_id))
stopifnot(nrow(ev) == 1, ev$severity == "CRITICAL",
          grepl("Triggered at", ev$details, fixed = TRUE),
          grepl("Recovered at", ev$details, fixed = TRUE),
          grepl("node01", ev$details, fixed = TRUE))
html_msg <- DBI::dbGetQuery(con,
  "SELECT body_html FROM outbox WHERE event_id = ? LIMIT 1", params = list(ev$event_id[1]))$body_html[1]
stopifnot(nzchar(html_msg), grepl("class=\"cops-table\"", html_msg, fixed = TRUE),
          grepl("data-label=\"Triggered at\"", html_msg, fixed = TRUE),
          grepl("data-label=\"Recovered at\"", html_msg, fixed = TRUE),
          grepl("@media only screen", html_msg, fixed = TRUE))
cat("OK\n")

cat("rule transition deduplication: ")
cops_rules_evaluate(data, con)
tr <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_transitions WHERE rule_id = ?", params = list(rule$rule_id))
stopifnot(nrow(tr) == 1)
cat("OK\n")

cat("recovery batch retains both timestamps: ")
data <- list(nodes = list(node01 = make_node(65)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
cops_rules_evaluate(data, con)
cops_rules_flush_batches(con, rule_id = rule$rule_id, force = TRUE)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events WHERE rule_id = ? ORDER BY rowid DESC", params = list(rule$rule_id))
incident <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_transitions WHERE rule_id = ?", params = list(rule$rule_id))
incident_row <- cops_rule_batch_rows(incident)
stopifnot(nrow(ev) == 2, ev$status[1] == "RECOVERED", !is.na(ev$resolved_at[1]),
          grepl("node01", ev$details[1], fixed = TRUE),
          incident_row$`Triggered at`[1] != "-", incident_row$`Recovered at`[1] != "-")
cat("OK\n")

cat("outbox queued: ")
out <- DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE template = 'rule_alert'")
stopifnot(out[[1]] >= 1)
cat("OK\n")

cat("outbox event association: ")
linked <- DBI::dbGetQuery(con,
  "SELECT count(*) AS n FROM outbox WHERE template = 'rule_alert' AND event_id IS NOT NULL")
stopifnot(linked$n[1] >= 1)
cat("OK\n")

cat("recipient flood cap: ")
old_cap <- COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour
COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <- 1
invisible(cops_notify_queue("cap@example.edu", "rule_alert", "one", "one", con = con))
invisible(cops_notify_queue("cap@example.edu", "rule_alert", "two", "two", con = con))
cap_rows <- DBI::dbGetQuery(con,
  "SELECT status FROM outbox WHERE recipient = 'cap@example.edu' ORDER BY created_at")
stopifnot(identical(cap_rows$status, c("PENDING", "SUPPRESSED")))
COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <- old_cap
cat("OK\n")

cat("duration requires continuous condition: ")
persist <- cops_rule_default("CPU persistence")
persist$enabled <- TRUE
persist$duration <- 300
persist$threshold <- "85"
persist$recipient_group <- "hardware"
persist <- cops_rule_save(persist, con, "tester")
cops_rules_evaluate(list(nodes = list(node01 = make_node(90)), meta = list()), con)
pending_state <- cops_rule_get_state(persist$rule_id, "node01", con)
stopifnot(nzchar(cops_or_dash(pending_state$triggered_at, "")))
cops_rules_evaluate(list(nodes = list(node01 = make_node(70)), meta = list()), con)
reset_state <- cops_rule_get_state(persist$rule_id, "node01", con)
stopifnot(!nzchar(cops_or_dash(reset_state$triggered_at, "")))
cat("OK\n")

cat("multi-node scope is one batch table: ")
scope_rule <- cops_rule_default("Scope batch")
scope_rule$enabled <- TRUE
scope_rule$duration <- 0
scope_rule$threshold <- "85"
scope_rule$recipient_group <- "hardware"
scope_rule <- cops_rule_save(scope_rule, con, "tester")
scope_data <- list(nodes = list(node01 = make_node(91), node02 = make_node(92)), meta = list())
cops_rules_evaluate(scope_data, con)
scope_data$nodes$node01 <- make_node(70)
cops_rules_evaluate(scope_data, con)
batches <- cops_rules_flush_batches(con, rule_id = scope_rule$rule_id, force = TRUE)
stopifnot(length(batches) == 1, nrow(batches[[1]]$rows) == 2,
          sum(batches[[1]]$rows$State == "RECOVERED") == 1,
          sum(batches[[1]]$rows$State == "TRIGGERED") == 1,
          all(batches[[1]]$rows$`Triggered at` != "-"),
          batches[[1]]$rows$`Recovered at`[batches[[1]]$rows$State == "RECOVERED"] != "-")
cat("OK\n")

cat("rule test: ")
res <- cops_rule_test(rule$rule_id, con)
stopifnot(res$recipient == cops_site()$admin_email, nzchar(res$subject), nzchar(res$body))
cat("OK\n")

cat("rule trigger uses rule recipients: ")
COPS_NOTIFICATION_CFG$groups$hardware$recipients <- list("hw-group@example.edu")
res <- cops_rule_trigger(rule$rule_id, con)
stopifnot(grepl("hw-group@example.edu", res$recipient))
stopifnot(nzchar(res$subject), nzchar(res$body))
cat("OK\n")

cat("rule trigger disabled when notifications off: ")
old_enabled <- COPS_NOTIFICATION_CFG$enabled
COPS_NOTIFICATION_CFG$enabled <- FALSE
res <- cops_rule_trigger(rule$rule_id, con)
stopifnot(identical(res$status, "NOTIFICATIONS_DISABLED"))
COPS_NOTIFICATION_CFG$enabled <- old_enabled
cat("OK\n")

cat("rule state threshold: ")
s <- cops_rule_get_state(rule$rule_id, "node01", con)
stopifnot(!is.null(s), s$hostname == "node01")
cat("OK\n")

cat("header injection protection: ")
bad_subject <- cops_rule_render_text("{{hostname}}\r\nbad", rule, list(hostname = "x"), "x", 1, "1", "", "")
stopifnot(!grepl("\r", bad_subject) && !grepl("\n", bad_subject))
cat("OK\n")

cat("multipart HTML email fallback: ")
mime <- cops_email_mime_message("ops@example.edu", "COPS <cops@example.edu>",
  "Scope report", "Plain fallback", "<html><body><table><tr><td>node01</td></tr></table></body></html>",
  boundary = "COPS_TEST_BOUNDARY")
stopifnot(grepl("multipart/alternative", mime, fixed = TRUE),
          grepl("Content-Type: text/plain", mime, fixed = TRUE),
          grepl("Content-Type: text/html", mime, fixed = TRUE),
          grepl("Plain fallback", mime, fixed = TRUE),
          grepl("COPS_TEST_BOUNDARY--", mime, fixed = TRUE))
cat("OK\n")

DBI::dbDisconnect(con)
unlink(tmp_db)
unlink(tmp_auth)

cat("\nrule engine tests: OK\n")
