#!/usr/bin/env Rscript

# Stateful Service Availability rule coverage. All service observations are
# fixtures: this suite never queries or mutates systemd on the local host.

source("R/utils.R")
source("R/profile_registry.R")
source("R/site.R")
Sys.setenv(COPS_ENV = "development")
Sys.unsetenv("COPS_DEV_SEND_EMAIL")
suppressMessages(source("R/notification_config.R"))
source("R/notification_time.R")
invisible(capture.output(cops_load_notification_config()))
COPS_NOTIFICATION_CFG$enabled <- TRUE
source("R/notification_store.R")
source("R/notification_delivery.R")
source("R/mail_discovery.R")
source("R/auth_email.R")
source("R/zzz_brand_email.R")
source("R/notification_email.R")
source("R/metric_registry.R")
source("R/service_catalog.R")
source("R/service_monitor.R")
source("R/rule_engine.R")
source("R/incident_engine.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected), call. = FALSE)
  }
}

tmp_db <- tempfile("cops-service-rule-", fileext = ".sqlite")
tmp_collection <- tempfile("cops-service-collection-")
dir.create(tmp_collection, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = tmp_collection)
con <- DBI::dbConnect(RSQLite::SQLite(), tmp_db)
on.exit({
  try(DBI::dbDisconnect(con), silent = TRUE)
  unlink(tmp_db)
  unlink(tmp_collection, recursive = TRUE)
}, add = TRUE)
cops_notify_init_db(con)

