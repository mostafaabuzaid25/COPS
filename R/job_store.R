# R/job_store.R — persistent background-job store (SQLite WAL).
#
# Session jobs (cops_session_jobs() in app_server.R) are mirrored into
# <cache_dir>/jobs.sqlite on every add/update/finish so the Jobs tab keeps
# a dated, cross-session history of long-running work (drains, power
# actions, fetches, agent updates).  Last write per job id wins.
#
# Concurrency: the Shiny process, the refresh daemon, and the API all
# journal jobs.  SQLite WAL + busy_timeout gives readers/writers in
# different processes a serialized, crash-safe store — the JSONL journal
# this replaces could interleave or lose lines under concurrent writers.
#
# Migration: a pre-existing jobs.jsonl is imported once on first open
# (job_meta.jsonl_imported flag) and renamed to jobs.jsonl.imported.

# ---------------------------------------------------------------------------
# Paths / connection
# ---------------------------------------------------------------------------

#' Legacy JSONL journal location — kept as the import source.
cops_job_journal_path <- function() {
  dir <- cops_or_dash(cops_site()$cache_dir, "")
  if (!nzchar(dir)) dir <- tempdir()
  file.path(dir, "jobs.jsonl")
}

cops_job_store_path <- function() {
  dir <- cops_or_dash(cops_site()$cache_dir, "")
  if (!nzchar(dir)) dir <- tempdir()
  file.path(dir, "jobs.sqlite")
}

cops_job_db <- function() {
  dir.create(dirname(cops_job_store_path()), recursive = TRUE,
             showWarnings = FALSE)
  # One-time WAL + schema init lives in cops_sqlite_open(); per-connection
  # pragmas are set there too.  Repeating journal_mode on every request
  # connection raced concurrent writers ("database is locked" warnings).
  cops_sqlite_open(cops_job_store_path(), init = cops_job_store_init)
}

cops_job_store_init <- function(con) {
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    job_id TEXT, parent_job_id TEXT, request_id TEXT,
    idempotency_key TEXT, type TEXT, target TEXT, command TEXT,
    actor TEXT, requested_by TEXT, status TEXT, state TEXT,
    progress REAL, message TEXT, exit_code TEXT, error_code TEXT,
    log TEXT, created_at TEXT, started_at TEXT, updated_at TEXT,
    finished_at TEXT)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_started
    ON jobs(started_at DESC)")
  # The Jobs default sort is (started_at, updated_at, id) all DESC —
  # the single-column started_at index left ties to a per-request
  # TEMP B-TREE over the whole table (measured ~9ms at 20k rows,
  # ~45ms at 100k).  The composite serves the keyset pages directly.
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_list_default
    ON jobs(started_at DESC, updated_at DESC, id DESC)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_idem
    ON jobs(idempotency_key, status)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_parent
    ON jobs(parent_job_id)")
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS job_meta (
    key TEXT PRIMARY KEY, value TEXT)")
  # Append-only per-job event stream — the backing store for progress
  # reporting (UI push + GET /api/v1/jobs/<id>/events).  One row per
  # stage/progress beat; consumers resume with `after=<id>` (monotonic
  # rowid) which is the SQL-side equivalent of Last-Event-ID.
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS job_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id TEXT NOT NULL,
    event_type TEXT,
    stage TEXT,
    message TEXT,
    payload_json TEXT,
    created_at TEXT)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_job_events_job
    ON job_events(job_id, id)")
  # Lease/backpressure columns for the standardized background-job engine —
  # additive on pre-existing jobs.sqlite files.
  jcols <- tryCatch(DBI::dbGetQuery(con, "PRAGMA table_info(jobs)")$name,
                    error = function(e) character(0))
  for (jc in c("job_type TEXT", "stage TEXT", "progress_done INTEGER",
               "progress_total INTEGER", "worker_id TEXT",
               "lease_until TEXT", "heartbeat_at TEXT",
               "completed_at TEXT", "asset_id TEXT",
               # P4 engine columns: queue time, owning worker pid, retry
               # counters, sanitized payload/result/checkpoint blobs,
               # cooperative cancel flag, retry lineage, delayed retry.
               "queued_at TEXT", "worker_pid INTEGER",
               "attempt INTEGER", "max_attempts INTEGER",
               "payload_json TEXT", "result_json TEXT",
               "checkpoint_json TEXT", "cancel_requested INTEGER",
               "retry_of_job_id TEXT", "next_attempt_at TEXT",
               "queue_wait_ms REAL", "exec_ms REAL")) {
    cname <- strsplit(jc, " ")[[1L]][1L]
    if (!(cname %in% jcols))
      DBI::dbExecute(con, sprintf("ALTER TABLE jobs ADD COLUMN %s", jc))
  }
  # Per-asset job reads (P7 node Jobs tab / GET /assets/<id>/jobs) — the
  # endpoint unions asset_id and target lookups; both need an index.
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_asset
    ON jobs(asset_id, started_at)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_target
    ON jobs(target, started_at)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_state_created
    ON jobs(state, created_at)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_type_created
    ON jobs(job_type, created_at)")
  # Claim scan: oldest eligible queued job first.
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_claim
    ON jobs(state, queued_at)")
  # Lease reaper: running rows whose lease expired.
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_lease
    ON jobs(state, lease_until)")
  # Idempotency dedup: one active job per (actor, type, key).
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_jobs_idem_active
    ON jobs(actor, job_type, idempotency_key, state)")
  # Worker registry — a live row = one running bin/cops-jobs-worker
  # process.  heartbeat_at freshness is the liveness signal for
  # backpressure kicks; lease_until bounds a dead worker's claim window.
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS job_workers (
    worker_id TEXT PRIMARY KEY,
    pid INTEGER, host TEXT, job_id TEXT,
    started_at TEXT, heartbeat_at TEXT, lease_until TEXT)")
  # Bounded timing metrics — worker-side queue/exec/chunk durations.
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS job_metrics (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id TEXT, metric TEXT, value REAL, created_at TEXT)")
  DBI::dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_job_metrics_job
    ON job_metrics(job_id, id)")
  cops_job_store_import_jsonl(con)
  invisible(TRUE)
}

