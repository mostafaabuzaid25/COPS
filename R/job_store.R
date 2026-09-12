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
cops_job_journal_write <- function(job) {
  tryCatch({
    path <- cops_job_journal_path()
    dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
    fmt <- function(x) {
      if (inherits(x, "POSIXt")) format(x, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
      else as.character(x %||% "")
    }
    rec <- list(
      id = as.character(job$id %||% ""),
      type = as.character(job$type %||% ""),
      target = as.character(job$target %||% ""),
      command = as.character(job$command %||% ""),
      actor = as.character(job$actor %||% ""),
      status = as.character(job$status %||% ""),
      progress = as.numeric(job$progress %||% 0),
      message = as.character(job$message %||% ""),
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
