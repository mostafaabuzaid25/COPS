# =============================================================================
# R/jobs/chunks.R — generic chunked fleet processing (P6)
# =============================================================================
#
# Chunking is NOT concurrency: chunk_size bounds how much work a job does
# between progress/lease/cancel checkpoints; per-type inflight caps bound
# how many workers run that job type; neither spawns unbounded remote
# fan-out.  All DB writes stay short — remote I/O happens between the
# per-chunk persist boundaries, never inside a transaction.

#' Split a vector into fixed-size chunks (list of index vectors when
#' `index = TRUE`, else list of sub-vectors).
cops_chunks <- function(items, chunk_size, index = FALSE) {
  n <- length(items)
  if (n == 0L) return(list())
  size <- max(1L, as.integer(chunk_size))
  starts <- seq(1L, n, by = size)
  lapply(starts, function(s) {
    idx <- s:min(n, s + size - 1L)
    if (index) idx else items[idx]
  })
}

#' Chunked-execution driver for engine handlers.
#'
#'   jc          job context (from cops_job_context)
#'   items       vector/list of work items — enumeration order MUST be
#'               stable across restarts (ORDER BY ...) for resume.
#'   fn          function(chunk_items, jc, state) -> per-item results;
#'               `state` is a mutable env carried across chunks (collect
#'               batch work there — e.g. CSV edits to commit once per
#'               chunk instead of per row).
#'   chunk_size  items per chunk (job-type default when NULL)
#'   on_chunk    optional function(jc, chunk_idx, chunk_results, state)
#'               invoked after fn — the batch-persist point.  Network
#'               I/O belongs in fn; DB writes belong here.
#'   stage       stage label for progress events ("RECONCILING", ...)
#'   resumable   when TRUE, jc$checkpoint$done_count skips the already-
#'               processed prefix of the (stably-ordered) item list.
#'
#' Returns list(done, total, failed, skipped, cancelled, state).
cops_run_chunked <- function(jc, items, fn, chunk_size = NULL,
                             on_chunk = NULL, stage = "RUNNING",
                             resumable = TRUE) {
  spec <- cops_job_type(jc$type)
  size <- max(1L, as.integer(chunk_size %||% spec$chunk_size %||% 25L))
  total <- length(items)
  chunks <- cops_chunks(items, size)
  done <- 0L; failed <- 0L; skipped <- 0L
  state <- new.env(parent = emptyenv())
  start_at <- 1L
  if (isTRUE(resumable) && !is.null(jc$checkpoint) &&
      !is.null(jc$checkpoint$done_count)) {
    start_at <- min(total + 1L,
                    as.integer(jc$checkpoint$done_count) + 1L)
    done <- as.integer(jc$checkpoint$done_count)
    skipped <- done
  }
  jc$progress(done = done, total = total, stage = stage,
              message = sprintf("%s %d/%d", stage, done, total),
              force = TRUE)
  # `pos` is the cursor into `items` — it must track chunk position, not
  # the resume-adjusted `done`, or a checkpointed restart reprocesses the
  # head of the list.
  pos <- 0L
  for (ci in seq_along(chunks)) {
    chunk <- chunks[[ci]]
    chunk_end <- pos + length(chunk)
    if (chunk_end < start_at) { pos <- chunk_end; next }
    # Partial-chunk resume: drop the already-processed prefix.
    if (pos < start_at) {
      drop <- min(length(chunk), start_at - 1L - pos)
      if (drop > 0L) chunk <- chunk[-seq_len(drop)]
    }
    if (jc$cancelled()) {
      jc$emit("cancelled", sprintf("cancelled at item %d/%d",
                                   pos, total), stage)
      return(list(done = pos, total = total, failed = failed,
                  skipped = skipped, cancelled = TRUE, state = state))
    }
    res <- tryCatch(fn(chunk, jc, state), error = function(e) e)
    if (inherits(res, "error")) {
      failed <- failed + length(chunk)
      jc$emit("warning", sprintf("chunk at %d failed: %s", pos + 1L,
              cops_job_sanitize(conditionMessage(res))), stage)
    } else {
      rc <- attr(res, "counts")
      failed <- failed + as.integer(rc$failed %||% 0L)
      if (!is.null(on_chunk))
        tryCatch(on_chunk(jc, ci, res, state), error = function(e)
          jc$emit("warning", sprintf("chunk %d persist: %s", ci,
                  cops_job_sanitize(conditionMessage(e))), stage))
    }
    pos <- chunk_end
    done <- pos
    jc$checkpoint_save(list(done_count = pos))
    jc$progress(done = pos, total = total, stage = stage,
                message = sprintf("%s %d/%d", stage, pos, total))
  }
  list(done = done, total = total, failed = failed, skipped = skipped,
       cancelled = FALSE, state = state)
}