cat("additive legacy database migration: ")
legacy_db <- tempfile("cops-service-legacy-", fileext = ".sqlite")
legacy_con <- DBI::dbConnect(RSQLite::SQLite(), legacy_db)
invisible(DBI::dbExecute(legacy_con,
  "CREATE TABLE notification_rules (rule_id TEXT PRIMARY KEY, enabled INTEGER,
     repeat_interval INTEGER, deleted_at TEXT)")
)
invisible(DBI::dbExecute(legacy_con,
  "INSERT INTO notification_rules(rule_id, enabled, repeat_interval, deleted_at)
   VALUES ('LEGACY1',1,NULL,NULL)"))
invisible(DBI::dbExecute(legacy_con,
  "CREATE TABLE notification_rule_state (rule_id TEXT, hostname TEXT, PRIMARY KEY(rule_id,hostname))"))
cops_notify_init_db(legacy_con)
legacy_columns <- DBI::dbGetQuery(legacy_con, "PRAGMA table_info(notification_rules)")$name
expect(all(c("condition_type", "service_name", "recovery_duration", "notification_mode",
             "group_by", "missing_data_policy", "schema_version") %in% legacy_columns),
       "legacy notification_rules table receives additive incident fields")
legacy_row <- DBI::dbGetQuery(legacy_con,
  "SELECT notification_mode, schema_version, repeat_interval
     FROM notification_rules WHERE rule_id='LEGACY1'")
expect_equal(legacy_row$notification_mode[1], "legacy_digest",
             "existing database row keeps legacy notification behavior")
expect_equal(legacy_row$schema_version[1], 1L, "existing database row remains schema version 1")
expect_equal(legacy_row$repeat_interval[1], 0L,
             "legacy NULL repeat policy migrates to explicit never-repeat")
expect("lifecycle_state" %in% DBI::dbGetQuery(legacy_con,
  "PRAGMA table_info(notification_rule_state)")$name,
  "legacy state table receives lifecycle columns")
DBI::dbDisconnect(legacy_con)
unlink(legacy_db)
cat("OK\n")

base_time <- as.POSIXct("2026-09-01 10:00:00", tz = "UTC")

make_node <- function(hostname, reachable = TRUE, services = character()) {
  discovered <- lapply(services, function(service) list(
    service_name = service, load_state = "loaded", active_state = "active",
    sub_state = "running", unit_file_state = "enabled", result = "success",
    normalized_state = "RUNNING"))
  list(node = hostname, hostname = hostname, cluster = "Pioneer", rack = "KH01",
    profile = "cpu", has_gpu = FALSE, power = "on",
    ssh_status = if (reachable) "reachable" else "unreachable",
    sources = list(ssh = list(state = if (reachable) "collected" else "missing")),
    services = list(status = if (reachable) "COLLECTED" else "NODE_UNREACHABLE",
                    services = discovered),
    os = list(cpu_pct = 10, memory_pct = 20), bmc = list(status = "reachable"),
    slurm = list(state = "IDLE"))
}

make_snapshot <- function(states, when, reachable = TRUE, stale = FALSE) {
  hosts <- names(states)
  nodes <- setNames(lapply(hosts, function(host) make_node(host, reachable = reachable,
    services = names(states[[host]]))), hosts)
  records <- setNames(lapply(hosts, function(host) {
    setNames(lapply(states[[host]], function(state) list(
      service_name = names(state), collection_status = "COLLECTED",
      normalized_state = unname(state), collected_at = format(when, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))),
      names(states[[host]]))
  }), hosts)
  generated <- if (stale) when - 3600 else when
  list(nodes = nodes, meta = list(generated_at = format(when, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    service_status = list(generated_at = format(generated, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
      duration_seconds = 0.01, nodes = records)))
}

# Service parser and strict read-only command boundary.
cat("service normalization and command safety: ")
expect_equal(cops_service_normalize_state("loaded", "active", "running", "enabled", "success"),
             "RUNNING", "active/running normalizes to RUNNING")
expect_equal(cops_service_normalize_state("loaded", "failed", "failed", "enabled", "exit-code"),
             "FAILED", "failed service normalizes to FAILED")
discovered <- cops_parse_service_discovery(paste(
  "___UNITS___",
  "slurmd.service loaded active running Slurm node daemon",
  "munge.service loaded inactive dead MUNGE authentication service",
  "___UNIT_FILES___",
  "slurmd.service enabled enabled",
  "munge.service disabled enabled",
  sep = "\n"))
discovered_states <- setNames(vapply(discovered$services,
  function(service) service$normalized_state, ""),
  vapply(discovered$services, function(service) service$service_name, ""))
expect_equal(unname(discovered_states[c("slurmd.service", "munge.service")]),
             c("RUNNING", "DISABLED"),
             "full discovery retains active and inactive unit-file states")
expect(!cops_service_name_valid("slurmd.service; reboot"), "shell text is rejected as a service name")
command <- cops_service_monitor_command(c("slurmd.service", "munge.service"))
expect(grepl("systemctl show", command, fixed = TRUE), "monitor command queries systemctl show")
expect(!grepl("systemctl restart|systemctl start|systemctl stop|systemctl enable", command),
       "monitor command contains no service mutation")
cat("OK\n")

# Persistent discovery retains a unit even when it leaves the current listing.
catalog_nodes <- list(
  node01 = make_node("node01", services = c("slurmd.service", "munge.service")),
  node02 = make_node("node02", services = c("slurmd.service")))
cops_service_catalog_ingest_snapshot(list(nodes = catalog_nodes), con, base_time)
cops_service_catalog_ingest_snapshot(list(nodes = list(
  node01 = make_node("node01", services = "munge.service"),
  node02 = make_node("node02", services = "slurmd.service"))), con, base_time + 60)
run_count <- DBI::dbGetQuery(con, "SELECT count(*) n FROM service_catalog_runs")$n[1]
repeat_ingest <- cops_service_catalog_ingest_snapshot(list(nodes = list(
  node01 = make_node("node01", services = "munge.service"),
  node02 = make_node("node02", services = "slurmd.service"))), con, base_time + 90)
expect(!isTRUE(repeat_ingest), "unchanged full discovery is not rewritten each worker cycle")
expect_equal(DBI::dbGetQuery(con, "SELECT count(*) n FROM service_catalog_runs")$n[1],
             run_count, "catalog source identity deduplicates repeated discovery")
historical <- cops_service_catalog_rows(con, "slurmd.service")
expect(nrow(historical) == 2L, "historically observed services remain in the catalog")
expect(historical$currently_observed[historical$hostname == "node01"] == 0L,
       "catalog distinguishes a historical unit from a currently observed unit")
cops_cache_read <- function() list(nodes = catalog_nodes, meta = list())
# The full-tier seam resolves site$collection_merged_file (the real fleet
# snapshot) in test envs — bind it to the fixture nodes as well so rule
# validation never reads production data.
cops_cache_read_full <- cops_cache_read

rule <- cops_rule_default()
rule$condition_type <- "service_availability"
rule$metric <- "service_availability"
rule$service_name <- "slurmd.service"
rule$service_expected_state <- "RUNNING"
rule$service_expectation <- "selected_scope"
rule$operator <- "not_running"
rule$threshold <- ""
rule$scope_type <- "cluster"
rule$scope_value <- "Pioneer"
rule$duration <- 120L
rule$recovery_enabled <- TRUE
rule$recovery_duration <- 60L
rule$notification_mode <- "repeat"
rule$notify_on_trigger <- TRUE
rule$notify_on_recovery <- TRUE
rule$repeat_interval <- 900L
rule$batch_window_seconds <- 0L
rule$aggregation_mode <- "immediate"
rule$group_by <- "rule"
rule$recipient_group <- "administrators"
rule$enabled <- TRUE
rule <- cops_rule_save(rule, con, "service-test")
expect(grepl("slurmd.service", rule$name, fixed = TRUE), "service rule gets a generated service identity")
cops_auth_audit_log <- function(...) invisible(NULL)
cops_notify_process_outbox <- function(...) invisible(NULL)
synthetic_result <- cops_rule_test(rule$rule_id, con, test_recipient = "admin@example.edu")
expect(!is.na(synthetic_result$msg_id) && nzchar(synthetic_result$msg_id),
       "Service Availability supports an explicit synthetic delivery test")
synthetic_transition <- DBI::dbGetQuery(con,
  "SELECT hostname, current_value FROM notification_rule_transitions WHERE rule_id=? AND test_mode=1",
  params = list(rule$rule_id))
expect(nrow(synthetic_transition) == 1L &&
       identical(synthetic_transition$hostname[1], "synthetic-service-test") &&
       identical(synthetic_transition$current_value[1], "FAILED"),
       "synthetic service test is labeled and never impersonates a real node")

evaluate <- function(state, seconds, reachable = TRUE, stale = FALSE) {
  at <- base_time + seconds
  snapshot <- make_snapshot(list(node01 = setNames(state, "slurmd.service")), at,
                            reachable = reachable, stale = stale)
  errors <- cops_rules_evaluate(snapshot, con, now = at)
  expect(length(errors) == 0L, paste("service evaluation failed:", paste(errors, collapse = "; ")))
  invisible(snapshot)
}

cat("running to running produces no incident: ")
evaluate("RUNNING", 0)
evaluate("RUNNING", 30)
expect_equal(DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_incidents")$n[1],
             0L, "healthy observations do not create incidents")
preview_snapshot <- make_snapshot(list(node01 = setNames("FAILED", "slurmd.service")), base_time + 40)
state_rows_before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_state")$n[1]
preview <- cops_rule_preview_current(rule, preview_snapshot, con, base_time + 40)
expect_equal(preview$Result[1], "WOULD TRIGGER", "current-state preview evaluates service evidence")
expect_equal(DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_state")$n[1],
             state_rows_before, "current-state preview is read-only")
cat("OK\n")

cat("failed persistence, firing, and no duplicate incident: ")
evaluate("FAILED", 60)
state <- cops_rule_get_state(rule$rule_id, "node01", con)
expect_equal(state$lifecycle_state, "PENDING", "first failure enters PENDING")
evaluate("FAILED", 179)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "PENDING", "failure remains pending before duration")
evaluate("FAILED", 180)
state <- cops_rule_get_state(rule$rule_id, "node01", con)
expect_equal(state$lifecycle_state, "FIRING", "duration-qualified failure enters FIRING")
incident_id <- state$active_incident_id
evaluate("FAILED", 200)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$active_incident_id,
             incident_id, "continued failure keeps the same incident")
expect_equal(DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_incidents WHERE rule_id=?", params = list(rule$rule_id))$n[1],
  1L, "continued failure does not duplicate the incident")
cat("OK\n")

cat("repeat keeps incident identity and recovery is persistent: ")
before_repeat <- DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_transitions WHERE transition='REPEAT'")$n[1]
evaluate("FAILED", 1080)
expect_equal(DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_transitions WHERE transition='REPEAT'")$n[1],
  before_repeat + 1L, "repeat interval creates one repeat notification")
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$active_incident_id,
             incident_id, "repeat does not create a new incident")
evaluate("RUNNING", 1090)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "RECOVERING", "verified running state enters RECOVERING")
evaluate("FAILED", 1120)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "FIRING", "recovery flap returns to FIRING without a recovery notification")
evaluate("RUNNING", 1130)
evaluate("RUNNING", 1190)
state <- cops_rule_get_state(rule$rule_id, "node01", con)
expect_equal(state$lifecycle_state, "RESOLVED", "continuous verified recovery resolves incident")
expect_equal(DBI::dbGetQuery(con,
  "SELECT state FROM notification_incidents WHERE incident_id=?", params = list(incident_id))$state[1],
  "RESOLVED", "incident record persists resolved state")
