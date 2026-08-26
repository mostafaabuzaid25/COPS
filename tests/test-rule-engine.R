# tests/test-rule-engine.R — Rule-Based Notification Creator tests

source("R/utils.R")
source("R/site.R")
source("R/notification_config.R")
cfg <- ksl_load_notification_config()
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
ksl_auth_init_db()
con <- DBI::dbConnect(RSQLite::SQLite(), tmp_db)
ksl_notify_init_db(con)

# Minimal node for evaluation.
make_node <- function(cpu_temp = 69, ssh = "reachable", bmc = "reachable") {
  list(
    node = "comp349",
    hostname = "comp349",
    cluster = "pioneer",
    rack = "KH27",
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
r <- ksl_rule_default("CPU Hot")
r$threshold <- "85"
r$scope_value <- "pioneer"
r$duration <- 0
r$recovery_enabled <- TRUE
r$recovery_threshold <- "80"
rule <- ksl_rule_save(r, con, "tester")
stopifnot(!is.null(rule$rule_id), rule$name == "CPU Hot")
cat("OK\n")

cat("rule list: ")
rules <- ksl_rules_list(con)
stopifnot(nrow(rules) == 1)
cat("OK\n")

cat("rule duplicate: ")
dup <- ksl_rule_duplicate(rule$rule_id, con, "tester")
stopifnot(grepl("\\(copy\\)$", dup$name))
cat("OK\n")

cat("rule delete: ")
ksl_rule_delete(dup$rule_id, con, "tester")
rules <- ksl_rules_list(con)
stopifnot(nrow(rules) == 1)
cat("OK\n")

cat("rule export/import: ")
js <- ksl_rule_to_json(rule$rule_id, con)
stopifnot(nzchar(js))
imp <- ksl_rule_from_json(js, con, "tester")
stopifnot(!is.null(imp$rule_id), imp$name == "CPU Hot", imp$trigger_count == 0)
cat("OK\n")

cat("rule below threshold: ")
data <- list(nodes = list(comp349 = make_node(69)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
ksl_rules_evaluate(data, con)
nev <- DBI::dbGetQuery(con, "SELECT count(*) FROM notification_rule_events")
stopifnot(nev[[1]] == 0)
cat("OK\n")

cat("rule above threshold: ")
data <- list(nodes = list(comp349 = make_node(87)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
ksl_rules_evaluate(data, con)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events")
stopifnot(nrow(ev) == 1, ev$current_value == "87", ev$severity == "CRITICAL")
cat("OK\n")

cat("rule deduplication: ")
ksl_rules_evaluate(data, con)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events")
stopifnot(nrow(ev) == 1, ev$occurrence_count == 2)
cat("OK\n")

cat("rule recovery: ")
data <- list(nodes = list(comp349 = make_node(65)), meta = list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
ksl_rules_evaluate(data, con)
ev <- DBI::dbGetQuery(con, "SELECT * FROM notification_rule_events")
stopifnot(ev$status == "RECOVERED", !is.na(ev$resolved_at))
cat("OK\n")

cat("outbox queued: ")
out <- DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE template = 'rule_alert'")
stopifnot(out[[1]] >= 1)
cat("OK\n")

cat("rule test: ")
res <- ksl_rule_test(rule$rule_id, con)
stopifnot(res$recipient == ksl_site()$admin_email, nzchar(res$subject), nzchar(res$body))
cat("OK\n")

cat("rule state threshold: ")
s <- ksl_rule_get_state(rule$rule_id, "comp349", con)
stopifnot(!is.null(s), s$hostname == "comp349")
cat("OK\n")

cat("header injection protection: ")
bad_subject <- ksl_rule_render_text("{{hostname}}\r\nbad", rule, list(hostname = "x"), "x", 1, "1", "", "")
stopifnot(!grepl("\r", bad_subject) && !grepl("\n", bad_subject))
cat("OK\n")

DBI::dbDisconnect(con)
unlink(tmp_db)
unlink(tmp_auth)

cat("\nrule engine tests: OK\n")