# --- job events --------------------------------------------------------------

#' Append one event to a job's stream.  Never fails the caller — event
#' loss must not break the job itself.  `payload` is JSON-encoded after
#' cops_job_sanitize so streamed logs stay redaction-clean.
cops_job_event <- function(job_id, event_type = "progress", stage = "",
                           message = "", payload = NULL, con = NULL) {
  if (!nzchar(job_id %||% "")) return(invisible(FALSE))
  own <- is.null(con)
  if (own) {
    con <- tryCatch(cops_job_db(), error = function(e) NULL)
    if (is.null(con)) return(invisible(FALSE))
    on.exit(cops_registry_close(con))
  }
  pj <- if (!is.null(payload))
    cops_job_sanitize(as.character(
      jsonlite::toJSON(payload, auto_unbox = TRUE))) else ""
  tryCatch(DBI::dbExecute(con,
    "INSERT INTO job_events (job_id, event_type, stage, message,
                             payload_json, created_at)
     VALUES (?, ?, ?, ?, ?, ?)",
    list(job_id, event_type, stage,
         cops_job_sanitize(message %||% ""), pj,
         format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC"))),
    error = function(e) NULL)
  invisible(TRUE)
}

#' Fetch events after a monotonic id — the REST-side resume contract
#' (Last-Event-ID equivalent).  Returns a data.frame ordered by id.
cops_job_events_after <- function(job_id, after = 0L, limit = 200L,
                                  con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_job_db(); on.exit(cops_registry_close(con))
  }
  after <- suppressWarnings(as.integer(after %||% 0L)[1L])
  if (is.na(after) || after < 0L) after <- 0L
  DBI::dbGetQuery(con,
    "SELECT id, job_id, event_type, stage, message, payload_json,
            created_at
       FROM job_events WHERE job_id = ? AND id > ?
       ORDER BY id LIMIT ?",
    list(job_id, after, min(as.integer(limit), 1000L)))
}