cat("OK\n")

cat("node outage and stale snapshot suppress service alerts: ")
transitions_before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_transitions")$n[1]
evaluate("FAILED", 1300, reachable = FALSE)
state <- cops_rule_get_state(rule$rule_id, "node01", con)
expect_equal(state$lifecycle_state, "SUPPRESSED", "node outage suppresses dependent service check")
expect_equal(DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_transitions")$n[1],
             transitions_before, "node outage creates no service transition")
evaluate("FAILED", 1310, stale = TRUE)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "SUPPRESSED", "stale service snapshot is not interpreted as healthy or down")
evaluate("RUNNING", 1320)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "NORMAL", "verified running state after outage returns to NORMAL")
evaluate("FAILED", 1330)
evaluate("FAILED", 1450)
expect_equal(cops_rule_get_state(rule$rule_id, "node01", con)$lifecycle_state,
             "FIRING", "verified failed state after outage creates the correct alert")
cat("OK\n")

cat("ten watched services on unreachable node do not alert-storm: ")
service_names <- sprintf("fixture%02d.service", 1:10)
rules_10 <- lapply(service_names, function(service) {
  r <- rule
  r$rule_id <- NULL
  r$service_name <- service
  r$duration <- 0L
  r$notification_mode <- "trigger_recovery"
  r$repeat_interval <- 0L
  r$enabled <- FALSE
  saved <- cops_rule_save(r, con, "service-test")
  saved$enabled <- 1L
  saved
})
outage_node <- make_node("node02", reachable = FALSE, services = service_names)
outage_snapshot <- list(nodes = list(node02 = outage_node), meta = list(
  service_status = list(generated_at = format(base_time + 1500, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), nodes = list())))
