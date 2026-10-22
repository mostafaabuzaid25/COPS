# tests/test-rule-engine.R — Rule-Based Notification Creator tests

source("R/utils.R")
source("R/profile_registry.R")
source("R/site.R")
Sys.setenv(COPS_ENV = "development")
Sys.unsetenv("COPS_DEV_SEND_EMAIL")
source("R/notification_config.R")
source("R/notification_time.R")
cfg <- cops_load_notification_config()
# Tests need notifications enabled even if the live config has them disabled.
COPS_NOTIFICATION_CFG$enabled <- TRUE
COPS_NOTIFICATION_CFG$groups$hardware <- list(enabled = TRUE, recipients = list("hardware@example.edu"))
Sys.setenv(COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu")
source("R/notification_store.R")
source("R/notification_delivery.R")
source("R/mail_discovery.R")
source("R/auth_email.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_storage.R")
source("R/auth.R")
source("R/auth_audit.R")
source("R/notification_templates.R")
source("R/zzz_brand_email.R")
source("R/notification_email.R")
source("R/metric_registry.R")
source("R/rule_engine.R")
source("R/incident_engine.R")
# All delivery tests use an in-memory transport; never invoke system sendmail.
cops_discover_mail <- function() list(ready = TRUE, send_capable = TRUE,
  sendmail_path = "/mock/sendmail", reason = "fixture transport")
cops_safe_process_run <- function(...) list(status = 0L, stdout = "accepted by fixture", stderr = "")

# Metric validation must use this suite's explicit fixtures, never whichever
# production snapshot happens to be mounted when the test process starts.
# Both seams: cops_rule_save's metric check prefers cops_cache_read_full
# (the production cache) — without a stub it validates against the live
# fleet and breaks whenever production sources go stale.
cops_cache_read <- function() NULL
# The fixture node carries the metric under test on a fresh, ok-status
# source — enough for cops_rule_save's collected-on-scope check.
cops_cache_read_full <- function() list(
  nodes = list(node01 = list(
    node = "node01", hostname = "node01", cluster = "cluster1",
    rack = "RACK-01", type = "CPU", has_gpu = FALSE,
    ssh_status = "reachable",
    bmc = list(status = "reachable",
      cpu_temp_max_c = list(value = 69, unit = "C", status = "ok"),
      power_w = list(value = 250, unit = "W", status = "ok")),
    os = list(cpu_pct = 5, memory_pct = 10, load_1 = 0.5),
    slurm = list(state = "IDLE"), power = "on")),
  meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))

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
stopifnot(!is.null(rule$rule_id),
          rule$name == "CPU Temperature (max) | All infrastructure | >= 85")
cat("OK\n")

cat("rule list: ")
rules <- cops_rules_list(con)
stopifnot(nrow(rules) == 1)
cat("OK\n")

cat("duplicate retains derived name and is disabled: ")
dup <- cops_rule_duplicate(rule$rule_id, con, "tester")
stopifnot(identical(dup$name, rule$name), dup$enabled == 0L)
cops_rule_delete(dup$rule_id, con, "tester")
cat("OK\n")

cat("rule export/import: ")
js <- cops_rule_to_json(rule$rule_id, con)
stopifnot(nzchar(js))
imp <- cops_rule_from_json(js, con, "tester")
stopifnot(!is.null(imp$rule_id),
          imp$name == "CPU Temperature (max) | All infrastructure | >= 85",
          imp$trigger_count == 0)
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
text_msg <- DBI::dbGetQuery(con,
  "SELECT body_text FROM outbox WHERE event_id = ? LIMIT 1", params = list(ev$event_id[1]))$body_text[1]
batch_subject <- DBI::dbGetQuery(con,
  "SELECT subject FROM outbox WHERE event_id = ? LIMIT 1", params = list(ev$event_id[1]))$subject[1]