#' One-time import of the legacy JSONL journal.  Idempotent: the meta flag
#' short-circuits re-import and INSERT OR REPLACE makes a replayed line a
#' no-op.  The file is renamed (never deleted) so operators can inspect it.
cops_job_store_import_jsonl <- function(con) {
  done <- DBI::dbGetQuery(con,
    "SELECT value FROM job_meta WHERE key = 'jsonl_imported'")
  if (nrow(done) && identical(done$value[1], "1")) return(invisible(FALSE))
  path <- cops_job_journal_path()
  lines <- if (file.exists(path))
    tryCatch(readLines(path, warn = FALSE), error = function(e) character(0))
    else character(0)
  recs <- lapply(lines, function(ln) {
    if (!nzchar(trimws(ln))) return(NULL)
    tryCatch(jsonlite::fromJSON(ln, simplifyVector = FALSE),
             error = function(e) NULL)
  })
  recs <- Filter(function(r)
    is.list(r) && nzchar(cops_or_dash(r$id, "")), recs)
  DBI::dbWithTransaction(con, {
    for (rec in recs) cops_job_row_write(con, rec)
    DBI::dbExecute(con,
      "INSERT OR REPLACE INTO job_meta (key, value)
       VALUES ('jsonl_imported', '1')")
  })
  if (file.exists(path)) {
    tryCatch(file.rename(path, paste0(path, ".imported")),
             error = function(e) NULL)
  }
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Write / read
# ---------------------------------------------------------------------------

#' Serialize and persist one job record.  Never fails the caller — a
#' read-only cache dir just means history is unavailable this run.
#' Redact secrets before any job text is persisted.  Applied centrally in
#' cops_job_journal_write so every producer is covered — UI redaction alone
#' is not sufficient.
cops_job_sanitize <- function(x) {
  if (is.null(x) || !nzchar(x %||% "")) return(x)
  x <- as.character(x)
  # key=value / "key": "value" / key: value credential fields
  x <- gsub(
    paste0("(?i)(password|passwd|pwd|token|api[_-]?key|repo[_-]?key|",
           "enrollment[_-]?key|enrollment[_-]?token|secret|private[_-]?key|",
           "session[_-]?token|cookie|bmc[_-]?(pass(word)?|cred)|",
           "client[_-]?secret)",
           "(\\s*[=:]\\s*|\\\\?\"\\s*:\\s*\\\\?\")[^\\s,;\\\\\"}]+"),
    "\\1\\2[REDACTED]", x, perl = TRUE)
  # Authorization headers and bearer tokens
  x <- gsub("(?i)(authorization\\s*[=:]\\s*)(basic|bearer)\\s+\\S+",
            "\\1\\2 [REDACTED]", x, perl = TRUE)
  x <- gsub("(?i)bearer\\s+[A-Za-z0-9._~+/-]{8,}", "Bearer [REDACTED]",
            x, perl = TRUE)
  # COPS token/key material shapes
  x <- gsub("\\brepo-[0-9a-f]{8,}\\b", "repo-[REDACTED]", x, perl = TRUE)
  x <- gsub("\\benr-[0-9a-f]{8,}\\b", "enr-[REDACTED]", x, perl = TRUE)
  x <- gsub("\\bbst-[0-9a-f]{8,}\\b", "bst-[REDACTED]", x, perl = TRUE)
  x <- gsub("(?i)X-COPS-Token\\s*[=:]\\s*\\S+", "X-COPS-Token: [REDACTED]",
            x, perl = TRUE)
  # PEM / private key blocks
  x <- gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----",
            "[REDACTED PRIVATE KEY]", x, perl = TRUE)
  x
}

cops_job_record <- function(job) {
  fmt <- function(x) {
    if (inherits(x, "POSIXt")) format(x, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
    else as.character(x %||% "")
  }
  list(
    id = as.character(job$id %||% job$job_id %||% ""),
    job_id = as.character(job$job_id %||% job$id %||% ""),
    parent_job_id = as.character(job$parent_job_id %||% ""),
    request_id = as.character(job$request_id %||% ""),
    idempotency_key = as.character(job$idempotency_key %||% ""),
    type = as.character(job$type %||% ""),
    target = as.character(job$target %||% ""),
    command = as.character(job$command %||% ""),
    actor = as.character(job$actor %||% job$requested_by %||% ""),
    requested_by = as.character(job$requested_by %||% job$actor %||% ""),
    status = as.character(job$status %||% ""),
    state = as.character(job$state %||% job$status %||% ""),
    stage = as.character(job$stage %||% ""),
    progress = as.numeric(job$progress %||% 0),
    message = cops_job_sanitize(as.character(job$message %||% "")),
    exit_code = if (is.null(job$exit_code)) "" else as.character(job$exit_code),
    error_code = as.character(job$error_code %||% ""),
    log = cops_job_sanitize(as.character(job$log %||% "")),
    created_at = fmt(job$created_at %||% job$started_at %||% Sys.time()),
    started_at = fmt(job$started_at %||% Sys.time()),
    updated_at = fmt(job$updated_at %||% Sys.time()),
    finished_at = fmt(job$finished_at %||% ""))
}

#' Upsert one normalized record on an open connection (transaction-safe —
#' callers may wrap multiple writes in dbWithTransaction).
cops_job_row_write <- function(con, rec) {
  rec <- cops_job_record(rec)
  if (!nzchar(rec$id)) return(invisible(FALSE))
  DBI::dbExecute(con,
    "INSERT OR REPLACE INTO jobs
       (id, job_id, parent_job_id, request_id, idempotency_key, type,
        target, command, actor, requested_by, status, state, stage,
        progress, message, exit_code, error_code, log, created_at,
        started_at, updated_at, finished_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    params = unname(rec))
  invisible(TRUE)
}

#' Journal a job record.  Returns a structured result —
#' `list(ok, retried, error)` — NEVER a bare success on failure:
#'   ok      TRUE only when the row actually landed
#'   retried number of SQLITE_BUSY retries the write needed
#'   error   diagnostic when ok is FALSE
#' Callers journaling operator-facing actions must check `ok`: a durable
#' failure means the operation is NOT journaled and must not be reported
#' as recorded.  `cops_job_journal_must_write()` is the gated variant for
#' safety-critical paths — it stops the operation instead of continuing
#' unjournaled.
cops_job_journal_write <- function(job) {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) {
    res <- list(ok = FALSE, retried = 0L,
                error = "jobs database unavailable")
    message(sprintf("[jobs] journal write FAILED for job %s: %s",
                    as.character(job$id %||% "?"), res$error))
    return(res)
  }
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  last_err <- NULL
  retried <- 0L
  for (attempt in 1:4) {
    res0 <- tryCatch(cops_job_row_write(con, job), error = function(e) e)
    if (!inherits(res0, "error")) {
      if (!isTRUE(res0)) {
        last_err <- "job row not written (empty record id)"
        break
      }
      cops_jobs_journal_compact_throttled(con)
      return(list(ok = TRUE, retried = retried, error = NULL))
    }
    last_err <- conditionMessage(res0)
    if (attempt == 4 ||
        !grepl("locked|busy", last_err, ignore.case = TRUE))
      break
    retried <- retried + 1L
    Sys.sleep(0.05 * attempt)
  }
  message(sprintf("[jobs] durable journal write FAILED for job %s: %s",
                  as.character(job$id %||% "?"), last_err))
  list(ok = FALSE, retried = retried, error = last_err)
}

#' Gated journal write for safety-critical operator jobs: a durable write
#' failure aborts the operation rather than letting it run unjournaled.
cops_job_journal_must_write <- function(job) {
  res <- cops_job_journal_write(job)
  if (!isTRUE(res$ok)) {
    stop(sprintf("job persistence failed — operation not journaled (%s)",
                 res$error %||% "unknown"), call. = FALSE)
  }
  invisible(res)
}

#' Read the store and return records as lists ordered newest-first.
cops_job_history <- function(limit = 500L) {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) return(list())
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  df <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM jobs ORDER BY started_at DESC, updated_at DESC LIMIT ?",
    params = list(as.integer(limit))), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(list())
  lapply(seq_len(nrow(df)), function(i) {
    rec <- as.list(df[i, , drop = FALSE])
    # Normalize NA -> "" so consumers' nzchar()/%||%"" checks keep working.
    rec <- lapply(rec, function(v) if (is.na(v)) "" else v)
    rec$progress <- as.numeric(rec$progress)
    rec
  })
}