before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_transitions")$n[1]
for (r in rules_10) cops_incident_evaluate_rule(r, outage_snapshot, con, base_time + 1500)
after <- DBI::dbGetQuery(con, "SELECT count(*) n FROM notification_rule_transitions")$n[1]
expect_equal(after, before, "suppressed dependent services emit zero transitions")
suppressed <- DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_state WHERE hostname='node02' AND lifecycle_state='SUPPRESSED'")$n[1]
expect_equal(suppressed, 10L, "all dependent checks retain explicit SUPPRESSED state")
cat("OK\n")

cat("missing-data warning and one-level escalation are idempotent: ")
policy_rule <- rule
policy_rule$rule_id <- NULL
policy_rule$enabled <- FALSE
policy_rule$duration <- 0L
policy_rule$notification_mode <- "trigger_recovery"
policy_rule$repeat_interval <- 0L
policy_rule$missing_data_policy <- "warning"
policy_rule <- cops_rule_save(policy_rule, con, "service-test")
policy_rule$enabled <- 1L
missing_snapshot <- make_snapshot(list(node01 = setNames("RUNNING", "slurmd.service")), base_time + 1510)
missing_snapshot$meta$service_status$nodes$node01 <- list()
cops_incident_evaluate_rule(policy_rule, missing_snapshot, con, base_time + 1510)
cops_incident_evaluate_rule(policy_rule, missing_snapshot, con, base_time + 1520)
unknown_count <- DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_transitions WHERE rule_id=? AND transition='UNKNOWN'",
  params = list(policy_rule$rule_id))$n[1]
expect_equal(unknown_count, 1L, "continued missing telemetry sends one warning, not a storm")