stopifnot(nzchar(html_msg), grepl("class=\"cops-table\"", html_msg, fixed = TRUE),
          grepl("Case Western Reserve University", html_msg, fixed = TRUE),
          grepl("[RCCI]", html_msg, fixed = TRUE),
          grepl("data-label=\"Triggered at\"", html_msg, fixed = TRUE),
          grepl("data-label=\"Recovered at\"", html_msg, fixed = TRUE),
          grepl('width=\"', html_msg, fixed = TRUE),
          grepl("word-break:break-word", html_msg, fixed = TRUE),
          grepl("@media only screen", html_msg, fixed = TRUE),
          grepl("Triggered", html_msg, fixed = TRUE),
          grepl("Recovered", html_msg, fixed = TRUE),
          grepl("This rule monitors CPU Temperature (max) across All infrastructure.", html_msg, fixed = TRUE),
          !grepl("FIVE-MINUTE RULE ACTIVITY", html_msg, fixed = TRUE),
          grepl("Condition: CPU Temperature (max) | All infrastructure | >= 85", text_msg, fixed = TRUE),
          grepl("CPU Temperature (max) | All infrastructure | >= 85", batch_subject, fixed = TRUE),
          grepl("1 triggered, 0 recovered", batch_subject, fixed = TRUE))

# Long service states must contain an explicit email-safe break opportunity;
# otherwise Outlook-style fixed table rendering can overlap the Cluster cell.
overlap_rows <- data.frame(
  Hostname = "comp253", Value = "NOT_INSTALLED", Cluster = "smaster2",
  Rack = "KH05", `Triggered at` = "Sep 01, 2026 02:37:20 PM EDT",
  `Recovered at` = "-", State = "TRIGGERED",
  stringsAsFactors = FALSE, check.names = FALSE)
overlap_rendered <- cops_email_render(cops_email_build_rule_batch(
  overlap_rows, rule, "02:32 PM EDT", "02:40 PM EDT"), max_width = 960L)
stopifnot(grepl("NOT_&#8203;INSTALLED", overlap_rendered$html, fixed = TRUE))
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
          incident_row$`Triggered at`[1] != "-", incident_row$`Recovered at`[1] != "-",
          grepl("0 triggered, 1 recovered", ev$summary[1], fixed = TRUE))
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
stopifnot(res$recipient == cops_notify_test_recipient(), nzchar(res$subject), nzchar(res$body))
cat("OK\n")

cat("synthetic trigger uses only authorized test recipient: ")
COPS_NOTIFICATION_CFG$groups$hardware$recipients <- list("hw-group@example.edu")
res <- cops_rule_trigger(rule$rule_id, con)
stopifnot(identical(res$recipient, cops_notify_test_recipient()))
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

cat("missing collection does not create false recovery: ")
missing_rule <- cops_rule_default(metric = "cpu_temp_max_c")
missing_rule$enabled <- FALSE
missing_rule$scope_type <- "node"
missing_rule$scope_value <- "node-missing"
missing_rule$recipient_group <- "hardware"
missing_rule <- cops_rule_save(missing_rule, con, "tester")
missing_rule$enabled <- 1L
hot <- make_node(90)
hot$node <- hot$hostname <- "node-missing"
cops_rules_collect_grouped(missing_rule,
  list(nodes = list(`node-missing` = hot), meta = list()), con)
uncollected <- hot
uncollected$bmc$cpu_temp_max_c <- list(status = "not_collected")
cops_rules_collect_grouped(missing_rule,
  list(nodes = list(`node-missing` = uncollected), meta = list()), con)
missing_state <- cops_rule_get_state(missing_rule$rule_id, "node-missing", con)
missing_transitions <- DBI::dbGetQuery(con,
  "SELECT transition FROM notification_rule_transitions WHERE rule_id = ?",
  params = list(missing_rule$rule_id))
stopifnot(missing_state$active == 1L,
          identical(missing_transitions$transition, "TRIGGERED"))
cat("OK\n")

cat("header injection protection: ")
bad_subject <- cops_rule_render_text("{{hostname}}\r\nbad", rule, list(hostname = "x"), "x", 1, "1", "", "")
stopifnot(!grepl("\r", bad_subject) && !grepl("\n", bad_subject))
# {{event_id}} substitutes the event id, never the status; values with
# backslashes survive the fixed-string engine.
evt <- cops_rule_render_text("{{event_id}}|{{status}}|{{hostname}}", rule,
  list(hostname = "x"), "h\\1", 1, "1", "", status = "OPEN", escape = FALSE,
  event_id = "EV-9")
