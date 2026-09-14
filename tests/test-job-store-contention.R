#!/usr/bin/env Rscript

# Job-store concurrency stress test.
#
# Forks parallel readers/writers against the SQLite job store and asserts:
#   * zero "database is locked" warnings across every worker
#   * zero lost job events (every written job is readable afterwards)
#   * zero duplicate terminal transitions (one row per job, terminal once)
#
# This exercises the cops_sqlite_open() contract: journal_mode is migrated
# once (read back, not re-asserted), schema init runs once per process, and
# per-connection pragmas are the only per-request work.

repo <- getwd()
tmp <- tempfile("cops-jobs-contention-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_BASE = repo)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "job_store.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

# Create the store up front so workers race steady-state opens, not the
# first-ever schema write.
con <- cops_job_db()
expect(identical(tolower(as.character(DBI::dbGetQuery(
  con, "PRAGMA journal_mode")[[1]][1])), "wal"),
  "job store did not migrate to WAL")
DBI::dbDisconnect(con)

WRITERS <- 6L
READERS <- 2L
JOBS_PER_WRITER <- 15L

results <- parallel::mclapply(seq_len(WRITERS + READERS), function(w) {
  # Each child re-walks the init path: the process flag is cleared so
  # cops_sqlite_open() must read journal_mode back rather than trusting a
  # flag inherited across fork().
  rm(list = ls(.cops_sqlite_init), envir = .cops_sqlite_init)
  warns <- character(0)
  withCallingHandlers({
    if (w <= WRITERS) {
      for (i in seq_len(JOBS_PER_WRITER)) {
        jid <- sprintf("stress-w%02d-j%03d", w, i)
        now <- Sys.time()
        job <- list(id = jid, job_id = jid, type = "stress",
                    target = sprintf("node-%03d", i), command = "STRESS",
                    actor = "stress", status = "running", state = "running",
                    progress = 0, message = "started",
                    created_at = now, started_at = now, updated_at = now)
        cops_job_journal_write(job)
        job$progress <- 0.5; job$message <- "half"
        job$updated_at <- Sys.time()
        cops_job_journal_write(job)
        job$status <- "done"; job$state <- "done"; job$progress <- 1
        job$finished_at <- Sys.time(); job$updated_at <- Sys.time()
        cops_job_journal_write(job)
      }
    } else {
      # Pure reader: continuous listing while writers commit.
      for (i in seq_len(JOBS_PER_WRITER * 3)) cops_job_history(50L)
    }
    hist <- cops_job_history(WRITERS * JOBS_PER_WRITER + 10L)
    list(warns = warns, rows = length(hist))
  }, warning = function(wrn) {
    warns <<- c(warns, conditionMessage(wrn))
    invokeRestart("muffleWarning")
  })
}, mc.cores = WRITERS + READERS)

all_warns <- unlist(lapply(results, `[[`, "warns"))
locked <- grep("locked|database is locked|Couldn't set", all_warns,
               value = TRUE, ignore.case = TRUE)
expect(length(locked) == 0L,
       paste("database-locked warnings under concurrency:",
             paste(head(locked, 3), collapse = " | ")))

hist <- cops_job_history(WRITERS * JOBS_PER_WRITER + 10L)
ids <- vapply(hist, function(j) as.character(j$id %||% j$job_id), "")
expected_ids <- sprintf("stress-w%02d-j%03d",
                        rep(seq_len(WRITERS), each = JOBS_PER_WRITER),
                        rep(seq_len(JOBS_PER_WRITER), WRITERS))
missing <- setdiff(expected_ids, ids)
expect(length(missing) == 0L,
       paste("lost job events:", paste(head(missing, 5), collapse = ", ")))

dup <- table(ids)
expect(all(dup == 1L),
       paste("duplicate job rows:", paste(names(dup)[dup > 1], collapse = ", ")))

terminal <- vapply(hist, function(j)
  tolower(as.character(j$status %||% j$state %||% "")) %in%
    COPS_JOB_TERMINAL_STATES, logical(1))
expect(all(terminal[ids %in% expected_ids]),
       "jobs reached non-terminal state or terminal transition was lost")

cat("job-store contention tests: OK\n")
