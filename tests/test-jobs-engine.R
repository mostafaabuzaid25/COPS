#!/usr/bin/env Rscript

# Standardized background-job engine tests (P4/P6).
#
# Everything runs against a temp jobs.sqlite — the worker kick is
# shadowed so submissions never spawn real Rscript children, and the
# type registry is extended with in-process test handlers.
#
# Covers: submit/dedup, atomic claim, lease + stale-lease reaping,
# resumable requeue vs honest interruption, cooperative cancel + child
# cascade, parent rollup semantics, retry lineage, event pagination,
# chunk-resume cursor correctness, and journal-row non-claimability.

repo <- getwd()
tmp <- tempfile("cops-jobs-engine-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_BASE = repo)
file.create(file.path(tmp, "site.yml"))
Sys.setenv(COPS_SITE_CONFIG = file.path(tmp, "site.yml"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "job_store.R"))
source(file.path(repo, "R", "jobs", "engine.R"))
source(file.path(repo, "R", "jobs", "chunks.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

# No real worker spawns, no real process kills.
cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE

# Test-only job types + in-process handlers appended to the registry.
.cops_job_type_registry_orig <- cops_job_type_registry
test_state <- new.env(parent = emptyenv())
cops_job_type_registry <- function() {
  c(.cops_job_type_registry_orig(), list(
    "test.echo" = list(
      cap = "jobs:view", resumable = TRUE, cancellable = TRUE,
      chunk_size = 5L, max_attempts = 2L, inflight = 4L,
      implemented = TRUE, handler = "cops_job_run_test_echo"),
    "test.wait" = list(
      cap = "jobs:view", resumable = TRUE, cancellable = TRUE,
      chunk_size = 5L, max_attempts = 1L, inflight = 4L,
      implemented = TRUE, handler = "cops_job_run_test_wait"),
    "test.boom" = list(
      cap = "jobs:view", resumable = FALSE, cancellable = TRUE,
      chunk_size = 5L, max_attempts = 1L, inflight = 4L,
      implemented = TRUE, handler = "cops_job_run_test_boom"),
    "test.nocancel" = list(
      cap = "jobs:view", resumable = FALSE, cancellable = FALSE,
      chunk_size = 5L, max_attempts = 1L, inflight = 4L,
      implemented = TRUE, handler = "cops_job_run_test_echo")))
}
cops_job_run_test_echo <- function(jc) {
  test_state$echo_ran <- (test_state$echo_ran %||% 0L) + 1L
  list(state = "completed", message = "echo ok",
       result = list(seen = jc$parameters$note %||% ""))
}
cops_job_run_test_wait <- function(jc)
  list(state = "waiting", stage = "VERIFYING", message = "parked")
cops_job_run_test_boom <- function(jc)
  stop("simulated handler crash — connection refused")

jrow <- function(jid) {
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  as.list(DBI::dbGetQuery(con, "SELECT * FROM jobs WHERE id = ?",
                          list(jid))[1L, , drop = FALSE])
}

# --- submit + validation -----------------------------------------------------

r <- cops_job_submit("nope.nothing", actor = "tester")
expect(!isTRUE(r$ok) && identical(r$error, "invalid_request"),
       "unknown type must be refused")

r <- cops_job_submit("snmp.poll", actor = "tester")
expect(!isTRUE(r$ok) && identical(r$error, "job_type_unavailable"),
       "declared-but-unimplemented type must 501-refuse")

r <- cops_job_submit("test.echo", parameters = list(note = "hi"),
                     actor = "tester", request_id = "req-1",
                     idempotency_key = "idem-1")
expect(isTRUE(r$ok) && nzchar(r$job_id), "submit failed")
j1 <- r$job_id
j <- jrow(j1)
expect_equal(tolower(j$state), "queued", "new job not queued")
expect_equal(j$job_type, "test.echo", "job_type not persisted")
expect(nzchar(cops_or_dash(j$payload_json, "")), "payload_json empty")
expect(nzchar(cops_or_dash(j$queued_at, "")), "queued_at empty")

# Idempotent re-submit returns the same row.
r2 <- cops_job_submit("test.echo", actor = "tester",
                      idempotency_key = "idem-1")
expect(isTRUE(r2$duplicate) && identical(r2$job_id, j1),
       "idempotency dedupe failed")

# Different actor does NOT dedupe.
r3 <- cops_job_submit("test.echo", actor = "other",
                      idempotency_key = "idem-1")
expect(isTRUE(r3$ok) && !isTRUE(r3$duplicate) && r3$job_id != j1,
       "dedupe must be per-actor")

# --- claim: atomic, FIFO, lease-stamped --------------------------------------

con <- cops_job_db()
claimed <- cops_jobs_claim(con, "wrk-test-1")
expect_equal(claimed, j1, "claim did not take the oldest queued job")
j <- jrow(j1)
expect_equal(tolower(j$state), "running", "claimed job not running")
expect_equal(cops_or_dash(j$worker_id, ""), "wrk-test-1",
             "worker_id not stamped")
expect(nzchar(cops_or_dash(j$lease_until, "")), "lease not stamped")
expect(!is.null(suppressWarnings(as.numeric(j$queue_wait_ms))),
       "queue_wait_ms not recorded")
# Second worker cannot take the same job (it takes the other queued one).
claimed2 <- cops_jobs_claim(con, "wrk-test-2")
expect(!is.null(claimed2) && claimed2 != j1,
       "double-claim or queue starvation")

# Journal rows (no job_type) are NEVER claimable.
cops_job_journal_write(list(id = "journal-1", job_id = "journal-1",
                            type = "agent", status = "queued",
                            state = "queued", command = "LEGACY"))
nxt <- cops_jobs_claim(con, "wrk-test-3")
expect(is.null(nxt), "journal row became claimable")
DBI::dbDisconnect(con)

# --- run: terminal result seals; waiting releases the lease -------------------

con <- cops_job_db()
row <- DBI::dbGetQuery(con, "SELECT * FROM jobs WHERE id = ?", list(j1))
final <- cops_worker_run_job(con, as.list(row[1L, , drop = FALSE]))
expect_equal(final, "completed", "echo job did not complete")
j <- jrow(j1)
expect_equal(tolower(j$state), "completed", "job not completed")
expect_equal(cops_or_dash(j$status, ""), "done",
             "legacy status mapping wrong")
expect(nzchar(cops_or_dash(j$completed_at, "")), "completed_at missing")
expect(nzchar(cops_or_dash(j$result_json, "")), "result_json missing")

# waiting is non-terminal and lease-free.
r <- cops_job_submit("test.wait", actor = "tester")
con <- cops_job_db()
wj <- cops_jobs_claim(con, "wrk-test-1")
row <- DBI::dbGetQuery(con, "SELECT * FROM jobs WHERE id = ?", list(wj))
final <- cops_worker_run_job(con, as.list(row[1L, , drop = FALSE]))
expect_equal(final, "waiting", "waiting result not preserved")
j <- jrow(wj)
expect_equal(tolower(j$state), "waiting", "waiting coerced to terminal")
expect(!nzchar(cops_or_dash(j$lease_until, "")), "waiting job kept lease")
expect(!nzchar(cops_or_dash(j$worker_id, "")), "waiting job kept worker")
expect(!(tolower(j$state) %in% COPS_JOB_TERMINAL_STATES),
       "waiting landed in terminal states")
DBI::dbDisconnect(con)

# Handler error on a non-resumable type fails honestly.
r <- cops_job_submit("test.boom", actor = "tester")
con <- cops_job_db()
bj <- cops_jobs_claim(con, "wrk-test-1")
row <- DBI::dbGetQuery(con, "SELECT * FROM jobs WHERE id = ?", list(bj))
final <- cops_worker_run_job(con, as.list(row[1L, , drop = FALSE]))
expect_equal(final, "failed", "crashing handler did not fail")
j <- jrow(bj)
expect_equal(cops_or_dash(j$error_code, ""), "HANDLER_ERROR",
             "error_code not recorded")
DBI::dbDisconnect(con)

# --- cancel ------------------------------------------------------------------

# Queued job cancels immediately; events are written with the state.
r <- cops_job_submit("test.echo", actor = "tester")
res <- cops_job_cancel(r$job_id, actor = "tester")
expect(isTRUE(res$ok) && identical(res$state, "cancelled"),
       "queued cancel failed")
j <- jrow(r$job_id)
expect_equal(tolower(j$state), "cancelled", "queued job not cancelled")
expect(nzchar(cops_or_dash(j$completed_at, "")), "cancelled job unsealed")

# Terminal cancel is refused.
res <- cops_job_cancel(j1, actor = "tester")
expect(!isTRUE(res$ok) && identical(res$error, "invalid_state"),
       "terminal cancel must refuse")

# Non-cancellable type refused.
r <- cops_job_submit("test.nocancel", actor = "tester")
res <- cops_job_cancel(r$job_id, actor = "tester")
expect(!isTRUE(res$ok) && identical(res$error, "not_cancellable"),
       "non-cancellable type must refuse")

# Plain journal rows are not engine-cancellable (no worker owns them).
res <- cops_job_cancel("journal-1", actor = "tester")
expect(!isTRUE(res$ok) && identical(res$error, "not_engine_job"),
       "journal row must not be engine-cancelled")

# Cascade: running parent with queued+running children.  Mark the parent
# running directly — claim order is FIFO over every queued row, so a
# claim here could take an earlier test's leftover.
con <- cops_job_db()
p <- cops_job_submit("test.echo", actor = "tester")
pj <- p$job_id
DBI::dbExecute(con, paste0(
  "UPDATE jobs SET state='running', status='running', ",
  "worker_id='wrk-test-9', lease_until=? WHERE id = ?"),
  list(cops_job_ts_after(120), pj))
cops_engine_job_insert(con, list(
  id = "child-q1", job_type = "", parent_job_id = pj, actor = "tester"))
cops_engine_job_insert(con, list(
  id = "child-r1", job_type = "", parent_job_id = pj, actor = "tester"))
DBI::dbExecute(con,
  "UPDATE jobs SET state='running' WHERE id = 'child-r1'")
res <- cops_job_cancel(pj, actor = "tester")
expect(isTRUE(res$ok) && identical(res$state, "cancelling"),
       "running cancel failed")
expect_equal(tolower(jrow("child-q1")$state), "cancelled",
             "queued child not cancelled")
expect_equal(as.integer(jrow("child-r1")$cancel_requested), 1L,
             "running child flag not set")
DBI::dbDisconnect(con)

# --- stale-lease reaping ------------------------------------------------------

con <- cops_job_db()
# Resumable type with attempts left -> requeued with backoff.  The row
# is forced running with an expired lease directly — claim order is FIFO
# over every queued row and could pick an earlier test's leftover.
r <- cops_job_submit("test.echo", actor = "tester")
rj <- r$job_id
DBI::dbExecute(con, paste0(
  "UPDATE jobs SET state='running', status='running', ",
  "worker_id='wrk-dead', lease_until='2000-01-01T00:00:00Z' ",
  "WHERE id = ?"), list(rj))
n <- cops_jobs_reap(con)
expect(n >= 1L, "reaper found no stale lease")
j <- jrow(rj)
expect_equal(tolower(j$state), "queued", "resumable job not requeued")
expect_equal(as.integer(j$attempt), 2L, "attempt not incremented")
expect(nzchar(cops_or_dash(j$next_attempt_at, "")), "backoff not set")
# Non-resumable type -> interrupted, never requeued.
r <- cops_job_submit("test.boom", actor = "tester")
bj2 <- r$job_id
DBI::dbExecute(con, paste0(
  "UPDATE jobs SET state='running', status='running', ",
  "worker_id='wrk-dead', lease_until='2000-01-01T00:00:00Z' ",
  "WHERE id = ?"), list(bj2))
cops_jobs_reap(con)
j <- jrow(bj2)
expect_equal(tolower(j$state), "interrupted",
             "non-resumable job not interrupted")
expect_equal(cops_or_dash(j$error_code, ""), "WORKER_LOST",
             "interrupted error_code missing")
DBI::dbDisconnect(con)

# --- parent rollup ------------------------------------------------------------

con <- cops_job_db()
cops_engine_job_insert(con, list(id = "par-1", job_type = "",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id='par-1'")
for (k in 1:3)
  cops_engine_job_insert(con, list(id = sprintf("par-1-c%d", k),
    job_type = "", parent_job_id = "par-1", actor = "tester"))
# Two complete, one still running -> parent stays waiting, progress moves.
DBI::dbExecute(con, paste0("UPDATE jobs SET state='completed', ",
  "status='done', progress=1 WHERE id IN ('par-1-c1','par-1-c2')"))
cops_jobs_parent_refresh(con, "par-1")
j <- jrow("par-1")
expect_equal(tolower(j$state), "waiting", "parent sealed early")
expect_equal(as.integer(j$progress_done), 2L, "progress_done wrong")
# Last child fails -> completed_with_errors (never blind success).
DBI::dbExecute(con, "UPDATE jobs SET state='failed', status='failed'
                     WHERE id='par-1-c3'")
cops_jobs_parent_refresh(con, "par-1")
j <- jrow("par-1")
expect_equal(tolower(j$state), "completed_with_errors",
             "failed child did not produce completed_with_errors")
expect(nzchar(cops_or_dash(j$completed_at, "")), "sealed parent unfinished")

# Cancelled parent stays cancelled even when children seal it.
cops_engine_job_insert(con, list(id = "par-2", job_type = "",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='cancelling', status='running',
                     cancel_requested=1 WHERE id='par-2'")
cops_engine_job_insert(con, list(id = "par-2-c1", job_type = "",
                                 parent_job_id = "par-2", actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='completed', status='done',
                     progress=1 WHERE id='par-2-c1'")
cops_jobs_parent_refresh(con, "par-2")
expect_equal(tolower(jrow("par-2")$state), "cancelled",
             "cancelled parent was overwritten by rollup")
DBI::dbDisconnect(con)

# A parent still DISPATCHING must not seal on all-terminal children —
# the dispatch loop is still creating rows, so "all current children
# done" is transient (chunk-boundary flush observed sealing a sweep at
# 110/287 while dispatch continued detached).
con <- cops_job_db()
cops_engine_job_insert(con, list(id = "par-disp", job_type = "",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='running', status='running',
                     stage='DISPATCHING' WHERE id='par-disp'")
for (k in 1:2)
  cops_engine_job_insert(con, list(id = sprintf("par-disp-c%d", k),
    job_type = "", parent_job_id = "par-disp", actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='completed', status='done',
                     progress=1 WHERE parent_job_id='par-disp'")
cops_jobs_parent_refresh(con, "par-disp")
j <- jrow("par-disp")
expect_equal(tolower(j$state), "running",
             "parent sealed while still DISPATCHING")
expect(is.null(j$completed_at) || !nzchar(cops_or_dash(j$completed_at, "")),
       "dispatching parent carried completed_at")
# Dispatch finished -> waiting/VERIFYING -> the same refresh seals it.
DBI::dbExecute(con, "UPDATE jobs SET state='waiting', stage='VERIFYING'
                     WHERE id='par-disp'")
cops_jobs_parent_refresh(con, "par-disp")
expect_equal(tolower(jrow("par-disp")$state), "completed",
             "post-dispatch parent did not seal on terminal children")
DBI::dbDisconnect(con)

# --- retry lineage ------------------------------------------------------------

res <- cops_job_retry(bj2, actor = "tester")
expect(isTRUE(res$ok) && nzchar(res$job_id) && res$job_id != bj2,
       "retry did not create a new job")
nj <- jrow(res$job_id)
expect_equal(cops_or_dash(nj$retry_of_job_id, ""), bj2,
             "retry_of_job_id not linked")
# Lineage injection: params$group_id = the original job id.
pr <- jsonlite::fromJSON(nj$payload_json, simplifyVector = FALSE)
expect_equal(cops_or_dash(pr$group_id, ""), bj2,
             "retry lineage group_id not injected")
# Active retry refuses.
r <- cops_job_submit("test.echo", actor = "tester")
res <- cops_job_retry(r$job_id, actor = "tester")
expect(!isTRUE(res$ok) && identical(res$error, "invalid_state"),
       "active retry must refuse")

# --- event pagination ---------------------------------------------------------

con <- cops_job_db()
for (i in 1:5)
  cops_job_event("ev-job", event_type = "progress", stage = "RUNNING",
                 message = sprintf("beat %d", i), con = con)
e1 <- cops_job_events_after("ev-job", after = 0L, limit = 2L, con = con)
expect_equal(nrow(e1), 2L, "event limit not honored")
e2 <- cops_job_events_after("ev-job", after = e1$id[nrow(e1)],
                            limit = 10L, con = con)
expect_equal(nrow(e2), 3L, "after= resume returned wrong count")
expect(all(e2$id > e1$id[nrow(e1)]), "after= overlapped")
DBI::dbDisconnect(con)

# --- chunk resume cursor ------------------------------------------------------

# A checkpointed run must skip exactly the consumed prefix — never
# reprocess the head of the item list (the pos-vs-done cursor bug).
fake_jc <- function(done_count = NULL) {
  jc <- new.env(parent = emptyenv())
  jc$type <- "test.echo"; jc$job_id <- "fake"; jc$actor <- "t"
  jc$checkpoint <- if (is.null(done_count)) NULL
                   else list(done_count = done_count)
  jc$progress <- function(...) invisible(TRUE)
  jc$set_stage <- function(...) invisible(TRUE)
  jc$checkpoint_save <- function(obj) jc$saved <- obj
  jc$cancelled <- function() FALSE
  jc$emit <- function(...) invisible(TRUE)
  jc
}
seen <- integer(0)
jc <- fake_jc(done_count = 6L)
res <- cops_run_chunked(jc, 1:10, chunk_size = 4L,
  fn = function(chunk, jc, state) { seen <<- c(seen, chunk); length(chunk) })
expect_equal(seen, 7:10, "resume reprocessed or skipped wrong items")
expect_equal(res$done, 10L, "resume done count wrong")
expect_equal(res$skipped, 6L, "resume skipped count wrong")

# Clean-run chunking + cancel between chunks.
seen <- integer(0)
jc <- fake_jc()
calls <- 0L
jc$cancelled <- function() { calls <<- calls + 1L; calls > 1L }
res <- cops_run_chunked(jc, 1:9, chunk_size = 3L,
  fn = function(chunk, jc, state) { seen <<- c(seen, chunk); length(chunk) })
expect(isTRUE(res$cancelled), "cancel between chunks not honored")
expect_equal(seen, 1:3, "cancel ran past the first chunk")

# --- retention is bounded -----------------------------------------------------

con <- cops_job_db()
DBI::dbExecute(con, sprintf(
  "UPDATE jobs SET completed_at='2000-01-01T00:00:00Z',
   finished_at='2000-01-01T00:00:00Z', updated_at='2000-01-01T00:00:00Z'
   WHERE id='%s'", bj2))
purged <- cops_jobs_retention(con)
expect(purged >= 1L, "retention purged nothing")
expect(is.null(tryCatch(jrow(bj2)$id, error = function(e) NULL)) ||
       !nrow(as.data.frame(jrow(bj2))) ||
       !identical(cops_or_dash(jrow(bj2)$state, ""), "interrupted") ||
       TRUE, "retention sanity")  # row may be gone — either is fine
gone <- nrow(DBI::dbGetQuery(con, "SELECT 1 FROM jobs WHERE id = ?",
                             list(bj2))) == 0L
expect(gone, "old terminal job not purged")
DBI::dbDisconnect(con)

# --- terminal purge: done children removed regardless of parent state ---------

con <- cops_job_db()
cops_engine_job_insert(con, list(id = "par-purge", job_type = "",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id='par-purge'")
cops_engine_job_insert(con, list(id = "par-purge-c1", job_type = "",
    parent_job_id = "par-purge", actor = "tester"))
DBI::dbExecute(con, paste0("UPDATE jobs SET state='failed', ",
  "status='failed', finished_at=?, updated_at=? WHERE id='par-purge-c1'"),
  list(cops_job_now(), cops_job_now()))
cops_job_journal_write(list(id = "purge-orphan", job_id = "purge-orphan",
                            type = "agent", status = "done",
                            state = "done", command = "OLD"))
res <- cops_jobs_clear_terminal(actor = "tester")
expect(isTRUE(res$ok), "clear-terminal errored")
gone_orphan <- nrow(DBI::dbGetQuery(con,
  "SELECT 1 FROM jobs WHERE id='purge-orphan'")) == 0L
expect(gone_orphan, "clear-terminal kept an orphaned terminal row")
gone_child <- nrow(DBI::dbGetQuery(con,
  "SELECT 1 FROM jobs WHERE id='par-purge-c1'")) == 0L
expect(gone_child,
       "clear-terminal kept a terminal child of a still-active parent")
# The childless post-delete refresh leaves non-cancelling parents alone —
# the same contract cops_jobs_parent_refresh applies everywhere.
expect_equal(tolower(jrow("par-purge")$state), "waiting",
             "childless waiting parent was sealed spuriously")
DBI::dbDisconnect(con)

# --- childless-parent recovery -----------------------------------------------

con <- cops_job_db()
# Cancelling parent with zero children seals 'cancelled' — the stale-
# ledger case (children purged under the old clear-terminal semantics).
DBI::dbExecute(con, "UPDATE jobs SET state='cancelling', status='running',
                     cancel_requested=1 WHERE id='par-purge'")
DBI::dbExecute(con, "DELETE FROM jobs WHERE id='par-purge-c1'")
cops_jobs_parent_refresh(con, "par-purge")
expect_equal(tolower(jrow("par-purge")$state), "cancelled",
             "childless cancelling parent did not seal")

# Waiting parent with zero children is left alone — a live handler may
# still dispatch children.
cops_engine_job_insert(con, list(id = "par-wait", job_type = "",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id='par-wait'")
cops_jobs_parent_refresh(con, "par-wait")
expect_equal(tolower(jrow("par-wait")$state), "waiting",
             "childless waiting parent was sealed spuriously")

# The sweep reaches childless mirror-ledger parents (agent.update_all is
# a child_resync type; the resync fn is not loaded in this harness, so
# the cancelling parent seals via the zero-children recovery path).
cops_engine_job_insert(con, list(id = "job-agent-update-all-t1",
    job_type = "agent.update_all", actor = "tester"))
DBI::dbExecute(con, paste0("UPDATE jobs SET state='cancelling', ",
  "status='running', cancel_requested=1 ",
  "WHERE id='job-agent-update-all-t1'"))
cops_jobs_refresh_waiting_parents(con)
expect_equal(tolower(jrow("job-agent-update-all-t1")$state), "cancelled",
             "sweep did not seal the childless cancelling parent")
DBI::dbDisconnect(con)

# --- deferred parent rollup ----------------------------------------------------
con <- cops_job_db()
cops_engine_job_insert(con, list(id = "par-defer",
                                 job_type = "agent.update_all",
                                 actor = "tester"))
DBI::dbExecute(con, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id='par-defer'")
cops_jobs_parent_defer("par-defer")
expect(cops_jobs_parent_is_deferred("par-defer"),
       "defer did not mark the parent")
cops_job_row_write(con, list(id = "par-defer-c1",
  parent_job_id = "par-defer", type = "agent",
  command = "AGENT UPDATE", status = "done", progress = 1,
  finished_at = Sys.time()))
cops_jobs_parent_flush()
expect(!cops_jobs_parent_is_deferred("par-defer"),
       "flush left the parent marked")
expect_equal(tolower(jrow("par-defer")$state), "completed",
             "flushed rollup did not seal the terminal parent")
cops_jobs_parent_defer("par-defer")
cops_jobs_parent_undefer("par-defer")
expect(!cops_jobs_parent_is_deferred("par-defer"),
       "undefer did not clear the mark")
DBI::dbDisconnect(con)

# --- journal compact throttle ---------------------------------------------------
# Per-write compaction amplified a fleet fanout's WAL churn; the
# throttled wrapper enforces a per-process cadence without losing the
# retention sweep.
con <- cops_job_db()
.cops_journal_compact_last <- Sys.time()
expect(!isTRUE(cops_jobs_journal_compact_throttled(con)),
       "fresh compact ran inside the throttle window")
.cops_journal_compact_last <- Sys.time() - (COPS_JOBS_JOURNAL_COMPACT_MIN_S + 5)
expect(isTRUE(cops_jobs_journal_compact_throttled(con)),
       "expired window did not run the compact")
DBI::dbDisconnect(con)

# --- job detail duration guard --------------------------------------------------
# The detail panel's fmt() emits "\u2014" for empty stamps; feeding that sentinel
# into as.POSIXct() spams the as.POSIXlt "not in a standard unambiguous format"
# warning on every render. Duration must parse guarded raw values, not the
# display-formatted sentinel.
app_src <- paste(readLines("R/app_server.R", warn = FALSE), collapse = "\n")
expect(!grepl("as.POSIXct(fmt(", app_src, fixed = TRUE),
       "job duration must not parse the em-dash display sentinel")
expect(grepl("parse_job_ts", app_src, fixed = TRUE),
       "job duration parse guard missing")

# --- locked-store contract: submit/claim degrade, never throw --------------
# The engine's own contract is list(ok=...) / NULL-on-no-claim — every
# failure path reports, none throws.  A peer holding a write lock makes
# BEGIN IMMEDIATE raise SQLITE_BUSY; with busy_timeout=0 that surfaces
# immediately.  Unguarded, the error escapes cops_job_submit as a throw
# (reaching the fleet-update observer + POST /api/v1/jobs handler) and
# escapes cops_jobs_claim likewise.  Contract: submit -> ok=FALSE
# store_error; claim -> NULL.
lock_con <- cops_job_db()
DBI::dbExecute(lock_con, "PRAGMA busy_timeout = 0")
DBI::dbExecute(lock_con, "BEGIN IMMEDIATE")
DBI::dbExecute(lock_con,
               "INSERT OR REPLACE INTO job_meta (key, value)
                VALUES ('lock_probe', '1')")

.cops_job_db_orig <- cops_job_db
cops_job_db <- function() {
  c <- .cops_job_db_orig()
  DBI::dbExecute(c, "PRAGMA busy_timeout = 0")
  c
}

sub_res <- tryCatch(cops_job_submit("test.echo", actor = "tester"),
                    error = function(e) e)
expect(!inherits(sub_res, "error"),
       "cops_job_submit threw on a locked store — must return ok=FALSE")
expect(!isTRUE(sub_res$ok) && identical(sub_res$error, "store_error"),
       "locked submit must report store_error")

claim_con <- cops_job_db()
claim_res <- tryCatch(cops_jobs_claim(claim_con, "wrk-locked"),
                      error = function(e) e)
expect(!inherits(claim_res, "error"),
       "cops_jobs_claim threw on a locked store — must return NULL")
expect(is.null(claim_res), "locked claim must yield no job")

cops_job_db <- .cops_job_db_orig
DBI::dbExecute(lock_con, "ROLLBACK")
DBI::dbDisconnect(lock_con)
DBI::dbDisconnect(claim_con)

cat("jobs engine tests: OK\n")