escalation_rule <- rule
escalation_rule$rule_id <- NULL
escalation_rule$enabled <- FALSE
escalation_rule$duration <- 0L
escalation_rule$notification_mode <- "escalate"
escalation_rule$repeat_interval <- 0L
escalation_rule$escalation_after_seconds <- 60L
escalation_rule$escalation_recipient_group <- "administrators"
escalation_rule <- cops_rule_save(escalation_rule, con, "service-test")
escalation_rule$enabled <- 1L
failed_snapshot <- make_snapshot(list(node01 = setNames("FAILED", "slurmd.service")), base_time + 1530)
cops_incident_evaluate_rule(escalation_rule, failed_snapshot, con, base_time + 1530)
failed_snapshot <- make_snapshot(list(node01 = setNames("FAILED", "slurmd.service")), base_time + 1590)
cops_incident_evaluate_rule(escalation_rule, failed_snapshot, con, base_time + 1590)
cops_incident_evaluate_rule(escalation_rule, failed_snapshot, con, base_time + 1600)
escalations <- DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_transitions WHERE rule_id=? AND transition='ESCALATED'",
  params = list(escalation_rule$rule_id))$n[1]
expect_equal(escalations, 1L, "one escalation level fires once for the active incident")
invisible(cops_rule_cleanup(policy_rule$rule_id, con))
invisible(cops_rule_cleanup(escalation_rule$rule_id, con))
cat("OK\n")

cat("catalog coverage, choices, and validation warning: ")
coverage <- cops_service_catalog_coverage(rule,
  list(nodes = list(node01 = catalog_nodes$node01, node02 = catalog_nodes$node02)), con)
expect_equal(coverage$observed_count, 2L, "historical catalog contributes expected coverage")
expect_equal(coverage$scope_count, 2L, "coverage reports scoped-node denominator")
choices <- cops_service_catalog_choices(rule,
  list(nodes = list(node01 = catalog_nodes$node01, node02 = catalog_nodes$node02)), con)
expect("slurmd.service" %in% unname(choices), "scope-ranked selector includes discovered service")
expect_equal(unname(choices)[1], "slurmd.service",
             "slurmd is pinned as the first recommended service target")
expect(grepl("Recommended", names(choices)[1], fixed = TRUE) &&
       grepl("Slurm compute daemon", names(choices)[1], fixed = TRUE) &&
       grepl("2 / 2 nodes", names(choices)[1], fixed = TRUE),
       "recommended slurmd choice includes identity and live scope coverage")
empty_scope_rule <- rule
empty_scope_rule$scope_type <- "node"
empty_scope_rule$scope_value <- "not-present"
empty_scope_choices <- cops_service_catalog_choices(empty_scope_rule,
  list(nodes = list(node01 = catalog_nodes$node01)), con)
expect_equal(unname(empty_scope_choices)[1], "slurmd.service",
             "slurmd remains selectable before scope discovery has coverage")
missing_rule <- rule
missing_rule$rule_id <- NULL
missing_rule$service_name <- "never-observed.service"
test_snapshot <- list(nodes = list(node01 = catalog_nodes$node01, node02 = catalog_nodes$node02), meta = list())
cops_cache_read <- function() test_snapshot
validation <- cops_rule_validate(missing_rule, con)
expect(is.character(validation) && grepl("Observed on 0 / 2 scoped nodes", validation, fixed = TRUE),
       "validation warns when service was never observed in scope")
cat("OK\n")

cat("watch plan ignores disabled rules and observed expectation narrows hosts: ")
for (r in rules_10) DBI::dbExecute(con,
  "UPDATE notification_rules SET enabled=0 WHERE rule_id=?", params = list(r$rule_id))
invisible(DBI::dbExecute(con,
  "UPDATE notification_rules SET enabled=0 WHERE condition_type='service_availability'"))
disabled_plan <- cops_service_watch_plan(test_snapshot, con)
expect_equal(length(disabled_plan$nodes), 0L,
             "disabled service rules require no active monitoring")
invisible(DBI::dbExecute(con, "UPDATE notification_rules SET enabled=1, service_expectation='observed' WHERE rule_id=?",
               params = list(rule$rule_id)))
plan <- cops_service_watch_plan(test_snapshot, con)
expect(setequal(names(plan$nodes), c("node01", "node02")),
       "observed expectation watches only cataloged hosts in scope")
