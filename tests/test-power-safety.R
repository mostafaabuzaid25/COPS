#!/usr/bin/env Rscript

# Offline regression coverage for the power-action safety contract.
#
# This test deliberately evaluates only the power executor function from
# api_client.R and supplies inert dependencies.  It must never contact a BMC,
# scheduler, SSH host, mail transport, service, or repository configuration.

repo <- getwd()

expect <- function(ok, message) {
  if (!isTRUE(ok)) stop(message, call. = FALSE)
}

expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}

source(file.path(repo, "R", "utils.R"))

# The policy has a configured-head-node dependency in production.  Tests use
# ordinary compute fixtures only and keep this dependency inert.
cops_is_head_node <- function(node) FALSE
cops_source_max_age <- function(source) 120

source(file.path(repo, "R", "power_safety.R"))

# Evaluate only cops_ipmi_power(), rather than sourcing api_client.R (whose
# module initialization reads deployment configuration).  All executor-side
# dependencies below are explicit offline fakes.
api_expressions <- parse(file.path(repo, "R", "api_client.R"))
power_expression <- Filter(function(expr) {
  is.call(expr) && identical(as.character(expr[[1L]]), "<-") &&
    identical(as.character(expr[[2L]]), "cops_ipmi_power")
}, api_expressions)
expect_equal(length(power_expression), 1L,
             "api_client.R must define exactly one cops_ipmi_power executor")

exec_local_bash <- function(...) {
  stop("real command executor must never be used by the offline power test",
       call. = FALSE)
}
eval(power_expression[[1L]], envir = environment())

# cops_ipmi_power() also calls the pure output parser cops_ipmi_power_state()
# (defined in collect.R).  Evaluate the real parser the same way so the test
# keeps exercising production parsing without sourcing collect.R wholesale.
state_expression <- Filter(function(expr) {
  is.call(expr) && identical(as.character(expr[[1L]]), "<-") &&
    identical(as.character(expr[[2L]]), "cops_ipmi_power_state")
}, parse(file.path(repo, "R", "collect.R")))
expect_equal(length(state_expression), 1L,
             "collect.R must define exactly one cops_ipmi_power_state parser")
eval(state_expression[[1L]], envir = environment())

test_root <- tempfile("cops-power-safety-")
dir.create(test_root, recursive = TRUE, mode = "0700")
credential_fixture <- file.path(test_root, "credentials.fixture")
expect(file.create(credential_fixture), "temporary credential fixture is created")

COPS_POWER_COMMANDS <- c(on = "on", off = "off", reset = "reset", stat = "status")
COPS_CONFIG <- list(ssh_timeout = 1)
COPS_CLUSTERS_CFG <- list(ipmi = list(creds_file = credential_fixture))

cops_validate_node <- function(node) {
  if (!is.character(node) || length(node) != 1L || is.na(node) ||
      !grepl("^[A-Za-z0-9._-]+$", node)) return(NULL)
  node
}
cops_resolve_node <- function(name, nodes) {
  if (is.list(nodes) && name %in% names(nodes)) name else NULL
}
cops_is_authorized <- function(actor, capability) {
  identical(actor, "alice") && identical(capability, "bmc:power")
}
cops_auth_mode <- function() "NORMAL"
cops_resolve_bmc_ip <- function(node) "192.0.2.10"
cops_ipmi_cmd <- function(bmc_ip, creds_file, subcmd, node) {
  paste("OFFLINE_FIXTURE", bmc_ip, creds_file, subcmd, node)
}

time_machine_active <- FALSE
live_snapshot <- NULL
cops_cache_time_machine_active <- function() isTRUE(time_machine_active)
cops_cache_read_live <- function() live_snapshot

executor_calls <- 0L
fake_executor <- function(command, timeout) {
  executor_calls <<- executor_calls + 1L
  list(stdout = "Chassis Power Control: Down/Off", stderr = "", status = 0L)
}

