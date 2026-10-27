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
# cops_ipmi_power() authorizes against COPS_PERMISSIONS$oob.power.* via
# cops_is_permitted() — both live in the canonical permission module.
source(file.path(repo, "R", "auth", "permissions.R"))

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

# The executor runs the chassis-power action through the node Target Agent
# (POST /api/v1/hardware/power) — never a management-side BMC transport.
# The HTTP/TLS/token surface is faked so the test stays fully offline.
agent_calls <- 0L
cops_agent_tls <- function() list(ca = NULL, cert = NULL, key = NULL)
cops_agent_url_for_host <- function(host, path) {
  paste0("https://agent-fixture.invalid", path)
}
cops_exporter_token <- function() "fixture-token"
cops_curl_get_json <- function(url, ...) {
  agent_calls <<- agent_calls + 1L
  list(ok = TRUE, output = list(
    source = "ipmi_inband",
    data = list(state = "off",
                raw = "Chassis Power is off"),
    provenance = "ipmi_inband"))
}
cops_curl_post_json <- function(url, token, body, ...) {
  agent_calls <<- agent_calls + 1L
  list(ok = TRUE, output = list(
    detail = "chassis power action accepted",
    data = list(action = "off", state = "off")))
}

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
# Authorization fixture for the OOB control plane: cops_ipmi_power() checks
# COPS_PERMISSIONS$oob.power.<cmd> through the real cops_is_permitted()
# (sourced from R/auth/permissions.R).  alice is the wildcard superuser;
# every other actor is denied — same fixture intent as the retired
# bmc:power capability stub it replaces.
cops_user_capabilities <- function(actor) {
  if (identical(actor, "alice")) "*" else character(0)
}
cops_auth_mode <- function() "NORMAL"
time_machine_active <- FALSE
live_snapshot <- NULL
cops_cache_time_machine_active <- function() isTRUE(time_machine_active)
cops_cache_read_live <- function() live_snapshot

# The OOB FreeIPMI boundary is faked: transport reports "configured" while
# the flag is up, and dispatch is recorded instead of reaching a real BMC.
oob_transport_up <- TRUE
oob_calls <- 0L
cops_oob_transport_available <- function(host) isTRUE(oob_transport_up)
cops_oob_power <- function(node, cmd, actor = "", ...) {
  oob_calls <<- oob_calls + 1L
  list(ok = TRUE, data = list(bmc = "192.0.2.10", state = cmd,
                              raw = sprintf("Chassis Power is %s", cmd)))
}

