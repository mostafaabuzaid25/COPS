#!/usr/bin/env Rscript

# Request-correlated action-busy contract — server-side seam tests.
#
# Covers the session-scoped helpers extracted from server():
#   * cops_job_add(control_id) emits a cops:action-state "busy" message
#     bound to the journaled job id — the control stays busy until the job's
#     terminal transition.
#   * cops_job_update/cops_job_finish emit "busy" for nonterminal and the
#     raw terminal status for terminal transitions.
#   * Parent rollup emits the parent's action state on child transitions.
#   * Duplicate idempotency hits emit "already running" instead of
#     dispatching a second job.
#   * session$onFlushed drives cops:flush-ack with a monotonic seq.
#   * Missing/empty ids never throw and never send.
#
# The session is mocked; the journal is stubbed in-memory (journal-write
# failure semantics are already covered by the engine tests).

repo <- getwd()
tmp <- tempfile("cops-busy-state-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_BASE = repo,
           COPS_CACHE_DIR = file.path(tmp, "cache"))

suppressPackageStartupMessages(library(shiny))

source(file.path(repo, "R", "utils.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}

# --- Mock session -------------------------------------------------------------
session <- new.env(parent = emptyenv())
session$sent <- list()
session$sendCustomMessage <- function(type, message) {
  session$sent[[length(session$sent) + 1L]] <- list(type = type, message = message)
  invisible(NULL)
}
session$flush_callbacks <- list()
# The mock mirrors shiny's REAL signature — session$onFlushed defaults
# once = TRUE (fire once, then unregister).  A missing once = FALSE at the
# flush-ack registration site must therefore register once = TRUE here so
# the regression assertion below can catch it.
session$onFlushed <- function(callback, once = TRUE) {
  session$flush_callbacks <- c(session$flush_callbacks, list(list(
    fn = callback, once = once)))
  invisible(NULL)
}
sent_of <- function(type) {
  Filter(function(m) identical(m$type, type), session$sent)
}

# --- Stub journal -------------------------------------------------------------
journal <- new.env(parent = emptyenv())
journal$rows <- list()
cops_job_journal_write <- function(job) {
  journal$rows[[job$id]] <- job
  list(ok = TRUE)
}
cops_job_history <- function(limit = 500L) journal$rows
cops_job_active_find <- function(idempotency_key, jobs = NULL) {
  if (is.null(jobs)) jobs <- journal$rows
  for (j in jobs) {
    if (identical(j$idempotency_key, idempotency_key) &&
        !(j$status %in% c("done", "failed", "cancelled", "canceled",
                          "timeout", "interrupted", "completed")))
      return(j)
  }
  NULL
}
cops_job_parent_rollup <- function(parent_job_id, jobs = NULL) {
  kids <- Filter(function(j) identical(j$parent_job_id, parent_job_id),
                 if (is.null(jobs)) journal$rows else jobs)
  list(progress = 0.5, status = "running",
       done = length(kids), total = max(1L, length(kids)))
}

# --- Pull the real closures out of server() -----------------------------------
server_exprs <- parse(file.path(repo, "R", "app_server.R"))
is_named_assign <- function(expr, nms) {
  is.call(expr) && length(expr) == 3L && is.name(expr[[1L]]) &&
    identical(as.character(expr[[1L]]), "<-") && is.name(expr[[2L]]) &&
    as.character(expr[[2L]]) %in% nms
}
server_def <- Filter(function(expr) is_named_assign(expr, "server"), server_exprs)
expect_equal(length(server_def), 1L, "app_server.R must define one server function")
body <- as.list(server_def[[1]][[3]][[3]])[-1L]

# .cops_action_seq lives in session$userData (shared with module servers via
# cops_send_action_state in R/utils.R) — it is no longer a server() local.
wanted <- c(".cops_flush_seq",
            ".cops_action_terminal_states",
            "cops_action_state", "cops_action_state_for",
            "cops_job_next_id", "cops_job_add",
            "cops_job_update", "cops_job_finish")
defs <- Filter(function(expr) is_named_assign(expr, wanted), body)
expect_equal(length(defs), length(wanted),
             "server() must define every action-state/job helper")
for (d in defs) eval(d, envir = environment())

# The flush-ack registration is session$onFlushed(<cb>, once = FALSE) at
# the top of server() — evaluate the real statement with the mock session.
# The once = FALSE argument is REQUIRED, not optional: shiny's real
# default is once = TRUE, which fires the ack once after the first flush
# and then unregisters, leaking every later unclaimed pending control to
# the unconfirmed timer.  Other one-shot onFlushed registrations
# (once = TRUE or bare) exist in server() and must not match.
is_onflushed_reg <- function(expr) {
  is.call(expr) && length(expr) >= 2L &&
    is.call(expr[[1L]]) && identical(expr[[1L]][[1L]], quote(`$`)) &&
    identical(expr[[1L]][[2L]], quote(session)) &&
    identical(as.character(expr[[1L]][[3L]]), "onFlushed")
}
has_once_false <- function(expr) {
  nms <- names(expr)
  idx <- which(nms == "once")
  length(idx) == 1L && identical(expr[[idx]], FALSE)
}
flush_regs <- Filter(function(expr) is_onflushed_reg(expr) &&
                       has_once_false(expr), body)
expect_equal(length(flush_regs), 1L,
  "server() must register exactly one session$onFlushed(cb, once = FALSE)")
for (r in flush_regs) eval(r, envir = environment())
expect_equal(length(session$flush_callbacks), 1L,
             "mock session must capture the onFlushed registration")
expect_equal(session$flush_callbacks[[1]]$once, FALSE,
  "flush-ack must be recurring — shiny defaults once = TRUE, which unregisters after the first flush")

# Reactive state the closures need.
cops_session_jobs <- reactiveVal(list())
cops_job_counter  <- reactiveVal(0L)

# --- 1. control_id emits busy on add -------------------------------------------
j1 <- cops_job_add("power", "node1", "POWER ON", actor = "op",
                   control_id = "oob_power_on")
expect(nzchar(j1), "cops_job_add must return a job id")
msgs <- sent_of("cops:action-state")
expect_equal(length(msgs), 1L,
             "add with control_id must emit exactly one action-state")
m <- msgs[[1]]$message
expect_equal(m$id, "oob_power_on", "action-state must target the control id")
expect_equal(m$state, "busy", "add must claim the control as busy")
expect_equal(m$job_id, j1, "action-state must carry the journaled job id")
expect(m$seq >= 1L, "action-state seq must be positive")
expect_equal(isolate(cops_session_jobs())[[j1]]$control_id, "oob_power_on",
             "control_id must persist on the job record")

# --- 2. nonterminal update stays busy; terminal finish releases ----------------
session$sent <- list()
cops_job_update(j1, status = "running", progress = 0.3, message = "sending")
msgs <- sent_of("cops:action-state")
expect_equal(length(msgs), 1L, "nonterminal update must emit one message")
expect_equal(msgs[[1]]$message$state, "busy",
             "nonterminal status must report busy, never a release")
expect_equal(msgs[[1]]$message$message, "sending",
             "status message must reach the control caption")

session$sent <- list()
cops_job_finish(j1, "done", "power on complete")
msgs <- sent_of("cops:action-state")
expect_equal(length(msgs), 1L, "finish must emit one message")
expect_equal(msgs[[1]]$message$state, "done",
             "terminal finish must emit the raw terminal status")
expect_equal(msgs[[1]]$message$job_id, j1,
             "terminal message must still reference the job")

session$sent <- list()
cops_job_update(j1, status = "failed", message = "nope")
expect_equal(length(sent_of("cops:action-state")), 1L,
             "failed update emits the terminal status")
expect_equal(sent_of("cops:action-state")[[1]]$message$state, "failed",
             "failed must pass through as the terminal state")

# --- 3. no control_id -> no chatter --------------------------------------------
session$sent <- list()
j2 <- cops_job_add("collection", "node2", "REFRESH")
expect_equal(length(sent_of("cops:action-state")), 0L,
             "add without control_id must not emit action-state")
cops_job_update(j2, status = "running")
cops_job_finish(j2, "done")
expect_equal(length(sent_of("cops:action-state")), 0L,
             "jobs without control_id never emit action-state")

# --- 4. engine-style state names map to busy/terminal correctly ----------------
expect_equal(cops_action_state_for("completed"), "completed",
             "engine terminal 'completed' passes through")
expect_equal(cops_action_state_for("interrupted"), "interrupted",
             "engine terminal 'interrupted' passes through")
expect_equal(cops_action_state_for("rolled_back"), "rolled_back",
             "engine terminal 'rolled_back' passes through")
expect_equal(cops_action_state_for("running"), "busy",
             "nonterminal states collapse to busy")
expect_equal(cops_action_state_for("verifying"), "busy",
             "verifying is nonterminal")
expect_equal(cops_action_state_for(NULL), "busy",
             "missing status defaults to busy")

# --- 5. idempotent duplicate emits 'already running' -----------------------------
session$sent <- list()
j3 <- cops_job_add("power", "node3", "POWER OFF",
                   idempotency_key = "power.off:node3",
                   control_id = "oob_power_off")
expect_equal(length(sent_of("cops:action-state")), 1L,
             "first add emits busy")
session$sent <- list()
j3b <- cops_job_add("power", "node3", "POWER OFF",
                    idempotency_key = "power.off:node3",
                    control_id = "oob_power_off")
expect_equal(j3b, j3, "duplicate must return the existing job id")
msgs <- sent_of("cops:action-state")
expect_equal(length(msgs), 1L, "duplicate still acknowledges the control")
expect_equal(msgs[[1]]$message$message, "already running",
             "duplicate tells the control the job is already in flight")
expect_equal(msgs[[1]]$message$job_id, j3,
             "duplicate references the existing job id")

# --- 6. parent rollup emits the parent's action state --------------------------
session$sent <- list()
p1 <- cops_job_add("bulk", "fleet", "BULK OP", control_id = "bulk_btn")
session$sent <- list()
c1 <- cops_job_add("power", "node9", "POWER CYCLE",
                   parent_job_id = p1, control_id = "kid_btn")
session$sent <- list()
cops_job_update(c1, status = "running", progress = 0.5)
msgs <- sent_of("cops:action-state")
ids <- vapply(msgs, function(x) x$message$id, "")
expect("kid_btn" %in% ids, "child update must emit the child's action state")
expect("bulk_btn" %in% ids, "child update must emit the parent's rollup state")
expect_equal(msgs[ids == "bulk_btn"][[1]]$message$state, "busy",
             "parent rollup reports busy while children run")

# --- 7. monotonic seq across all emissions --------------------------------------
seqs <- vapply(sent_of("cops:action-state"), function(x) x$message$seq, 0)
expect(all(diff(c(0, seqs)) > 0) || length(seqs) <= 1L,
       "action-state seq must be strictly increasing")
session$sent <- list()
cops_action_state("btn_seq", "busy")
cops_action_state("btn_seq", "busy")
cops_action_state("btn_seq", "done")
seqs <- vapply(sent_of("cops:action-state"), function(x) x$message$seq, 0)
expect_equal(seqs, sort(seqs),
             "seq must increase in emission order")

# --- 8. missing/empty ids never throw -------------------------------------------
session$sent <- list()
cops_action_state("", "busy")
cops_action_state(NULL, "busy")
cops_action_state(NA_character_, "busy")
expect_equal(length(sent_of("cops:action-state")), 0L,
             "empty control ids must not send")
cops_job_update("job-that-does-not-exist", status = "done")
cops_job_finish("job-that-does-not-exist", "done")
expect_equal(length(sent_of("cops:action-state")), 0L,
             "unknown job ids must not send")

# sendCustomMessage failure must be swallowed — the journal stays
# authoritative; busy messaging is advisory.
session$sendCustomMessage <- function(type, message)
  stop("transport down")
res <- tryCatch(cops_action_state("btn_x", "busy"), error = function(e) e)
expect(!inherits(res, "error"),
       "action-state must never throw when the channel fails")
res <- tryCatch(
  cops_job_add("power", "node4", "POWER ON", control_id = "btn_fail"),
  error = function(e) e)
expect(!inherits(res, "error") && nzchar(res),
       "job add must succeed even if the busy message cannot be sent")
session$sendCustomMessage <- function(type, message) {
  session$sent[[length(session$sent) + 1L]] <- list(type = type, message = message)
  invisible(NULL)
}

# --- 9. flush-ack is recurring and monotonic -------------------------------------
cb <- session$flush_callbacks[[1]]$fn
session$sent <- list()
cb(); cb(); cb()
acks <- sent_of("cops:flush-ack")
expect_equal(length(acks), 3L,
             "every flush must emit one flush-ack")
ack_seqs <- vapply(acks, function(x) x$message$seq, 0)
expect_equal(ack_seqs, c(1, 2, 3),
             "flush-ack seq must increase monotonically per flush")

cat("busy-state contract tests: OK\n")
