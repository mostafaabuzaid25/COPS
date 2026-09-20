# =============================================================================
# R/jobs/stream_server.R — in-app job event push over the Shiny WS channel
# =============================================================================
#
# Spec §39 option A: the authenticated Shiny websocket already carries the
# session's identity, so job-event push rides it — no token in a URL, no
# EventSource header problem.  The browser subscribes with a job_id +
# last-seen event id; a per-session observer polls job_events on a bounded
# interval (only while a subscription is open — never a per-browser busy
# loop, spec §37) and pushes deltas as `cops-job-event` custom messages.
# When the job reaches a terminal state a final `terminal` message seals
# the subscription and the observer stops itself.
#
# The REST contract stays the fallback: GET /api/v1/jobs/<id>/events?after=
# (and the SSE-framed /events/stream delta) returns the same event shape.

#' Register a streaming subscription for `job_id` on this session.
#' Returns TRUE when the subscription was installed.
cops_job_stream_subscribe <- function(session, job_id, last_id = 0L,
                                      poll_ms = 1500L) {
  job_id <- as.character(job_id %||% "")[1L]
  if (!nzchar(job_id)) return(invisible(FALSE))
  last_id <- suppressWarnings(as.integer(last_id %||% 0L)[1L])
  if (is.na(last_id) || last_id < 0L) last_id <- 0L
  poll_ms <- max(500L, suppressWarnings(as.integer(poll_ms)))
  if (is.na(poll_ms)) poll_ms <- 1500L

  send <- function(type, events = NULL, job = NULL) {
    tryCatch(session$sendCustomMessage("cops-job-event", list(
      job_id = job_id, type = type,
      events = events %||% list(), job = job)), error = function(e) NULL)
  }

  obs <- shiny::observe({
    con <- tryCatch(cops_job_db(), error = function(e) NULL)
    if (is.null(con)) {
      shiny::invalidateLater(poll_ms * 2, session)
      return()
    }
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
    ev <- tryCatch(cops_job_events_after(job_id, after = last_id,
                                         limit = 500L, con = con),
                   error = function(e) NULL)
    if (!is.null(ev) && nrow(ev)) {
      rows <- lapply(seq_len(nrow(ev)), function(i) {
        list(id = ev$id[i],
             event = cops_or_dash(ev$event_type[i], "progress"),
             stage = cops_or_dash(ev$stage[i], ""),
             message = cops_or_dash(ev$message[i], ""),
             created_at = cops_or_dash(ev$created_at[i], ""),
             data = tryCatch(jsonlite::fromJSON(
               cops_or_dash(ev$payload_json[i], "null"),
               simplifyVector = FALSE), error = function(e) NULL))
      })
      last_id <<- ev$id[nrow(ev)]
      send("events", events = rows)
    }
    j <- tryCatch(DBI::dbGetQuery(con,
      paste0("SELECT state, status, stage, progress, progress_done, ",
             "progress_total, message, updated_at, finished_at ",
             "FROM jobs WHERE id = ? OR job_id = ? LIMIT 1"),
      list(job_id, job_id)), error = function(e) NULL)
    if (!is.null(j) && nrow(j)) {
      st <- tolower(cops_or_dash(j$state[1L], j$status[1L]))
      send("state", job = list(
        state = st, status = cops_or_dash(j$status[1L], ""),
        stage = cops_or_dash(j$stage[1L], ""),
        progress = suppressWarnings(as.numeric(j$progress[1L])),
        done = suppressWarnings(as.integer(j$progress_done[1L])),
        total = suppressWarnings(as.integer(j$progress_total[1L])),
        message = cops_or_dash(j$message[1L], "")))
      if (st %in% COPS_JOB_TERMINAL_STATES) {
        send("terminal", job = list(state = st,
          message = cops_or_dash(j$message[1L], "")))
        return()  # sealed — the observer stops when we don't reschedule
      }
    }
    shiny::invalidateLater(poll_ms, session)
  })
  invisible(TRUE)
}

#' Server-side wiring for the browser stream client:
#'   input$cops_job_stream_sub   = list(job_id, last_id)
#'   input$cops_job_stream_unsub = job_id (subscription is per-observer;
#'                                 the client just lets it lapse)
#' Call once inside the main server function.
cops_job_stream_wire <- function(session) {
  shiny::observeEvent(session$input$cops_job_stream_sub, {
    sub <- session$input$cops_job_stream_sub
    if (is.null(sub) || !is.list(sub)) return()
    cops_job_stream_subscribe(
      session, sub$job_id %||% "",
      last_id = suppressWarnings(as.integer(sub$last_id %||% 0L)))
  }, ignoreInit = TRUE)
  invisible(TRUE)
}

#' Watch one submitted job to terminal state and fire callbacks —
#' replaces per-trigger bespoke status pollers (FETCH DATA's
#' cops_wait_for_fetch pattern).  `on_terminal(job)` runs once when the
#' job seals; `on_state(job)` on every non-terminal poll.
cops_observe_job <- function(session, job_id, on_terminal = NULL,
                             on_state = NULL, poll_ms = 2000L) {
  job_id <- as.character(job_id %||% "")[1L]
  if (!nzchar(job_id)) return(invisible(FALSE))
  shiny::observe({
    job <- tryCatch(cops_job_get(job_id), error = function(e) NULL)
    if (is.null(job)) {
      shiny::invalidateLater(poll_ms * 3, session)
      return()
    }
    st <- tolower(cops_or_dash(job$state, job$status))
    if (st %in% COPS_JOB_TERMINAL_STATES) {
      if (!is.null(on_terminal))
        tryCatch(on_terminal(job), error = function(e) NULL)
      return()
    }
    if (!is.null(on_state))
      tryCatch(on_state(job), error = function(e) NULL)
    shiny::invalidateLater(poll_ms, session)
  })
  invisible(TRUE)
}

#' Lightweight global active-jobs indicator (spec §43): one aggregate
#' query on a slow cadence, pushed as `cops-jobs-active` — the Jobs table
#' is never reloaded to compute it.
cops_jobs_active_indicator_wire <- function(session, poll_ms = 5000L) {
  last <- ""
  active_count <- function() {
    con <- tryCatch(cops_job_db(), error = function(e) NULL)
    if (is.null(con)) return(NA_integer_)
    r <- tryCatch(DBI::dbGetQuery(con, sprintf(
      paste0("SELECT COUNT(*) n FROM jobs WHERE lower(COALESCE(state,'')) ",
             "IN (%s)"),
      paste0("'", setdiff(COPS_JOB_ACTIVE_STATES, "dispatched"), "'",
             collapse = ","))), error = function(e) NULL)
    tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
    as.integer(r$n[1L] %||% 0L)
  }
  # The badge enters the DOM with the main UI (post-login), which can be
  # long after the first push — the client pings once when it appears so
  # a stable non-zero count is never missed.
  shiny::observeEvent(session$input$cops_jobs_active_ping, {
    n <- active_count()
    if (!is.na(n)) {
      last <<- as.character(n)
      tryCatch(session$sendCustomMessage("cops-jobs-active",
                                         list(active = n)),
               error = function(e) NULL)
    }
  }, ignoreInit = TRUE)
  shiny::observe({
    n <- active_count()
    if (!is.na(n)) {
      sig <- as.character(n)
      if (!identical(sig, last)) {
        last <<- sig
        tryCatch(session$sendCustomMessage("cops-jobs-active",
                                           list(active = n)),
                 error = function(e) NULL)
      }
    }
    shiny::invalidateLater(poll_ms, session)
  })
  invisible(TRUE)
}