#' Job lifecycle states.  Terminal jobs release idempotency keys and busy
#' state; active jobs block duplicates.  The engine vocabulary (queued/
#' running/waiting/cancelling/completed/completed_with_errors/failed/
#' cancelled/interrupted) is stored in `state`; `status` carries the
#' legacy spelling (done/partial/...) the existing UI renders.  Both
#' vocabularies are covered here so active/terminal tests work on either.
COPS_JOB_ACTIVE_STATES   <- c("queued", "dispatched", "running", "verifying",
                              "pending", "waiting", "cancelling",
                              "preflight", "accepted", "downloading",
                              "installing", "restarting",
                              "heartbeat_waiting")
COPS_JOB_TERMINAL_STATES <- c("done", "success", "failed", "cancelled",
                              "canceled", "timeout", "unconfirmed",
                              "rolled_back", "partial", "completed",
                              "completed_with_errors", "interrupted")

#' Map the engine's canonical state onto the legacy `status` spelling the
#' Jobs UI renders.  Unknown values pass through unchanged.
cops_job_engine_status <- function(state) {
  switch(tolower(as.character(state %||% "")),
    completed              = "done",
    completed_with_errors  = "partial",
    waiting                = "running",
    cancelling             = "running",
    tolower(as.character(state %||% "")))
}