fanout_calls <- 0L
fixture_collector <- function(hosts, command, fanout, connect_timeout, command_timeout) {
  fanout_calls <<- fanout_calls + 1L
  lines <- vapply(hosts, function(host) paste0(host,
    ": __COPS_SVC__\tslurmd.service\tloaded\tactive\trunning\tenabled\tsuccess"), "")
  list(status = 0L, stdout = paste(lines, collapse = "\n"), stderr = "")
}
monitor_snapshot <- cops_service_monitor_refresh(test_snapshot, con, base_time + 1550,
                                                  collector = fixture_collector)
expect_equal(fanout_calls, 1L, "all watched nodes/services use one bounded fanout call")
expect(file.exists(cops_service_status_path()), "watched service cache is published atomically")
expect_equal(monitor_snapshot$nodes$node01$slurmd.service$normalized_state, "RUNNING",
             "lightweight monitor publishes normalized structured service state")
cat("OK\n")

cat("old rules and new service exports remain compatible: ")
legacy <- cops_rule_default()
legacy$schema_version <- NULL
legacy$notification_mode <- NULL
legacy$condition_type <- NULL
legacy$metric <- "cpu_temp_max_c"
legacy$operator <- ">="
legacy$threshold <- "90"
legacy$enabled <- FALSE
legacy_import <- cops_rule_import(legacy, con, "service-test")
expect_equal(legacy_import$notification_mode, "legacy_digest",
             "legacy import retains historical aggregate semantics")
expect_equal(legacy_import$batch_window_seconds, 300L,
             "legacy import preserves five-minute aggregation")
exported <- cops_rule_export(rule$rule_id, con)
signature <- cops_rule_definition_signature(exported)
round_trip <- cops_rule_import(exported, con, "service-test")
expect_equal(cops_rule_definition_signature(round_trip), signature,
             "service rule export/import preserves its executable definition")
other_service <- exported
other_service$service_name <- "munge.service"
expect(cops_rule_definition_signature(other_service) != signature,
       "service-specific fields participate in definition identity")
cat("OK\n")

cat("disable/delete cleanup and grouped immediate aggregation: ")
invisible(DBI::dbExecute(con, "UPDATE notification_rules SET enabled=0 WHERE rule_id != ?",
               params = list(rule$rule_id)))
active_rule <- cops_rule_get(rule$rule_id, con)
active_rule$enabled <- FALSE
invisible(cops_rule_save(active_rule, con, "service-test"))
expect_equal(DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_state WHERE rule_id=?", params = list(rule$rule_id))$n[1],
  0L, "disabling a rule clears pending/active per-node state")

group_rule <- rule
group_rule$rule_id <- NULL
group_rule$enabled <- TRUE
group_rule$duration <- 0L
group_rule$notification_mode <- "trigger_recovery"
group_rule$repeat_interval <- 0L
group_rule$service_expectation <- "selected_scope"
group_rule <- cops_rule_save(group_rule, con, "service-test")
group_nodes <- setNames(lapply(sprintf("group%02d", 1:3), function(host) {
  make_node(host, services = "slurmd.service")
}), sprintf("group%02d", 1:3))
cops_service_catalog_ingest_snapshot(list(nodes = group_nodes), con, base_time + 1600)
group_states <- setNames(lapply(names(group_nodes), function(host) setNames("FAILED", "slurmd.service")),
                         names(group_nodes))
group_snapshot <- make_snapshot(group_states, base_time + 1600)
outbox_before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n[1]
cops_rules_evaluate(group_snapshot, con, now = base_time + 1600)
outbox_after <- DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n[1]
expect_equal(outbox_after - outbox_before, 1L,
             "three simultaneous node failures produce one grouped message")
cops_rules_flush_batches(con, group_rule$rule_id, force = TRUE, now = base_time + 1601)
expect_equal(DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n[1], outbox_after,
             "re-flushing is idempotent and outbox dedupe prevents duplicate send")
invisible(cops_rule_delete(group_rule$rule_id, con, "service-test"))
expect_equal(DBI::dbGetQuery(con,
  "SELECT count(*) n FROM notification_rule_state WHERE rule_id=?", params = list(group_rule$rule_id))$n[1],
  0L, "deleting a rule clears lifecycle state")
cat("OK\n")