stopifnot(identical(evt, "EV-9|OPEN|h\\1"))
cat("OK\n")

cat("multipart HTML email fallback: ")
plain_part <- "Plain fallback"
html_part <- "<html><body><table><tr><td>node01</td></tr></table></body></html>"
mime <- cops_email_mime_message("ops@example.edu", "COPS <cops@example.edu>",
  "Scope report", plain_part, html_part,
  boundary = "COPS_TEST_BOUNDARY")
mime_lines <- strsplit(mime, "\r\n", fixed = TRUE)[[1]]
encoded_parts <- regmatches(mime,
  gregexpr("(?s)Content-Transfer-Encoding: base64\\r\\n\\r\\n(.*?)\\r\\n--COPS_TEST_BOUNDARY", mime, perl = TRUE))[[1]]
decode_part <- function(x) {
  payload <- sub("(?s)^.*?\\r\\n\\r\\n", "", x, perl = TRUE)
  payload <- sub("\\r\\n--COPS_TEST_BOUNDARY$", "", payload, perl = TRUE)
  rawToChar(openssl::base64_decode(gsub("\\r\\n", "", payload, fixed = TRUE)))
}
stopifnot(grepl("multipart/alternative", mime, fixed = TRUE),
          grepl("Content-Type: text/plain", mime, fixed = TRUE),
          grepl("Content-Type: text/html", mime, fixed = TRUE),
          length(encoded_parts) == 2,
          identical(decode_part(encoded_parts[1]), plain_part),
          identical(decode_part(encoded_parts[2]), html_part),
          max(nchar(mime_lines, type = "bytes")) <= 998,
          grepl("Content-Transfer-Encoding: base64", mime, fixed = TRUE),
          grepl("COPS_TEST_BOUNDARY--", mime, fixed = TRUE),
          grepl("Message-ID:", mime, fixed = TRUE),
          grepl("Auto-Submitted: auto-generated", mime, fixed = TRUE))
cat("OK\n")

cat("GPU normalized metrics: ")
gpu_node <- make_node(69)
gpu_node$has_gpu <- TRUE
gpu_node$type <- "GPU"
gpu_node$gpu <- list(
  devices = list(
    list(index = 0, temperature_c = 72, utilization_pct = 80,
         utilization_memory_pct = 61, power_w = 220),
    list(index = 1, temperature_c = 88, utilization_pct = 95,
         utilization_memory_pct = 84, power_w = 240)),
  temperature_max_c = 88, utilization_max_pct = 95, power_total_w = 460)
stopifnot(cops_rule_extract_metric(gpu_node, "gpu_temp")$value == 88,
          cops_rule_extract_metric(gpu_node, "gpu_util")$value == 95,
          cops_rule_extract_metric(gpu_node, "gpu_mem_util")$value == 84,
          cops_rule_extract_metric(gpu_node, "gpu_power")$value == 460)
gpu_rule <- cops_rule_default("GPU hot", "gpu_temp")
gpu_rule$enabled <- TRUE
gpu_rule$scope_type <- "has_gpu"
gpu_health <- cops_rule_metric_health(gpu_rule,
  list(nodes = list(gpu01 = gpu_node), meta = list()))
stopifnot(gpu_health$valid, gpu_health$scope_count == 1,
          gpu_health$metric_count == 1, gpu_health$status == "OK")
cat("OK\n")

cat("outbox idempotency key: ")
first_msg <- cops_notify_queue(cops_notify_test_recipient(), "rule_alert", "one", "one",
  dedupe_key = "rule|window|dedupe@example.edu", test_mode = TRUE, con = con)
second_msg <- cops_notify_queue(cops_notify_test_recipient(), "rule_alert", "one", "one",
  dedupe_key = "rule|window|dedupe@example.edu", test_mode = TRUE, con = con)
dedupe_count <- DBI::dbGetQuery(con,
  "SELECT count(*) AS n FROM outbox WHERE dedupe_key = 'rule|window|dedupe@example.edu'")$n[1]
stopifnot(identical(first_msg, second_msg), dedupe_count == 1)
cat("OK\n")