cops_job_is_active <- function(job) {
  st <- tolower(as.character(job$status %||% job$state %||% ""))
  st %in% COPS_JOB_ACTIVE_STATES
}

#' Idempotency / operation lock: find the ACTIVE journal job matching an
#' idempotency key ("agent.update:A340:1.1.0.dev14").  A second click while
#' the operation is queued/running/verifying returns the existing job
#' instead of creating a duplicate; terminal keys are free to be reused.
cops_job_active_find <- function(idempotency_key, jobs = NULL) {
  key <- as.character(idempotency_key %||% "")
  if (!nzchar(key)) return(NULL)
  jobs <- jobs %||% cops_job_history(500L)
  for (j in jobs) {
    if (identical(as.character(j$idempotency_key %||% ""), key) &&
        cops_job_is_active(j)) return(j)
  }
  NULL
}

#' Direct children of a parent job (bulk/fleet operations).
cops_jobs_children <- function(parent_job_id, jobs = NULL) {
  pid <- as.character(parent_job_id %||% "")
  if (!nzchar(pid)) return(list())
  jobs <- jobs %||% cops_job_history(500L)
  Filter(function(j) identical(as.character(j$parent_job_id %||% ""), pid),
         jobs)
}

#' Derive a parent's progress/state rollup from its children.  Returns a
#' list(done, total, progress, status) — the parent's own status is only a
#' fallback when it has no children.
cops_job_parent_rollup <- function(parent_job_id, jobs = NULL) {
  kids <- cops_jobs_children(parent_job_id, jobs)
  if (!length(kids))
    return(list(done = 0L, total = 0L, progress = 0, status = "queued"))
  states <- tolower(vapply(kids, function(k)
    as.character(k$status %||% k$state %||% ""), ""))
  done <- sum(states %in% COPS_JOB_TERMINAL_STATES)
  # Any non-success terminal child fails the parent — cancelled/timeout/
  # unconfirmed children must never let a parent report DONE.
  failed <- sum(states %in%
    c("failed", "timeout", "cancelled", "canceled", "unconfirmed",
      "rolled_back"))
  total <- length(kids)
  progress <- mean(vapply(kids, function(k)
    as.numeric(k$progress %||% 0), numeric(1)))
  status <- if (done == total)
    (if (failed == total) "failed" else if (failed) "partial" else "done")
    else if (any(states %in% c("running", "dispatched", "verifying"))) "running"
    else "queued"
  list(done = done, total = total, failed = failed,
       progress = progress, status = status)
}

#' Any ACTIVE journal job for a type+target pair — used to reconstruct
#' button busy state after a browser/session refresh when the exact
#' idempotency key is not known.
cops_job_active_for <- function(type, target, jobs = NULL) {
  jobs <- jobs %||% cops_job_history(500L)
  for (j in jobs) {
    if (identical(tolower(as.character(j$type %||% "")), tolower(type)) &&
        identical(as.character(j$target %||% ""), as.character(target)) &&
        cops_job_is_active(j)) return(j)
  }
  NULL
}


COPS_JOBS_JOURNAL_KEEP      <- 500L
COPS_JOBS_JOURNAL_MAX_AGE_DAYS <- 30L