cat("repeat flood cap and competing-worker claim: ")
old_cap <- COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour
COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <- 1L
cap_recipient <- "service-repeat-cap@example.edu"
first_repeat <- cops_notify_queue(cap_recipient, "rule_alert", "service repeat 1", "one",
  dedupe_key = "service-repeat-cap-1", con = con)
second_repeat <- cops_notify_queue(cap_recipient, "rule_alert", "service repeat 2", "two",
  dedupe_key = "service-repeat-cap-2", con = con)
cap_status <- DBI::dbGetQuery(con,
  "SELECT message_id, status FROM outbox WHERE message_id IN (?,?) ORDER BY created_at",
  params = list(first_repeat, second_repeat))
expect_equal(cap_status$status, c("PENDING", "SUPPRESSED"),
             "repeat notifications pass through the recipient flood cap")
COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <- old_cap

# Model two workers that selected the same due row before either claim.  The
# delivery UPDATE is the production compare-and-set guard: only one connection
# may move the message to SENDING.
race_recipient <- cops_notify_test_recipient()
race_id <- cops_notify_queue(race_recipient, "rule_alert", "claim race", "race",
  dedupe_key = "service-worker-claim-race", test_mode = TRUE, con = con)
race_con <- DBI::dbConnect(RSQLite::SQLite(), tmp_db)
first_claim <- DBI::dbExecute(con,
  "UPDATE outbox SET status='SENDING' WHERE message_id=? AND status IN ('PENDING','RETRY')",
  params = list(race_id))
second_claim <- DBI::dbExecute(race_con,
  "UPDATE outbox SET status='SENDING' WHERE message_id=? AND status IN ('PENDING','RETRY')",
  params = list(race_id))
DBI::dbDisconnect(race_con)
expect_equal(c(first_claim, second_claim), c(1L, 0L),
             "two competing workers can claim a queued notification only once")
cat("OK\n")

cat("browser sessions do not own production evaluation: ")
server_source <- paste(readLines("R/rule_server.R", warn = FALSE), collapse = "\n")
gate <- regexpr('if (identical(Sys.getenv("COPS_RULE_EVAL_IN_SHINY", "0"), "1"))',
                server_source, fixed = TRUE)[1]
evaluation <- regexpr("cops_rules_evaluate(data, con)", server_source, fixed = TRUE)[1]
expect(gate > 0L && evaluation > gate,
       "Shiny evaluation remains behind the explicit disabled-by-default development escape hatch")
worker_source <- paste(readLines("bin/cops-notify", warn = FALSE), collapse = "\n")
expect(grepl("cops-notify-evaluate.lock", worker_source, fixed = TRUE) &&
       (grepl("BEGIN IMMEDIATE", worker_source, fixed = TRUE) ||
        grepl("cops_db_begin_immediate", worker_source, fixed = TRUE)),
       "the background worker retains process and SQLite write serialization")
cat("OK\n")

cat("missing observations restart trigger and recovery persistence: ")
continuity <- rule
continuity$rule_id <- "CONTINUITY"
continuity$enabled <- 1L
continuity$duration <- 120L
continuity$recovery_duration <- 60L
continuity$notification_mode <- "trigger_recovery"
continuity$missing_data_policy <- "ignore"
observe_continuity <- function(state, seconds) {
  at <- base_time + 10000 + seconds
  snapshot <- make_snapshot(list(node01 = setNames(state, "slurmd.service")), at)
  cops_incident_evaluate_rule(continuity, snapshot, con, at)
  invisible(cops_rule_get_state(continuity$rule_id, "node01", con))
}
observe_continuity("FAILED", 0)
observe_continuity("UNKNOWN", 60)
expect_equal(observe_continuity("FAILED", 180)$lifecycle_state, "PENDING",
  "trigger persistence cannot include an unknown observation gap")
expect_equal(observe_continuity("FAILED", 300)$lifecycle_state, "FIRING",
  "a fresh continuous failure interval qualifies normally")
observe_continuity("RUNNING", 310)
observe_continuity("UNKNOWN", 340)
expect_equal(observe_continuity("RUNNING", 400)$lifecycle_state, "RECOVERING",
  "recovery persistence cannot include an unknown observation gap")
expect_equal(observe_continuity("RUNNING", 460)$lifecycle_state, "RESOLVED",
  "a fresh verified recovery interval resolves the incident")
cat("OK\n")

cat("service rule tests: OK\n")