now <- as.numeric(Sys.time())
iso_time <- function(epoch) {
  format(as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC"),
         "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

valid_node <- function(observed = now, jobs = 0, state = "DRAINED",
                       safe = TRUE, status = "ok", source_state = "collected") {
  list(
    hostname = "node01",
    jobs = list(),
    slurm = list(
      source_state = source_state,
      status = status,
      collected_at = iso_time(observed),
      active_jobs = jobs,
      safe_for_maintenance = safe,
      state = state,
      state_base = state,
      state_flags = list(state)
    ),
    sources = list(slurm = list(
      state = source_state,
      collected_at = iso_time(observed),
      data = list(state_raw = state, node_state = state)
    ))
  )
}

set_live_node <- function(node) {
  live_snapshot <<- list(nodes = list(node01 = node))
}

call_power <- function(expected_evidence_id = NULL) {
  cops_ipmi_power(
    "node01", "off", actor = "alice",
    expected_evidence_id = expected_evidence_id,
    executor = fake_executor
  )
}

expect_denied_without_execution <- function(result, reason, label) {
  expect(!isTRUE(result$ok), paste(label, "must be denied"))
  expect_equal(result$interlock_reason, reason,
               paste(label, "must expose the fail-closed reason"))
  expect_equal(executor_calls, 0L,
               paste(label, "must not reach the injected executor"))
}

# Historical Time Machine state cannot authorize a live power mutation.
set_live_node(valid_node())
time_machine_active <- TRUE
expect_denied_without_execution(call_power(), "time_machine_active", "historical state")
time_machine_active <- FALSE

# Missing and structurally malformed current evidence both fail closed.
live_snapshot <- NULL
expect_denied_without_execution(call_power(), "live_snapshot_missing", "missing live snapshot")
set_live_node(list(hostname = "node01", slurm = "malformed", sources = list()))
expect_denied_without_execution(call_power(), "scheduler_untrusted", "malformed scheduler evidence")

# Old scheduler evidence cannot be used even if its state otherwise looks safe.
set_live_node(valid_node(observed = now - 3600))
expect_denied_without_execution(call_power(), "scheduler_stale", "stale scheduler evidence")

# Zero jobs alone is insufficient: the scheduler must explicitly report a
# completed drain, never IDLE or an in-progress DRAINING state.
set_live_node(valid_node(jobs = 0, state = "IDLE"))
expect_denied_without_execution(call_power(), "not_drained", "zero jobs without drain")
set_live_node(valid_node(jobs = 0, state = "DRAINING"))
expect_denied_without_execution(call_power(), "not_drained", "in-progress drain")

# Any active job prevents execution.
active <- valid_node(jobs = 1)
active$jobs <- list(list(job_id = "123"))
set_live_node(active)
expect_denied_without_execution(call_power(), "jobs_not_zero", "active jobs")

# A confirmation is bound to the exact live evidence observed when staged.
set_live_node(valid_node())
current_evidence <- cops_power_live_decision("node01", now = now, max_age = 120)$evidence_id
expect(nzchar(current_evidence), "valid fixture produces an evidence identifier")
expect_denied_without_execution(call_power("pwr_not_the_current_evidence"),
                                "evidence_changed", "executor evidence mismatch")

# Only a fresh, explicitly drained, zero-job compute node can reach the
# injected executor, and it is invoked exactly once.
valid_result <- call_power(current_evidence)
expect(isTRUE(valid_result$ok), "valid fresh drained zero-job state is allowed")
expect_equal(executor_calls, 1L, "valid state invokes the injected executor exactly once")

# Confirmation tokens bind command, actor, target, evidence, and lifetime.
executor_calls <- 0L
set_live_node(valid_node())
confirmation <- cops_power_confirmation_create("node01", "off", actor = "alice", now = now)
expect(isTRUE(confirmation$allowed), "valid state can create a confirmation")
expect(grepl("^[a-f0-9]{64}$", confirmation$nonce),
       "confirmation uses a 256-bit random nonce")

confirmed <- cops_power_confirmation_validate(
  confirmation, current_node = "node01", actor = "alice", now = now + 10,
  max_age = 60)
expect(isTRUE(confirmed$allowed), "matching confirmation remains valid within its lifetime")
expect_equal(executor_calls, 0L, "validation alone never invokes the power executor")

wrong_actor <- cops_power_confirmation_validate(
  confirmation, current_node = "node01", actor = "mallory", now = now + 10)
expect_equal(wrong_actor$reason, "invalid_confirmation",
             "confirmation is bound to its authenticated actor")

wrong_target <- cops_power_confirmation_validate(
  confirmation, current_node = "node02", actor = "alice", now = now + 10)
expect_equal(wrong_target$reason, "target_changed",
             "confirmation is bound to its selected target")

expired <- cops_power_confirmation_validate(
  confirmation, current_node = "node01", actor = "alice", now = now + 61,
  max_age = 60)
expect_equal(expired$reason, "confirmation_expired",
             "expired confirmation is denied")

tampered <- confirmation
tampered$nonce <- paste0(substr(tampered$nonce, 1L, 63L), "z")
invalid_nonce <- cops_power_confirmation_validate(
  tampered, current_node = "node01", actor = "alice", now = now + 10)
expect_equal(invalid_nonce$reason, "invalid_confirmation",
             "malformed or tampered nonce is denied")

# Change a hashed field while preserving a fresh, otherwise-safe state.
changed <- valid_node(observed = now + 1)
set_live_node(changed)
changed_evidence <- cops_power_confirmation_validate(
  confirmation, current_node = "node01", actor = "alice", now = now + 10)
expect_equal(changed_evidence$reason, "evidence_changed",
             "confirmation is bound to the exact maintenance evidence")
expect_equal(executor_calls, 0L,
             "confirmation mismatch checks never invoke the executor")

# The Shiny route is the one-shot replay boundary.  It must consume the
# pending confirmation before calling do_power(), so a duplicate event sees
# no staged action even if execution is still in progress.
app_lines <- readLines(file.path(repo, "R/app_server.R"), warn = FALSE)
handler_line <- grep("observeEvent(input$confirm_action", app_lines, fixed = TRUE)
expect_equal(length(handler_line), 1L, "app has one power confirmation handler")
handler_end <- min(length(app_lines), handler_line + 30L)
handler_lines <- app_lines[handler_line:handler_end]
consume_line <- grep("pending_action(NULL)", handler_lines, fixed = TRUE)
execute_line <- grep("do_power(act)", handler_lines, fixed = TRUE)
expect(length(consume_line) >= 1L && length(execute_line) == 1L,
       "confirmation handler contains one-shot consumption and execution")
expect(min(consume_line) < execute_line,
       "confirmation must be consumed before power execution to reject replay")

unlink(test_root, recursive = TRUE, force = TRUE)
cat("power safety contract tests: OK\n")