#' SQL predicate selecting terminal jobs rows — regardless of parent
#' state.  Terminal children of a live parent used to be exempted as
#' rollup input, but that stranded "clear finished" on any stuck or
#' long-lived parent.  A genuinely live parent always retains at least
#' one non-terminal child (parent_refresh seals when done == total),
#' so the rollup still has input; parents left childless get a
#' post-delete cops_jobs_parent_refresh pass, which resyncs mirror
#' ledgers or seals cancelling parents per the recover_children
#' contract.  Returns a WHERE fragment over alias `j`.
cops_jobs_purgeable_where <- function(terminal_csv, alias = "j") {
  sprintf("lower(COALESCE(%s.state,%s.status)) IN (%s)",
          alias, alias, terminal_csv)
}

#' Refresh every distinct parent that lost rows to a purge — parents
#' driven childless get recover_children (mirror resync or cancel seal);
#' parents with surviving children just recompute their rollup early.
cops_jobs_refresh_parents <- function(con, parent_ids) {
  pids <- unique(parent_ids[nzchar(parent_ids %||% "")])
  if (!length(pids) ||
      !exists("cops_jobs_parent_refresh", mode = "function"))
    return(invisible(FALSE))
  for (pid in pids)
    tryCatch(cops_jobs_parent_refresh(con, pid), error = function(e) NULL)
  invisible(TRUE)
}

cops_jobs_journal_compact <- function(con) {
  if (is.null(con) || !inherits(con, "SQLiteConnection"))
    return(invisible(FALSE))
  terminal <- paste0("'", COPS_JOB_TERMINAL_STATES, "'", collapse = ",")
  purg <- cops_jobs_purgeable_where(terminal)
  victims <- tryCatch(DBI::dbGetQuery(con, sprintf(
    "SELECT j.id, j.parent_job_id FROM jobs j WHERE %s
       ORDER BY j.started_at DESC LIMIT -1 OFFSET %d",
    purg, COPS_JOBS_JOURNAL_KEEP)), error = function(e) NULL)
  if (!is.null(victims) && nrow(victims)) {
    tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM jobs WHERE id IN (%s)",
      paste(DBI::dbQuoteString(con, victims$id), collapse = ","))),
      error = function(e) NULL)
    cops_jobs_refresh_parents(con, victims$parent_job_id)
  }
  # Terminal rows also expire by age — count-based trimming alone leaves
  # stale records forever when job volume stays below KEEP for weeks.
  # datetime() normalizes the stored ISO-8601 "T...Z" stamps for a correct
  # comparison; a terminal row's retention clock starts at finish.
  victims <- tryCatch(DBI::dbGetQuery(con, sprintf(
    "SELECT j.id, j.parent_job_id FROM jobs j WHERE %s
       AND datetime(COALESCE(j.finished_at, j.updated_at, j.created_at))
           < datetime('now', ?)", purg),
    params = list(sprintf("-%d days", COPS_JOBS_JOURNAL_MAX_AGE_DAYS))),
    error = function(e) NULL)
  if (!is.null(victims) && nrow(victims)) {
    tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM jobs WHERE id IN (%s)",
      paste(DBI::dbQuoteString(con, victims$id), collapse = ","))),
      error = function(e) NULL)
    cops_jobs_refresh_parents(con, victims$parent_job_id)
  }
  # Drop child rows orphaned by the deletions above — job_id links carry
  # no foreign key, so children of expired parents would leak otherwise.
  for (tbl in c("job_events", "job_metrics", "job_workers")) {
    tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM %s WHERE job_id NOT IN
         (SELECT job_id FROM jobs UNION SELECT id FROM jobs)", tbl)),
      error = function(e) NULL)
  }
  invisible(TRUE)
}

# Journal hygiene is housekeeping, never correctness — a fleet fanout
# fires thousands of journal writes back-to-back, and five DELETE scans
# per write amplified the WAL churn readers contend with.  One compact
# per process per minute keeps retention intact without the write
# amplification.
.cops_journal_compact_last <- NULL
COPS_JOBS_JOURNAL_COMPACT_MIN_S <- 60

