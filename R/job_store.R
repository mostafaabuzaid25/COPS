# R/job_store.R — persistent background-job journal.
#
# Session jobs (cops_session_jobs() in app_server.R) are mirrored into a
# JSONL journal under <cache_dir>/jobs.jsonl on every add/update/finish so
# the Jobs tab keeps a dated, cross-session history of long-running work
# (drains, power actions, fetches, agent updates).  The last journal line
# per job id wins on read; the file is compacted when it grows too large.

cops_job_journal_path <- function() {
  dir <- cops_or_dash(cops_site()$cache_dir, "")
  if (!nzchar(dir)) dir <- tempdir()
  file.path(dir, "jobs.jsonl")
}

# Bound on journal size: compact once past JOURNAL_MAX_LINES, keeping the
# newest JOURNAL_KEEP jobs.
COPS_JOBS_JOURNAL_MAX_LINES <- 4000L
COPS_JOBS_JOURNAL_KEEP      <- 500L

#' Serialize and append one job record.  Never fails the caller — a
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
  x <- gsub("(?i)X-COPS-Token\\s*[=:]\\s*\\S+", "X-COPS-Token: [REDACTED]",
            x, perl = TRUE)
  # PEM / private key blocks
  x <- gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----",
            "[REDACTED PRIVATE KEY]", x, perl = TRUE)
  x
}

cops_job_journal_write <- function(job) {
  tryCatch({
    path <- cops_job_journal_path()
    dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
    fmt <- function(x) {
      if (inherits(x, "POSIXt")) format(x, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
      else as.character(x %||% "")
    }
    rec <- list(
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
      progress = as.numeric(job$progress %||% 0),
      message = cops_job_sanitize(as.character(job$message %||% "")),
      exit_code = if (is.null(job$exit_code)) "" else as.character(job$exit_code),
      error_code = as.character(job$error_code %||% ""),
      log = cops_job_sanitize(as.character(job$log %||% "")),
      created_at = fmt(job$created_at %||% job$started_at %||% Sys.time()),
      started_at = fmt(job$started_at %||% Sys.time()),
      updated_at = fmt(job$updated_at %||% Sys.time()),
      finished_at = fmt(job$finished_at %||% ""))
    cat(jsonlite::toJSON(rec, auto_unbox = TRUE), "\n",
        file = path, append = TRUE)
    cops_jobs_journal_compact(path)
  }, error = function(e) NULL)
  invisible(TRUE)
}

#' Read the journal and return the newest record per id as a list ordered
#' newest-first.  Tolerates malformed lines (skipped).
cops_job_history <- function(limit = 500L) {
  path <- cops_job_journal_path()
  if (!file.exists(path)) return(list())
  lines <- tryCatch(readLines(path, warn = FALSE), error = function(e) character(0))
  if (!length(lines)) return(list())
  jobs <- new.env(parent = emptyenv())
  for (ln in lines) {
    if (!nzchar(trimws(ln))) next
    rec <- tryCatch(jsonlite::fromJSON(ln, simplifyVector = FALSE),
                    error = function(e) NULL)
    if (is.null(rec) || is.null(rec$id) || !nzchar(rec$id)) next
    jobs[[rec$id]] <- rec
  }
  out <- as.list(jobs)
  if (!length(out)) return(list())
  ord <- order(vapply(out, function(j) as.character(j$started_at %||% ""), ""),
               decreasing = TRUE)
  utils::head(out[ord], limit)
}

#' Job lifecycle states.  Terminal jobs release idempotency keys and busy
#' state; active jobs block duplicates.
COPS_JOB_ACTIVE_STATES   <- c("queued", "dispatched", "running", "verifying",
                              "pending")
COPS_JOB_TERMINAL_STATES <- c("done", "success", "failed", "cancelled",
                              "canceled", "timeout", "unconfirmed",
                              "rolled_back", "partial")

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

#' Reconstruct busy state after a browser refresh: given an idempotency
#' key, return the active backend job (or NULL).  This is the server-side
#' truth the UI binds buttons to — not the click response.
cops_job_busy_state <- function(idempotency_key) {
  cops_job_active_find(idempotency_key)
}


#' Compact the journal when it exceeds the line bound: keep the newest
#' COPS_JOBS_JOURNAL_KEEP records.  Best-effort; runs rarely.
cops_jobs_journal_compact <- function(path = cops_job_journal_path()) {
  info <- tryCatch(file.info(path), error = function(e) NULL)
  if (is.null(info) || is.na(info$size)) return(invisible(FALSE))
  # Cheap size pre-check before counting lines (~250 B/line typical).
  if (info$size < COPS_JOBS_JOURNAL_MAX_LINES * 200) return(invisible(FALSE))
  keep <- cops_job_history(COPS_JOBS_JOURNAL_KEEP)
  if (!length(keep)) return(invisible(FALSE))
  tmp <- paste0(path, ".tmp")
  tryCatch({
    con <- file(tmp, open = "w")
    on.exit(close(con))
    for (rec in rev(keep))  # chronological order on disk
      cat(jsonlite::toJSON(rec, auto_unbox = TRUE), "\n", file = con)
    file.rename(tmp, path)
  }, error = function(e) { tryCatch(unlink(tmp), error = function(e2) NULL) })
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