now <- as.numeric(Sys.time())
iso_time <- function(epoch) {
  format(as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC"),
         "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

valid_node <- function(observed = now, jobs = 0, state = "DRAINED",
                       safe = TRUE, status = "ok", source_state = "collected",
                       agent_reachable = TRUE) {
  list(
    hostname = "node01",
    jobs = list(),
    # The agent liveness gate: without a reachable agent there is no
    # in-band transport left, so power is honestly unavailable.
    ssh = if (agent_reachable)
      list(reachable = TRUE, status = "reachable") else
      list(reachable = FALSE, status = "unreachable"),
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
    expected_evidence_id = expected_evidence_id
  )
}

expect_denied_without_execution <- function(result, reason, label) {
  expect(!isTRUE(result$ok), paste(label, "must be denied"))
  expect_equal(result$interlock_reason, reason,
               paste(label, "must expose the fail-closed reason"))
  expect_equal(agent_calls, 0L,
               paste(label, "must not reach the agent HTTP layer"))
  expect_equal(oob_calls, 0L,
               paste(label, "must not reach the OOB dispatch boundary"))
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

# An unreachable agent no longer blocks power: the OOB FreeIPMI plane
# exists precisely because a powered-off or hung node cannot answer its
# agent.  With drained evidence the OOB dispatch still fires — and never
# touches the in-band agent HTTP layer.
set_live_node(valid_node(agent_reachable = FALSE))
offline_result <- call_power()
expect(isTRUE(offline_result$ok),
       "OOB power still dispatches while the agent is offline")
expect_equal(oob_calls, 1L, "OOB dispatch fires exactly once")
expect_equal(agent_calls, 0L,
             "offline agent path never touches agent HTTP")
oob_calls <- 0L

# Without a configured OOB transport (no verified BMC endpoint / bound
# credential / provider disabled) the same evidence fails closed.
oob_transport_up <- FALSE
expect_denied_without_execution(call_power(), "oob_not_configured",
                                "unconfigured OOB transport")
oob_transport_up <- TRUE

# A confirmation is bound to the exact live evidence observed when staged.
set_live_node(valid_node())
current_evidence <- cops_power_live_decision("node01", now = now, max_age = 120)$evidence_id
expect(nzchar(current_evidence), "valid fixture produces an evidence identifier")
expect_denied_without_execution(call_power("pwr_not_the_current_evidence"),
                                "evidence_changed", "executor evidence mismatch")

# Only a fresh, explicitly drained, zero-job compute node can reach the
# OOB dispatch boundary, and it is invoked exactly once — the retired
# in-band agent power path is never invoked.
valid_result <- call_power(current_evidence)
expect(isTRUE(valid_result$ok), "valid fresh drained zero-job state is allowed")
expect_equal(oob_calls, 1L,
             "valid state dispatches through the OOB boundary once")
expect_equal(agent_calls, 0L,
             "valid state never touches the agent power endpoint")
oob_calls <- 0L

# Confirmation tokens bind command, actor, target, evidence, and lifetime.
agent_calls <- 0L
set_live_node(valid_node())
confirmation <- cops_power_confirmation_create("node01", "off", actor = "alice", now = now)
expect(isTRUE(confirmation$allowed), "valid state can create a confirmation")
expect(grepl("^[a-f0-9]{64}$", confirmation$nonce),
       "confirmation uses a 256-bit random nonce")

confirmed <- cops_power_confirmation_validate(
  confirmation, current_node = "node01", actor = "alice", now = now + 10,
  max_age = 60)
expect(isTRUE(confirmed$allowed), "matching confirmation remains valid within its lifetime")
expect_equal(agent_calls, 0L, "validation alone never invokes the agent HTTP layer")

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
expect_equal(agent_calls, 0L,
             "confirmation mismatch checks never invoke the agent HTTP layer")

# The Shiny route is the one-shot replay boundary.  It must consume the
# pending confirmation before calling do_power(), so a duplicate event sees
# no staged action even if execution is still in progress.
app_ast <- parse(file.path(repo, "R/app_server.R"), keep.source = FALSE)
handlers <- list()
find_confirmation <- function(expr) {
  if (missing(expr)) return(invisible(NULL))
  if (is.call(expr) && identical(expr[[1L]], as.name("observeEvent")) &&
      length(expr) >= 3L &&
      identical(expr[[2L]], quote(input$confirm_action))) {
    handlers[[length(handlers) + 1L]] <<- expr[[3L]]
  }
  if (is.call(expr) || is.expression(expr) || is.pairlist(expr)) {
    for (child in as.list(expr)) find_confirmation(child)
  }
}
find_confirmation(app_ast)
expect_equal(length(handlers), 1L, "app has one power confirmation handler")
# Check complete top-level statements, not a line window: nonce/capability
# checks may legitimately grow without changing this one-shot boundary.
statements <- as.list(handlers[[1L]])[-1L]
consume <- which(vapply(statements, identical, logical(1), quote(pending_action(NULL))))
execute <- which(vapply(statements, function(expr)
  grepl("do_power(act)", paste(deparse(expr), collapse = " "), fixed = TRUE), logical(1)))
expect(length(consume) == 1L && length(execute) == 1L,
       "confirmation handler contains one-shot consumption and execution")
expect(consume < execute,
       "confirmation must be consumed before power execution to reject replay")

# --- Dead-node recovery ----------------------------------------------------
# A stale but once-good report unlocks power only when it is self-confirming:
# DRAIN + a DOWN/NOT_RESPONDING-family state + zero jobs + safe — the node's
# scheduler is unreachable and the drained dead node cannot accept new work.
dead <- valid_node(observed = now - 6 * 86400, state = "DOWN+DRAIN+NOT_RESPONDING")
dead$slurm$state_base <- "DOWN"
dead$slurm$state_flags <- list("DOWN", "DRAIN", "NOT_RESPONDING")
dead$slurm$source_state <- "stale"
dead$sources$slurm$state <- "stale"
set_live_node(dead)
recovery_decision <- cops_power_live_decision("node01", now = now, max_age = 120)
expect_equal(recovery_decision$reason, "dead_node_recovery",
             "recovery path carries its own reason")
recovery_result <- call_power(recovery_decision$evidence_id)
expect(isTRUE(recovery_result$ok),
       "stale last-good dead-drained evidence unlocks recovery power")
expect_equal(oob_calls, 1L, "recovery power dispatches once through OOB")
expect_equal(agent_calls, 0L, "recovery never touches the agent HTTP layer")
oob_calls <- 0L

# Stale evidence for a node that still LOOKS alive stays locked: IDLE-like
# drained state without a dead token is not self-confirming.  Source state
# stays collected here so the freshness gate is the one that denies.
alive_stale <- valid_node(observed = now - 3600)
set_live_node(alive_stale)
expect_denied_without_execution(call_power(), "scheduler_stale",
                                "stale drained-but-alive node")

# A drained stale node WITH active jobs stays locked.
jobs_stale <- valid_node(observed = now - 3600, jobs = 2,
                         state = "DOWN+DRAIN+NOT_RESPONDING")
jobs_stale$slurm$state_base <- "DOWN"
jobs_stale$slurm$state_flags <- list("DOWN", "DRAIN", "NOT_RESPONDING")
jobs_stale$slurm$safe_for_maintenance <- FALSE
set_live_node(jobs_stale)
expect_denied_without_execution(call_power(), "scheduler_stale",
                                "stale dead node with jobs")

# A dead node that was never drained stays locked — DRAIN is the maintenance
# gate, the recovery path is not a drain bypass.
undrained_dead <- valid_node(observed = now - 3600,
                             state = "DOWN+NOT_RESPONDING", safe = FALSE)
undrained_dead$slurm$state_base <- "DOWN"
undrained_dead$slurm$state_flags <- list("DOWN", "NOT_RESPONDING")
set_live_node(undrained_dead)
expect_denied_without_execution(call_power(), "scheduler_stale",
                                "stale dead node never drained")

# Evidence beyond the recovery horizon stays locked even when self-confirming.
ancient <- valid_node(observed = now - 40 * 86400,
                      state = "DOWN+DRAIN+NOT_RESPONDING")
ancient$slurm$state_base <- "DOWN"
ancient$slurm$state_flags <- list("DOWN", "DRAIN", "NOT_RESPONDING")
set_live_node(ancient)
expect_denied_without_execution(call_power(), "scheduler_stale",
                                "dead-drained evidence beyond recovery horizon")

# A node that never collected at all stays locked — there is no last-good
# report to recover from.
never <- valid_node(observed = now - 3600, status = "failed",
                    source_state = "failed", state = "")
never$sources$slurm$state <- "failed"
set_live_node(never)
expect_denied_without_execution(call_power(), "scheduler_untrusted",
                                "never-collected scheduler evidence")

unlink(test_root, recursive = TRUE, force = TRUE)
cat("power safety contract tests: OK\n")