cops_jobs_journal_compact_throttled <- function(con) {
  last <- .cops_journal_compact_last
  if (!is.null(last) &&
      as.numeric(difftime(Sys.time(), last, units = "secs")) <
        COPS_JOBS_JOURNAL_COMPACT_MIN_S) {
    return(invisible(FALSE))
  }
  .cops_journal_compact_last <<- Sys.time()
  tryCatch(cops_jobs_journal_compact(con), error = function(e) NULL)
  invisible(TRUE)
}

#' ONE shared idempotency-key format: "<domain>.<action>:<target>[:<qualifier>]".
#' Every async action site must use this helper so duplicate-click dedupe is
#' consistent across power, slurm, updates, retire/recommission, and bulk ops.
cops_job_idem_key <- function(action, target = "global", qualifier = NULL) {
  key <- paste0(action, ":", tolower(as.character(target)))
  if (!is.null(qualifier) && nzchar(as.character(qualifier)))
    key <- paste0(key, ":", as.character(qualifier))
  key
}

#' Single journal job by id/job_id — the paginated Jobs table's lazy
#' detail lookup.  Returns the normalized record (same shape as
#' cops_job_history rows) or NULL.
cops_job_get <- function(job_id) {
  jid <- as.character(job_id %||% "")[1L]
  if (!nzchar(jid)) return(NULL)
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) return(NULL)
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  df <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM jobs WHERE job_id = ? OR id = ? LIMIT 1",
    params = list(jid, jid)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(NULL)
  rec <- as.list(df[1, , drop = FALSE])
  rec <- lapply(rec, function(v) if (is.na(v)) "" else v)
  rec$progress <- as.numeric(rec$progress)
  rec
}

#' Direct children of a parent job — indexed query on parent_job_id
#' instead of scanning the 500-row history window the old UI held.
#' Bounded: a fleet-wide fan-out can have thousands of children; the
#' detail panel shows the newest `limit`.
cops_jobs_children_db <- function(parent_job_id, limit = 250L) {
  pid <- as.character(parent_job_id %||% "")[1L]
  if (!nzchar(pid)) return(list())
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) return(list())
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  df <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM jobs WHERE parent_job_id = ?
     ORDER BY started_at DESC, updated_at DESC LIMIT ?",
    params = list(pid, as.integer(limit))), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(list())
  lapply(seq_len(nrow(df)), function(i) {
    rec <- as.list(df[i, , drop = FALSE])
    rec <- lapply(rec, function(v) if (is.na(v)) "" else v)
    rec$progress <- as.numeric(rec$progress)
    rec
  })
}

#' Jobs KPI aggregates — GROUP BY counts + a bounded completed-today
#' count, so the Jobs header never needs the history rows themselves.
cops_job_status_counts <- function() {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con))
    return(list(Active = 0L, Failed = 0L, `Completed Today` = 0L,
                Queued = 0L, total = 0L))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  grp <- tryCatch(DBI::dbGetQuery(con,
    "SELECT lower(COALESCE(status,'')) s, COUNT(*) n FROM jobs
     GROUP BY s"), error = function(e) NULL)
  today <- format(Sys.Date(), "%Y-%m-%d")
  done_today <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COUNT(*) n FROM jobs WHERE lower(COALESCE(status,'')) = 'done'
      AND (COALESCE(finished_at,'') LIKE ? OR COALESCE(updated_at,'') LIKE ?)",
    params = list(paste0(today, "%"), paste0(today, "%")))$n[1L],
    error = function(e) 0L)
  n_by <- function(states) {
    if (is.null(grp) || !nrow(grp)) return(0L)
    sum(grp$n[grp$s %in% states])
  }
  list(
    Active = n_by(tolower(COPS_JOB_ACTIVE_STATES)),
    Failed = n_by("failed"),
    `Completed Today` = as.integer(done_today %||% 0L),
    Queued = n_by("queued"),
    total = if (is.null(grp)) 0L else sum(grp$n))
}

#' Distinct job types for the Jobs filter select — one index scan, not a
#' full-history load.
cops_job_types <- function() {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) return(character(0))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  df <- tryCatch(DBI::dbGetQuery(con,
    "SELECT DISTINCT COALESCE(job_type, type, 'job') t FROM jobs
     WHERE COALESCE(job_type, type, '') != '' ORDER BY t"),
    error = function(e) NULL)
  if (is.null(df)) character(0) else as.character(df$t)
}