cat("sendmail structured acceptance: ")
original_run <- cops_safe_process_run
cops_safe_process_run <- function(...) list(status = 0L, stdout = "queued", stderr = "")
send_result <- cops_send_email_sendmail_result("ops@example.edu",
  "COPS <cops@example.edu>", "test", "plain", "/usr/sbin/sendmail",
  body_html = "<p>html</p>", message_id = "<test@cops.local>")
cops_safe_process_run <- original_run
stopifnot(send_result$ok, send_result$exit_code == 0L,
          send_result$transport == "local_sendmail",
          send_result$transport_id == "<test@cops.local>")
cat("OK\n")

cat("durable retry scheduling: ")
original_run <- cops_safe_process_run
cops_safe_process_run <- function(...) list(status = 75L, stdout = "", stderr = "temporary failure")
retry_msg <- cops_notify_queue(cops_notify_test_recipient(), "test_email", "retry", "plain",
  test_mode = TRUE, dedupe_key = "retry-test", con = con)
cops_notify_process_outbox(limit = 20, con = con)
cops_safe_process_run <- original_run
retry_row <- DBI::dbGetQuery(con,
  "SELECT status, attempt_count, next_attempt_at, error_summary FROM outbox WHERE message_id = ?",
  params = list(retry_msg))
stopifnot(retry_row$status == "RETRY", retry_row$attempt_count == 1,
          nzchar(retry_row$next_attempt_at),
          grepl("temporary failure", retry_row$error_summary, fixed = TRUE))
cat("OK\n")

cat("evaluation diagnostics: ")
diag_rule <- cops_rule_default("Diag", "cpu_temp_max_c")
diag_rule$recipient_group <- "hardware"
diag_rule$scope_type <- "cluster"
diag_rule$scope_value <- "nosuchcluster"
diag_rule <- cops_rule_save(diag_rule, con, "tester")
stored <- cops_rule_get(diag_rule$rule_id, con)
joined <- paste(cops_rule_explain(stored, list(nodes = list()), con), collapse = "\n")
stopifnot(grepl("Recipient group 'hardware' is enabled", joined, fixed = TRUE),
          grepl("Scope matched zero nodes", joined, fixed = TRUE),
          grepl("No notification event", joined, fixed = TRUE))
COPS_NOTIFICATION_CFG$groups$disabled_group <- list(enabled = FALSE, recipients = list())
diag_rule$recipient_group <- "disabled_group"
DBI::dbExecute(con, "UPDATE notification_rules SET recipient_group = ? WHERE rule_id = ?",
  params = list("disabled_group", diag_rule$rule_id))
joined <- paste(cops_rule_explain(cops_rule_get(diag_rule$rule_id, con),
  list(nodes = list()), con), collapse = "\n")
stopifnot(grepl("Recipient group 'disabled_group' is disabled", joined, fixed = TRUE))
ev_id <- "EV-DIAG-1"
DBI::dbExecute(con,
  paste0("INSERT INTO notification_rule_events (event_id, rule_id, hostname, event_type, ",
         "severity, status, summary, details, triggered_at, last_seen, occurrence_count, test_mode) ",
         "VALUES (?,?,?,?,?,?,?,?,?,?,?,0)"),
  params = list(ev_id, diag_rule$rule_id, "comp221", "cpu_temp_max_c",
                "HIGH", "OPEN", "s", "d", format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"), 1L))
mid <- cops_notify_queue(cops_notify_test_recipient(), "rule_alert", "s", "b",
  event_id = ev_id, test_mode = TRUE, con = con)
DBI::dbExecute(con, "UPDATE outbox SET status='SENT' WHERE message_id = ?",
  params = list(mid))
joined <- paste(cops_rule_explain(cops_rule_get(diag_rule$rule_id, con),
  list(nodes = list()), con), collapse = "\n")
stopifnot(grepl("Last event: EV-DIAG-1", joined, fixed = TRUE),
          grepl("Last delivery: ACCEPTED (sendmail handoff)", joined, fixed = TRUE))
cat("OK\n")

DBI::dbDisconnect(con)
unlink(tmp_db)
unlink(tmp_auth)

cat("\nrule engine tests: OK\n")
